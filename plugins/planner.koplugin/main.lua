--[[--
Planner — a single full-screen daily dashboard for today.

Four parts:
  1. Three Big Rocks   — three priority slots, each a checkbox + editable text.
  2. Checklist         — smaller tasks you can add, tick off and delete.
  3. Notes             — a free-text notes area for the day (full-screen editor).
  4. Today's agenda    — events pulled from the SAME calendars the Calendar app
                         uses (/mnt/us/apps/calendar/config.lua), fetched over
                         https, parsed lightweight (SUMMARY + DTSTART) and cached
                         to /mnt/us/apps/planner/agenda_cache.json so it works
                         offline.

Per-day data lives at /mnt/us/apps/planner/days/<YYYY-MM-DD>.json:
    { rocks = {{text,done},{text,done},{text,done}},
      tasks = {{text,done}, ...},
      notes = "..." }
--]]--

local Dispatcher      = require("dispatcher")
local Event           = require("ui/event")
local InfoMessage     = require("ui/widget/infomessage")
local InputDialog     = require("ui/widget/inputdialog")
local ButtonDialog    = require("ui/widget/buttondialog")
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

local APP_DIR     = "/mnt/us/apps/planner"
local DAYS_DIR    = APP_DIR .. "/days"
local AGENDA_CACHE = APP_DIR .. "/agenda_cache.json"
local CAL_CONFIG  = "/mnt/us/apps/calendar/config.lua"
local THEDAILY_CONFIG = "/mnt/us/apps/thedaily/config.lua"  -- reused for weather location
-- Sleep screen: a one-image folder KOReader shows as a "random_image" screensaver.
local LOCK_DIR    = APP_DIR .. "/lockscreen"
local LOCK_IMG    = LOCK_DIR .. "/today.png"

-- Open-Meteo weather_code -> short label
local WX_CODE = {
    [0]="Clear", [1]="Mainly clear", [2]="Partly cloudy", [3]="Overcast",
    [45]="Fog", [48]="Fog", [51]="Drizzle", [53]="Drizzle", [55]="Drizzle",
    [61]="Rain", [63]="Rain", [65]="Heavy rain", [66]="Freezing rain", [67]="Freezing rain",
    [71]="Snow", [73]="Snow", [75]="Heavy snow", [77]="Snow grains",
    [80]="Showers", [81]="Showers", [82]="Heavy showers",
    [85]="Snow showers", [86]="Snow showers", [95]="Thunderstorm",
    [96]="Thunderstorm", [99]="Thunderstorm",
}

local MAX_TASKS_SHOWN = 10   -- keep the dashboard within a screen
local MAX_AGENDA_SHOWN = 8

local Planner = WidgetContainer:extend{ name = "planner", is_doc_only = false }

-- ---------- fs helpers ------------------------------------------------------

local function mkdir_p(path)
    local cur = ""
    for part in path:gmatch("[^/]+") do cur = cur .. "/" .. part; lfs.mkdir(cur) end
end
local function read_file(p)
    local f = io.open(p, "r"); if not f then return nil end
    local s = f:read("*a"); f:close(); return s
end
local function write_file(p, d)
    local f = io.open(p, "w"); if not f then return false end
    f:write(d); f:close(); return true
end

local function json_decode(s)
    if not s or s == "" then return nil end
    local ok, rj = pcall(require, "rapidjson"); if not ok then return nil end
    local pok, t = pcall(rj.decode, s)
    if pok and type(t) == "table" then return t end
    return nil
end
local function json_encode(t)
    local ok, rj = pcall(require, "rapidjson"); if not ok then return nil end
    local pok, s = pcall(rj.encode, t)
    if pok then return s end
    return nil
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
    local req = { url = opts.url, method = opts.method or "GET", headers = opts.headers,
                  sink = ltn12.sink.table(chunks) }
    if opts.body then req.source = ltn12.source.string(opts.body) end
    if opts.url:match("^https://") then
        -- Kindle's old luasec defaults to an outdated TLS protocol + strict cert
        -- verify (also fails when the clock is off); force modern negotiation.
        req.protocol = "any"; req.options = "all"; req.verify = "none"
    end
    local ok, code = requester.request(req)
    if not ok then return nil, tostring(code) end
    return table.concat(chunks), code
end

