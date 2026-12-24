-- 4-home-button.lua — one-tap "Home → The Desk" from wherever you land in the
-- KOReader file browser or an open document.
--
-- The Desk is this device's real home screen, but once you tap into Notes,
-- Books, or a Daily article there was no quick way back short of digging through
-- the menu (Tools > The Desk). This userpatch adds direct affordances:
--
--   * File browser: the top-left HOUSE icon now opens The Desk on tap (it is,
--     after all, "home"). The home *folder* stays one long-press away on the
--     same icon. A full-width "The Desk (Home)" button is also added to the top
--     of the "+" menu.
--   * Reader (open book/article): a "The Desk (Home)" entry is added to the top
--     of the menu; tapping it closes the document and returns you to The Desk.
--
-- All hooks are defensive: if a future KOReader changes shape, each piece
-- simply no-ops. Requires the thedesk plugin (handles the ShowTheDesk event).

local UIManager = require("ui/uimanager")
local Event     = require("ui/event")
local _         = require("gettext")

local function go_home()
    UIManager:broadcastEvent(Event:new("ShowTheDesk"))
end

-- ---- File browser ----------------------------------------------------------
do
    local ok, FileManager = pcall(require, "apps/filemanager/filemanager")
    if ok and type(FileManager) == "table" and not FileManager.__homebrew_home_patched then
        FileManager.__homebrew_home_patched = true

        -- (a) House icon: tap -> The Desk. setupLayout builds the title bar, so
        -- rebind the already-constructed left button's callback after it runs.
        local orig_setup = FileManager.setupLayout
        if type(orig_setup) == "function" then
            function FileManager:setupLayout()
                orig_setup(self)
                pcall(function()
                    if self.title_bar and self.title_bar.left_button then
                        self.title_bar.left_button.callback = function() go_home() end
                    end
                end)
            end
        end

        -- (b) Prepend a full-width "The Desk (Home)" button to the "+" menu.
        local orig_plus = FileManager.getPlusDialogButtons
        if type(orig_plus) == "function" then
            function FileManager:getPlusDialogButtons()
                local title, buttons = orig_plus(self)
                if type(buttons) == "table" then
                    table.insert(buttons, 1, {{
                        text = _("The Desk (Home)"),
                        callback = function()
                            if self.plus_dialog then UIManager:close(self.plus_dialog) end
                            go_home()
                        end,
                    }})
                end
                return title, buttons
            end
        end
    end
end

-- ---- Reader ----------------------------------------------------------------
do
    local ok, ReaderMenu = pcall(require, "apps/reader/modules/readermenu")
    if ok and type(ReaderMenu) == "table" and not ReaderMenu.__homebrew_home_patched then
        ReaderMenu.__homebrew_home_patched = true

        local orig_set = ReaderMenu.setUpdateItemTable
        if type(orig_set) == "function" then
            function ReaderMenu:setUpdateItemTable()
                orig_set(self)
                self.menu_items.thedesk_home = {
                    text = _("The Desk (Home)"),
                    callback = function()
                        local ui = self.ui
                        pcall(function() self:onTapCloseMenu() end)
                        -- close the document, then show The Desk over the file browser
                        UIManager:nextTick(function()
                            pcall(function() if ui and ui.onClose then ui:onClose() end end)
                            UIManager:nextTick(go_home)
                        end)
                    end,
                }
            end
        end

        -- Place it first in the reader menu's leading tab so it's easy to find.
        local ok2, order = pcall(require, "ui/elements/reader_menu_order")
        if ok2 and type(order) == "table" and type(order.navi) == "table" then
            local present = false
            for _idx, v in ipairs(order.navi) do
                if v == "thedesk_home" then present = true; break end
            end
            if not present then table.insert(order.navi, 1, "thedesk_home") end
        end
    end
end
