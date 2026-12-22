--[[--
Crossword — an interactive .ipuz crossword player for e-ink Kindles.

Parses .ipuz (JSON) puzzles: dimensions, solution/blocks, and Across/Down clues.
Loads any *.ipuz from /mnt/us/documents/Crosswords and ships a built-in 5x5
sample so it is playable with zero files.

Interaction (finger touch only):
  - Tap an open cell to select it. Tapping the selected cell toggles the
    Across/Down direction. Selecting a cell opens the on-screen keyboard
    (a one-letter InputDialog) and, on OK, stores the letter and advances to
    the next cell of the current word so you can type a run of letters.
  - Buttons: direction toggle, Check (thick border on wrong cells),
    Reveal (fill the selected cell), Clear, and More (pick puzzle / save / help).

Progress is saved per puzzle to /mnt/us/apps/crossword/progress/<id>.json.

.puz (binary) import is a TODO — see the notes at the bottom of this file.
--]]--

local Button          = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Dispatcher      = require("dispatcher")
local Font            = require("ui/font")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local InfoMessage     = require("ui/widget/infomessage")
local InputContainer  = require("ui/widget/container/inputcontainer")
local InputDialog     = require("ui/widget/inputdialog")
local LeftContainer   = require("ui/widget/container/leftcontainer")
local Menu            = require("ui/widget/menu")
local OverlapGroup    = require("ui/widget/overlapgroup")
local TextBoxWidget   = require("ui/widget/textboxwidget")
local TextWidget      = require("ui/widget/textwidget")
local UIManager       = require("ui/uimanager")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Blitbuffer      = require("ffi/blitbuffer")
local Screen          = require("device").screen
local lfs             = require("libs/libkoreader-lfs")
local logger          = require("logger")
local _               = require("gettext")

local CROSS_DIR    = "/mnt/us/documents/Crosswords"
local APP_DIR      = "/mnt/us/apps/crossword"
local PROGRESS_DIR = APP_DIR .. "/progress"

-- ============================================================================
-- fs helpers
-- ============================================================================

local function mkdir_p(path)
    local cur = ""
    for part in path:gmatch("[^/]+") do cur = cur .. "/" .. part; lfs.mkdir(cur) end
end
local function read_file(p) local f=io.open(p,"r"); if not f then return nil end local s=f:read("*a"); f:close(); return s end
local function write_file(p,d) local f=io.open(p,"w"); if not f then return false end f:write(d); f:close(); return true end

-- ============================================================================
-- puzzle model (pure helpers — no UI dependencies)
--
-- A normalized puzzle is:
--   { title, width, height,
--     block = { [r][c] = true },           -- black squares
--     solution = { [r][c] = "A" } or nil,  -- upper-case letters (nil if unknown)
--     across = { [number] = "clue text" },
--     down   = { [number] = "clue text" } }
-- Cell numbers are computed from the block layout (standard crossword rules).
-- ============================================================================

local Puzzle = {}

function Puzzle.is_block(p, r, c)
    if r < 1 or c < 1 or r > p.height or c > p.width then return true end
    return p.block[r] and p.block[r][c] == true
end

-- Standard numbering: a cell is numbered if it starts an Across and/or a Down
-- word (length >= 2). Returns number[r][c] plus starts_across/starts_down maps.
function Puzzle.numbering(p)
    local number, sa, sd = {}, {}, {}
    for r = 1, p.height do number[r], sa[r], sd[r] = {}, {}, {} end
    local n = 0
    for r = 1, p.height do
        for c = 1, p.width do
            if not Puzzle.is_block(p, r, c) then
                local left_edge = Puzzle.is_block(p, r, c - 1)
                local right_ok  = not Puzzle.is_block(p, r, c + 1)
                local top_edge  = Puzzle.is_block(p, r - 1, c)
                local down_ok   = not Puzzle.is_block(p, r + 1, c)
                local across = left_edge and right_ok
                local down   = top_edge and down_ok
                if across or down then
                    n = n + 1
                    number[r][c] = n
                    sa[r][c] = across or nil
                    sd[r][c] = down or nil
                end
            end
        end
    end
    p._number, p._starts_across, p._starts_down = number, sa, sd
    return number