-- ---------- date helpers ----------------------------------------------------

local function today_key() return os.date("%Y-%m-%d") end

local function start_of_today_ts()
    local t = os.date("*t")
    return os.time{ year = t.year, month = t.month, day = t.day, hour = 0, min = 0, sec = 0 }
end

local WEEKDAY_SHORT = { [0]="Sun", [1]="Mon", [2]="Tue", [3]="Wed", [4]="Thu", [5]="Fri", [6]="Sat" }
local MONTH_SHORT = { "Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec" }

local function fmt_time(h, mi)
    if not h then return "" end
    local ap = (h >= 12) and "p" or "a"
    local hh = h % 12; if hh == 0 then hh = 12 end
    return string.format("%d:%02d%s", hh, mi or 0, ap)
end

-- ---------- ICS parsing (lightweight: SUMMARY + DTSTART) ---------------------

local function ics_unescape(s)
    if not s then return s end
    return (s:gsub("\\[nN]", " "):gsub("\\,", ","):gsub("\\;", ";"):gsub("\\\\", "\\"))
end

-- "20261223", "20261223T093000Z", "20261223T093000" -> date fields (+ timed)
local function parse_dt(val)
    if not val then return nil end
    local y, mo, d = val:match("(%d%d%d%d)(%d%d)(%d%d)")
    if not y then return nil end
    local h, mi = val:match("T(%d%d)(%d%d)")
    return {
        year = tonumber(y), month = tonumber(mo), day = tonumber(d),
        hour = h and tonumber(h) or nil, min = mi and tonumber(mi) or nil,
        timed = h ~= nil,
    }
end

-- returns a flat list of { ts, summary, all_day, hour, min, year, month, day }
local function parse_ics(ics, cal_name)
    local events = {}
    if not ics then return events end
    ics = ics:gsub("\r\n", "\n"):gsub("\r", "\n")
    ics = ics:gsub("\n[ \t]", "")   -- unfold RFC5545 continuation lines

    for block in ics:gmatch("BEGIN:VEVENT(.-)END:VEVENT") do
        local summary, dt, all_day
        for line in block:gmatch("[^\n]+") do
            local name, params, value = line:match("^([A-Za-z%-]+)([^:]*):(.*)$")
            if name then
                name = name:upper()
                if name == "SUMMARY" then
                    summary = ics_unescape(value)
                elseif name == "DTSTART" then
                    dt = parse_dt(value)
                    if dt then
                        all_day = (not dt.timed) or (params:find("VALUE=DATE", 1, true) ~= nil)
                    end
                end
            end
        end
        if dt and dt.year then
            summary = (summary and summary ~= "") and summary or _("(untitled)")
            local ts = os.time{ year = dt.year, month = dt.month, day = dt.day,
                                hour = dt.hour or 12, min = dt.min or 0, sec = 0 }
            events[#events + 1] = {
                ts = ts, summary = summary, all_day = all_day,
                hour = dt.hour, min = dt.min,
                year = dt.year, month = dt.month, day = dt.day,
                calendar = cal_name,
            }
        end
    end
    return events
end

local function load_calendar_config()
    if lfs.attributes(CAL_CONFIG, "mode") ~= "file" then return nil end
    local chunk = loadfile(CAL_CONFIG)
    if not chunk then return nil end
    local ok, cfg = pcall(chunk)
    if ok and type(cfg) == "table" then return cfg end
    return nil
end

-- first configured location from The Daily (for weather); nil if none
local function first_location()
    if lfs.attributes(THEDAILY_CONFIG, "mode") ~= "file" then return nil end
    local chunk = loadfile(THEDAILY_CONFIG); if not chunk then return nil end
    local ok, cfg = pcall(chunk)
    if ok and type(cfg) == "table" and type(cfg.locations) == "table" then
        return cfg.locations[1]
    end
    return nil
end

-- ---------- per-day data -----------------------------------------------------

local function blank_day()
    return {
        rocks = { { text = "", done = false }, { text = "", done = false }, { text = "", done = false } },
        tasks = {},
        notes = "",
    }
end

function Planner:dayPath(key)
    return DAYS_DIR .. "/" .. (key or self.date_key) .. ".json"
end

