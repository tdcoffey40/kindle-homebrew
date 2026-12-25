--[[--
Sketch — a finger-drawing notes pad for e-ink Kindles.

This device has NO stylus/pen digitizer, so you draw with a FINGER. e-ink refresh
is slow, so inking is done with fast/partial refresh: strokes look a little chunky
and lag the finger slightly. That is a hardware limitation, not a bug.

How it works
  * A full-screen InputContainer (covers_fullscreen) owns an offscreen 8bpp grey
    Blitbuffer `canvas_bb` sized to the WHOLE screen. All drawing happens into that
    buffer; paintTo() blits it to the screen each repaint.
  * The toolbar FLOATS over the bottom of the page, painted on top of the canvas.
    Tapping it never draws (the drawing gesture range excludes the toolbar strip).
    "Hide" collapses it to a thin "Tools" strip so you can write on the full page.
  * Finger input: a finger-down (touch/hold) starts a stroke; pan events drag it
    (points are interpolated so the line is continuous); pan_release/swipe ends it.
    A plain tap stamps a single dot. During a stroke we blit only the changed
    sub-region straight to the framebuffer and Screen:refreshFast() it, so inking
    stays responsive. When a dialog closes we do a full (flashing) refresh so the
    e-ink panel clears any ghost of the overlay.

Saving / Notes
  * PNG  -> /mnt/us/documents/Sketches/<stem>.png   (canvas_bb:writePNG, with a
    Screen:shot fallback). strokes vector JSON -> /mnt/us/apps/sketch/<stem>.strokes.json
    (so a sketch can be reopened and edited). Both share the same <stem>.
  * "To Text" sends the page image to the AI (vision) to transcribe the handwriting,
    opens the result in an editable dialog, and "Save to Notes" writes it as a real
    note to /mnt/us/documents/Notes/<stem>.md — the same store The Desk's Notes
    reads. So a handwritten sketch becomes a text note.

The AI endpoint/key/model are read from The Daily's config.lua [ai] block (never
hardcoded). The Kindle's old TLS stack needs modern negotiation forced on to reach
api.anthropic.com — see http_do.

Gallery: the menu lists saved .strokes.json files to reopen, plus "New sketch".
The Desk launcher fires the "SketchOpen" event to open a fresh canvas.
--]]--

local Button          = require("ui/widget/button")
local Dispatcher      = require("dispatcher")
local Font            = require("ui/font")
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local InfoMessage     = require("ui/widget/infomessage")
local InputContainer  = require("ui/widget/container/inputcontainer")
local Menu            = require("ui/widget/menu")
local UIManager       = require("ui/uimanager")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Blitbuffer      = require("ffi/blitbuffer")
local Screen          = require("device").screen
local lfs             = require("libs/libkoreader-lfs")
local logger          = require("logger")
local _               = require("gettext")

local SKETCH_DIR      = "/mnt/us/documents/Sketches"   -- PNG exports (user-visible)
local NOTES_DIR       = "/mnt/us/documents/Notes"      -- transcribed text notes
local APP_DIR         = "/mnt/us/apps/sketch"          -- stroke JSON (reopenable)
local THEDAILY_CONFIG = "/mnt/us/apps/thedaily/config.lua"  -- reused for its [ai] block

-- ============================================================================
-- small helpers
-- ============================================================================

local function mkdir_p(path)
    local cur = ""
    for part in path:gmatch("[^/]+") do cur = cur .. "/" .. part; lfs.mkdir(cur) end
    return lfs.attributes(path, "mode") == "directory"
end

local function read_file(p, mode)
    local f = io.open(p, mode or "r"); if not f then return nil end
    local s = f:read("*a"); f:close(); return s
end

local function write_file(p, d)
    local f = io.open(p, "w"); if not f then return false end
    f:write(d); f:close(); return true
end

local function clamp(v, lo, hi)
    if v < lo then return lo elseif v > hi then return hi else return v end
end

-- Stamp a filled disc into bb. paintCircle(cx, cy, r, color, w): a line width w
-- >= r fills the disc solid. Wrapped so a quirky build can't crash a stroke.
local function stamp(bb, x, y, r, color)
    pcall(function() bb:paintCircle(x, y, r, color, r) end)
