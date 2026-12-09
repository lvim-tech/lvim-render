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
    if (config.sizing or {}).force then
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
---@return string
local function sgr(group)
    local hl = api.nvim_get_hl(0, { name = group, link = false })
    local out = { "0" }
    if hl.bold then
        out[#out + 1] = "1"
    end
    if hl.italic then
        out[#out + 1] = "3"
    end
    local function rgb(code, n)
        out[#out + 1] = ("%d;2;%d;%d;%d"):format(code, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
    end
    if hl.fg then
        rgb(38, hl.fg)
    end
    if hl.bg then
        rgb(48, hl.bg)
    end
    return "\27[" .. table.concat(out, ";") .. "m"
end

---@param it LvimRenderSizeItem
---@return string
local function key(it)
    return table.concat({ it.row, it.s, it.n or 0, it.d or 0, it.group, it.text }, "\1")
end

--- The rows of the window the screen has, 1-based: top, bottom.
---@param win integer
---@return integer top, integer bottom
local function screen_rows(win)
    local top = fn.win_screenpos(win)[1]
    return top, top + api.nvim_win_get_height(win) - 1
end

--- Write every visible item of every window. An item that was on screen and is not now (it moved, was
--- edited, the mode changed) first gets the screen repainted — Neovim cannot know those cells are stale.
---@return nil
function M.flush()
    pending = false
    if repainting then
        return
    end
    local out, now = {}, {}
    local stale = false
    for win, list in pairs(items) do
        if not api.nvim_win_is_valid(win) then
            items[win], drawn[win] = nil, nil
        else
            local keys = {}
            local _, bottom = screen_rows(win)
            if M.active() then
                for _, it in ipairs(list) do
                    local p = fn.screenpos(win, it.row + 1, 1)
                    if p.row > 0 and p.row + it.s - 1 <= bottom then
                        local k = ("%s@%d:%d"):format(key(it), p.row, p.col)
                        keys[k] = true
                        local meta = ("s=%d"):format(it.s)
                        if it.n then
                            meta = meta .. (":n=%d:d=%d"):format(it.n, it.d)
                        end
                        out[#out + 1] = ("\27[%d;%dH%s\27]66;%s;%s\7"):format(p.row, p.col, sgr(it.group), meta, it.text)
                    end
                end
            end
            for k in pairs(drawn[win] or {}) do
                if not keys[k] then
                    stale = true
                end
            end
            now[win] = keys
        end
    end
    drawn = now
    if #out == 0 and not stale then
        relayout = false
    end
    if stale or (relayout and #out > 0) then
        relayout = false
        repainting = true
        pcall(vim.cmd, "mode")
        repainting = false
    end
    if #out > 0 then
        api.nvim_ui_send("\0277" .. table.concat(out) .. "\27[0m\0278")
    end
end

--- (tests / debugging) the items per window as the last walks left them.
function M._items()
    return items
end

---@type uv.uv_timer_t|nil
local timer

--- Ask for a flush once the layout has settled: a change of mode or text takes a few redraws to get
--- the reserved rows right (the persistent lane is written between them), and writing before that puts
--- the glyphs where the rows are about to leave. Every request restarts the wait.
---@return nil
local function schedule()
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
end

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
        schedule()
    end
end

--- Hand over what a walk of `win` decided (an empty list clears the window).
---@param win integer
---@param list LvimRenderSizeItem[]
---@return nil
function M.set(win, list)
    local had = items[win] ~= nil and #items[win] > 0
    items[win] = list
    if #list > 0 or had then
        schedule()
    end
end

--- Forget a window (closed, or its buffer is no longer rendered).
---@param win integer
---@return nil
function M.forget(win)
    if items[win] ~= nil and #items[win] > 0 then
        items[win] = {}
        schedule()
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
