--[[--
Bible — browse and read Scripture on your e-ink Kindle.

Browse-first reader:
  1. Read      — Book → Chapter → Verses, rendered as one flowing paragraph with
                 superscript verse numbers (¹⁶For God so loved… ¹⁷For God sent…).
  2. Search    — fuzzy reference jump ("jhn 3 16", "1 cor 13", "eccl 3") plus an
                 optional fuzzy text search over chapters you've already cached.
  3. Translation — toggle between translations; the choice is remembered.
  4. Lectio Divina — AI-guided prayerful reading grounded in a passage.
  5. Reading plan  — follow a dated plan from config.lua.

Two text backends (see fetchChapter):
  a. bible-api.com (online) for the free public-domain set: KJV, WEB, ASV, BBE.
  b. Pluggable GitHub-raw JSON for anything you host yourself (ESV, NIV, NIrV…):
        <source_base>/<CODE>/<bookId>/<chapter>.json
     returning { "reference": "...", "verses": [ {"verse":1,"text":"..."}, ... ] }
     bookId is a lowercase, no-space id, e.g. "john", "1corinthians", "psalms".

Every fetched chapter is cached under:
     /mnt/us/apps/bible/cache/<CODE>/<bookId>/<chapter>.json
so re-reads (and the fuzzy text search) work offline.

On-device files:
  /mnt/us/apps/bible/settings.lua  — chosen translation, last reference, read log
  /mnt/us/apps/bible/config.lua    — translations/source_base/default + reading plan
  /mnt/us/apps/thedaily/config.lua — reused for its [ai] block (never hardcode a key)
--]]--

local ButtonDialog    = require("ui/widget/buttondialog")
local Dispatcher      = require("dispatcher")
local InfoMessage     = require("ui/widget/infomessage")
local InputDialog     = require("ui/widget/inputdialog")
local Menu            = require("ui/widget/menu")
local TextViewer      = require("ui/widget/textviewer")
local UIManager       = require("ui/uimanager")
local NetworkMgr      = require("ui/network/manager")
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
local logger          = require("logger")
local _               = require("gettext")

local APP_DIR         = "/mnt/us/apps/bible"
local SETTINGS_FILE   = APP_DIR .. "/settings.lua"
local CACHE_DIR       = APP_DIR .. "/cache"
local CONFIG          = APP_DIR .. "/config.lua"
local THEDAILY_CONFIG = "/mnt/us/apps/thedaily/config.lua"

-- ---------- defaults (used when config.lua is absent) -----------------------

local DEFAULT_SOURCE_BASE = "https://raw.githubusercontent.com/tdcoffey40/bible_study/main"
local DEFAULT_CODE        = "ESV"
local DEFAULT_TRANSLATIONS = {
    { code = "KJV",  label = "King James",       via = "bibleapi", api = "kjv" },
    { code = "WEB",  label = "World English",    via = "bibleapi", api = "web" },
    { code = "ASV",  label = "American Standard", via = "bibleapi", api = "asv" },
    { code = "BBE",  label = "Basic English",    via = "bibleapi", api = "bbe" },
    { code = "ESV",  label = "ESV",  via = "esvapi" },
    { code = "NIV",  label = "NIV",  via = "json" },
    { code = "NIRV", label = "NIrV", via = "json" },
}

-- ---------- the 66 books ----------------------------------------------------
-- name   : used for display AND for the bible-api.com URL (e.g. "1 Corinthians")
-- id     : lowercase, no-space id, used for json schema + cache path
-- chapters, testament ("OT"/"NT"), ab = common abbreviations (fuzzy aids)