end

-- Draw an interpolated line of discs from (x0,y0) to (x1,y1) so finger strokes
-- stay continuous even when pan events arrive coarsely.
local function draw_seg(bb, x0, y0, x1, y1, r, color, w, h)
    x0 = clamp(x0, r, w - 1 - r); y0 = clamp(y0, r, h - 1 - r)
    x1 = clamp(x1, r, w - 1 - r); y1 = clamp(y1, r, h - 1 - r)
    local dx, dy = x1 - x0, y1 - y0
    local dist = math.sqrt(dx * dx + dy * dy)
    local step = math.max(1, math.floor(r / 2))
    local n = math.max(1, math.floor(dist / step))
    for i = 0, n do
        local t = i / n
        stamp(bb, math.floor(x0 + dx * t + 0.5), math.floor(y0 + dy * t + 0.5), r, color)
    end
end

-- pen sizes
local PEN = { { label = _("Thin"),  r = 2 },
              { label = _("Med"),   r = 4 },
              { label = _("Thick"), r = 7 } }

-- ============================================================================
-- AI transcription (vision) — Anthropic / OpenAI, reused shape from The Daily
-- ============================================================================

-- HTTP with the Kindle TLS fix: the device's old luasec defaults to an outdated
-- protocol + strict cert verify that api.anthropic.com rejects, so for https we
-- force modern negotiation and skip verification.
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
        req.protocol = "any"; req.options = "all"; req.verify = "none"
    end
    local ok, code = requester.request(req)
    if not ok then return nil, tostring(code) end
    return table.concat(chunks), code
end

-- Base64 alphabet, indexed 0..63.
local B64_TBL = {}
do
    local s = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    for i = 1, 64 do B64_TBL[i - 1] = s:sub(i, i) end
end

-- Dependency-free base64 (arithmetic only; LuaJIT handles a few hundred KB
-- quickly enough). Used as a fallback when luasocket's mime filter is absent.
local function b64_pure(data)
    local out, oi = {}, 0
    local n = #data
    local byte, concat, floor, tbl = string.byte, table.concat, math.floor, B64_TBL
    local i = 1
    while i <= n do
        local b1 = byte(data, i)
        local b2 = byte(data, i + 1) -- nil past the end
        local b3 = byte(data, i + 2)
        out[oi + 1] = tbl[floor(b1 / 4)]
        out[oi + 2] = tbl[(b1 % 4) * 16 + (b2 and floor(b2 / 16) or 0)]
        out[oi + 3] = b2 and tbl[(b2 % 16) * 4 + (b3 and floor(b3 / 64) or 0)] or "="
        out[oi + 4] = b3 and tbl[b3 % 64] or "="
        oi = oi + 4
        i = i + 3
    end
    return concat(out)
end

-- Returns (b64) or (nil, reason). Tries luasocket's fast C mime filter first,
-- then falls back to the pure-Lua encoder so a missing/odd mime can't break us.
local function b64_bytes(data)
    if not data or #data == 0 then return nil, _("image data was empty") end
    local ok, mime = pcall(require, "mime")
    if ok and mime then
        local okl, ltn12 = pcall(require, "ltn12")
        if okl and ltn12 then
            local out = {}
            local okp = pcall(function()
                ltn12.pump.all(ltn12.source.string(data),
                    ltn12.sink.chain(mime.encode("base64"), ltn12.sink.table(out)))
            end)
            if okp then
                local s = (table.concat(out):gsub("%s", ""))
                if #s > 0 then return s end
            end
        end
    end
    -- Fallback: pure-Lua encoder.
    local okf, s = pcall(b64_pure, data)
    if okf and type(s) == "string" and #s > 0 then return s end
    return nil, string.format(_("base64 encoding failed (mime=%s)"), tostring(ok))
end

local function load_ai()
    local chunk = loadfile(THEDAILY_CONFIG)
    if not chunk then return nil end
    local ok, cfg = pcall(chunk)
    if not ok or type(cfg) ~= "table" then return nil end
    return cfg.ai
end

