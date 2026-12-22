--[[--
The Desk — your home dashboard for homebrew on this Kindle.

A full-screen landing screen with dated header and tiles: The Daily, quick
Notes (create + edit), Library, Puzzles, and an on-device "Check for updates"
that runs the OTA updater. Optionally opens itself when KOReader starts, so it
acts as your home.
--]]--

local Dispatcher      = require("dispatcher")
local Event           = require("ui/event")
local InfoMessage     = require("ui/widget/infomessage")
local InputDialog     = require("ui/widget/inputdialog")
local UIManager       = require("ui/uimanager")
local LuaSettings     = require("luasettings")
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
local _               = require("gettext")

local DOCS_DIR  = "/mnt/us/documents"
local NOTES_DIR = DOCS_DIR .. "/Notes"
local APP_DIR   = "/mnt/us/apps/thedesk"
local UPDATER   = "/mnt/us/apps/kindle-update.sh"
local UPLOG     = "/mnt/us/apps/kup.log"

-- opened-at-startup guard: a file-scope upvalue persists for this KOReader run
local shown_this_boot = false

local TheDesk = WidgetContainer:extend{ name = "thedesk", is_doc_only = false }

-- ---------- helpers ---------------------------------------------------------

local function ensure_dir(path)
    local cur = ""
    for part in path:gmatch("[^/]+") do cur = cur .. "/" .. part; lfs.mkdir(cur) end
    return lfs.attributes(path, "mode") == "directory"
end

local function newest_note()
    if lfs.attributes(NOTES_DIR, "mode") ~= "directory" then return nil end
    local best, best_t
    for f in lfs.dir(NOTES_DIR) do
        if f:match("%.md$") or f:match("%.txt$") then
            local p = NOTES_DIR .. "/" .. f
            local t = lfs.attributes(p, "modification")
            if t and (not best_t or t > best_t) then best, best_t = p, t end
        end
    end
    return best
end

function TheDesk:settings()
    if not self._settings then
        ensure_dir(APP_DIR)
        self._settings = LuaSettings:open(APP_DIR .. "/settings.lua")
    end
    return self._settings
end

-- ---------- notes -----------------------------------------------------------

function TheDesk:saveNote(text, path)
    if not text or text:gsub("%s", "") == "" then
        UIManager:show(InfoMessage:new{ text = _("Empty note — nothing saved.") })
        return
    end
    ensure_dir(NOTES_DIR)
    path = path or (NOTES_DIR .. os.date("/Note-%Y-%m-%d-%H%M%S.md"))
    local f = io.open(path, "w")
    if not f then
        UIManager:show(InfoMessage:new{ text = _("Could not save note.") }); return
    end
    f:write(text); f:close()
    UIManager:show(InfoMessage:new{ timeout = 2, text = string.format(_("Saved:\n%s"), path) })
end

function TheDesk:noteEditor(title, initial, path)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = initial or "",
        input_hint = _("Type your note…"),
        allow_newline = true,
        fullscreen = true,
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local text = dialog:getInputText()
                UIManager:close(dialog)
                self:saveNote(text, path)
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function TheDesk:newNote() self:noteEditor(_("New note")) end

function TheDesk:editLatestNote()
    local path = newest_note()
    if not path then
        UIManager:show(InfoMessage:new{ text = _("No notes yet — create one first.") }); return
    end
    local f = io.open(path, "r"); local body = f and f:read("*a") or ""; if f then f:close() end
    self:noteEditor(_("Edit note"), body, path)
end

-- ---------- updater ---------------------------------------------------------

function TheDesk:checkForUpdates()
    if lfs.attributes(UPDATER, "mode") ~= "file" then
        UIManager:show(InfoMessage:new{ text = string.format(
            _("Updater not installed yet:\n%s"), UPDATER) })
        return
    end
    UIManager:show(InfoMessage:new{ timeout = 2, text = _("Checking for updates…") })
    UIManager:nextTick(function()
        os.execute(string.format("sh '%s' > '%s' 2>&1", UPDATER, UPLOG))
        local f = io.open(UPLOG, "r"); local out = f and f:read("*a") or ""; if f then f:close() end
        local tail = out:sub(-800)
        UIManager:show(InfoMessage:new{ text = (tail ~= "" and tail or _("Update finished."))
            .. "\n\n" .. _("Restart KOReader to load changed plugins.") })
    end)
end

-- ---------- file browsers ---------------------------------------------------

local function open_folder(path)
    ensure_dir(path)
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager.instance then FileManager.instance:reinit(path)
    else FileManager:showFiles(path) end
end

-- ---------- the dashboard (visual tile grid) --------------------------------

function TheDesk:closeDesk()
    if self.desk then UIManager:close(self.desk); self.desk = nil end
end

-- fire a cross-plugin event; if nothing handles it, explain which app is missing
function TheDesk:fire(event_name, missing_msg)
    self:closeDesk()
    if not self.ui:handleEvent(Event:new(event_name)) then
        UIManager:show(InfoMessage:new{ text = missing_msg })
    end
end

