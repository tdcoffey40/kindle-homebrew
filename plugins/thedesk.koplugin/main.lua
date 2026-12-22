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
local Menu            = require("ui/widget/menu")
local UIManager       = require("ui/uimanager")
local LuaSettings     = require("luasettings")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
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

-- ---------- the dashboard ---------------------------------------------------

function TheDesk:tiles()
    return {
        { text = _("📰  The Daily — today's issue"), callback = function()
            UIManager:close(self.menu)
            if not self.ui:handleEvent(Event:new("GenerateTheDaily")) then
                UIManager:show(InfoMessage:new{ text = _("The Daily plugin isn't installed.") })
            end
        end },
        { text = _("✍️   New note"), callback = function()
            UIManager:close(self.menu); self:newNote() end },
        { text = _("📝  Edit latest note"), callback = function()
            UIManager:close(self.menu); self:editLatestNote() end },
        { text = _("📓  Notes — browse folder"), callback = function()
            UIManager:close(self.menu); open_folder(NOTES_DIR) end },
        { text = _("📚  Library — my books"), callback = function()
            UIManager:close(self.menu); open_folder(DOCS_DIR) end },
        { text = _("🧩  Puzzles"), callback = function()
            UIManager:close(self.menu)
            if not self.ui:handleEvent(Event:new("Sudoku")) then
                UIManager:show(InfoMessage:new{ text = _(
                    "Install the sudoku / wordsearch plugins, then launch them from the menu.") })
            end
        end },
        { text = _("🔄  Check for updates"), callback = function()
            UIManager:close(self.menu); self:checkForUpdates() end },
        { text = _("⚙️   Open at startup: ") .. (self:settings():isTrue("at_startup") and _("ON") or _("OFF")),
          callback = function()
            UIManager:close(self.menu)
            local s = self:settings(); s:toggle("at_startup"); s:flush()
            UIManager:show(InfoMessage:new{ timeout = 2, text = s:isTrue("at_startup")
                and _("The Desk will open when KOReader starts.")
                or  _("The Desk will no longer open at startup.") })
        end },
    }
end

function TheDesk:openDesk()
    self.menu = Menu:new{
        title = _("The Desk") .. "  ·  " .. os.date("%a %d %b"),
        item_table = self:tiles(),
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        onMenuSelect = function(_m, item) if item.callback then item.callback() end end,
        close_callback = function() if self.menu then UIManager:close(self.menu) end end,
    }
    UIManager:show(self.menu)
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
