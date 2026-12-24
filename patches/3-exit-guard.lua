--[[
3-exit-guard.lua — KOReader user patch (ships to /mnt/us/koreader/patches/).

Confirm before LEAVING KOReader for the stock Kindle home screen.

On this jailbroken Kindle, a plain "Exit" stops KOReader and drops you to Amazon's
"register device / library" screen — the one you have to escape by reopening the
KOReader book. That is easy to hit by accident (menu Exit, or Back at the file
browser root). This patch wraps the single funnel every exit-to-stock goes through
(DeviceListener:onExit, reached by the "Exit" event) so a bare user Exit asks first.

It is deliberately narrow and safe:
  * Only the bare user Exit is guarded (onExit called with no callback). Internal
    exits that pass a callback, plus Restart / Reboot / Power off / Sleep / USB
    storage (all separate code paths), are untouched.
  * The default button is "Stay", so a stray tap keeps you in KOReader.
  * Fully defensive: if the module or method isn't what we expect (e.g. a future
    KOReader), it quietly does nothing rather than breaking exit.

The real home screen is The Desk (opens at startup); this just stops you tumbling
out to the Amazon UI. Delete this file to restore stock exit behavior.
]]

local ok, DeviceListener = pcall(require, "device/devicelistener")
if not ok or type(DeviceListener) ~= "table" then return end
if DeviceListener.__homebrew_exit_guarded then return end

local orig_onExit = DeviceListener.onExit
if type(orig_onExit) ~= "function" then return end

local UIManager = require("ui/uimanager")
local _ = require("gettext")

function DeviceListener:onExit(callback)
    -- Guard ONLY the bare user "Exit to stock". Anything that passes a callback is
    -- an internal/scripted exit (e.g. update flows) and must pass straight through.
    if callback ~= nil then
        return orig_onExit(self, callback)
    end
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = _("Leave KOReader for the Kindle home screen?\n\nYou'll have to reopen the KOReader book to come back."),
        ok_text = _("Leave"),
        cancel_text = _("Stay"),
        ok_callback = function()
            orig_onExit(self, nil)
        end,
    })
    return true
end

DeviceListener.__homebrew_exit_guarded = true