function TheDesk:tileDefs()
    local at_startup = self:settings():isTrue("at_startup")
    return {
        { glyph = "📰", title = _("The Daily"), action = function()
            self:fire("GenerateTheDaily", _("The Daily plugin isn't installed.")) end },
        { glyph = "📖", title = _("Bible"), action = function()
            self:fire("BibleRead", _("The Bible plugin isn't installed.")) end },
        { glyph = "🕯️", title = _("Lectio"), action = function()
            self:fire("BibleLectio", _("The Bible plugin isn't installed.")) end },
        { glyph = "🏋️", title = _("Workout"), action = function()
            self:fire("WorkoutOpen", _("The Workout plugin isn't installed.")) end },
        { glyph = "🧩", title = _("Crossword"), action = function()
            self:fire("ShowCrossword", _("The Crossword plugin isn't installed.")) end },
        { glyph = "✍️", title = _("New note"), action = function()
            self:closeDesk(); self:newNote() end },
        { glyph = "📓", title = _("Notes"), action = function()
            self:closeDesk(); open_folder(NOTES_DIR) end },
        { glyph = "📚", title = _("Library"), action = function()
            self:closeDesk(); open_folder(DOCS_DIR) end },
        { glyph = "🔄", title = _("Updates"), action = function()
            self:closeDesk(); self:checkForUpdates() end },
        { glyph = "⚙️", title = (at_startup and _("Home: ON") or _("Home: OFF")), action = function()
            local s = self:settings(); s:toggle("at_startup"); s:flush()
            self:closeDesk(); self:openDesk()  -- reopen so the label reflects the new state
        end },
        { glyph = "✕", title = _("Close"), action = function() self:closeDesk() end },
    }
end

-- one tile = a bordered, rounded card with a big glyph over a title, as a Button
function TheDesk:makeTile(def, w, h)
    return Button:new{
        text = def.glyph .. "  " .. def.title,
        width = w,
        height = h,
        align = "center",
        bordersize = Size.border.window,
        radius = Size.radius.window,
        margin = 0,
        padding = Size.padding.default,
        text_font_face = "cfont",
        text_font_size = 20,
        text_font_bold = false,
        callback = function() def.action() end,
    }
end

function TheDesk:openDesk()
    local scr_w, scr_h = Screen:getWidth(), Screen:getHeight()
    local cols   = 2
    local gap    = Screen:scaleBySize(14)
    local margin = Screen:scaleBySize(20)
    local tile_w = math.floor((scr_w - 2 * margin - (cols - 1) * gap) / cols)
    local tile_h = Screen:scaleBySize(118)

    -- masthead
    local header = TextBoxWidget:new{
        text = _("The Desk"), face = Font:getFace("cfont", 34), bold = true,
        alignment = "center", width = scr_w - 2 * margin,
    }
    local subhead = TextBoxWidget:new{
        text = os.date("%A, %B %d"), face = Font:getFace("cfont", 18),
        alignment = "center", width = scr_w - 2 * margin, fgcolor = Blitbuffer.COLOR_DARK_GRAY,
    }

    -- tile grid
    local defs = self:tileDefs()
    local grid = VerticalGroup:new{ align = "center" }
    local i = 1
    while i <= #defs do
        local row = HorizontalGroup:new{ align = "center" }
        for c = 1, cols do
            local d = defs[i]
            if d then
                table.insert(row, self:makeTile(d, tile_w, tile_h))
                if c < cols then table.insert(row, HorizontalSpan:new{ width = gap }) end
            end
            i = i + 1
        end
        table.insert(grid, row)
        table.insert(grid, VerticalSpan:new{ width = gap })
    end

    local content = VerticalGroup:new{ align = "center",
        VerticalSpan:new{ width = Screen:scaleBySize(28) },
        header,
        VerticalSpan:new{ width = Screen:scaleBySize(4) },
        subhead,
        VerticalSpan:new{ width = Screen:scaleBySize(26) },
        grid,
    }

    self.desk = FrameContainer:new{
        width = scr_w, height = scr_h,
        background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = 0, margin = 0,
        CenterContainer:new{ dimen = Geom:new{ w = scr_w, h = scr_h }, content },
    }
    self.desk.covers_fullscreen = true
    UIManager:show(self.desk, "full")
end

-- ---------- wiring -----------------------------------------------------------

function TheDesk:onDispatcherRegisterActions()
    Dispatcher:registerAction("thedesk_open",
        { category="none", event="ShowTheDesk", title=_("The Desk: open launcher"), general=true })
end

function TheDesk:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    -- optionally act as home: open once per boot, only in the file browser
    if not shown_this_boot and self.ui.document == nil and self:settings():isTrue("at_startup") then
        shown_this_boot = true
        UIManager:nextTick(function() self:openDesk() end)
    end
end

function TheDesk:addToMainMenu(menu_items)
    menu_items.thedesk = {
        text = _("The Desk"),
        sorting_hint = "tools",
        callback = function() self:openDesk() end,
    }
end

function TheDesk:onShowTheDesk() self:openDesk(); return true end

return TheDesk
