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
local Menu            = require("ui/widget/menu")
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
        -- Default the home launcher ON the first time, so The Desk acts as home.
        if self._settings:readSetting("at_startup") == nil then
            self._settings:saveSetting("at_startup", true)
            self._settings:flush()
        end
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

function TheDesk:noteEditor(title, initial, path, on_done)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = initial or "",
        input_hint = _("Type your note…"),
        allow_newline = true,
        fullscreen = true,
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function()
                UIManager:close(dialog)
                if on_done then on_done() end
            end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local text = dialog:getInputText()
                UIManager:close(dialog)
                self:saveNote(text, path)
                if on_done then on_done() end
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function TheDesk:newNote() self:noteEditor(_("New note")) end

-- ---------- notes browser (framed, in-app; replaces the file manager) -------

-- Return to The Desk home screen: it stays open beneath launched views, so
-- just refresh it; rebuild only if it isn't up (e.g. launched from the menu).
function TheDesk:returnToDesk()
    if self.desk then UIManager:setDirty(self.desk, "full") else self:openDesk() end
end

-- A full-screen, framed browser scoped to the Notes folder (not KOReader's
-- document file manager). Lists sub-folders and notes; tap a note to edit,
-- tap "+ New note" to create one. The ✕ / home button returns to The Desk.
function TheDesk:notesBrowser(dir)
    dir = dir or NOTES_DIR
    ensure_dir(NOTES_DIR)
    local scr_w, scr_h = Screen:getWidth(), Screen:getHeight()
    local menu, refresh  -- forward declarations for the item callbacks

    local function title_for(d)
        if d == NOTES_DIR then return _("Notes") end
        return (d:match("([^/]+)$") or _("Notes")) .. "/"
    end

    local function build()
        local items = {}
        items[#items + 1] = { text = _("+ New note"), bold = true, callback = function()
            self:noteEditor(_("New note"), nil, nil, refresh)
        end }
        if dir ~= NOTES_DIR then
            items[#items + 1] = { text = _(".. up a folder"), callback = function()
                UIManager:close(menu)
                self:notesBrowser(dir:match("^(.*)/[^/]+$") or NOTES_DIR)
            end }
        end
        local folders, files = {}, {}
        for name in lfs.dir(dir) do
            if name ~= "." and name ~= ".." then
                local p = dir .. "/" .. name
                local mode = lfs.attributes(p, "mode")
                if mode == "directory" then
                    folders[#folders + 1] = name
                elseif name:match("%.md$") or name:match("%.txt$") then
                    files[#files + 1] = { name = name, path = p,
                        mtime = lfs.attributes(p, "modification") or 0 }
                end
            end
        end
        table.sort(folders)
        table.sort(files, function(a, b) return a.mtime > b.mtime end)
        for _fi = 1, #folders do
            local sub = dir .. "/" .. folders[_fi]
            items[#items + 1] = { text = folders[_fi] .. "/", callback = function()
                UIManager:close(menu); self:notesBrowser(sub)
            end }
        end
        for _fj = 1, #files do
            local fe = files[_fj]
            local disp = fe.name:gsub("%.md$", ""):gsub("%.txt$", "")
            items[#items + 1] = {
                text = disp,
                mandatory = os.date("%b %d", fe.mtime),
                callback = function()
                    local f = io.open(fe.path, "r")
                    local body = f and f:read("*a") or ""
                    if f then f:close() end
                    self:noteEditor(_("Edit note"), body, fe.path, refresh)
                end,
            }
        end
        if #folders == 0 and #files == 0 then
            items[#items + 1] = { text = _("(No notes yet — tap “+ New note”.)") }
        end
        return items
    end

    menu = Menu:new{
        title = title_for(dir),
        item_table = build(),
        is_borderless = true,
        is_popout = false,
        covers_fullscreen = true,
        width = scr_w, height = scr_h,
        title_bar_left_icon = "home",
        onLeftButtonTap = function()
            UIManager:close(menu); self:returnToDesk()
        end,
        onMenuSelect = function(_m, item)
            if item.callback then item.callback() end
        end,
        close_callback = function() self:returnToDesk() end,
    }
    refresh = function()
        if menu then menu:switchItemTable(title_for(dir), build()) end
    end
    self.notes_menu = menu
    UIManager:show(menu)
    UIManager:setDirty(menu, "full")
end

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

-- ---------- notes sync (two-way, via Cloudflare notes-sync Worker) ----------

local function http_req(method, url, body, headers)
    local requester
    if url:match("^https://") then
        local ok, m = pcall(require, "ssl.https"); requester = ok and m or require("socket.http")
    else
        requester = require("socket.http")
    end
    local ltn12 = require("ltn12")
    local chunks = {}
    local req = { url = url, method = method, headers = headers or {}, sink = ltn12.sink.table(chunks) }
    if body then
        req.source = ltn12.source.string(body)
        req.headers["content-length"] = tostring(#body)
    end
    local ok = pcall(function() return requester.request(req) end)
    if not ok then return nil end
    return table.concat(chunks)
end

-- config at /mnt/us/apps/thedesk/config.lua: return { notes_sync = { url=, token= } }
function TheDesk:notesSyncConfig()
    local path = APP_DIR .. "/config.lua"
    if lfs.attributes(path, "mode") ~= "file" then
        ensure_dir(APP_DIR)
        local f = io.open(path, "w")
        if f then
            f:write('-- The Desk config. Edit over USB.\nreturn {\n'
                .. '    notes_sync = {\n'
                .. '        url   = "",  -- e.g. "https://kindle-notes-sync.<you>.workers.dev"\n'
                .. '        token = "",  -- the Worker\'s SYNC_TOKEN\n'
                .. '    },\n}\n')
            f:close()
        end
        return nil, path
    end
    local ok, cfg = pcall(dofile, path)
    if ok and type(cfg) == "table" then return cfg.notes_sync, path end
    return nil, path
end

function TheDesk:syncNotes()
    local ns, path = self:notesSyncConfig()
    if not ns or not ns.url or ns.url == "" then
        UIManager:show(InfoMessage:new{ text = string.format(
            _("Set your notes-sync URL + token in:\n%s"), path) })
        return
    end
    local NetworkMgr = require("ui/network/manager")
    NetworkMgr:runWhenOnline(function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            Trapper:info(_("Syncing notes…"))
            local okj, rapidjson = pcall(require, "rapidjson")
            if not okj then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = _("rapidjson unavailable.") }); return
            end
            ensure_dir(NOTES_DIR)
            local base = ns.url:gsub("/+$", "")
            local hdr = { ["authorization"] = "Bearer " .. (ns.token or ""),
                          ["content-type"] = "application/json" }

            -- gather local notes
            local local_notes = {}
            for fname in lfs.dir(NOTES_DIR) do
                if fname:match("%.md$") or fname:match("%.txt$") then
                    local p = NOTES_DIR .. "/" .. fname
                    local mt = lfs.attributes(p, "modification") or 0
                    local fh = io.open(p, "r"); local txt = fh and fh:read("*a") or ""; if fh then fh:close() end
                    local_notes[#local_notes+1] = { id = fname, text = txt, mtime = mt * 1000, deleted = false }
                end
            end

            -- push everything (Worker keeps the newer by mtime)
            local pbody = rapidjson.encode({ notes = local_notes })
            http_req("POST", base .. "/push", pbody, hdr)

            -- pull changes since our last sync and apply (LWW by mtime)
            local s = self:settings(); local since = s:readSetting("notes_last_sync") or 0
            local resp = http_req("GET", base .. "/pull?since=" .. tostring(since), nil, hdr)
            local applied = 0
            if resp then
                local pok, j = pcall(rapidjson.decode, resp)
                if pok and j and j.notes then
                    for _idx, n in ipairs(j.notes) do
                        if n.id then
                            local p = NOTES_DIR .. "/" .. n.id
                            local local_mt = (lfs.attributes(p, "modification") or 0) * 1000
                            if n.deleted then
                                if lfs.attributes(p, "mode") then os.remove(p); applied = applied + 1 end
                            elseif (n.mtime or 0) > local_mt then
                                local fh = io.open(p, "w")
                                if fh then fh:write(n.text or ""); fh:close(); applied = applied + 1 end
                            end
                        end
                    end
                    if j.now then s:saveSetting("notes_last_sync", j.now); s:flush() end
                end
            end
            Trapper:reset()
            UIManager:show(InfoMessage:new{ text = string.format(
                _("Notes synced.\n%d pushed · %d updated here."), #local_notes, applied) })
        end)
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
    -- Keep The Desk open UNDERNEATH the launched app (it is full-screen, so the
    -- app covers it). However the app exits — success, failure, offline, cancel,
    -- or mid-async — closing it reveals The Desk again instead of the KOReader
    -- file browser. No per-app exit patching needed.
    if not self.ui:handleEvent(Event:new(event_name)) then
        UIManager:show(InfoMessage:new{ text = missing_msg })
    end
end

function TheDesk:tileDefs()
    local at_startup = self:settings():isTrue("at_startup")
    return {
        -- Custom apps first
        { title = _("The Daily"), action = function()
            self:fire("GenerateTheDaily", _("The Daily plugin isn't installed.")) end },
        { title = _("Planner"), action = function()
            self:fire("PlannerOpen", _("The Planner plugin isn't installed.")) end },
        { title = _("Bible"), action = function()
            self:fire("BibleRead", _("The Bible plugin isn't installed.")) end },
        { title = _("Lectio"), action = function()
            self:fire("BibleLectio", _("The Bible plugin isn't installed.")) end },
        { title = _("Workout"), action = function()
            self:fire("WorkoutOpen", _("The Workout plugin isn't installed.")) end },
        { title = _("Crossword"), action = function()
            self:fire("ShowCrossword", _("The Crossword plugin isn't installed.")) end },
        { title = _("Sketch"), action = function()
            self:fire("SketchOpen", _("The Sketch plugin isn't installed.")) end },
        { title = _("Calendar"), action = function()
            self:fire("ShowCalendar", _("The Calendar plugin isn't installed.")) end },
        { title = _("Weather"), action = function()
            self:fire("ShowWeather", _("The Weather plugin isn't installed.")) end },
        -- Notes + utilities
        { title = _("Notes"), action = function()
            self:notesBrowser() end },
        { title = _("Sync notes"), action = function()
            self:closeDesk(); self:syncNotes() end },
        { title = _("Books"), action = function()
            self:closeDesk(); open_folder(DOCS_DIR) end },
        { title = _("Updates"), action = function()
            self:closeDesk(); self:checkForUpdates() end },
        { title = _("Sleep"), action = function()
            self:closeDesk()
            -- refresh the Planner sleep screen (if enabled), then suspend the device
            UIManager:broadcastEvent(Event:new("PlannerRenderLock"))
            UIManager:broadcastEvent(Event:new("RequestSuspend"))
        end },
        { title = (at_startup and _("Home: ON") or _("Home: OFF")), action = function()
            local s = self:settings(); s:toggle("at_startup"); s:flush()
            self:closeDesk(); self:openDesk()  -- reopen so the label reflects the new state
        end },
        { title = _("Close"), action = function()
            -- Closing the home screen leaves KOReader for the stock Kindle screen.
            -- Routed through the Exit event so the exit-guard's Leave/Stay confirm
            -- still applies (The Desk stays put if you choose Stay).
            UIManager:broadcastEvent(Event:new("Exit"))
        end },
    }
end

-- one tile = a bordered, rounded card with a text label, as a Button.
-- NOTE: no emoji — the e-ink content font lacks many emoji glyphs, so they
-- rendered as "missing" boxes/question marks. Plain labels always render.
function TheDesk:makeTile(def, w, h)
    return Button:new{
        text = def.title,
        width = w,
        height = h,
        align = "center",
        bordersize = Size.border.window,
        radius = Size.radius.window,
        margin = 0,
        padding = Size.padding.default,
        text_font_face = "cfont",
        text_font_size = 22,
        text_font_bold = true,
        callback = function() def.action() end,
    }
end

function TheDesk:openDesk(page)
    -- Idempotent: never stack two Desks if ShowTheDesk fires more than once.
    if self.desk then UIManager:close(self.desk); self.desk = nil end
    local scr_w, scr_h = Screen:getWidth(), Screen:getHeight()
    local cols   = 2
    local gap    = Screen:scaleBySize(12)
    local margin = Screen:scaleBySize(20)
    local tile_w = math.floor((scr_w - 2 * margin - (cols - 1) * gap) / cols)
    local tile_h = Screen:scaleBySize(104)

    -- masthead
    local header = TextBoxWidget:new{
        text = _("The Desk"), face = Font:getFace("cfont", 34), bold = true,
        alignment = "center", width = scr_w - 2 * margin,
    }
    local subhead = TextBoxWidget:new{
        text = os.date("%A, %B %d"), face = Font:getFace("cfont", 18),
        alignment = "center", width = scr_w - 2 * margin, fgcolor = Blitbuffer.COLOR_DARK_GRAY,
    }

    -- figure out how many rows fit on one page, then paginate
    local top_pad   = Screen:scaleBySize(26)
    local head_h    = Screen:scaleBySize(46)   -- header
    local sub_h     = Screen:scaleBySize(26)   -- subhead
    local head_gap  = Screen:scaleBySize(24)   -- space below masthead
    local pager_h   = Screen:scaleBySize(62)   -- footer (prev/next)
    local bot_pad   = Screen:scaleBySize(16)
    local row_h     = tile_h + gap
    local avail     = scr_h - top_pad - head_h - sub_h - head_gap - pager_h - bot_pad
    local rows_pp   = math.max(1, math.floor(avail / row_h))
    local per_page  = rows_pp * cols

    local defs = self:tileDefs()
    local total_pages = math.max(1, math.ceil(#defs / per_page))
    page = page or self.page or 1
    if page < 1 then page = 1 elseif page > total_pages then page = total_pages end
    self.page = page
    local start_i = (page - 1) * per_page + 1
    local end_i   = math.min(#defs, start_i + per_page - 1)

    -- tile grid for this page
    local grid = VerticalGroup:new{ align = "center" }
    local i = start_i
    while i <= end_i do
        local row = HorizontalGroup:new{ align = "center" }
        for c = 1, cols do
            local d = defs[i]
            if d and i <= end_i then
                table.insert(row, self:makeTile(d, tile_w, tile_h))
                if c < cols then table.insert(row, HorizontalSpan:new{ width = gap }) end
            end
            i = i + 1
        end
        table.insert(grid, row)
        table.insert(grid, VerticalSpan:new{ width = gap })
    end

    -- pager footer (only when more than one page)
    local pager
    if total_pages > 1 then
        local btn_w = Screen:scaleBySize(150)
        local prev = Button:new{
            text = _("Prev"), width = btn_w, height = Screen:scaleBySize(48),
            text_font_face = "cfont", text_font_size = 18, radius = Size.radius.window,
            enabled = page > 1,
            callback = function() self:closeDesk(); self:openDesk(page - 1) end,
        }
        local label = TextBoxWidget:new{
            text = _("Page") .. " " .. page .. " / " .. total_pages,
            face = Font:getFace("cfont", 18), alignment = "center",
            width = scr_w - 2 * margin - 2 * btn_w - Screen:scaleBySize(24),
        }
        local nxt = Button:new{
            text = _("Next"), width = btn_w, height = Screen:scaleBySize(48),
            text_font_face = "cfont", text_font_size = 18, radius = Size.radius.window,
            enabled = page < total_pages,
            callback = function() self:closeDesk(); self:openDesk(page + 1) end,
        }
        pager = HorizontalGroup:new{ align = "center",
            prev, HorizontalSpan:new{ width = Screen:scaleBySize(12) },
            CenterContainer:new{ dimen = Geom:new{ w = label:getSize().w, h = Screen:scaleBySize(48) }, label },
            HorizontalSpan:new{ width = Screen:scaleBySize(12) }, nxt,
        }
    end

    local content = VerticalGroup:new{ align = "center",
        VerticalSpan:new{ width = top_pad },
        header,
        VerticalSpan:new{ width = Screen:scaleBySize(4) },
        subhead,
        VerticalSpan:new{ width = head_gap },
        grid,
    }
    if pager then
        table.insert(content, VerticalSpan:new{ width = Screen:scaleBySize(8) })
        table.insert(content, pager)
    end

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

function TheDesk:onShowTheDesk()
    -- If a Desk is already up (kept underneath the app), it's revealed when the
    -- app closes — just force a clean full refresh rather than rebuilding, to
    -- avoid a double repaint. Otherwise open one (e.g. launched from the Tools
    -- menu with no Desk underneath).
    if self.desk then
        UIManager:setDirty(self.desk, "full")
    else
        self:openDesk()
    end
    return true
end

return TheDesk
