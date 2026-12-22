--[[--
The Daily — compiles a navigable "issue" from your configured sources
(RSS/Atom) for offline e-ink reading: full article text when the feed provides
it (falls back to fetching the page), a tappable table of contents, and an
optional AI brief at the top.

Config lives on the device at: /mnt/us/apps/thedaily/config.lua
(created from a template on first run). Keep your API key only in that file.
--]]--

local Dispatcher      = require("dispatcher")
local InfoMessage     = require("ui/widget/infomessage")
local UIManager       = require("ui/uimanager")
local NetworkMgr      = require("ui/network/manager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs             = require("libs/libkoreader-lfs")
local logger          = require("logger")
local _               = require("gettext")

local APP_DIR = "/mnt/us/apps/thedaily"
local CONFIG  = APP_DIR .. "/config.lua"
local OUT_DIR = "/mnt/us/documents/The Daily"

local DEFAULT_CONFIG = [[-- The Daily config. Edit over USB, then re-run from the menu.
return {
    sources = {
        { name = "Quanta Magazine",     url = "https://api.quantamagazine.org/feed/" },
        { name = "NASA Breaking News",  url = "https://www.nasa.gov/feed/" },
    },
    max_per_source = 6,       -- articles per feed
    fetch_full     = true,    -- if a feed only gives a summary, fetch the page

    -- OPTIONAL AI brief. Leave endpoint empty to disable.
    -- provider "anthropic" (/v1/messages) or "openai" (/v1/chat/completions).
    ai = {
        provider = "anthropic",
        endpoint = "",            -- anthropic: https://api.anthropic.com/v1/messages
        api_key  = "",            -- your key; stays on the device only
        model    = "claude-haiku-5-5",
        prompt   = "You are the editor of a personal morning brief. From these "
                .. "headlines, write a warm 150-word summary of what matters today.",
    },
}
]]

local TheDaily = WidgetContainer:extend{ name = "thedaily", is_doc_only = false }

-- ---------- fs helpers ------------------------------------------------------

local function mkdir_p(path)
    local cur = ""
    for part in path:gmatch("[^/]+") do cur = cur .. "/" .. part; lfs.mkdir(cur) end
end
local function read_file(p) local f=io.open(p,"r"); if not f then return nil end local s=f:read("*a"); f:close(); return s end
local function write_file(p,d) local f=io.open(p,"w"); if not f then return false end f:write(d); f:close(); return true end

-- ---------- text helpers ----------------------------------------------------

local function decode_entities(s)
    return (s:gsub("&amp;","&"):gsub("&lt;","<"):gsub("&gt;",">")
             :gsub("&quot;",'"'):gsub("&#39;","'"):gsub("&apos;","'")
             :gsub("&#(%d+);", function(n) return string.char(tonumber(n) % 256) end))
end

-- Plain text (titles): drop tags + collapse space.
local function to_text(s)
    if not s then return "" end
    s = s:gsub("<!%[CDATA%[(.-)%]%]>","%1"):gsub("<.->","")
    s = decode_entities(s)
    return (s:gsub("%s+"," "):gsub("^%s+",""):gsub("%s+$",""))
end

-- HTML body from a feed field: unwrap CDATA (raw HTML) or decode escaped HTML,
-- then strip dangerous/noisy elements. Keeps paragraphs, headings, links, lists.
local function clean_html(s)
    if not s then return "" end
    local cdata = s:match("^%s*<!%[CDATA%[(.-)%]%]>%s*$")
    s = cdata or decode_entities(s)
    for _, tag in ipairs({ "script", "style", "iframe", "noscript", "form", "svg" }) do
        s = s:gsub("<"..tag.."[^>]*>.-</"..tag..">", "")
        s = s:gsub("<"..tag.."[^>]*/?>", "")
    end
    s = s:gsub("<!%-%-.-%-%->", "")          -- comments
    s = s:gsub("%son%w+%s*=%s*\"[^\"]*\"", "") -- onload=… etc (double quotes)
    s = s:gsub("%son%w+%s*=%s*'[^']*'", "")    -- onload=… (single quotes)
    s = s:gsub('href%s*=%s*"javascript:[^"]*"', 'href="#"')
    return s
end

local function escape_html(s)
    return (tostring(s or ""):gsub("&","&amp;"):gsub("<","&lt;"):gsub(">","&gt;"))
end

-- crude readability fallback: pull the <body>, drop chrome, keep the rest.
local function extract_readable(page_html)
    local body = page_html:match("<body[^>]*>(.-)</body>") or page_html
    for _, tag in ipairs({ "header","footer","nav","aside","script","style","noscript","form","svg" }) do
        body = body:gsub("<"..tag.."[^>]*>.-</"..tag..">", "")
    end
    local article = body:match("<article[^>]*>(.-)</article>")
                 or body:match("<main[^>]*>(.-)</main>")
                 or body
    return clean_html(article)
end

-- ---------- http ------------------------------------------------------------

local function http_do(opts)
    local requester
    if opts.url:match("^https://") then
        local ok, m = pcall(require, "ssl.https"); requester = ok and m or require("socket.http")
    else
        requester = require("socket.http")
    end
    local ltn12 = require("ltn12")
    local chunks = {}
    local req = { url=opts.url, method=opts.method or "GET", headers=opts.headers,
                  sink=ltn12.sink.table(chunks) }
    if opts.body then req.source = ltn12.source.string(opts.body) end
    local ok, code = requester.request(req)
    if not ok then return nil, tostring(code) end
    return table.concat(chunks), code
end

-- ---------- feed parsing ----------------------------------------------------

-- Returns list of { title, link, html } for RSS <item> or Atom <entry>.
local function parse_feed(xml, limit)
    local items = {}
    local function add(block, link_from_attr)
        if #items >= limit then return end
        local title = to_text(block:match("<title.->(.-)</title>"))
        if title == "" then return end
        local link
        if link_from_attr then
            link = block:match('<link[^>]-href="(.-)"')
        end
        link = link or to_text(block:match("<link.->(.-)</link>"))
        local html = block:match("<content:encoded.->(.-)</content:encoded>")
                  or block:match("<content.->(.-)</content>")
                  or block:match("<description.->(.-)</description>")
                  or block:match("<summary.->(.-)</summary>")
        items[#items+1] = { title = title, link = link or "", html = clean_html(html) }
    end
    for block in xml:gmatch("<item.->(.-)</item>") do add(block, false) end
    if #items == 0 then
        for block in xml:gmatch("<entry.->(.-)</entry>") do add(block, true) end
    end
    return items
end

-- ---------- config ----------------------------------------------------------

function TheDaily:loadConfig()
    mkdir_p(APP_DIR)
    local created = false
    if not lfs.attributes(CONFIG, "mode") then
        write_file(CONFIG, DEFAULT_CONFIG); created = true
    end
    local chunk = loadfile(CONFIG)
    if not chunk then return nil, created end
    local ok, cfg = pcall(chunk)
    if not ok or type(cfg) ~= "table" then return nil, created end
    return cfg, created
end

-- ---------- AI brief (optional) ---------------------------------------------

function TheDaily:aiBrief(cfg, headlines)
    local ai = cfg.ai
    if not ai or not ai.endpoint or ai.endpoint == "" then return nil end
    local ok, rapidjson = pcall(require, "rapidjson"); if not ok then return nil end
    local provider = ai.provider
    if not provider then
        provider = ai.endpoint:match("anthropic") and "anthropic" or "openai"
    end
    local system = ai.prompt or "Summarize today's headlines."
    local body, headers
    if provider == "anthropic" then
        body = rapidjson.encode({
            model = ai.model or "claude-haiku-5-5",
            max_tokens = 1024,
            system = system,
            messages = { { role = "user", content = headlines } },
        })
        headers = {
            ["Content-Type"]      = "application/json",
            ["Content-Length"]    = tostring(#body),
            ["x-api-key"]         = ai.api_key or "",
            ["anthropic-version"] = "2023-06-01",
        }
    else -- openai-compatible
        body = rapidjson.encode({
            model = ai.model or "gpt-4o-mini",
            messages = {
                { role = "system", content = system },
                { role = "user",   content = headlines },
            },
        })
        headers = {
            ["Content-Type"]   = "application/json",
            ["Content-Length"] = tostring(#body),
            ["Authorization"]  = "Bearer " .. (ai.api_key or ""),
        }
    end
    local resp, err = http_do{ url = ai.endpoint, method = "POST", body = body, headers = headers }
    if not resp then logger.warn("The Daily: AI request failed:", err); return nil end
    local pok, parsed = pcall(rapidjson.decode, resp)
    if not pok or not parsed then return nil end
    if provider == "anthropic" then
        -- { content = { { type="text", text="..." } } }
        if parsed.content and parsed.content[1] and parsed.content[1].text then
            return parsed.content[1].text
        end
        if parsed.error then logger.warn("The Daily: Anthropic error:", parsed.error.message) end
        return nil
    else
        if parsed.choices and parsed.choices[1] and parsed.choices[1].message then
            return parsed.choices[1].message.content
        end
        return nil
    end
end

-- ---------- build & open -----------------------------------------------------

function TheDaily:buildIssue(cfg)
    local Trapper = require("ui/trapper")
    local date = os.date("%Y-%m-%d")
    local articles = {}   -- { title, source, link, html }

    local sources = cfg.sources or {}
    for i, src in ipairs(sources) do
        Trapper:info(string.format(_("Fetching feed %d/%d: %s"), i, #sources, src.name or src.url))
        local xml = http_do{ url = src.url }
        if xml then
            local items = parse_feed(xml, cfg.max_per_source or 6)
            for j, it in ipairs(items) do
                local html = it.html
                if (not html or #html < 400) and cfg.fetch_full ~= false and it.link ~= "" then
                    Trapper:info(string.format(_("%s — article %d/%d"), src.name or "feed", j, #items))
                    local page = http_do{ url = it.link }
                    if page then
                        local full = extract_readable(page)
                        if full and #full > #(html or "") then html = full end
                    end
                end
                articles[#articles+1] = {
                    title = it.title, source = src.name or src.url, link = it.link,
                    html = (html and #html > 0) and html or "<p><i>(no content)</i></p>",
                }
            end
        else
            articles[#articles+1] = { title = (src.name or src.url).." — unavailable",
                source = src.name or src.url, link = "", html = "<p><i>could not fetch feed</i></p>" }
        end
    end

    -- optional AI brief
    local brief_html = ""
    if #articles > 0 and cfg.ai and cfg.ai.endpoint and cfg.ai.endpoint ~= "" then
        Trapper:info(_("Writing your brief…"))
        local titles = {}
        for _, a in ipairs(articles) do titles[#titles+1] = a.title end
        local brief = self:aiBrief(cfg, table.concat(titles, "\n"))
        if brief then
            brief_html = '<h2 id="brief">Brief</h2>\n<p>'
                .. escape_html(brief):gsub("\n","<br/>") .. "</p>\n"
        end
    end

    -- table of contents + article bodies (anchors = tap-through navigation)
    local toc, bodies = {}, {}
    for n, a in ipairs(articles) do
        local anchor = "a" .. n
        toc[#toc+1] = string.format('<li><a href="#%s">%s</a> <small>— %s</small></li>',
            anchor, escape_html(a.title), escape_html(a.source))
        local src_link = a.link ~= "" and string.format(
            '<p><small><a href="%s">source ↗</a></small></p>', escape_html(a.link)) or ""
        bodies[#bodies+1] = string.format(
            '<hr/>\n<h2 id="%s">%s</h2>\n<p><small>%s</small></p>\n%s%s',
            anchor, escape_html(a.title), escape_html(a.source), a.html, src_link)
    end

    local html = string.format([[<!DOCTYPE html>
<html><head><meta charset="utf-8"/><title>The Daily — %s</title></head>
<body>
<h1>The Daily</h1>
<p><i>%s · %d articles</i></p>
%s<h2>Contents</h2>
<ol>
%s
</ol>
%s
</body></html>]], date, date, #articles, brief_html,
        table.concat(toc, "\n"), table.concat(bodies, "\n"))

    mkdir_p(OUT_DIR)
    local path = string.format("%s/The Daily - %s.html", OUT_DIR, date)
    if not write_file(path, html) then return nil, _("could not write issue file") end
    return path, nil, #articles
end

function TheDaily:generate()
    NetworkMgr:runWhenOnline(function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local cfg, created = self:loadConfig()
            if created then
                UIManager:show(InfoMessage:new{ timeout = 3, text = string.format(
                    _("Created a starter config:\n%s\nUsing default feeds for now — edit over USB to customize."),
                    CONFIG) })
            end
            if not cfg then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = string.format(_("Could not read config:\n%s"), CONFIG) })
                return
            end
            local path, err, n = self:buildIssue(cfg)
            Trapper:reset()
            if not path then
                UIManager:show(InfoMessage:new{ text = string.format(_("The Daily failed: %s"), err or "?") })
                return
            end
            self.latest = path
            require("apps/reader/readerui"):showReader(path)
            logger.info("The Daily: built issue with", n, "articles ->", path)
        end)
    end)
end

function TheDaily:openLatest()
    local path = self.latest
    if not path or not lfs.attributes(path, "mode") then
        local newest, nt
        if lfs.attributes(OUT_DIR, "mode") then
            for f in lfs.dir(OUT_DIR) do
                if f:match("%.html$") then
                    local p = OUT_DIR.."/"..f; local t = lfs.attributes(p,"modification")
                    if t and (not nt or t>nt) then newest, nt = p, t end
                end
            end
        end
        path = newest
    end
    if not path then
        UIManager:show(InfoMessage:new{ text = _("No issue yet — generate one first.") }); return
    end
    require("apps/reader/readerui"):showReader(path)
end

-- ---------- wiring -----------------------------------------------------------

function TheDaily:onDispatcherRegisterActions()
    Dispatcher:registerAction("thedaily_generate",
        { category="none", event="GenerateTheDaily", title=_("The Daily: generate issue"), general=true })
end

function TheDaily:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function TheDaily:addToMainMenu(menu_items)
    menu_items.thedaily = {
        text = _("The Daily"),
        sorting_hint = "tools",
        sub_item_table = {
            { text=_("Generate today's issue"), callback=function() self:generate() end },
            { text=_("Open latest issue"),      callback=function() self:openLatest() end },
            { text=_("Where is my config?"), keep_menu_open=true, callback=function()
                UIManager:show(InfoMessage:new{ text=string.format(
                    _("Config (edit over USB):\n%s\n\nIssues saved to:\n%s"), CONFIG, OUT_DIR) }) end },
        },
    }
end

function TheDaily:onGenerateTheDaily() self:generate(); return true end

return TheDaily