local BOOKS = {
    { name="Genesis",         id="genesis",       chapters=50, testament="OT", ab={"gen","gn"} },
    { name="Exodus",          id="exodus",        chapters=40, testament="OT", ab={"exo","ex","exod"} },
    { name="Leviticus",       id="leviticus",     chapters=27, testament="OT", ab={"lev","lv"} },
    { name="Numbers",         id="numbers",       chapters=36, testament="OT", ab={"num","nm","nu"} },
    { name="Deuteronomy",     id="deuteronomy",   chapters=34, testament="OT", ab={"deut","dt","deu"} },
    { name="Joshua",          id="joshua",        chapters=24, testament="OT", ab={"josh","jos"} },
    { name="Judges",          id="judges",        chapters=21, testament="OT", ab={"judg","jdg"} },
    { name="Ruth",            id="ruth",          chapters=4,  testament="OT", ab={"rth","ru"} },
    { name="1 Samuel",        id="1samuel",       chapters=31, testament="OT", ab={"1sam","1sa","1sm"} },
    { name="2 Samuel",        id="2samuel",       chapters=24, testament="OT", ab={"2sam","2sa","2sm"} },
    { name="1 Kings",         id="1kings",        chapters=22, testament="OT", ab={"1kgs","1ki","1kg"} },
    { name="2 Kings",         id="2kings",        chapters=25, testament="OT", ab={"2kgs","2ki","2kg"} },
    { name="1 Chronicles",    id="1chronicles",   chapters=29, testament="OT", ab={"1chron","1chr","1ch"} },
    { name="2 Chronicles",    id="2chronicles",   chapters=36, testament="OT", ab={"2chron","2chr","2ch"} },
    { name="Ezra",            id="ezra",          chapters=10, testament="OT", ab={"ezr"} },
    { name="Nehemiah",        id="nehemiah",      chapters=13, testament="OT", ab={"neh","ne"} },
    { name="Esther",          id="esther",        chapters=10, testament="OT", ab={"esth","est"} },
    { name="Job",             id="job",           chapters=42, testament="OT", ab={"jb"} },
    { name="Psalms",          id="psalms",        chapters=150,testament="OT", ab={"ps","psa","psalm","pss"} },
    { name="Proverbs",        id="proverbs",      chapters=31, testament="OT", ab={"prov","prv","pr"} },
    { name="Ecclesiastes",    id="ecclesiastes",  chapters=12, testament="OT", ab={"eccl","ecc","qoh"} },
    { name="Song of Solomon", id="songofsolomon", chapters=8,  testament="OT", ab={"song","sos","ss","canticles"} },
    { name="Isaiah",          id="isaiah",        chapters=66, testament="OT", ab={"isa","is"} },
    { name="Jeremiah",        id="jeremiah",      chapters=52, testament="OT", ab={"jer","je"} },
    { name="Lamentations",    id="lamentations",  chapters=5,  testament="OT", ab={"lam","la"} },
    { name="Ezekiel",         id="ezekiel",       chapters=48, testament="OT", ab={"ezek","eze","ezk"} },
    { name="Daniel",          id="daniel",        chapters=12, testament="OT", ab={"dan","dn"} },
    { name="Hosea",           id="hosea",         chapters=14, testament="OT", ab={"hos","ho"} },
    { name="Joel",            id="joel",          chapters=3,  testament="OT", ab={"jl","joe"} },
    { name="Amos",            id="amos",          chapters=9,  testament="OT", ab={"am","amo"} },
    { name="Obadiah",         id="obadiah",       chapters=1,  testament="OT", ab={"obad","oba","ob"} },
    { name="Jonah",           id="jonah",         chapters=4,  testament="OT", ab={"jon","jnh"} },
    { name="Micah",           id="micah",         chapters=7,  testament="OT", ab={"mic","mi"} },
    { name="Nahum",           id="nahum",         chapters=3,  testament="OT", ab={"nah","na"} },
    { name="Habakkuk",        id="habakkuk",      chapters=3,  testament="OT", ab={"hab","hb"} },
    { name="Zephaniah",       id="zephaniah",     chapters=3,  testament="OT", ab={"zeph","zep","zp"} },
    { name="Haggai",          id="haggai",        chapters=2,  testament="OT", ab={"hag","hg"} },
    { name="Zechariah",       id="zechariah",     chapters=14, testament="OT", ab={"zech","zec","zc"} },
    { name="Malachi",         id="malachi",       chapters=4,  testament="OT", ab={"mal","ml"} },
    { name="Matthew",         id="matthew",       chapters=28, testament="NT", ab={"matt","mt","mat"} },
    { name="Mark",            id="mark",          chapters=16, testament="NT", ab={"mk","mrk","mar"} },
    { name="Luke",            id="luke",          chapters=24, testament="NT", ab={"lk","luk"} },
    { name="John",            id="john",          chapters=21, testament="NT", ab={"jhn","jn","joh"} },
    { name="Acts",            id="acts",          chapters=28, testament="NT", ab={"act","ac"} },
    { name="Romans",          id="romans",        chapters=16, testament="NT", ab={"rom","ro","rm"} },
    { name="1 Corinthians",   id="1corinthians",  chapters=16, testament="NT", ab={"1cor","1co","1corinth"} },
    { name="2 Corinthians",   id="2corinthians",  chapters=13, testament="NT", ab={"2cor","2co","2corinth"} },
    { name="Galatians",       id="galatians",     chapters=6,  testament="NT", ab={"gal","ga"} },
    { name="Ephesians",       id="ephesians",     chapters=6,  testament="NT", ab={"eph","ephes"} },
    { name="Philippians",     id="philippians",   chapters=4,  testament="NT", ab={"phil","php","phlp"} },
    { name="Colossians",      id="colossians",    chapters=4,  testament="NT", ab={"col","co"} },
    { name="1 Thessalonians", id="1thessalonians",chapters=5,  testament="NT", ab={"1thess","1th","1thes"} },
    { name="2 Thessalonians", id="2thessalonians",chapters=3,  testament="NT", ab={"2thess","2th","2thes"} },
    { name="1 Timothy",       id="1timothy",      chapters=6,  testament="NT", ab={"1tim","1ti","1tm"} },
    { name="2 Timothy",       id="2timothy",      chapters=4,  testament="NT", ab={"2tim","2ti","2tm"} },
    { name="Titus",           id="titus",         chapters=3,  testament="NT", ab={"tit","ti"} },
    { name="Philemon",        id="philemon",      chapters=1,  testament="NT", ab={"philem","phm","phlm"} },
    { name="Hebrews",         id="hebrews",       chapters=13, testament="NT", ab={"heb","hbr"} },
    { name="James",           id="james",         chapters=5,  testament="NT", ab={"jas","jm","jms"} },
    { name="1 Peter",         id="1peter",        chapters=5,  testament="NT", ab={"1pet","1pe","1pt"} },
    { name="2 Peter",         id="2peter",        chapters=3,  testament="NT", ab={"2pet","2pe","2pt"} },
    { name="1 John",          id="1john",         chapters=5,  testament="NT", ab={"1jn","1jhn","1jo"} },
    { name="2 John",          id="2john",         chapters=1,  testament="NT", ab={"2jn","2jhn","2jo"} },
    { name="3 John",          id="3john",         chapters=1,  testament="NT", ab={"3jn","3jhn","3jo"} },
    { name="Jude",            id="jude",          chapters=1,  testament="NT", ab={"jud","jde"} },
    { name="Revelation",      id="revelation",    chapters=22, testament="NT", ab={"rev","rv","apoc","apocalypse"} },
}