local TRANSCRIBE_SYSTEM = "You are a precise handwriting transcriber. Transcribe the handwritten note in the image into plain text. Preserve line breaks, bullet points and list structure. Output ONLY the transcribed text — no preamble, no commentary, no markdown code fences. If a word is illegible, write [?]."

-- Returns (text) on success or (nil, reason) with a human-readable failure.
local function transcribe(ai, b64)
    if not ai or not ai.endpoint or ai.endpoint == "" then
        return nil, _("no AI endpoint configured (add an [ai] block to The Daily's config)")
    end
    local ok, rj = pcall(require, "rapidjson")
    if not ok then return nil, _("JSON support unavailable") end
    local provider = ai.provider or (ai.endpoint:match("anthropic") and "anthropic" or "openai")

    local body, headers
    if provider == "anthropic" then
        body = rj.encode({
            model = ai.model or "claude-haiku-5-5",
            max_tokens = 2000,
            system = TRANSCRIBE_SYSTEM,
            messages = { {
                role = "user",
                content = {
                    { type = "image",
                      source = { type = "base64", media_type = "image/png", data = b64 } },
                    { type = "text", text = "Transcribe this handwritten note to plain text." },
                },
            } },
        })
        headers = {
            ["Content-Type"]      = "application/json",
            ["Content-Length"]    = tostring(#body),
            ["x-api-key"]         = ai.api_key or "",
            ["anthropic-version"] = "2023-06-01",
        }
    else
        body = rj.encode({
            model = ai.vision_model or ai.model or "gpt-4o-mini",
            messages = {
                { role = "system", content = TRANSCRIBE_SYSTEM },
                { role = "user", content = {
                    { type = "text", text = "Transcribe this handwritten note to plain text." },
                    { type = "image_url",
                      image_url = { url = "data:image/png;base64," .. b64 } },
                } },
            },
        })
        headers = {
            ["Content-Type"]   = "application/json",
            ["Content-Length"] = tostring(#body),
            ["Authorization"]  = "Bearer " .. (ai.api_key or ""),
        }
    end

    local resp, code = http_do{ url = ai.endpoint, method = "POST", body = body, headers = headers }
    if not resp then
        logger.warn("sketch: AI request failed:", code)
        return nil, string.format(_("network/TLS error: %s"), tostring(code))
    end
    local pok, parsed = pcall(rj.decode, resp)
    if not pok or not parsed then
        return nil, string.format(_("bad AI response (HTTP %s)"), tostring(code))
    end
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
        if parsed.error then
            return nil, string.format(_("API error (%s): %s"),
                tostring(parsed.error.type or code), tostring(parsed.error.message or ""))
        end
    else
        if parsed.choices and parsed.choices[1] and parsed.choices[1].message then
            return parsed.choices[1].message.content
        end
        if parsed.error then
            return nil, string.format(_("API error: %s"), tostring(parsed.error.message or code))
        end
    end
    return nil, string.format(_("unexpected AI response (HTTP %s)"), tostring(code))
end

-- ============================================================================
-- SketchCanvas — the full-screen drawing surface
-- ============================================================================

local SketchCanvas = InputContainer:extend{
    pen_idx = 2,          -- index into PEN
    erase   = false,
    strokes = nil,        -- list of { r=, erase=, points={ {x=,y=}, ... } }
    stem    = nil,        -- <stem> if reopened from gallery
    toolbar_visible = true,
}

function SketchCanvas:init()
    self.covers_fullscreen = true
    self.strokes = self.strokes or {}

    self.screen_w = Screen:getWidth()
    self.screen_h = Screen:getHeight()
    self.bar_h_full = Screen:scaleBySize(64)
    self.bar_h_mini = Screen:scaleBySize(40)

    -- the canvas buffer is the WHOLE screen; the toolbar floats over the bottom.
    self.canvas_x = 0
    self.canvas_y = 0
    self.canvas_w = self.screen_w
    self.canvas_h = self.screen_h

    -- offscreen 8bpp grey canvas (fallback to default type if TYPE_BB8 absent)
    local ok, bb = pcall(function()
        return Blitbuffer.new(self.canvas_w, self.canvas_h, Blitbuffer.TYPE_BB8)
    end)
    if not ok or not bb then
        bb = Blitbuffer.new(self.canvas_w, self.canvas_h)
    end
    self.canvas_bb = bb
    self.canvas_bb:fill(Blitbuffer.COLOR_WHITE)

    -- in-progress stroke bookkeeping
    self.cur = nil
    self.last_x, self.last_y = nil, nil
    self.drawing = false

    self.dimen = Geom:new{ x = 0, y = 0, w = self.screen_w, h = self.screen_h }

    -- render any reopened strokes onto the fresh canvas
    if #self.strokes > 0 then self:renderAll() end

    self:applyGeometry()
end

-- toolbar height for the current state
function SketchCanvas:_barH()
    return self.toolbar_visible and self.bar_h_full or self.bar_h_mini
end

-- (re)compute the drawable height + gesture ranges + widget tree. Call whenever
-- the toolbar is shown/hidden or its labels change.
function SketchCanvas:applyGeometry()
    self.drawable_h = self.screen_h - self:_barH()
    if self.drawable_h < 1 then self.drawable_h = self.screen_h end

    local draw_range = Geom:new{ x = 0, y = 0, w = self.screen_w, h = self.drawable_h }
    local full_range = Geom:new{ x = 0, y = 0, w = self.screen_w, h = self.screen_h }
    self.ges_events = {
        -- finger-down starts a stroke only inside the drawable area (not the bar)
        Touch       = { GestureRange:new{ ges = "touch",        range = draw_range } },
        Hold        = { GestureRange:new{ ges = "hold",         range = draw_range } },
        Tap         = { GestureRange:new{ ges = "tap",          range = draw_range } },
        -- drag + end can wander anywhere once a stroke is started
        HoldPan     = { GestureRange:new{ ges = "hold_pan",     range = full_range } },
        HoldRelease = { GestureRange:new{ ges = "hold_release", range = full_range } },
        Pan         = { GestureRange:new{ ges = "pan",          range = full_range } },
        PanRelease  = { GestureRange:new{ ges = "pan_release",  range = full_range } },
        Swipe       = { GestureRange:new{ ges = "swipe",        range = full_range } },
    }

    self[1] = self:_build()
end

-- ---- rendering -------------------------------------------------------------

function SketchCanvas:renderAll()
    self.canvas_bb:fill(Blitbuffer.COLOR_WHITE)
    for _idx, st in ipairs(self.strokes) do
        local color = st.erase and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK
        local pts = st.points or {}
        if #pts == 1 then
            stamp(self.canvas_bb,
                  clamp(pts[1].x, st.r, self.canvas_w - 1 - st.r),
                  clamp(pts[1].y, st.r, self.canvas_h - 1 - st.r), st.r, color)
        else
            for i = 2, #pts do
                draw_seg(self.canvas_bb, pts[i-1].x, pts[i-1].y, pts[i].x, pts[i].y,
                         st.r, color, self.canvas_w, self.canvas_h)
            end
        end
    end
end

function SketchCanvas:_penLabel()
    return string.format("%s %s", _("Pen:"), PEN[self.pen_idx].label)
end

-- Build the floating toolbar row for the current state.
function SketchCanvas:_toolbar()
    local defs
    if self.toolbar_visible then
        defs = {
            { text = self:_penLabel(),                              cb = function() self:cyclePen() end },
            { text = self.erase and _("Erase: ON") or _("Erase"),   cb = function() self:toggleErase() end },
            { text = _("Undo"),    cb = function() self:undo() end },
            { text = _("Clear"),   cb = function() self:confirmClear() end },
            { text = _("To Text"), cb = function() self:toText() end },
            { text = _("Save"),    cb = function() self:save() end },
            { text = _("Hide"),    cb = function() self:setToolbar(false) end },
            { text = _("Close"),   cb = function() self:onClose() end },
        }
    else
        defs = {
            { text = _("Tools"),   cb = function() self:setToolbar(true) end },
        }
    end
    local n = #defs
    local spacing = Screen:scaleBySize(4)
    local bw = math.floor((self.screen_w - (n + 1) * spacing) / n)
    local row = HorizontalGroup:new{ align = "center" }
    table.insert(row, HorizontalSpan:new{ width = spacing })
    for i, d in ipairs(defs) do
        table.insert(row, Button:new{
            text = d.text,
            width = bw,
            height = self:_barH() - Screen:scaleBySize(6),
            bordersize = Screen:scaleBySize(1),
            radius = 0,
            text_font_face = "cfont",
            text_font_size = self.toolbar_visible and 16 or 17,
            callback = d.cb,
        })
        if i < n then table.insert(row, HorizontalSpan:new{ width = spacing }) end
    end
    table.insert(row, HorizontalSpan:new{ width = spacing })
    return row
end

-- The widget tree is a tall spacer (where the canvas shows through) + toolbar.
function SketchCanvas:_build()
    return VerticalGroup:new{
        align = "left",
        VerticalSpan:new{ width = self.drawable_h },
        VerticalSpan:new{ width = Screen:scaleBySize(3) },
        self:_toolbar(),
    }
end

-- Blit the canvas over the whole screen, then paint the floating toolbar strip
-- (white backing + hairline + buttons) on top of it.
function SketchCanvas:paintTo(bb, x, y)
    bb:blitFrom(self.canvas_bb, x + self.canvas_x, y + self.canvas_y,
                0, 0, self.canvas_w, self.canvas_h)
    -- toolbar backing strip
    local strip_h = self.screen_h - self.drawable_h
    bb:paintRect(x, y + self.drawable_h, self.screen_w, strip_h, Blitbuffer.COLOR_WHITE)
    bb:paintRect(x, y + self.drawable_h, self.screen_w, Screen:scaleBySize(1),
                 Blitbuffer.COLOR_BLACK)
    -- buttons (the VerticalGroup spacer pushes them down to drawable_h)
    InputContainer.paintTo(self, bb, x, y)
end

-- repaint the whole surface with a flashing full refresh (clears e-ink ghosts)
function SketchCanvas:fullRefresh()
    UIManager:setDirty(self, "full")
end

function SketchCanvas:setToolbar(visible)
    self.toolbar_visible = visible
    self:applyGeometry()
    self:fullRefresh()
end

-- ---- live refresh of just the changed region ------------------------------

function SketchCanvas:refreshRegion(x0, y0, x1, y1, r)
    local pad = r + 2
    local minx = clamp(math.min(x0, x1) - pad, 0, self.canvas_w)
    local maxx = clamp(math.max(x0, x1) + pad, 0, self.canvas_w)
    -- never fast-refresh into the floating toolbar strip
    local miny = clamp(math.min(y0, y1) - pad, 0, self.drawable_h)
    local maxy = clamp(math.max(y0, y1) + pad, 0, self.drawable_h)
    local w = math.max(1, maxx - minx)
    local h = math.max(1, maxy - miny)
    if h < 1 then return end
    local sx, sy = self.canvas_x + minx, self.canvas_y + miny
    local okd = pcall(function()
        Screen.bb:blitFrom(self.canvas_bb, sx, sy, minx, miny, w, h)
        Screen:refreshFast(sx, sy, w, h)
    end)
    if not okd then
        UIManager:setDirty(self, "fast")
    end
end

-- ---- finger interaction ----------------------------------------------------

function SketchCanvas:_inCanvas(px, py)
    return px >= self.canvas_x and px < self.canvas_x + self.canvas_w
       and py >= self.canvas_y and py < self.canvas_y + self.drawable_h
end

function SketchCanvas:_startStroke(px, py)
    local lx = clamp(px - self.canvas_x, 0, self.canvas_w - 1)
    local ly = clamp(py - self.canvas_y, 0, self.canvas_h - 1)
    self.cur = { r = PEN[self.pen_idx].r, erase = self.erase, points = { { x = lx, y = ly } } }
    self.last_x, self.last_y = lx, ly
    self.drawing = true
end

function SketchCanvas:_extendStroke(px, py)
    if not self.drawing or not self.cur then return end
    local lx = clamp(px - self.canvas_x, 0, self.canvas_w - 1)
    local ly = clamp(py - self.canvas_y, 0, self.canvas_h - 1)
    local ox, oy = self.last_x, self.last_y
    local color = self.cur.erase and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK
    draw_seg(self.canvas_bb, ox, oy, lx, ly, self.cur.r, color,
             self.canvas_w, self.canvas_h)
    table.insert(self.cur.points, { x = lx, y = ly })
    self.last_x, self.last_y = lx, ly
    self:refreshRegion(ox, oy, lx, ly, self.cur.r)
end

function SketchCanvas:_endStroke()
    if self.drawing and self.cur and #self.cur.points > 0 then
        table.insert(self.strokes, self.cur)
    end
    self.drawing = false
    self.cur = nil
end

function SketchCanvas:onTouch(_, ges)
    if ges and ges.pos and self:_inCanvas(ges.pos.x, ges.pos.y) then
        self:_startStroke(ges.pos.x, ges.pos.y)
        return true
    end
    return false
end

function SketchCanvas:onHold(_, ges)
    if ges and ges.pos and self:_inCanvas(ges.pos.x, ges.pos.y) then
        self:_startStroke(ges.pos.x, ges.pos.y)
        return true
    end
    return false
end

function SketchCanvas:onPan(_, ges)
    if self.drawing and ges and ges.pos then
        self:_extendStroke(ges.pos.x, ges.pos.y)
        return true
    end
    return false
end

SketchCanvas.onHoldPan = SketchCanvas.onPan

function SketchCanvas:onPanRelease(_, ges)
    if self.drawing then
        if ges and ges.pos then self:_extendStroke(ges.pos.x, ges.pos.y) end
        self:_endStroke()
        return true
    end
    return false
end

SketchCanvas.onHoldRelease = SketchCanvas.onPanRelease
SketchCanvas.onSwipe = SketchCanvas.onPanRelease

-- A plain tap (finger down + up, no drag) stamps a single dot.
function SketchCanvas:onTap(_, ges)
    if not (ges and ges.pos and self:_inCanvas(ges.pos.x, ges.pos.y)) then return false end
    local r = PEN[self.pen_idx].r
    local lx = clamp(ges.pos.x - self.canvas_x, r, self.canvas_w - 1 - r)
    local ly = clamp(ges.pos.y - self.canvas_y, r, self.canvas_h - 1 - r)
    local color = self.erase and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK
    stamp(self.canvas_bb, lx, ly, r, color)
    table.insert(self.strokes, { r = r, erase = self.erase, points = { { x = lx, y = ly } } })
    self.drawing = false
    self.cur = nil
    self:refreshRegion(lx, ly, lx, ly, r)
    return true
end

-- clear the panel cleanly when first shown (no ghost of the previous screen)
function SketchCanvas:onShow()
    self:fullRefresh()
    return false
end

-- ---- an InfoMessage that clears its own ghost on dismiss -------------------

function SketchCanvas:msg(text, timeout)
    local im = InfoMessage:new{ text = text, timeout = timeout }
    im.dismiss_callback = function() self:fullRefresh() end
    UIManager:show(im)
end

-- ---- toolbar actions -------------------------------------------------------

function SketchCanvas:cyclePen()
    self.pen_idx = (self.pen_idx % #PEN) + 1
    self.erase = false
    self:applyGeometry()
    UIManager:setDirty(self, "ui")
end

function SketchCanvas:toggleErase()
    self.erase = not self.erase
    self:applyGeometry()
    UIManager:setDirty(self, "ui")
end

function SketchCanvas:undo()
    if #self.strokes == 0 then
        self:msg(_("Nothing to undo."), 1)
        return
    end
    table.remove(self.strokes)
    self:renderAll()
    self:fullRefresh()
end

function SketchCanvas:confirmClear()
    local ButtonDialog = require("ui/widget/buttondialog")
    local bd
    bd = ButtonDialog:new{
        title = _("Clear the whole sketch?"),
        title_align = "center",
        buttons = {{
            { text = _("Cancel"), callback = function()
                UIManager:close(bd); self:fullRefresh()
            end },
            { text = _("Clear"), callback = function()
                UIManager:close(bd)
                self.strokes = {}
                self.canvas_bb:fill(Blitbuffer.COLOR_WHITE)
                self:fullRefresh()
            end },
        }},
    }
    UIManager:show(bd)
end

-- ---- export (PNG + strokes JSON), no UI ------------------------------------

-- Returns (png_path or nil, stem, json_ok).
function SketchCanvas:_export()
    mkdir_p(SKETCH_DIR)
    mkdir_p(APP_DIR)
    local stem = self.stem or os.date("Sketch-%Y-%m-%d-%H%M%S")
    self.stem = stem

    local json_ok = false
    local okj, rapidjson = pcall(require, "rapidjson")
    if okj then
        local enc_ok, enc = pcall(rapidjson.encode, {
            w = self.canvas_w, h = self.canvas_h, strokes = self.strokes,
        })
        if enc_ok and enc then
            json_ok = write_file(APP_DIR .. "/" .. stem .. ".strokes.json", enc)
        end
    end

    local png_path = SKETCH_DIR .. "/" .. stem .. ".png"
    local png_ok = false
    if self.canvas_bb.writePNG then
        local ok = pcall(function() self.canvas_bb:writePNG(png_path) end)
        if ok and lfs.attributes(png_path, "mode") == "file" then png_ok = true end
    end
    if not png_ok then
        pcall(function() if Screen.shot then Screen:shot(png_path) end end)
        if lfs.attributes(png_path, "mode") == "file" then png_ok = true end
    end

    logger.info("sketch: export png_ok=", tostring(png_ok), "json_ok=", tostring(json_ok))
    return (png_ok and png_path or nil), stem, json_ok
end

function SketchCanvas:save()
    local png_path, stem, json_ok = self:_export()
    local json_path = APP_DIR .. "/" .. stem .. ".strokes.json"
    local msg
    if png_path and json_ok then
        msg = string.format(_("Saved.\nPNG: %s\nStrokes: %s"), png_path, json_path)
    elseif json_ok then
        msg = string.format(_("Strokes saved, but the PNG export failed.\n%s"), json_path)
    elseif png_path then
        msg = string.format(_("PNG saved, but the strokes file failed.\n%s"), png_path)
    else
        msg = _("Could not save the sketch.")
    end
    self:msg(msg)
end

-- ---- AI transcription -> Notes ---------------------------------------------

function SketchCanvas:toText()
    if #self.strokes == 0 then
        self:msg(_("Nothing to transcribe — write something first.")); return
    end
    local png_path = self:_export()
    if not png_path then
        self:msg(_("Could not render the page for transcription.")); return
    end
    local ai = load_ai()
    local wait = InfoMessage:new{ text = _("Transcribing your note with AI…") }
    UIManager:show(wait)
    -- let the InfoMessage paint, then do the (blocking) network call
    UIManager:nextTick(function()
        local text, err
        local raw = read_file(png_path, "rb")
        if not raw then
            err = string.format(_("could not read the exported PNG (%s)"), tostring(png_path))
        elseif #raw == 0 then
            err = _("the exported PNG was empty (0 bytes)")
        else
            local b64, berr = b64_bytes(raw)
            if not b64 then
                err = berr or _("could not encode the page image")
            else
                text, err = transcribe(ai, b64)
            end
        end
        UIManager:close(wait)
        self:fullRefresh()
        if text and text:gsub("%s", "") ~= "" then
            self:reviewTranscription(text)
        else
            self:msg(string.format(_("Transcription failed:\n%s"),
                err or _("the AI returned no text")))
        end
    end)
end

function SketchCanvas:reviewTranscription(text)
    local InputDialog = require("ui/widget/inputdialog")
    local dlg
    dlg = InputDialog:new{
        title = _("Transcription — edit, then save to Notes"),
        input = text or "",
        input_hint = _("Transcribed text…"),
        allow_newline = true,
        fullscreen = true,
        buttons = {{
            { text = _("Discard"), id = "close", callback = function()
                UIManager:close(dlg); self:fullRefresh()
            end },
            { text = _("Save to Notes"), is_enter_default = true, callback = function()
                local t = dlg:getInputText()
                UIManager:close(dlg)
                self:saveNote(t)
            end },
        }},
    }
    UIManager:show(dlg)
    if dlg.onShowKeyboard then pcall(function() dlg:onShowKeyboard() end) end
end

function SketchCanvas:saveNote(text)
    if not text or text:gsub("%s", "") == "" then
        self:msg(_("Empty — nothing saved to Notes.")); return
    end
    mkdir_p(NOTES_DIR)
    local stem = self.stem or os.date("Sketch-%Y-%m-%d-%H%M%S")
    local path = NOTES_DIR .. "/" .. stem .. ".md"
    local header = string.format("# %s\n\n_Transcribed from handwritten sketch %s.png_\n\n",
                                 stem, stem)
    local ok = write_file(path, header .. text)
    self:msg(ok and string.format(_("Saved to Notes:\n%s"), path)
                 or _("Could not save the note."))
end

-- ---- close -----------------------------------------------------------------

function SketchCanvas:onClose()
    UIManager:close(self)
    return true
end

function SketchCanvas:onCloseWidget()
    if self.canvas_bb and self.canvas_bb.free then pcall(function() self.canvas_bb:free() end) end
    -- return to The Desk home screen (falls through to file manager if not installed)
    UIManager:nextTick(function()
        UIManager:broadcastEvent(require("ui/event"):new("ShowTheDesk"))
    end)
end

-- ============================================================================
-- plugin wiring
-- ============================================================================

local Sketch = WidgetContainer:extend{ name = "sketch", is_doc_only = false }

function Sketch:onDispatcherRegisterActions()
    Dispatcher:registerAction("sketch_open",
        { category = "none", event = "SketchOpen",
          title = _("Sketch: new canvas"), general = true })
end

function Sketch:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function Sketch:addToMainMenu(menu_items)
    menu_items.sketch = {
        text = _("Sketch"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("New sketch"),
              callback = function() self:newSketch() end },
            { text = _("Open sketch…"),
              callback = function() self:openGallery() end },
        },
    }
end

function Sketch:onSketchOpen()
    self:newSketch()
    return true
end

function Sketch:newSketch(strokes, stem)
    mkdir_p(SKETCH_DIR)
    mkdir_p(APP_DIR)
    local view = SketchCanvas:new{ strokes = strokes or {}, stem = stem }
    UIManager:show(view, "full")
end

-- list saved sketches by their *.strokes.json files (newest first)
function Sketch:listSketches()
    local items = {}
    if lfs.attributes(APP_DIR, "mode") == "directory" then
        local files = {}
        for f in lfs.dir(APP_DIR) do
            local stem = f:match("^(.+)%.strokes%.json$")
            if stem then
                files[#files + 1] = { stem = stem, path = APP_DIR .. "/" .. f }
            end
        end
        table.sort(files, function(a, b) return a.stem > b.stem end)
        items = files
    end
    return items
end

function Sketch:openGallery()
    mkdir_p(APP_DIR)
    local saved = self:listSketches()
    local item_table = {
        { text = _("New sketch"),
          callback = function()
              if self._gallery then UIManager:close(self._gallery); self._gallery = nil end
              self:newSketch()
          end },
    }
    for _idx, s in ipairs(saved) do
        item_table[#item_table + 1] = {
            text = s.stem,
            callback = function()
                if self._gallery then UIManager:close(self._gallery); self._gallery = nil end
                self:openSketchFile(s.path, s.stem)
            end,
        }
    end
    if #saved == 0 then
        item_table[#item_table + 1] = {
            text = _("(no saved sketches yet)"),
            callback = function() end,
        }
    end
    self._gallery = Menu:new{
        title = _("Sketch — open or start new"),
        item_table = item_table,
        is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight(),
        onMenuSelect = function(_m, item) if item.callback then item.callback() end end,
        close_callback = function()
            if self._gallery then UIManager:close(self._gallery); self._gallery = nil end
        end,
    }
    UIManager:show(self._gallery)
end

function Sketch:openSketchFile(path, stem)
    local data = read_file(path)
    local strokes = {}
    if data then
        local okj, rapidjson = pcall(require, "rapidjson")
        if okj then
            local pok, parsed = pcall(rapidjson.decode, data)
            if pok and type(parsed) == "table" and type(parsed.strokes) == "table" then
                strokes = parsed.strokes
            end
        end
    end
    self:newSketch(strokes, stem)
end

return Sketch
