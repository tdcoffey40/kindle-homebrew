--[[
2-homebrew-menu-first.lua — KOReader user patch (ships to /mnt/us/koreader/patches/).

Promotes the homebrew apps to the TOP of KOReader's "Tools" menu so your own
apps show up first, ahead of the built-ins. Fully defensive: if KOReader's
menu-order tables look different from what we expect (e.g. a future version),
it quietly does nothing instead of breaking the menu.

The real "home screen" is The Desk (opens at startup); this just tidies the
in-app Tools menu order. Remove this file to restore the stock order.
]]

local MINE = {
    "thedesk", "thedaily", "planner", "bible",
    "workout", "crossword", "sketch", "calendar",
}

local function promote(order)
    if type(order) ~= "table" or type(order.tools) ~= "table" then return end
    local seen = {}
    local newlist = {}
    -- our apps first, in the order above
    for _idx = 1, #MINE do
        local k = MINE[_idx]
        if not seen[k] then
            newlist[#newlist + 1] = k
            seen[k] = true
        end
    end
    -- then everything else, original order preserved
    for _idx = 1, #order.tools do
        local k = order.tools[_idx]
        if type(k) == "string" and not seen[k] then
            newlist[#newlist + 1] = k
            seen[k] = true
        end
    end
    -- replace contents in place so the cached module table is updated
    for i = #order.tools, 1, -1 do order.tools[i] = nil end
    for i = 1, #newlist do order.tools[i] = newlist[i] end
end

-- Mutate the cached menu-order tables (KOReader require()-caches these, so the
-- menu builder later sees our changes). Unknown ids with no registered menu
-- item are simply ignored by the builder, so listing them early is safe.
pcall(function()
    local ok, fm = pcall(require, "ui/elements/filemanager_menu_order")
    if ok then promote(fm) end
end)
pcall(function()
    local ok, rd = pcall(require, "ui/elements/reader_menu_order")
    if ok then promote(rd) end
end)