local DEFAULT_CONFIG = [[-- Bible config. Edit over USB, then re-run from the menu.
--
-- translations : the list offered in the Translation toggle. Each entry is
--   { code, label, via, [api] }.  via="bibleapi" fetches from bible-api.com
--   (needs the public-domain "api" code); via="json" fetches your own hosted
--   JSON at:  source_base/<CODE>/<bookId>/<chapter>.json
--   with shape { "reference":"...", "verses":[ {"verse":1,"text":"..."}, ... ] }
--   bookId is lowercase & no spaces, e.g. "john", "1corinthians", "psalms".
--   via="esvapi" fetches the ESV from the official api.esv.org (needs a free
--   personal key in esv_api_key below — ESV is copyrighted and can't be hosted).
-- source_base  : base URL for every via="json" translation.
-- esv_api_key  : your free key from https://api.esv.org/account/create-application/
-- default      : the CODE selected until you toggle another.
-- plan         : a reading plan mapping YYYY-MM-DD -> a passage reference.
return {
    source_base = "https://raw.githubusercontent.com/tdcoffey40/bible_study/main",
    esv_api_key = "",  -- free from https://api.esv.org/account/create-application/
    default = "ESV",
    translations = {
        { code="ESV",  label="ESV",  via="esvapi" },
        { code="KJV",  label="King James",        via="bibleapi", api="kjv" },
        { code="WEB",  label="World English",     via="bibleapi", api="web" },
        { code="ASV",  label="American Standard", via="bibleapi", api="asv" },
        { code="BBE",  label="Basic English",     via="bibleapi", api="bbe" },
        { code="NIV",  label="NIV",  via="json" },
        { code="NIRV", label="NIrV", via="json" },
    },
    plan = {
        ["2026-12-22"] = "John 1",
        ["2026-12-23"] = "John 2",
        ["2026-12-24"] = "Luke 2:1-20",
        ["2026-12-25"] = "John 3:16-21",
    },
}
]]

local Bible = WidgetContainer:extend{ name = "bible", is_doc_only = false }

-- ---------- small helpers ---------------------------------------------------

local function mkdir_p(path)
    local cur = ""
    for part in path:gmatch("[^/]+") do cur = cur .. "/" .. part; lfs.mkdir(cur) end
end

local function clean(s)
    return (tostring(s or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Unicode superscript digits for verse numbers.
local SUP = { ["0"]="⁰",["1"]="¹",["2"]="²",["3"]="³",["4"]="⁴",
              ["5"]="⁵",["6"]="⁶",["7"]="⁷",["8"]="⁸",["9"]="⁹" }
local function superscript(n)
    return (tostring(n):gsub("%d", function(d) return SUP[d] or d end))
end

-- Render an array of {verse, text} as one flowing paragraph.
local function render_paragraph(verses)
    local parts = {}
    for _idx, v in ipairs(verses or {}) do
        local vt = clean(v.text)
        if v.verse ~= nil then
            parts[#parts + 1] = superscript(v.verse) .. vt
        else
            parts[#parts + 1] = vt
        end
    end
    return table.concat(parts, " ")
end

-- Levenshtein distance (for fuzzy book resolution).
local function lev(a, b)
    local la, lb = #a, #b
    if la == 0 then return lb end
    if lb == 0 then return la end
    local prev = {}
    for j = 0, lb do prev[j] = j end
    for i = 1, la do
        local cur = { [0] = i }
        local ca = a:byte(i)
        for j = 1, lb do
            local cost = (ca == b:byte(j)) and 0 or 1
            local del, ins, sub = prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost
            local m = del
            if ins < m then m = ins end
            if sub < m then m = sub end
            cur[j] = m
        end
        prev = cur
    end
    return prev[lb]
end

local function url_encode_ref(s)
    s = s:gsub("[^%w%s:%.%-]", function(c) return string.format("%%%02X", string.byte(c)) end)
    s = s:gsub("%s+", "+")
    return s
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
    if opts.url:match("^https://") then
        -- The Kindle's old luasec defaults to an outdated TLS protocol and strict
        -- cert verification (which also fails when the device clock is off), so
        -- api.anthropic.com rejects the handshake. Force modern negotiation and
        -- skip verification to make HTTPS reachable from the device.
        req.protocol = "any"; req.options = "all"; req.verify = "none"
    end
    local ok, code = requester.request(req)
    if not ok then return nil, tostring(code) end
    return table.concat(chunks), code
end

-- ---------- settings & config -----------------------------------------------

function Bible:settings()
    if not self._settings then
        mkdir_p(APP_DIR)
        self._settings = LuaSettings:open(SETTINGS_FILE)
    end
    return self._settings
end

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

function Bible:configTable()
    if self._cfg == nil then
        local cfg = self:loadConfig()
        self._cfg = cfg or false
    end
    return self._cfg or nil
end

function Bible:getTranslations()
    if not self._translations then
        local cfg = self:configTable()
        if cfg and type(cfg.translations) == "table" and #cfg.translations > 0 then
            self._translations = cfg.translations
        else
            self._translations = DEFAULT_TRANSLATIONS
        end
    end
    return self._translations
end

function Bible:getSourceBase()
    local cfg = self:configTable()
    return (cfg and cfg.source_base) or DEFAULT_SOURCE_BASE
end

function Bible:getEsvKey()
    local cfg = self:configTable()
    return cfg and cfg.esv_api_key or ""
end

function Bible:getDefaultCode()
    local cfg = self:configTable()
    return (cfg and cfg.default) or DEFAULT_CODE
end

function Bible:getTranslationRecord(code)
    for _idx, t in ipairs(self:getTranslations()) do
        if t.code == code then return t end
    end
    return nil
end

function Bible:getTranslation()
    local code = self:settings():readSetting("translation_code") or self:getDefaultCode()
    if not self:getTranslationRecord(code) then
        local first = self:getTranslations()[1]
        code = first and first.code or code
    end
    return code
end

function Bible:setTranslation(code)
    local s = self:settings()
    s:saveSetting("translation_code", code)
    s:flush()
end

-- Load only the [ai] block from The Daily's config (so we never hardcode a key).
function Bible:loadAIConfig()
    local chunk = loadfile(THEDAILY_CONFIG)
    if not chunk then return nil end
    local ok, cfg = pcall(chunk)
    if not ok or type(cfg) ~= "table" then return nil end
    return cfg.ai
end

-- ---------- book lookup / fuzzy reference -----------------------------------

function Bible:bookById(id)
    for _idx, b in ipairs(BOOKS) do
        if b.id == id then return b end
    end
    return nil
end

-- Resolve a (space-stripped, lowercased) book query to a book, fuzzily.
function Bible:resolveBook(q)
    q = (q or ""):gsub("%s", ""):lower()
    if q == "" then return nil end
    -- 1. exact id
    for _idx, b in ipairs(BOOKS) do if b.id == q then return b end end
    -- 2. exact abbreviation
    for _idx, b in ipairs(BOOKS) do
        for _k, a in ipairs(b.ab or {}) do if a == q then return b end end
    end
    -- 3. prefix of id or name
    for _idx, b in ipairs(BOOKS) do
        local nn = b.name:lower():gsub("%s", "")
        if b.id:sub(1, #q) == q or nn:sub(1, #q) == q then return b end
    end
    -- 4. substring
    for _idx, b in ipairs(BOOKS) do
        local nn = b.name:lower():gsub("%s", "")
        if b.id:find(q, 1, true) or nn:find(q, 1, true) then return b end
    end
    -- 5. nearest by edit distance
    local best, bestd
    for _idx, b in ipairs(BOOKS) do
        local nn = b.name:lower():gsub("%s", "")
        local d = math.min(lev(q, b.id), lev(q, nn))
        for _k, a in ipairs(b.ab or {}) do
            local da = lev(q, a); if da < d then d = da end
        end
        if not bestd or d < bestd then bestd = d; best = b end
    end
    if best and bestd <= 3 then return best end
    return nil
end

-- parseReference(input) -> book, chapter, vstart, vend
--   chapter nil => only a book was recognised (open the chapter browser)
--   vstart nil  => whole chapter
function Bible:parseReference(input)
    if not input then return nil end
    local s = input:lower():gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return nil end

    -- leading ordinal (1/2/3 or roman i/ii/iii) belongs to the book name
    local ord = ""
    local o, r = s:match("^([123])%s*%.?%s*(%a.*)$")
    if o then
        ord = o; s = r
    else
        local ro, rr = s:match("^(iii?)%s+(%a.*)$")
        if ro then ord = tostring(#ro); s = rr end
    end

    -- split the alphabetic book name from the trailing numbers
    local namepart, tail = s:match("^(%a[%a%s]-)%s*(%d.*)$")
    if not namepart then namepart = s; tail = "" end
    namepart = namepart:gsub("%s+$", "")

    local q = (ord ~= "" and ord or "") .. namepart:gsub("%s", "")
    local book = self:resolveBook(q)
    if not book then return nil end

    local chapter, vstart, vend
    if tail and tail ~= "" then
        local c, vpart = tail:match("^(%d+)[:%s%.%-]*(.*)$")
        chapter = tonumber(c)
        if vpart and vpart ~= "" then
            local a, b = vpart:match("(%d+)%s*%-%s*(%d+)")
            if a then
                vstart = tonumber(a); vend = tonumber(b)
            else
                local one = vpart:match("(%d+)")
                if one then vstart = tonumber(one); vend = vstart end
            end
        end
    end
    return book, chapter, vstart, vend
end

-- ---------- cache -----------------------------------------------------------

function Bible:cachePath(code, bookId, chapter)
    return string.format("%s/%s/%s/%d.json", CACHE_DIR, code, bookId, chapter)
end

function Bible:readCache(code, bookId, chapter)
    local p = self:cachePath(code, bookId, chapter)
    if not lfs.attributes(p, "mode") then return nil end
    local f = io.open(p, "r"); if not f then return nil end
    local data = f:read("*a"); f:close()
    local ok, rj = pcall(require, "rapidjson"); if not ok then return nil end
    local pok, parsed = pcall(rj.decode, data)
    if not pok or type(parsed) ~= "table" or type(parsed.verses) ~= "table" then return nil end
    return parsed
end

function Bible:writeCache(code, bookId, chapter, chap)
    local ok, rj = pcall(require, "rapidjson"); if not ok then return end
    local okd, data = pcall(rj.encode, chap); if not okd then return end
    mkdir_p(string.format("%s/%s/%s", CACHE_DIR, code, bookId))
    local f = io.open(self:cachePath(code, bookId, chapter), "w")
    if f then f:write(data); f:close() end
end

-- ---------- chapter fetch (backends) ----------------------------------------
-- Returns a normalized chapter: { reference=, verses={ {verse=,text=}, ... } }
-- or nil, err. Always writes the cache on success.

function Bible:fetchChapter(code, book, chapter)
    local rec = self:getTranslationRecord(code)
    if not rec then return nil, _("Unknown translation.") end
    local ok_json, rj = pcall(require, "rapidjson")
    if not ok_json then return nil, _("JSON support unavailable.") end

    if rec.via == "json" then
        local url = string.format("%s/%s/%s/%d.json",
            self:getSourceBase(), rec.code, book.id, chapter)
        local missing = string.format(
            _("%s text isn't available yet — add %s/%s/%d.json to your source repo"),
            rec.code, rec.code, book.id, chapter)
        local resp, httpcode = http_do{ url = url }
        if not resp then return nil, string.format(_("Network error: %s"), tostring(httpcode)) end
        if (type(httpcode) == "number" and httpcode >= 400) or resp == "" then
            return nil, missing
        end
        local pok, parsed = pcall(rj.decode, resp)
        if not pok or type(parsed) ~= "table" or type(parsed.verses) ~= "table" then
            return nil, missing
        end
        local verses = {}
        for _idx, v in ipairs(parsed.verses) do
            verses[#verses + 1] = { verse = tonumber(v.verse) or v.verse, text = tostring(v.text or "") }
        end
        local chap = { reference = parsed.reference or (book.name .. " " .. chapter), verses = verses }
        self:writeCache(code, book.id, chapter, chap)
        return chap
    end

    if rec.via == "esvapi" then
        local key = self:getEsvKey()
        if not key or key == "" then
            return nil, _("ESV needs a free key from api.esv.org.\n" ..
                "Add esv_api_key to /mnt/us/apps/bible/config.lua,\n" ..
                "or pick another translation in Settings ▸ Translation.")
        end
        local url = "https://api.esv.org/v3/passage/text/?q=" .. url_encode_ref(book.name .. " " .. chapter)
            .. "&include-headings=false&include-footnotes=false&include-passage-references=false"
            .. "&include-short-copyright=false&include-verse-numbers=true&include-first-verse-numbers=true"
            .. "&include-passage-horizontal-lines=false&include-heading-horizontal-lines=false&indent-paragraphs=0"
        local resp, httpcode = http_do{ url = url, headers = { ["Authorization"] = "Token " .. key } }
        if not resp then return nil, string.format(_("Network error: %s"), tostring(httpcode)) end
        if type(httpcode) == "number" and httpcode == 401 then
            return nil, _("ESV key was rejected (401). Check esv_api_key in the bible config.")
        end
        if (type(httpcode) == "number" and httpcode >= 400) or resp == "" then
            return nil, string.format(_("ESV fetch failed (%s)."), tostring(httpcode))
        end
        local pok, parsed = pcall(rj.decode, resp)
        if not pok or type(parsed) ~= "table" or type(parsed.passages) ~= "table" or not parsed.passages[1] then
            return nil, _("Could not read the ESV response.")
        end
        local body = tostring(parsed.passages[1])
        local positions = {}
        for pos, num in body:gmatch("()%[(%d+)%]") do
            positions[#positions + 1] = { pos = pos, num = tonumber(num) }
        end
        local verses = {}
        if #positions == 0 then
            verses[1] = { verse = 1, text = clean(body) }
        else
            for pi = 1, #positions do
                local marker_len = #("[" .. positions[pi].num .. "]")
                local text_start = positions[pi].pos + marker_len
                local text_end = positions[pi + 1] and (positions[pi + 1].pos - 1) or #body
                verses[#verses + 1] = { verse = positions[pi].num, text = clean(body:sub(text_start, text_end)) }
            end
        end
        local chap = { reference = parsed.canonical or (book.name .. " " .. chapter), verses = verses }
        self:writeCache(code, book.id, chapter, chap)
        return chap
    end

    -- bible-api.com: request the whole chapter, cache it, slice later.
    local api = rec.api or "web"
    local url = string.format("https://bible-api.com/%s?translation=%s",
        url_encode_ref(book.name .. " " .. chapter), api)
    local resp, err = http_do{ url = url }
    if not resp then return nil, string.format(_("Network error: %s"), tostring(err)) end
    local pok, parsed = pcall(rj.decode, resp)
    if not pok or type(parsed) ~= "table" then
        return nil, _("Could not read the response from the Bible source.")
    end
    if parsed.error then
        return nil, string.format(_("%s %d not found (%s)."), book.name, chapter, tostring(parsed.error))
    end
    if not parsed.verses or #parsed.verses == 0 then
        return nil, string.format(_("No verses returned for %s %d."), book.name, chapter)
    end
    local verses = {}
    for _idx, v in ipairs(parsed.verses) do
        verses[#verses + 1] = { verse = tonumber(v.verse) or v.verse, text = tostring(v.text or "") }
    end
    local chap = { reference = parsed.reference or (book.name .. " " .. chapter), verses = verses }
    self:writeCache(code, book.id, chapter, chap)
    return chap
end

-- ---------- rendering a browsed passage -------------------------------------

function Bible:referenceString(book, chapter, vstart, vend)
    if vstart then
        if vend and vend ~= vstart then
            return string.format("%s %d:%d-%d", book.name, chapter, vstart, vend)
        end
        return string.format("%s %d:%d", book.name, chapter, vstart)
    end
    return string.format("%s %d", book.name, chapter)
end

function Bible:showChapter(book, chapter, chap, vstart, vend)
    local verses = chap.verses or {}
    local sel = {}
    if vstart then
        for _idx, v in ipairs(verses) do
            local n = tonumber(v.verse)
            if n and n >= vstart and n <= (vend or vstart) then sel[#sel + 1] = v end
        end
    end
    if #sel == 0 then sel = verses end

    local rec = self:getTranslationRecord(self:getTranslation())
    local label = rec and rec.label or self:getTranslation()
    local ref = self:referenceString(book, chapter, vstart, vend)
    local text = string.format("%s  —  %s\n\n%s", ref, label, render_paragraph(sel))

    local s = self:settings()
    s:saveSetting("last_reference", ref); s:flush()

    UIManager:show(TextViewer:new{ title = ref, text = text,
        close_callback = function() self:returnToDesk() end })
end

-- Open a browsed passage: cache first, else go online (Trapper + NetworkMgr).
function Bible:openPassage(book, chapter, vstart, vend)
    chapter = chapter or 1
    if chapter < 1 then chapter = 1 end
    if chapter > book.chapters then chapter = book.chapters end
    local code = self:getTranslation()

    local cached = self:readCache(code, book.id, chapter)
    if cached then
        self:showChapter(book, chapter, cached, vstart, vend)
        return
    end

    NetworkMgr:runWhenOnline(function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            Trapper:info(string.format(_("Fetching %s %d…"), book.name, chapter))
            local chap, err = self:fetchChapter(code, book, chapter)
            Trapper:reset()
            if not chap then
                UIManager:show(InfoMessage:new{ text = err or _("Could not fetch passage.") })
                return
            end
            self:showChapter(book, chapter, chap, vstart, vend)
        end)
    end)
end

-- ---------- browse: Book -> Chapter -> Verses -------------------------------

function Bible:closeMenu()
    if self._menu then UIManager:close(self._menu); self._menu = nil end
end

-- Return to The Desk home screen (falls through to the file manager if The Desk
-- isn't installed). Used when leaving Bible entirely (menu ✕ or closing a
-- passage); in-app "< back" items navigate up instead and never call this.
function Bible:returnToDesk()
    UIManager:nextTick(function()
        UIManager:broadcastEvent(require("ui/event"):new("ShowTheDesk"))
    end)
end

function Bible:bookBrowser()
    self:closeMenu()
    local item_table = {}
    item_table[#item_table + 1] = { text = "══  " .. _("Old Testament") .. "  ══" }
    for _idx, b in ipairs(BOOKS) do
        if b.testament == "OT" then item_table[#item_table + 1] = { text = b.name, book = b } end
    end
    item_table[#item_table + 1] = { text = "══  " .. _("New Testament") .. "  ══" }
    for _idx, b in ipairs(BOOKS) do
        if b.testament == "NT" then item_table[#item_table + 1] = { text = b.name, book = b } end
    end
    self._menu = Menu:new{
        title = _("Bible — choose a book"),
        item_table = item_table,
        is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight(),
        onMenuSelect = function(_m, item)
            if item.book then self:chapterBrowser(item.book) end
        end,
        close_callback = function() self._menu = nil; self:returnToDesk() end,
    }
    UIManager:show(self._menu)
end

function Bible:chapterBrowser(book)
    self:closeMenu()
    local item_table = { { text = "< " .. _("Books"), back = true } }
    for c = 1, book.chapters do
        item_table[#item_table + 1] = { text = string.format(_("Chapter %d"), c), chapter = c }
    end
    self._menu = Menu:new{
        title = book.name,
        item_table = item_table,
        is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight(),
        onMenuSelect = function(_m, item)
            if item.back then self:bookBrowser()
            elseif item.chapter then self:verseBrowser(book, item.chapter) end
        end,
        close_callback = function() self._menu = nil; self:returnToDesk() end,
    }
    UIManager:show(self._menu)
end

-- A small framed button for the verse-tile bars.
function Bible:_vbtn(label, w, cb, enabled)
    return Button:new{
        text = label, width = w, height = Screen:scaleBySize(46), align = "center",
        bordersize = Size.border.window, radius = Size.radius.window,
        margin = 0, padding = Size.padding.default,
        text_font_face = "cfont", text_font_size = 16,
        enabled = enabled ~= false, callback = cb,
    }
end

-- Pick a chapter: fetch it (cache-or-online), then show its verses as tiles.
function Bible:verseBrowser(book, chapter)
    self:closeMenu()
    local code = self:getTranslation()
    local cached = self:readCache(code, book.id, chapter)
    if cached then self:showVerseTiles(book, chapter, cached); return end
    NetworkMgr:runWhenOnline(function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            Trapper:info(string.format(_("Fetching %s %d…"), book.name, chapter))
            local chap, err = self:fetchChapter(code, book, chapter)
            Trapper:reset()
            if not chap then
                UIManager:show(InfoMessage:new{ text = err or _("Could not fetch passage.") })
                self:chapterBrowser(book)
                return
            end
            self:showVerseTiles(book, chapter, chap)
        end)
    end)
end

-- Full-screen grid of verse-number tiles (paginated for long chapters).
function Bible:showVerseTiles(book, chapter, chap, page)
    self:closeMenu()
    page = page or 1
    local verses = {}
    for _vi = 1, #(chap.verses or {}) do
        local n = tonumber(chap.verses[_vi].verse)
        if n then verses[#verses + 1] = n end
    end
    if #verses == 0 then self:showChapter(book, chapter, chap); return end

    local scr_w, scr_h = Screen:getWidth(), Screen:getHeight()
    local margin = Screen:scaleBySize(16)
    local gap = Screen:scaleBySize(8)
    local inner_w = scr_w - 2 * margin
    local cols = 6
    local tile_w = math.floor((inner_w - (cols - 1) * gap) / cols)
    local tile_h = Screen:scaleBySize(60)

    local title = TextBoxWidget:new{
        text = string.format(_("%s %d — tap a verse"), book.name, chapter),
        face = Font:getFace("cfont", 22), bold = true, alignment = "center", width = inner_w }

    local bar_w = math.floor((inner_w - 2 * gap) / 3)
    local topbar = HorizontalGroup:new{ align = "center",
        self:_vbtn("< " .. _("Chapters"), bar_w, function() self:chapterBrowser(book) end),
        HorizontalSpan:new{ width = gap },
        self:_vbtn(_("Whole chapter"), bar_w, function()
            self:closeMenu(); self:showChapter(book, chapter, chap) end),
        HorizontalSpan:new{ width = gap },
        self:_vbtn(_("⌂ Desk"), bar_w, function() self:closeMenu(); self:returnToDesk() end),
    }

    -- how many rows fit between the top bar and the pager
    local reserved = Screen:scaleBySize(8 + 34 + 8 + 46 + 12 + 52 + 10)
    local grid_h = scr_h - 2 * margin - reserved
    local rows = math.max(1, math.floor((grid_h + gap) / (tile_h + gap)))
    local per_page = cols * rows
    local total_pages = math.max(1, math.ceil(#verses / per_page))
    if page > total_pages then page = total_pages end
    if page < 1 then page = 1 end

    local grid = VerticalGroup:new{ align = "center" }
    local start_i = (page - 1) * per_page + 1
    local end_i = math.min(#verses, start_i + per_page - 1)
    local i = start_i
    while i <= end_i do
        local row = HorizontalGroup:new{ align = "center" }
        for c = 1, cols do
            if i <= end_i then
                local n = verses[i]
                table.insert(row, Button:new{
                    text = tostring(n), width = tile_w, height = tile_h, align = "center",
                    bordersize = Size.border.default, radius = 0, margin = 0, padding = 0,
                    text_font_face = "cfont", text_font_size = 20,
                    callback = function()
                        self:closeMenu(); self:showChapter(book, chapter, chap, n, n)
                    end,
                })
                i = i + 1
            else
                table.insert(row, HorizontalSpan:new{ width = tile_w })
            end
            if c < cols then table.insert(row, HorizontalSpan:new{ width = gap }) end
        end
        table.insert(grid, row)
        table.insert(grid, VerticalSpan:new{ width = gap })
    end

    local content = VerticalGroup:new{ align = "center",
        VerticalSpan:new{ width = Screen:scaleBySize(8) },
        title,
        VerticalSpan:new{ width = Screen:scaleBySize(8) },
        topbar,
        VerticalSpan:new{ width = Screen:scaleBySize(12) },
        grid,
    }
    if total_pages > 1 then
        local pw = Screen:scaleBySize(150)
        local label = TextBoxWidget:new{
            text = string.format(_("Page %d / %d"), page, total_pages),
            face = Font:getFace("cfont", 16), alignment = "center", width = Screen:scaleBySize(150) }
        table.insert(content, HorizontalGroup:new{ align = "center",
            self:_vbtn(_("Prev"), pw, (page > 1) and function()
                self:showVerseTiles(book, chapter, chap, page - 1) end or nil, page > 1),
            HorizontalSpan:new{ width = gap },
            CenterContainer:new{ dimen = Geom:new{ w = Screen:scaleBySize(150), h = Screen:scaleBySize(46) }, label },
            HorizontalSpan:new{ width = gap },
            self:_vbtn(_("Next"), pw, (page < total_pages) and function()
                self:showVerseTiles(book, chapter, chap, page + 1) end or nil, page < total_pages),
        })
    end

    self._menu = FrameContainer:new{
        width = scr_w, height = scr_h,
        background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = 0, margin = 0,
        CenterContainer:new{ dimen = Geom:new{ w = scr_w, h = scr_h }, content },
    }
    self._menu.covers_fullscreen = true
    UIManager:show(self._menu, "full")
end

function Bible:promptVerseRange(book, chapter)
    local dialog
    dialog = InputDialog:new{
        title = string.format(_("%s %d — verses"), book.name, chapter),
        input = "",
        input_hint = _("e.g. 16-21, 16, or all"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Show"), is_enter_default = true, callback = function()
                local t = (dialog:getInputText() or ""):lower():gsub("%s", "")
                UIManager:close(dialog)
                if t == "" or t == "all" then self:openPassage(book, chapter); return end
                local a, b = t:match("(%d+)%-(%d+)")
                if a then
                    self:openPassage(book, chapter, tonumber(a), tonumber(b))
                else
                    local one = t:match("(%d+)")
                    if one then self:openPassage(book, chapter, tonumber(one), tonumber(one))
                    else self:openPassage(book, chapter) end
                end
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

-- ---------- search: fuzzy reference jump + fuzzy cache text search ----------

function Bible:search()
    local dialog
    dialog = InputDialog:new{
        title = _("Search the Bible"),
        input = self:settings():readSetting("last_reference") or "",
        input_hint = _("john 3:16 · 1 cor 13 · eccl 3"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Find in cache"), callback = function()
                local q = dialog:getInputText() or ""
                UIManager:close(dialog)
                self:textSearch(q)
            end },
            { text = _("Go"), is_enter_default = true, callback = function()
                local q = dialog:getInputText() or ""
                UIManager:close(dialog)
                self:jumpToReference(q)
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function Bible:jumpToReference(input)
    local book, chapter, vstart, vend = self:parseReference(input)
    if not book then
        UIManager:show(InfoMessage:new{ text = string.format(
            _("Couldn't find a book in \"%s\".\nTry e.g. John 3:16, 1 Cor 13, Eccl 3."), clean(input)) })
        return
    end
    if not chapter then
        self:chapterBrowser(book)
        return
    end
    self:openPassage(book, chapter, vstart, vend)
end

-- normalize text for approximate matching (punctuation -> spaces)
local function norm_for_search(s)
    return (" " .. tostring(s):lower():gsub("[^%w]+", " ") .. " ")
end

function Bible:textSearch(query)
    query = clean(query)
    if query == "" then
        UIManager:show(InfoMessage:new{ text = _("Type some words to search your cached chapters.") })
        return
    end
    local needle = norm_for_search(query):gsub("^%s+", ""):gsub("%s+$", "")
    local code = self:getTranslation()
    local dir = CACHE_DIR .. "/" .. code
    if not lfs.attributes(dir, "mode") then
        UIManager:show(InfoMessage:new{ text = string.format(
            _("Nothing cached yet for %s.\nText search only covers chapters you've already opened."), code) })
        return
    end
    local ok, rj = pcall(require, "rapidjson")
    if not ok then
        UIManager:show(InfoMessage:new{ text = _("JSON support unavailable.") })
        return
    end

    local results = {}
    local limit = 200
    for bookId in lfs.dir(dir) do
        if bookId ~= "." and bookId ~= ".." then
            local bdir = dir .. "/" .. bookId
            if lfs.attributes(bdir, "mode") == "directory" then
                local book = self:bookById(bookId)
                local bname = book and book.name or bookId
                for fn in lfs.dir(bdir) do
                    local cnum = fn:match("^(%d+)%.json$")
                    if cnum then
                        local f = io.open(bdir .. "/" .. fn, "r")
                        if f then
                            local data = f:read("*a"); f:close()
                            local pok, parsed = pcall(rj.decode, data)
                            if pok and type(parsed) == "table" and type(parsed.verses) == "table" then
                                for _idx, v in ipairs(parsed.verses) do
                                    if norm_for_search(v.text):find(needle, 1, true) then
                                        results[#results + 1] = {
                                            book = book, chapter = tonumber(cnum),
                                            verse = tonumber(v.verse),
                                            ref = string.format("%s %s:%s", bname, cnum, tostring(v.verse)),
                                        }
                                        if #results >= limit then break end
                                    end
                                end
                            end
                        end
                    end
                    if #results >= limit then break end
                end
            end
        end
        if #results >= limit then break end
    end

    if #results == 0 then
        UIManager:show(InfoMessage:new{ text = string.format(
            _("No cached verse in %s contains \"%s\"."), code, query) })
        return
    end

    local item_table = {}
    for _idx, r in ipairs(results) do
        item_table[#item_table + 1] = { text = r.ref, res = r }
    end
    self:closeMenu()
    self._menu = Menu:new{
        title = string.format(_("%d matches in %s (cached)"), #results, code),
        item_table = item_table,
        is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight(),
        onMenuSelect = function(_m, item)
            if item.res and item.res.book then
                self:closeMenu()
                self:openPassage(item.res.book, item.res.chapter, item.res.verse, item.res.verse)
            end
        end,
        close_callback = function() self._menu = nil; self:returnToDesk() end,
    }
    UIManager:show(self._menu)
end

-- ---------- translation toggle ----------------------------------------------

function Bible:translationMenu()
    local items = {}
    for _idx, t in ipairs(self:getTranslations()) do
        local via = (t.via == "json") and _("your repo") or _("bible-api.com")
        items[#items + 1] = {
            text = string.format("%s — %s (%s)", t.code, t.label, via),
            checked_func = function() return self:getTranslation() == t.code end,
            callback = function() self:setTranslation(t.code) end,
        }
    end
    return items
end

-- ---------- arbitrary-reference fetch (Lectio & reading plan) ---------------
-- These accept free-form references ("Luke 2:1-20"); they use bible-api.com so
-- any reference resolves. If the current translation is a json-only one, they
-- fall back to the World English Bible for the text.

function Bible:bibleApiCode()
    local rec = self:getTranslationRecord(self:getTranslation())
    if rec and rec.via == "bibleapi" and rec.api then return rec.api, rec.label end
    return "web", "World English Bible"
end

function Bible:fetchPassage(reference)
    reference = clean(reference)
    if reference == "" then return nil, _("No reference given.") end
    local ok_json, rj = pcall(require, "rapidjson")
    if not ok_json then return nil, _("JSON support unavailable.") end
    local api, label = self:bibleApiCode()
    local url = string.format("https://bible-api.com/%s?translation=%s", url_encode_ref(reference), api)
    local resp, err = http_do{ url = url }
    if not resp then return nil, string.format(_("Network error: %s"), tostring(err)) end
    local pok, parsed = pcall(rj.decode, resp)
    if not pok or type(parsed) ~= "table" then
        return nil, _("Could not read the response from the Bible source.")
    end
    if parsed.error then
        return nil, string.format(_("%s not found (%s)."), reference, tostring(parsed.error))
    end
    if not parsed.verses or #parsed.verses == 0 then
        return nil, string.format(_("No verses returned for \"%s\"."), reference)
    end
    local verses = {}
    for _idx, v in ipairs(parsed.verses) do
        verses[#verses + 1] = { verse = tonumber(v.verse) or v.verse, text = tostring(v.text or "") }
    end
    return {
        reference        = parsed.reference or reference,
        translation_name = parsed.translation_name or label,
        verses           = verses,
        text             = parsed.text or "",
    }
end

function Bible:showGenericPassage(passage)
    local text = string.format("%s  —  %s\n\n%s",
        passage.reference, passage.translation_name or "", render_paragraph(passage.verses))
    local s = self:settings()
    s:saveSetting("last_reference", passage.reference); s:flush()
    UIManager:show(TextViewer:new{ title = passage.reference, text = text,
        close_callback = function() self:returnToDesk() end })
end

-- ---------- AI (Anthropic / OpenAI-compatible, reused from The Daily) --------

-- Returns (text) on success, or (nil, reason) with a human-readable failure
-- reason so callers can tell the user WHY the AI didn't answer.
function Bible:aiComplete(ai, system, user)
    if not ai or not ai.endpoint or ai.endpoint == "" then
        return nil, _("no AI endpoint configured")
    end
    local ok, rj = pcall(require, "rapidjson")
    if not ok then return nil, _("JSON support unavailable") end
    local provider = ai.provider
    if not provider then
        provider = ai.endpoint:match("anthropic") and "anthropic" or "openai"
    end
    local body, headers
    if provider == "anthropic" then
        body = rj.encode({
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
    else
        body = rj.encode({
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
    local resp, code = http_do{ url = ai.endpoint, method = "POST", body = body, headers = headers }
    if not resp then
        -- socket/TLS-level failure (the Kindle's old TLS stack often can't reach
        -- api.anthropic.com directly — routing through a Cloudflare Worker fixes it)
        logger.warn("Bible: AI request failed:", code)
        return nil, string.format(_("network/TLS error: %s"), tostring(code))
    end
    local pok, parsed = pcall(rj.decode, resp)
    if not pok or not parsed then
        return nil, string.format(_("bad AI response (HTTP %s)"), tostring(code))
    end
    if provider == "anthropic" then
        -- Newer models (claude-haiku-5-5) emit a leading "thinking" block, so
        -- scan for the first block carrying a text field, not content[1] blindly.
        if type(parsed.content) == "table" then
            for _i = 1, #parsed.content do
                local part = parsed.content[_i]
                if type(part) == "table" and type(part.text) == "string" then
                    return part.text
                end
            end
        end
        if parsed.error then
            logger.warn("Bible: Anthropic error:", parsed.error.message)
            return nil, string.format(_("API error (%s): %s"),
                tostring(parsed.error.type or code), tostring(parsed.error.message or ""))
        end
        return nil, string.format(_("unexpected AI response (HTTP %s)"), tostring(code))
    else
        if parsed.choices and parsed.choices[1] and parsed.choices[1].message then
            return parsed.choices[1].message.content
        end
        if parsed.error then
            return nil, string.format(_("API error: %s"), tostring(parsed.error.message or code))
        end
        return nil, string.format(_("unexpected AI response (HTTP %s)"), tostring(code))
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

function Bible:promptReference(title, on_submit)
    local dialog
    dialog = InputDialog:new{
        title = title or _("Enter a passage"),
        input = self:settings():readSetting("last_reference") or "",
        input_hint = _("e.g. John 3:16 or Psalm 23"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog); self:returnToDesk() end },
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
            local passage, err = self:fetchPassage(ref)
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
            local guidance, aierr = self:aiComplete(ai, LECTIO_SYSTEM, user)
            Trapper:reset()

            local passage_text = render_paragraph(passage.verses)
            local text
            if guidance then
                text = string.format("%s  —  %s\n\n%s\n\n%s\n%s",
                    passage.reference, passage.translation_name, passage_text,
                    "──────────────  Lectio Divina  ──────────────",
                    clean(passage.reference), guidance)
            else
                text = string.format("%s  —  %s\n\n%s\n\n%s",
                    passage.reference, passage.translation_name, passage_text,
                    string.format(_("(AI guidance unavailable: %s.\nSit quietly with the passage above.)"),
                        aierr or _("unknown error")))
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
                {{ text = _("Cancel"), callback = function() UIManager:close(dialog); self:returnToDesk() end }},
            },
        }
        UIManager:show(dialog)
    else
        self:promptReference(_("Lectio Divina — passage"), function(ref)
            self:lectioForReference(ref)
        end)
    end
end

-- ---------- reading plan -----------------------------------------------------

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
            _("Created a starter config (translations + reading plan):\n%s\nEdit it over USB."), CONFIG) })
    end
    local today = os.date("%Y-%m-%d")
    local ref = cfg and cfg.plan and cfg.plan[today] or nil

    if not ref then
        UIManager:show(InfoMessage:new{ text = string.format(
            _("Nothing scheduled for today (%s).\n\nAdd an entry to your plan:\n%s"), today, CONFIG) })
        return
    end

    local read_mark = self:isRead(today) and _("  (read)") or ""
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
                        local passage, err = self:fetchPassage(ref)
                        Trapper:reset()
                        if not passage then
                            UIManager:show(InfoMessage:new{ text = err or _("Could not fetch passage.") })
                            return
                        end
                        self:showGenericPassage(passage)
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
                        text = string.format(_("Marked %s as read."), ref) })
                end
            end }},
            {{ text = _("Close"), callback = function() UIManager:close(dialog) end }},
        },
    }
    UIManager:show(dialog)
end

-- ---------- wiring -----------------------------------------------------------

function Bible:onDispatcherRegisterActions()
    Dispatcher:registerAction("bible_read",
        { category = "none", event = "BibleRead", title = _("Bible: read (browse)"), general = true })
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
            { text = _("Read (browse)"), callback = function() self:bookBrowser() end },
            { text = _("Search"), callback = function() self:search() end },
            {
                text_func = function() return _("Translation: ") .. self:getTranslation() end,
                sub_item_table_func = function() return self:translationMenu() end,
            },
            { text = _("Lectio Divina"), callback = function() self:lectioDivina() end },
            { text = _("Reading plan"), callback = function() self:readingPlan() end },
            { text = _("Where are my files?"), keep_menu_open = true, callback = function()
                UIManager:show(InfoMessage:new{ text = string.format(
                    _("Settings & read log:\n%s\n\nTranslations + plan (edit over USB):\n%s\n\nCached chapters:\n%s\n\nAI key is read from The Daily's config:\n%s"),
                    SETTINGS_FILE, CONFIG, CACHE_DIR, THEDAILY_CONFIG) })
            end },
        },
    }
end

function Bible:onBibleRead() self:bookBrowser(); return true end
function Bible:onBibleLectio() self:lectioDivina(); return true end
function Bible:onBiblePlan() self:readingPlan(); return true end

return Bible
