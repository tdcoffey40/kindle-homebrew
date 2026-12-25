--[[--
Workout — a real workout tool for e-ink: describe your equipment and goals once,
then generate interval workouts (AI or a built-in offline template generator),
save them to a library, run them on a full-screen visual interval timer, log what
you complete, and re-suggest / repeat based on your history.

DEVICE REALITY: finger touch only, NO speaker/audio/vibration, no Bluetooth,
WiFi only, slow e-ink refresh, LuaJIT (Lua 5.1). A timer here can ONLY signal
visually: a large MM:SS countdown and a full-screen flash (full refresh) on each
interval change. There is no beep.

Data lives on the device under /mnt/us/apps/workout :
    settings.lua              (LuaSettings: equipment + goals)
    plans/<timestamp>.json    (saved plans)
    log.json                  (completed-session history)

The AI key is NEVER hardcoded — it is read at run time from The Daily's config
(/mnt/us/apps/thedaily/config.lua) via loadfile, reusing its `ai` block (which
may include an `endpoint` override so an AI proxy can be used).

Plan JSON schema:
    { "title": "Full body",
      "intervals": [ { "label": "Warm up - jog in place", "seconds": 120 },
                     { "label": "Rest", "seconds": 30 }, ... ] }
--]]--

local Blitbuffer      = require("ffi/blitbuffer")
local Button          = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox      = require("ui/widget/confirmbox")
local Device          = require("device")
local Dispatcher      = require("dispatcher")
local Font            = require("ui/font")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local InfoMessage     = require("ui/widget/infomessage")
local InputContainer  = require("ui/widget/container/inputcontainer")
local InputDialog     = require("ui/widget/inputdialog")
local LuaSettings     = require("luasettings")
local Menu            = require("ui/widget/menu")
local NetworkMgr      = require("ui/network/manager")
local TextBoxWidget   = require("ui/widget/textboxwidget")
local TextWidget      = require("ui/widget/textwidget")
local UIManager       = require("ui/uimanager")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Screen          = require("device").screen
local lfs             = require("libs/libkoreader-lfs")
local logger          = require("logger")
local _               = require("gettext")

local APP_DIR   = "/mnt/us/apps/workout"
local PLANS_DIR = APP_DIR .. "/plans"
local LOG_FILE  = APP_DIR .. "/log.json"
local SETTINGS_FILE = APP_DIR .. "/settings.lua"
-- Reuse The Daily's config so there is ONE place on the device holding the key.
local CONFIG    = "/mnt/us/apps/thedaily/config.lua"

-- ---------- option catalogs --------------------------------------------------

-- Equipment the user can own. key -> human label. Ordered list below.
local EQUIPMENT = {
    { key = "bodyweight", label = _("Bodyweight only") },
    { key = "dumbbells",  label = _("Dumbbells") },
    { key = "kettlebell", label = _("Kettlebell") },
    { key = "barbell",    label = _("Barbell") },
    { key = "bands",      label = _("Resistance bands") },
    { key = "pullup_bar", label = _("Pull-up bar") },
    { key = "bench",      label = _("Bench") },
    { key = "jump_rope",  label = _("Jump rope") },
    { key = "yoga_mat",   label = _("Yoga mat") },
    { key = "treadmill",  label = _("Treadmill") },
    { key = "bike",       label = _("Stationary bike") },
    { key = "box",        label = _("Box / step") },
}

local FOCUS = {
    { key = "strength",    label = _("Strength") },
    { key = "hypertrophy", label = _("Hypertrophy") },
    { key = "endurance",   label = _("Endurance") },
    { key = "fat_loss",    label = _("Fat loss") },
    { key = "mobility",    label = _("Mobility") },
}

local SESSION_CHOICES = { 10, 15, 20, 30, 45, 60 }
local DAYS_CHOICES    = { 2, 3, 4, 5, 6, 7 }

-- ---------- fs / io helpers -------------------------------------------------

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

-- ---------- http (copied from The Daily) ------------------------------------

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

-- ---------- plan helpers ----------------------------------------------------

local function mmss(s)
    if not s or s < 0 then s = 0 end
    s = math.floor(s)
    return string.format("%d:%02d", math.floor(s / 60), s % 60)
end

