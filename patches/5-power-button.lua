-- 5-power-button.lua — make the hardware power button sleep/wake through
-- KOReader (so it shows the Planner sleep screen), not Amazon's framework.
--
-- Background: on this Paperwhite 3 under WinterBreak2, KOReader (by design on
-- Kindle) does NOT read the power button — event0 (max77696-onkey) is left to
-- the lab126 framework. The framework's short-press suspend shows the STOCK
-- screensaver (and was flaky), while KOReader's own suspend
-- (powerd:toggleSuspend via RequestSuspend) works and shows the KOReader /
-- Planner screensaver, but was only reachable from menus and The Desk's
-- "Sleep" tile.
--
-- This patch has KOReader open event0, name KEY_POWER (116) as "Power" (its
-- input layer then turns that into PowerPress / PowerRelease events), and
-- installs the PowerPress / PowerRelease handlers that the Kindle backend
-- lacks:
--   * A press-and-release while AWAKE renders the Planner lock image and
--     suspends — the exact sequence The Desk "Sleep" tile uses.
--   * A press while ASLEEP is left to the normal wake path, and a release that
--     lands right after a wake is ignored, so the wake-press never bounces the
--     device straight back into suspend.
--
-- Everything is pcall-guarded and additive: it only adds an event_map entry
-- and two handlers, and wraps openInputDevices / outofScreenSaver while
-- preserving the originals. If anything is not as expected it simply no-ops and
-- the button keeps its old behavior.
--
-- KILL SWITCH: delete this file
--   /mnt/us/koreader/patches/5-power-button.lua
-- over USB and restart KOReader to fully revert. Nothing else is affected.

local ok_patch, err = pcall(function()
    local Device = require("device")
    if not Device or not Device.isKindle or not Device:isKindle() then return end

    local input = Device.input
    local UIManager = require("ui/uimanager")
    local Event = require("ui/event")
    if not input or not UIManager then return end

    local unpack = table.unpack or unpack
    local POWER_KEYCODE = 116   -- KEY_POWER (max77696-onkey)
    local WAKE_GUARD_S = 2      -- ignore a power-release this soon after a wake

    -- When we last came out of the screensaver, to debounce the wake-press.
    local last_wake = 0

    -- 1) Make KOReader read the power button and give its keycode a name.
    local function ensure_power_input()
        pcall(function() input:open("/dev/input/event0") end)
        if input.event_map and input.event_map[POWER_KEYCODE] == nil then
            input.event_map[POWER_KEYCODE] = "Power"
        end
    end
    ensure_power_input()

    -- Reapply if KOReader ever re-scans its input devices.
    if type(Device.openInputDevices) == "function" and not Device.__power_patch_oid then
        Device.__power_patch_oid = true
        local orig_oid = Device.openInputDevices
        Device.openInputDevices = function(self, ...)
            local rets = { orig_oid(self, ...) }
            pcall(ensure_power_input)
            return unpack(rets)
        end
    end

    -- Record wake time so the wake-press's release does not re-suspend us.
    if type(Device.outofScreenSaver) == "function" and not Device.__power_patch_oss then
        Device.__power_patch_oss = true
        local orig_oss = Device.outofScreenSaver
        Device.outofScreenSaver = function(self, ...)
            last_wake = os.time()
            return orig_oss(self, ...)
        end
    end

    -- 2) Install the PowerPress / PowerRelease handlers the Kindle backend omits.
    -- Press is a no-op; we act on release (a complete tap), mirroring Kobo.
    UIManager.event_handlers.PowerPress = function() end
    UIManager.event_handlers.PowerRelease = function()
        -- Asleep (screensaver up)? This press just woke us — let the normal wake
        -- path run and never re-suspend.
        if Device.screen_saver_mode then return end
        -- A release landing right after a wake is the tail of the wake-press.
        if (os.time() - last_wake) < WAKE_GUARD_S then return end
        -- Awake -> sleep, exactly like The Desk "Sleep" tile (fresh lock image
        -- first, then KOReader's own suspend, which shows that image).
        pcall(function() UIManager:broadcastEvent(Event:new("PlannerRenderLock")) end)
        pcall(function() UIManager:broadcastEvent(Event:new("RequestSuspend")) end)
    end
end)

if not ok_patch then
    local ok_log, logger = pcall(require, "logger")
    if ok_log then logger.warn("5-power-button: not applied:", err) end
end
