--[[--
Calendar — subscribe to ICS calendar feeds over HTTPS and read them on the
Kindle as a month grid or an upcoming-agenda list. No server: the device fetches
the .ics URLs directly.

Config lives on the device at: /mnt/us/apps/calendar/config.lua
(created from a template on first run). Shape:

    return {
        calendars = {
            { name = "Personal", url = "https://calendar.google.com/.../basic.ics" },
        },
        weeks_ahead = 4,
    }

Google Calendar: Settings > "Secret address in iCal format". webcal:// URLs are
accepted (rewritten to https://).
--]]--

local Dispatcher      = require("dispatcher")
local InfoMessage     = require("ui/widget/infomessage")
local TextViewer      = require("ui/widget/textviewer")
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
local TextWidget      = require("ui/widget/textwidget")
local OverlapGroup    = require("ui/widget/overlapgroup")
local Button          = require("ui/widget/button")
local Geom            = require("ui/geometry")
local Font            = require("ui/font")
local Size            = require("ui/size")
local Blitbuffer      = require("ffi/blitbuffer")
local Screen          = require("device").screen
local lfs             = require("libs/libkoreader-lfs")
local logger          = require("logger")
local _               = require("gettext")

local APP_DIR = "/mnt/us/apps/calendar"
local CONFIG  = APP_DIR .. "/config.lua"

local DEFAULT_CONFIG = [[-- Calendar config. Edit over USB, then Refresh from the menu.
return {
    -- One entry per subscribed calendar. Each is a public/secret .ics URL.
    -- Google Calendar: Settings > "Secret address in iCal format".
    calendars = {
        -- { name = "Personal", url = "https://calendar.google.com/calendar/ical/XXXX/basic.ics" },
        -- { name = "Work",     url = "webcal://example.com/work.ics" },
    },
    weeks_ahead = 4,   -- how far ahead the agenda looks
}
]]

local Calendar = WidgetContainer:extend{ name = "calendar", is_doc_only = false }

-- ---------- fs helpers ------------------------------------------------------

local function mkdir_p(path)
    local cur = ""
    for part in path:gmatch("[^/]+") do cur = cur .. "/" .. part; lfs.mkdir(cur) end
end
local function write_file(p, d) local f = io.open(p, "w"); if not f then return false end f:write(d); f:close(); return true end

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
    local ok, code = requester.request(req)
    if not ok then return nil, tostring(code) end
    return table.concat(chunks), code
end

-- ---------- date helpers ----------------------------------------------------

local WEEKDAY_SHORT = { [0]="Sun", [1]="Mon", [2]="Tue", [3]="Wed", [4]="Thu", [5]="Fri", [6]="Sat" }
local MONTH_NAME = { "January", "February", "March", "April", "May", "June",
                     "July", "August", "September", "October", "November", "December" }

-- timestamp for a wall-clock date table (noon to dodge DST edges for day math)
local function dt_to_ts(dt)
    return os.time{ year = dt.year, month = dt.month, day = dt.day,
                    hour = dt.hour or 12, min = dt.min or 0, sec = 0 }
end

local function days_in_month(y, m)
    -- day 0 of the next month is the last day of this month
    return tonumber(os.date("%d", os.time{ year = y, month = m + 1, day = 0, hour = 12 }))
end

-- 0=Sunday .. 6=Saturday for the 1st of the month
local function first_weekday(y, m)
    return tonumber(os.date("%w", os.time{ year = y, month = m, day = 1, hour = 12 }))
end

local function fmt_time(h, mi)
    if not h then return "" end
    local ap = (h >= 12) and "p" or "a"
    local hh = h % 12; if hh == 0 then hh = 12 end
    return string.format("%d:%02d%s", hh, mi or 0, ap)
end

-- ---------- ICS parsing -----------------------------------------------------

local function unescape(s)
    if not s then return s end
    return (s:gsub("\\[nN]", "\n"):gsub("\\,", ","):gsub("\\;", ";"):gsub("\\\\", "\\"))
end

-- "20261222", "20261222T093000Z", "20261222T093000" -> date table (+ timed flag)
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

-- RRULE string -> { freq, interval, count, until_ts, complex }
local function parse_rrule(s)
    if not s or s == "" then return nil end
    local r = {}
    for k, v in s:gmatch("([A-Z]+)=([^;]+)") do
        if k == "FREQ" then r.freq = v
        elseif k == "INTERVAL" then r.interval = tonumber(v)
        elseif k == "COUNT" then r.count = tonumber(v)
        elseif k == "UNTIL" then
            local dt = parse_dt(v); if dt then r.until_ts = dt_to_ts(dt) end
        elseif k == "BYDAY" or k == "BYMONTHDAY" or k == "BYSETPOS"
            or k == "BYMONTH" or k == "BYWEEKNO" or k == "BYYEARDAY" or k == "BYDAYOFYEAR" then
            r.complex = true
        end
    end
    if r.freq ~= "DAILY" and r.freq ~= "WEEKLY" and r.freq ~= "MONTHLY" then
        r.complex = true
    end
    return r
end

-- Unfold RFC5545 continuation lines, split VEVENT blocks, return event records.
local function parse_ics(ics, cal_name)
    local events = {}
    if not ics then return events end
    ics = ics:gsub("\r\n", "\n"):gsub("\r", "\n")
    ics = ics:gsub("\n[ \t]", "")   -- a line starting with space/tab continues the previous one

    for block in ics:gmatch("BEGIN:VEVENT(.-)END:VEVENT") do
        local ev = { calendar = cal_name }
        for line in block:gmatch("[^\n]+") do
            local name, params, value = line:match("^([A-Za-z%-]+)([^:]*):(.*)$")
            if name then
                name = name:upper()
                if name == "SUMMARY" then
                    ev.summary = unescape(value)
                elseif name == "LOCATION" then
                    ev.location = unescape(value)
                elseif name == "DTSTART" then
                    local dt = parse_dt(value)
                    if dt then
                        ev.year, ev.month, ev.day = dt.year, dt.month, dt.day
                        ev.hour, ev.min = dt.hour, dt.min
                        ev.all_day = (not dt.timed) or params:find("VALUE=DATE", 1, true) ~= nil
                    end
                elseif name == "RRULE" then
                    ev.rrule = parse_rrule(value)
                end
            end
        end
        if ev.year and ev.summary then
            ev.summary = ev.summary ~= "" and ev.summary or _("(untitled)")
            events[#events + 1] = ev
        end
    end
    return events
end

-- ---------- occurrence expansion --------------------------------------------

-- Append every occurrence of `ev` falling in [from_ts, to_ts] to `out`.
-- Simple DAILY / WEEKLY / MONTHLY with optional COUNT or UNTIL are expanded;
-- anything else (no rrule, or a complex one) contributes only its DTSTART.
local function expand_event(ev, from_ts, to_ts, out)
    local function emit(y, m, d, recurring)
        out[#out + 1] = {
            ts = dt_to_ts{ year = y, month = m, day = d, hour = ev.hour, min = ev.min },
            year = y, month = m, day = d,
            hour = ev.hour, min = ev.min, all_day = ev.all_day,
            summary = ev.summary, location = ev.location, recurring = recurring,
        }
    end

    local r = ev.rrule
    if not r or r.complex or not r.freq then
        local ts = dt_to_ts{ year = ev.year, month = ev.month, day = ev.day, hour = ev.hour, min = ev.min }
        if ts >= from_ts and ts <= to_ts then emit(ev.year, ev.month, ev.day, r ~= nil) end
        return
    end

    local interval = r.interval or 1
    local cur = { year = ev.year, month = ev.month, day = ev.day }
    local n = 0
    for _iter = 1, 1000 do
        if r.count and n >= r.count then break end
        local ts = dt_to_ts{ year = cur.year, month = cur.month, day = cur.day, hour = ev.hour, min = ev.min }
        if r.until_ts and ts > r.until_ts then break end
        if ts > to_ts then break end
        if ts >= from_ts then emit(cur.year, cur.month, cur.day, true) end
        n = n + 1
        if r.freq == "DAILY" then cur.day = cur.day + interval
        elseif r.freq == "WEEKLY" then cur.day = cur.day + 7 * interval
        else cur.month = cur.month + interval end   -- MONTHLY
        -- normalize overflow back into a real calendar date
        local nd = os.date("*t", os.time{ year = cur.year, month = cur.month, day = cur.day, hour = 12 })
        cur.year, cur.month, cur.day = nd.year, nd.month, nd.day
    end
end

local function collect(events, from_ts, to_ts)
    local out = {}
    for ei = 1, #events do expand_event(events[ei], from_ts, to_ts, out) end
    table.sort(out, function(a, b)
        if a.all_day ~= b.all_day then return a.all_day end   -- all-day first within a day
        return a.ts < b.ts
    end)
    return out
end

-- ---------- config ----------------------------------------------------------

function Calendar:loadConfig()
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

-- ---------- fetch ------------------------------------------------------------

function Calendar:fetchAll(cfg)
    local Trapper = require("ui/trapper")
    local events = {}
    local cals = cfg.calendars or {}
    for ci = 1, #cals do
        local cal = cals[ci]
        local url = cal.url or ""
        url = url:gsub("^webcal://", "https://")
        if url ~= "" then
            Trapper:info(string.format(_("Fetching %s (%d/%d)…"), cal.name or _("calendar"), ci, #cals))
            local body = http_do{ url = url }
            if body then
                local parsed = parse_ics(body, cal.name)
                for pi = 1, #parsed do events[#events + 1] = parsed[pi] end
            end
        end
    end
    return events
end

-- ---------- agenda / day views (TextViewer) ---------------------------------

function Calendar:dayHeader(ts)
    local t = os.date("*t", ts)
    return string.format("%s %s %d", WEEKDAY_SHORT[t.wday - 1], MONTH_NAME[t.month]:sub(1, 3), t.day)
end

local function occ_line(o)
    local when = o.all_day and _("all-day") or fmt_time(o.hour, o.min)
    local line = string.format("  %-8s %s", when, o.summary or "")
    if o.recurring then line = line .. " (repeats)" end
    if o.location and o.location ~= "" then line = line .. "\n           @ " .. o.location end
    return line
end

function Calendar:showAgenda()
    if not self.events or #self.events == 0 then
        UIManager:show(InfoMessage:new{ text = _("No events. Add a calendar to your config, then Refresh.") })
        return
    end
    local weeks = tonumber(self.weeks_ahead) or 4
    local now = os.time()
    local today = os.date("*t", now)
    local from = os.time{ year = today.year, month = today.month, day = today.day, hour = 0, min = 0 }
    local to = from + weeks * 7 * 86400
    local occ = collect(self.events, from, to)

    local lines, last_key = {}, nil
    for oi = 1, #occ do
        local o = occ[oi]
        local key = string.format("%04d%02d%02d", o.year, o.month, o.day)
        if key ~= last_key then
            if last_key then lines[#lines + 1] = "" end
            lines[#lines + 1] = self:dayHeader(o.ts)
            last_key = key
        end
        lines[#lines + 1] = occ_line(o)
    end
    local text = (#lines > 0) and table.concat(lines, "\n")
        or string.format(_("No events in the next %d weeks."), weeks)

    UIManager:show(TextViewer:new{
        title = string.format(_("Agenda — next %d weeks"), weeks),
        text = text,
    })
end

function Calendar:showDay(y, m, d)
    local from = os.time{ year = y, month = m, day = d, hour = 0, min = 0 }
    local to = os.time{ year = y, month = m, day = d, hour = 23, min = 59 }
    local occ = collect(self.events or {}, from, to)
    local lines = {}
    for oi = 1, #occ do lines[#lines + 1] = occ_line(occ[oi]) end
    local text = (#lines > 0) and table.concat(lines, "\n") or _("No events.")
    UIManager:show(TextViewer:new{
        title = string.format("%s %d, %d", MONTH_NAME[m], d, y),
        text = text,
    })
end

-- ---------- month grid (full-screen) ----------------------------------------

function Calendar:closeView()
    if self.view then UIManager:close(self.view); self.view = nil end
    -- return to The Desk home screen (falls through to file manager if not installed)
    UIManager:nextTick(function()
        UIManager:broadcastEvent(require("ui/event"):new("ShowTheDesk"))
    end)
end

function Calendar:makeButton(label, w, enabled, cb)
    return Button:new{
        text = label, width = w, align = "center",
        bordersize = Size.border.window, radius = Size.radius.window,
        margin = 0, padding = Size.padding.default,
        text_font_face = "cfont", text_font_size = 18,
        enabled = enabled ~= false, callback = cb,
    }
end

function Calendar:makeDayCell(y, m, day, count, is_today, w, h)
    -- Empty leading/trailing cell: a blank bordered box keeps the grid aligned.
    if day <= 0 then
        return Button:new{
            text = "", width = w, height = h,
            bordersize = Size.border.default, radius = 0, margin = 0, padding = 0,
            enabled = false,
        }
    end

    local pad = Screen:scaleBySize(5)

    -- Full-cell tappable background (border only; today gets a thick border).
    local bg = Button:new{
        text = "", width = w, height = h, align = "center",
        bordersize = is_today and Screen:scaleBySize(3) or Size.border.default,
        radius = 0, margin = 0, padding = 0,
        callback = function() self:showDay(y, m, day) end,
    }

    -- Date number pinned to the TOP-LEFT corner.
    local num = TextWidget:new{
        text = tostring(day),
        face = Font:getFace("cfont", is_today and 21 or 18),
        bold = is_today,
    }
    num.overlap_offset = { pad, pad }

    local children = { dimen = Geom:new{ w = w, h = h }, bg, num }

    -- Event indicator pinned to the BOTTOM-LEFT: up to 3 dots, else "•N".
    if count and count > 0 then
        local marker = (count <= 3) and string.rep("•", count) or ("•" .. count)
        local dots = TextWidget:new{ text = marker, face = Font:getFace("cfont", 16) }
        dots.overlap_offset = { pad, h - Screen:scaleBySize(23) }
        table.insert(children, dots)
    end

    return OverlapGroup:new(children)
end

function Calendar:showMonth(y, m)
    self:closeView()
    local now = os.date("*t")
    y = y or now.year
    m = m or now.month
    self.view_year, self.view_month = y, m

    local scr_w, scr_h = Screen:getWidth(), Screen:getHeight()
    local margin = Screen:scaleBySize(12)
    local gap = Screen:scaleBySize(3)
    local cols = 7
    local cell_w = math.floor((scr_w - 2 * margin - (cols - 1) * gap) / cols)
    local cell_h = Screen:scaleBySize(74)
    local inner_w = scr_w - 2 * margin

    -- events for this month, counted per day
    local counts = {}
    if self.events and #self.events > 0 then
        local from = os.time{ year = y, month = m, day = 1, hour = 0, min = 0 }
        local last = days_in_month(y, m)
        local to = os.time{ year = y, month = m, day = last, hour = 23, min = 59 }
        local occ = collect(self.events, from, to)
        for oi = 1, #occ do counts[occ[oi].day] = (counts[occ[oi].day] or 0) + 1 end
    end

    -- title + nav
    local title = TextBoxWidget:new{
        text = string.format("%s %d", MONTH_NAME[m], y),
        face = Font:getFace("cfont", 28), bold = true,
        alignment = "center", width = math.floor(inner_w * 0.5),
    }
    local nav = HorizontalGroup:new{ align = "center",
        self:makeButton("< " .. _("Prev"), math.floor(inner_w * 0.25), true, function()
            local ny, nm = y, m - 1; if nm < 1 then nm = 12; ny = ny - 1 end
            self:showMonth(ny, nm)
        end),
        HorizontalSpan:new{ width = gap },
        CenterContainer:new{ dimen = Geom:new{ w = math.floor(inner_w * 0.5), h = Screen:scaleBySize(40) }, title },
        HorizontalSpan:new{ width = gap },
        self:makeButton(_("Next") .. " >", math.floor(inner_w * 0.25), true, function()
            local ny, nm = y, m + 1; if nm > 12 then nm = 1; ny = ny + 1 end
            self:showMonth(ny, nm)
        end),
    }

    -- weekday header
    local wh = HorizontalGroup:new{ align = "center" }
    for wi = 0, 6 do
        table.insert(wh, CenterContainer:new{
            dimen = Geom:new{ w = cell_w, h = Screen:scaleBySize(26) },
            TextBoxWidget:new{ text = WEEKDAY_SHORT[wi]:sub(1, 2), face = Font:getFace("cfont", 15),
                bold = true, alignment = "center", width = cell_w },
        })
        if wi < 6 then table.insert(wh, HorizontalSpan:new{ width = gap }) end
    end

    -- day grid
    local grid = VerticalGroup:new{ align = "center" }
    local lead = first_weekday(y, m)
    local last = days_in_month(y, m)
    local day = 1
    local is_cur_month = (y == now.year and m == now.month)
    local started = false
    while day <= last do
        local row = HorizontalGroup:new{ align = "center" }
        for col = 0, 6 do
            local cell_day = 0
            if not started then
                if col == lead then started = true; cell_day = day; day = day + 1 end
            elseif day <= last then
                cell_day = day; day = day + 1
            end
            local is_today = is_cur_month and cell_day == now.day
            table.insert(row, self:makeDayCell(y, m, cell_day, counts[cell_day], is_today, cell_w, cell_h))
            if col < 6 then table.insert(row, HorizontalSpan:new{ width = gap }) end
        end
        table.insert(grid, row)
        table.insert(grid, VerticalSpan:new{ width = gap })
    end

    -- bottom actions
    local bw = math.floor((inner_w - 3 * gap) / 4)
    local actions = HorizontalGroup:new{ align = "center",
        self:makeButton(_("Agenda"), bw, true, function() self:showAgenda() end),
        HorizontalSpan:new{ width = gap },
        self:makeButton(_("Refresh"), bw, true, function() self:refresh(true) end),
        HorizontalSpan:new{ width = gap },
        self:makeButton(_("Files"), bw, true, function() self:whereFiles() end),
        HorizontalSpan:new{ width = gap },
        self:makeButton(_("Close"), bw, true, function() self:closeView() end),
    }

    local content = VerticalGroup:new{ align = "center",
        VerticalSpan:new{ width = Screen:scaleBySize(10) },
        nav,
        VerticalSpan:new{ width = Screen:scaleBySize(10) },
        wh,
        VerticalSpan:new{ width = gap },
        grid,
        VerticalSpan:new{ width = Screen:scaleBySize(6) },
        actions,
    }

    self.view = FrameContainer:new{
        width = scr_w, height = scr_h,
        background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = 0, margin = 0,
        CenterContainer:new{ dimen = Geom:new{ w = scr_w, h = scr_h }, content },
    }
    self.view.covers_fullscreen = true
    UIManager:show(self.view, "full")
end

-- ---------- open / refresh ---------------------------------------------------

function Calendar:whereFiles()
    UIManager:show(InfoMessage:new{ text = string.format(
        _("Config (edit over USB, then Refresh):\n%s"), CONFIG) })
end

function Calendar:refresh(then_show)
    NetworkMgr:runWhenOnline(function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local cfg, created = self:loadConfig()
            if not cfg then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = string.format(_("Could not read config:\n%s"), CONFIG) })
                return
            end
            self.weeks_ahead = cfg.weeks_ahead or 4
            if created or not cfg.calendars or #cfg.calendars == 0 then
                Trapper:reset()
                self.events = self.events or {}
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("No calendars configured yet.\nAdd ICS URLs here (edit over USB):\n%s"), CONFIG) })
                if then_show then self:showMonth(self.view_year, self.view_month) end
                return
            end
            local events = self:fetchAll(cfg)
            Trapper:reset()
            self.events = events
            logger.info("Calendar: loaded", #events, "events from", #cfg.calendars, "calendars")
            if #events == 0 then
                UIManager:show(InfoMessage:new{ text = _("Fetched calendars but found no events.") })
            end
            if then_show then self:showMonth(self.view_year, self.view_month) end
        end)
    end)
end

function Calendar:open()
    if self.events then
        self:showMonth(self.view_year, self.view_month)
    else
        self:refresh(true)
    end
end

-- ---------- wiring -----------------------------------------------------------

function Calendar:onDispatcherRegisterActions()
    Dispatcher:registerAction("calendar_open",
        { category = "none", event = "ShowCalendar", title = _("Calendar: open"), general = true })
end

function Calendar:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function Calendar:addToMainMenu(menu_items)
    menu_items.calendar = {
        text = _("Calendar"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("Open calendar"), callback = function() self:open() end },
            { text = _("Agenda (upcoming)"), callback = function()
                if self.events then self:showAgenda() else self:refresh(false) end
            end },
            { text = _("Refresh (re-fetch)"), callback = function() self:refresh(false) end },
            { text = _("Where are my files?"), keep_menu_open = true, callback = function()
                self:whereFiles()
            end },
        },
    }
end

function Calendar:onShowCalendar() self:open(); return true end

return Calendar
