--[[--
Workout — build interval workouts (with help from an AI coach) and run them on a
full-screen e-ink interval timer.

DEVICE REALITY: finger touch only, NO speaker/audio/vibration, no Bluetooth,
WiFi only, slow e-ink refresh, LuaJIT (Lua 5.1). A timer here can ONLY signal
visually: a large MM:SS countdown and a full-screen flash (full refresh) on each
interval change. There is no beep.

Plans are stored on the device at:  /mnt/us/apps/workout/plans/<timestamp>.json
The AI key is NEVER hardcoded — it is read at run time from The Daily's config
(/mnt/us/apps/thedaily/config.lua) via loadfile, reusing its `ai` block.

Plan JSON schema:
    { "title": "Full body",
      "intervals": [ { "label": "Warm up - jog in place", "seconds": 120 },
                     { "label": "Rest", "seconds": 30 }, ... ] }
--]]--

local Blitbuffer      = require("ffi/blitbuffer")
local Button          = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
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
-- Reuse The Daily's config so there is ONE place on the device holding the key.
local CONFIG    = "/mnt/us/apps/thedaily/config.lua"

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
        for _, iv in ipairs(ivs) do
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

-- Parse a manual text plan: one "label | seconds" per line ("#" lines ignored).
local function parse_manual(text)
    local plan = { title = "Manual workout", intervals = {} }
    for line in ((text or "") .. "\n"):gmatch("(.-)\n") do
        local l = line:gsub("^%s+", ""):gsub("%s+$", "")
        if l ~= "" and not l:match("^#") then
            local label, secs = l:match("^(.-)%s*|%s*(%d+)%s*$")
            if label and secs then
                label = label:gsub("%s+$", "")
                local n = tonumber(secs)
                if label ~= "" and n and n > 0 then
                    plan.intervals[#plan.intervals + 1] = { label = label, seconds = math.floor(n) }
                end
            end
        end
    end
    return plan
end

-- ============================================================================
-- Full-screen interval timer widget
-- ============================================================================

local WorkoutRunner = InputContainer:extend{
    plan = nil,       -- { title, intervals = { {label, seconds}, ... } }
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
    -- (Children/buttons are tried first during event propagation, so they win.)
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

function WorkoutRunner:_buttonRow()
    local bw = math.floor((self.width - Screen:scaleBySize(80)) / 3)
    local gap = Screen:scaleBySize(16)
    if self.done then
        return HorizontalGroup:new{
            align = "center",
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
end

-- ============================================================================
-- Plugin
-- ============================================================================

local Workout = WidgetContainer:extend{ name = "workout", is_doc_only = false }

-- ---------- config / AI ------------------------------------------------------

function Workout:loadAI()
    if lfs.attributes(CONFIG, "mode") ~= "file" then return nil end
    local chunk = loadfile(CONFIG); if not chunk then return nil end
    local ok, cfg = pcall(chunk)
    if not ok or type(cfg) ~= "table" then return nil end
    return cfg.ai
end

-- Returns a (raw, unnormalized) plan table, or nil + error string.
function Workout:aiWorkout(ai, description)
    if not ai or not ai.api_key or ai.api_key == "" then
        return nil, _("no API key in config")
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
        "Include warm up and cool down. Keep labels under ~40 chars.",
        "Note: the device has NO audio, so the user only sees the label and a countdown.",
    }, "\n")

    local body = rapidjson.encode({
        model = ai.model or "claude-haiku-5-5",
        max_tokens = 1500,
        system = system,
        messages = { { role = "user", content = description } },
    })
    local headers = {
        ["Content-Type"]      = "application/json",
        ["Content-Length"]    = tostring(#body),
        ["x-api-key"]         = ai.api_key,
        ["anthropic-version"] = "2023-06-01",
    }
    local resp, err = http_do{ url = endpoint, method = "POST", body = body, headers = headers }
    if not resp then return nil, err or _("request failed") end

    local pok, parsed = pcall(rapidjson.decode, resp)
    if not pok or type(parsed) ~= "table" then return nil, _("bad API response") end
    if parsed.error then
        return nil, (parsed.error.message or _("API error"))
    end
    local text = parsed.content and parsed.content[1] and parsed.content[1].text
    if not text then return nil, _("empty AI reply") end

    -- The model may wrap JSON in prose/code fences; grab the first {...} block.
    local jsontext = text:match("%b{}") or text
    local jok, plan = pcall(rapidjson.decode, jsontext)
    if not jok or type(plan) ~= "table" or type(plan.intervals) ~= "table" then
        return nil, _("could not parse plan JSON")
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

-- ---------- running a plan ---------------------------------------------------

function Workout:startPlan(plan)
    plan = normalize_plan(plan)
    if #plan.intervals == 0 then
        UIManager:show(InfoMessage:new{ text = _("This plan has no intervals.") })
        return
    end
    UIManager:show(WorkoutRunner:new{ plan = plan })
end

function Workout:offerStart(plan, path)
    local ConfirmBox = require("ui/widget/confirmbox")
    local msg = string.format(_("Saved \"%s\" — %d intervals.%s\n\nStart the timer now?"),
        plan.title or _("Workout"), #plan.intervals,
        path and ("\n" .. path) or "")
    UIManager:show(ConfirmBox:new{
        text = msg,
        ok_text = _("Start"),
        ok_callback = function() self:startPlan(plan) end,
        cancel_text = _("Later"),
    })
end

-- ---------- menu actions -----------------------------------------------------

function Workout:newWorkoutAI()
    local dialog
    dialog = InputDialog:new{
        title = _("Describe your workout"),
        input = "",
        input_hint = _("e.g. 40 min full body, dumbbells + bands"),
        allow_newline = true,
        fullscreen = true,
        buttons = {{
            { text = _("Cancel"), id = "close",
              callback = function() UIManager:close(dialog) end },
            { text = _("Generate"), is_enter_default = true, callback = function()
                local desc = dialog:getInputText()
                UIManager:close(dialog)
                if not desc or desc:gsub("%s", "") == "" then
                    UIManager:show(InfoMessage:new{ text = _("Please describe the workout you want.") })
                    return
                end
                self:generateAI(desc)
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function Workout:generateAI(desc)
    NetworkMgr:runWhenOnline(function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local ai = self:loadAI()
            if not ai or not ai.api_key or ai.api_key == "" then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("No AI key found in:\n%s\n\nUse 'Manual plan' to build one by hand."),
                    CONFIG) })
                return
            end
            Trapper:info(_("Asking the coach to build your workout…"))
            local raw, err = self:aiWorkout(ai, desc)
            Trapper:reset()
            if not raw then
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("AI workout failed:\n%s"), tostring(err or "?")) })
                return
            end
            local plan = normalize_plan(raw)
            if #plan.intervals == 0 then
                UIManager:show(InfoMessage:new{ text = _("The AI plan had no usable intervals.") })
                return
            end
            local path = self:savePlan(plan)
            self:offerStart(plan, path)
        end)
    end)
