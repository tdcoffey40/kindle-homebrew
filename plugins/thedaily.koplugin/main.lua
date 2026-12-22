--[[--
The Daily — compiles a clean "issue" from your configured sources (RSS/Atom)
for offline e-ink reading, with an optional AI brief at the top.

Config lives on the device at: /mnt/us/apps/thedaily/config.lua
(created from a template on first run). Keep your API key only in that file,
never in the repo.
--]]--

local Dispatcher    = require("dispatcher")
local InfoMessage   = require("ui/widget/infomessage")
local UIManager     = require("ui/uimanager")
local NetworkMgr    = require("ui/network/manager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs           = require("libs/libkoreader-lfs")
local logger        = require("logger")
local _             = require("gettext")

local APP_DIR   = "/mnt/us/apps/thedaily"
local CONFIG    = APP_DIR .. "/config.lua"
local OUT_DIR   = "/mnt/us/documents/The Daily"

local DEFAULT_CONFIG = [[-- The Daily config. Edit over USB, then re-run from the menu.
return {
    -- Headlines pulled from each feed (RSS or Atom URLs):
    sources = {
        { name = "Quanta Magazine", url = "https://api.quantamagazine.org/feed/" },
        { name = "NASA Breaking News", url = "https://www.nasa.gov/feed/" },
    },
    max_per_source = 8,

    -- OPTIONAL AI brief. Leave endpoint empty to disable.
    -- Works with any OpenAI-compatible chat-completions endpoint.
    ai = {
        endpoint = "",              -- e.g. "https://api.openai.com/v1/chat/completions"
        api_key  = "",              -- your key; stays on the device only
        model    = "gpt-4o-mini",
        prompt   = "You are the editor of a personal morning brief. "
                .. "From these headlines, write a warm 150-word summary of what matters today.",
    },
}
]]

local TheDaily = WidgetContainer:extend{
    name = "thedaily",
    is_doc_only = false,
}

-- ---------- small helpers ---------------------------------------------------

local function mkdir_p(path)
    -- absolute paths only (all ours are); creates each level, ignoring EEXIST
    local cur = ""
    for part in path:gmatch("[^/]+") do
        cur = cur .. "/" .. part
        lfs.mkdir(cur)
    end
end

local function read_file(path)
    local f = io.open(path, "r"); if not f then return nil end
    local s = f:read("*a"); f:close(); return s
end

local function write_file(path, data)
    local f = io.open(path, "w"); if not f then return false end
    f:write(data); f:close(); return true
end

local function unescape(s)
    if not s then return "" end
    s = s:gsub("<!%[CDATA%[(.-)%]%]>", "%1")
    s = s:gsub("<.->", "")                 -- drop stray tags inside titles
    s = s:gsub("&amp;", "&"):gsub("&lt;", "<"):gsub("&gt;", ">")
         :gsub("&quot;", '"'):gsub("&#39;", "'"):gsub("&apos;", "'")
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function escape_html(s)
    return (tostring(s or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

-- HTTP GET/POST returning body string (handles http and https).
local function http_do(opts)
    local requester
    if opts.url:match("^https://") then
        local ok, m = pcall(require, "ssl.https")
        requester = ok and m or require("socket.http")
    else
        requester = require("socket.http")
    end
    local ltn12 = require("ltn12")
    local chunks = {}
    local req = {
        url     = opts.url,
        method  = opts.method or "GET",
        headers = opts.headers,
        sink    = ltn12.sink.table(chunks),
    }
    if opts.body then req.source = ltn12.source.string(opts.body) end
    local ok, code = requester.request(req)
    if not ok then return nil, tostring(code) end
    return table.concat(chunks), code
end

-- Extract {title, link} items from RSS <item> or Atom <entry>.
local function extract_items(xml, limit)
    local items = {}
    local function push(title, link)
        title = unescape(title)
        if title ~= "" then items[#items + 1] = { title = title, link = unescape(link) } end
    end
    for block in xml:gmatch("<item.->(.-)</item>") do
        if #items >= limit then break end
        push(block:match("<title.->(.-)</title>"), block:match("<link.->(.-)</link>"))
    end
    if #items == 0 then
        for block in xml:gmatch("<entry.->(.-)</entry>") do
            if #items >= limit then break end
            local link = block:match('<link[^>]-href="(.-)"') or block:match("<link.->(.-)</link>")
            push(block:match("<title.->(.-)</title>"), link)
        end
    end
    return items
end

-- ---------- config ----------------------------------------------------------

function TheDaily:loadConfig()
    mkdir_p(APP_DIR)
    if not lfs.attributes(CONFIG, "mode") then
        write_file(CONFIG, DEFAULT_CONFIG)
        return nil, true   -- created template
    end
    local chunk = loadfile(CONFIG)
    if not chunk then return nil, false end
    local ok, cfg = pcall(chunk)
    if not ok or type(cfg) ~= "table" then return nil, false end
    return cfg, false
end

-- ---------- AI brief (optional) ---------------------------------------------

function TheDaily:aiBrief(cfg, headlines)
    local ai = cfg.ai
    if not ai or not ai.endpoint or ai.endpoint == "" then return nil end
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok then return nil end
    local body = rapidjson.encode({
        model = ai.model or "gpt-4o-mini",
        messages = {
            { role = "system", content = ai.prompt or "Summarize today's headlines." },
            { role = "user",   content = headlines },
        },
    })
    local resp, err = http_do{
        url = ai.endpoint, method = "POST", body = body,
        headers = {
            ["Content-Type"]   = "application/json",
            ["Content-Length"] = tostring(#body),
            ["Authorization"]  = "Bearer " .. (ai.api_key or ""),
        },
    }
    if not resp then logger.warn("The Daily: AI request failed:", err); return nil end
    local pok, parsed = pcall(rapidjson.decode, resp)
    if not pok or not parsed then return nil end
    local choices = parsed.choices
    if choices and choices[1] and choices[1].message then
        return choices[1].message.content
    end
    return nil
end

-- ---------- build & open -----------------------------------------------------

function TheDaily:buildIssue(cfg)
    local Trapper = require("ui/trapper")
    local date = os.date("%Y-%m-%d")
    local sections, all_titles = {}, {}

    for i, src in ipairs(cfg.sources or {}) do
        Trapper:info(string.format(_("Fetching %d/%d: %s"), i, #cfg.sources, src.name or src.url))
        local xml, err = http_do{ url = src.url }
        if xml then
            local items = extract_items(xml, cfg.max_per_source or 8)
            local rows = {}
            for _, it in ipairs(items) do
                all_titles[#all_titles + 1] = it.title
                rows[#rows + 1] = string.format(
                    '<li><a href="%s">%s</a></li>',
                    escape_html(it.link), escape_html(it.title))
            end
            sections[#sections + 1] = string.format(
                "<h2>%s</h2>\n<ul>\n%s\n</ul>",
                escape_html(src.name or src.url),
                (#rows > 0 and table.concat(rows, "\n") or "<li><i>no items</i></li>"))
        else
            sections[#sections + 1] = string.format(
                "<h2>%s</h2>\n<p><i>could not fetch (%s)</i></p>",
                escape_html(src.name or src.url), escape_html(err))
        end
    end

    local brief_html = ""
    if cfg.ai and cfg.ai.endpoint and cfg.ai.endpoint ~= "" and #all_titles > 0 then
        Trapper:info(_("Writing your brief…"))
        local brief = self:aiBrief(cfg, table.concat(all_titles, "\n"))
        if brief then
            brief_html = "<h2>Brief</h2>\n<p>" .. escape_html(brief):gsub("\n", "<br/>") .. "</p>\n"
        end
    end

    local html = string.format([[<!DOCTYPE html>
<html><head><meta charset="utf-8"/><title>The Daily — %s</title></head>
<body>
<h1>The Daily</h1>
<p><i>%s</i></p>
%s%s
</body></html>]], date, date, brief_html, table.concat(sections, "\n"))

    mkdir_p(OUT_DIR)
    local path = string.format("%s/The Daily - %s.html", OUT_DIR, date)
    if not write_file(path, html) then return nil, _("could not write issue file") end
    return path
end

function TheDaily:generate()
    NetworkMgr:runWhenOnline(function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local cfg, created = self:loadConfig()
            if created then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("Created a starter config at:\n%s\n\nEdit it over USB to add your sources (and optional AI key), then run again."),
                    CONFIG) })
                return
            end
            if not cfg then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("Could not read config:\n%s"), CONFIG) })
                return
            end
            local path, err = self:buildIssue(cfg)
            Trapper:reset()
            if not path then
                UIManager:show(InfoMessage:new{ text = string.format(_("The Daily failed: %s"), err or "?") })
                return
            end
            self.latest = path
            local ReaderUI = require("apps/reader/readerui")
            ReaderUI:showReader(path)
        end)
    end)
end

function TheDaily:openLatest()
    local path = self.latest
    if not path or not lfs.attributes(path, "mode") then
        -- fall back to newest file in OUT_DIR
        local newest, newest_t
        if lfs.attributes(OUT_DIR, "mode") then
            for f in lfs.dir(OUT_DIR) do
                if f:match("%.html$") then
                    local p = OUT_DIR .. "/" .. f
                    local t = lfs.attributes(p, "modification")
                    if t and (not newest_t or t > newest_t) then newest, newest_t = p, t end
                end
            end
        end
        path = newest
    end
    if not path then
        UIManager:show(InfoMessage:new{ text = _("No issue yet — generate one first.") })
        return
    end
    require("apps/reader/readerui"):showReader(path)
end

-- ---------- wiring -----------------------------------------------------------

function TheDaily:onDispatcherRegisterActions()
    Dispatcher:registerAction("thedaily_generate",
        { category = "none", event = "GenerateTheDaily", title = _("The Daily: generate issue"), general = true })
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
            { text = _("Generate today's issue"), callback = function() self:generate() end },
            { text = _("Open latest issue"),      callback = function() self:openLatest() end },
            { text = _("Where is my config?"),    keep_menu_open = true, callback = function()
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("Config file (edit over USB):\n%s\n\nIssues are saved to:\n%s"), CONFIG, OUT_DIR) })
            end },
        },
    }
end

-- Event hook so The Desk (or a gesture) can trigger generation.
function TheDaily:onGenerateTheDaily()
    self:generate()
    return true
end

return TheDaily