end

-- The list of cells for the word through (r,c) in `dir` ("across"/"down"),
-- plus the clue number of its starting cell. Returns cells, start_number.
function Puzzle.word(p, r, c, dir)
    if Puzzle.is_block(p, r, c) then return {}, nil end
    if not p._number then Puzzle.numbering(p) end
    local dr, dc = 0, 1
    if dir == "down" then dr, dc = 1, 0 end
    -- walk back to the start
    local sr, sc = r, c
    while not Puzzle.is_block(p, sr - dr, sc - dc) do sr, sc = sr - dr, sc - dc end
    local cells = {}
    local cr, cc = sr, sc
    while not Puzzle.is_block(p, cr, cc) do
        cells[#cells + 1] = { r = cr, c = cc }
        cr, cc = cr + dr, cc + dc
    end
    return cells, (p._number[sr] and p._number[sr][sc])
end

-- Does (r,c) have a word in this direction (length >= 2)?
function Puzzle.has_word(p, r, c, dir)
    local cells = Puzzle.word(p, r, c, dir)
    return #cells >= 2
end

-- Stable-ish id for progress files.
function Puzzle.id(p)
    local slug = tostring(p.title or "puzzle"):gsub("%s+", "_"):gsub("[^%w_%-]", "")
    if slug == "" then slug = "puzzle" end
    return string.format("%s_%dx%d", slug, p.width, p.height)
end

-- ----------------------------------------------------------------------------
-- .ipuz normalization (best-effort; handles the common field shapes)
-- ----------------------------------------------------------------------------

local function ipuz_cell_is_block(v, block_char)
    if type(v) == "string" then return v == block_char end
    if type(v) == "table" then
        -- {cell="#"} or {value="#"} style
        if v.cell == block_char or v.value == block_char then return true end
    end
    return false
end

local function ipuz_letter(v)
    if type(v) == "string" then
        if v == "" then return nil end
        return v:sub(1, 1):upper()
    elseif type(v) == "table" then
        local s = v.value or v.cell
        if type(s) == "string" and s ~= "" then return s:sub(1, 1):upper() end
    end
    return nil
end

local function ipuz_clue_entry(entry)
    -- Returns number, text. Handles [num, "text"] arrays and {number=, clue=} objects.
    if type(entry) ~= "table" then return nil, nil end
    local num, text
    if entry[1] ~= nil and entry[2] ~= nil then
        num = tonumber(entry[1])
        text = entry[2]
    else
        num = tonumber(entry.number or entry.num)
        text = entry.clue or entry.text
    end
    if type(text) == "table" then                 -- clue split across fragments
        local parts = {}
        for _, t in ipairs(text) do parts[#parts + 1] = tostring(t) end
        text = table.concat(parts, " ")
    end
    if text ~= nil then text = tostring(text) end
    return num, text
end

local function ipuz_clue_group(clues, ...)
    -- clue group keys vary in case; try several.
    for _, k in ipairs({ ... }) do
        if clues[k] then return clues[k] end
    end
    return nil
end

-- Normalize a decoded ipuz table. Returns puzzle or nil, err.
function Puzzle.from_ipuz(ipuz)
    if type(ipuz) ~= "table" then return nil, "not a table" end
    local dim = ipuz.dimensions
    if type(dim) ~= "table" then return nil, "missing dimensions" end
    local w, h = tonumber(dim.width), tonumber(dim.height)
    if not w or not h or w < 1 or h < 1 then return nil, "bad dimensions" end

    local block_char = ipuz.block or "#"
    local grid   = ipuz.puzzle
    local sol    = ipuz.solution
    if type(grid) ~= "table" and type(sol) ~= "table" then
        return nil, "no puzzle/solution grid"
    end

    local p = { title = ipuz.title or "Crossword", width = w, height = h,
                block = {}, solution = {}, across = {}, down = {} }
    local have_solution = false
    for r = 1, h do
        p.block[r], p.solution[r] = {}, {}
        local grow = grid and grid[r]
        local srow = sol and sol[r]
        for c = 1, w do
            local gv = grow and grow[c]
            local sv = srow and srow[c]
            local is_block = ipuz_cell_is_block(gv, block_char)
                          or ipuz_cell_is_block(sv, block_char)
            if is_block then
                p.block[r][c] = true
            else
                local letter = ipuz_letter(sv)
                if letter then
                    p.solution[r][c] = letter
                    have_solution = true
                end
            end
        end
    end
    if not have_solution then p.solution = nil end

    local clues = ipuz.clues or {}
    local across = ipuz_clue_group(clues, "Across", "across", "ACROSS")
    local down   = ipuz_clue_group(clues, "Down", "down", "DOWN")
    if type(across) == "table" then
        for _, e in ipairs(across) do
            local num, text = ipuz_clue_entry(e)
            if num and text then p.across[num] = text end
        end
    end
    if type(down) == "table" then
        for _, e in ipairs(down) do
            local num, text = ipuz_clue_entry(e)
            if num and text then p.down[num] = text end
        end
    end
    Puzzle.numbering(p)
    return p
end

-- ============================================================================
-- built-in sample (a symmetric 5x5 double word square — valid both ways)
-- ============================================================================

local function sample_puzzle()
    local rows = { "HEART", "EMBER", "ABUSE", "RESIN", "TREND" }
    local p = { title = "Mini Starter", width = 5, height = 5,
                block = {}, solution = {}, across = {}, down = {} }
    for r = 1, 5 do
        p.block[r], p.solution[r] = {}, {}
        for c = 1, 5 do p.solution[r][c] = rows[r]:sub(c, c) end
    end
    -- numbers (computed): Across 1,6,7,8,9 ; Down 1,2,3,4,5
    p.across = {
        [1] = "Organ that pumps blood",
        [6] = "Glowing remnant of a fire",
        [7] = "Mistreat",
        [8] = "Sticky secretion from pine trees",
        [9] = "General direction of change",
    }
    p.down = {
        [1] = "Symbol of love",
        [2] = "Dying fire's glowing coal",
        [3] = "Improper use",
        [4] = "What a violinist rubs on the bow",
        [5] = "A fashion wave",
    }
    Puzzle.numbering(p)
    return p
end

-- ============================================================================
-- GridWidget — paints the grid and maps taps to (row, col)
-- ============================================================================

local GridWidget = InputContainer:extend{}

function GridWidget:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.grid_w, h = self.grid_h }
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
    }
    self[1] = self:_build()
