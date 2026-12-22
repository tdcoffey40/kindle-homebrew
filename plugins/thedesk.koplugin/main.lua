--[[--
The Desk — a lightweight launcher for your homebrew.

Shows a full-screen menu of "tiles" (The Daily, Notes, Puzzles, Library help)
and adds itself to the main menu. Each tile calls a directly-callable KOReader
app (FileManager/ReaderUI) or broadcasts an event to a sibling plugin, so there
are no half-wired buttons.
--]]--

local Dispatcher      = require("dispatcher")
local Event           = require("ui/event")
local InfoMessage     = require("ui/widget/infomessage")
local Menu            = require("ui/widget/menu")
local UIManager       = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Screen          = require("device").screen
local lfs             = require("libs/libkoreader-lfs")
local _               = require("gettext")

local NOTES_DIR = "/mnt/us/documents/Notes"

local TheDesk = WidgetContainer:extend{
    name = "thedesk",
    is_doc_only = false,
}

local function ensure_dir(path)
    if not lfs.attributes(path, "mode") then lfs.mkdir(path) end
    return lfs.attributes(path, "mode") == "directory"
end

function TheDesk:tiles()
    return {
        {
            text = _("📰  The Daily — generate today's issue"),
            callback = function()
                UIManager:close(self.menu)
                -- Broadcast to The Daily plugin (if installed).
                local handled = self.ui:handleEvent(Event:new("GenerateTheDaily"))
                if not handled then
                    UIManager:show(InfoMessage:new{
                        text = _("The Daily plugin isn't installed yet.") })
                end
            end,
        },
        {
            text = _("📓  Notes — open my notes folder"),
            callback = function()
                UIManager:close(self.menu)
                ensure_dir(NOTES_DIR)
                local FileManager = require("apps/filemanager/filemanager")
                if FileManager.instance then
                    FileManager.instance:reinit(NOTES_DIR)
                else
                    FileManager:showFiles(NOTES_DIR)
                end
            end,
        },
        {
            text = _("🧩  Puzzles — sudoku / word search"),
            callback = function()
                UIManager:close(self.menu)
                -- These are separate plugins; nudge via their events if present.
                local ok = self.ui:handleEvent(Event:new("Sudoku"))
                if not ok then
                    UIManager:show(InfoMessage:new{ text = _(
                        "Install omer-faruq's sudoku / wordsearch plugins, then launch them from the main menu.") })
                end
            end,
        },
        {
            text = _("📚  Library — open book folder"),
            callback = function()
                UIManager:close(self.menu)
                local FileManager = require("apps/filemanager/filemanager")
                if FileManager.instance then
                    FileManager.instance:reinit("/mnt/us/documents")
                else
                    FileManager:showFiles("/mnt/us/documents")
                end
            end,
        },
        {
            text = _("ℹ️   About The Desk"),
            callback = function()
                UIManager:show(InfoMessage:new{ text = _(
                    "The Desk is your homebrew launcher.\nUpdate apps over WiFi with kindle-update.sh.") })
            end,
        },
    }
end

function TheDesk:openDesk()
    local tiles = self:tiles()
    self.menu = Menu:new{
        title = _("The Desk"),
        item_table = tiles,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        onMenuSelect = function(_self, item)
            if item.callback then item.callback() end
        end,
        close_callback = function() UIManager:close(self.menu) end,
    }
    UIManager:show(self.menu)
end

function TheDesk:onDispatcherRegisterActions()
    Dispatcher:registerAction("thedesk_open",
        { category = "none", event = "ShowTheDesk", title = _("The Desk: open launcher"), general = true })
end

function TheDesk:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function TheDesk:addToMainMenu(menu_items)
    menu_items.thedesk = {
        text = _("The Desk"),
        sorting_hint = "tools",
        callback = function() self:openDesk() end,
    }
end

function TheDesk:onShowTheDesk()
    self:openDesk()
    return true
end

return TheDesk
