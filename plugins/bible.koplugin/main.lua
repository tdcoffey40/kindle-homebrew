--[[--
Bible — read Scripture on your e-ink Kindle.

Three tools, all offline-friendly:
  1. Read passage — type a reference (e.g. "John 3:16", "Psalm 23"), pick a
     translation, and read it cleanly in a text viewer.
  2. Lectio Divina — fetch a passage, then ask your configured AI to guide a
     4-movement Lectio Divina (Lectio, Meditatio, Oratio, Contemplatio)
     grounded in that exact text.
  3. Reading plan — follow a dated plan (from config.lua), open today's entry,
     and mark days as read.

Passage text currently comes from the free API bible-api.com. All fetching is
isolated in Bible:fetchPassage() so it is trivial to swap for your own Bible
JSON later (see TODOs at the bottom of this file).

On-device files:
  /mnt/us/apps/bible/settings.lua  — chosen translation, last passage, read log
  /mnt/us/apps/bible/config.lua    — your reading plan (created from a template)
  /mnt/us/apps/thedaily/config.lua — reused for its [ai] block (never hardcode a key)
--]]--

local ButtonDialog    = require("ui/widget/buttondialog")
local Dispatcher      = require("dispatcher")
local InfoMessage     = require("ui/widget/infomessage")
local InputDialog     = require("ui/widget/inputdialog")
local TextViewer      = require("ui/widget/textviewer")
local UIManager       = require("ui/uimanager")
local NetworkMgr      = require("ui/network/manager")
local LuaSettings     = require("luasettings")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs             = require("libs/libkoreader-lfs")
local logger          = require("logger")
local _               = require("gettext")

local APP_DIR         = "/mnt/us/apps/bible"
local SETTINGS_FILE   = APP_DIR .. "/settings.lua"
local CONFIG          = APP_DIR .. "/config.lua"
local THEDAILY_CONFIG = "/mnt/us/apps/thedaily/config.lua"

-- bible-api.com default translation is "web" (World English Bible).
local TRANSLATIONS = {
    { id = "web", name = "World English Bible" },
    { id = "kjv", name = "King James Version" },
    { id = "asv", name = "American Standard Version" },
    { id = "bbe", name = "Bible in Basic English" },
}
local DEFAULT_TRANSLATION = "web"

local DEFAULT_CONFIG = [[-- Bible config. Edit over USB, then re-run from the menu.
-- A reading plan maps a date (YYYY-MM-DD) to a passage reference.
return {
    plan = {
        ["2026-12-22"] = "John 1",
        ["2026-12-23"] = "John 2",
        ["2026-12-24"] = "Luke 2:1-20",
        ["2026-12-25"] = "John 3:16-21",
    },
}
]]

local Bible = WidgetContainer:extend{ name = "bible", is_doc_only = false }

-- ---------- fs helpers ------------------------------------------------------

local function mkdir_p(path)
    local cur = ""
    for part in path:gmatch("[^/]+") do cur = cur .. "/" .. part; lfs.mkdir(cur) end
end

-- ---------- settings --------------------------------------------------------

function Bible:settings()
    if not self._settings then
        mkdir_p(APP_DIR)
        self._settings = LuaSettings:open(SETTINGS_FILE)
    end
    return self._settings
end

function Bible:getTranslation()
    local t = self:settings():readSetting("translation")
    return t or DEFAULT_TRANSLATION
end

function Bible:translationName(id)
    for _ignore, t in ipairs(TRANSLATIONS) do
        if t.id == id then return t.name end
    end
    return id
end

-- ---------- config (reading plan) -------------------------------------------

-- Returns cfg (table) and created (bool). Creates a starter template if absent.
function Bible:loadConfig()
    mkdir_p(APP_DIR)
    local created = false
    if not lfs.attributes(CONFIG, "mode") then
        local f = io.open(CONFIG, "w")
        if f then f:write(DEFAULT_CONFIG); f:close(); created = true end
    end
    local chunk = loadfile(CONFIG)
    if not chunk then return nil, created end
    local ok, cfg = pcall(chunk)
    if not ok or type(cfg) ~= "table" then return nil, created end
    return cfg, created
end

-- Load only the [ai] block from The Daily's config (so we never hardcode a key).
function Bible:loadAIConfig()
    local chunk = loadfile(THEDAILY_CONFIG)
    if not chunk then return nil end
    local ok, cfg = pcall(chunk)
    if not ok or type(cfg) ~= "table" then return nil end
    return cfg.ai
end

-- ---------- http ------------------------------------------------------------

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
    local ok, code = requester.request(req)
    if not ok then return nil, tostring(code) end
    return table.concat(chunks), code
end