end

function GridWidget:_cell(r, c)
    local p    = self.puzzle
    local cell = self.cell

    if Puzzle.is_block(p, r, c) then
        return FrameContainer:new{
            width = cell, height = cell,
            bordersize = Screen:scaleBySize(1), margin = 0, padding = 0,
            color = Blitbuffer.COLOR_BLACK,
            background = Blitbuffer.COLOR_BLACK,
            CenterContainer:new{
                dimen = Geom:new{ w = cell, h = cell },
                VerticalSpan:new{ width = 0 },
            },
        }
    end

    -- background: selected cell is shaded, rest white
    local selected = (self.sel_r == r and self.sel_c == c)
    local bg = selected and Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_WHITE
    -- wrong cells (after Check) get a thick border
    local border = (self.wrong[r] and self.wrong[r][c])
        and Screen:scaleBySize(3) or Screen:scaleBySize(1)

    local letter = (self.state[r] and self.state[r][c]) or ""
    local letter_face = Font:getFace("cfont", math.max(14, math.floor(cell * 0.42)))
    local inner = cell - 2 * border

    local letter_w = CenterContainer:new{
        dimen = Geom:new{ w = inner, h = inner },
        TextWidget:new{ text = letter, face = letter_face,
                        fgcolor = Blitbuffer.COLOR_BLACK },
    }

    local overlay = { dimen = Geom:new{ w = inner, h = inner }, letter_w }
    local num = self._number[r] and self._number[r][c]
    if num then
        local num_face = Font:getFace("cfont", math.max(10, math.floor(cell * 0.20)))
        overlay[#overlay + 1] = FrameContainer:new{
            bordersize = 0, margin = 0,
            padding = Screen:scaleBySize(2),
            background = Blitbuffer.COLOR_WHITE,
            TextWidget:new{ text = tostring(num), face = num_face,
                            fgcolor = Blitbuffer.COLOR_BLACK },
        }
    end

    return FrameContainer:new{
        width = cell, height = cell,
        bordersize = border, margin = 0, padding = 0,
        color = Blitbuffer.COLOR_BLACK, background = bg,
        OverlapGroup:new(overlay),
    }
