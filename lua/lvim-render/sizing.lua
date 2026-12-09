-- lvim-render.sizing: element sizes through the kitty TEXT SIZING protocol (OSC 66).
--
-- Neovim has no way to draw text bigger than its grid, so the plugin does it beside Neovim:
--   1. the walk (render.lua) decides WHICH elements are scaled and, for each, reserves the rows under
--      it (persistent `virt_lines`) and blanks the source text (an overlay of spaces); it hands over an
--      ITEM {row, text, size, group} on the op;
--   2. after Neovim has painted, `flush` writes `ESC ] 66 ; s=N ; text ST` at the element's screen
--      position (through the UI, DECSC/DECRC around it so Neovim's own cursor is untouched). Neovim
--      diffs its own grid, so cells it does not repaint keep the sized text; the ones it does are
--      written again on the next flush;
--   3. an item that was drawn and is not any more (or moved) cannot be erased by Neovim, which thinks
--      those cells are blank already: one `:mode` repaints the screen from scratch (`:redraw!` does not: the terminal grid keeps what it already shows).
--
-- Only in a terminal that has the protocol (kitty >= 0.40; not through tmux or zellij, which do not pass
-- OSC 66) — `setup({ sizing = { force = true } })` overrides the guess. Everywhere else the plain band
-- and icon decoration stays, nothing else changes.
--
---@module "lvim-render.sizing"

local config = require("lvim-render.config")

local api = vim.api
local fn = vim.fn

local M = {}

---@class LvimRenderSizeItem
---@field row integer     0-based buffer row
---@field text string     what is drawn (the title, markup stripped)
---@field s integer       the block size, 1..7 (s × s cells per character)
---@field n integer|nil   fraction numerator (with d): the glyph is n/d of the block
---@field d integer|nil
---@field group string    the highlight group whose colours the text takes
---@field col integer|nil   the byte column the title starts at in the source line, when the line is laid out so that
---   every source character takes the cells of its glyph (the cursor and selections then land on the glyphs)

---@type table<integer, LvimRenderSizeItem[]>  window → the items its last walk produced
local items = {}
---@type table<integer, table<string, true>>  window → the keys drawn on screen now
local drawn = {}
---@type boolean|nil
local capable
local pending = false
local repainting = false
---@type boolean  the reserved rows were written or removed since the last flush: the screen under them is not trustworthy
local relayout = false

--- Does this terminal draw OSC 66? kitty (>= 0.40, which every current build is) outside a
--- multiplexer; `sizing.force` skips the guess.
---@return boolean
function M.capable()
    -- `force`, or LVIM_TEXT_SIZING=1 in the environment: a multiplexer that forwards OSC 66 (a zellij build
    -- with it) announces itself this way, from the wrapper that starts it, for every pane
    if (config.sizing or {}).force or vim.env.LVIM_TEXT_SIZING == "1" then
        return true
    end
    if capable == nil then
        local kitty = vim.env.KITTY_WINDOW_ID ~= nil or (vim.env.TERM or ""):find("kitty", 1, true) ~= nil
        local muxed = vim.env.TMUX ~= nil or vim.env.ZELLIJ ~= nil or vim.env.STY ~= nil
        capable = kitty and not muxed and #api.nvim_list_uis() > 0
    end
    return capable
end

--- Is sizing on for the current state: the terminal can, the user wants it, and the mode is not one
--- of the editing ones (INSERT and REPLACE show plain text).
---@return boolean
function M.active()
    local conf = config.sizing
    if type(conf) ~= "table" or not conf.enabled or not M.capable() then
        return false
    end
    return not api.nvim_get_mode().mode:find("^[iRt]")
end

--- A size spec as the block it names: a number (`3`), or `{ s = 2, n = 3, d = 4 }`. nil = not sized.
---@param spec any
---@return integer? s, integer? n, integer? d
function M.parse(spec)
    local s, n, d
    if type(spec) == "number" then
        s = spec
    elseif type(spec) == "table" then
        s, n, d = spec.s or spec[1], spec.n, spec.d
    end
    if type(s) ~= "number" or s ~= math.floor(s) or s < 1 or s > 7 then
        return nil
    end
    if n ~= nil or d ~= nil then
        if type(n) ~= "number" or type(d) ~= "number" or n < 0 or d < 1 or d > 15 or n > 15 or n >= d then
            return nil
        end
    end
    if s == 1 and n == nil then
        return nil -- the plain size is no element at all
    end
    return s, n, d
end

--- The size configured for `element` of `format` (`h1` … or a user's own name), or nil.
---@param format string
---@param element string
---@return integer? s, integer? n, integer? d
function M.size_of(format, element)
    local conf = config.sizing
    if type(conf) ~= "table" then
        return nil
    end
    local per = type(conf[format]) == "table" and conf[format] or {}
    local spec = per[element]
    if spec == nil and type(conf.all) == "table" then
        spec = conf.all[element]
    end
    if type(spec) == "table" and spec.size ~= nil then
        spec = spec.size -- a user element's own table: { node = .., size = .. }
    end
    return M.parse(spec)
end

--- The colours of a group as a terminal SGR sequence (reset first, so nothing is inherited).
---@param group string
---@param band boolean|nil
---@param over { fg: integer|nil, bg: integer|nil }|nil  colours that replace the group's (a selected or cursor glyph)
---@return string
local function sgr(group, band, over)
    local hl = api.nvim_get_hl(0, { name = group, link = false })
    local out = { "0" }
    -- a bold face is the heavier cut of the terminal's font: the plain one is thin at these sizes
    if hl.bold or (config.sizing or {}).bold ~= false then
        out[#out + 1] = "1"
    end
    if hl.italic then
        out[#out + 1] = "3"
    end
    local function rgb(code, n)
        out[#out + 1] = ("%d;2;%d;%d;%d"):format(code, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
    end
    local fg = over and over.fg or hl.fg
    if fg then
        rgb(38, fg)
    end
    -- no band: the letters sit on the window's own background, not on the heading's tint
    local bg = over and over.bg or (band and hl.bg or api.nvim_get_hl(0, { name = "Normal", link = false }).bg)
    if bg then
        rgb(48, bg)
    end
    return "\27[" .. table.concat(out, ";") .. "m"
end

---@param it LvimRenderSizeItem
---@return string
local function key(it)
    return table.concat({ it.row, it.s, it.n or 0, it.d or 0, it.group, it.band and 1 or 0, it.text }, "\1")
end

--- The rows of the window the screen has, 1-based: top, bottom.
---@param win integer
---@return integer top, integer bottom
local function screen_rows(win)
    local top = fn.win_screenpos(win)[1]
    return top, top + api.nvim_win_get_height(win) - 1
end


--- The character of an aligned item that the byte column `col` (0-based, in the source line) falls on.
---@param it LvimRenderSizeItem
---@param col integer
---@return integer idx 0-based
local function char_at(it, col)
    local nchars = fn.strchars(it.text)
    local b = col - it.col
    if b <= 0 then
        return 0
    end
    if b >= #it.text then
        return nchars - 1
    end
    return math.min(fn.charidx(it.text, b), nchars - 1)
end

--- What the cursor and a selection do to the characters of an aligned item: the selected span (0-based, inclusive)
--- and the cursor's character (normal mode only — in a selection the cursor is part of it). A signature of both
--- tells the flush that the item has to be written again.
---@param win integer
---@param it LvimRenderSizeItem
---@return integer|nil from, integer|nil to, integer|nil cursor, string sig
local function marks(win, it)
    if win ~= api.nvim_get_current_win() then
        return nil, nil, nil, ""
    end
    local mode = api.nvim_get_mode().mode
    local cur = api.nvim_win_get_cursor(win)
    local n = fn.strchars(it.text)
    if mode == "v" or mode == "V" or mode == "\22" then
        local a, b = fn.getpos("v"), fn.getpos(".")
        if a[2] > b[2] or (a[2] == b[2] and a[3] > b[3]) then
            a, b = b, a
        end
        local row = it.row + 1
        if row < a[2] or row > b[2] then
            return nil, nil, nil, ""
        end
        local from, to = 0, n - 1
        if mode == "v" then
            if row == a[2] then
                from = char_at(it, a[3] - 1)
            end
            if row == b[2] then
                to = char_at(it, b[3] - 1)
            end
        elseif mode == "\22" then
            local c1, c2 = char_at(it, a[3] - 1), char_at(it, b[3] - 1)
            from, to = math.min(c1, c2), math.max(c1, c2)
        end
        return from, to, nil, from .. "," .. to
    end
    if mode:sub(1, 1) == "n" and cur[1] - 1 == it.row then
        local c = char_at(it, cur[2])
        return nil, nil, c, "c" .. c
    end
    return nil, nil, nil, ""
end

---@type table<integer, table<string, string>>  window → item key → the signature of its marks as last written
local written = {}

--- The terminal bytes that draw `it` with its glyphs at the screen position `p`: one write for the whole title, or —
--- for an item the cursor or a selection is on — runs of characters, the marked ones with the Visual colours (a
--- selection) or the cursor's (the cursor character).
---@param win integer
---@param it LvimRenderSizeItem
---@param p table  screenpos()
---@return string
local function glyphs(win, it, p)
    local meta = ("s=%d"):format(it.s)
    if it.n then
        meta = meta .. (":n=%d:d=%d"):format(it.n, it.d)
    end
    local function at(row, col, text, over)
        return ("\27[%d;%dH%s\27]66;%s;%s\7"):format(row, col, sgr(it.group, it.band, over), meta, text)
    end
    if it.col == nil then
        return at(p.row, p.col, it.text)
    end
    local from, to, cursor = marks(win, it)
    if from == nil and cursor == nil then
        return at(p.row, p.col, it.text)
    end
    local grp = api.nvim_get_hl(0, { name = it.group, link = false })
    local vis = api.nvim_get_hl(0, { name = "Visual", link = false })
    local norm = api.nvim_get_hl(0, { name = "Normal", link = false })
    local sel = { fg = vis.fg or grp.fg, bg = vis.bg }
    local cur = { fg = norm.bg, bg = grp.fg }
    local out, cells, run, kind = {}, 0, {}, nil
    local runstart = 0
    local function flush_run()
        if #run > 0 then
            local over = kind == "sel" and sel or (kind == "cur" and cur or nil)
            out[#out + 1] = at(p.row, p.col + runstart, table.concat(run), over)
        end
        run = {}
    end
    for i, ch in ipairs(fn.split(it.text, "\\zs")) do
        local idx = i - 1
        local k = (from ~= nil and idx >= from and idx <= to) and "sel" or (idx == cursor and "cur" or "plain")
        if k ~= kind then
            flush_run()
            kind, runstart = k, cells
        end
        run[#run + 1] = ch
        cells = cells + it.s * fn.strdisplaywidth(ch)
    end
    flush_run()
    return table.concat(out)
end

---@type table<integer, table<integer, true>>  window → the buffer rows Neovim has painted since the last flush
local dirty = {}

--- Neovim repaints a row it has to: the cells under a glyph written there are then its own again, and the
--- glyph has to be written once more. A row it does NOT repaint keeps the glyph untouched — writing it again
--- (what the first version did after every redraw) is what made the letters blink.
local ns = api.nvim_create_namespace("LvimRenderSizing")
api.nvim_set_decoration_provider(ns, {
    on_win = function(_, win)
        return items[win] ~= nil and #items[win] > 0
    end,
    on_line = function(_, win, _, row)
        dirty[win] = dirty[win] or {}
        dirty[win][row] = true
    end,
})

--- Write the items that need it. A glyph is written when it is new, or when Neovim has painted its row since;
--- one that is already on screen is left alone (a scroll moves it with the text, the terminal does that). An
--- item that WAS drawn and is gone from the walk while its row is in view (the mode changed, the text was
--- edited) leaves cells Neovim thinks are blank: `:mode` repaints everything once.
---@return nil
function M.flush()
    pending = false
    if repainting then
        return
    end
    local out = {}
    local stale = false
    for win, list in pairs(items) do
        if not api.nvim_win_is_valid(win) then
            items[win], drawn[win], dirty[win] = nil, nil, nil
        else
            local active = M.active()
            local first, last = fn.line("w0", win) - 1, fn.line("w$", win) - 1
            local _, bottom = screen_rows(win)
            local wanted = {}
            local had = drawn[win] or {}
            local now = {}
            if active then
                for _, it in ipairs(list) do
                    local k = key(it)
                    wanted[k] = true
                    local p = fn.screenpos(win, it.row + 1, 1)
                    if p.row > 0 and p.row + it.s - 1 <= bottom then
                        now[k] = true
                        written[win] = written[win] or {}
                        local sig = it.col ~= nil and select(4, marks(win, it)) or ""
                        if not had[k] or (dirty[win] and dirty[win][it.row]) or written[win][k] ~= sig then
                            written[win][k] = sig
                            out[#out + 1] = glyphs(win, it, p)
                        end
                    elseif had[k] then
                        now[k] = true -- scrolled partly out: whatever is left goes with the scroll
                    end
                end
            end
            for k in pairs(had) do
                local row = tonumber(k:match("^(%d+)"))
                if not wanted[k] and row ~= nil and row >= first and row <= last then
                    stale = true
                end
            end
            drawn[win] = now
            dirty[win] = nil
        end
    end
    if stale or (relayout and #out > 0) then
        relayout = false
        repainting = true
        pcall(vim.cmd, "mode")
        repainting = false
        -- everything is blank now: every visible item is written again
        out = {}
        for win, list in pairs(items) do
            if api.nvim_win_is_valid(win) and M.active() then
                local _, bottom = screen_rows(win)
                for _, it in ipairs(list) do
                    local p = fn.screenpos(win, it.row + 1, 1)
                    if p.row > 0 and p.row + it.s - 1 <= bottom then
                        out[#out + 1] = glyphs(win, it, p)
                    end
                end
            end
        end
    elseif #out == 0 then
        relayout = false
    end
    if #out > 0 then
        api.nvim_ui_send("\27[?2026h\0277" .. table.concat(out) .. "\27[0m\0278\27[?2026l")
    end
end

---@type uv.uv_timer_t|nil
local timer

--- Ask for a flush. Right after the redraw in progress (the next tick) when only glyphs need writing: the
--- longer the cells stay as Neovim painted them (blank, under a glyph), the longer the blink. After the layout
--- has settled when `slow` (a change of mode or text takes a few redraws to get the reserved rows right, the
--- persistent lane is written between them, and glyphs written before that land where the rows are about to
--- leave): every such request restarts the wait.
---@param slow boolean?
---@return nil
local function schedule(slow)
    if slow then
        pending = true
        timer = timer or vim.uv.new_timer()
        timer:stop()
        timer:start(
            (config.sizing or {}).settle or 40,
            0,
            vim.schedule_wrap(function()
                M.flush()
            end)
        )
    elseif not pending then
        pending = true
        vim.schedule(M.flush)
    end
end

-- The cursor or a selection moved: the characters it is on are written again (nothing else is).
api.nvim_create_autocmd({ "CursorMoved", "ModeChanged" }, {
    group = api.nvim_create_augroup("LvimRenderSizingMarks", { clear = true }),
    callback = function()
        if next(items) ~= nil then
            schedule(false)
        end
    end,
})

--- The persistent lane was written (reserved rows added or taken away): the layout moved under whatever
--- was drawn, so the flush that follows repaints the screen first. A no-op while nothing is sized.
---@return nil
function M.touch()
    local sized = next(drawn) ~= nil
    for _, list in pairs(items) do
        sized = sized or #list > 0
    end
    if sized then
        relayout = true
        schedule(true)
    end
end

--- Hand over what a walk of `win` decided (an empty list clears the window).
---@param win integer
---@param list LvimRenderSizeItem[]
---@return nil
function M.set(win, list)
    local before = items[win]
    items[win] = list
    local changed = (before ~= nil and #before or 0) ~= #list
    if not changed then
        for i, it in ipairs(list) do
            if key(it) ~= key(before[i]) then
                changed = true
                break
            end
        end
    end
    if #list > 0 or changed then
        -- the same items as before: only glyphs may need writing (fast); other items: the layout moved (slow)
        schedule(changed)
    end
end

--- Forget a window (closed, or its buffer is no longer rendered).
---@param win integer
---@return nil
function M.forget(win)
    if items[win] ~= nil and #items[win] > 0 then
        items[win] = {}
        schedule(true)
    else
        items[win] = nil
    end
end

--- Every problem in the configured sizes, for the health check.
---@return string[]
function M.problems()
    local out = {}
    local conf = config.sizing
    if type(conf) ~= "table" then
        return out
    end
    for _, format in ipairs({ "all", "markdown", "org", "typst", "latex" }) do
        for name, spec in pairs(type(conf[format]) == "table" and conf[format] or {}) do
            local v = type(spec) == "table" and spec.size ~= nil and spec.size or spec
            if type(spec) == "table" and (spec.node ~= nil or spec.query ~= nil) then
                if spec.size == nil then
                    out[#out + 1] = ("%s.%s: an element needs a size"):format(format, name)
                end
                if spec.query ~= nil and not tostring(spec.query):find("@el", 1, true) then
                    out[#out + 1] = ("%s.%s: the query must capture @el"):format(format, name)
                end
            end
            if v ~= nil and M.parse(v) == nil and not (type(v) == "number" and v == 1) then
                out[#out + 1] = ("%s.%s: %s is not a size (1..7, or { s, n, d })"):format(format, name, vim.inspect(v))
            end
        end
    end
    return out
end

return M
