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
local Menu            = require("ui/widget/menu")
local TextViewer      = require("ui/widget/textviewer")
local Event           = require("ui/event")
local Screen          = require("device").screen
local lfs             = require("libs/libkoreader-lfs")
local logger          = require("logger")
local _               = require("gettext")

local APP_DIR = "/mnt/us/apps/thedaily"
local CONFIG  = APP_DIR .. "/config.lua"
local OUT_DIR = "/mnt/us/documents/The Daily"

local DEFAULT_CONFIG = [[-- The Daily config. Edit over USB, then re-run from the menu.
return {
    -- Masthead + weather (Open-Meteo, no key). `locations` = one line per city.
    title     = "The Morning Edition",
    locations = {
        -- { name = "Springdale, AR",  lat = 36.1867, lon = -94.1288 },
        -- { name = "Bentonville, AR", lat = 36.3729, lon = -94.2088 },
    },

    -- Sections, each a group of feeds. 1440 has no RSS: use kill-the-newsletter.com
    -- to turn the email into an Atom feed, then paste that URL here.
    sections = {
        { name = "Top Stories", feeds = {
            -- { name = "1440 Daily Digest", url = "https://kill-the-newsletter.com/feeds/XXXX.xml" },
            { name = "NPR Top", url = "https://feeds.npr.org/1001/rss.xml" },
        }},
        { name = "Politics", feeds = {
            { name = "NPR Politics", url = "https://feeds.npr.org/1014/rss.xml" },
        }},
        -- Tech & startups
        { name = "Technology", feeds = {
            { name = "Ars Technica", url = "https://feeds.arstechnica.com/arstechnica/index" },
            { name = "The Verge",    url = "https://www.theverge.com/rss/index.xml" },
            { name = "Hacker News",  url = "https://hnrss.org/frontpage" },
            { name = "TechCrunch",   url = "https://techcrunch.com/feed/" },
        }},
        { name = "Business", feeds = {
            { name = "NPR Business", url = "https://feeds.npr.org/1006/rss.xml" },
        }},
        -- Finance & markets
        { name = "Finance", feeds = {
            { name = "MarketWatch",  url = "https://feeds.content.dowjones.io/public/rss/mw_topstories" },
            { name = "NPR Economy",  url = "https://feeds.npr.org/1017/rss.xml" },
        }},
        { name = "Retail", feeds = {
            { name = "Retail Dive", url = "https://www.retaildive.com/feeds/news/" },
        }},
        -- Science & health
        { name = "Science & Health", feeds = {
            { name = "Quanta",        url = "https://api.quantamagazine.org/feed/" },
            { name = "Ars Science",   url = "https://feeds.arstechnica.com/arstechnica/science" },
            { name = "ScienceDaily",  url = "https://www.sciencedaily.com/rss/top.xml" },
            { name = "NPR Health",    url = "https://feeds.npr.org/1128/rss.xml" },
        }},
        -- World
        { name = "World", feeds = {
            { name = "NPR World", url = "https://feeds.npr.org/1004/rss.xml" },
            { name = "BBC World", url = "https://feeds.bbci.co.uk/news/world/rss.xml" },
        }},
        -- Local — Northwest Arkansas
        { name = "NW Arkansas", feeds = {
            { name = "Arkansas Advocate", url = "https://arkansasadvocate.com/feed/" },
            { name = "NWA Homepage",      url = "https://www.nwahomepage.com/feed/" },
        }},
    },
    max_per_feed = 5,         -- articles per feed
    fetch_full   = true,      -- if a feed only gives a summary, fetch the page

    -- OPTIONAL: offload article cleanup to your Cloudflare feed-proxy Worker.
    -- Leave empty to fetch + extract on the device.
    article_proxy = "",       -- e.g. "https://kindle-feed-proxy.<you>.workers.dev"
    proxy_token   = "",       -- matches the Worker's PROXY_TOKEN secret, if set

    -- RECOMMENDED: the nightly "daily-builder" Worker. When set, "Get today's
    -- issue" downloads a ready-made, AI-curated edition in one fast request
    -- (no on-device feed crunching or AI needed). See cloudflare/daily-builder.
    builder = {
        url   = "",           -- e.g. "https://kindle-daily-builder.<you>.workers.dev"
        token = "",           -- matches the Worker's ISSUE_TOKEN secret
    },

    -- AI "columns": short generated pieces. Each gets the day's headlines as input.
    columns = {
        { title = "Editor's Brief", prompt = "You are the editor of a personal morning paper. "
            .. "From these headlines, write a warm ~150-word brief on what matters today." },
    },

    -- AI provider. Leave endpoint empty to disable all generated text.
    ai = {
        provider = "anthropic",
        endpoint = "",            -- anthropic: https://api.anthropic.com/v1/messages
        api_key  = "",            -- your key; stays on the device only
        model    = "claude-haiku-5-5",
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

local function url_escape(s)
    return (tostring(s or ""):gsub("[^%w%-%_%.%~]", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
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
    if opts.url:match("^https://") then
        -- The Kindle's old luasec defaults to an outdated TLS protocol and strict
        -- cert verification (which also fails when the device clock is off), so
        -- api.anthropic.com rejects the handshake. Force modern negotiation and
        -- skip verification to make HTTPS reachable from the device.
        req.protocol = "any"; req.options = "all"; req.verify = "none"
    end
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

function TheDaily:aiText(cfg, system, user)
    local ai = cfg.ai
    if not ai or not ai.endpoint or ai.endpoint == "" then return nil end
    local ok, rapidjson = pcall(require, "rapidjson"); if not ok then return nil end
    local provider = ai.provider
    if not provider then
        provider = ai.endpoint:match("anthropic") and "anthropic" or "openai"
    end
    local body, headers
    if provider == "anthropic" then
        body = rapidjson.encode({
            model = ai.model or "claude-haiku-5-5",
            max_tokens = 1024,
            system = system,
            messages = { { role = "user", content = user } },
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
                { role = "user",   content = user },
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
        -- Newer models (claude-haiku-5-5) emit a leading "thinking" block, so
        -- scan for the first block carrying a text field, not content[1] blindly.
        if type(parsed.content) == "table" then
            for _i = 1, #parsed.content do
                local part = parsed.content[_i]
                if type(part) == "table" and type(part.text) == "string" then
                    return part.text
                end
            end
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

local WMO = {
    [0]="Clear", [1]="Mainly clear", [2]="Partly cloudy", [3]="Overcast",
    [45]="Fog", [48]="Rime fog", [51]="Light drizzle", [53]="Drizzle", [55]="Heavy drizzle",
    [61]="Light rain", [63]="Rain", [65]="Heavy rain", [66]="Freezing rain", [67]="Freezing rain",
    [71]="Light snow", [73]="Snow", [75]="Heavy snow", [77]="Snow grains",
    [80]="Rain showers", [81]="Rain showers", [82]="Violent showers",
    [85]="Snow showers", [86]="Snow showers", [95]="Thunderstorm", [96]="Thunderstorm", [99]="Thunderstorm",
}

-- Weather-code -> a monochrome BMP glyph that KOReader's bundled fonts render
-- reliably (color emoji do not). If a condition ever needs a glyph the fonts
-- lack, ship a small bitmap icon set in the plugin instead of adding risky code
-- points here.
local WMO_ICON = {
    [0]="☀", [1]="☀", [2]="☁", [3]="☁",
    [45]="☁", [48]="☁",
    [51]="☂", [53]="☂", [55]="☂", [56]="☂", [57]="☂",
    [61]="☂", [63]="☂", [65]="☂", [66]="☂", [67]="☂",
    [80]="☂", [81]="☂", [82]="☂",
    [71]="❄", [73]="❄", [75]="❄", [77]="❄", [85]="❄", [86]="❄",
    [95]="⚡", [96]="⚡", [99]="⚡",
}

-- get an article body: via the Cloudflare proxy if configured, else fetch direct
local function fetch_article(cfg, link)
    if cfg.article_proxy and cfg.article_proxy ~= "" then
        local ok, rapidjson = pcall(require, "rapidjson")
        local base = cfg.article_proxy:gsub("/+$", "")
        local url = base .. "/article?url=" .. url_escape(link)
        if cfg.proxy_token and cfg.proxy_token ~= "" then
            url = url .. "&token=" .. url_escape(cfg.proxy_token)
        end
        local resp = http_do{ url = url }
        if resp and ok then
            local pok, j = pcall(rapidjson.decode, resp)
            if pok and j and j.html and #j.html > 0 then return j.html end
        end
        -- proxy failed; fall through to a direct fetch
    end
    local page = http_do{ url = link }
    if page then return extract_readable(page) end
    return nil
end

-- one city's line, e.g. "Springdale, AR — now 54°F, Overcast. Today 58°/41°F."
local function weather_line(loc)
    if not loc or not loc.lat or not loc.lon then return nil end
    local ok, rapidjson = pcall(require, "rapidjson"); if not ok then return nil end
    local url = string.format(
        "https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s"
        .. "&current=temperature_2m,weather_code&daily=temperature_2m_max,temperature_2m_min,weather_code"
        .. "&temperature_unit=fahrenheit&timezone=auto", tostring(loc.lat), tostring(loc.lon))
    local resp = http_do{ url = url }
    if not resp then return nil end
    local pok, w = pcall(rapidjson.decode, resp)
    if not pok or not w or not w.current then return nil end
    local cur = w.current
    local desc = WMO[cur.weather_code] or ""
    local hi, lo = "?", "?"
    if w.daily and w.daily.temperature_2m_max then
        hi = math.floor(w.daily.temperature_2m_max[1] + 0.5)
        lo = math.floor(w.daily.temperature_2m_min[1] + 0.5)
    end
    return string.format('<b>%s</b> — now %s°F, %s. Today %s°/%s°F.',
        escape_html((loc.name and loc.name ~= "") and loc.name or "Weather"),
        tostring(math.floor((cur.temperature_2m or 0) + 0.5)), escape_html(desc),
        tostring(hi), tostring(lo))
end

function TheDaily:weatherHtml(cfg)
    -- accept either a single `location` or a list `locations`
    local locs = cfg.locations
    if not locs then locs = cfg.location and { cfg.location } or {} end
    local lines = {}
    for _loc_i, loc in ipairs(locs) do
        local line = weather_line(loc)
        if line then lines[#lines+1] = line end
    end
    if #lines == 0 then return "" end
    return '<div style="border:1px solid #000;padding:6px;margin-bottom:8px;">'
        .. table.concat(lines, "<br/>") .. "</div>\n"
end

-- Pick one location for the front-page forecast: prefer a Springdale entry, else
-- the first configured location.
local function pick_location(cfg)
    local locs = cfg.locations
    if not locs then return cfg.location end
    for _li = 1, #locs do
        local loc = locs[_li]
        if loc and loc.name and loc.name:lower():find("springdale") then return loc end
    end
    return locs[1]
end

-- A short, visual forecast block for the navigable front page, computed on-device
-- from cfg.locations (Open-Meteo), e.g.:
--   {"☀  Clear", "High 58° · Low 41°   (now 54°)", "Springdale, AR"}
local function weather_forecast(cfg)
    local loc = pick_location(cfg)
    if not loc or not loc.lat or not loc.lon then return {} end
    local ok, rapidjson = pcall(require, "rapidjson"); if not ok then return {} end
    local url = string.format(
        "https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s"
        .. "&current=temperature_2m,weather_code&daily=temperature_2m_max,temperature_2m_min,weather_code"
        .. "&temperature_unit=fahrenheit&timezone=auto", tostring(loc.lat), tostring(loc.lon))
    local resp = http_do{ url = url }
    if not resp then return {} end
    local pok, w = pcall(rapidjson.decode, resp)
    if not pok or type(w) ~= "table" then return {} end
    local cur = w.current or {}
    local code = cur.weather_code
    if code == nil and w.daily and w.daily.weather_code then code = w.daily.weather_code[1] end
    local icon = WMO_ICON[code] or ""
    local desc = WMO[code] or ""
    local hi, lo
    if w.daily and w.daily.temperature_2m_max then
        hi = math.floor((w.daily.temperature_2m_max[1] or 0) + 0.5)
        lo = math.floor((w.daily.temperature_2m_min[1] or 0) + 0.5)
    end
    local now = cur.temperature_2m and math.floor(cur.temperature_2m + 0.5) or nil

    local lines = {}
    lines[#lines + 1] = (icon ~= "") and (icon .. "  " .. desc) or desc
    local hilo = (hi and lo) and string.format("High %d° · Low %d°", hi, lo) or ""
    if now then
        hilo = (hilo ~= "") and (hilo .. "   (now " .. now .. "°)") or ("now " .. now .. "°")
    end
    if hilo ~= "" then lines[#lines + 1] = hilo end
    lines[#lines + 1] = (loc.name and loc.name ~= "") and loc.name or "Weather"
    return lines
end

function TheDaily:buildIssue(cfg)
    local Trapper = require("ui/trapper")
    local date = os.date("%A, %B %d, %Y")
    local masthead = cfg.title or "The Daily"

    -- normalize to sections (back-compat with old flat `sources`)
    local sections = cfg.sections
    if not sections then sections = { { name = "News", feeds = cfg.sources or {} } } end

    local grouped, all_titles, total = {}, {}, 0
    for si, sec in ipairs(sections) do
        local arts = {}
        for fi, feed in ipairs(sec.feeds or {}) do
            Trapper:info(string.format(_("%s: feed %d/%d"), sec.name or "Section", fi, #sec.feeds))
            local xml = http_do{ url = feed.url }
            if xml then
                local items = parse_feed(xml, cfg.max_per_feed or cfg.max_per_source or 5)
                for j, it in ipairs(items) do
                    local html = it.html
                    if (not html or #html < 400) and cfg.fetch_full ~= false and it.link ~= "" then
                        Trapper:info(string.format(_("%s — %s %d/%d"), sec.name or "", feed.name or "feed", j, #items))
                        local full = fetch_article(cfg, it.link)
                        if full and #full > #(html or "") then html = full end
                    end
                    total = total + 1
                    all_titles[#all_titles+1] = "[" .. (sec.name or "") .. "] " .. it.title
                    arts[#arts+1] = { n = total, title = it.title, source = feed.name or feed.url,
                        link = it.link, html = (html and #html > 0) and html or "<p><i>(no content)</i></p>" }
                end
            end
        end
        grouped[#grouped+1] = { name = sec.name or ("Section " .. si), articles = arts }
    end

    -- AI columns (each gets the day's headlines)
    local columns_html = ""
    if cfg.columns and cfg.ai and cfg.ai.endpoint and cfg.ai.endpoint ~= "" and #all_titles > 0 then
        local headlines = table.concat(all_titles, "\n")
        for _ci, col in ipairs(cfg.columns) do
            Trapper:info(string.format(_("Writing: %s"), col.title or "column"))
            local text = self:aiText(cfg, col.prompt or "Summarize today's news.", headlines)
            if text then
                columns_html = columns_html .. string.format(
                    '<h2>%s</h2>\n<p>%s</p>\n',
                    escape_html(col.title or "Column"), escape_html(text):gsub("\n", "<br/>"))
            end
        end
    end

    -- weather
    Trapper:info(_("Checking weather…"))
    local weather_html = self:weatherHtml(cfg)

    -- contents + bodies, grouped by section
    local toc, bodies = {}, {}
    for _si, sec in ipairs(grouped) do
        if #sec.articles > 0 then
            toc[#toc+1] = "<li><b>" .. escape_html(sec.name) .. "</b><ul>"
            bodies[#bodies+1] = '<h2 style="border-bottom:2px solid #000;">' .. escape_html(sec.name) .. "</h2>"
            for _ai, a in ipairs(sec.articles) do
                local anchor = "a" .. a.n
                toc[#toc+1] = string.format('<li><a href="#%s">%s</a> <small>— %s</small></li>',
                    anchor, escape_html(a.title), escape_html(a.source))
                local src_link = a.link ~= "" and string.format(
                    '<p><small><a href="%s">source</a></small></p>', escape_html(a.link)) or ""
                bodies[#bodies+1] = string.format(
                    '<h3 id="%s">%s</h3>\n<p><small>%s</small></p>\n%s%s<hr/>',
                    anchor, escape_html(a.title), escape_html(a.source), a.html, src_link)
            end
            toc[#toc+1] = "</ul></li>"
        end
    end

    local html = string.format([[<!DOCTYPE html>
<html><head><meta charset="utf-8"/><title>%s — %s</title></head>
<body>
<h1>%s</h1>
<p><i>%s · %d articles</i></p>
%s%s<h2>Contents</h2>
<ul>
%s
</ul>
%s
</body></html>]], escape_html(masthead), date, escape_html(masthead), date, total,
        weather_html, columns_html, table.concat(toc, "\n"), table.concat(bodies, "\n"))

    mkdir_p(OUT_DIR)
    local path = string.format("%s/%s - %s.html", OUT_DIR, masthead, os.date("%Y-%m-%d"))
    if not write_file(path, html) then return nil, _("could not write issue file") end
    return path, nil, total
end

-- Download a ready-made issue from the nightly daily-builder Worker. Returns
-- (path) on success or (nil, reason). No UI.
function TheDaily:fetchBuilt(cfg)
    local b = cfg.builder
    if not b or not b.url or b.url == "" then return nil, "no builder configured" end
    local base = b.url:gsub("/+$", "")
    local url = base .. "/issue"
    if b.token and b.token ~= "" then url = url .. "?token=" .. url_escape(b.token) end
    local resp, code = http_do{ url = url }
    if not resp then return nil, "download failed (" .. tostring(code) .. ")" end
    if type(code) == "number" and code ~= 200 then
        return nil, "builder returned HTTP " .. tostring(code)
    end
    if not resp:match("<html") then return nil, "unexpected response from builder" end
    mkdir_p(OUT_DIR)
    local path = string.format("%s/%s - %s.html", OUT_DIR, cfg.title or "The Daily", os.date("%Y-%m-%d"))
    if not write_file(path, resp) then return nil, "could not save issue file" end
    return path
end

-- Preferred path: grab the pre-built curated issue; fall back to building on
-- the device if the builder isn't configured or can't be reached.
function TheDaily:getToday()
    NetworkMgr:runWhenOnline(function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local cfg, created = self:loadConfig()
            if created then
                UIManager:show(InfoMessage:new{ timeout = 3, text = string.format(
                    _("Created a starter config:\n%s\nEdit over USB to add your builder + feeds."), CONFIG) })
            end
            if not cfg then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = string.format(_("Could not read config:\n%s"), CONFIG) })
                return
            end
            Trapper:info(_("Fetching today's issue…"))
            -- Preferred: structured JSON -> navigable newspaper UI.
            local issue, jerr = self:fetchBuiltJson(cfg)
            if issue then
                Trapper:info(_("Checking weather…"))
                issue._weather_lines = weather_forecast(cfg) -- computed on-device from cfg.locations
                Trapper:reset()
                self:_openIssue(issue)
                logger.info("The Daily: opened navigable issue")
                return
            end
            logger.info("The Daily: JSON path unavailable (", tostring(jerr), "); trying HTML")
            -- Fallback 1: the pre-built HTML document.
            local path, err = self:fetchBuilt(cfg)
            if path then
                Trapper:reset()
                self.latest = path
                require("apps/reader/readerui"):showReader(path)
                logger.info("The Daily: opened built HTML issue ->", path)
                return
            end
            -- Fallback 2: build on the device.
            Trapper:info(string.format(_("Builder unavailable (%s). Building on the device…"), err or jerr or "?"))
            local p2, berr, n = self:buildIssue(cfg)
            Trapper:reset()
            if not p2 then
                UIManager:show(InfoMessage:new{ text = string.format(_("The Daily failed: %s"), berr or err or jerr or "?") })
                return
            end
            self.latest = p2
            require("apps/reader/readerui"):showReader(p2)
            logger.info("The Daily: on-device build ->", p2, n)
        end)
    end)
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

-- ---------- navigable reader (Hub + Contents) -------------------------------
-- Drives a clickable-newspaper UI from the builder's /issue.json: a front page
-- (Editor's Brief), a Contents index (Top Stories + sections), section story
-- lists, and story pages. A persistent frame is on every screen — the house
-- icon / a Desk button returns to The Desk, the title-bar ✕ goes Back, and a
-- Contents entry jumps to the index from anywhere. Story pages add Prev/Next.

-- Download the structured issue (not the HTML). Returns (table) or (nil, reason).
function TheDaily:fetchBuiltJson(cfg)
    local b = cfg.builder
    if not b or not b.url or b.url == "" then return nil, "no builder configured" end
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok or not rapidjson then return nil, "rapidjson unavailable" end
    local base = b.url:gsub("/+$", "")
    local url = base .. "/issue.json"
    if b.token and b.token ~= "" then url = url .. "?token=" .. url_escape(b.token) end
    local resp, code = http_do{ url = url }
    if not resp then return nil, "download failed (" .. tostring(code) .. ")" end
    if type(code) == "number" and code ~= 200 then return nil, "builder HTTP " .. tostring(code) end
    local pok, j = pcall(rapidjson.decode, resp)
    if not pok or type(j) ~= "table" then return nil, "bad JSON from builder" end
    if not j.sections and not j.front then return nil, "unexpected JSON shape" end
    return j
end

-- --- navigation primitives: keep exactly one of our windows shown ---
-- Show the new screen, drop the old one, and force a full (flashing) e-ink
-- refresh so the previous screen can't ghost/shine through the new one.
function TheDaily:_navShow(widget)
    local old = self._cur
    self._cur = widget
    UIManager:show(widget)
    if old and old ~= widget then pcall(function() UIManager:close(old) end) end
    pcall(function() UIManager:setDirty(widget, "full") end)
end

function TheDaily:_toDesk()
    local old = self._cur
    self._cur = nil
    if old then pcall(function() UIManager:close(old) end) end
    UIManager:broadcastEvent(Event:new("ShowTheDesk"))
end

-- Build the id -> section-article map (articles carry their plain-text body).
function TheDaily:_openIssue(issue)
    self._byId = {}
    local secs = issue.sections or {}
    for _s = 1, #secs do
        local arts = secs[_s].articles or {}
        for _a = 1, #arts do
            local art = arts[_a]
            if art and art.id ~= nil then self._byId[art.id] = art end
        end
    end
    self._cur = nil
    self:_showFront(issue)
end

-- Top Stories list spec (front picks, bodies resolved by id).
function TheDaily:_topSpec(issue)
    local arts = {}
    local front = issue.front or {}
    for _i = 1, #front do
        local f = front[_i]
        local ref = self._byId and self._byId[f.id]
        arts[#arts + 1] = {
            id = f.id, title = f.title, source = f.source,
            blurb = f.blurb, text = ref and ref.text or nil,
        }
    end
    return { title = _("Top Stories"), articles = arts }
end

-- Front page: masthead + date + weather + Editor's Brief.
function TheDaily:_showFront(issue)
    local parts = {}
    if issue.date and issue.date ~= "" then parts[#parts + 1] = issue.date end
    parts[#parts + 1] = ""
    -- Brief forecast block (computed on-device from cfg.locations).
    local wlines = issue._weather_lines
    if type(wlines) == "table" and #wlines > 0 then
        parts[#parts + 1] = _("TODAY'S FORECAST")
        for _i = 1, #wlines do parts[#parts + 1] = wlines[_i] end
        parts[#parts + 1] = ""
    end
    parts[#parts + 1] = _("EDITOR'S BRIEF")
    parts[#parts + 1] = ""
    parts[#parts + 1] = (issue.brief and issue.brief ~= "") and issue.brief or _("(no brief today)")
    local tv
    tv = TextViewer:new{
        title = issue.title or _("The Daily"),
        text = table.concat(parts, "\n"),
        width = Screen:getWidth(), height = Screen:getHeight(), -- full-screen: opaque, no shine-through
        add_default_buttons = false,
        buttons_table = {
            {
                { text = _("Top Stories"), callback = function()
                    self:_showList(issue, self:_topSpec(issue), function() self:_showFront(issue) end)
                end },
                { text = _("Sections"), callback = function()
                    self:_showContents(issue, function() self:_showFront(issue) end)
                end },
            },
            {
                { text = _("⌂ Close to The Desk"), callback = function() self:_toDesk() end },
            },
        },
    }
    tv.close_callback = function() self:_toDesk() end -- root: ✕ returns to The Desk
    self:_navShow(tv)
end

-- Contents index: Top Stories + every section.
function TheDaily:_showContents(issue, backfn)
    local items = {}
    items[#items + 1] = {
        text = "★ " .. _("Top Stories") .. "  (" .. tostring(#(issue.front or {})) .. ")",
        callback = function()
            self:_showList(issue, self:_topSpec(issue),
                function() self:_showContents(issue, backfn) end)
        end,
    }
    local secs = issue.sections or {}
    for _i = 1, #secs do
        local s = secs[_i]
        local spec = { title = s.name, articles = s.articles or {}, summary = s.summary }
        items[#items + 1] = {
            text = (s.name or "?") .. "  (" .. tostring(#(s.articles or {})) .. ")",
            callback = function()
                self:_showList(issue, spec, function() self:_showContents(issue, backfn) end)
            end,
        }
    end
    local menu
    menu = Menu:new{
        title = _("Contents"),
        item_table = items,
        covers_fullscreen = true, is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight(),
        title_bar_left_icon = "home",
        onLeftButtonTap = function() self:_toDesk() end,
    }
    menu.onClose = function()
        if backfn then backfn() else self:_toDesk() end
        return true
    end
    self:_navShow(menu)
end

-- A story list (Top Stories or a section): tappable headlines.
function TheDaily:_showList(issue, spec, backfn)
    local arts = spec.articles or {}
    local items = {}
    -- Section summary as a wrapped block at the top; tap to read it in full.
    if spec.summary and spec.summary ~= "" then
        local sum = spec.summary
        items[#items + 1] = {
            text = sum,
            callback = function()
                local tv
                tv = TextViewer:new{
                    title = (spec.title or _("Section")) .. " — " .. _("summary"),
                    text = sum,
                    add_default_buttons = false,
                    buttons_table = {{ { text = _("Close"), callback = function() UIManager:close(tv) end } }},
                }
                UIManager:show(tv)
                UIManager:setDirty(tv, "full")
            end,
        }
    end
    items[#items + 1] = {
        text = "☰ " .. _("Contents"),
        callback = function()
            self:_showContents(issue, function() self:_showList(issue, spec, backfn) end)
        end,
    }
    for _i = 1, #arts do
        local a = arts[_i]
        local label = to_text(a.title or "")
        if a.source and a.source ~= "" then label = label .. "  — " .. a.source end
        local idx = _i
        items[#items + 1] = {
            text = label,
            callback = function()
                self:_showStory(issue, spec, idx, function() self:_showList(issue, spec, backfn) end)
            end,
        }
    end
    local menu
    menu = Menu:new{
        title = spec.title or _("Stories"),
        item_table = items,
        items_max_lines = 3, -- wrap long rows: the section summary + full headlines
        covers_fullscreen = true, is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight(),
        title_bar_left_icon = "home",
        onLeftButtonTap = function() self:_toDesk() end,
    }
    menu.onClose = function()
        if backfn then backfn() else self:_showContents(issue, function() self:_showList(issue, spec, backfn) end) end
        return true
    end
    self:_navShow(menu)
end

-- A single story: blurb (if any) + body + source, with Prev/Next through the list.
function TheDaily:_showStory(issue, spec, idx, backfn)
    local arts = spec.articles or {}
    local a = arts[idx] or {}
    local body = a.text
    if (not body or body == "") and a.id ~= nil and self._byId then
        local ref = self._byId[a.id]
        if ref then body = ref.text end
    end
    body = (body and body ~= "") and body or _("(no text for this story)")
    local header = (a.blurb and a.blurb ~= "") and (a.blurb .. "\n\n") or ""
    local src = (a.source and a.source ~= "") and ("\n\n— " .. a.source) or ""

    local nav = {}
    if idx > 1 then
        nav[#nav + 1] = { text = "‹ " .. _("Prev"), callback = function()
            self:_showStory(issue, spec, idx - 1, backfn) end }
    end
    if idx < #arts then
        nav[#nav + 1] = { text = _("Next") .. " ›", callback = function()
            self:_showStory(issue, spec, idx + 1, backfn) end }
    end
    local buttons = {}
    if #nav > 0 then buttons[#buttons + 1] = nav end
    buttons[#buttons + 1] = {
        { text = "☰ " .. _("Contents"), callback = function()
            self:_showContents(issue, function() self:_showStory(issue, spec, idx, backfn) end) end },
        { text = "⌂ " .. _("Desk"), callback = function() self:_toDesk() end },
    }

    local tv
    tv = TextViewer:new{
        title = to_text(a.title or spec.title or _("Story")),
        text = header .. body .. src,
        width = Screen:getWidth(), height = Screen:getHeight(), -- full-screen: opaque, no shine-through
        add_default_buttons = false,
        buttons_table = buttons,
    }
    tv.close_callback = function() if backfn then backfn() end end -- ✕ = Back
    self:_navShow(tv)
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
            { text=_("Get today's issue"),      callback=function() self:getToday() end },
            { text=_("Build on device (no builder)"), callback=function() self:generate() end },
            { text=_("Open latest issue"),      callback=function() self:openLatest() end },
            { text=_("Where is my config?"), keep_menu_open=true, callback=function()
                UIManager:show(InfoMessage:new{ text=string.format(
                    _("Config (edit over USB):\n%s\n\nIssues saved to:\n%s"), CONFIG, OUT_DIR) }) end },
        },
    }
end

function TheDaily:onGenerateTheDaily()
    -- The Desk tile prefers the fast, curated builder when it's configured.
    local cfg = self:loadConfig()
    if cfg and cfg.builder and cfg.builder.url and cfg.builder.url ~= "" then
        self:getToday()
    else
        self:generate()
    end
    return true
end

return TheDaily