end

function GridWidget:_build()
    local p = self.puzzle
    self._number = p._number or Puzzle.numbering(p)
    local col_group = VerticalGroup:new{}
    for r = 1, p.height do
        local row_group = HorizontalGroup:new{}
        for c = 1, p.width do
            table.insert(row_group, self:_cell(r, c))
        end
        table.insert(col_group, row_group)
    end
    return FrameContainer:new{
        width = self.grid_w, height = self.grid_h,
        bordersize = 0, margin = 0, padding = 0,
        background = Blitbuffer.COLOR_WHITE,
        col_group,
    }
end

function GridWidget:rebuild()
    self[1] = self:_build()
end

function GridWidget:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    InputContainer.paintTo(self, bb, x, y)
end

function GridWidget:onTap(_, ges)
    local lx = ges.pos.x - self.dimen.x
    local ly = ges.pos.y - self.dimen.y
    if lx < 0 or ly < 0 or lx >= self.grid_w or ly >= self.grid_h then return false end
    local c = math.floor(lx / self.cell) + 1
    local r = math.floor(ly / self.cell) + 1
    if r < 1 or r > self.puzzle.height or c < 1 or c > self.puzzle.width then return false end
    if self.on_cell_tap then self.on_cell_tap(r, c) end
    return true
end

-- ============================================================================
-- CrosswordView — full-screen player
-- ============================================================================

local CrosswordView = InputContainer:extend{
    puzzle = nil,          -- normalized puzzle
    sel_r = nil, sel_c = nil,
    dir = "across",
}

function CrosswordView:init()
    self.covers_fullscreen = true
    self.state = {}        -- user letters
    self.wrong = {}        -- wrong-cell marks (after Check)
    for r = 1, self.puzzle.height do self.state[r] = {} end
    Puzzle.numbering(self.puzzle)
    self:loadProgress()

    self.screen_w = Screen:getWidth()
    self.screen_h = Screen:getHeight()
    self.pad      = Screen:scaleBySize(8)
    self.title_h  = Screen:scaleBySize(44)
    self.clue_h   = Screen:scaleBySize(74)
    self.btn_h    = Screen:scaleBySize(68)
    self.gap      = Screen:scaleBySize(6)

    local avail_w = self.screen_w - 2 * self.pad
    local avail_h = self.screen_h - self.title_h - self.clue_h - self.btn_h
                    - 2 * self.pad - 3 * self.gap
    self.cell = math.floor(math.min(avail_w / self.puzzle.width,
                                    avail_h / self.puzzle.height))
    if self.cell < 1 then self.cell = 1 end
    self.grid_w = self.cell * self.puzzle.width
    self.grid_h = self.cell * self.puzzle.height

    -- pick a sensible initial selection: first numbered open cell
    if not self.sel_r then self:selectFirst() end

    self.grid = GridWidget:new{
        puzzle  = self.puzzle,
        state   = self.state,
        wrong   = self.wrong,
        cell    = self.cell,
        grid_w  = self.grid_w,
        grid_h  = self.grid_h,
        sel_r   = self.sel_r, sel_c = self.sel_c,
        on_cell_tap = function(r, c) self:onCellTap(r, c) end,
    }

    self[1] = self:_build()
end

function CrosswordView:selectFirst()
    local p = self.puzzle
    for r = 1, p.height do
        for c = 1, p.width do
            if not Puzzle.is_block(p, r, c) then
                self.sel_r, self.sel_c = r, c
                self.dir = Puzzle.has_word(p, r, c, "across") and "across" or "down"
                return
            end
        end
    end