end

function Workout:manualPlan()
    local sample = "Warm up | 120\nWork | 45\nRest | 15\nWork | 45\nRest | 15\nCool down | 120"
    local dialog
    dialog = InputDialog:new{
        title = _("Manual plan — one 'label | seconds' per line"),
        input = sample,
        input_hint = _("Warm up | 120"),
        allow_newline = true,
        fullscreen = true,
        buttons = {{
            { text = _("Cancel"), id = "close",
              callback = function() UIManager:close(dialog) end },
            { text = _("Save & start"), is_enter_default = true, callback = function()
                local text = dialog:getInputText()
                UIManager:close(dialog)
                local plan = parse_manual(text)
                if #plan.intervals == 0 then
                    UIManager:show(InfoMessage:new{ text =
                        _("No valid 'label | seconds' lines found.") })
                    return
                end
                local path = self:savePlan(plan)
                self:offerStart(plan, path)
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function Workout:openPlanMenu()
    mkdir_p(PLANS_DIR)
    local files = {}
    if lfs.attributes(PLANS_DIR, "mode") == "directory" then
        for f in lfs.dir(PLANS_DIR) do
            if f:match("%.json$") then files[#files + 1] = f end
        end
    end
    table.sort(files, function(a, b) return a > b end)  -- newest first (timestamp names)
    if #files == 0 then
        UIManager:show(InfoMessage:new{ text =
            _("No saved plans yet.\nCreate one with 'New workout (AI)' or 'Manual plan'.") })
        return
    end
    local items = {}
    for _idx, f in ipairs(files) do
        local path = PLANS_DIR .. "/" .. f
        local plan = self:loadPlanFile(path)
        local label = f
        if plan then
            label = string.format("%s  (%d intervals)  — %s",
                plan.title or _("Workout"), #plan.intervals, f)
        end
        items[#items + 1] = { text = label, callback = function()
            if self._browse then UIManager:close(self._browse) end
            local p, err = self:loadPlanFile(path)
            if not p then
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("Could not load plan:\n%s"), tostring(err)) })
                return
            end
            self:startPlan(p)
        end }
    end
    self._browse = Menu:new{
        title = _("Your workouts"),
        item_table = items,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        onMenuSelect = function(_m, item) if item.callback then item.callback() end end,
        close_callback = function() if self._browse then UIManager:close(self._browse) end end,
    }
    UIManager:show(self._browse)
end

-- ---------- wiring -----------------------------------------------------------

function Workout:onDispatcherRegisterActions()
    Dispatcher:registerAction("workout_new",
        { category = "none", event = "WorkoutNew",
          title = _("Workout: new (AI)"), general = true })
    Dispatcher:registerAction("workout_open",
        { category = "none", event = "WorkoutOpen",
          title = _("Workout: open a plan"), general = true })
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
            { text = _("Today's workout / open a plan"), callback = function() self:openPlanMenu() end },
            { text = _("Manual plan"), callback = function() self:manualPlan() end },
            { text = _("Where are my plans?"), keep_menu_open = true, callback = function()
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("Plans are saved to:\n%s\n\nThe AI key is read from The Daily's config:\n%s\n\nNote: this device has no speaker — interval changes flash the screen instead of beeping."),
                    PLANS_DIR, CONFIG) })
            end },
        },
    }
end

function Workout:onWorkoutNew() self:newWorkoutAI(); return true end
function Workout:onWorkoutOpen() self:openPlanMenu(); return true end

return Workout
