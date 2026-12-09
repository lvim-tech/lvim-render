-- Element sizes (kitty text sizing): the size specs, the configured elements, and what a walk hands to the
-- terminal writer. What reaches a terminal needs a real one; the walk and the spec parsing do not.

local config = require("lvim-render.config")
local sizing = require("lvim-render.sizing")
local render = require("lvim-render.render")

describe("lvim-render: sizes")

it("a size is an integer block 1..7, or { s, n, d } with n < d", function()
    local s = sizing.parse(3)
    eq(3, s)
    local s2, n, d = sizing.parse({ s = 2, n = 3, d = 4 })
    eq({ 2, 3, 4 }, { s2, n, d })
    eq(nil, sizing.parse(1), "the plain size is no element")
    eq(nil, sizing.parse(0))
    eq(nil, sizing.parse(8))
    eq(nil, sizing.parse(2.5))
    eq(nil, sizing.parse("2"))
    eq(nil, sizing.parse({ s = 2, n = 5, d = 4 }), "a fraction of the block is below 1")
    eq(nil, sizing.parse({ s = 2, n = 3 }), "n needs d")
end)

it("the headings have sizes by default, and the format's own entry beats `all`", function()
    eq(3, (sizing.size_of("markdown", "h1")))
    eq(2, (sizing.size_of("org", "h2")))
    eq(nil, sizing.size_of("typst", "h4"), "h4 is plain by default")
    local saved = config.sizing.all
    config.sizing.all = { note = { node = "x", size = 2 }, h1 = 5 }
    eq(2, (sizing.size_of("markdown", "note")), "`all` reaches every format")
    eq(2, (sizing.size_of("latex", "note")))
    eq(3, (sizing.size_of("markdown", "h1")), "the format's own entry wins, and so does its explicit 1")
    config.sizing.all = saved
end)

it("an element of the user's own is read, and a bad one is reported", function()
    local saved = config.sizing.markdown
    config.sizing.markdown = { quote = { node = "block_quote", size = 2 }, bad = { node = "x", size = 9 }, noq = { query = "(x)", size = 2 } }
    eq(2, (sizing.size_of("markdown", "quote")))
    local problems = table.concat(sizing.problems(), "\n")
    truthy(problems:find("markdown.bad", 1, true), problems)
    truthy(problems:find("must capture @el", 1, true), problems)
    truthy(not problems:find("markdown.quote", 1, true), problems)
    config.sizing.markdown = saved
end)

--- A markdown buffer with the plugin attached, in the current window.
---@param lines string[]
---@return integer buf
local function markdown(lines)
    vim.cmd("enew!")
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].filetype = "markdown"
    vim.cmd("doautocmd FileType")
    return buf
end

describe("lvim-render: what a walk hands to the terminal")

it("a sized heading is blanked, gets its rows reserved, and is handed over as an item", function()
    config.sizing.force = true
    local buf = markdown({ "# Big **title**", "", "text", "", "#### small" })
    local win = vim.api.nvim_get_current_win()
    local ops = render.collect(win, buf, 0, 4)
    local items, reserved = {}, 0
    for _, o in ipairs(ops) do
        if o.scale then
            items[#items + 1] = o.scale
        end
        if o.opts.virt_lines then
            reserved = reserved + #o.opts.virt_lines
        end
    end
    eq(1, #items, "h1 is sized, h4 is plain")
    eq("Big title", items[1].text, "the markup is not drawn in big letters")
    eq(3, items[1].s)
    eq(2, reserved, "a 3 x 3 line takes two more rows")
    config.sizing.force = false
end)

it("nothing is sized where the terminal cannot (and the plain decoration stays)", function()
    config.sizing.force = false
    local saved = vim.env.KITTY_WINDOW_ID
    vim.env.KITTY_WINDOW_ID = nil
    local buf = markdown({ "# Title" })
    local ops = render.collect(vim.api.nvim_get_current_win(), buf, 0, 0)
    for _, o in ipairs(ops) do
        eq(nil, o.scale)
    end
    vim.env.KITTY_WINDOW_ID = saved
end)

it("a user's element alone on its line is sized, one inside a line is not", function()
    config.sizing.force = true
    config.sizing.markdown.quote = { node = "block_quote", size = 2, strip = "^>%s*" }
    local buf = markdown({ "> a quote", "", "text > not a quote" })
    local ops = render.collect(vim.api.nvim_get_current_win(), buf, 0, 2)
    local texts = {}
    for _, o in ipairs(ops) do
        if o.scale then
            texts[#texts + 1] = o.scale.text
        end
    end
    eq({ "a quote" }, texts)
    config.sizing.markdown.quote = nil
    config.sizing.force = false
end)