end

-- The clue string for the current selection + direction.
function CrosswordView:currentClue()
    local p = self.puzzle
    if not self.sel_r then return "" end
    local dir = self.dir
    if not Puzzle.has_word(p, self.sel_r, self.sel_c, dir) then
        dir = (dir == "across") and "down" or "across"
    end
    local _cells, num = Puzzle.word(p, self.sel_r, self.sel_c, dir)
    local tbl = (dir == "across") and p.across or p.down
    local label = (dir == "across") and _("Across") or _("Down")
    local text = num and tbl[num]
    if not num then return _("(no clue)") end
    return string.format("%d %s: %s", num, label, text or _("(clue missing)"))
end

function CrosswordView:_titleBar()
    local p = self.puzzle
    local done, total = 0, 0
    for r = 1, p.height do
        for c = 1, p.width do
            if not Puzzle.is_block(p, r, c) then
                total = total + 1
                if self.state[r] and self.state[r][c] and self.state[r][c] ~= "" then
                    done = done + 1
                end
            end
        end
    end
    local txt = string.format("%s  ·  %d/%d", p.title or _("Crossword"), done, total)
    return LeftContainer:new{
        dimen = Geom:new{ w = self.screen_w - 2 * self.pad, h = self.title_h },
        TextWidget:new{
            text = txt,
            face = Font:getFace("cfont", 20),
            max_width = self.screen_w - 2 * self.pad,
        },
    }
end

function CrosswordView:_clueBar()
    return FrameContainer:new{
        width = self.screen_w - 2 * self.pad, height = self.clue_h,
        bordersize = Screen:scaleBySize(1), margin = 0,
        padding = Screen:scaleBySize(6),
        background = Blitbuffer.COLOR_WHITE,
        TextBoxWidget:new{
            text = self:currentClue(),
            face = Font:getFace("cfont", 18),
            width = self.screen_w - 2 * self.pad - Screen:scaleBySize(16),
        },
    }
end

function CrosswordView:_buttonRow()
    local n = 5
    local spacing = Screen:scaleBySize(6)
    local bw = math.floor((self.screen_w - 2 * self.pad - (n - 1) * spacing) / n)
    local dir_label = (self.dir == "across") and _("Across") or _("Down")

    local defs = {
        { text = dir_label,     cb = function() self:toggleDir() end },
        { text = _("Check"),    cb = function() self:check() end },
        { text = _("Reveal"),   cb = function() self:reveal() end },
        { text = _("Clear"),    cb = function() self:confirmClear() end },
        { text = _("More ≡"),   cb = function() self:moreMenu() end },
    }
    local row = HorizontalGroup:new{}
    for i, d in ipairs(defs) do
        if i > 1 then table.insert(row, HorizontalSpan:new{ width = spacing }) end
        table.insert(row, Button:new{
            text = d.text, width = bw, height = self.btn_h,
            bordersize = Screen:scaleBySize(1),
            callback = d.cb,
        })
    end
    return row
end

function CrosswordView:_build()
    local body = VerticalGroup:new{
        align = "left",
        self:_titleBar(),
        VerticalSpan:new{ width = self.gap },
        self:_clueBar(),
        VerticalSpan:new{ width = self.gap },
        CenterContainer:new{
            dimen = Geom:new{ w = self.screen_w - 2 * self.pad, h = self.grid_h },
            self.grid,
        },
        VerticalSpan:new{ width = self.gap },
        self:_buttonRow(),
    }
    return FrameContainer:new{
        width = self.screen_w, height = self.screen_h,
        bordersize = 0, margin = 0, padding = self.pad,
        background = Blitbuffer.COLOR_WHITE,
        body,
    }
end

-- Rebuild everything and repaint (only happens on taps — no animation).
function CrosswordView:refresh()
    self.grid.sel_r, self.grid.sel_c = self.sel_r, self.sel_c
    self.grid:rebuild()
    self[1] = self:_build()
    UIManager:setDirty(self, "ui")
end

