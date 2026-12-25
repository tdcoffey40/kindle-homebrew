--[[--
Weather — a simple current-conditions + 7-day forecast for your e-ink Kindle.

Full-screen, framed like the other homebrew apps, launched from The Desk
("Weather" tile) or the Tools menu. Data comes from Open-Meteo (no API key).

Config lives on the device at: /mnt/us/apps/weather/config.lua
(created from a template on first run).
--]]--

local Dispatcher      = require("dispatcher")
local InfoMessage     = require("ui/widget/infomessage")
local UIManager       = require("ui/uimanager")
local NetworkMgr      = require("ui/network/manager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local FrameContainer  = require("ui/widget/container/framecontainer")
local CenterContainer = require("ui/widget/container/centercontainer")
local VerticalGroup   = require("ui/widget/verticalgroup")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local TextBoxWidget   = require("ui/widget/textboxwidget")
local Button          = require("ui/widget/button")
local Geom            = require("ui/geometry")
local Font            = require("ui/font")
local Size            = require("ui/size")
local Blitbuffer      = require("ffi/blitbuffer")
local Screen          = require("device").screen
local lfs             = require("libs/libkoreader-lfs")
local logger          = require("logger")
local _               = require("gettext")

local APP_DIR = "/mnt/us/apps/weather"
local CONFIG  = APP_DIR .. "/config.lua"

local DEFAULT_CONFIG = [[-- Weather config. Edit over USB, then reopen the app.
return {
    -- One place to forecast. Find lat/lon from any maps app.
    location = { name = "Springdale, AR", lat = 36.1867, lon = -94.1288 },
}
]]

-- WMO weather code -> label.
local WMO = {
    [0]="Clear", [1]="Mainly clear", [2]="Partly cloudy", [3]="Overcast",
    [45]="Fog", [48]="Rime fog", [51]="Light drizzle", [53]="Drizzle", [55]="Heavy drizzle",
    [56]="Freezing drizzle", [57]="Freezing drizzle",
    [61]="Light rain", [63]="Rain", [65]="Heavy rain", [66]="Freezing rain", [67]="Freezing rain",
    [71]="Light snow", [73]="Snow", [75]="Heavy snow", [77]="Snow grains",
    [80]="Rain showers", [81]="Rain showers", [82]="Violent showers",
    [85]="Snow showers", [86]="Snow showers", [95]="Thunderstorm", [96]="Thunderstorm", [99]="Thunderstorm",
}

-- WMO code -> a monochrome BMP glyph that KOReader's bundled fonts render
-- reliably (color emoji do not).
local WMO_ICON = {
    [0]="☀", [1]="☀", [2]="☁", [3]="☁",
    [45]="☁", [48]="☁",
    [51]="☂", [53]="☂", [55]="☂", [56]="☂", [57]="☂",
    [61]="☂", [63]="☂", [65]="☂", [66]="☂", [67]="☂",
    [80]="☂", [81]="☂", [82]="☂",
    [71]="❄", [73]="❄", [75]="❄", [77]="❄", [85]="❄", [86]="❄",
    [95]="⚡", [96]="⚡", [99]="⚡",
}

-- ---------- helpers ----------------------------------------------------------

local function mkdir_p(path)
    local cur = ""
    for part in path:gmatch("[^/]+") do cur = cur .. "/" .. part; lfs.mkdir(cur) end
end
local function read_file(p) local f=io.open(p,"r"); if not f then return nil end local s=f:read("*a"); f:close(); return s end
local function write_file(p,d) local f=io.open(p,"w"); if not f then return false end f:write(d); f:close(); return true end

-- HTTP GET (HTTPS tolerant of the Kindle's old luasec / skewed clock).
local function http_do(opts)
    local requester
    if opts.url:match("^https://") then
        local ok, m = pcall(require, "ssl.https"); requester = ok and m or require("socket.http")
    else
        requester = require("socket.http")
    end
    local ltn12 = require("ltn12")
    local chunks = {}
    local req = { url=opts.url, method="GET", sink=ltn12.sink.table(chunks) }
    if opts.url:match("^https://") then
        req.protocol = "any"; req.options = "all"; req.verify = "none"
    end
    local ok, code = requester.request(req)
    if not ok then return nil, tostring(code) end
    return table.concat(chunks), code
end

local function round(n) return n and math.floor(n + 0.5) or nil end

-- Fetch current + 7-day forecast. Returns (table) or (nil, reason).
local function fetch_weather(loc)
    if not loc or not loc.lat or not loc.lon then return nil, "no location configured" end
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok or not rapidjson then return nil, "rapidjson unavailable" end
    local url = string.format(
        "https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s"
        .. "&current=temperature_2m,apparent_temperature,weather_code"
        .. "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"
        .. "&temperature_unit=fahrenheit&timezone=auto&timeformat=unixtime&forecast_days=7",
        tostring(loc.lat), tostring(loc.lon))
    local resp, code = http_do{ url = url }
    if not resp then return nil, "download failed (" .. tostring(code) .. ")" end
    local pok, w = pcall(rapidjson.decode, resp)
    if not pok or type(w) ~= "table" then return nil, "bad weather data" end
    local cur = w.current or {}
    local d = w.daily or {}
    local times = d.time or {}
    local days = {}
    for i = 1, #times do
        days[#days + 1] = {
            ts   = times[i],
            code = d.weather_code and d.weather_code[i],
            hi   = d.temperature_2m_max and round(d.temperature_2m_max[i]),
            lo   = d.temperature_2m_min and round(d.temperature_2m_min[i]),
            pop  = d.precipitation_probability_max and d.precipitation_probability_max[i],
        }
    end
    return {
        now   = round(cur.temperature_2m),
        feels = round(cur.apparent_temperature),
        code  = cur.weather_code,
        days  = days,
    }
end

-- ---------- plugin -----------------------------------------------------------

local Weather = WidgetContainer:extend{ name = "weather", is_doc_only = false }

function Weather:loadConfig()
    mkdir_p(APP_DIR)
    if not lfs.attributes(CONFIG, "mode") then write_file(CONFIG, DEFAULT_CONFIG) end
    local chunk = loadfile(CONFIG)
    if not chunk then return nil end
    local ok, cfg = pcall(chunk)
    if not ok or type(cfg) ~= "table" then return nil end
    return cfg
end

-- Return to The Desk (falls through to the file manager if The Desk isn't
-- installed). The Desk keeps itself open underneath, so this is belt-and-braces.
function Weather:returnToDesk()
    UIManager:nextTick(function()
        UIManager:broadcastEvent(require("ui/event"):new("ShowTheDesk"))
    end)
end

function Weather:closeView(keep_desk)
    if self.view then UIManager:close(self.view); self.view = nil end
    if not keep_desk then self:returnToDesk() end
end

-- Build + show the full-screen forecast.
function Weather:showView(loc, data)
    local scr_w, scr_h = Screen:getWidth(), Screen:getHeight()
    local margin = Screen:scaleBySize(28)
    local cw = scr_w - 2 * margin

    local g = VerticalGroup:new{ align = "left" }
    local function add(w) table.insert(g, w) end
    local function gap(px) add(VerticalSpan:new{ width = Screen:scaleBySize(px) }) end

    add(TextBoxWidget:new{ text = loc.name or _("Weather"),
        face = Font:getFace("cfont", 32), bold = true, width = cw })
    add(TextBoxWidget:new{ text = _("Updated ") .. os.date("%I:%M %p"),
        face = Font:getFace("cfont", 16), fgcolor = Blitbuffer.COLOR_DARK_GRAY, width = cw })
    gap(18)

    local icon = WMO_ICON[data.code] or ""
    local now  = data.now and (tostring(data.now) .. "°") or "—"
    add(TextBoxWidget:new{ text = (icon ~= "" and (icon .. "  ") or "") .. now,
        face = Font:getFace("cfont", 50), bold = true, width = cw })
    add(TextBoxWidget:new{ text = WMO[data.code] or _("Weather"),
        face = Font:getFace("cfont", 24), width = cw })
    local sub = {}
    local d1 = data.days[1]
    if d1 and d1.hi then sub[#sub + 1] = string.format(_("High %d°"), d1.hi) end
    if d1 and d1.lo then sub[#sub + 1] = string.format(_("Low %d°"), d1.lo) end
    if data.feels then sub[#sub + 1] = string.format(_("Feels %d°"), data.feels) end
    if #sub > 0 then
        add(TextBoxWidget:new{ text = table.concat(sub, "  ·  "),
            face = Font:getFace("cfont", 18), fgcolor = Blitbuffer.COLOR_DARK_GRAY, width = cw })
    end
    gap(22)

    add(TextBoxWidget:new{ text = _("7-DAY FORECAST"),
        face = Font:getFace("cfont", 16), bold = true, width = cw })
    gap(10)
    local col_day = math.floor(cw * 0.30)
    local col_ico = math.floor(cw * 0.14)
    local col_hl  = math.floor(cw * 0.34)
    local col_pop = cw - col_day - col_ico - col_hl
    local rface = Font:getFace("cfont", 21)
    local gray = Blitbuffer.COLOR_DARK_GRAY
    for i = 1, math.min(#data.days, 7) do
        local dd = data.days[i]
        local label = (i == 1) and _("Today") or os.date("%a", dd.ts)
        local hl = (dd.hi and dd.lo) and string.format("%d° / %d°", dd.hi, dd.lo) or "—"
        local pop = dd.pop and (tostring(dd.pop) .. "%") or ""
        add(HorizontalGroup:new{ align = "center",
            TextBoxWidget:new{ text = label, face = rface, width = col_day },
            TextBoxWidget:new{ text = WMO_ICON[dd.code] or "", face = rface, width = col_ico },
            TextBoxWidget:new{ text = hl, face = rface, width = col_hl },
            TextBoxWidget:new{ text = pop, face = rface, width = col_pop, fgcolor = gray },
        })
        gap(12)
    end

    gap(14)
    local bw = math.floor((cw - Screen:scaleBySize(16)) / 2)
    add(HorizontalGroup:new{ align = "center",
        Button:new{ text = _("Refresh"), width = bw, height = Screen:scaleBySize(48),
            text_font_face = "cfont", text_font_size = 18, radius = Size.radius.window,
            callback = function() self:closeView(true); self:open() end },
        HorizontalSpan:new{ width = Screen:scaleBySize(16) },
        Button:new{ text = _("⌂ Close to The Desk"), width = bw, height = Screen:scaleBySize(48),
            text_font_face = "cfont", text_font_size = 18, radius = Size.radius.window,
            callback = function() self:closeView() end },
    })

    self.view = FrameContainer:new{
        width = scr_w, height = scr_h,
        background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = 0, margin = 0,
        CenterContainer:new{ dimen = Geom:new{ w = scr_w, h = scr_h }, g },
    }
    self.view.covers_fullscreen = true
    UIManager:show(self.view, "full")
end

-- Fetch online (Trapper feedback), then show the view.
function Weather:open()
    NetworkMgr:runWhenOnline(function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local cfg = self:loadConfig()
            local loc = cfg and (cfg.location or (cfg.locations and cfg.locations[1]))
            if not loc then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("No location set. Edit over USB:\n%s"), CONFIG) })
                self:returnToDesk()
                return
            end
            Trapper:info(_("Fetching weather…"))
            local data, err = fetch_weather(loc)
            Trapper:reset()
            if not data then
                UIManager:show(InfoMessage:new{ text = string.format(_("Weather failed: %s"), err or "?") })
                self:returnToDesk()
                return
            end
            self:showView(loc, data)
            logger.info("Weather: shown for", loc.name)
        end)
    end)
end

-- ---------- wiring -----------------------------------------------------------

function Weather:onDispatcherRegisterActions()
    Dispatcher:registerAction("weather_open",
        { category="none", event="ShowWeather", title=_("Weather: open"), general=true })
end

function Weather:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function Weather:addToMainMenu(menu_items)
    menu_items.weather = {
        text = _("Weather"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("Open weather"), callback = function() self:open() end },
            { text = _("Where is my config?"), keep_menu_open = true, callback = function()
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("Config (edit over USB):\n%s"), CONFIG) }) end },
        },
    }
end

function Weather:onShowWeather() self:open(); return true end

return Weather