-- Coerce whatever we loaded/parsed into a safe { title, intervals={{label,seconds}} }.
local function normalize_plan(plan)
    local out = { title = "Workout", intervals = {} }
    if type(plan) ~= "table" then return out end
    if plan.title ~= nil then out.title = tostring(plan.title) end
    local ivs = plan.intervals
    if type(ivs) == "table" then
        for _k, iv in ipairs(ivs) do
            if type(iv) == "table" then
                local label = iv.label or iv.name or iv.title or "Interval"
                local secs  = tonumber(iv.seconds or iv.duration or iv.time or iv.secs)
                if secs and secs > 0 then
                    out.intervals[#out.intervals + 1] =
                        { label = tostring(label), seconds = math.floor(secs) }
                end
            end
        end
    end
    return out
end

-- ---------- offline template generator --------------------------------------
-- Compose a sensible interval workout from equipment + focus + session length,
-- with no network. Each exercise is tagged with the equipment it needs so we
-- only ever program moves the user can actually do.

local EXERCISES = {
    -- bodyweight (always available)
    { label = "Bodyweight squats",   eq = "bodyweight" },
    { label = "Push-ups",            eq = "bodyweight" },
    { label = "Reverse lunges",      eq = "bodyweight" },
    { label = "Plank hold",          eq = "bodyweight" },
    { label = "Mountain climbers",   eq = "bodyweight" },
    { label = "Glute bridges",       eq = "bodyweight" },
    { label = "High knees",          eq = "bodyweight" },
    { label = "Burpees",             eq = "bodyweight" },
    { label = "Sit-ups",             eq = "bodyweight" },
    -- dumbbells
    { label = "Dumbbell goblet squat", eq = "dumbbells" },
    { label = "Dumbbell shoulder press", eq = "dumbbells" },
    { label = "Dumbbell bent-over row", eq = "dumbbells" },
    { label = "Dumbbell curls",        eq = "dumbbells" },
    { label = "Dumbbell walking lunge", eq = "dumbbells" },
    { label = "Dumbbell deadlift",     eq = "dumbbells" },
    -- kettlebell
    { label = "Kettlebell swings",     eq = "kettlebell" },
    { label = "Goblet squat",          eq = "kettlebell" },
    { label = "Kettlebell clean & press", eq = "kettlebell" },
    { label = "Kettlebell rows",       eq = "kettlebell" },
    -- barbell
    { label = "Barbell back squat",    eq = "barbell" },
    { label = "Barbell deadlift",      eq = "barbell" },
    { label = "Barbell bench press",   eq = "barbell" },
    { label = "Barbell row",           eq = "barbell" },
    -- bands
    { label = "Band pull-aparts",      eq = "bands" },
    { label = "Band squats",           eq = "bands" },
    { label = "Band rows",             eq = "bands" },
    { label = "Band overhead press",   eq = "bands" },
    -- pull-up bar
    { label = "Pull-ups",              eq = "pullup_bar" },
    { label = "Dead hang",             eq = "pullup_bar" },
    { label = "Hanging knee raises",   eq = "pullup_bar" },
    -- bench
    { label = "Bench step-ups",        eq = "bench" },
    { label = "Bench dips",            eq = "bench" },
    { label = "Incline push-ups",      eq = "bench" },
    -- jump rope
    { label = "Jump rope",             eq = "jump_rope" },
    -- yoga mat (mobility)
    { label = "Cat-cow stretch",       eq = "yoga_mat", mobility = true },
    { label = "World's greatest stretch", eq = "yoga_mat", mobility = true },
    { label = "Cobra stretch",         eq = "yoga_mat", mobility = true },
    { label = "Hip flexor stretch",    eq = "yoga_mat", mobility = true },
    -- treadmill
    { label = "Treadmill run",         eq = "treadmill" },
    { label = "Treadmill power walk",  eq = "treadmill" },
    -- bike
    { label = "Bike sprint",           eq = "bike" },
    { label = "Bike steady pace",      eq = "bike" },
    -- box / step
    { label = "Box jumps",             eq = "box" },
    { label = "Step-ups",              eq = "box" },
}

-- Work / rest seconds per focus.
local FOCUS_TEMPO = {
    strength    = { work = 40, rest = 40 },
    hypertrophy = { work = 45, rest = 20 },
    endurance   = { work = 50, rest = 10 },
    fat_loss    = { work = 40, rest = 20 },
    mobility    = { work = 45, rest = 15 },
}

-- equip_set: { key=true }, focus_set: { key=true }, minutes: number
local function template_plan(equip_set, focus_set, minutes)
    equip_set = equip_set or {}
    focus_set = focus_set or {}
    minutes = tonumber(minutes) or 30

    -- Bodyweight moves are always allowed.
    local mobility_focus = focus_set.mobility and true or false

    -- Build the pool of exercises we may use.
    local pool = {}
    for _k, ex in ipairs(EXERCISES) do
        local allowed = (ex.eq == "bodyweight") or equip_set[ex.eq]
        -- If the ONLY focus is mobility, prefer mobility/stretch moves.
        if allowed then
            pool[#pool + 1] = ex
        end
    end
    -- If mobility is in the mix and a mat is available, make sure stretches lead.
    if mobility_focus then
        local stretches, others = {}, {}
        for _k, ex in ipairs(pool) do
            if ex.mobility then stretches[#stretches + 1] = ex else others[#others + 1] = ex end
        end
        if #stretches > 0 then
            local merged = {}
            for _k, ex in ipairs(stretches) do merged[#merged + 1] = ex end
            for _k, ex in ipairs(others) do merged[#merged + 1] = ex end
            pool = merged
        end
    end
    if #pool == 0 then
        pool = { { label = "Bodyweight squats" }, { label = "Push-ups" }, { label = "Plank hold" } }
    end

    -- Pick tempo from the first selected focus (fall back to a balanced default).
    local tempo = { work = 40, rest = 20 }
    for _k, f in ipairs(FOCUS) do
        if focus_set[f.key] and FOCUS_TEMPO[f.key] then
            tempo = FOCUS_TEMPO[f.key]
            break
        end
    end

    local warm, cool = 120, 120
    local total = minutes * 60
    local budget = total - warm - cool
    if budget < tempo.work + tempo.rest then budget = tempo.work + tempo.rest end
    local per = tempo.work + tempo.rest
    local rounds = math.floor(budget / per)
    if rounds < 4 then rounds = 4 end

    -- Title
    local focus_names = {}
    for _k, f in ipairs(FOCUS) do if focus_set[f.key] then focus_names[#focus_names + 1] = f.label end end
    local focus_txt = (#focus_names > 0) and table.concat(focus_names, "/") or _("General")
    local title = string.format("%s %d-min circuit", tostring(focus_txt), minutes)

    local intervals = {}
    intervals[#intervals + 1] = { label = "Warm up - easy movement", seconds = warm }
    for i = 1, rounds do
        local ex = pool[((i - 1) % #pool) + 1]
        intervals[#intervals + 1] = { label = ex.label, seconds = tempo.work }
        -- No rest after the final working interval; a cool down follows instead.
        if i < rounds then
            intervals[#intervals + 1] = { label = "Rest", seconds = tempo.rest }
        end
    end
    intervals[#intervals + 1] = { label = "Cool down - stretch", seconds = cool }

    return { title = title, intervals = intervals }
end

-- ============================================================================
-- Full-screen interval timer widget
-- ============================================================================

local WorkoutRunner = InputContainer:extend{
    plan = nil,       -- { title, intervals = { {label, seconds}, ... } }
    plan_ref = nil,   -- path to the saved plan file (for logging)
    on_log = nil,     -- function(notes) called when the user logs completion
    idx = 1,
    remaining = 0,
    paused = false,
    done = false,
}

function WorkoutRunner:init()
    self.width  = Screen:getWidth()
    self.height = Screen:getHeight()
    self.dimen  = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.idx = 1
    self.done = false
    self.paused = false
    local first = self.plan.intervals[1]
    self.remaining = first and first.seconds or 0

    -- Absorb stray taps on the background so they don't reach widgets beneath.
    if Device:isTouchDevice() then
        self.ges_events = {
            AbsorbTap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        }
    end

    self._tick = function() self:_onTick() end
    self:_rebuild()
    self:_schedule()
end

function WorkoutRunner:onAbsorbTap() return true end

function WorkoutRunner:_schedule()
    UIManager:unschedule(self._tick)
    if not self.paused and not self.done then
        UIManager:scheduleIn(1, self._tick)
    end
end

function WorkoutRunner:_onTick()
    if self.paused or self.done then return end
    self.remaining = self.remaining - 1
    if self.remaining <= 0 then
        self:_advance()
    else
        self:_rebuild()
        UIManager:setDirty(self, "ui")      -- partial refresh for the ticking seconds
        self:_schedule()
    end
end

function WorkoutRunner:_advance()
    self.idx = self.idx + 1
    if self.idx > #self.plan.intervals then
        self.done = true
        UIManager:unschedule(self._tick)
        self:_rebuild()
        UIManager:setDirty(self, "full")    -- flash: workout complete
        return
    end
    self.remaining = self.plan.intervals[self.idx].seconds or 0
    self:_rebuild()
    UIManager:setDirty(self, "full")        -- flash: interval change (visual cue, no audio)
    self:_schedule()
end

function WorkoutRunner:_togglePause()
    if self.done then return end
    self.paused = not self.paused
    self:_rebuild()
    UIManager:setDirty(self, "full")
    self:_schedule()
end

function WorkoutRunner:_skip()
    if self.done then return end
    self:_advance()
end

function WorkoutRunner:_logNow()
    if self.on_log then self.on_log() end
end

function WorkoutRunner:_buttonRow()
    local bw = math.floor((self.width - Screen:scaleBySize(80)) / 3)
    local gap = Screen:scaleBySize(16)
    if self.done then
        return HorizontalGroup:new{
            align = "center",
            Button:new{ text = _("Log this workout"), width = bw,
                callback = function() self:_logNow() end },
            HorizontalSpan:new{ width = gap },
            Button:new{ text = _("Close"), width = bw,
                callback = function() UIManager:close(self) end },
        }
    end
    return HorizontalGroup:new{
        align = "center",
        Button:new{ text = self.paused and _("Resume") or _("Pause"), width = bw,
            callback = function() self:_togglePause() end },
        HorizontalSpan:new{ width = gap },
        Button:new{ text = _("Skip"), width = bw,
            callback = function() self:_skip() end },
        HorizontalSpan:new{ width = gap },
        Button:new{ text = _("Stop"), width = bw,
            callback = function() UIManager:close(self) end },
    }
end

function WorkoutRunner:_rebuild()
    local w, h = self.width, self.height
    local box_w = w - Screen:scaleBySize(80)
    local sp = function(n) return VerticalSpan:new{ width = Screen:scaleBySize(n) } end
    local content

    if self.done then
        content = VerticalGroup:new{
            align = "center",
            TextWidget:new{ text = self.plan.title or _("Workout"),
                face = Font:getFace("cfont", 30) },
            sp(40),
            TextWidget:new{ text = _("Workout complete"),
                face = Font:getFace("cfont", 48), bold = true },
            sp(16),
            TextBoxWidget:new{ text = string.format(_("%d intervals done."),
                #self.plan.intervals), face = Font:getFace("cfont", 24),
                width = box_w, alignment = "center" },
            sp(40),
            self:_buttonRow(),
        }
    else
        local iv = self.plan.intervals[self.idx]
        local label = (iv and iv.label) or ""
        local nextiv = self.plan.intervals[self.idx + 1]
        local nexttxt = nextiv and (_("Next up: ") .. (nextiv.label or ""))
                        or _("Last interval")
        content = VerticalGroup:new{
            align = "center",
            TextWidget:new{ text = self.plan.title or _("Workout"),
                face = Font:getFace("cfont", 26) },
            TextWidget:new{ text = string.format(_("Interval %d / %d"),
                self.idx, #self.plan.intervals), face = Font:getFace("cfont", 24) },
            sp(28),
            TextBoxWidget:new{ text = label, face = Font:getFace("cfont", 40),
                bold = true, width = box_w, alignment = "center" },
            sp(24),
            TextWidget:new{ text = mmss(self.remaining),
                face = Font:getFace("cfont", 96), bold = true },
            self.paused and TextWidget:new{ text = _("— paused —"),
                face = Font:getFace("cfont", 26) } or sp(0),
            sp(28),
            TextBoxWidget:new{ text = nexttxt, face = Font:getFace("cfont", 24),
                width = box_w, alignment = "center" },
            sp(44),
            self:_buttonRow(),
        }
    end

    self[1] = FrameContainer:new{
        width = w,
        height = h,
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding = 0,
        margin = 0,
        CenterContainer:new{
            dimen = Geom:new{ w = w, h = h },
            content,
        },
    }
end

function WorkoutRunner:onCloseWidget()
    UIManager:unschedule(self._tick)
    -- return to The Desk home screen (falls through to file manager if not installed)
    UIManager:nextTick(function()
        UIManager:broadcastEvent(require("ui/event"):new("ShowTheDesk"))
    end)
end

-- ============================================================================
-- Plugin
-- ============================================================================

local Workout = WidgetContainer:extend{ name = "workout", is_doc_only = false }

-- ---------- settings ---------------------------------------------------------

function Workout:settings()
    if not self._settings then
        mkdir_p(APP_DIR)
        self._settings = LuaSettings:open(SETTINGS_FILE)
    end
    return self._settings
end

-- Returns a plain table with defaults filled in.
function Workout:getPrefs()
    local s = self:settings()
    local equip = s:readSetting("equipment")
    if type(equip) ~= "table" then equip = { bodyweight = true } end
    local focus = s:readSetting("focus")
    if type(focus) ~= "table" then focus = { fat_loss = true } end
    return {
        equipment      = equip,
        focus          = focus,
        session_minutes = tonumber(s:readSetting("session_minutes")) or 30,
        days_per_week  = tonumber(s:readSetting("days_per_week")) or 3,
        goal_note      = s:readSetting("goal_note") or "",
    }
end

function Workout:toggleEquipment(key)
    local s = self:settings()
    local equip = s:readSetting("equipment")
    if type(equip) ~= "table" then equip = {} end
    equip[key] = (not equip[key]) and true or nil
    s:saveSetting("equipment", equip)
    s:flush()
end

function Workout:toggleFocus(key)
    local s = self:settings()
    local focus = s:readSetting("focus")
    if type(focus) ~= "table" then focus = {} end
    focus[key] = (not focus[key]) and true or nil
    s:saveSetting("focus", focus)
    s:flush()
end

function Workout:setNumber(name, value)
    local s = self:settings()
    s:saveSetting(name, value)
    s:flush()
end

function Workout:equipmentLabels(prefs)
    local out = {}
    for _k, e in ipairs(EQUIPMENT) do
        if prefs.equipment[e.key] then out[#out + 1] = tostring(e.label) end
    end
    return out
end

function Workout:focusLabels(prefs)
    local out = {}
    for _k, f in ipairs(FOCUS) do
        if prefs.focus[f.key] then out[#out + 1] = tostring(f.label) end
    end
    return out
end

-- ---------- config / AI ------------------------------------------------------

function Workout:loadAI()
    if lfs.attributes(CONFIG, "mode") ~= "file" then return nil end
    local chunk = loadfile(CONFIG); if not chunk then return nil end
    local ok, cfg = pcall(chunk)
    if not ok or type(cfg) ~= "table" then return nil end
    return cfg.ai
end

-- Build the user message from settings + optional recent history + extra note.
function Workout:buildPrompt(extra)
    local prefs = self:getPrefs()
    local equip = self:equipmentLabels(prefs)
    local focus = self:focusLabels(prefs)
    local lines = {}
    lines[#lines + 1] = "Build one interval workout for me."
    lines[#lines + 1] = "Available equipment: " ..
        ((#equip > 0) and table.concat(equip, ", ") or "none (bodyweight only)")
    lines[#lines + 1] = "Only program exercises I can do with that equipment (bodyweight is always OK)."
    lines[#lines + 1] = "Goal focus: " ..
        ((#focus > 0) and table.concat(focus, ", ") or "general fitness")
    lines[#lines + 1] = "Target session length: " .. tostring(prefs.session_minutes) .. " minutes."
    lines[#lines + 1] = "I train about " .. tostring(prefs.days_per_week) .. " days per week."
    if prefs.goal_note ~= "" then
        lines[#lines + 1] = "Extra goal note from me: " .. prefs.goal_note
    end
    local hist = self:recentTitles(6)
    if #hist > 0 then
        lines[#lines + 1] = "My recent workouts (build on these, add variety, avoid repeating the same session): "
            .. table.concat(hist, "; ")
    end
    if extra and extra ~= "" then lines[#lines + 1] = extra end
    return table.concat(lines, "\n")
end

-- Returns a (raw, unnormalized) plan table, or nil + a USEFUL error string
-- (HTTP status + a short snippet of the raw body on any failure).
function Workout:aiWorkout(ai, prompt)
    if not ai or not ai.api_key or ai.api_key == "" then
        return nil, _("No API key in config.")
    end
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok then return nil, _("rapidjson not available") end

    local endpoint = (ai.endpoint and ai.endpoint ~= "")
        and ai.endpoint or "https://api.anthropic.com/v1/messages"
    local system = table.concat({
        "You are a fitness coach building an interval workout timer plan.",
        "Return ONLY raw JSON (no markdown, no prose) of exactly this shape:",
        '{"title": "...", "intervals": [ {"label": "Warm up - jog in place", "seconds": 120}, {"label": "Rest", "seconds": 30} ]}',
        "Each interval needs a short human label and a positive integer 'seconds'.",
        "Respect the user's available equipment and goals. Include warm up and cool down.",
        "Keep labels under ~40 chars. The device has NO audio, so the user only sees the label and a countdown.",
    }, "\n")

    local body = rapidjson.encode({
        model = ai.model or "claude-haiku-5-5",
        max_tokens = 1500,
        system = system,
        messages = { { role = "user", content = prompt } },
    })
    local headers = {
        ["Content-Type"]      = "application/json",
        ["Content-Length"]    = tostring(#body),
        ["x-api-key"]         = ai.api_key,
        ["anthropic-version"] = "2023-06-01",
    }
    local resp, code = http_do{ url = endpoint, method = "POST", body = body, headers = headers }
    if not resp then
        return nil, string.format(_("Request failed: %s"), tostring(code or "?"))
    end

    -- A short, whitespace-collapsed snippet of whatever actually came back.
    local snippet = tostring(resp):gsub("%s+", " "):gsub("^%s", ""):sub(1, 300)
    local status = tonumber(code)

    if status and status ~= 200 then
        return nil, string.format(_("HTTP %s from API.\nResponse: %s"), tostring(status), snippet)
    end

    local pok, parsed = pcall(rapidjson.decode, resp)
    if not pok or type(parsed) ~= "table" then
        return nil, string.format(_("Could not parse API response (HTTP %s).\nRaw: %s"),
            tostring(code), snippet)
    end
    if parsed.error then
        local m = (type(parsed.error) == "table" and parsed.error.message) or tostring(parsed.error)
        return nil, string.format(_("API error (HTTP %s): %s"), tostring(code), tostring(m))
    end

    -- Find the first content element that actually carries a text field
    -- (robust to content[1].type ~= "text", tool blocks, etc.).
    local text
    if type(parsed.content) == "table" then
        for _i = 1, #parsed.content do
            local part = parsed.content[_i]
            if type(part) == "table" and type(part.text) == "string" then
                text = part.text
                break
            end
        end
    end
    if not text then
        return nil, string.format(_("No text in AI reply (HTTP %s).\nRaw: %s"),
            tostring(code), snippet)
    end

    -- The model may wrap JSON in prose/code fences; grab the first {...} block.
    local jsontext = text:match("%b{}") or text
    local jok, plan = pcall(rapidjson.decode, jsontext)
    if not jok or type(plan) ~= "table" or type(plan.intervals) ~= "table" then
        return nil, string.format(_("Model did not return workout JSON.\nReply: %s"),
            tostring(text):gsub("%s+", " "):sub(1, 300))
    end
    return plan
end

-- ---------- persistence ------------------------------------------------------

function Workout:savePlan(plan)
    mkdir_p(PLANS_DIR)
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok then return nil end
    local eok, data = pcall(rapidjson.encode, plan, { pretty = true })
    if not eok then eok, data = pcall(rapidjson.encode, plan) end
    if not eok or not data then return nil end
    local path = PLANS_DIR .. os.date("/%Y%m%d-%H%M%S.json")
    if not write_file(path, data) then return nil end
    return path
end

function Workout:loadPlanFile(path)
    local raw = read_file(path); if not raw then return nil, _("cannot read file") end
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok then return nil, _("rapidjson not available") end
    local jok, plan = pcall(rapidjson.decode, raw)
    if not jok or type(plan) ~= "table" then return nil, _("bad JSON") end
    return normalize_plan(plan)
end

-- ---------- history / log ----------------------------------------------------

function Workout:readLog()
    local raw = read_file(LOG_FILE)
    if not raw then return {} end
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok then return {} end
    local jok, arr = pcall(rapidjson.decode, raw)
    if not jok or type(arr) ~= "table" then return {} end
    return arr
end

function Workout:appendLog(entry)
    mkdir_p(APP_DIR)
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok then return false end
    local arr = self:readLog()
    arr[#arr + 1] = entry
    local eok, data = pcall(rapidjson.encode, arr, { pretty = true })
    if not eok then eok, data = pcall(rapidjson.encode, arr) end
    if not eok or not data then return false end
    return write_file(LOG_FILE, data)
end

-- Titles of the most recent completed sessions (newest first), up to n.
function Workout:recentTitles(n)
    local arr = self:readLog()
    local out = {}
    for i = #arr, 1, -1 do
        local e = arr[i]
        if type(e) == "table" and e.completed and e.title then
            out[#out + 1] = tostring(e.title)
            if #out >= (n or 10) then break end
        end
    end
    return out
end

-- Most recent completed entries (newest first), up to n.
function Workout:recentCompleted(n)
    local arr = self:readLog()
    local out = {}
    for i = #arr, 1, -1 do
        local e = arr[i]
        if type(e) == "table" and e.completed then
            out[#out + 1] = e
            if #out >= (n or 10) then break end
        end
    end
    return out
end

-- ---------- running + logging a plan ----------------------------------------

function Workout:startPlan(plan, path)
    plan = normalize_plan(plan)
    if #plan.intervals == 0 then
        UIManager:show(InfoMessage:new{ text = _("This plan has no intervals.") })
        return
    end
    local runner
    runner = WorkoutRunner:new{
        plan = plan,
        plan_ref = path,
        on_log = function() self:logWorkout(plan, path) end,
    }
    UIManager:show(runner)
end

-- Ask for an optional note, then write a completed log entry.
function Workout:logWorkout(plan, path)
    local dialog
    dialog = InputDialog:new{
        title = _("Log workout — add a note (optional)"),
        input = "",
        input_hint = _("e.g. felt strong, bumped the weights"),
        allow_newline = true,
        buttons = {{
            { text = _("Skip note"), callback = function()
                UIManager:close(dialog)
                self:writeLogEntry(plan, path, "")
            end },
            { text = _("Save log"), is_enter_default = true, callback = function()
                local note = dialog:getInputText() or ""
                UIManager:close(dialog)
                self:writeLogEntry(plan, path, note)
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function Workout:writeLogEntry(plan, path, note)
    local entry = {
        date = os.date("%Y-%m-%d %H:%M"),
        title = plan.title or _("Workout"),
        plan_ref = path or "",
        completed = true,
        notes = note or "",
    }
    local ok = self:appendLog(entry)
    UIManager:show(InfoMessage:new{ text = ok
        and _("Logged. Nice work!")
        or _("Could not write the log file.") })
end

function Workout:offerStart(plan, path)
    local msg = string.format(_("Saved \"%s\" — %d intervals.%s\n\nStart the timer now?"),
        plan.title or _("Workout"), #plan.intervals,
        path and ("\n" .. path) or "")
    UIManager:show(ConfirmBox:new{
        text = msg,
        ok_text = _("Start"),
        ok_callback = function() self:startPlan(plan, path) end,
        cancel_text = _("Later"),
    })
end

-- ---------- generation flows -------------------------------------------------

-- Offline template: compose, save, offer to start. No network.
function Workout:buildOffline(extra_minutes_override)
    local prefs = self:getPrefs()
    local plan = template_plan(prefs.equipment, prefs.focus,
        extra_minutes_override or prefs.session_minutes)
    plan = normalize_plan(plan)
    if #plan.intervals == 0 then
        UIManager:show(InfoMessage:new{ text = _("Could not build a template workout.") })
        return
    end
    local path = self:savePlan(plan)
    self:offerStart(plan, path)
end

-- AI generation with graceful fallback to the offline template on any failure.
function Workout:generateAI(extra)
    NetworkMgr:runWhenOnline(function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local ai = self:loadAI()
            if not ai or not ai.api_key or ai.api_key == "" then
                Trapper:reset()
                self:offerOfflineInstead(string.format(
                    _("No AI key found in:\n%s"), CONFIG))
                return
            end
            Trapper:info(_("Asking the coach to build your workout…"))
            local prompt = self:buildPrompt(extra)
            local raw, err = self:aiWorkout(ai, prompt)
            Trapper:reset()
            if not raw then
                self:offerOfflineInstead(string.format(
                    _("AI workout failed:\n\n%s"), tostring(err or "?")))
                return
            end
            local plan = normalize_plan(raw)
            if #plan.intervals == 0 then
                self:offerOfflineInstead(_("The AI plan had no usable intervals."))
                return
            end
            local path = self:savePlan(plan)
            self:offerStart(plan, path)
        end)
    end)
end

-- Show the diagnostic message and offer to build offline instead.
function Workout:offerOfflineInstead(message)
    UIManager:show(ConfirmBox:new{
        text = message .. "\n\n" .. _("Build one without AI instead?"),
        ok_text = _("Build offline"),
        ok_callback = function() self:buildOffline() end,
        cancel_text = _("Cancel"),
    })
end

function Workout:newWorkoutAI()
    local dialog
    dialog = InputDialog:new{
        title = _("New AI workout — anything to add?"),
        input = "",
        input_hint = _("Optional: e.g. focus on legs, keep it low-impact"),
        allow_newline = true,
        fullscreen = true,
        buttons = {{
            { text = _("Cancel"), id = "close",
              callback = function() UIManager:close(dialog) end },
            { text = _("Build without AI"), callback = function()
                UIManager:close(dialog)
                self:buildOffline()
            end },
            { text = _("Generate"), is_enter_default = true, callback = function()
                local extra = dialog:getInputText()
                UIManager:close(dialog)
                self:generateAI(extra)
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

-- ---------- library (My workouts) -------------------------------------------

function Workout:listPlanFiles()
    mkdir_p(PLANS_DIR)
    local files = {}
    if lfs.attributes(PLANS_DIR, "mode") == "directory" then
        for f in lfs.dir(PLANS_DIR) do
            if f:match("%.json$") then files[#files + 1] = f end
        end
    end
    table.sort(files, function(a, b) return a > b end)  -- newest first (timestamp names)
    return files
end

function Workout:openPlanMenu()
    local files = self:listPlanFiles()
    if #files == 0 then
        UIManager:show(InfoMessage:new{ text =
            _("No saved workouts yet.\nCreate one with 'New workout (AI)' or 'Build without AI'.") })
        return
    end
    local items = {}
    for _k, f in ipairs(files) do
        local path = PLANS_DIR .. "/" .. f
        local plan = self:loadPlanFile(path)
        local datepart = f:gsub("%.json$", "")
        local label = f
        if plan then
            label = string.format("%s  (%d intervals)  — %s",
                plan.title or _("Workout"), #plan.intervals, datepart)
        end
        items[#items + 1] = { text = label, callback = function()
            self:planActions(path, f)
        end }
    end
    self._browse = Menu:new{
        title = _("My workouts"),
        item_table = items,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        onMenuSelect = function(_m, item) if item.callback then item.callback() end end,
        close_callback = function()
            if self._browse then UIManager:close(self._browse); self._browse = nil end
            self:openHome()
        end,
    }
    UIManager:show(self._browse)
end

-- Start / Rename / Delete a saved plan.
function Workout:planActions(path, fname)
    local plan, err = self:loadPlanFile(path)
    if not plan then
        UIManager:show(InfoMessage:new{ text = string.format(
            _("Could not load plan:\n%s"), tostring(err)) })
        return
    end
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    dlg = ButtonDialog:new{
        title = string.format(_("%s\n%d intervals"), plan.title or _("Workout"), #plan.intervals),
        buttons = {
            {{ text = _("Start"), callback = function()
                UIManager:close(dlg)
                if self._browse then UIManager:close(self._browse); self._browse = nil end
                self:startPlan(plan, path)
            end }},
            {{ text = _("Rename"), callback = function()
                UIManager:close(dlg)
                self:renamePlan(path, plan)
            end }},
            {{ text = _("Delete"), callback = function()
                UIManager:close(dlg)
                self:confirmDeletePlan(path, fname)
            end }},
            {{ text = _("Cancel"), callback = function() UIManager:close(dlg) end }},
        },
    }
    UIManager:show(dlg)
end

function Workout:renamePlan(path, plan)
    local dialog
    dialog = InputDialog:new{
        title = _("Rename workout"),
        input = plan.title or _("Workout"),
        buttons = {{
            { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local newtitle = dialog:getInputText()
                UIManager:close(dialog)
                if newtitle and newtitle:gsub("%s", "") ~= "" then
                    plan.title = newtitle
                    local ok, rapidjson = pcall(require, "rapidjson")
                    if ok then
                        local eok, data = pcall(rapidjson.encode, plan, { pretty = true })
                        if not eok then eok, data = pcall(rapidjson.encode, plan) end
                        if eok and data and write_file(path, data) then
                            UIManager:show(InfoMessage:new{ text = _("Renamed.") })
                        else
                            UIManager:show(InfoMessage:new{ text = _("Could not save the rename.") })
                        end
                    end
                end
                if self._browse then UIManager:close(self._browse); self._browse = nil end
                self:openPlanMenu()
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function Workout:confirmDeletePlan(path, fname)
    UIManager:show(ConfirmBox:new{
        text = string.format(_("Delete this workout?\n%s\n\nThis cannot be undone."), fname),
        ok_text = _("Delete"),
        ok_callback = function()
            os.remove(path)
            if self._browse then UIManager:close(self._browse); self._browse = nil end
            self:openPlanMenu()
        end,
        cancel_text = _("Keep"),
    })
end

-- ---------- Recent / repeat --------------------------------------------------

function Workout:recentMenu()
    local entries = self:recentCompleted(10)
    if #entries == 0 then
        UIManager:show(InfoMessage:new{ text =
            _("No completed workouts logged yet.\nFinish a workout and tap 'Log this workout'.") })
        return
    end
    local items = {}
    for _k, e in ipairs(entries) do
        local label = string.format("%s  — %s", tostring(e.title or _("Workout")), tostring(e.date or ""))
        if e.notes and e.notes ~= "" then label = label .. "  (" .. tostring(e.notes) .. ")" end
        items[#items + 1] = { text = label, callback = function()
            self:recentActions(e)
        end }
    end
    self._recent = Menu:new{
        title = _("Recent / repeat"),
        item_table = items,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        onMenuSelect = function(_m, item) if item.callback then item.callback() end end,
        close_callback = function()
            if self._recent then UIManager:close(self._recent); self._recent = nil end
            self:openHome()
        end,
    }
    UIManager:show(self._recent)
end

function Workout:recentActions(entry)
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    dlg = ButtonDialog:new{
        title = string.format(_("%s\n%s"), tostring(entry.title or _("Workout")), tostring(entry.date or "")),
        buttons = {
            {{ text = _("Repeat this one"), callback = function()
                UIManager:close(dlg)
                self:repeatEntry(entry)
            end }},
            {{ text = _("Suggest another (AI)"), callback = function()
                UIManager:close(dlg)
                if self._recent then UIManager:close(self._recent); self._recent = nil end
                self:generateAI(_("Suggest a NEW workout that builds on my recent sessions but is different from them."))
            end }},
            {{ text = _("Cancel"), callback = function() UIManager:close(dlg) end }},
        },
    }
    UIManager:show(dlg)
end

function Workout:repeatEntry(entry)
    local path = entry.plan_ref
    if not path or path == "" or lfs.attributes(path, "mode") ~= "file" then
        UIManager:show(InfoMessage:new{ text =
            _("The saved plan for this session is no longer on the device.") })
        return
    end
    local plan, err = self:loadPlanFile(path)
    if not plan then
        UIManager:show(InfoMessage:new{ text = string.format(
            _("Could not load plan:\n%s"), tostring(err)) })
        return
    end
    if self._recent then UIManager:close(self._recent); self._recent = nil end
    self:startPlan(plan, path)
end

-- ---------- settings menu builders ------------------------------------------

function Workout:equipmentSubmenu()
    local items = {}
    for _k, e in ipairs(EQUIPMENT) do
        local key = e.key
        items[#items + 1] = {
            text = tostring(e.label),
            keep_menu_open = true,
            checked_func = function() return self:getPrefs().equipment[key] == true end,
            callback = function() self:toggleEquipment(key) end,
        }
    end
    return items
end

function Workout:focusSubmenu()
    local items = {}
    for _k, f in ipairs(FOCUS) do
        local key = f.key
        items[#items + 1] = {
            text = tostring(f.label),
            keep_menu_open = true,
            checked_func = function() return self:getPrefs().focus[key] == true end,
            callback = function() self:toggleFocus(key) end,
        }
    end
    return items
end

function Workout:sessionSubmenu()
    local items = {}
    for _k, m in ipairs(SESSION_CHOICES) do
        local minutes = m
        items[#items + 1] = {
            text = string.format(_("%d minutes"), minutes),
            keep_menu_open = true,
            checked_func = function() return self:getPrefs().session_minutes == minutes end,
            callback = function() self:setNumber("session_minutes", minutes) end,
        }
    end
    return items
end

function Workout:daysSubmenu()
    local items = {}
    for _k, d in ipairs(DAYS_CHOICES) do
        local days = d
        items[#items + 1] = {
            text = string.format(_("%d days / week"), days),
            keep_menu_open = true,
            checked_func = function() return self:getPrefs().days_per_week == days end,
            callback = function() self:setNumber("days_per_week", days) end,
        }
    end
    return items
end

function Workout:editGoalNote()
    local prefs = self:getPrefs()
    local dialog
    dialog = InputDialog:new{
        title = _("Goal note (free text)"),
        input = prefs.goal_note or "",
        input_hint = _("e.g. training for a 5k, bad knees, want bigger arms"),
        allow_newline = true,
        fullscreen = true,
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local note = dialog:getInputText() or ""
                UIManager:close(dialog)
                self:setNumber("goal_note", note)
                UIManager:show(InfoMessage:new{ text = _("Saved.") })
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function Workout:settingsSubmenu()
    return {
        {
            text_func = function()
                local n = #self:equipmentLabels(self:getPrefs())
                return string.format(_("Equipment (%d selected)"), n)
            end,
            sub_item_table_func = function() return self:equipmentSubmenu() end,
        },
        {
            text_func = function()
                local n = #self:focusLabels(self:getPrefs())
                return string.format(_("Goal focus (%d selected)"), n)
            end,
            sub_item_table_func = function() return self:focusSubmenu() end,
        },
        {
            text_func = function()
                return string.format(_("Session length: %d min"), self:getPrefs().session_minutes)
            end,
            sub_item_table_func = function() return self:sessionSubmenu() end,
        },
        {
            text_func = function()
                return string.format(_("Days per week: %d"), self:getPrefs().days_per_week)
            end,
            sub_item_table_func = function() return self:daysSubmenu() end,
        },
        {
            text = _("Goal note…"),
            keep_menu_open = true,
            callback = function() self:editGoalNote() end,
        },
    }
end

-- ---------- home launcher (WorkoutOpen) --------------------------------------

-- Return to The Desk home screen (falls through to the file manager if The Desk
-- isn't installed). Used when leaving Workout entirely.
function Workout:returnToDesk()
    UIManager:nextTick(function()
        UIManager:broadcastEvent(require("ui/event"):new("ShowTheDesk"))
    end)
end

-- Full-screen equipment + focus settings, reachable from the Workout home. Each
-- row toggles on tap and saves immediately (LuaSettings, persists across
-- restarts). Back/close returns to the Workout home.
function Workout:settingsView()
    local menu
    local function build()
        local prefs = self:getPrefs()
        local items = {}
        items[#items + 1] = { text = "—  " .. _("Equipment") .. "  —" }
        for _ei = 1, #EQUIPMENT do
            local e = EQUIPMENT[_ei]
            local on = prefs.equipment[e.key] == true
            items[#items + 1] = { text = (on and "[✓]  " or "[  ]  ") .. tostring(e.label), eq = e.key }
        end
        items[#items + 1] = { text = "—  " .. _("Focus") .. "  —" }
        for _fi = 1, #FOCUS do
            local f = FOCUS[_fi]
            local on = prefs.focus[f.key] == true
            items[#items + 1] = { text = (on and "[✓]  " or "[  ]  ") .. tostring(f.label), fc = f.key }
        end
        return items
    end
    menu = Menu:new{
        title = _("Equipment & goals"),
        subtitle = _("Tap to toggle — saved automatically"),
        item_table = build(),
        is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight(),
        onMenuSelect = function(_m, item)
            if item.eq then self:toggleEquipment(item.eq)
            elseif item.fc then self:toggleFocus(item.fc)
            else return end
            _m:switchItemTable(_("Equipment & goals"), build()) -- refresh the checkmarks in place
        end,
        close_callback = function()
            if self._settingsView then UIManager:close(self._settingsView); self._settingsView = nil end
            self:openHome() -- back to the Workout home
        end,
    }
    self._settingsView = menu
    UIManager:show(menu)
end

function Workout:openHome()
    local items = {
        { text = _("New workout (AI)"), callback = function() self:closeHome(); self:newWorkoutAI() end },
        { text = _("Build without AI"), callback = function() self:closeHome(); self:buildOffline() end },
        { text = _("My workouts"),      callback = function() self:closeHome(); self:openPlanMenu() end },
        { text = _("Recent / repeat"),  callback = function() self:closeHome(); self:recentMenu() end },
        { text = _("Equipment & goals"), callback = function() self:closeHome(); self:settingsView() end },
    }
    self._home = Menu:new{
        title = _("Workout"),
        item_table = items,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        onMenuSelect = function(_m, item) if item.callback then item.callback() end end,
        close_callback = function()
            if self._home then UIManager:close(self._home); self._home = nil end
            self:returnToDesk() -- leaving Workout returns to The Desk
        end,
    }
    UIManager:show(self._home)
end

function Workout:closeHome()
    if self._home then UIManager:close(self._home); self._home = nil end
end

-- ---------- wiring -----------------------------------------------------------

function Workout:onDispatcherRegisterActions()
    Dispatcher:registerAction("workout_new",
        { category = "none", event = "WorkoutNew",
          title = _("Workout: new (AI)"), general = true })
    Dispatcher:registerAction("workout_open",
        { category = "none", event = "WorkoutOpen",
          title = _("Workout: open"), general = true })
end

function Workout:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function Workout:addToMainMenu(menu_items)
    menu_items.workout = {
        text = _("Workout"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("New workout (AI)"), callback = function() self:newWorkoutAI() end },
            { text = _("Build without AI"), callback = function() self:buildOffline() end },
            { text = _("My workouts"), callback = function() self:openPlanMenu() end },
            { text = _("Recent / repeat"), callback = function() self:recentMenu() end },
            {
                text = _("Settings (equipment + goals)"),
                sub_item_table_func = function() return self:settingsSubmenu() end,
            },
            { text = _("Where is my data?"), keep_menu_open = true, callback = function()
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("Settings:\n%s\n\nSaved plans:\n%s\n\nHistory log:\n%s\n\nAI key is read from The Daily's config:\n%s\n\nNote: no speaker — interval changes flash the screen."),
                    SETTINGS_FILE, PLANS_DIR, LOG_FILE, CONFIG) })
            end },
        },
    }
end

function Workout:onWorkoutNew() self:newWorkoutAI(); return true end
function Workout:onWorkoutOpen() self:openHome(); return true end

return Workout