-- ----------------------------------------------------------------------------
-- interaction
-- ----------------------------------------------------------------------------

function CrosswordView:onCellTap(r, c)
    local p = self.puzzle
    if Puzzle.is_block(p, r, c) then return end
    if self.sel_r == r and self.sel_c == c then
        self:toggleDir()
        return
    end
    self.sel_r, self.sel_c = r, c
    if not Puzzle.has_word(p, r, c, self.dir) then
        self.dir = (self.dir == "across") and "down" or "across"
    end
    self:refresh()
    self:promptLetter()
end

function CrosswordView:toggleDir()
    local p = self.puzzle
    local other = (self.dir == "across") and "down" or "across"
    if self.sel_r and Puzzle.has_word(p, self.sel_r, self.sel_c, other) then
        self.dir = other
    end
    self:refresh()
end

-- Advance the selection to the next open cell in the current word.
function CrosswordView:advance()
    local p = self.puzzle
    local cells = Puzzle.word(p, self.sel_r, self.sel_c, self.dir)
    for i, cell in ipairs(cells) do
        if cell.r == self.sel_r and cell.c == self.sel_c then
            local nxt = cells[i + 1]
            if nxt then self.sel_r, self.sel_c = nxt.r, nxt.c; return true end
            return false
        end
    end
    return false
end

