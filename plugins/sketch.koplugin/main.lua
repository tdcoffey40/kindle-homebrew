--[[--
Sketch — a finger-drawing sketch pad for e-ink Kindles.

This device has NO stylus/pen digitizer, so you draw with a FINGER. e-ink refresh
is slow, so inking is done with fast/partial refresh: strokes look a little chunky
and lag the finger slightly. That is a hardware limitation, not a bug.

How it works
  * A full-screen InputContainer (covers_fullscreen) owns an offscreen 8bpp grey
    Blitbuffer `canvas_bb` sized to the drawing area. All drawing happens into
    that buffer; paintTo() blits it to the screen each repaint.
  * Finger input: a finger-down (touch/hold) starts a stroke; pan events drag it
    (points are interpolated so the line is continuous); pan_release/swipe ends
    it. A plain tap stamps a single dot. During a stroke we blit only the changed
    sub-region straight to the framebuffer and Screen:refreshFast() it, so inking
    stays responsive.
  * Toolbar buttons sit BELOW the canvas (outside the draw region) so tapping them
    never draws: Pen thickness (Thin/Med/Thick), Eraser, Undo, Clear, Save, Close.

Saving
  * PNG  -> /mnt/us/documents/Sketches/<timestamp>.png   (canvas_bb:writePNG, with
    a Screen:shot fallback if PNG export is unavailable)
  * strokes vector JSON -> /mnt/us/apps/sketch/<timestamp>.strokes.json  (so a
    sketch can be reopened and edited). The two share the same <timestamp> stem.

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

local SKETCH_DIR = "/mnt/us/documents/Sketches"   -- PNG exports (user-visible)
local APP_DIR    = "/mnt/us/apps/sketch"          -- stroke JSON (reopenable)

-- ============================================================================
-- small helpers
-- ============================================================================

local function mkdir_p(path)
    local cur = ""
    for part in path:gmatch("[^/]+") do cur = cur .. "/" .. part; lfs.mkdir(cur) end
    return lfs.attributes(path, "mode") == "directory"
end

local function read_file(p)
    local f = io.open(p, "r"); if not f then return nil end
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
-- SketchCanvas — the full-screen drawing surface
-- ============================================================================

local SketchCanvas = InputContainer:extend{
    pen_idx = 2,          -- index into PEN
    erase   = false,
    strokes = nil,        -- list of { r=, erase=, points={ {x=,y=}, ... } }
    stem    = nil,        -- <timestamp> stem if reopened from gallery
}

function SketchCanvas:init()
    self.covers_fullscreen = true
    self.strokes = self.strokes or {}

    self.screen_w = Screen:getWidth()
    self.screen_h = Screen:getHeight()
    self.toolbar_h = Screen:scaleBySize(72)
    self.canvas_x = 0
    self.canvas_y = 0
    self.canvas_w = self.screen_w
    self.canvas_h = self.screen_h - self.toolbar_h
    if self.canvas_h < 1 then self.canvas_h = self.screen_h end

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

    self.dimen = Geom:new{ x = 0, y = 0, w = self.screen_w, h = self.screen_h }
    local canvas_range = Geom:new{ x = self.canvas_x, y = self.canvas_y,
                                   w = self.canvas_w, h = self.canvas_h }
    local full_range = Geom:new{ x = 0, y = 0, w = self.screen_w, h = self.screen_h }
    self.ges_events = {
        -- finger-down starts a stroke (only inside the canvas, not the toolbar)
        Touch      = { GestureRange:new{ ges = "touch",       range = canvas_range } },
        Hold       = { GestureRange:new{ ges = "hold",        range = canvas_range } },
        HoldPan    = { GestureRange:new{ ges = "hold_pan",    range = full_range } },
        HoldRelease= { GestureRange:new{ ges = "hold_release",range = full_range } },
        -- drag + end can wander anywhere once started
        Pan        = { GestureRange:new{ ges = "pan",         range = full_range } },
        PanRelease = { GestureRange:new{ ges = "pan_release", range = full_range } },
        Swipe      = { GestureRange:new{ ges = "swipe",       range = full_range } },
        Tap        = { GestureRange:new{ ges = "tap",         range = canvas_range } },
    }

    -- render any reopened strokes onto the fresh canvas
    if #self.strokes > 0 then self:renderAll() end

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

function SketchCanvas:_toolbar()
    local defs = {
        { text = self:_penLabel(),
          cb = function() self:cyclePen() end },
        { text = self.erase and _("Erase: ON") or _("Eraser"),
          cb = function() self:toggleErase() end },
        { text = _("Undo"),  cb = function() self:undo() end },
        { text = _("Clear"), cb = function() self:confirmClear() end },
        { text = _("Save"),  cb = function() self:save() end },
        { text = _("Close"), cb = function() self:onClose() end },
    }
    local n = #defs
    local spacing = Screen:scaleBySize(4)
    local bw = math.floor((self.screen_w - (n + 1) * spacing) / n)
    local row = HorizontalGroup:new{ align = "center" }
    table.insert(row, HorizontalSpan:new{ width = spacing })
    for i, d in ipairs(defs) do
        table.insert(row, Button:new{
            text = d.text,
            width = bw,
            height = self.toolbar_h - Screen:scaleBySize(6),
            bordersize = Screen:scaleBySize(1),
            radius = 0,
            text_font_face = "cfont",
            text_font_size = 17,
            callback = d.cb,
        })
        if i < n then table.insert(row, HorizontalSpan:new{ width = spacing }) end
    end
    table.insert(row, HorizontalSpan:new{ width = spacing })
    return row
end

-- The widget tree is just a tall spacer (where the canvas blits) + the toolbar.
function SketchCanvas:_build()
    return VerticalGroup:new{
        align = "left",
        VerticalSpan:new{ width = self.canvas_h },
        VerticalSpan:new{ width = Screen:scaleBySize(3) },
        self:_toolbar(),
    }
end

-- Paint the toolbar via the normal container, then blit the canvas over the top
-- region so finger ink shows. A hairline separates canvas from toolbar.
function SketchCanvas:paintTo(bb, x, y)
    bb:paintRect(x, y, self.screen_w, self.screen_h, Blitbuffer.COLOR_WHITE)
    InputContainer.paintTo(self, bb, x, y)
    bb:blitFrom(self.canvas_bb, x + self.canvas_x, y + self.canvas_y,
                0, 0, self.canvas_w, self.canvas_h)
    bb:paintRect(x, y + self.canvas_h, self.screen_w, Screen:scaleBySize(1),
                 Blitbuffer.COLOR_BLACK)
end

function SketchCanvas:rebuildToolbar()
    self[1] = self:_build()
    UIManager:setDirty(self, "ui")
end

-- ---- live refresh of just the changed region ------------------------------

function SketchCanvas:refreshRegion(x0, y0, x1, y1, r)
    local pad = r + 2
    local minx = clamp(math.min(x0, x1) - pad, 0, self.canvas_w)
    local miny = clamp(math.min(y0, y1) - pad, 0, self.canvas_h)
    local maxx = clamp(math.max(x0, x1) + pad, 0, self.canvas_w)
    local maxy = clamp(math.max(y0, y1) + pad, 0, self.canvas_h)
    local w = math.max(1, maxx - minx)
    local h = math.max(1, maxy - miny)
    local sx, sy = self.canvas_x + minx, self.canvas_y + miny
    local okd = pcall(function()
        Screen.bb:blitFrom(self.canvas_bb, sx, sy, minx, miny, w, h)
        Screen:refreshFast(sx, sy, w, h)
    end)
    if not okd then
        -- fall back to a widget repaint if direct framebuffer access failed
        UIManager:setDirty(self, "fast")
    end
end

-- ---- finger interaction ----------------------------------------------------

function SketchCanvas:_inCanvas(px, py)
    return px >= self.canvas_x and px < self.canvas_x + self.canvas_w
       and py >= self.canvas_y and py < self.canvas_y + self.canvas_h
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
    -- any lingering touch-started stroke is just this dot
    self.drawing = false
    self.cur = nil
    self:refreshRegion(lx, ly, lx, ly, r)
    return true
end

-- ---- toolbar actions -------------------------------------------------------

function SketchCanvas:cyclePen()
    self.pen_idx = (self.pen_idx % #PEN) + 1
    self.erase = false
    self:rebuildToolbar()
end

function SketchCanvas:toggleErase()
    self.erase = not self.erase
    self:rebuildToolbar()
end

function SketchCanvas:undo()
    if #self.strokes == 0 then
        UIManager:show(InfoMessage:new{ timeout = 1, text = _("Nothing to undo.") })
        return
    end
    table.remove(self.strokes)
    self:renderAll()
    UIManager:setDirty(self, "ui")
end

function SketchCanvas:confirmClear()
    local ButtonDialog = require("ui/widget/buttondialog")
    local bd
    bd = ButtonDialog:new{
        title = _("Clear the whole sketch?"),
        title_align = "center",
        buttons = {{
            { text = _("Cancel"), callback = function() UIManager:close(bd) end },
            { text = _("Clear"), callback = function()
                UIManager:close(bd)
                self.strokes = {}
                self.canvas_bb:fill(Blitbuffer.COLOR_WHITE)
                UIManager:setDirty(self, "ui")
            end },
        }},
    }
    UIManager:show(bd)
end

-- ---- save ------------------------------------------------------------------

function SketchCanvas:save()
    mkdir_p(SKETCH_DIR)
    mkdir_p(APP_DIR)
    local stem = self.stem or os.date("Sketch-%Y-%m-%d-%H%M%S")
    self.stem = stem

    -- 1) always persist the stroke vectors (so the sketch is reopenable)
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

    -- 2) export a PNG. Prefer canvas_bb:writePNG; fall back to Screen:shot.
    local png_path = SKETCH_DIR .. "/" .. stem .. ".png"
    local png_ok, png_how = false, nil
    if self.canvas_bb.writePNG then
        local ok = pcall(function() self.canvas_bb:writePNG(png_path) end)
        if ok and lfs.attributes(png_path, "mode") == "file" then
            png_ok, png_how = true, "writePNG"
        end
    end
    if not png_ok then
        local ok = pcall(function()
            if Screen.shot then Screen:shot(png_path) end
        end)
        if ok and lfs.attributes(png_path, "mode") == "file" then
            png_ok, png_how = true, "screenshot"
        end
    end

    local msg
    if png_ok and json_ok then
        msg = string.format(_("Saved.\nPNG: %s\nStrokes: %s"),
                            png_path, APP_DIR .. "/" .. stem .. ".strokes.json")
    elseif json_ok then
        msg = string.format(_("Strokes saved, but the PNG export failed.\n%s"),
                            APP_DIR .. "/" .. stem .. ".strokes.json")
    elseif png_ok then
        msg = string.format(_("PNG saved, but the strokes file failed.\n%s"), png_path)
    else
        msg = _("Could not save the sketch.")
    end
    logger.info("sketch: save png_ok=", tostring(png_ok), "how=", tostring(png_how),
                "json_ok=", tostring(json_ok))
    UIManager:show(InfoMessage:new{ text = msg })
end

function SketchCanvas:onClose()
    if self.canvas_bb and self.canvas_bb.free then pcall(function() self.canvas_bb:free() end) end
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
    UIManager:show(view)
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