-- ---------- passage fetch (THE SWAP POINT) ----------------------------------
--
-- fetchPassage(reference, translation) -> passage, err
--   reference   e.g. "John 3:16" or "Psalm 23"
--   translation one of the ids in TRANSLATIONS (e.g. "kjv"); defaults to "web"
--   passage (on success) = {
--       reference        = "John 3:16",        -- normalized by the source
--       translation_name = "King James Version",
--       translation_id   = "kjv",
--       text             = "<full passage text>",
--       verses           = { { book_name=, chapter=, verse=, text= }, ... },
--   }
--   err (on failure) = a human-readable string.
--
-- To swap bible-api.com for the user's own Bible JSON later, replace ONLY the
-- body of this function: read their JSON, assemble the same `passage` table,
-- and return it. Nothing else in this file needs to change.

local function url_encode_ref(s)
    s = s:gsub("[^%w%s:%.%-]", function(c) return string.format("%%%02X", string.byte(c)) end)
    s = s:gsub("%s+", "+")
    return s
end

function Bible:fetchPassage(reference, translation)
    reference = reference and reference:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if reference == "" then return nil, _("No reference given.") end
    translation = translation or self:getTranslation()

    local ok_json, rapidjson = pcall(require, "rapidjson")
    if not ok_json then return nil, _("JSON support unavailable.") end

    local url = string.format("https://bible-api.com/%s?translation=%s",
        url_encode_ref(reference), translation)
    local resp, err = http_do{ url = url }
    if not resp then return nil, string.format(_("Network error: %s"), tostring(err)) end

    local pok, parsed = pcall(rapidjson.decode, resp)
    if not pok or type(parsed) ~= "table" then
        return nil, _("Could not read the response from the Bible source.")
    end
    if parsed.error then
        return nil, string.format(_("%s not found (%s)."), reference, tostring(parsed.error))
    end
    if not parsed.verses or #parsed.verses == 0 then
        return nil, string.format(_("No verses returned for \"%s\"."), reference)
    end

    return {
        reference        = parsed.reference or reference,
        translation_name = parsed.translation_name or self:translationName(translation),
        translation_id   = translation,
        text             = parsed.text or "",
        verses           = parsed.verses,
    }
end

-- ---------- rendering -------------------------------------------------------