-- One-letter input dialog that stores the letter, advances, and re-opens for
-- the next cell so a word can be typed in a run. Cancel stops the run.
function CrosswordView:promptLetter()
    if not self.sel_r then return end
    local r, c = self.sel_r, self.sel_c
    local current = (self.state[r] and self.state[r][c]) or ""
    local dialog
    dialog = InputDialog:new{
        title = self:currentClue(),
        input = current,
        input_hint = _("one letter"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function()
                UIManager:close(dialog)
            end },
            { text = _("Erase"), callback = function()
                UIManager:close(dialog)
                self:setLetter(r, c, "")
                self:advance()
                self:refresh()
                self:promptLetter()
            end },
            { text = _("OK"), is_enter_default = true, callback = function()
                local txt = dialog:getInputText() or ""
                UIManager:close(dialog)
                local letter = txt:gsub("%s", ""):sub(1, 1):upper()
                self:setLetter(r, c, letter)
                local moved = self:advance()
                self:refresh()
                if moved and letter ~= "" then self:promptLetter() end
            end },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then pcall(function() dialog:onShowKeyboard() end) end
end

function CrosswordView:setLetter(r, c, letter)
    if Puzzle.is_block(self.puzzle, r, c) then return end
    self.state[r] = self.state[r] or {}
    self.state[r][c] = letter
    -- editing clears the wrong-mark on this cell
    if self.wrong[r] then self.wrong[r][c] = nil end
    self:saveProgress()
end

function CrosswordView:check()
    local p = self.puzzle
    if not p.solution then
        UIManager:show(InfoMessage:new{ text = _("This puzzle has no solution to check against.") })
        return
    end
    self.wrong = {}
    local wrong_n, filled, correct = 0, 0, 0
    for r = 1, p.height do
        for c = 1, p.width do
            if not Puzzle.is_block(p, r, c) then
                local u = self.state[r] and self.state[r][c]
                local sol = p.solution[r] and p.solution[r][c]
                if u and u ~= "" then
                    filled = filled + 1
                    if sol and u ~= sol then
                        self.wrong[r] = self.wrong[r] or {}
                        self.wrong[r][c] = true
                        wrong_n = wrong_n + 1
                    elseif sol and u == sol then
                        correct = correct + 1
                    end
                end
            end
        end
    end
    self.grid.wrong = self.wrong
    self:refresh()
    local msg
    if filled == 0 then
        msg = _("Nothing filled in yet.")
    elseif wrong_n == 0 then
        msg = _("No mistakes so far — keep going!")
    else
        msg = string.format(_("%d cell(s) look wrong (thick border)."), wrong_n)
    end
    UIManager:show(InfoMessage:new{ timeout = 3, text = msg })
end

function CrosswordView:reveal()
    local p = self.puzzle
    if not self.sel_r then return end
    if not p.solution then
        UIManager:show(InfoMessage:new{ text = _("No solution available to reveal.") })
        return
    end
    local sol = p.solution[self.sel_r] and p.solution[self.sel_r][self.sel_c]
    if sol then
        self:setLetter(self.sel_r, self.sel_c, sol)
        self:advance()
        self:refresh()
    end
end

function CrosswordView:confirmClear()
    local ButtonDialog = require("ui/widget/buttondialog")
    local bd
    bd = ButtonDialog:new{
        title = _("Clear all your letters?"),
        title_align = "center",
        buttons = {{
            { text = _("Cancel"), callback = function() UIManager:close(bd) end },
            { text = _("Clear"), callback = function()
                UIManager:close(bd); self:clearAll()
            end },
        }},
    }
    UIManager:show(bd)
end

function CrosswordView:clearAll()
    for r = 1, self.puzzle.height do self.state[r] = {} end
    self.wrong = {}
    self.grid.wrong = self.wrong
    self:saveProgress()
    self:refresh()
end

function CrosswordView:moreMenu()
    local ButtonDialog = require("ui/widget/buttondialog")
    local bd
    bd = ButtonDialog:new{
        title = self.puzzle.title or _("Crossword"),
        title_align = "center",
        buttons = {
            {{ text = _("Pick another puzzle"), callback = function()
                UIManager:close(bd)
                if self.on_pick then self.on_pick() end
            end }},
            {{ text = _("Save progress now"), callback = function()
                UIManager:close(bd); self:saveProgress()
                UIManager:show(InfoMessage:new{ timeout = 2, text = _("Progress saved.") })
            end }},
            {{ text = _("How to play"), callback = function()
                UIManager:close(bd)
                UIManager:show(InfoMessage:new{ text = _(
                    "Tap a cell to select it and type with the keyboard.\n"
                 .. "Tap the selected cell again to switch Across/Down.\n"
                 .. "Check marks wrong cells with a thick border.\n"
                 .. "Reveal fills the selected cell from the solution.\n"
                 .. "Progress saves automatically.") })
            end }},
            {{ text = _("Close crossword"), callback = function()
                UIManager:close(bd); self:onClose()
            end }},
        },
    }
    UIManager:show(bd)
end

-- ----------------------------------------------------------------------------
-- progress persistence
-- ----------------------------------------------------------------------------

function CrosswordView:progressPath()
    return PROGRESS_DIR .. "/" .. Puzzle.id(self.puzzle) .. ".json"
end

function CrosswordView:saveProgress()
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok then return end
    local p = self.puzzle
    local grid = {}
    for r = 1, p.height do
        grid[r] = {}
        for c = 1, p.width do
            grid[r][c] = (self.state[r] and self.state[r][c]) or ""
        end
    end
    mkdir_p(PROGRESS_DIR)
    local enc = rapidjson.encode({ title = p.title, w = p.width, h = p.height, grid = grid })
    if enc then write_file(self:progressPath(), enc) end
end

function CrosswordView:loadProgress()
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok then return end
    local data = read_file(self:progressPath())
    if not data then return end
    local pok, parsed = pcall(rapidjson.decode, data)
    if not pok or type(parsed) ~= "table" or type(parsed.grid) ~= "table" then return end
    if parsed.w ~= self.puzzle.width or parsed.h ~= self.puzzle.height then return end
    for r = 1, self.puzzle.height do
        self.state[r] = {}
        local row = parsed.grid[r]
        if type(row) == "table" then
            for c = 1, self.puzzle.width do
                local v = row[c]
                if type(v) == "string" and v ~= "" then self.state[r][c] = v:upper() end
            end
        end
    end
end

function CrosswordView:onClose()
    self:saveProgress()
    UIManager:close(self)
    return true
end

-- hardware back / menu keys close the view too (if any are present)
function CrosswordView:onCloseWidget()
    self:saveProgress()
end

-- ============================================================================
-- plugin wiring
-- ============================================================================

local Crossword = WidgetContainer:extend{ name = "crossword", is_doc_only = false }

function Crossword:onDispatcherRegisterActions()
    Dispatcher:registerAction("crossword_open",
        { category = "none", event = "ShowCrossword",
          title = _("Crossword: open"), general = true })
end

function Crossword:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function Crossword:addToMainMenu(menu_items)
    menu_items.crossword = {
        text = _("Crossword"),
        sorting_hint = "tools",
        callback = function() self:openPicker() end,
    }
end

function Crossword:onShowCrossword() self:openPicker(); return true end

-- list available puzzles: built-in sample + *.ipuz in CROSS_DIR
function Crossword:listPuzzles()
    local items = { { label = _("▶  Built-in sample (5×5)"), sample = true } }
    if lfs.attributes(CROSS_DIR, "mode") == "directory" then
        local files = {}
        for f in lfs.dir(CROSS_DIR) do
            if f:match("%.ipuz$") then files[#files + 1] = f end
        end
        table.sort(files)
        for _, f in ipairs(files) do
            items[#items + 1] = { label = "📄  " .. f, path = CROSS_DIR .. "/" .. f }
        end
    end
    return items
end

function Crossword:openPicker()
    mkdir_p(CROSS_DIR)
    mkdir_p(PROGRESS_DIR)
    local entries = self:listPuzzles()
    local item_table = {}
    for _, e in ipairs(entries) do
        item_table[#item_table + 1] = {
            text = e.label,
            callback = function()
                UIManager:close(self._picker)
                if e.sample then
                    self:play(sample_puzzle())
                else
                    self:playFile(e.path)
                end
            end,
        }
    end
    self._picker = Menu:new{
        title = _("Crossword — choose a puzzle"),
        item_table = item_table,
        is_borderless = true, is_popout = false,
        width = Screen:getWidth(), height = Screen:getHeight(),
        onMenuSelect = function(_m, item) if item.callback then item.callback() end end,
        close_callback = function() if self._picker then UIManager:close(self._picker) end end,
    }
    UIManager:show(self._picker)
end

function Crossword:playFile(path)
    local data = read_file(path)
    if not data then
        UIManager:show(InfoMessage:new{ text = string.format(_("Could not read:\n%s"), path) })
        return
    end
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok then
        UIManager:show(InfoMessage:new{ text = _("rapidjson is unavailable — cannot parse .ipuz.") })
        return
    end
    local pok, decoded = pcall(rapidjson.decode, data)
    if not pok or type(decoded) ~= "table" then
        UIManager:show(InfoMessage:new{ text = string.format(_("Not valid JSON:\n%s"), path) })
        return
    end
    local puzzle, err = Puzzle.from_ipuz(decoded)
    if not puzzle then
        UIManager:show(InfoMessage:new{ text = string.format(
            _("Could not load .ipuz (%s):\n%s"), err or "?", path) })
        return
    end
    self:play(puzzle)
end

function Crossword:play(puzzle)
    local view
    view = CrosswordView:new{
        puzzle = puzzle,
        on_pick = function()
            UIManager:close(view)
            UIManager:nextTick(function() self:openPicker() end)
        end,
    }
    UIManager:show(view)
end

return Crossword

--[[
TODOs / notes:
  * .puz (binary) import: the Across Lite .puz format is a packed binary blob
    (header + solution + state + strings). It is parseable in pure Lua with
    string.byte/struct-style unpacking, but it is fiddly (checksums, extension
    sections, rebus) and was descoped for this MVP. Add a puz_to_puzzle(data)
    that returns the same normalized table Puzzle.from_ipuz produces.
  * "Daily fetch": no network feature here. Could add a menu action that
    downloads a daily .ipuz (reusing The Daily's http_do + runWhenOnline) into
    CROSS_DIR, then opens it.
  * AI clue help: an optional "Explain this clue" using the Anthropic config at
    /mnt/us/apps/thedaily/config.lua (never hardcode a key) could be added.
  * Numbering for imported .ipuz is computed locally from the block layout
    rather than trusting ipuz-provided numbers; standard puzzles agree, but an
    unusual numbering scheme could mismatch clue keys.
]]