function Planner:loadDay()
    mkdir_p(DAYS_DIR)
    self.date_key = today_key()
    local data = json_decode(read_file(self:dayPath()))
    if not data then
        self.data = blank_day()
        return
    end
    -- normalize shape so later code never hits nils
    data.rocks = data.rocks or {}
    for ri = 1, 3 do
        if type(data.rocks[ri]) ~= "table" then data.rocks[ri] = { text = "", done = false } end
        data.rocks[ri].text = data.rocks[ri].text or ""
        data.rocks[ri].done = data.rocks[ri].done == true
    end
    if type(data.tasks) ~= "table" then data.tasks = {} end
    local clean_tasks = {}
    for ti = 1, #data.tasks do
        local t = data.tasks[ti]
        if type(t) == "table" and t.text then
            clean_tasks[#clean_tasks + 1] = { text = tostring(t.text), done = t.done == true }
        end
    end
    data.tasks = clean_tasks
    data.notes = (type(data.notes) == "string") and data.notes or ""
    self.data = data
end

function Planner:saveDay()
    if not self.data then return end
    mkdir_p(DAYS_DIR)
    local s = json_encode(self.data)
    if s then write_file(self:dayPath(), s) end
end

-- ---------- agenda cache -----------------------------------------------------

function Planner:loadAgendaCache()
    local cached = json_decode(read_file(AGENDA_CACHE))
    if cached and type(cached.events) == "table" then
        self.agenda = cached.events
        self.agenda_fetched = cached.fetched_at
        self.weather_text = cached.weather_text
    else
        self.agenda = self.agenda or {}
    end
end

function Planner:saveAgendaCache(events)
    mkdir_p(APP_DIR)
    local s = json_encode({ fetched_at = os.time(), events = events,
                            weather_text = self.weather_text })
    if s then write_file(AGENDA_CACHE, s) end
end

-- fetch current conditions from Open-Meteo (no key) for The Daily's first location
function Planner:fetchWeather()
    local loc = first_location()
    if not loc or not loc.lat or not loc.lon then return end
    local url = string.format(
        "https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s"
        .. "&current=temperature_2m,weather_code&temperature_unit=fahrenheit&timezone=auto",
        tostring(loc.lat), tostring(loc.lon))
    local body = http_do{ url = url }
    if not body then return end
    local j = json_decode(body)
    if j and j.current and j.current.temperature_2m then
        local temp = math.floor(j.current.temperature_2m + 0.5)
        local desc = WX_CODE[j.current.weather_code or -1]
        local place = loc.name or ""
        self.weather_text = string.format("%s%d\xC2\xB0F%s",
            place ~= "" and (place .. "  ") or "", temp,
            desc and ("  " .. desc) or "")
    end
end

-- upcoming events from a flat list, today onward, soonest first, capped
local function upcoming_from(events, limit)
    local floor_ts = start_of_today_ts()
    local out = {}
    for ei = 1, #events do
        local e = events[ei]
        if e.ts and e.ts >= floor_ts then out[#out + 1] = e end
    end
    table.sort(out, function(a, b)
        if a.ts ~= b.ts then return a.ts < b.ts end
        return (a.summary or "") < (b.summary or "")
    end)
    local capped = {}
    for ci = 1, math.min(limit, #out) do capped[ci] = out[ci] end
    return capped
end

function Planner:fetchAgenda()
    NetworkMgr:runWhenOnline(function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local cfg = load_calendar_config()
            if not cfg or type(cfg.calendars) ~= "table" or #cfg.calendars == 0 then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("No calendar configured.\nAdd ICS URLs in the Calendar app's config:\n%s"), CAL_CONFIG) })
                return
            end
            local all = {}
            for ci = 1, #cfg.calendars do
                local cal = cfg.calendars[ci]
                local url = (cal.url or ""):gsub("^webcal://", "https://")
                if url ~= "" then
                    Trapper:info(string.format(_("Fetching %s (%d/%d)…"),
                        cal.name or _("calendar"), ci, #cfg.calendars))
                    local body = http_do{ url = url }
                    if body then
                        local parsed = parse_ics(body, cal.name)
                        for pi = 1, #parsed do all[#all + 1] = parsed[pi] end
                    end
                end
            end
            local upcoming = upcoming_from(all, MAX_AGENDA_SHOWN)
            self.agenda = upcoming
            self.agenda_fetched = os.time()
            Trapper:info(_("Fetching weather…"))
            pcall(function() self:fetchWeather() end)
            self:saveAgendaCache(upcoming)
            Trapper:reset()
            logger.info("Planner: agenda refreshed,", #upcoming, "upcoming events")
            self:refreshView()
            pcall(function() self:renderLockImage(LOCK_IMG) end)
        end)
    end)
end

-- a compact agenda string for the dashboard
function Planner:agendaLines()
    local evs = upcoming_from(self.agenda or {}, MAX_AGENDA_SHOWN)
    if #evs == 0 then
        if lfs.attributes(CAL_CONFIG, "mode") ~= "file" then
            return _("No calendar configured — set ICS URLs in the Calendar app.")
        end
        return _("No upcoming events (tap Refresh agenda to fetch).")
    end
    local floor_ts = start_of_today_ts()
    local lines = {}
    for ei = 1, #evs do
        local e = evs[ei]
        local day_prefix
        if e.ts >= floor_ts and e.ts < floor_ts + 86400 then
            day_prefix = ""  -- today: just the time
        else
            local t = os.date("*t", e.ts)
            day_prefix = string.format("%s %s %d  ", WEEKDAY_SHORT[t.wday - 1], MONTH_SHORT[t.month], t.day)
        end
        local when = e.all_day and _("all-day") or fmt_time(e.hour, e.min)
        lines[#lines + 1] = string.format("%s%-8s %s", day_prefix, when, e.summary or "")
    end
    return table.concat(lines, "\n")
end

-- ---------- sleep screen (rendered on each sleep) ---------------------------

-- Is the Planner sleep screen currently the device screensaver?
function Planner:isLockEnabled()
    return G_reader_settings
        and G_reader_settings:readSetting("screensaver_type") == "random_image"
        and G_reader_settings:readSetting("screensaver_dir") == LOCK_DIR
end

function Planner:enableLock()
    mkdir_p(LOCK_DIR)
    G_reader_settings:saveSetting("screensaver_type", "random_image")
    G_reader_settings:saveSetting("screensaver_dir", LOCK_DIR)
    G_reader_settings:saveSetting("screensaver_stretch_images", false)
    G_reader_settings:saveSetting("screensaver_img_background", "white")
    G_reader_settings:saveSetting("screensaver_show_message", false)
    G_reader_settings:flush()
    pcall(function() self:renderLockImage(LOCK_IMG) end)
end

function Planner:disableLock()
    G_reader_settings:saveSetting("screensaver_type", "disable")
    G_reader_settings:flush()
end

-- Compose the dashboard into an offscreen buffer and write it as the lock PNG.
-- Uses only local/cached data (no network) so it is safe to call during suspend.
function Planner:renderLockImage(path)
    if not self.data then self:loadDay() end
    if not self.agenda then self:loadAgendaCache() end
    mkdir_p(LOCK_DIR)

    local w, h = Screen:getWidth(), Screen:getHeight()
    local margin = Screen:scaleBySize(44)
    local inner = w - 2 * margin
    local VG = VerticalGroup:new{ align = "left" }
    local function sp(px) table.insert(VG, VerticalSpan:new{ width = Screen:scaleBySize(px) }) end
    local function line(text, size, bold, gray)
        table.insert(VG, TextBoxWidget:new{
            text = text, face = Font:getFace("cfont", size), bold = bold or false,
            width = inner, alignment = "left",
            fgcolor = gray and Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK })
    end

    line(os.date("%A"), 40, true)
    line(os.date("%B %d, %Y"), 22, false, true)
    if self.weather_text and self.weather_text ~= "" then sp(6); line(self.weather_text, 22, false) end
    sp(26)

    line(_("Big Rocks"), 20, true, true); sp(6)
    for ri = 1, 3 do
        local r = self.data.rocks[ri] or { text = "", done = false }
        local has = (r.text or ""):gsub("%s", "") ~= ""
        line((r.done and "[x]  " or "[ ]  ") .. (has and r.text or "—"), 25, false)
        sp(5)
    end
    sp(18)

    local tasks = self.data.tasks or {}
    if #tasks > 0 then
        line(_("Checklist"), 20, true, true); sp(6)
        for ti = 1, math.min(#tasks, MAX_TASKS_SHOWN) do
            local t = tasks[ti]
            line((t.done and "[x]  " or "[ ]  ") .. (t.text or ""), 22, false); sp(3)
        end
        if #tasks > MAX_TASKS_SHOWN then
            line(string.format(_("…and %d more"), #tasks - MAX_TASKS_SHOWN), 16, false, true)
        end
        sp(18)
    end

    line(_("Today & Upcoming"), 20, true, true); sp(6)
    line(self:agendaLines(), 21, false)

    local notes = (self.data.notes or ""):gsub("%s+", " "):gsub("^%s+", "")
    if notes ~= "" then
        sp(18); line(_("Notes"), 20, true, true); sp(6)
        if #notes > 260 then notes = notes:sub(1, 260) .. "…" end
        line(notes, 20, false)
    end

    local frame = FrameContainer:new{
        width = w, height = h, background = Blitbuffer.COLOR_WHITE,
        bordersize = 0, padding = margin, margin = 0, VG }

    local ok = false
    local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BB8)
    if bb then
        bb:fill(Blitbuffer.COLOR_WHITE)
        pcall(function() frame:paintTo(bb, 0, 0) end)
        if bb.writePNG then ok = pcall(function() bb:writePNG(path) end) end
        pcall(function() bb:free() end)
    end
    pcall(function() frame:free() end)
    return ok
end

-- Rebuild the sleep image on every suspend (only when enabled).
function Planner:onSuspend()
    if self:isLockEnabled() then
        pcall(function() self:renderLockImage(LOCK_IMG) end)
    end
end

-- ---------- editors ----------------------------------------------------------

function Planner:editRock(idx)
    local rock = self.data.rocks[idx]
    local dialog
    dialog = InputDialog:new{
        title = string.format(_("Big rock #%d"), idx),
        input = rock.text or "",
        input_hint = _("What's the priority?"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local text = dialog:getInputText() or ""
                UIManager:close(dialog)
                self.data.rocks[idx].text = text
                if text:gsub("%s", "") == "" then self.data.rocks[idx].done = false end
                self:saveDay()
                self:refreshView()
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function Planner:toggleRock(idx)
    local rock = self.data.rocks[idx]
    if not rock or rock.text:gsub("%s", "") == "" then
        self:editRock(idx)  -- empty slot: tapping the box just opens the editor
        return
    end
    rock.done = not rock.done
    self:saveDay()
    self:refreshView()
end

function Planner:addTask()
    local dialog
    dialog = InputDialog:new{
        title = _("Add task"),
        input = "",
        input_hint = _("New task…"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Add"), is_enter_default = true, callback = function()
                local text = dialog:getInputText() or ""
                UIManager:close(dialog)
                if text:gsub("%s", "") ~= "" then
                    self.data.tasks[#self.data.tasks + 1] = { text = text, done = false }
                    self:saveDay()
                    self:refreshView()
                end
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function Planner:toggleTask(idx)
    local t = self.data.tasks[idx]
    if not t then return end
    t.done = not t.done
    self:saveDay()
    self:refreshView()
end

function Planner:editTask(idx)
    local t = self.data.tasks[idx]
    if not t then return end
    local dialog
    dialog = InputDialog:new{
        title = _("Edit task"),
        input = t.text or "",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local text = dialog:getInputText() or ""
                UIManager:close(dialog)
                if text:gsub("%s", "") == "" then
                    table.remove(self.data.tasks, idx)
                else
                    self.data.tasks[idx].text = text
                end
                self:saveDay()
                self:refreshView()
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function Planner:taskMenu(idx)
    local t = self.data.tasks[idx]
    if not t then return end
    local dialog
    dialog = ButtonDialog:new{
        title = t.text or "",
        buttons = {
            {{ text = _("Edit"), callback = function()
                UIManager:close(dialog); self:editTask(idx)
            end }},
            {{ text = _("Delete"), callback = function()
                UIManager:close(dialog)
                table.remove(self.data.tasks, idx)
                self:saveDay()
                self:refreshView()
            end }},
            {{ text = _("Cancel"), callback = function() UIManager:close(dialog) end }},
        },
    }
    UIManager:show(dialog)
end

function Planner:editNotes()
    local dialog
    dialog = InputDialog:new{
        title = _("Notes for today"),
        input = self.data.notes or "",
        input_hint = _("Type your notes…"),
        allow_newline = true,
        fullscreen = true,
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local text = dialog:getInputText() or ""
                UIManager:close(dialog)
                self.data.notes = text
                self:saveDay()
                self:refreshView()
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

-- ---------- dashboard --------------------------------------------------------

function Planner:closeView()
    if self.view then UIManager:close(self.view); self.view = nil end
    -- keep the sleep screen current with any edits just made
    if self:isLockEnabled() then pcall(function() self:renderLockImage(LOCK_IMG) end) end
    -- return to The Desk home screen (falls through to file manager if not installed)
    UIManager:nextTick(function()
        UIManager:broadcastEvent(Event:new("ShowTheDesk"))
    end)
end

-- small section label
function Planner:sectionLabel(text, w)
    return TextBoxWidget:new{
        text = text, face = Font:getFace("cfont", 20), bold = true,
        alignment = "left", width = w,
    }
end

-- a plain tappable button
function Planner:btn(label, w, cb, hold_cb)
    return Button:new{
        text = label, width = w, align = "center",
        bordersize = Size.border.window, radius = Size.radius.window,
        margin = 0, padding = Size.padding.default,
        text_font_face = "cfont", text_font_size = 18,
        callback = cb, hold_callback = hold_cb,
    }
end

-- one row: a checkbox button + a left-aligned text button
function Planner:checkRow(checked, label, box_w, text_w, h, on_box, on_text, on_hold)
    local box = Button:new{
        text = checked and "[x]" or "[ ]",
        width = box_w, height = h, align = "center",
        bordersize = Size.border.default, radius = 0, margin = 0, padding = 0,
        text_font_face = "cfont", text_font_size = 20, text_font_bold = true,
        callback = on_box,
    }
    local txt = Button:new{
        text = label, width = text_w, height = h, align = "left",
        bordersize = Size.border.default, radius = 0, margin = 0,
        padding = Size.padding.default,
        text_font_face = "cfont", text_font_size = 18,
        callback = on_text, hold_callback = on_hold,
    }
    return HorizontalGroup:new{ align = "center",
        box, HorizontalSpan:new{ width = Screen:scaleBySize(6) }, txt }
end

function Planner:buildContent(inner_w)
    local gap = Screen:scaleBySize(8)
    local row_h = Screen:scaleBySize(52)
    local box_w = Screen:scaleBySize(70)
    local text_w = inner_w - box_w - Screen:scaleBySize(6)

    local content = VerticalGroup:new{ align = "left" }

    -- header
    table.insert(content, TextBoxWidget:new{
        text = os.date("%A, %b %d"), face = Font:getFace("cfont", 30), bold = true,
        alignment = "center", width = inner_w,
    })
    table.insert(content, VerticalSpan:new{ width = Screen:scaleBySize(14) })

    -- 1. Big Rocks
    table.insert(content, self:sectionLabel(_("Big Rocks"), inner_w))
    table.insert(content, VerticalSpan:new{ width = Screen:scaleBySize(4) })
    for ri = 1, 3 do
        local rock = self.data.rocks[ri]
        local has_text = rock.text:gsub("%s", "") ~= ""
        local label = has_text and rock.text or string.format(_("Tap to set big rock #%d"), ri)
        local idx = ri
        table.insert(content, self:checkRow(rock.done, label, box_w, text_w, row_h,
            function() self:toggleRock(idx) end,
            function() self:editRock(idx) end,
            nil))
        table.insert(content, VerticalSpan:new{ width = Screen:scaleBySize(4) })
    end
    table.insert(content, VerticalSpan:new{ width = gap })

    -- 2. Today's agenda
    table.insert(content, self:sectionLabel(_("Today"), inner_w))
    table.insert(content, VerticalSpan:new{ width = Screen:scaleBySize(2) })
    table.insert(content, TextBoxWidget:new{
        text = self:agendaLines(), face = Font:getFace("cfont", 16),
        alignment = "left", width = inner_w,
    })
    table.insert(content, VerticalSpan:new{ width = gap })

    -- 3. Checklist
    table.insert(content, self:sectionLabel(_("Checklist"), inner_w))
    table.insert(content, VerticalSpan:new{ width = Screen:scaleBySize(4) })
    local task_row_h = Screen:scaleBySize(44)
    local shown = math.min(#self.data.tasks, MAX_TASKS_SHOWN)
    for ti = 1, shown do
        local t = self.data.tasks[ti]
        local idx = ti
        table.insert(content, self:checkRow(t.done, t.text, box_w, text_w, task_row_h,
            function() self:toggleTask(idx) end,
            function() self:toggleTask(idx) end,
            function() self:taskMenu(idx) end))
        table.insert(content, VerticalSpan:new{ width = Screen:scaleBySize(3) })
    end
    if #self.data.tasks > MAX_TASKS_SHOWN then
        table.insert(content, TextBoxWidget:new{
            text = string.format(_("…and %d more"), #self.data.tasks - MAX_TASKS_SHOWN),
            face = Font:getFace("cfont", 14), alignment = "left", width = inner_w,
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        })
    end
    table.insert(content, VerticalSpan:new{ width = Screen:scaleBySize(4) })
    table.insert(content, self:btn(_("Add task"), inner_w, function() self:addTask() end))
    table.insert(content, VerticalSpan:new{ width = gap })

    -- 4. Notes
    table.insert(content, self:sectionLabel(_("Notes"), inner_w))
    table.insert(content, VerticalSpan:new{ width = Screen:scaleBySize(2) })
    local preview = (self.data.notes or ""):gsub("%s+", " "):gsub("^%s+", "")
    if preview == "" then preview = _("(no notes yet)") end
    if #preview > 140 then preview = preview:sub(1, 140) .. "…" end
    table.insert(content, TextBoxWidget:new{
        text = preview, face = Font:getFace("cfont", 16), alignment = "left", width = inner_w,
    })
    table.insert(content, VerticalSpan:new{ width = Screen:scaleBySize(4) })
    table.insert(content, self:btn(_("Edit notes"), inner_w, function() self:editNotes() end))
    table.insert(content, VerticalSpan:new{ width = gap })

    -- footer actions
    local bw = math.floor((inner_w - gap) / 2)
    table.insert(content, HorizontalGroup:new{ align = "center",
        self:btn(_("Refresh agenda"), bw, function() self:fetchAgenda() end),
        HorizontalSpan:new{ width = gap },
        self:btn(_("Close"), bw, function() self:closeView() end),
    })

    return content
end

function Planner:refreshView()
    if not self.view then return end
    self:closeView()
    self:openPlanner()
end

function Planner:openPlanner()
    self:loadDay()
    if not self.agenda then self:loadAgendaCache() end

    local scr_w, scr_h = Screen:getWidth(), Screen:getHeight()
    local margin = Screen:scaleBySize(22)
    local inner_w = scr_w - 2 * margin

    local content = self:buildContent(inner_w)

    self.view = FrameContainer:new{
        width = scr_w, height = scr_h,
        background = Blitbuffer.COLOR_WHITE, bordersize = 0,
        padding = margin, margin = 0,
        CenterContainer:new{ dimen = Geom:new{ w = inner_w, h = scr_h - 2 * margin }, content },
    }
    self.view.covers_fullscreen = true
    UIManager:show(self.view, "full")
end

-- ---------- wiring -----------------------------------------------------------

function Planner:onDispatcherRegisterActions()
    Dispatcher:registerAction("planner_open",
        { category = "none", event = "PlannerOpen", title = _("Planner: open"), general = true })
end

function Planner:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function Planner:addToMainMenu(menu_items)
    menu_items.planner = {
        text = _("Planner"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Open Planner"),
                callback = function() self:openPlanner() end,
            },
            {
                text = _("Show today's plan as sleep screen"),
                checked_func = function() return self:isLockEnabled() end,
                callback = function()
                    if self:isLockEnabled() then
                        self:disableLock()
                        UIManager:show(InfoMessage:new{ text = _("Sleep screen turned off.") })
                    else
                        self:enableLock()
                        UIManager:show(InfoMessage:new{ text = _(
                            "Your plan will show when the Kindle sleeps, refreshed each time.") })
                    end
                end,
            },
        },
    }
end

-- The Desk's Sleep tile asks us to refresh the sleep image just before suspend.
function Planner:onPlannerRenderLock()
    if self:isLockEnabled() then
        pcall(function() self:renderLockImage(LOCK_IMG) end)
    end
    return true
end

function Planner:onPlannerOpen()
    self:openPlanner()
    return true
end

return Planner