local function clean(s)
    return (tostring(s or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function render_passage(passage)
    local lines = {}
    for _ignore, v in ipairs(passage.verses or {}) do
        local vt = clean(v.text)
        local n = v.verse
        if n then
            lines[#lines + 1] = string.format("%s. %s", tostring(n), vt)
        else
            lines[#lines + 1] = vt
        end
    end
    local body = table.concat(lines, "\n")
    if body == "" then body = clean(passage.text) end
    return string.format("%s  (%s)\n\n%s",
        passage.reference, passage.translation_name or passage.translation_id, body)
end

function Bible:showPassage(passage)
    UIManager:show(TextViewer:new{
        title = passage.reference,
        text  = render_passage(passage),
    })
end

-- ---------- AI (Anthropic, reused from The Daily's config) ------------------

-- Generic one-shot completion. system/user are plain strings. Returns text|nil.
function Bible:aiComplete(ai, system, user)
    if not ai or not ai.endpoint or ai.endpoint == "" then return nil end
    local ok, rapidjson = pcall(require, "rapidjson"); if not ok then return nil end
    local provider = ai.provider
    if not provider then
        provider = ai.endpoint:match("anthropic") and "anthropic" or "openai"
    end
    local body, headers
    if provider == "anthropic" then
        body = rapidjson.encode({
            model = ai.model or "claude-haiku-5-5",
            max_tokens = 1500,
            system = system,
            messages = { { role = "user", content = user } },
        })
        headers = {
            ["Content-Type"]      = "application/json",
            ["Content-Length"]    = tostring(#body),
            ["x-api-key"]         = ai.api_key or "",
            ["anthropic-version"] = "2023-06-01",
        }
    else -- openai-compatible
        body = rapidjson.encode({
            model = ai.model or "gpt-4o-mini",
            messages = {
                { role = "system", content = system },
                { role = "user",   content = user },
            },
        })
        headers = {
            ["Content-Type"]   = "application/json",
            ["Content-Length"] = tostring(#body),
            ["Authorization"]  = "Bearer " .. (ai.api_key or ""),
        }
    end
    local resp, err = http_do{ url = ai.endpoint, method = "POST", body = body, headers = headers }
    if not resp then logger.warn("Bible: AI request failed:", err); return nil end
    local pok, parsed = pcall(rapidjson.decode, resp)
    if not pok or not parsed then return nil end
    if provider == "anthropic" then
        if parsed.content and parsed.content[1] and parsed.content[1].text then
            return parsed.content[1].text
        end
        if parsed.error then logger.warn("Bible: Anthropic error:", parsed.error.message) end
        return nil
    else
        if parsed.choices and parsed.choices[1] and parsed.choices[1].message then
            return parsed.choices[1].message.content
        end
        return nil
    end
end

local LECTIO_SYSTEM =
    "You are a gentle spiritual director guiding a Lectio Divina, the ancient " ..
    "practice of prayerful Scripture reading. The user gives you one passage. " ..
    "Guide them through four movements, each with a short heading and 2-4 " ..
    "sentences grounded in THIS specific passage (quote short phrases from it):\n" ..
    "1. Lectio (Read) — what the passage says; invite a slow first reading.\n" ..
    "2. Meditatio (Meditate) — a word or image to dwell on, and why.\n" ..
    "3. Oratio (Pray) — a short prayer that flows from the text.\n" ..
    "4. Contemplatio (Contemplate) — an invitation to rest silently in God.\n" ..
    "Warm, unhurried, non-denominational. Plain text only, no markdown."

-- ---------- Feature 1: Read passage -----------------------------------------

function Bible:promptReference(title, on_submit)
    local dialog
    dialog = InputDialog:new{
        title = title or _("Enter a passage"),
        input = self:settings():readSetting("last_reference") or "",
        input_hint = _("e.g. John 3:16 or Psalm 23"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Go"), is_enter_default = true, callback = function()
                local ref = dialog:getInputText()
                UIManager:close(dialog)
                on_submit(ref)
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function Bible:readPassage()
    self:promptReference(_("Read passage"), function(ref)
        ref = clean(ref)
        if ref == "" then return end
        NetworkMgr:runWhenOnline(function()
            local Trapper = require("ui/trapper")
            Trapper:wrap(function()
                Trapper:info(string.format(_("Fetching %s…"), ref))
                local passage, err = self:fetchPassage(ref, self:getTranslation())
                Trapper:reset()
                if not passage then
                    UIManager:show(InfoMessage:new{ text = err or _("Could not fetch passage.") })
                    return
                end
                local s = self:settings()
                s:saveSetting("last_reference", passage.reference); s:flush()
                self:showPassage(passage)
            end)
        end)
    end)
end

-- ---------- Feature 2: Lectio Divina ----------------------------------------

function Bible:lectioForReference(ref)
    ref = clean(ref)
    if ref == "" then return end
    local ai = self:loadAIConfig()
    if not ai or not ai.endpoint or ai.endpoint == "" then
        UIManager:show(InfoMessage:new{ text = string.format(
            _("Lectio Divina needs an AI endpoint.\nAdd an [ai] block (endpoint + api_key) to The Daily's config:\n%s"),
            THEDAILY_CONFIG) })
        return
    end
    NetworkMgr:runWhenOnline(function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            Trapper:info(string.format(_("Fetching %s…"), ref))
            local passage, err = self:fetchPassage(ref, self:getTranslation())
            if not passage then
                Trapper:reset()
                UIManager:show(InfoMessage:new{ text = err or _("Could not fetch passage.") })
                return
            end
            local s = self:settings()
            s:saveSetting("last_reference", passage.reference); s:flush()

            Trapper:info(_("Preparing your Lectio Divina…"))
            local user = string.format("Passage: %s (%s)\n\n%s",
                passage.reference, passage.translation_name, clean(passage.text))
            local guidance = self:aiComplete(ai, LECTIO_SYSTEM, user)
            Trapper:reset()

            local text
            if guidance then
                text = string.format("%s\n\n%s\n\n%s\n%s",
                    render_passage(passage),
                    "──────────────  Lectio Divina  ──────────────",
                    clean(passage.reference), guidance)
            else
                text = render_passage(passage) ..
                    "\n\n" .. _("(AI guidance was unavailable — sit quietly with the passage above.)")
            end
            UIManager:show(TextViewer:new{
                title = _("Lectio Divina — ") .. passage.reference,
                text  = text,
            })
        end)
    end)
end

function Bible:lectioDivina()
    local last = self:settings():readSetting("last_reference")
    if last and last ~= "" then
        -- Offer to reuse the last passage, or enter a new one.
        local dialog
        dialog = ButtonDialog:new{
            title = string.format(_("Lectio Divina\n\nUse your last passage?\n%s"), last),
            buttons = {
                {{ text = string.format(_("Use %s"), last), callback = function()
                    UIManager:close(dialog); self:lectioForReference(last)
                end }},
                {{ text = _("Enter a different passage"), callback = function()
                    UIManager:close(dialog)
                    self:promptReference(_("Lectio Divina — passage"), function(ref)
                        self:lectioForReference(ref)
                    end)
                end }},
                {{ text = _("Cancel"), callback = function() UIManager:close(dialog) end }},
            },
        }
        UIManager:show(dialog)
    else
        self:promptReference(_("Lectio Divina — passage"), function(ref)
            self:lectioForReference(ref)
        end)
    end
end

-- ---------- Feature 3: Reading plan -----------------------------------------

function Bible:markRead(date)
    local s = self:settings()
    local done = s:readSetting("done") or {}
    done[date] = true
    s:saveSetting("done", done); s:flush()
end

function Bible:isRead(date)
    local done = self:settings():readSetting("done")
    return done and done[date] == true
end

function Bible:readingPlan()
    local cfg, created = self:loadConfig()
    if created then
        UIManager:show(InfoMessage:new{ timeout = 4, text = string.format(
            _("Created a starter reading plan:\n%s\nEdit it over USB to set your own schedule."), CONFIG) })
    end
    local today = os.date("%Y-%m-%d")
    local ref = cfg and cfg.plan and cfg.plan[today] or nil

    if not ref then
        UIManager:show(InfoMessage:new{ text = string.format(
            _("Nothing scheduled for today (%s).\n\nAdd an entry to your plan:\n%s"), today, CONFIG) })
        return
    end

    local read_mark = self:isRead(today) and _("  ✓ read") or ""
    local dialog
    dialog = ButtonDialog:new{
        title = string.format(_("Reading plan · %s\n\n%s%s"), today, ref, read_mark),
        buttons = {
            {{ text = _("Open passage"), callback = function()
                UIManager:close(dialog)
                NetworkMgr:runWhenOnline(function()
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function()
                        Trapper:info(string.format(_("Fetching %s…"), ref))
                        local passage, err = self:fetchPassage(ref, self:getTranslation())
                        Trapper:reset()
                        if not passage then
                            UIManager:show(InfoMessage:new{ text = err or _("Could not fetch passage.") })
                            return
                        end
                        local s = self:settings()
                        s:saveSetting("last_reference", passage.reference); s:flush()
                        self:showPassage(passage)
                    end)
                end)
            end }},
            {{ text = self:isRead(today) and _("Mark as unread") or _("Mark as read"),
               callback = function()
                UIManager:close(dialog)
                if self:isRead(today) then
                    local s = self:settings()
                    local done = s:readSetting("done") or {}
                    done[today] = nil
                    s:saveSetting("done", done); s:flush()
                    UIManager:show(InfoMessage:new{ timeout = 2, text = _("Marked as unread.") })
                else
                    self:markRead(today)
                    UIManager:show(InfoMessage:new{ timeout = 2,
                        text = string.format(_("Marked %s as read. 🙏"), ref) })
                end
            end }},
            {{ text = _("Close"), callback = function() UIManager:close(dialog) end }},
        },
    }
    UIManager:show(dialog)
end

-- ---------- translation picker ----------------------------------------------

function Bible:translationMenu()
    local current = self:getTranslation()
    local items = {}
    for _ignore, t in ipairs(TRANSLATIONS) do
        items[#items + 1] = {
            text = t.name .. " (" .. t.id .. ")",
            checked_func = function() return self:getTranslation() == t.id end,
            callback = function()
                local s = self:settings()
                s:saveSetting("translation", t.id); s:flush()
            end,
        }
    end
    return items
end

-- ---------- wiring -----------------------------------------------------------

function Bible:onDispatcherRegisterActions()
    Dispatcher:registerAction("bible_read",
        { category = "none", event = "BibleRead", title = _("Bible: read passage"), general = true })
    Dispatcher:registerAction("bible_lectio",
        { category = "none", event = "BibleLectio", title = _("Bible: Lectio Divina"), general = true })
    Dispatcher:registerAction("bible_plan",
        { category = "none", event = "BiblePlan", title = _("Bible: reading plan"), general = true })
end

function Bible:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function Bible:addToMainMenu(menu_items)
    menu_items.bible = {
        text = _("Bible"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("Read passage"), callback = function() self:readPassage() end },
            { text = _("Lectio Divina"), callback = function() self:lectioDivina() end },
            { text = _("Reading plan"), callback = function() self:readingPlan() end },
            {
                text_func = function()
                    return _("Translation: ") .. self:getTranslation()
                end,
                sub_item_table_func = function() return self:translationMenu() end,
            },
            { text = _("Where are my files?"), keep_menu_open = true, callback = function()
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("Settings & read log:\n%s\n\nReading plan (edit over USB):\n%s\n\nAI key is read from The Daily's config:\n%s"),
                    SETTINGS_FILE, CONFIG, THEDAILY_CONFIG) })
            end },
        },
    }
end

function Bible:onBibleRead() self:readPassage(); return true end
function Bible:onBibleLectio() self:lectioDivina(); return true end
function Bible:onBiblePlan() self:readingPlan(); return true end

return Bible
