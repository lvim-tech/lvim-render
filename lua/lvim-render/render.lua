-- lvim-render.render: the windowed walk — parse exactly the rows a window shows, run the compiled
-- element queries (block AND inline) over them, and return DECORATION OPS (row, col, extmark
-- opts) for the engine to emit.
--
-- WHY OPS AND NOT EXTMARKS. Ephemeral extmarks may only be created inside a decoration provider
-- callback (measured: `nvim_buf_set_extmark` with `ephemeral = true` errors anywhere else). Split
-- the computation from the emission and the whole walk becomes callable from a fixture, from a
-- benchmark, from anywhere — the provider is just one consumer that adds `ephemeral = true`.
--
-- THE REVEAL LIVES HERE because it is a property of the walk: an element whose rows intersect the
-- reveal span is not decorated, so the text being edited is exactly what is in the file. Raw only
-- in the reveal modes (insert/replace by default). Small elements reveal WHOLE; a block quote
-- reveals PER ROW (its border is per-row anyway, and stripping a ten-line quote because one line
-- is being edited would flicker the whole paragraph).
--
-- CONCEAL AS THE WORKHORSE: wherever a token must become one glyph (a checkbox, an entity, a
-- backtick that becomes pill padding), the extmark `conceal` char does it in a single EPHEMERAL
-- op — no virtual text, no persistent mark, native cursor-line behaviour via 'concealcursor'.
-- The persistent inline lane exists only for text that ADDS width (heading icons, link icons).
--
---@module "lvim-render.render"

local config = require("lvim-render.config")
local highlights = require("lvim-render.highlights")
local state = require("lvim-render.state")
local sizing = require("lvim-render.sizing")
local entities = require("lvim-render.data.entities")
local emoji = require("lvim-render.data.emoji")

local api = vim.api
local fn = vim.fn
local ts = vim.treesitter

local M = {}

---@type integer  the ephemeral namespace: everything re-emitted per redraw at zero cleanup cost
M.ns = api.nvim_create_namespace("LvimRender")

---@type integer  the PERSISTENT inline lane. Inline virt_text cannot be ephemeral — it right-
--- shifts the buffer text, which the redraw must know before drawing, and an ephemeral mark
--- arrives during drawing (measured: the icon simply never appeared; Neovim's own inlay hints
--- emit inline marks with `ephemeral = false` from on_win for the same reason). The engine
--- reconciles these against the marks actually in the buffer.
M.ns_inline = api.nvim_create_namespace("LvimRenderInline")

---@type table<integer, integer>  window → its own persistent lane
local win_lanes = {}
---@type integer[]  lanes of closed windows, waiting for the next window
local free_lanes = {}
---@type integer  how many lanes were ever created, to name the next one
local lane_count = 0

--- The persistent lane of one window. The marks of this lane are layout, and layout belongs to a
--- window: a box fitted to a 40-column window is cut off in an 80-column one, and a window under
--- 'nowrap' wants no box at all. A namespace limited to one window holds `virt_lines` and
--- `conceal_lines` for that window only (measured), so two windows on one buffer stop fighting
--- over one set of marks. Falls back to the shared lane where the API is missing.
---@param win integer
---@return integer ns
function M.win_ns(win)
    local ns = win_lanes[win]
    if ns ~= nil then
        return ns
    end
    if api.nvim__ns_set == nil then
        return M.ns_inline
    end
    ns = table.remove(free_lanes)
    if ns == nil then
        lane_count = lane_count + 1
        ns = api.nvim_create_namespace("LvimRenderInline." .. lane_count)
    end
    api.nvim__ns_set(ns, { wins = { win } })
    win_lanes[win] = ns
    return ns
end

--- Remove the persistent marks of `buf` from every window's lane.
---@param buf integer
---@return nil
function M.clear_lanes(buf)
    api.nvim_buf_clear_namespace(buf, M.ns_inline, 0, -1)
    for _, ns in pairs(win_lanes) do
        api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    end
end

--- A window closed: its marks go from every buffer and the lane waits for the next window.
---@param win integer
---@return nil
function M.free_win_ns(win)
    local ns = win_lanes[win]
    if ns == nil then
        return
    end
    win_lanes[win] = nil
    for _, buf in ipairs(api.nvim_list_bufs()) do
        if api.nvim_buf_is_loaded(buf) then
            api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        end
    end
    free_lanes[#free_lanes + 1] = ns
end

---@type integer  rows of slack around every windowed range: the widest multi-row element is
--- still walked (and redrawn) whole when it straddles a boundary. Grows with the widest element
--- a phase ships (setext heading = 2 rows today; code blocks/quotes are handled per row).
M.SLACK = 2

---@class LvimRenderOp
---@field row integer  0-based
---@field col integer  0-based
---@field opts vim.api.keyset.set_extmark
---@field scale LvimRenderSizeItem|nil  an element drawn at a size: the title for lvim-render.sizing, which writes it to the terminal

---@type table<string, vim.treesitter.Query|false>  format → compiled BLOCK query
local block_queries = {}
---@type table<string, vim.treesitter.Query|false>  format → compiled INLINE query
local inline_queries = {}

--- The per-format element queries. Captures name OUR element types; the walk switches on them.
---@type table<string, string>
local BLOCK_SRC = {
    markdown = [[
        (atx_heading) @heading
        (setext_heading) @heading_setext
        (thematic_break) @rule
        (list_marker_minus) @bullet
        (list_marker_star) @bullet
        (list_marker_plus) @bullet
        (fenced_code_block) @codeblock
        (block_quote) @quote
        (pipe_table) @table
        (minus_metadata) @meta
        (plus_metadata) @meta
        (link_reference_definition) @refdef
    ]],
    -- Typst has NO injected inline layer: one grammar carries block and inline alike, so every
    -- capture below comes from this single query (INLINE_SRC has no typst entry).
    --
    -- `(item "-" @bullet)` matches BOTH markers: the grammar gives the `+` token the node type
    -- `-` as well (measured), and telling them apart is the marker TEXT's job, in the emitter.
    typst = [[
        (heading) @heading
        (item "-" @bullet)
        (term) @term
        (raw_blck) @codeblock
        (raw_span) @code
        (strong) @emphasis
        (emph) @emphasis
        (math) @math
        (url) @autolink
        (label) @label
        (ref) @ref
        (escape) @escape
    ]],
    -- LaTeX carries block and inline in ONE tree as well. What is captured here is only what
    -- the renderer can draw HONESTLY: a sectioning command, an `\\item`, a listing environment, a
    -- formula, the text-styling commands named in the config, and the reference family. Every
    -- other macro is left exactly as written — a renderer that guessed at unknown macros would
    -- hide source it does not understand.
    latex = [[
        (part) @heading
        (chapter) @heading
        (section) @heading
        (subsection) @heading
        (subsubsection) @heading
        (paragraph) @heading
        (subparagraph) @heading
        (generic_environment) @tex_env
        (enum_item) @tex_item
        (listing_environment) @codeblock
        (verbatim_environment) @codeblock
        (inline_formula) @tex_math
        (displayed_equation) @tex_math
        (math_environment) @tex_math
        (generic_command) @tex_command
        (hyperlink) @tex_link
        (label_definition) @tex_label
        (label_reference) @tex_ref
        (citation) @tex_cite
    ]],
    -- Org, like typst, has ONE tree. Unlike either of the others it has no nodes for its inline
    -- markup at all: `*bold*` is a `str` between two bare `*` tokens inside an `expr` (the
    -- grammar's own `markup.scm` is written exactly that way, pairing a start token with an end
    -- one). So the paragraph and the headline title are captured WHOLE and scanned for pairs —
    -- see `emit_org_markup`, which is that scan.
    org = [[
        (headline) @heading
        (listitem (bullet) @bullet)
        (checkbox) @checkbox
        (block) @block
        (drawer) @meta
        (property_drawer) @meta
        (directive) @meta
        (paragraph) @markup
        (item) @markup
    ]],
}

---@type table<string, { lang: string, src: string }>  the inline layer is an INJECTED grammar,
--- so its query compiles against the injection language, not the format's block language
local INLINE_SRC = {
    markdown = {
        lang = "markdown_inline",
        src = [[
            (code_span) @code
            (emphasis) @emphasis
            (strong_emphasis) @emphasis
            (strikethrough) @emphasis
            (inline_link) @link
            (full_reference_link) @link
            (collapsed_reference_link) @link
            (shortcut_link) @link_shortcut
            (image) @image
            (entity_reference) @entity
            (latex_block) @math
            (html_tag) @html
            (uri_autolink) @autolink
            (backslash_escape) @escape
        ]],
    },
}

--- Compile (once) and return a query from a cache.
---@param cache table<string, vim.treesitter.Query|false>
---@param key string
---@param lang string|nil
---@param src string|nil
---@return vim.treesitter.Query|nil
local function query_for(cache, key, lang, src)
    if cache[key] == nil then
        if src == nil or lang == nil then
            cache[key] = false
        else
            local ok, q = pcall(ts.query.parse, lang, src)
            cache[key] = ok and q or false
        end
    end
    return cache[key] or nil
end

---@type table<string, true>  the LaTeX sectioning commands, as node types
local LATEX_SECTIONS = {
    part = true,
    chapter = true,
    section = true,
    subsection = true,
    subsubsection = true,
    paragraph = true,
    subparagraph = true,
}

--- Is this sectioning node a REAL heading? The grammar does not stop at `\verb|…|`'s delimiter,
--- so `\verb|\section|` in running text parses as a genuine `section` whose title is whatever
--- follows it — two of them turned the demo document's last paragraph into two level-1 headings
--- and cut the real section's fold short (measured). A sectioning command begins its line in
--- every LaTeX document written by hand; one that appears mid-sentence is text about LaTeX, not
--- structure in it.
---@param node TSNode
---@param buf integer
---@return boolean
local function latex_is_heading(node, buf)
    local sr, sc = node:range()
    if sc == 0 then
        return true
    end
    local line = vim.api.nvim_buf_get_lines(buf, sr, sr + 1, false)[1] or ""
    return line:sub(1, sc):match("^%s*$") ~= nil
end

--- Heading level of a heading node, read from its marker child. Every format spells that marker
--- differently — markdown names the level in the node TYPE (`atx_h2_marker`), typst counts the
--- `=` run — so the level is decoded here, once, rather than in the emitter.
---@param node TSNode
---@return integer|nil level
---@return TSNode|nil marker  the marker node (atx/typst) or the underline node (setext)
local function heading_level(node)
    -- LATEX READS ITS LEVEL FROM THE NESTING, not from the command's name. The grammar makes a
    -- `subsection` a CHILD of the `section` it follows, so a book's `\\chapter` and an article's
    -- `\\section` are both the outermost thing in their document and both belong at level 1 — a
    -- fixed command→level map would put an ordinary article's headings three shades in.
    if LATEX_SECTIONS[node:type()] then
        local level, parent = 1, node:parent()
        while parent ~= nil do
            if LATEX_SECTIONS[parent:type()] then
                level = level + 1
            end
            parent = parent:parent()
        end
        local marker = node:child(0)
        return math.min(level, 6), marker
    end
    for child in node:iter_children() do
        local kind = child:type()
        local atx = kind:match("^atx_h(%d)_marker$")
        if atx then
            return tonumber(atx), child
        end
        local setext = kind:match("^setext_h(%d)_underline$")
        if setext then
            return tonumber(setext), child
        end
        -- Typst: the marker IS the run of `=`, and its length is the level. Safe to read on any
        -- node, because this function is only ever called on a captured heading.
        local eq = kind:match("^(=+)$")
        if eq then
            return #eq, child
        end
        -- Org: the level is the number of leading stars, in a node of its own.
        if kind == "stars" then
            local _, sc, _, ec = child:range()
            return ec - sc, child
        end
    end
    return nil, nil
end

---@class LvimRenderShape
---@field list_ancestor string   the node type whose nesting counts as list DEPTH
---@field emphasis_delims table<string, true>  child types that are emphasis delimiters
---@field code_delims table<string, true>      child types that are code-span delimiters
---@field code_parts fun(node: TSNode, buf: integer): TSNode[], TSNode|nil, TSNode|nil, string|nil
---@field code_conceal? fun(node: TSNode, buf: integer): { row: integer, col: integer, end_col: integer }[]
---   ranges on the block's own rows that are marker rather than code — LaTeX's
---   `[language=Python]` option, which the grammar hands back as the first characters of the
---   source rather than as a node of its own

--- How each format spells the same PART. Only the parts that genuinely differ live here; where
--- two formats build an element the same way (an escape is a backslash before a character in
--- both), the emitter is shared outright and there is nothing to describe.
---@type table<string, LvimRenderShape>
local SHAPE = {
    markdown = {
        list_ancestor = "list",
        emphasis_delims = { emphasis_delimiter = true },
        code_delims = { code_span_delimiter = true },
        code_parts = function(node, buf)
            ---@type TSNode[], TSNode|nil, TSNode|nil, string|nil
            local delimiters, content, lang_node, lang = {}, nil, nil, nil
            for child in node:iter_children() do
                local kind = child:type()
                if kind == "fenced_code_block_delimiter" then
                    delimiters[#delimiters + 1] = child
                elseif kind == "code_fence_content" then
                    content = child
                elseif kind == "info_string" then
                    for sub in child:iter_children() do
                        if sub:type() == "language" then
                            lang_node = sub
                            lang = ts.get_node_text(sub, buf)
                        end
                    end
                end
            end
            return delimiters, content, lang_node, lang
        end,
    },
    typst = {
        -- Typst nests `item` inside `item` directly; there is no list wrapper to count.
        list_ancestor = "item",
        emphasis_delims = { ["*"] = true, ["_"] = true },
        code_delims = { ["`"] = true },
        code_parts = function(node, buf)
            ---@type TSNode[], TSNode|nil, TSNode|nil, string|nil
            local delimiters, content, lang_node, lang = {}, nil, nil, nil
            for child in node:iter_children() do
                local kind = child:type()
                if kind == "```" then
                    delimiters[#delimiters + 1] = child
                elseif kind == "blob" then
                    content = child
                elseif kind == "ident" then
                    -- The language sits on the opening fence as a bare identifier, with no
                    -- info-string wrapper of its own.
                    lang_node = child
                    lang = ts.get_node_text(child, buf)
                end
            end
            return delimiters, content, lang_node, lang
        end,
    },
    latex = {
        -- `\item`s nest by their ENVIRONMENT, so that is what counts as a level.
        list_ancestor = "generic_environment",
        code_conceal = function(node, buf)
            for child in node:iter_children() do
                if child:type() == "source_code" then
                    local sr, sc = child:range()
                    -- `\begin{lstlisting}[language=Python]` — the option run belongs to the
                    -- marker, but the grammar puts it inside the SOURCE. Left alone it stood on
                    -- the header band as if it were the block's first line of code.
                    local head = ts.get_node_text(child, buf):match("^%[[^%]\n]*%]")
                    if head ~= nil then
                        return { { row = sr, col = sc, end_col = sc + #head } }
                    end
                    return {}
                end
            end
            return {}
        end,
        -- LaTeX marks emphasis with a COMMAND, never with delimiters around the text — the
        -- shared emitters that pair delimiters are therefore never called for it, and
        -- `emit_latex_command` does the whole job instead.
        emphasis_delims = {},
        code_delims = {},
        code_parts = function(node, buf)
            ---@type TSNode[], TSNode|nil, TSNode|nil, string|nil
            local delimiters, content, lang_node, lang = {}, nil, nil, nil
            for child in node:iter_children() do
                local kind = child:type()
                if kind == "begin" or kind == "end" then
                    delimiters[#delimiters + 1] = child
                    if kind == "begin" and lang == nil then
                        -- The environment names the language: `lstlisting` is not one, but
                        -- `\begin{minted}{python}` carries it in a second group, and lstlisting's
                        -- own `[language=Python]` option opens the source. Both are read; neither
                        -- is invented.
                        local groups = {}
                        for sub in child:iter_children() do
                            if sub:type() == "curly_group_text" then
                                groups[#groups + 1] = sub
                            end
                        end
                        if groups[2] ~= nil then
                            lang_node = groups[2]
                            lang = ts.get_node_text(groups[2], buf):gsub("[{}]", "")
                        end
                    end
                elseif kind == "source_code" then
                    content = child
                    if lang == nil then
                        local head = ts.get_node_text(child, buf):match("^%[[^%]\n]*%]")
                        local named = head ~= nil and head:match("language%s*=%s*([%w_+-]+)") or nil
                        if named ~= nil then
                            lang = named:lower()
                        end
                    end
                end
            end
            return delimiters, content, lang_node, lang
        end,
    },
    org = {
        list_ancestor = "list",
        -- Org names none of its inline markup: the delimiters are bare tokens inside an `expr`,
        -- and pairing them is `emit_org_markup`'s job rather than a per-child predicate's. These
        -- two tables therefore stay empty and the shared emitters are never called for org.
        emphasis_delims = {},
        code_delims = {},
        code_parts = function(node, buf)
            ---@type TSNode[], TSNode|nil, TSNode|nil, string|nil
            local delimiters, content, lang_node, lang = {}, nil, nil, nil
            -- Org's markers are TWO tokens each: `#+begin_` + the block kind, `#+end_` + the kind
            -- again. Both halves are marker text — the kind belongs to the delimiter, not to the
            -- content — so both conceal. The LANGUAGE is the one expr that is neither: the second
            -- one on the opening row.
            local seen_kind = false
            for child in node:iter_children() do
                local kind = child:type()
                if kind == "#+begin_" or kind == "#+end_" then
                    delimiters[#delimiters + 1] = child
                elseif kind == "contents" then
                    content = child
                elseif kind == "expr" then
                    if not seen_kind then
                        seen_kind = true
                        delimiters[#delimiters + 1] = child
                    elseif lang_node == nil and content == nil then
                        lang_node = child
                        lang = ts.get_node_text(child, buf)
                    else
                        -- Past the content: this is the closing marker's kind.
                        delimiters[#delimiters + 1] = child
                    end
                end
            end
            return delimiters, content, lang_node, lang
        end,
    },
}

--- The KIND of an org `#+begin_…` block (`src`, `quote`, `example`, …), lowercased.
---@param node TSNode
---@param buf integer
---@return string
local function org_block_kind(node, buf)
    for child in node:iter_children() do
        if child:type() == "expr" then
            return ts.get_node_text(child, buf):lower()
        end
    end
    return ""
end

--- Render a chunk template through its placeholder map. TABLE replacement, so a `%` in a value is
--- never read back as a gsub capture. (The fold line has its own copy of this three-line helper;
--- a module for one `gsub` would cost more to follow than it saves.)
---@param tpl string
---@param values table<string, string>
---@return string
local function fill(tpl, values)
    return (tpl:gsub("{(%w+)}", values))
end

--- The position of an auto-numbered list marker within its RUN — the number typst itself would
--- print. Counted over preceding siblings of the marker's item: a `-` item, a paragraph break or
--- any other node ends the run, exactly as it ends typst's numbering. The marker is compared by
--- TEXT, not by node type: this grammar gives `+` and `-` the same type (measured).
---@param marker TSNode  the marker token
---@param buf integer
---@return integer
local function enum_position(marker, buf)
    local item = marker:parent()
    if item == nil then
        return 1
    end
    local n = 1
    local prev = item:prev_sibling()
    while prev ~= nil and prev:type() == "item" do
        local first = prev:child(0)
        if first == nil or ts.get_node_text(first, buf):sub(1, 1) ~= "+" then
            break
        end
        n = n + 1
        prev = prev:prev_sibling()
    end
    return n
end

--- How many ancestors of `kind` sit above a node.
---@param node TSNode
---@param kind string
---@return integer
local function ancestor_count(node, kind)
    local depth = 0
    local parent = node:parent()
    while parent ~= nil do
        if parent:type() == kind then
            depth = depth + 1
        end
        parent = parent:parent()
    end
    return depth
end

--- Is `mode` in `list`? Matched exactly or by first character, so `"n"` covers `niI` without
--- the config having to enumerate every sub-mode.
---@param mode string  a `nvim_get_mode().mode` value
---@param list string[]
---@return boolean
local function mode_in(mode, list)
    for _, m in ipairs(list) do
        if mode == m or mode:sub(1, #m) == m then
            return true
        end
    end
    return false
end

--- Does a mode render at all? Public: the engine asks it about the two sides of a ModeChanged
--- to decide whether a repaint is owed.
---@param mode string
---@return boolean
function M.mode_allowed(mode)
    return mode_in(mode, config.render.modes)
end

--- Does a mode REVEAL at the cursor? Raw-only-in-insert is this list's default; outside it the
--- document renders fully, cursor line included.
---@param mode string
---@return boolean
function M.mode_reveals(mode)
    return mode_in(mode, config.reveal.modes)
end

---@class LvimRenderWalkCtx
---@field buf integer
---@field win integer
---@field format string  the format being walked ("markdown", "org", "typst", "latex")
---@field fconf LvimRenderFormatConfig
---@field shape LvimRenderShape  how this format spells the parts the emitters read
---@field first integer  0-based first walked row
---@field last integer   0-based last walked row (inclusive)
---@field ops LvimRenderOp[]
---@field reveal { first: integer, last: integer }|nil
---@field eff_first integer
---@field eff_last integer
---@field lines table<integer, string>  lazily fetched buffer lines, 0-based row → text
---@field text_width integer|nil
---@field protect table<integer, [integer, integer][]>  per-row byte ranges the ROW SCANS must
---   not decorate inside (code spans, math spans, autolinks)
---@field skip_rows table<integer, true>  rows the scans skip whole (code blocks, frontmatter)
---@field extend { first: integer, last: integer }|nil  rows OUTSIDE the visible range whose
---   persistent marks this pass still owns. A boxed table hangs one block of virtual lines off the
---   row above it and hides every row below with `conceal_lines`; the lane that reconciles those
---   marks looks only at the rows the walk SAW, so a table crossing the viewport edge must widen
---   that window or half its marks can never be created — nor taken down again

--- Append one op.
---@param ctx LvimRenderWalkCtx
---@param row integer
---@param col integer
---@param opts vim.api.keyset.set_extmark
local function op(ctx, row, col, opts)
    ctx.ops[#ctx.ops + 1] = { row = row, col = col, opts = opts }
end

--- One buffer line, cached for the pass.
---@param ctx LvimRenderWalkCtx
---@param row integer  0-based
---@return string
local function line_at(ctx, row)
    if ctx.lines[row] == nil then
        ctx.lines[row] = api.nvim_buf_get_lines(ctx.buf, row, row + 1, false)[1] or ""
    end
    return ctx.lines[row]
end

--- Does an element intersect the reveal span? A hit extends the EFFECTIVE raw extent, so the
--- engine's later redraws repaint every row that was raw.
---@param ctx LvimRenderWalkCtx
---@param sr integer
---@param er integer  inclusive end row
---@return boolean
local function revealed(ctx, sr, er)
    local r = ctx.reveal
    if r == nil or sr > r.last or er < r.first then
        return false
    end
    ctx.eff_first = math.min(ctx.eff_first, sr)
    ctx.eff_last = math.max(ctx.eff_last, er)
    return true
end

--- A row-only reveal check (for per-row decorations like quote borders): no extent growth
--- beyond the row itself.
---@param ctx LvimRenderWalkCtx
---@param row integer
---@return boolean
local function row_revealed(ctx, row)
    local r = ctx.reveal
    return r ~= nil and row >= r.first and row <= r.last
end

--- The window's usable text width, computed once per pass.
---@param ctx LvimRenderWalkCtx
---@return integer
local function text_width(ctx)
    if ctx.text_width == nil then
        local info = fn.getwininfo(ctx.win)[1]
        ctx.text_width = api.nvim_win_get_width(ctx.win) - (info and info.textoff or 0)
    end
    return ctx.text_width
end

---@type table<string, string>  html tag name → the attribute group it styles its span with
local HTML_TAGS = {
    b = "LvimRenderHtmlBold",
    strong = "LvimRenderHtmlBold",
    i = "LvimRenderHtmlItalic",
    em = "LvimRenderHtmlItalic",
    u = "LvimRenderHtmlUnderline",
    s = "LvimRenderHtmlStrike",
    del = "LvimRenderHtmlStrike",
    strike = "LvimRenderHtmlStrike",
    mark = "LvimRenderMark",
}

--- Record a protected single-row range for the row scans.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function protect_node(ctx, node)
    local sr, sc, er, ec = node:range()
    if sr == er then
        local list = ctx.protect[sr]
        if list == nil then
            list = {}
            ctx.protect[sr] = list
        end
        list[#list + 1] = { sc, ec }
    end
end

--- The matching CLOSING basic tag for an opening html_tag, with its style group. Shared by the
--- emitter and the table-width mirror so the two agree on what renders.
---@param node TSNode
---@param buf integer
---@return TSNode|nil close
---@return string|nil grp
local function html_pair(node, buf)
    local text = vim.treesitter.get_node_text(node, buf)
    local name = text:match("^<(%w+)>$")
    local grp = name ~= nil and HTML_TAGS[name:lower()] or nil
    if grp == nil then
        return nil, nil
    end
    local sib = node:next_sibling()
    while sib ~= nil do
        if sib:type() == "html_tag" then
            local close = vim.treesitter.get_node_text(sib, buf):match("^</(%w+)>$")
            if close ~= nil and close:lower() == name:lower() then
                return sib, grp
            end
        end
        sib = sib:next_sibling()
    end
    return nil, nil
end

-- ── block emitters ───────────────────────────────────────────────────────────

--- A title as plain text for the sized line: the inline markup that would only show as stray
--- punctuation in big letters is dropped (a link keeps its label, emphasis its words).
---@param text string
---@return string
local function plain_title(text)
    text = text:gsub("!?%[([^%]]*)%]%b()", "%1"):gsub("%[%[([^%]|]*)|?([^%]]*)%]%]", function(a, b)
        return b ~= "" and b or a
    end)
    text = text:gsub("[`*~]", ""):gsub("(%s)_+", "%1"):gsub("_+(%s)", "%1"):gsub("^_+", ""):gsub("_+$", "")
    return vim.trim(text)
end

--- Draw the line `row` at `size`: its source text is blanked, the rows the bigger glyphs need are
--- reserved under it (persistent virtual lines in the band's colours), and the title goes to the
--- sizing module, which writes it to the terminal after the redraw.
---@param ctx LvimRenderWalkCtx
---@param row integer
---@param title string
---@param size { [1]: integer, [2]: integer|nil, [3]: integer|nil }  s, n, d
---@param grp string  the highlight group of the text and the reserved rows
---@param band boolean
---@param tcol integer|nil  the byte column where the title starts in the source line, when the title IS the source
---   text from there to the line's end (nothing dropped, nothing cut): the line is then laid out so every source
---   character takes the cells its big glyph takes, and the cursor and a selection land ON the glyphs
local function emit_scaled(ctx, row, title, size, grp, band, tcol)
    local s, n, d = size[1], size[2], size[3]
    local width = math.max(text_width(ctx), 1)
    -- the bigger glyphs take s cells each: what does not fit is cut, never wrapped
    local fit = math.max(1, math.floor(width / s))
    if fn.strdisplaywidth(title) > fit then
        title = fn.strcharpart(title, 0, math.max(fit - 1, 1)) .. "…"
    end
    if tcol ~= nil and (fn.strdisplaywidth(title) > fit or line_at(ctx, row):sub(tcol + 1) ~= title) then
        tcol = nil
    end
    local rows = {}
    for _ = 2, s do
        rows[#rows + 1] = { { string.rep(" ", width), band and grp or "Normal" } }
    end
    op(ctx, row, 0, {
        virt_text = { { string.rep(" ", band and fn.strdisplaywidth(line_at(ctx, row)) or width), band and grp or "Normal" } },
        virt_text_pos = "overlay",
        hl_mode = "combine",
    })
    ctx.ops[#ctx.ops].scale = { row = row, text = title, s = s, n = n, d = d, group = grp, band = band, col = tcol }
    if tcol ~= nil and s > 1 then
        -- the marker goes (concealed), and every character is followed by the cells its glyph covers beyond its own
        if tcol > 0 then
            op(ctx, row, 0, { end_col = tcol, conceal = "" })
        end
        local off = 0
        for _, ch in ipairs(vim.fn.split(title, "\\zs")) do
            off = off + #ch
            op(ctx, row, tcol + off, {
                virt_text = { { string.rep(" ", (s - 1) * fn.strdisplaywidth(ch)), "Normal" } },
                virt_text_pos = "inline",
            })
        end
    end
    if #rows > 0 then
        op(ctx, row, 0, { virt_lines = rows, virt_lines_above = false })
    end
end

---@param ctx LvimRenderWalkCtx
---@param node TSNode
---@param setext boolean
local function emit_heading(ctx, node, setext)
    local hconf = ctx.fconf.headings
    if not hconf.enabled then
        return
    end
    local level, marker = heading_level(node)
    if level == nil then
        return
    end
    if LATEX_SECTIONS[node:type()] and not latex_is_heading(node, ctx.buf) then
        return
    end
    local sr, _, er, ec = node:range()
    local end_row = ec == 0 and er - 1 or er
    -- A LATEX SECTION NODE IS THE WHOLE SECTION — the grammar nests everything that follows the
    -- command inside it — so the heading's own extent is the command's line, not the node's. The
    -- band otherwise painted from `\section` to the end of the document.
    if LATEX_SECTIONS[node:type()] then
        end_row = sr
        if marker ~= nil then
            local _, _, mer = marker:range()
            end_row = math.max(sr, mer)
        end
        for child in node:iter_children() do
            if child:type():sub(1, 11) == "curly_group" then
                local _, _, ger = child:range()
                end_row = math.max(end_row, ger)
                break
            end
        end
    end
    local raw = revealed(ctx, sr, end_row)
    local grp = highlights.heading_group(level)
    local spec = hconf.levels[level] or {}

    if hconf.band and not raw then
        for row = sr, end_row do
            -- A RANGE highlight with hl_eol, not line_hl_group: an ephemeral line_hl_group is
            -- silently not drawn (measured in tmux). With `text = "accent"` the op sits ABOVE
            -- treesitter, so the level's own colour paints the title — six visibly different
            -- headings whatever the theme's markup.heading groups do; with "theme" it drops
            -- below and only band + icon carry the accent.
            op(ctx, row, 0, {
                end_row = row + 1,
                end_col = 0,
                hl_group = grp,
                hl_eol = true,
                hl_mode = "combine",
                priority = hconf.text == "theme" and config.priorities.band or config.priorities.heading_text,
            })
        end
    end

    -- SIZED: the title as big letters (kitty text sizing), instead of the icon and the concealed marker. Only a
    -- one-line ATX-style heading in a terminal that can, and not while a mode edits (see lvim-render.sizing).
    if not setext and not raw and sr == end_row and sizing.active() then
        local s, n, d = sizing.size_of(ctx.format, "h" .. level)
        if s ~= nil then
            local line = line_at(ctx, sr)
            local title, tcol
            if LATEX_SECTIONS[node:type()] then
                for child in node:iter_children() do
                    if child:type():sub(1, 11) == "curly_group" then
                        title = ts.get_node_text(child, ctx.buf):sub(2, -2)
                        break
                    end
                end
            elseif marker ~= nil then
                local _, _, _, mec2 = marker:range()
                title = line:sub(mec2 + 1)
                tcol = mec2 + #title:match("^%s*")
            end
            title = plain_title(title or "")
            if title ~= "" then
                emit_scaled(ctx, sr, title, { s, n, d }, grp, hconf.band == true and (config.sizing or {}).band == true, tcol)
                return
            end
        end
    end

    -- The icon is anchored at the END of the marker, never at column 0: inline virt_text
    -- anchored inside a concealed range is concealed WITH it (measured — the icon vanished),
    -- and the marker's own trailing space then provides the gap between icon and title.
    local msr, msc, mec = sr, 0, 0
    if not setext and marker ~= nil then
        msr, msc, _, mec = marker:range()
    end
    local icon = spec.icon or ""
    if icon ~= "" and not raw then
        -- THE GAP AFTER THE ICON. Markdown, org and typst all leave their marker's own trailing
        -- space on screen, so the icon lands with a gap for free; `\section{Title}` has no such
        -- space — the title begins the instant the braces conceal — and the icon ended up glued
        -- to the first letter. Stated per format rather than assumed.
        op(ctx, msr, setext and 0 or mec, {
            -- the icon as its lvim-icons image where UI icons are images, on the band's background
            virt_text = highlights.icon_chunks(
                string.rep(" ", spec.pad or 0) .. icon .. string.rep(" ", hconf.icon_gap or 0),
                grp
            ),
            virt_text_pos = "inline",
        })
    end
    if not setext and hconf.conceal_markers and marker ~= nil and not raw then
        -- Only the `#` run itself; its trailing space stays visible as the gap.
        op(ctx, msr, msc, { end_col = mec, conceal = "", hl_group = grp })
        -- LaTeX WRAPS ITS TITLE IN BRACES, and the braces are marker too: left on screen they
        -- read as part of the heading's text.
        if LATEX_SECTIONS[node:type()] then
            for child in node:iter_children() do
                if child:type():sub(1, 11) == "curly_group" then
                    local gsr, gsc, ger, gec = child:range()
                    op(ctx, gsr, gsc, { end_col = gsc + 1, conceal = "" })
                    op(ctx, ger, gec - 1, { end_col = gec, conceal = "" })
                    break
                end
            end
        end
    end
    if setext and hconf.setext_underline ~= "" and marker ~= nil and not raw then
        local usr, usc, _, uec = marker:range()
        op(ctx, usr, usc, {
            virt_text = { { hconf.setext_underline:rep(uec - usc), grp } },
            virt_text_pos = "overlay",
            hl_mode = "combine",
        })
    end
end

---@type table<string, Query|false>  the user's own sized elements' queries, by language + source (false = does not parse)
local element_queries = {}

--- The elements of the user's own (config.sizing[format] / [all] entries that name a treesitter `node`
--- or a whole `query` capturing @el): a node that sits alone on one line is drawn at its size.
---@param ctx LvimRenderWalkCtx
---@param root TSNode
---@param lang string
local function emit_user_sized(ctx, root, lang)
    if not sizing.active() then
        return
    end
    local conf = config.sizing
    for _, scope in ipairs({ conf.all, conf[ctx.format] }) do
        for name, spec in pairs(type(scope) == "table" and scope or {}) do
            if type(spec) == "table" and (spec.node ~= nil or spec.query ~= nil) and not name:match("^h[1-6]$") then
                local s, n, d = sizing.size_of(ctx.format, name)
                if s == nil and scope == conf.all then
                    s, n, d = sizing.parse(spec.size)
                end
                local src = spec.query or ("(%s) @el"):format(spec.node)
                local ck = lang .. "\0" .. src
                if s ~= nil and element_queries[ck] == nil then
                    local ok, q = pcall(ts.query.parse, lang, src)
                    element_queries[ck] = ok and q or false
                end
                local q = element_queries[ck]
                if s ~= nil and q then
                    for id, node in q:iter_captures(root, ctx.buf, ctx.first, ctx.last + 1) do
                        if q.captures[id] == "el" then
                            local sr, sc, er, ec = node:range()
                            -- a node that ends at column 0 ends on the row before
                            if ec == 0 and er > sr then
                                er = er - 1
                                ec = #line_at(ctx, er)
                            end
                            local line = line_at(ctx, sr)
                            -- alone on ONE line: the line is the element, nothing else is on it
                            if sr == er and vim.trim(line:sub(1, sc)) == "" and vim.trim(line:sub(ec + 1)) == "" then
                                if not revealed(ctx, sr, sr) then
                                    local text = line:sub(sc + 1, ec)
                                    if spec.strip ~= nil then
                                        text = text:gsub(spec.strip, "", 1)
                                    end
                                    local title = plain_title(text)
                                    if title ~= "" then
                                        emit_scaled(ctx, sr, title, { s, n, d }, spec.group or "Normal", false)
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
end

--- Fill exactly `cells` display cells by repeating a glyph PATTERN — one char (`─`), a double
--- line (`═`), a wavy one (`∿`), or a multi-char pattern (`·─`); the repeat is cut to the exact
--- cell count so the line always meets the window edge.
---@param pattern string
---@param cells integer
---@return string
local function fill_line(pattern, cells)
    local unit = fn.strdisplaywidth(pattern)
    if unit <= 0 then
        return ""
    end
    local out = pattern:rep(math.ceil(cells / unit))
    while fn.strdisplaywidth(out) > cells do
        out = fn.strcharpart(out, 0, fn.strchars(out) - 1)
    end
    -- A double-width char cut mid-pattern can land one short; pad with a space to stay exact.
    return out .. string.rep(" ", cells - fn.strdisplaywidth(out))
end

---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_rule(ctx, node)
    -- A format without a horizontal rule has no `rule` block at all (typst): the query never
    -- captures one there, but the guard keeps the emitter honest about its own precondition.
    local rconf = ctx.fconf.rule
    if rconf == nil or not rconf.enabled or rconf.glyph == "" then
        return
    end
    local sr = node:range()
    if revealed(ctx, sr, sr) then
        return
    end
    local width = math.max(text_width(ctx), 1)
    ---@type [string, string][]
    local chunks
    local icon = rconf.icon or ""
    -- a Nerd icon may be drawn as an image (two cells): measured from what is actually drawn
    local icon_cells = icon ~= "" and highlights.icon_width(" " .. icon .. " ", "LvimRenderRuleIcon") or 0
    if icon ~= "" and width > icon_cells + 2 then
        -- A full-width line with the icon CENTRED in it: `─── ◆ ───`.
        local left = math.floor((width - icon_cells) / 2)
        local right = width - icon_cells - left
        chunks = { { fill_line(rconf.glyph, left), "LvimRenderRule" } }
        vim.list_extend(chunks, highlights.icon_chunks(" " .. icon .. " ", "LvimRenderRuleIcon"))
        chunks[#chunks + 1] = { fill_line(rconf.glyph, right), "LvimRenderRule" }
    else
        chunks = { { fill_line(rconf.glyph, width), "LvimRenderRule" } }
    end
    op(ctx, sr, 0, {
        virt_text = chunks,
        virt_text_pos = "overlay",
        virt_text_win_col = 0,
        hl_mode = "combine",
    })
end

--- A list marker: either a plain bullet glyph, or — when a checkbox token follows — the whole
--- `[c]` token concealed TO the state's icon (one ephemeral op, no virtual text at all).
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_bullet(ctx, node)
    local lconf = ctx.fconf.lists
    local msr, msc, _, mec = node:range()
    if revealed(ctx, msr, msr) then
        return
    end
    -- The glyph overlays the marker CHARACTER, not the node's first column: a marker node may
    -- swallow part of the item's indentation (measured — for the FIRST item of a four-space
    -- sublist the grammar reports `  - ` as one [r,2-r,6] node, while its sibling below gets
    -- [r,4-r,6]), so anchoring at the node start painted the glyph two columns early and left
    -- the raw `-` visible beside it.
    local mtext = ts.get_node_text(node, ctx.buf)
    local offset = mtext:find("[^%s]") or 1
    local marker_col = msc + offset - 1

    local cconf = ctx.fconf.checkboxes
    if cconf ~= nil and cconf.enabled then
        local rest = line_at(ctx, msr):sub(mec + 1)
        local char = rest:match("^%[(.)%]%s") or rest:match("^%[(.)%]$")
        if char ~= nil then
            for index, spec in ipairs(cconf.states) do
                if spec.char == char and spec.icon ~= "" then
                    local grp = highlights.checkbox_group(index)
                    -- Hide the list marker (its char through its trailing space)…
                    op(ctx, msr, marker_col, { end_col = mec, conceal = "" })
                    -- …and render the 3-char token as the state icon.
                    op(ctx, msr, mec, { end_col = mec + 3, conceal = spec.icon, hl_group = grp })
                    return
                end
            end
        end
    end

    if not lconf.enabled then
        return
    end
    local depth = math.max(ancestor_count(node, ctx.shape.list_ancestor), 1)

    -- An AUTO-NUMBERED marker (typst's `+`) renders as its ordinal, not as a bullet: the two
    -- markers mean different things and a dot for both would say they are the same list.
    local enum = lconf.enum
    if enum ~= nil and enum.enabled and mtext:match("^%s*%+") ~= nil then
        local text = fill(enum.format, { n = tostring(enum_position(node, ctx.buf)) })
        if text ~= "" then
            -- CONCEAL the marker and insert the ordinal INLINE, rather than overlaying it: an
            -- ordinal is wider than the one cell `+` occupies, and an overlay of `1.` swallowed
            -- the marker's trailing space with it (measured — the item read `1.едно`). Inline
            -- lets the row shift by the real width, which is what typst itself prints.
            op(ctx, msr, marker_col, { end_col = mec, conceal = "" })
            op(ctx, msr, marker_col, {
                virt_text = { { text, highlights.bullet_group(depth) } },
                virt_text_pos = "inline",
                hl_mode = "combine",
            })
        end
        return
    end

    if #lconf.bullets == 0 then
        return
    end
    -- An ORDERED marker keeps what the file says. Org writes its own numbers (`1.`, `2.`) — they
    -- are already the ordinal a reader wants, and a one-cell glyph overlaid on a two-cell marker
    -- left the `.` behind (measured: the item read `●. номерирано`). Typst's `+` is different and
    -- is handled above: there the number exists nowhere in the source.
    if mtext:match("^%s*[%-%+%*]%s*$") == nil then
        return
    end
    local glyph = lconf.bullets[((depth - 1) % #lconf.bullets) + 1]
    if glyph == "" then
        return
    end
    op(ctx, msr, marker_col, {
        virt_text = { { glyph, highlights.bullet_group(depth) } },
        virt_text_pos = "overlay",
        hl_mode = "combine",
    })
end

---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_codeblock(ctx, node)
    local cconf = ctx.fconf.code
    if cconf == nil or not cconf.enabled then
        return
    end
    local sr, _, er, ec = node:range()
    local end_row = ec == 0 and er - 1 or er
    -- Whole-element reveal: a half-banded code block with one raw fence is unreadable.
    if revealed(ctx, sr, end_row) then
        return
    end

    local delimiters, content, lang_node, lang = ctx.shape.code_parts(node, ctx.buf)

    -- THE HEADER ROW. The opening fence's text is concealed whole, which leaves the row free: it
    -- becomes the band that carries the language chip. Only with `fences = "show"` — "hide"
    -- removes the row from the display and nothing can be drawn on a row that is not there
    -- (measured: virt_lines on a `conceal_lines` row do not draw either).
    -- The block's FIRST row, not the first delimiter's: org writes its opening marker as two
    -- tokens and the order they arrive in is the query's business, not this one's. The opening
    -- fence is the block's first line in every format that has one.
    -- INSIDE A FLOAT the band is optional (`config.floats.header`): a hover belongs to whoever
    -- opened it, and a full-width band with a language chip is this plugin's chrome sitting in
    -- someone else's window. The block keeps everything else — background, padding, injected
    -- syntax — so the popup still reads as rendered, just not as ours.
    local floats = config.floats or {}
    local in_float = ctx.win ~= nil
        and api.nvim_win_is_valid(ctx.win)
        and (api.nvim_win_get_config(ctx.win).relative or "") ~= ""
    local header_ok = cconf.header and not (in_float and floats.header == false)

    local header_row = nil
    if header_ok and cconf.fences == "show" and delimiters[1] ~= nil then
        header_row = sr
    end

    -- THE BODY'S WIDTH. "content" makes the code a BOX — as wide as its longest line plus the
    -- padding on both sides — under a header band that stays full width; "full" reaches the window
    -- edge on every row, which is what a plain band always did.
    -- INSIDE A FLOAT the block is not padded either (`config.floats.header` covers the whole
    -- band treatment): padding shifts the code two columns the moment the render pass lands, and
    -- in a popup that opens under the cursor that reads as the content jumping. In an ordinary
    -- window the block is a page element and the inset is what makes it read as one; in someone
    -- else's popup it is just their text moving.
    local pad = header_ok and math.max(0, cconf.pad or 0) or 0
    local box = text_width(ctx)
    local boxed = cconf.band and cconf.width == "content"
    -- The rows are read when EITHER the box needs measuring or the inset needs placing at the end
    -- of each line — one call for the block, not one per row.
    local body_lines = (cconf.band and (boxed or pad > 0)) and api.nvim_buf_get_lines(ctx.buf, sr, end_row + 1, false)
        or nil
    if boxed and body_lines ~= nil then
        -- Measured over the WHOLE block, not the visible part: a box whose width changed as it
        -- scrolled would breathe in and out under the reader.
        local widest = 0
        for i, line in ipairs(body_lines) do
            local row = sr + i - 1
            if row ~= header_row then
                widest = math.max(widest, fn.strdisplaywidth(line))
            end
        end
        box = math.min(box, widest + pad * 2)
    end

    if cconf.band then
        for row = math.max(sr, ctx.first), math.min(end_row, ctx.last) do
            if row == header_row then
                -- END TO END, whatever the body does: the band is the block's chrome, and chrome
                -- that stopped where the code stops would read as one more line of it.
                op(ctx, row, 0, {
                    end_row = row + 1,
                    end_col = 0,
                    hl_group = "LvimRenderCodeHeader",
                    hl_eol = true,
                    hl_mode = "combine",
                    priority = config.priorities.band,
                })
            else
                -- BACKGROUND-only group (fg = false in its spec), priority below treesitter: the
                -- injected language's own colours always win on top of the band — §2a.
                op(ctx, row, 0, {
                    end_row = row + 1,
                    end_col = 0,
                    hl_group = "LvimRenderCode",
                    hl_eol = not boxed,
                    hl_mode = "combine",
                    priority = config.priorities.band,
                })
                if body_lines ~= nil then
                    -- The INSET, and — when the body is a box — the fill that carries its
                    -- background out to the box's edge. A full-width body needs no fill: `hl_eol`
                    -- already paints to the window's edge, and the trailing space is only there so
                    -- a line that reaches the edge does not touch it.
                    local line = body_lines[row - sr + 1] or ""
                    local edge_fill = boxed and math.max(0, box - pad - fn.strdisplaywidth(line)) or pad
                    if #line == 0 then
                        op(ctx, row, 0, {
                            virt_text = { { string.rep(" ", pad + edge_fill), "LvimRenderCode" } },
                            virt_text_pos = "inline",
                        })
                    else
                        if pad > 0 then
                            op(ctx, row, 0, {
                                virt_text = { { string.rep(" ", pad), "LvimRenderCode" } },
                                virt_text_pos = "inline",
                            })
                        end
                        if edge_fill > 0 then
                            op(ctx, row, #line, {
                                virt_text = { { string.rep(" ", edge_fill), "LvimRenderCode" } },
                                virt_text_pos = "inline",
                            })
                        end
                    end
                end
            end
        end
    end

    -- AIR under the band: the same blank row a framed window puts below its title, in the body's
    -- own colour so it reads as the top of the code box rather than a gap in the document.
    if header_row ~= nil and (cconf.air or 0) > 0 and header_row >= ctx.first and header_row <= ctx.last then
        ---@type [string, string][][]
        local air = {}
        for _ = 1, cconf.air do
            air[#air + 1] = { { string.rep(" ", box), "LvimRenderCode" } }
        end
        op(ctx, header_row, 0, { virt_lines = air })
    end

    -- The chip icon's colour: "accent" (default) is the plugin's own distinct group;
    -- "devicon" takes the language's lvim-icons colour when available, accent as fallback.
    local icon, icon_hl = cconf.icon, "LvimRenderCodeIcon"
    if lang ~= nil and cconf.icon_color == "devicon" then
        -- Inline require: optional cross-plugin dependency (the devicon per language).
        local ok_icons, icons = pcall(require, "lvim-icons")
        if ok_icons then
            local result = icons.by_filetype(lang)
            if result ~= nil and type(result.glyph) == "string" and result.width == 1 then
                icon = result.glyph
                icon_hl = result.hl or icon_hl
            end
        end
    elseif lang ~= nil then
        local ok_icons, icons = pcall(require, "lvim-icons")
        if ok_icons then
            local result = icons.by_filetype(lang)
            if result ~= nil and type(result.glyph) == "string" and result.width == 1 then
                icon = result.glyph
            end
        end
    end

    if cconf.fences == "show" then
        -- The fence LINES stay visible (the owner's rule; queries.lua strips the native
        -- `conceal_lines` that would hide them whole): only the backtick runs conceal. Where
        -- the chip sits on that line is `position`: "left" keeps the language text in place
        -- behind an inline icon; "center"/"right" conceal the language text too and draw
        -- icon + name there.
        -- The chip anchors after the LAST concealed marker on the opening row, not after the
        -- first: markdown writes one delimiter per row, but org's opening marker is two tokens
        -- (`#+begin_` plus the block kind), and anchoring after the first drew the chip in the
        -- middle of what was about to disappear.
        local open_row = header_row or (delimiters[1] ~= nil and delimiters[1]:range() or 0)
        local anchor = 0
        for _, delim in ipairs(delimiters) do
            local dr, _, _, dec = delim:range()
            if dr == open_row then
                anchor = math.max(anchor, dec)
            end
        end
        for _, delim in ipairs(delimiters) do
            local dr, dc, _, dec = delim:range()
            op(ctx, dr, dc, { end_col = dec, conceal = "" })
        end
        if ctx.shape.code_conceal ~= nil then
            for _, range in ipairs(ctx.shape.code_conceal(node, ctx.buf)) do
                op(ctx, range.row, range.col, { end_col = range.end_col, conceal = "" })
            end
        end

        -- THE LANGUAGE WORD, when no chip will cover it. Normally the chip conceals it and draws
        -- icon + name in its place; with the band suppressed (a float — see `config.floats`) the
        -- word would be left sitting alone on an otherwise empty row, which is neither the raw
        -- fence nor the rendered band. Concealed here so the block simply starts.
        if not header_ok and lang_node ~= nil then
            local lsr, lsc, _, lec = lang_node:range()
            op(ctx, lsr, lsc, { end_col = lec, conceal = "" })
        end

        -- THE CHIP: icon and language in ONE cell, a space on either side, painted in the icon's
        -- own colour on a tinted version of it — so the band says which language this is in the
        -- colour that language already has everywhere else in the editor.
        if header_ok and cconf.label and lang ~= nil and icon ~= "" and header_row ~= nil then
            if lang_node ~= nil then
                local lsr, lsc, _, lec = lang_node:range()
                op(ctx, lsr, lsc, { end_col = lec, conceal = "" })
            end
            local chip_hl = highlights.chip(icon_hl)
            ---@type [string, string][]
            local chip = { { (" %s %s "):format(icon, lang), chip_hl } }
            if icon == cconf.icon then
                -- the plugin's own UI glyph (not a language's file icon): its lvim-icons image where UI
                -- icons are images, on the chip's tint
                chip = highlights.icon_prefix(" " .. icon .. " ", lang .. " ", chip_hl)
            end
            local cells = 0
            for _, c in ipairs(chip) do
                cells = cells + fn.strdisplaywidth(c[1])
            end
            ---@type vim.api.keyset.set_extmark
            local opts = {
                virt_text = chip,
                hl_mode = "combine",
                priority = config.priorities.band + 1,
            }
            if cconf.position == "right" then
                opts.virt_text_pos = "right_align"
            else
                -- OVERLAY, not inline: the row's own text is concealed to nothing, so an inline
                -- chunk would still sit at column 0 and "center" would mean nothing. Overlay puts
                -- it at a screen column of its own choosing.
                opts.virt_text_pos = "overlay"
                opts.virt_text_win_col = cconf.position == "left" and 0
                    or math.max(math.floor((text_width(ctx) - cells) / 2), 0)
            end
            op(ctx, header_row, anchor, opts)
        end
        return
    end

    -- fences = "hide": the native behaviour — the fence lines are conceal_lines-hidden by the
    -- markdown query, so a chip there would be invisible (measured); it rides the first CONTENT
    -- row instead, right-aligned. It does not assume it owns that space: other right/eol
    -- virtual text on that row wins or shares by priority, and the chip merely follows.
    if not header_ok or not cconf.label or content == nil or lang == nil then
        return
    end
    local csr = content:range()
    op(ctx, csr, 0, {
        -- the fallback UI glyph as its image where UI icons are images (a language's file icon stays)
        virt_text = vim.list_extend(
            icon == cconf.icon and highlights.icon_chunks(icon, icon_hl) or { { icon, icon_hl } },
            { { " " .. lang, "LvimRenderCodeLabel" } }
        ),
        virt_text_pos = "right_align",
        hl_mode = "combine",
    })
end

---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_quote(ctx, node)
    local qconf = ctx.fconf.quotes
    if qconf == nil or not qconf.enabled or qconf.border == "" then
        return
    end
    local sr, _, er, ec = node:range()
    local end_row = ec == 0 and er - 1 or er
    -- Whole-element reveal by default (one element, one reveal — a callout with live borders
    -- around a raw title row is half-rendered); "row" keeps the phase-3 per-row behaviour for
    -- very long quotes. The span GROWS like the table's, so the inline pass reveals the quote's
    -- contents too.
    if
        config.reveal.quotes ~= "row"
        and ctx.reveal ~= nil
        and sr <= ctx.reveal.last
        and end_row >= ctx.reveal.first
    then
        revealed(ctx, sr, end_row)
        ctx.reveal.first = math.min(ctx.reveal.first, sr)
        ctx.reveal.last = math.max(ctx.reveal.last, end_row)
        return
    end
    local depth = ancestor_count(node, "block_quote") + 1

    -- Callout: a quote whose first content starts with `[!type]` takes the type's accent and
    -- renders the token as icon + label. Matched case-insensitively, like the ecosystems that
    -- write them do.
    local grp = highlights.quote_group(depth)
    local callout, token_s, token_e = nil, nil, nil
    local cconf = ctx.fconf.callouts
    if cconf ~= nil and cconf.enabled then
        local first_line = line_at(ctx, sr)
        -- Anchored probe first (the token must be the quote's first content), then the token's
        -- own 1-based span taken DIRECTLY from a second find — computed offsets off the outer
        -- match were an off-by-one that ate the character after the token (measured in tmux).
        local word = first_line:match("^[%s>]*%[!(%w+)%]")
        if word ~= nil then
            for _, t in ipairs(cconf.types) do
                if t.key:lower() == word:lower() then
                    callout = t
                    token_s, token_e = first_line:find("%[!%w+%]")
                    grp = highlights.callout_group(t.key:lower()) or grp
                    break
                end
            end
        end
    end

    -- The border, per row: this quote owns the DEPTH-th `>` of each line's marker prefix
    -- (`block_quote_marker` covers only the first line; continuation rows carry their `>` in
    -- block_continuation nodes — measured — so the line text is the one uniform source).
    for row = math.max(sr, ctx.first), math.min(end_row, ctx.last) do
        if not row_revealed(ctx, row) then
            local line = ctx.lines[row] == nil and line_at(ctx, row) or ctx.lines[row]
            local count, col = 0, nil
            for i = 1, #line do
                local c = line:sub(i, i)
                if c == ">" then
                    count = count + 1
                    if count == depth then
                        col = i - 1
                        break
                    end
                elseif c ~= " " and c ~= "\t" then
                    break
                end
            end
            if col ~= nil then
                ---@type vim.api.keyset.set_extmark
                local opts = {
                    virt_text = { { qconf.border, grp } },
                    virt_text_pos = "overlay",
                    hl_mode = "combine",
                }
                if qconf.repeat_on_wrap then
                    -- Repeats the border on every wrapped row — which paints over that row's
                    -- first text cell unless 'breakindent'/'showbreak' keep the column free
                    -- (measured); off by default for exactly that reason.
                    opts.virt_text_win_col = col
                    opts.virt_text_repeat_linebreak = true
                end
                op(ctx, row, col, opts)
            end
        end
    end

    if callout ~= nil and token_s ~= nil and token_e ~= nil and not row_revealed(ctx, sr) then
        -- The token is CONCEALED whole and the chip INSERTED after it — never overlaid: the
        -- runtime markdown_inline queries already conceal the token's brackets (it parses as a
        -- shortcut link), so the line is 2 cells narrower right there and a raw-width overlay
        -- eats the characters that follow (measured cell by cell in tmux). Owning the whole
        -- token makes the chip immune to whatever else conceals inside it. The chip anchors at
        -- the token's END column — inline text anchored inside a concealed range is concealed
        -- with it (the heading-icon lesson).
        op(ctx, sr, token_s - 1, { end_col = token_e, conceal = "" })
        op(ctx, sr, token_e, {
            -- the type's icon as its lvim-icons image where UI icons are images
            virt_text = highlights.icon_prefix(callout.icon, " " .. callout.label, grp),
            virt_text_pos = "inline",
        })
    end
end

-- ── math: the shared symbol data and the linear tokenizer ───────────────────
--
-- THE SYMBOL MAP IS lvim-tex's (conceal/data.lua — the plan's "one table, exported from
-- whichever ships first"; lvim-tex shipped first and its module is data-only). Consumed as an
-- optional cross-plugin dependency; user maps merge OVER a copy. Without lvim-tex the math
-- substitution is inert and health says exactly that.
--
-- THE HONESTY CEILING, by construction: `conceal` replaces a range with ONE character, so only
-- tokens with a single-char rendering substitute — a bare command (`\alpha` → α) or a
-- single-char script (`^2` → ², `_i` → ᵢ). `\frac{a}{b}`, multi-char exponents, matrices and
-- environments stay RAW text (inside the block band), readable and honest, never mangled. No
-- latex grammar is injected here (measured: the runtime injections carry only yaml and
-- markdown_inline), so the tokenizer is a plain scan of the span's own text.

---@type { symbols: table<string, string>, sup: table<string, string>, sub: table<string, string>, typst: table<string, string> }|nil
local math_maps = nil
---@type boolean  lvim-tex's data module was found (health reads this through M.math_available)
local math_source = false

--- Drop the built maps (a repeat setup() may have changed config.math.*.maps).
function M.invalidate_math()
    math_maps = nil
end

--- The merged math maps, built lazily.
---@return { symbols: table<string, string>, sup: table<string, string>, sub: table<string, string>, typst: table<string, string> }
local function get_math_maps()
    if math_maps ~= nil then
        return math_maps
    end
    local symbols, sup, sub = {}, {}, {}
    -- Inline require: optional cross-plugin data dependency.
    local ok, data = pcall(require, "lvim-tex.conceal.data")
    math_source = ok
    if ok then
        for k, v in pairs(data.math_symbols or {}) do
            symbols[k] = v
        end
        local scripts = data.scripts or {}
        for k, v in pairs(scripts.superscript or {}) do
            sup[k] = v
        end
        for k, v in pairs(scripts.subscript or {}) do
            sub[k] = v
        end
    end
    for k, v in pairs(config.math.inline.maps or {}) do
        symbols[k] = v
    end
    for k, v in pairs(config.math.block.maps or {}) do
        symbols[k] = v
    end
    -- The typst names, resolved ONCE against the symbol table rather than at every lookup: the
    -- alias points at a LaTeX command, and what that command renders as is the answer.
    local typst = {}
    for name, command in pairs(config.math.typst_aliases or {}) do
        local repl = symbols["\\" .. command]
        if repl ~= nil then
            typst[name] = repl
        end
    end
    math_maps = { symbols = symbols, sup = sup, sub = sub, typst = typst }
    return math_maps
end

--- Is the shared symbol source present?
---@return boolean
function M.math_available()
    get_math_maps()
    return math_source
end

--- Tokenise one line SEGMENT of math into single-char substitutions. Shared by the emitter and
--- the table-width mirror, so the two can never drift.
---@param text string   the segment (no delimiters)
---@param base integer  byte col of the segment start
---@return { s: integer, e: integer, repl: string }[]  absolute byte ranges → one glyph
local function math_tokens(text, base)
    local maps = get_math_maps()
    ---@type { s: integer, e: integer, repl: string }[]
    local out = {}
    -- Commands: \word (longest match wins by construction — %a+ is greedy).
    for s0, cmd in text:gmatch("()(\\%a+)") do
        local repl = maps.symbols[cmd]
        if repl ~= nil and fn.strchars(repl) == 1 then
            out[#out + 1] = { s = base + s0 - 1, e = base + s0 - 1 + #cmd, repl = repl }
        end
    end
    -- Scripts: ^x / _x and ^{x} / _{x} with a SINGLE mappable char; anything longer is the
    -- ceiling and stays raw.
    for s0, script, ch in text:gmatch("()([%^_])(%w)") do
        local map = script == "^" and maps.sup or maps.sub
        local repl = map[ch]
        if repl ~= nil then
            out[#out + 1] = { s = base + s0 - 1, e = base + s0 + 1, repl = repl }
        end
    end
    for s0, script, ch, e0 in text:gmatch("()([%^_]){(%w)}()") do
        local map = script == "^" and maps.sup or maps.sub
        local repl = map[ch]
        if repl ~= nil then
            out[#out + 1] = { s = base + s0 - 1, e = base + e0 - 1, repl = repl }
        end
    end
    return out
end

-- ── tables ───────────────────────────────────────────────────────────────────

---@type table<string, string>  an emphasis node → what the box paints it with: the groups the
--- runtime's own highlight query gives the same text in the buffer
local EMPHASIS_HL = {
    emphasis = "@markup.italic",
    strong_emphasis = "@markup.strong",
    strikethrough = "@markup.strikethrough",
}
--
-- THE WIDTH TRAP, addressed head on: by paint time the inline layer has already concealed link
-- syntax, turned backticks into padding and inserted icons — a column measured on RAW text is
-- wrong by the full URL per link cell. Every cell is therefore measured as RENDERED width:
-- display width of its text, minus every concealed interval (merged, so overlapping conceals
-- count once), plus every inline insertion anchored OUTSIDE a concealed interval (one anchored
-- inside is hidden with it — the heading-icon lesson). `strdisplaywidth` throughout, so `≥`,
-- Cyrillic and CJK measure as cells, never bytes. The fixture cross-pins this arithmetic
-- against the real collect() ops for the same cells.

--- A link icon's inline insertion for the measuring mirror: the cells the emitter draws (two for an
--- lvim-icons image) and the text a wrapped cell shows instead — the glyph, padded to those same cells,
--- so a wrapped cell and an unwrapped one keep the same column widths.
---@param col integer
---@param icon string
---@return { col: integer, width: integer, text: string }
local function icon_insert(col, icon)
    local width = highlights.icon_width(icon, "LvimRenderLink")
    return { col = col, width = width, text = icon .. string.rep(" ", width - fn.strdisplaywidth(icon)) }
end

--- The inline-layer adjustments for one buffer ROW: merged conceal intervals (with their
--- replacement widths) and inline insertions, mirroring exactly what the emitters produce.
---@param ctx LvimRenderWalkCtx
---@param ichild vim.treesitter.LanguageTree  the inline injection child
---@param iq vim.treesitter.Query
---@param row integer
---@return { s: integer, e: integer, repl: integer, rtext: string? }[] intervals  byte-col
---   ranges, merged; `rtext` is the replacement text where the range shows one
---@return { col: integer, width: integer }[] inserts
---@return integer[] code_pipes  byte columns of the backslash of every `\\|` inside a code span
---@return { s: integer, e: integer, hl: string }[] styles  what the box paints each span with
local function row_adjustments(ctx, ichild, iq, row)
    ---@type { s: integer, e: integer, repl: integer, rtext: string? }[]
    local raw = {}
    ---@type { col: integer, width: integer }[]
    local inserts = {}
    ---@type integer[]
    local code_pipes = {}
    ---@type { s: integer, e: integer, hl: string }[]
    local styles = {}
    local fconf = ctx.fconf

    -- Every inline tree touching the row: table cells are separate injection regions, and a
    -- single-root shortcut missed them (caught by the fixture's ops cross-pin).
    ---@type TSNode[]
    local roots = {}
    for _, tree in pairs(ichild:trees()) do
        local ir = tree:root()
        local isr, _, ier = ir:range()
        if row >= isr and row <= ier then
            roots[#roots + 1] = ir
        end
    end

    for _, iroot in ipairs(roots) do
        for id, node in iq:iter_captures(iroot, ctx.buf, row, row + 1) do
            local name = iq.captures[id]
            local sr, sc, er, ec = node:range()
            if sr == row and er == row then
                if name == "code" and fconf.inline_code ~= nil and fconf.inline_code.enabled then
                    styles[#styles + 1] = { s = sc, e = ec, hl = "LvimRenderCodeInline" }
                    -- GFM unescapes `\|` inside a table's code span: the pipe needs the backslash to
                    -- stay in the cell, and the reader sees the pipe alone.
                    local code_line = line_at(ctx, row)
                    local from = sc + 1
                    while true do
                        local at = code_line:find("\\|", from, true)
                        if at == nil or at >= ec then
                            break
                        end
                        code_pipes[#code_pipes + 1] = at - 1
                        raw[#raw + 1] = { s = at - 1, e = at, repl = 0 }
                        from = at + 2
                    end
                    for child in node:iter_children() do
                        if child:type() == "code_span_delimiter" then
                            local _, dc, _, dec = child:range()
                            raw[#raw + 1] = {
                                s = dc,
                                e = dec,
                                repl = fconf.inline_code.pad == "" and 0 or 1,
                                rtext = fconf.inline_code.pad,
                            }
                        end
                    end
                elseif name == "emphasis" and fconf.emphasis ~= nil and fconf.emphasis.enabled then
                    local emphasis_hl = EMPHASIS_HL[node:type()]
                    if emphasis_hl ~= nil then
                        styles[#styles + 1] = { s = sc, e = ec, hl = emphasis_hl }
                    end
                    for child in node:iter_children() do
                        if child:type() == "emphasis_delimiter" then
                            local _, dc, _, dec = child:range()
                            raw[#raw + 1] = { s = dc, e = dec, repl = 0 }
                        end
                    end
                elseif
                    (name == "link" or name == "image" or name == "link_shortcut")
                    and fconf.links ~= nil
                    and fconf.links.enabled
                then
                    ---@type TSNode|nil
                    local label = nil
                    for child in node:iter_children() do
                        local kind = child:type()
                        if kind == "link_text" or kind == "image_description" then
                            label = child
                        end
                    end
                    if label ~= nil then
                        local _, lsc, _, lec = label:range()
                        if name ~= "link_shortcut" then
                            styles[#styles + 1] = { s = sc, e = ec, hl = "LvimRenderLink" }
                        end
                        -- Shortcut "links" (`[word]` — checkboxes, callout tokens, plain brackets)
                        -- get NO ops of ours, but the RUNTIME query conceals their brackets, so the
                        -- width arithmetic must count them all the same.
                        if fconf.links.conceal or name == "link_shortcut" then
                            raw[#raw + 1] = { s = sc, e = lsc, repl = 0 }
                            raw[#raw + 1] = { s = lec, e = ec, repl = 0 }
                        end
                        if name == "link_shortcut" then
                            -- A WIKILINK (outer brackets around the shortcut) mirrors the
                            -- emitter: outer pair + `target|` conceal + the wiki icon. An
                            -- embed's inner shortcut belongs to the image emitter (same parent
                            -- guard as there).
                            local parent = node:parent()
                            local wiki_line = line_at(ctx, row)
                            if
                                (parent == nil or parent:type() ~= "image_description")
                                and wiki_line:sub(sc, sc) == "["
                                and wiki_line:sub(ec + 1, ec + 1) == "]"
                                and fconf.links.conceal
                            then
                                raw[#raw + 1] = { s = sc - 1, e = sc, repl = 0 }
                                raw[#raw + 1] = { s = ec, e = ec + 1, repl = 0 }
                                local wtext = wiki_line:sub(lsc + 1, lec)
                                local pipe = wtext:find("|", 1, true)
                                if pipe ~= nil then
                                    raw[#raw + 1] = { s = lsc, e = lsc + pipe, repl = 0 }
                                end
                                if fconf.links.icons.wiki ~= "" then
                                    inserts[#inserts + 1] =
                                        icon_insert(pipe ~= nil and (lsc + pipe) or lsc, fconf.links.icons.wiki)
                                end
                            end
                        else
                            local icon = name == "image" and fconf.links.icons.image or fconf.links.icons.link
                            if icon ~= "" then
                                inserts[#inserts + 1] = icon_insert(lsc, icon)
                            end
                        end
                    end
                elseif name == "entity" and fconf.entities ~= nil and fconf.entities.enabled then
                    local ename = ts.get_node_text(node, ctx.buf):match("^&(%w+);$")
                    local glyph = ename ~= nil and (fconf.entities.extra[ename] or entities[ename]) or nil
                    if glyph ~= nil and fn.strchars(glyph) == 1 then
                        raw[#raw + 1] = { s = sc, e = ec, repl = fn.strdisplaywidth(glyph), rtext = glyph }
                    end
                elseif name == "math" and config.math.inline.enabled then
                    ---@type TSNode[]
                    local delims = {}
                    for child in node:iter_children() do
                        if child:type() == "latex_span_delimiter" then
                            delims[#delims + 1] = child
                        end
                    end
                    if #delims >= 2 then
                        local _, d1s, _, d1e = delims[1]:range()
                        local _, d2s, _, d2e = delims[#delims]:range()
                        raw[#raw + 1] = { s = d1s, e = d1e, repl = 0 }
                        raw[#raw + 1] = { s = d2s, e = d2e, repl = 0 }
                        local mline = line_at(ctx, row)
                        for _, t in ipairs(math_tokens(mline:sub(d1e + 1, d2s), d1e)) do
                            raw[#raw + 1] = { s = t.s, e = t.e, repl = fn.strdisplaywidth(t.repl), rtext = t.repl }
                        end
                    end
                elseif name == "html" and fconf.html ~= nil and fconf.html.enabled then
                    local close = select(1, html_pair(node, ctx.buf))
                    if close ~= nil then
                        local csr2, csc2, _, cec2 = close:range()
                        raw[#raw + 1] = { s = sc, e = ec, repl = 0 }
                        if csr2 == row then
                            raw[#raw + 1] = { s = csc2, e = cec2, repl = 0 }
                        end
                    end
                elseif name == "autolink" and fconf.links ~= nil and fconf.links.enabled then
                    raw[#raw + 1] = { s = sc, e = sc + 1, repl = 0 }
                    raw[#raw + 1] = { s = ec - 1, e = ec, repl = 0 }
                    if fconf.links.icons.auto ~= "" then
                        inserts[#inserts + 1] = icon_insert(sc + 1, fconf.links.icons.auto)
                    end
                elseif name == "escape" and fconf.escapes ~= nil and fconf.escapes.enabled then
                    raw[#raw + 1] = { s = sc, e = sc + 1, repl = 0 }
                end
            end
        end
    end

    -- The grammarless scans, mirrored: `==mark==` loses its four cells, `:emoji:` collapses to
    -- one double-width char. Protected by the code/math/autolink ranges already collected.
    do
        local line = line_at(ctx, row)
        local function scan_protected(s0, e0)
            for _, iv in ipairs(raw) do
                if s0 < iv.e and e0 > iv.s then
                    return true
                end
            end
            return false
        end
        if fconf.mark ~= nil and fconf.mark.enabled then
            for s0, _, e0 in line:gmatch("()==([^=]+)==()") do
                if not scan_protected(s0 - 1, e0 - 1) then
                    styles[#styles + 1] = { s = s0 - 1, e = e0 - 1, hl = "LvimRenderMark" }
                    raw[#raw + 1] = { s = s0 - 1, e = s0 + 1, repl = 0 }
                    raw[#raw + 1] = { s = e0 - 3, e = e0 - 1, repl = 0 }
                end
            end
        end
        if fconf.emoji ~= nil and fconf.emoji.enabled then
            for s0, ename, e0 in line:gmatch("():([%w_%+%-]+):()") do
                local glyph = fconf.emoji.extra[ename] or emoji[ename]
                if glyph ~= nil and fn.strchars(glyph) == 1 and not scan_protected(s0 - 1, e0 - 1) then
                    raw[#raw + 1] = { s = s0 - 1, e = e0 - 1, repl = fn.strdisplaywidth(glyph), rtext = glyph }
                end
            end
        end
    end

    table.sort(raw, function(a, b)
        return a.s < b.s
    end)
    ---@type { s: integer, e: integer, repl: integer, rtext: string? }[]
    local merged = {}
    for _, iv in ipairs(raw) do
        local last = merged[#merged]
        if last ~= nil and iv.s < last.e then
            -- Overlapping conceals collapse into one displayed region; the widest wins, the
            -- replacement chars stack at most once each.
            last.e = math.max(last.e, iv.e)
            last.repl = math.max(last.repl, iv.repl)
            last.rtext = last.rtext or iv.rtext
        else
            merged[#merged + 1] = { s = iv.s, e = iv.e, repl = iv.repl, rtext = iv.rtext }
        end
    end
    return merged, inserts, code_pipes, styles
end

--- The rendered TEXT of one single-row span: the source with every concealed interval replaced by
--- what it conceals TO and every inline insertion put where it lands. The same data `span_width`
--- measures, assembled instead of counted — so a wrapped cell shows `󰌷 label`, exactly what the
--- unwrapped one shows, and never the raw `[label](url)`.
---@param line string
---@param scol integer  0-based byte start
---@param ecol integer  0-based byte end (exclusive)
---@param intervals { s: integer, e: integer, repl: integer, rtext: string? }[]
---@param inserts { col: integer, width: integer, text: string? }[]
---@param styles { s: integer, e: integer, hl: string }[]|nil
---@return string text
---@return table<integer, string>|nil paint  1-based character of `text` → its highlight
local function span_text(line, scol, ecol, intervals, inserts, styles)
    ---@type string[]
    local out = {}
    local col = scol
    ---@type table<integer, string>|nil
    local paint = nil
    local count = 0
    --- Append a piece of rendered text, painted with the style the source column falls under.
    ---@param piece string
    ---@param at integer  the source byte column it stands for
    local function put(piece, at)
        out[#out + 1] = piece
        local chars = fn.strchars(piece)
        local hl = nil
        for _, style in ipairs(styles or {}) do
            if at >= style.s and at < style.e then
                hl = style.hl
            end
        end
        if hl ~= nil then
            paint = paint or {}
            for i = count + 1, count + chars do
                paint[i] = hl
            end
        end
        count = count + chars
    end
    while col < ecol do
        local hit = nil
        for _, iv in ipairs(intervals) do
            if iv.s == col and iv.e > col then
                hit = iv
                break
            end
        end
        for _, ins in ipairs(inserts) do
            if ins.col == col and ins.text ~= nil then
                put(ins.text, col)
            end
        end
        if hit ~= nil then
            put(hit.rtext or "", col)
            col = math.min(hit.e, ecol)
        else
            -- One CHARACTER at a time, not one byte: a Cyrillic or CJK character is several bytes
            -- and slicing it in half would produce mojibake in the box. The index is taken in
            -- utf-32 (a character count) — in "utf-8" it is a byte count and the step is always one
            -- byte, which only worked because the pieces were concatenated straight back.
            local nxt = vim.str_utfindex(line, "utf-32", col, false)
            local step = vim.str_byteindex(line, "utf-32", nxt + 1, false) - col
            put(line:sub(col + 1, col + math.max(step, 1)), col)
            col = col + math.max(step, 1)
        end
    end
    return table.concat(out), paint
end
M._span_text = span_text

--- Split `text` into lines no wider than `width` display cells, breaking at spaces where it can
--- and mid-word only when a single word does not fit at all. Returns at least one line.
---@param text string
---@param width integer
---@param track boolean|nil  also say where each piece of a line came from in `text`
---@return string[] lines
---@return { at: integer, src: integer, len: integer }[][]|nil places  per line, its pieces: `at` is
---   the 0-based character in the line, `src` the 1-based character in `text`
local function wrap_text(text, width, track)
    if width < 1 then
        return { text }
    end
    ---@type string[]
    local lines, current = {}, ""
    ---@type { at: integer, src: integer, len: integer }[][]
    local places, pieces = {}, {}
    local function flush()
        lines[#lines + 1] = current
        places[#lines] = pieces
        current, pieces = "", {}
    end
    for start, word in text:gmatch("()(%S+)") do
        local src = track and (fn.strchars(text:sub(1, start - 1)) + 1) or 0
        local candidate = current == "" and word or (current .. " " .. word)
        if fn.strdisplaywidth(candidate) <= width then
            if track then
                local at = current == "" and 0 or (fn.strchars(current) + 1)
                pieces[#pieces + 1] = { at = at, src = src, len = fn.strchars(word) }
            end
            current = candidate
        else
            if current ~= "" then
                flush()
            end
            -- A word longer than the column is cut at the last character that still fits, and the
            -- remainder continues on the next line — the alternative is a box that silently grows.
            while fn.strdisplaywidth(word) > width do
                local take = width
                while take > 0 and fn.strdisplaywidth(fn.strcharpart(word, 0, take)) > width do
                    take = take - 1
                end
                current = fn.strcharpart(word, 0, take)
                if track then
                    pieces[#pieces + 1] = { at = 0, src = src, len = take }
                    src = src + take
                end
                flush()
                word = fn.strcharpart(word, take)
            end
            current = word
            if track then
                pieces[#pieces + 1] = { at = 0, src = src, len = fn.strchars(word) }
            end
        end
    end
    if current ~= "" or #lines == 0 then
        flush()
    end
    return lines, track and places or nil
end

--- Rendered display width of one single-row span, given its row's adjustments.
---@param line string
---@param scol integer
---@param ecol integer
---@param intervals { s: integer, e: integer, repl: integer }[]
---@param inserts { col: integer, width: integer }[]
---@return integer
local function span_width(line, scol, ecol, intervals, inserts)
    local width = fn.strdisplaywidth(line:sub(scol + 1, ecol))
    for _, iv in ipairs(intervals) do
        local s, e = math.max(iv.s, scol), math.min(iv.e, ecol)
        if s < e then
            width = width - fn.strdisplaywidth(line:sub(s + 1, e)) + iv.repl
        end
    end
    for _, ins in ipairs(inserts) do
        if ins.col >= scol and ins.col < ecol then
            local hidden = false
            for _, iv in ipairs(intervals) do
                if ins.col > iv.s and ins.col < iv.e then
                    hidden = true
                end
            end
            if not hidden then
                width = width + ins.width
            end
        end
    end
    return width
end

--- One horizontal border line: left + ─(width+2) + mid + … + right, as virt chunks.
---@param borders LvimRenderTableBorders
---@param cols integer[]
---@param left string
---@param mid string
---@param right string
---@return [string, string][]
local function border_line(borders, cols, left, mid, right)
    local parts = { left }
    for i, w in ipairs(cols) do
        parts[#parts + 1] = borders.horizontal:rep(w + 2)
        parts[#parts + 1] = i < #cols and mid or right
    end
    return { { table.concat(parts), "LvimRenderTableBorder" } }
end

--- Shrink the columns until the assembled box fits `avail`, then split every cell across as many
--- lines as its column now needs. WHY SHRINK THE WIDEST: taking a cell from the widest column
--- costs the least readability per cell removed, and it converges on columns of similar width
--- rather than starving one of them. `min_col` is the floor — below it a column holds nothing.
---@param info LvimRenderTableInfo
---@param avail integer
---@param tconf LvimRenderTablesConfig
---@return LvimRenderTableFit|nil
local function fit_layout(info, avail, tconf)
    local cols = {}
    for i, w in ipairs(info.cols) do
        cols[i] = w
    end
    if #cols == 0 then
        return nil
    end
    -- The width is MEASURED off the border this very renderer draws, never recomputed from a
    -- formula: an arithmetic that drifts from the drawing by one cell is a box that wraps.
    local function box_width()
        return fn.strdisplaywidth(
            border_line(tconf.borders, cols, tconf.borders.top_left, tconf.borders.top_mid, tconf.borders.top_right)[1][1]
        )
    end
    local total = box_width()
    local overflow = false
    while total > avail do
        local widest, at = 0, nil
        for i, w in ipairs(cols) do
            if w > widest then
                widest, at = w, i
            end
        end
        -- Every column is at the floor and the box still does not fit: no shrinking can seat this
        -- table. Pipes in the source line would be torn apart by 'wrap', so it stays a box, with
        -- columns wide enough to read, cut at the window's edge under a visible marker. The
        -- columns past the edge are in the editor (`:LvimRender table`).
        if at == nil or widest <= tconf.min_col then
            overflow = true
            local readable = math.max(tconf.overflow_col or 12, tconf.min_col)
            for i, w in ipairs(info.cols) do
                cols[i] = math.min(w, readable)
            end
            total = box_width()
            break
        end
        cols[at] = cols[at] - 1
        total = box_width()
    end

    ---@type table<integer, string[][]>
    local rows = {}
    ---@type table<integer, table>
    local places = {}
    for offset, texts in pairs(info.text) do
        local cells = {}
        local row_places = {}
        local paints = info.paint[offset] or {}
        for i = 1, #cols do
            cells[i], row_places[i] = wrap_text(texts[i] or "", cols[i], paints[i] ~= nil)
        end
        rows[offset] = cells
        places[offset] = row_places
    end
    return { cols = cols, rows = rows, places = places, total = total, overflow = overflow, avail = avail }
end

---@class LvimRenderTableInfo
---@field gen integer
---@field degraded boolean       too many rows to measure: no box and no padding, in any window
---@field cols integer[]           column widths (rendered cells, the widest wins)
---@field aligns ("left"|"center"|"right")[]
---@field cells table<integer, integer[]>  row offset from table start → that row's cell widths
---@field total integer            the assembled box width
---@field text table<integer, string[]>  row offset → that row's RENDERED cell texts, kept only
---   when the box may have to be re-laid out narrower (the wrapped mode below)
---@field paint table<integer, table<integer, table<integer, string>>>  row offset → column → that
---   cell's character → its highlight; absent for a cell with no styled text
---@field code_pipes table<integer, integer[]>  row offset → the backslash of each `\\|` in a code span
---@field fits table<integer, LvimRenderTableFit>  window → the WRAPPED layout: columns shrunk to the
---   window and each cell split across as many lines as it needs. The analysis proper is
---   window-independent and cached per edit; this one is not, and is rebuilt when the text area's
---   width differs from the one it was computed for

---@class LvimRenderTableFit
---@field cols integer[]
---@field rows table<integer, string[][]>  row offset → column → that cell's lines
---@field places table<integer, table>  row offset → column → where each line's pieces came from
---@field total integer
---@field overflow boolean  the box is wider than the window and is cut at its edge
---@field avail integer  the width this layout was computed for

--- Analyse a table: every cell's RENDERED width, column maxima, alignment. Cached per buffer
--- generation — the full scan runs once per edit, not once per redraw (the 200×10 benchmark's
--- whole point).
---@param ctx LvimRenderWalkCtx
---@param node TSNode
---@param ichild vim.treesitter.LanguageTree|nil
---@param iq vim.treesitter.Query|nil
---@return LvimRenderTableInfo
local function analyze_table(ctx, node, ichild, iq)
    local st = state.get(ctx.buf)
    local tconf = ctx.fconf.tables --[[@as LvimRenderTablesConfig]]
    local sr = node:range()
    local key = tostring(sr)
    ---@type LvimRenderTableInfo|nil
    local cached = st ~= nil and st.tables[key] or nil
    if cached ~= nil and cached.gen == (st and st.generation or -1) then
        return cached
    end

    ---@type LvimRenderTableInfo
    local info = {
        gen = st and st.generation or 0,
        degraded = false,
        cols = {},
        aligns = {},
        cells = {},
        text = {},
        paint = {},
        code_pipes = {},
        fits = {},
        total = 0,
    }

    ---@type TSNode[]
    local row_nodes = {}
    ---@type TSNode|nil
    local delimiter = nil
    for child in node:iter_children() do
        local kind = child:type()
        if kind == "pipe_table_header" or kind == "pipe_table_row" then
            row_nodes[#row_nodes + 1] = child
        elseif kind == "pipe_table_delimiter_row" then
            delimiter = child
        end
    end

    if #row_nodes > tconf.max_rows then
        info.degraded = true
    else
        -- The walk's own parse is WINDOWED, but this analysis is whole-table: the injections
        -- for rows below the viewport may not exist yet (measured live: a table opened with its
        -- tail off screen cached RAW widths for the unparsed rows — 55-column links). Parse the
        -- table's own range before measuring; the cap above bounds the cost.
        do
            local sr0, _, er0 = node:range()
            local okp, parser = pcall(ts.get_parser, ctx.buf, (st and st.lang) or "markdown")
            if okp and parser ~= nil then
                parser:parse({ sr0, er0 })
            end
        end
        for _, row_node in ipairs(row_nodes) do
            local row = row_node:range()
            local line = line_at(ctx, row)
            local intervals, inserts, code_pipes, styles = {}, {}, {}, {}
            if ichild ~= nil and iq ~= nil then
                intervals, inserts, code_pipes, styles = row_adjustments(ctx, ichild, iq, row)
            end
            info.code_pipes[row - sr] = code_pipes
            local paints = {}
            local widths, texts = {}, {}
            local col_index = 0
            for cell in row_node:iter_children() do
                if cell:type() == "pipe_table_cell" then
                    col_index = col_index + 1
                    local _, sc, _, ec = cell:range()
                    -- TRIMMED content: a manually space-padded source table must reflow to
                    -- content-sized columns (the emitter conceals the trailing run), or the raw
                    -- padding would inflate every column it touches.
                    local cell_text = line:sub(sc + 1, ec)
                    local content_len = #(cell_text:gsub("%s+$", ""))
                    local w = span_width(line, sc, sc + content_len, intervals, inserts)
                    widths[col_index] = w
                    texts[col_index], paints[col_index] =
                        span_text(line, sc, sc + content_len, intervals, inserts, styles)
                    info.cols[col_index] = math.max(info.cols[col_index] or tconf.min_col, w)
                end
            end
            info.cells[row - sr] = widths
            info.text[row - sr] = texts
            info.paint[row - sr] = paints
        end
        if delimiter ~= nil then
            local col_index = 0
            for cell in delimiter:iter_children() do
                if cell:type() == "pipe_table_delimiter_cell" then
                    col_index = col_index + 1
                    local has_left, has_right = false, false
                    for mark in cell:iter_children() do
                        local kind = mark:type()
                        if kind == "pipe_table_align_left" then
                            has_left = true
                        elseif kind == "pipe_table_align_right" then
                            has_right = true
                        end
                    end
                    info.aligns[col_index] = (has_left and has_right) and "center" or (has_right and "right") or "left"
                end
            end
        end
        -- `max_width` is NOT applied here. It limits the in-place drawing, where the natural width
        -- is what appears on screen; a fitted box is as wide as the window whatever the cells
        -- measure, so the same limit would refuse the one layout a long cell needs (measured: 288
        -- of 1248 real tables fell to unaligned pipes that 'wrap' then tore apart).
        info.total = 1
        for _, w in ipairs(info.cols) do
            info.total = info.total + 1 + w + 1
        end
    end

    if st ~= nil then
        st.tables[key] = info
    end
    return info
end

--- One row of the wrapped box: `│ cell │ cell │`, every cell padded to its column and aligned.
---@param fit LvimRenderTableFit
---@param borders LvimRenderTableBorders
---@param cells string[][]  per column, its wrapped lines
---@param line integer      which wrapped line to draw (1 = the first)
---@param aligns ("left"|"center"|"right")[]
---@param body_hl string    the highlight for the cell TEXT (the header row differs)
---@param cursor boolean?   this is the row the cursor is on — paint it like the cursor line
---@param row_end boolean?  the last line of a table row that another row follows: underline it
---@param paints table<integer, table<integer, string>>|nil  column → character → highlight
---@param places table|nil  column → line → the pieces of that line
---@return [string, string|string[]][]
local function wrapped_row(fit, borders, cells, line, aligns, body_hl, cursor, row_end, paints, places)
    -- The BORDERS are never tinted — the mark lives in the CELLS, exactly like the header band
    -- does. A highlight drawn across the whole row would paint over the box's own glyphs and the
    -- table would lose its frame on whichever row you happen to be on.
    local border_hl = "LvimRenderTableBorder"
    if cursor then
        -- A HEADER row is already a coloured band: it raises its own tint rather than taking the
        -- editor's CursorLine, which would swap its colour instead of marking it. A body row has
        -- no colour of its own, so there the cursor line IS the mark.
        body_hl = body_hl == "LvimRenderTableHead" and "LvimRenderTableHeadCursor" or "LvimRenderTableCursor"
    end
    -- A wrapped cell's lines look like rows of their own, and an empty cell beside them says
    -- nothing. So the lines of one table row are joined by the continuation glyph, and the row's
    -- end is marked in the cells. Both are stacked on the row's own highlight, not swapped for it.
    local vertical = line > 1 and (borders.continuation or borders.vertical) or borders.vertical
    ---@type string|string[]
    local cell_hl = row_end and { body_hl, "LvimRenderTableRowEnd" } or body_hl
    --- The row's own highlight with a text style stacked on top.
    ---@param style string
    ---@return string[]
    local function styled(style)
        return row_end and { body_hl, "LvimRenderTableRowEnd", style } or { body_hl, style }
    end
    ---@type [string, string|string[]][]
    local chunks = { { vertical, border_hl } }
    for i, width in ipairs(fit.cols) do
        local text = (cells[i] or {})[line] or ""
        local slack = width - fn.strdisplaywidth(text)
        local align = aligns[i] or "left"
        local head = align == "right" and slack or align == "center" and math.floor(slack / 2) or 0
        local paint = paints and paints[i] or nil
        local pieces = paint and places and places[i] and places[i][line] or nil
        if pieces == nil then
            chunks[#chunks + 1] =
                { " " .. string.rep(" ", head) .. text .. string.rep(" ", slack - head) .. " ", cell_hl }
        else
            chunks[#chunks + 1] = { " " .. string.rep(" ", head), cell_hl }
            local chars = fn.split(text, [[\zs]])
            ---@type table<integer, string>  0-based character of this line → its style
            local line_paint = {}
            for _, piece in ipairs(pieces) do
                for j = 0, piece.len - 1 do
                    line_paint[piece.at + j] = paint[piece.src + j]
                end
            end
            local run, run_hl = {}, nil
            local function flush_run()
                if #run > 0 then
                    chunks[#chunks + 1] = { table.concat(run), run_hl and styled(run_hl) or cell_hl }
                end
                run = {}
            end
            for c, char in ipairs(chars) do
                local hl = line_paint[c - 1]
                -- The space a wrap put between two words of one span belongs to that span.
                if hl == nil and char == " " and line_paint[c - 2] == line_paint[c] then
                    hl = line_paint[c]
                end
                if hl ~= run_hl then
                    flush_run()
                    run_hl = hl
                end
                run[#run + 1] = char
            end
            flush_run()
            chunks[#chunks + 1] = { string.rep(" ", slack - head) .. " ", cell_hl }
        end
        chunks[#chunks + 1] = { vertical, border_hl }
    end
    return chunks
end

--- This window no longer draws the table at `sr` as a box. The navigation reads the record, so a
--- stale one sends j/k through rows that are on screen; a walk over it ends with it. Only the
--- current window's drawing is recorded, because the navigation only ever runs there.
---@param ctx LvimRenderWalkCtx
---@param sr integer
---@param keep integer|nil  the first hidden row this table is being drawn with now
---@return nil
local function forget_box(ctx, sr, keep)
    local st = state.get(ctx.buf)
    if st == nil or ctx.win ~= api.nvim_get_current_win() or st.boxed == nil then
        return
    end
    for _, first in ipairs({ sr, sr + 1 }) do
        if first ~= keep and st.box_start ~= nil and st.box_start[first] == sr then
            st.boxed[first] = nil
            st.box_start[first] = nil
            if st.box_active ~= nil and st.box_active.first == first then
                st.box_active = nil
            end
        end
    end
end

--- Can the row above this table carry its box? Virtual lines do not draw on a row that is hidden,
--- so the answer is no for a row that does not exist, for the last row of a table right above
--- (hidden by its own box), for a code fence under `fences = "hide"` and, in the current window,
--- for a row inside a closed fold the table is not part of. The answer was a table with no box
--- and hidden rows: nothing on screen at all.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
---@param sr integer
---@return boolean
local function anchor_is_own_row(ctx, node, sr)
    if sr == 0 then
        return true
    end
    local prev = node:prev_named_sibling()
    if prev ~= nil then
        local _, _, per, pec = prev:range()
        if (pec == 0 and per - 1 or per) == sr - 1 then
            local kind = prev:type()
            if kind == "pipe_table" then
                return true
            end
            local code = ctx.fconf.code
            if kind == "fenced_code_block" and code ~= nil and code.fences == "hide" then
                return true
            end
        end
    end
    if ctx.win == api.nvim_get_current_win() then
        return fn.foldclosed(sr) ~= -1 and fn.foldclosed(sr + 1) == -1
    end
    return false
end

--- What stands before the box in a block quote or a list item: the quote's border per `>`, spaces
--- for the indent. The box hides the rows that drew them.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
---@return [string, string][]
local function table_prefix(ctx, node)
    local sr, sc = node:range()
    if sc == 0 then
        return {}
    end
    local qconf = ctx.fconf.quotes
    local glyph = qconf ~= nil and qconf.enabled and qconf.border ~= "" and qconf.border or nil
    local head = line_at(ctx, sr):sub(1, sc)
    ---@type [string, string][]
    local chunks = {}
    local depth = 0
    for i = 1, #head do
        local c = head:sub(i, i)
        if c == ">" then
            depth = depth + 1
            chunks[#chunks + 1] = { glyph or ">", highlights.quote_group(depth) }
        else
            chunks[#chunks + 1] = { " ", "Normal" }
        end
    end
    return chunks
end

--- Cut one virtual line at `avail` cells, ending it with `marker`. Past the window's edge Neovim
--- would drop the rest without a word, and a table that loses columns has to say so.
---@param chunks [string, string|string[]][]
---@param avail integer
---@param marker string
---@return [string, string|string[]][]
local function clip_chunks(chunks, avail, marker)
    local room = avail - fn.strdisplaywidth(marker)
    ---@type [string, string|string[]][]
    local out = {}
    for _, chunk in ipairs(chunks) do
        local width = fn.strdisplaywidth(chunk[1])
        if width <= room then
            out[#out + 1] = chunk
            room = room - width
        else
            local take = room
            while take > 0 and fn.strdisplaywidth(fn.strcharpart(chunk[1], 0, take)) > room do
                take = take - 1
            end
            if take > 0 then
                out[#out + 1] = { fn.strcharpart(chunk[1], 0, take), chunk[2] }
            end
            out[#out + 1] = { marker, "LvimRenderTableBorder" }
            return out
        end
    end
    return out
end

--- Draw the table with its columns shrunk to the window and its cells wrapped. Returns false when
--- it declines, so the caller falls back to the ordinary rendering.
---
--- WHY THE WHOLE BOX IS VIRTUAL, and hangs off ONE row. Two measured facts leave no other shape:
---
---   * A range `conceal` hides a line's CHARACTERS but not its screen rows — a 94-column line in a
---     70-column window still occupies two rows with every character concealed. So the source rows
---     cannot be overlaid one-for-one: each would keep its own wrapped height and the box would
---     grow a blank row under every line of it.
---   * `conceal_lines` DOES remove a line from the display — and virtual lines attached to such a
---     row do not draw at all. So the rows are hidden with `conceal_lines` and the box hangs from
---     a row that is still there: the blank line above the table, which every table is written
---     after and which nothing else writes to.
---
--- THE CURSOR INSIDE THE TABLE PUTS THE BOX AWAY. You then edit the table's own lines, in their own
--- place, exactly as if it were never boxed — the same bargain the reveal makes for every other
--- element. Showing only the cursor's row instead was tried and is worse: the box occupies the
--- anchor row's virtual space, so the un-hidden row appears BELOW the whole box rather than at its
--- place inside it, and you edit a line detached from the table it belongs to.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
---@param info LvimRenderTableInfo
---@param fit LvimRenderTableFit
---@return boolean drawn
local function emit_table_wrapped(ctx, node, info, fit)
    local tconf = ctx.fconf.tables --[[@as LvimRenderTablesConfig]]
    local sr, _, er, ec = node:range()
    local end_row = ec == 0 and er - 1 or er

    -- The recorded span is this table's own entry, cleared and set BY THIS TABLE — never a
    -- wholesale reset per pass. The walk is windowed and runs many times per second; a reset
    -- would leave the record depending on whichever pass happened to run last, and the cursor
    -- hiding that reads it would flicker with it.
    local bst = state.get(ctx.buf)
    local is_current = ctx.win == api.nvim_get_current_win()

    -- WHERE THE BOX HANGS. Normally on the row above; where that row cannot carry it, on the
    -- table's own first row, whose text is concealed and which then reads as the blank line above
    -- the box. The hidden span starts one row later, so "the anchor is the row above the span"
    -- holds for the navigation either way.
    local own = anchor_is_own_row(ctx, node, sr)
    local anchor = own and sr or sr - 1
    local first = anchor + 1

    ---@type TSNode[]
    local rows = {}
    ---@type TSNode|nil
    local delimiter = nil
    for child in node:iter_children() do
        local kind = child:type()
        if kind == "pipe_table_header" or kind == "pipe_table_row" then
            rows[#rows + 1] = child
        elseif kind == "pipe_table_delimiter_row" then
            delimiter = child
        end
    end
    if #rows == 0 then
        forget_box(ctx, sr)
        return false
    end

    -- THE WHOLE TABLE IS CLAIMED, however little of it is on screen. Neovim draws a virtual block
    -- whose anchor has scrolled above the viewport — measured: with the anchor on line 10 and the
    -- window top at 11, rows 14..19 of a 30-line block were on screen, and Ctrl-E moved through it
    -- one row at a time. So the box needs no "fully visible" rule; what it needs is for the lane
    -- that reconciles its marks to look at every row it owns, which is what this span asks for.
    -- The row above stays in the span even under an own-row anchor: a mark the other shape left
    -- there must be reachable to be removed.
    ctx.extend = ctx.extend or { first = math.max(sr - 1, 0), last = end_row }
    ctx.extend.first = math.min(ctx.extend.first, math.max(sr - 1, 0))
    ctx.extend.last = math.max(ctx.extend.last, end_row)

    -- WHICH ROW READS AS ACTIVE. Two sources, in order: the WIDGET index when the reader is
    -- walking this table (the real cursor is parked on the displayed row above it, so there is no
    -- cursor row to read), and otherwise the real cursor's own row — it can still land inside by a
    -- search or a `:N`. Neovim draws no 'cursorline' over virtual lines either way, so the box
    -- paints its own active row or none is visible at all.
    -- The walk is the CURRENT window's: another window on this buffer shows the same table unlit.
    local active = is_current and bst ~= nil and bst.box_active or nil
    -- Only a WALKING record lights a row: nav mode "stop" parks the same record on the anchor to
    -- keep `i`/cursor-hiding working, but treats the table as one unit with no active row.
    local widget_index = (active ~= nil and active.walk and active.first == first) and active.index or nil
    local cursor = is_current and (api.nvim_win_get_cursor(ctx.win)[1] - 1) or -1

    ---@type [string, string][][]
    local lines = {}
    ---@type integer|nil  which entry of `lines` carries the active row
    local active_at = nil
    ---@type integer  the last entry of `lines` belonging to the HEADER block (0 when there is none)
    local head_last = 0
    if tconf.box then
        lines[#lines + 1] =
            border_line(tconf.borders, fit.cols, tconf.borders.top_left, tconf.borders.top_mid, tconf.borders.top_right)
    end
    --- How many screen lines a source row takes in the fitted layout.
    ---@param row_node TSNode
    ---@return integer
    local function row_height(row_node)
        local row = row_node:range()
        local height = 1
        for _, wrapped in pairs(fit.rows[row - sr] or {}) do
            height = math.max(height, #wrapped)
        end
        return height
    end
    -- The underline is for a table whose rows can be mistaken for one another. Where every body
    -- row is a single line, each line already is a row and the marks would only add noise. The
    -- header is followed by the separator and the last row by the border, so neither needs it.
    local rows_wrap = false
    for index = 2, #rows do
        rows_wrap = rows_wrap or row_height(rows[index]) > 1
    end
    for index, row_node in ipairs(rows) do
        local row = row_node:range()
        local cells = fit.rows[row - sr] or {}
        local height = row_height(row_node)
        local body_hl = (index == 1 and tconf.head) and "LvimRenderTableHead" or "Normal"
        local on_cursor = widget_index ~= nil and index == widget_index or (widget_index == nil and row == cursor)
        for line = 1, height do
            local row_end = rows_wrap and line == height and index > 1 and index < #rows
            lines[#lines + 1] = wrapped_row(
                fit,
                tconf.borders,
                cells,
                line,
                info.aligns,
                body_hl,
                on_cursor,
                row_end,
                info.paint[row - sr],
                fit.places[row - sr]
            )
            if on_cursor and active_at == nil then
                active_at = #lines
            end
        end
        if index == 1 and delimiter ~= nil then
            lines[#lines + 1] = border_line(
                tconf.borders,
                fit.cols,
                tconf.borders.mid_left,
                tconf.borders.cross,
                tconf.borders.mid_right
            )
        end
        if index == 1 then
            -- Where the header block ends: its own (possibly wrapped) rows plus the separator.
            -- The pagination below pins everything up to here, so a paged box never loses the
            -- one row that says what its columns mean.
            head_last = #lines
        end
    end
    if tconf.box then
        lines[#lines + 1] = border_line(
            tconf.borders,
            fit.cols,
            tconf.borders.bottom_left,
            tconf.borders.bottom_mid,
            tconf.borders.bottom_right
        )
    end

    -- PAGINATION. The block is one extmark's worth of virtual lines and Neovim scrolls it as part
    -- of the anchor row, which the cursor never leaves — so a table taller than the window would
    -- walk its active row straight off the bottom with nothing to scroll. A widget paginates
    -- itself: when the block does not fit, only a WINDOW of it is drawn, positioned so the active
    -- row is always inside, and walking the index is what moves that window. The borders are kept
    -- at both ends, since a box whose frame scrolls away stops reading as a box.
    --
    -- ONLY WHILE IT IS BEING WALKED. A box nobody is walking is drawn WHOLE however tall it is:
    -- its rows scroll with the buffer like any other virtual lines, so paginating one would do
    -- nothing but cut its last rows off the document (measured — a 34-row table read as ending at
    -- "Nginx"). The window is a navigation aid, not a rendering limit.
    -- The UNPAGINATED height is recorded for the engine: entering a walk only scrolls the view
    -- when the block genuinely needs more room than the window has under the parked row, and
    -- that question is answered here, where the block is assembled.
    if bst ~= nil and is_current then
        bst.box_lines = bst.box_lines or {}
        bst.box_lines[first] = #lines
    end

    local tarea = api.nvim_win_get_height(ctx.win)
        - (api.nvim_get_option_value("winbar", { win = ctx.win }) ~= "" and 1 or 0)
    local budget = math.max(3, (active ~= nil and active.avail) or (tarea - 3))
    -- A cursor standing on a hidden row needs the same window: a search or a `:N` lands there, and
    -- Neovim shows only the tail of a virtual block taller than the window (measured: `/v90` with
    -- rows 102+ on screen). With the block paged around that row, the hit is on screen.
    local cursor_inside = cursor >= first and cursor <= end_row
    if (widget_index ~= nil or cursor_inside) and #lines > budget then
        -- THE HEADER IS PINNED, never paged. Paging from the top of the box walked the window
        -- straight past the header row while keeping the separator under it, so the band read as
        -- empty — the reader's own report, and the extmark dump showed the row simply absent from
        -- the emitted lines. A table whose columns are unnamed is unreadable; the header costs a
        -- couple of rows and buys the whole box its meaning, exactly as a frozen header does.
        local pinned = math.max(0, head_last - (tconf.box and 1 or 0))
        local body_first = (tconf.box and 2 or 1) + pinned
        local body_last = tconf.box and (#lines - 1) or #lines
        local room = math.max(1, budget - (tconf.box and 2 or 0) - pinned)
        -- THE PAGE FOLLOWS THE ACTIVE ROW the way a viewport follows a cursor: it stands still
        -- while the row moves inside it and slides by exactly the overshoot when the row would
        -- leave it. Centring the row instead moved the whole page on every step, and — worse —
        -- required half a page of room ABOVE the row to show it at all, which is what forced the
        -- old entry to scroll the reader's window. With the page following, the first row is
        -- visible the moment one body line is, so entry costs at most a two-line slide.
        local first = math.max(body_first, math.min(active ~= nil and active.page or body_first, body_last - room + 1))
        -- An active row INSIDE the pinned header is always on screen, so it never moves the page.
        if active_at ~= nil and active_at >= body_first then
            if active_at < first then
                first = active_at
            elseif active_at > first + room - 1 then
                first = active_at - room + 1
            end
        end
        if active ~= nil then
            active.page = first
        end
        ---@type [string, string][][]
        local paged = {}
        if tconf.box then
            paged[#paged + 1] = lines[1]
        end
        for i = (tconf.box and 2 or 1), head_last do
            paged[#paged + 1] = lines[i]
        end
        for i = first, math.min(first + room - 1, body_last) do
            paged[#paged + 1] = lines[i]
        end
        if tconf.box then
            paged[#paged + 1] = lines[#lines]
        end
        lines = paged
    end

    local prefix = table_prefix(ctx, node)
    for i, chunks in ipairs(lines) do
        if fit.overflow then
            chunks = clip_chunks(chunks, fit.avail, tconf.borders.overflow or "\u{f0142}")
        end
        if #prefix > 0 then
            local joined = vim.list_extend({}, prefix)
            chunks = vim.list_extend(joined, chunks)
        end
        lines[i] = chunks
    end

    op(ctx, anchor, 0, { virt_lines = lines })
    if own then
        op(ctx, sr, 0, { end_col = #line_at(ctx, sr), conceal = "" })
        ctx.skip_rows[sr] = true
    end
    -- Its rows are hidden, so the hardware cursor standing in them has nothing to stand ON: the
    -- engine reads this span and hides it while the cursor is inside (the box paints the active
    -- row itself, which is what you actually navigate by). The ROW COUNT rides along, because the
    -- widget index needs to know where the table ends and the buffer resumes.
    if bst ~= nil and is_current then
        forget_box(ctx, sr, first)
        bst.boxed = bst.boxed or {}
        bst.boxed[first] = end_row
        bst.box_rows = bst.box_rows or {}
        bst.box_rows[first] = #rows
        bst.box_start = bst.box_start or {}
        bst.box_start[first] = sr
    end
    for row = first, end_row do
        op(ctx, row, 0, { conceal_lines = "" })
        -- The rows belong to the box: the inline pass would otherwise decorate text that is not
        -- on screen, and the cell text the box draws already carries those icons (`span_text`).
        ctx.skip_rows[row] = true
    end
    return true
end

---@param ctx LvimRenderWalkCtx
---@param node TSNode
---@param ichild vim.treesitter.LanguageTree|nil
---@param iq vim.treesitter.Query|nil
local function emit_table(ctx, node, ichild, iq)
    local tconf = ctx.fconf.tables
    if tconf == nil or not tconf.enabled then
        return
    end
    local sr, _, er, ec = node:range()
    local end_row = ec == 0 and er - 1 or er

    local info = analyze_table(ctx, node, ichild, iq)

    -- The wrapped layout depends on the WINDOW, and the analysis above is cached per EDIT, so it
    -- cannot live in there: computed once per width instead, and rebuilt when the width changes.
    -- (It was cached with the analysis at first, and picked up a text width measured before the
    -- gutter existed — 79 instead of 72 — which stuck for the rest of the generation and drew a
    -- box seven cells too wide. The width is part of the key now, so a resize re-lays it out too.)
    ---@type LvimRenderTableFit|nil
    local fit = nil
    if not info.degraded and tconf.wrap_cells and vim.wo[ctx.win].wrap then
        local _, prefix_col = node:range()
        local avail = text_width(ctx) - prefix_col
        fit = info.fits[ctx.win]
        if fit == nil or fit.avail ~= avail then
            -- ALWAYS, under a wrapping window — not only when the natural box is too wide. The
            -- ordinary rendering pads the cells INSIDE the source line, so the line keeps its own
            -- length: a 94-column row still needs two screen rows in a 111-column window even
            -- though the box it draws is only 91 wide (measured). Under 'wrap' there is no way to
            -- stop that from a decoration, so the box takes over the drawing entirely and the
            -- source rows are hidden. `fit_layout` shrinks nothing when the columns already fit,
            -- so a table that was fine stays exactly as wide as it was.
            fit = fit_layout(info, avail, tconf)
            info.fits[ctx.win] = fit
        end
    else
        info.fits[ctx.win] = nil
        forget_box(ctx, sr)
    end

    -- THE WRAPPED BOX. A table too wide for a wrapping window is re-laid out narrower, with each
    -- cell split across as many lines as its column needs — so the box always fits and 'wrap'
    -- never touches it. ('wrap' is a WINDOW option; there is no per-line wrapping in Neovim, so
    -- fitting the box is the only way to keep a wrapped document and an intact table together.)
    --
    -- It is drawn WHOLE as virtual lines, because a wrapped cell needs more screen rows than its
    -- source row has. Anchored on the table's FIRST row, whose own text is concealed and whose
    -- cells the top border overlays; every following row is hidden with `conceal_lines`. That
    -- order is forced, not chosen: virtual lines attached to a `conceal_lines` row do not draw at
    -- all (measured), so the anchor must be a row that is still there.
    -- THE BOX IS TRIED BEFORE THE REVEAL, and that order is the point. Entering insert reveals the
    -- element under the cursor everywhere else, because there you edit the buffer's own text — but
    -- a boxed table is NOT edited in the buffer: its rows are hidden and the editor
    -- (`:LvimRender table`) is where its cells are changed. Revealing it would tear the box apart
    -- for an edit that does not happen there. `tables_box_reveal` restores the old behaviour for
    -- anyone who wants it.
    local box_first = not config.tables_box_reveal
    if box_first and fit ~= nil and emit_table_wrapped(ctx, node, info, fit) then
        return
    end

    -- Whole-element reveal, and the reveal SPAN grows to the whole table so the inline pass
    -- (which runs after the block pass) reveals the cell contents too — a table is one element,
    -- half a box is unreadable.
    if ctx.reveal ~= nil and sr <= ctx.reveal.last and end_row >= ctx.reveal.first then
        revealed(ctx, sr, end_row)
        ctx.reveal.first = math.min(ctx.reveal.first, sr)
        ctx.reveal.last = math.max(ctx.reveal.last, end_row)
        return
    end

    if fit ~= nil then
        if emit_table_wrapped(ctx, node, info, fit) then
            return
        end
        -- The box could not be put up (no rows to draw). Under 'wrap' the in-place rendering is
        -- not an alternative — it pads INSIDE the source line, which then wraps and comes apart —
        -- so the table is left as its own plain text.
        return
    end

    -- The degrade rule includes the live window: a box wider than the text area cannot draw.
    local degraded = info.degraded or info.total > tconf.max_width or info.total > text_width(ctx)

    for child in node:iter_children() do
        local kind = child:type()
        local row = child:range()
        if row >= ctx.first and row <= ctx.last then
            if kind == "pipe_table_delimiter_row" then
                if degraded then
                    -- Styled in place: every `-`/`:` cell overlaid by the horizontal glyph at
                    -- its OWN width, pipes concealed to the vertical glyph — borders aligned to
                    -- the text as written.
                    for cell in child:iter_children() do
                        if cell:type() == "pipe_table_delimiter_cell" then
                            local _, csc, _, cec = cell:range()
                            op(ctx, row, csc, {
                                virt_text = { { tconf.borders.horizontal:rep(cec - csc), "LvimRenderTableBorder" } },
                                virt_text_pos = "overlay",
                                hl_mode = "combine",
                            })
                        end
                    end
                    for pipe in child:iter_children() do
                        if not pipe:named() and pipe:type() == "|" then
                            local _, pc = pipe:range()
                            op(ctx, row, pc, {
                                end_col = pc + 1,
                                conceal = tconf.borders.vertical,
                                hl_group = "LvimRenderTableBorder",
                            })
                        end
                    end
                else
                    -- The raw delimiter text vanishes whole (a manually padded source row can be
                    -- longer than the drawn line, and its tail would peek out past an overlay);
                    -- the drawn junction line floats over the collapsed row.
                    op(ctx, row, 0, { end_col = #line_at(ctx, row), conceal = "" })
                    op(ctx, row, 0, {
                        virt_text = border_line(
                            tconf.borders,
                            info.cols,
                            tconf.borders.mid_left,
                            tconf.borders.cross,
                            tconf.borders.mid_right
                        ),
                        virt_text_pos = "overlay",
                        hl_mode = "combine",
                    })
                end
            elseif kind == "pipe_table_header" or kind == "pipe_table_row" then
                if kind == "pipe_table_header" and tconf.head and not degraded then
                    op(ctx, row, 0, {
                        end_row = row + 1,
                        end_col = 0,
                        hl_group = "LvimRenderTableHead",
                        hl_eol = false,
                        hl_mode = "combine",
                        priority = config.priorities.band,
                    })
                end
                -- Pipes become the vertical border glyph via CONCEAL, never an overlay: an
                -- overlay anchored at the same byte as an inline pad paints over the pad and
                -- leaves the raw pipe beside it (measured on a manually padded source table).
                for _, col in ipairs(info.code_pipes[row - sr] or {}) do
                    op(ctx, row, col, { end_col = col + 1, conceal = "" })
                end
                local pipes = {}
                for pipe in child:iter_children() do
                    if not pipe:named() and pipe:type() == "|" then
                        local _, pc = pipe:range()
                        pipes[#pipes + 1] = pc
                        op(ctx, row, pc, {
                            end_col = pc + 1,
                            conceal = tconf.borders.vertical,
                            hl_group = "LvimRenderTableBorder",
                        })
                    end
                end
                if not degraded then
                    -- Cell padding to the column width, distributed by the column's alignment.
                    -- The pad targets the ABSOLUTE distance between pipes (1 leading space +
                    -- column width + 1 trailing space), so a source row written without the
                    -- cosmetic spaces still lines up.
                    local widths = info.cells[row - sr] or {}
                    local col_index = 0
                    for cell in child:iter_children() do
                        if cell:type() == "pipe_table_cell" then
                            col_index = col_index + 1
                            local _, csc, _, cec = cell:range()
                            -- The source's own trailing padding vanishes; the box pads instead.
                            local cell_text = line_at(ctx, row):sub(csc + 1, cec)
                            local content_end = csc + #(cell_text:gsub("%s+$", ""))
                            if cec > content_end then
                                op(ctx, row, content_end, { end_col = cec, conceal = "" })
                            end
                            local target = info.cols[col_index] or tconf.min_col
                            local lead = csc - (pipes[col_index] or 0) - 1
                            local pad = (1 + target + 1) - lead - (widths[col_index] or 0)
                            if pad > 0 then
                                local align = info.aligns[col_index] or "left"
                                local head_pad = align == "right" and pad - 1
                                    or align == "center" and math.floor((pad - 1) / 2)
                                    or 0
                                local tail_pad = pad - head_pad
                                if head_pad > 0 then
                                    op(ctx, row, csc, {
                                        virt_text = { { string.rep(" ", head_pad), "LvimRenderTableBorder" } },
                                        virt_text_pos = "inline",
                                    })
                                end
                                if tail_pad > 0 then
                                    op(ctx, row, cec, {
                                        virt_text = { { string.rep(" ", tail_pad), "LvimRenderTableBorder" } },
                                        virt_text_pos = "inline",
                                    })
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    if tconf.box and not degraded then
        -- Top and bottom border lines, as virtual lines — persistent lane: ephemeral
        -- virt_lines are silently not drawn (measured).
        if sr >= ctx.first - 1 and sr <= ctx.last + 1 then
            op(ctx, sr, 0, {
                virt_lines = {
                    border_line(
                        tconf.borders,
                        info.cols,
                        tconf.borders.top_left,
                        tconf.borders.top_mid,
                        tconf.borders.top_right
                    ),
                },
                virt_lines_above = true,
            })
        end
        if end_row >= ctx.first - 1 and end_row <= ctx.last + 1 then
            op(ctx, end_row, 0, {
                virt_lines = {
                    border_line(
                        tconf.borders,
                        info.cols,
                        tconf.borders.bottom_left,
                        tconf.borders.bottom_mid,
                        tconf.borders.bottom_right
                    ),
                },
            })
        end
    end
end

---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_math(ctx, node)
    local sr, _, er = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    ---@type TSNode[]
    local delims = {}
    for child in node:iter_children() do
        if child:type() == "latex_span_delimiter" then
            delims[#delims + 1] = child
        end
    end
    if #delims < 2 then
        return
    end
    local _, d1s, _, d1e = delims[1]:range()
    local d2r, d2s, _, d2e = delims[#delims]:range()
    local block = (d1e - d1s) >= 2 -- $$ … $$
    local mconf = block and config.math.block or config.math.inline
    if not mconf.enabled then
        return
    end

    -- Delimiters conceal; a block's `$$` rows become empty banded rows.
    op(ctx, sr, d1s, { end_col = d1e, conceal = "" })
    op(ctx, d2r, d2s, { end_col = d2e, conceal = "" })

    if block then
        if config.math.block.band then
            for row = math.max(sr, ctx.first), math.min(er, ctx.last) do
                op(ctx, row, 0, {
                    end_row = row + 1,
                    end_col = 0,
                    hl_group = "LvimRenderMath",
                    hl_eol = true,
                    hl_mode = "combine",
                    priority = config.priorities.band,
                })
            end
        end
        if config.math.block.label ~= "" then
            op(ctx, sr, 0, {
                virt_text = { { config.math.block.label, "LvimRenderMathLabel" } },
                virt_text_pos = "right_align",
                hl_mode = "combine",
            })
        end
    end

    -- Substitute per row of the span (the segment between the delimiters on each line).
    for row = math.max(sr, ctx.first), math.min(d2r, ctx.last) do
        local line = line_at(ctx, row)
        local seg_s = row == sr and d1e or 0
        local seg_e = row == d2r and d2s or #line
        if seg_e > seg_s then
            for _, t in ipairs(math_tokens(line:sub(seg_s + 1, seg_e), seg_s)) do
                op(ctx, row, t.s, { end_col = t.e, conceal = t.repl, hl_group = "LvimRenderMathSymbol" })
            end
        end
    end
end

-- ── typst: the elements markdown has no counterpart for ──────────────────────
--
-- Typst's math is NATIVE, not an injected LaTeX span, so it is read from the TREE rather than
-- scanned as text: `alpha` is an `ident` inside a `formula`, `x^2` is an `attach` node. The
-- substitution still runs through the SHARED symbol table — typst spells the same symbols as
-- LaTeX does without the backslash (`alpha` ↔ `\alpha`), so one table serves both and the
-- single-character ceiling of §math holds unchanged: what has no one-char rendering stays raw.

--- Substitute one typst formula's symbols and scripts.
---@param ctx LvimRenderWalkCtx
---@param formula TSNode
---@return nil
local function typst_formula(ctx, formula)
    local maps = get_math_maps()
    ---@param node TSNode
    local function walk(node)
        local kind = node:type()
        -- A DOTTED NAME IS ONE SYMBOL. `arrow.r` and `eq.not` arrive as `field` nodes whose
        -- children are idents; reading the children separately would substitute neither and
        -- conceal half a name. The whole field's text is the symbol's name.
        if kind == "ident" or kind == "field" then
            local name = ts.get_node_text(node, ctx.buf)
            local repl = maps.typst[name] or maps.symbols["\\" .. name]
            if repl ~= nil and fn.strchars(repl) == 1 then
                local r, c, _, ec = node:range()
                op(ctx, r, c, { end_col = ec, conceal = repl, hl_group = "LvimRenderMathSymbol" })
            end
            return
        end
        if kind == "attach" then
            -- `x^2` / `y_1`: the operator and its ONE-character argument conceal together into the
            -- superscript/subscript glyph. A longer argument has no single-char rendering and is
            -- left exactly as written.
            local prev = nil
            for child in node:iter_children() do
                local ckind = child:type()
                if ckind == "^" or ckind == "_" then
                    prev = { kind = ckind, node = child }
                elseif prev ~= nil then
                    local text = ts.get_node_text(child, ctx.buf)
                    local map = prev.kind == "^" and maps.sup or maps.sub
                    local repl = #text == 1 and map[text] or nil
                    if repl ~= nil then
                        local r, c = prev.node:range()
                        local _, _, _, ec = child:range()
                        op(ctx, r, c, { end_col = ec, conceal = repl, hl_group = "LvimRenderMathSymbol" })
                    else
                        walk(child)
                    end
                    prev = nil
                else
                    walk(child)
                end
            end
            return
        end
        for child in node:iter_children() do
            walk(child)
        end
    end
    walk(formula)
end

--- A typst `$…$`. BLOCK vs INLINE is typst's own rule, not a second delimiter: `$ x $` (spaces
--- inside the dollars) is display math, `$x$` is inline. A multi-row span is display either way.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_typst_math(ctx, node)
    local sr, _, er = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    ---@type TSNode[], TSNode|nil
    local delims, formula = {}, nil
    for child in node:iter_children() do
        local kind = child:type()
        if kind == "$" then
            delims[#delims + 1] = child
        elseif kind == "formula" then
            formula = child
        end
    end
    if #delims < 2 or formula == nil then
        return
    end
    local _, d1s, _, d1e = delims[1]:range()
    local d2r, d2s, _, d2e = delims[#delims]:range()
    local fsr, fsc, fer = formula:range()
    local block = er > sr or fsc > d1e or (fsr == d2r and fer == d2r and fsc > d1e)
    -- The gap before the closing dollar counts too — `$x $` is display math in typst.
    if not block then
        local _, _, _, fec = formula:range()
        block = d2s > fec
    end
    local mconf = block and config.math.block or config.math.inline
    if not mconf.enabled then
        return
    end

    op(ctx, sr, d1s, { end_col = d1e, conceal = "" })
    op(ctx, d2r, d2s, { end_col = d2e, conceal = "" })

    if block then
        if config.math.block.band then
            for row = math.max(sr, ctx.first), math.min(er, ctx.last) do
                op(ctx, row, 0, {
                    end_row = row + 1,
                    end_col = 0,
                    hl_group = "LvimRenderMath",
                    hl_eol = true,
                    hl_mode = "combine",
                    priority = config.priorities.band,
                })
            end
        end
        if config.math.block.label ~= "" then
            op(ctx, sr, 0, {
                virt_text = { { config.math.block.label, "LvimRenderMathLabel" } },
                virt_text_pos = "right_align",
                hl_mode = "combine",
            })
        end
    end
    typst_formula(ctx, formula)
end

--- A BARE url. Typst writes it with no delimiters at all — unlike markdown's `<…>` autolink —
--- so there is nothing to conceal and the icon is simply placed in front of it.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_typst_url(ctx, node)
    local lconf = ctx.fconf.links
    if lconf == nil or not lconf.enabled or lconf.icons.auto == "" then
        return
    end
    local sr, sc, er = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    op(ctx, sr, sc, {
        virt_text = highlights.icon_chunks(lconf.icons.auto, "LvimRenderLink"),
        virt_text_pos = "inline",
    })
end

--- `<name>` — a typst label. The brackets conceal behind a tag icon; the NAME stays readable,
--- because a label the reader cannot read is a label they cannot reference.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_typst_label(ctx, node)
    local lconf = ctx.fconf.labels
    if lconf == nil or not lconf.enabled then
        return
    end
    local sr, sc, er, ec = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    if lconf.conceal then
        op(ctx, sr, sc, { end_col = sc + 1, conceal = "" })
        op(ctx, er, ec - 1, { end_col = ec, conceal = "" })
    end
    if lconf.icon ~= "" then
        op(ctx, sr, sc + 1, {
            virt_text = highlights.icon_chunks(lconf.icon, "LvimRenderLink"),
            virt_text_pos = "inline",
        })
    end
end

--- `@name` — a reference. The `@` IS the marker, so it conceals to the icon rather than gaining
--- one beside it: one glyph in one cell, no width added to the line.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_typst_ref(ctx, node)
    local rconf = ctx.fconf.refs
    if rconf == nil or not rconf.enabled or rconf.icon == "" then
        return
    end
    local sr, sc, er = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    op(ctx, sr, sc, { end_col = sc + 1, conceal = "" })
    op(ctx, sr, sc + 1, {
        virt_text = highlights.icon_chunks(rconf.icon, "LvimRenderLink"),
        virt_text_pos = "inline",
    })
end

--- `/ Term: description` — typst's definition list. The `/` becomes a glyph and the TERM (the
--- text before the colon) takes the bullet's colour, so the two halves of the row read apart.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_typst_term(ctx, node)
    local tconf = ctx.fconf.terms
    if tconf == nil or not tconf.enabled then
        return
    end
    local sr, _, er = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    ---@type TSNode|nil, TSNode|nil
    local marker, colon = nil, nil
    ---@type TSNode|nil
    local term = nil
    for child in node:iter_children() do
        local kind = child:type()
        if kind == "/" then
            marker = child
        elseif kind == ":" and colon == nil then
            colon = child
        elseif kind == "text" and colon == nil then
            term = child
        end
    end
    if marker ~= nil and tconf.icon ~= "" then
        local mr, mc = marker:range()
        op(ctx, mr, mc, {
            virt_text = { { tconf.icon, "LvimRenderTerm" } },
            virt_text_pos = "overlay",
            hl_mode = "combine",
        })
    end
    if tconf.bold and term ~= nil then
        local tsr, tsc, ter2, tec = term:range()
        -- Above treesitter, like an accent heading title: the term's own bold has to win over the
        -- grammar's `@spell`-plain text or the option would be silently ignored.
        op(ctx, tsr, tsc, {
            end_row = ter2,
            end_col = tec,
            hl_group = "LvimRenderTerm",
            hl_mode = "combine",
            priority = config.priorities.heading_text,
        })
    end
end

-- ── latex: the elements a .tex file is actually made of ──────────────────────
--
-- LaTeX writes everything as a macro, which is exactly why the renderer touches so little of it:
-- only the commands the config NAMES are drawn, and every other macro stays as written. A
-- renderer that guessed would hide source its reader still has to edit.

--- The delimiter pair of a LaTeX formula, whichever of the three forms it is.
---@param node TSNode
---@return TSNode|nil open
---@return TSNode|nil close
---@return boolean display  `\[…\]` or a math ENVIRONMENT — a block, not an inline span
local function latex_formula_delims(node)
    local kind = node:type()
    local first, last = nil, nil
    for child in node:iter_children() do
        local ck = child:type()
        if ck == "$" or ck == "\\[" or ck == "\\(" or ck == "begin" then
            first = first or child
        elseif ck == "$" or ck == "\\]" or ck == "\\)" or ck == "end" then
            last = child
        end
    end
    -- `$…$` gives the SAME token type twice; the loop above keeps the first as `first` and the
    -- second lands in `last` only because the second branch never sees it. Read them in order.
    if kind == "inline_formula" then
        first, last = nil, nil
        for child in node:iter_children() do
            if child:type() == "$" then
                if first == nil then
                    first = child
                else
                    last = child
                end
            end
        end
    end
    return first, last, kind ~= "inline_formula"
end

--- A LaTeX formula: the delimiters conceal, the display forms get the band and the label, and
--- the symbols run through the SHARED scanner — the same one markdown's `$…$` uses, so the
--- single-character ceiling is one rule in one place.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_latex_math(ctx, node)
    local sr, _, er, ec = node:range()
    local end_row = ec == 0 and er - 1 or er
    if revealed(ctx, sr, end_row) then
        return
    end
    local open, close, display = latex_formula_delims(node)
    local mconf = display and config.math.block or config.math.inline
    if not mconf.enabled then
        return
    end

    if open ~= nil then
        local osr, osc, _, oec = open:range()
        op(ctx, osr, osc, { end_col = oec, conceal = "" })
    end
    if close ~= nil then
        local csr, csc, _, cec = close:range()
        op(ctx, csr, csc, { end_col = cec, conceal = "" })
    end

    if display then
        if config.math.block.band then
            for row = math.max(sr, ctx.first), math.min(end_row, ctx.last) do
                op(ctx, row, 0, {
                    end_row = row + 1,
                    end_col = 0,
                    hl_group = "LvimRenderMath",
                    hl_eol = true,
                    hl_mode = "combine",
                    priority = config.priorities.band,
                })
            end
        end
        if config.math.block.label ~= "" then
            op(ctx, sr, 0, {
                virt_text = { { config.math.block.label, "LvimRenderMathLabel" } },
                virt_text_pos = "right_align",
                hl_mode = "combine",
            })
        end
    end

    -- The substitutable span is what lies BETWEEN the delimiters; on the rows in between, the
    -- whole line.
    local open_row, open_end = sr, open ~= nil and select(4, open:range()) or 0
    local close_row, close_start = end_row, nil
    if close ~= nil then
        local crow, cstart = close:range()
        close_row, close_start = crow, cstart
    end
    for row = math.max(sr, ctx.first), math.min(end_row, ctx.last) do
        local line = line_at(ctx, row)
        local seg_s = row == open_row and open_end or 0
        local seg_e = (row == close_row and close_start ~= nil) and close_start or #line
        if seg_e > seg_s then
            for _, t in ipairs(math_tokens(line:sub(seg_s + 1, seg_e), seg_s)) do
                op(ctx, row, t.s, { end_col = t.e, conceal = t.repl, hl_group = "LvimRenderMathSymbol" })
            end
        end
    end
end

--- The name a LaTeX environment was opened with (`itemize` for `\\begin{itemize}`).
---@param env TSNode  a `generic_environment` (or any node with a `begin` child)
---@param buf integer  THE BUFFER BEING DRAWN. Reading the text out of buffer 0 instead threw
---   `Index out of bounds` from inside the decoration provider the moment the current buffer was
---   not the rendered one — a node's range means nothing in another buffer.
---@return string|nil
local function latex_env_name(env, buf)
    for child in env:iter_children() do
        if child:type() == "begin" then
            for sub in child:iter_children() do
                if sub:type() == "curly_group_text" then
                    for leaf in sub:iter_children() do
                        if leaf:type() == "text" then
                            return ts.get_node_text(leaf, buf)
                        end
                    end
                end
            end
        end
    end
    return nil
end

---@type table<string, string>  a config style name → the group that draws it
local LATEX_STYLE_GROUP = {
    bold = "LvimRenderHtmlBold",
    italic = "LvimRenderHtmlItalic",
    underline = "LvimRenderHtmlUnderline",
    strike = "LvimRenderHtmlStrike",
    code = "LvimRenderCodeInline",
}

--- The command name and the braces of a `\command{argument}` — the parts that disappear when the
--- argument is drawn in place.
---@param node TSNode
---@return TSNode|nil name
---@return TSNode|nil group
local function latex_command_parts(node)
    local name, group = nil, nil
    for child in node:iter_children() do
        local kind = child:type()
        if kind == "command_name" then
            name = child
        elseif kind == "curly_group" and group == nil then
            group = child
        end
    end
    return name, group
end

--- `\textbf{bold}` and its family: the command and its braces conceal, the argument keeps its
--- place and takes the style. Only the commands the config names — an unknown macro is left
--- alone, since concealing it would hide something the reader cannot then see to fix.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_latex_command(ctx, node)
    local econf = ctx.fconf.emphasis
    if econf == nil or not econf.enabled then
        return
    end
    local name, group = latex_command_parts(node)
    if name == nil then
        return
    end
    -- AN ESCAPE IS A COMMAND WITH NO ARGUMENT. `\%` is a `generic_command` whose whole name is a
    -- backslash and one punctuation character — the same node an unknown macro arrives in, told
    -- apart by having no braces after it. Only the backslash goes; the character stays.
    local text = ts.get_node_text(name, ctx.buf)
    if group == nil then
        local escaped = text:match("^\\(%p)$")
        local sconf = ctx.fconf.escapes
        if escaped ~= nil and sconf ~= nil and sconf.enabled then
            local esr, esc = name:range()
            if not revealed(ctx, esr, esr) then
                op(ctx, esr, esc, { end_col = esc + 1, conceal = "" })
            end
        end
        return
    end
    local style = (econf.commands or {})[text]
    if style == nil then
        return
    end
    local sr, _, er, ec = node:range()
    local end_row = ec == 0 and er - 1 or er
    if revealed(ctx, sr, end_row) then
        return
    end
    local gsr, gsc, ger, gec = group:range()
    local nsr, nsc, _, nec = name:range()
    -- The command name and the OPENING brace go together; the closing brace on its own.
    op(ctx, nsr, nsc, { end_col = nec, conceal = "" })
    op(ctx, gsr, gsc, { end_col = gsc + 1, conceal = "" })
    op(ctx, ger, gec - 1, { end_col = gec, conceal = "" })

    -- The HTML style groups: attribute-only (no fg, no bg), so the argument keeps whatever colour
    -- the grammar gave it and merely gains the weight the command asked for.
    local group_hl = LATEX_STYLE_GROUP[style]
    if group_hl == nil then
        return
    end
    op(ctx, gsr, gsc + 1, {
        end_row = ger,
        end_col = gec - 1,
        hl_group = group_hl,
        hl_mode = "combine",
        priority = config.priorities.heading_text,
    })
end

--- `\url{…}` and `\href{…}{label}`: the icon replaces the command, and `href` shows its LABEL
--- with the target concealed — the same bargain the markdown link makes.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_latex_link(ctx, node)
    local lconf = ctx.fconf.links
    if lconf == nil or not lconf.enabled then
        return
    end
    local sr, _, er, ec = node:range()
    local end_row = ec == 0 and er - 1 or er
    if revealed(ctx, sr, end_row) then
        return
    end
    ---@type TSNode|nil, TSNode|nil, TSNode|nil
    local command, uri_group, label_group = nil, nil, nil
    for child in node:iter_children() do
        local kind = child:type()
        if kind == "curly_group_uri" then
            uri_group = child
        elseif kind == "curly_group" then
            label_group = child
        elseif command == nil and kind:sub(1, 1) == "\\" then
            command = child
        end
    end
    if uri_group == nil then
        return
    end
    local icon = label_group ~= nil and lconf.icons.link or lconf.icons.auto
    if command ~= nil then
        local csr, csc, _, cec = command:range()
        op(ctx, csr, csc, { end_col = cec, conceal = "" })
        if icon ~= "" then
            op(ctx, csr, cec, { virt_text = highlights.icon_chunks(icon, "LvimRenderLink"), virt_text_pos = "inline" })
        end
    end
    if not lconf.conceal then
        return
    end
    local usr, usc, uer, uec = uri_group:range()
    if label_group == nil then
        -- `\url{…}`: only the braces go; the address IS the text.
        op(ctx, usr, usc, { end_col = usc + 1, conceal = "" })
        op(ctx, uer, uec - 1, { end_col = uec, conceal = "" })
        op(ctx, usr, usc + 1, {
            end_row = uer,
            end_col = uec - 1,
            hl_group = "LvimRenderLink",
            hl_mode = "combine",
        })
        return
    end
    -- `\href{target}{label}`: the whole target group goes, the label's braces with it.
    op(ctx, usr, usc, { end_row = uer, end_col = uec, conceal = "" })
    local lsr, lsc, ler, lec = label_group:range()
    op(ctx, lsr, lsc, { end_col = lsc + 1, conceal = "" })
    op(ctx, ler, lec - 1, { end_col = lec, conceal = "" })
    op(ctx, lsr, lsc + 1, {
        end_row = ler,
        end_col = lec - 1,
        hl_group = "LvimRenderLink",
        hl_mode = "combine",
    })
end

--- `\label{…}` / `\ref{…}` / `\cite{…}`: the command and the braces conceal behind one icon and
--- the NAME stays — which is the only part a reader is looking for.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
---@param conf table|nil  the format block for this family (labels / refs / citations)
---@param hl string
local function emit_latex_reference(ctx, node, conf, hl)
    if conf == nil or not conf.enabled then
        return
    end
    local sr, _, er, ec = node:range()
    local end_row = ec == 0 and er - 1 or er
    if revealed(ctx, sr, end_row) then
        return
    end
    ---@type TSNode|nil, TSNode|nil
    local command, group = nil, nil
    for child in node:iter_children() do
        local kind = child:type()
        if kind:sub(1, 1) == "\\" and command == nil then
            command = child
        elseif kind:sub(1, 11) == "curly_group" then
            group = child
        end
    end
    if command == nil or group == nil then
        return
    end
    local csr, csc, _, cec = command:range()
    op(ctx, csr, csc, { end_col = cec, conceal = "" })
    if conf.icon ~= "" then
        op(ctx, csr, cec, { virt_text = highlights.icon_chunks(conf.icon, hl), virt_text_pos = "inline" })
    end
    if conf.conceal == false then
        return
    end
    local gsr, gsc, ger, gec = group:range()
    op(ctx, gsr, gsc, { end_col = gsc + 1, conceal = "" })
    op(ctx, ger, gec - 1, { end_col = gec, conceal = "" })
    op(ctx, gsr, gsc + 1, { end_row = ger, end_col = gec - 1, hl_group = hl, hl_mode = "combine" })
end

--- A list ENVIRONMENT's own two rows. `\begin{itemize}` and `\end{itemize}` are punctuation, not
--- content — hidden, a LaTeX list reads like a list in every other format. Only the environments
--- the config calls lists; every other one keeps its rows, since hiding an unknown environment's
--- delimiters would hide structure the reader still has to edit.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_latex_environment(ctx, node)
    local lconf = ctx.fconf.lists
    if lconf == nil or not lconf.enabled or not lconf.conceal_environment then
        return
    end
    if not (lconf.environments or {})[latex_env_name(node, ctx.buf) or ""] then
        return
    end
    local sr, _, er, ec = node:range()
    local end_row = ec == 0 and er - 1 or er
    if revealed(ctx, sr, end_row) then
        return
    end
    for child in node:iter_children() do
        local kind = child:type()
        if kind == "begin" or kind == "end" then
            local csr = child:range()
            op(ctx, csr, 0, { conceal_lines = "" })
        end
    end
end

--- `\item`: the marker becomes the depth's bullet, or the item's NUMBER when its environment is
--- an `enumerate` — LaTeX writes no number in the source, so counting the siblings is the only
--- way to show the one the reader will see in the output.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_latex_item(ctx, node)
    local lconf = ctx.fconf.lists
    if lconf == nil or not lconf.enabled then
        return
    end
    ---@type TSNode|nil
    local marker = nil
    for child in node:iter_children() do
        if child:type() == "\\item" then
            marker = child
            break
        end
    end
    if marker == nil then
        return
    end
    local msr, msc, _, mec = marker:range()
    if revealed(ctx, msr, msr) then
        return
    end

    -- The environment this item belongs to, and its position inside it.
    local parent = node:parent()
    local env_name, index = nil, 1
    if parent ~= nil then
        env_name = latex_env_name(parent, ctx.buf)
        for child in parent:iter_children() do
            if child:type() == "enum_item" then
                if child:id() == node:id() then
                    break
                end
                index = index + 1
            end
        end
    end

    -- ONLY LIST ENVIRONMENTS COUNT. `document` and `center` are environments too, and counting
    -- them started every top-level list one glyph in.
    local lists = lconf.environments or {}
    local depth = 0
    local walker = node:parent()
    while walker ~= nil do
        if walker:type() == "generic_environment" and lists[latex_env_name(walker, ctx.buf) or ""] then
            depth = depth + 1
        end
        walker = walker:parent()
    end
    depth = math.max(1, depth)

    local enum = lconf.enum
    if env_name == "enumerate" and enum ~= nil and enum.enabled then
        local text = (enum.format or "{n}."):gsub("{n}", tostring(index))
        op(ctx, msr, msc, { end_col = mec, conceal = "" })
        op(ctx, msr, mec, {
            virt_text = { { text, highlights.bullet_group(depth) } },
            virt_text_pos = "inline",
        })
        return
    end
    local bullets = lconf.bullets or {}
    local glyph = bullets[(depth - 1) % math.max(#bullets, 1) + 1] or bullets[1]
    if glyph == nil or glyph == "" then
        return
    end
    op(ctx, msr, msc, { end_col = mec, conceal = "" })
    op(ctx, msr, mec, {
        virt_text = { { glyph, highlights.bullet_group(depth) } },
        virt_text_pos = "inline",
    })
end

-- ── org: markup without markup nodes ─────────────────────────────────────────
--
-- Org's grammar gives its inline markup NO nodes: `*bold*` is a `str` between two bare `*`
-- tokens inside an `expr`, and `*bold text*` splits across two exprs with one token in each.
-- The grammar's own `markup.scm` is written exactly that way — a start token paired with an end
-- token, in one expr or across two — so the pairing is done here, over the whole paragraph, in
-- the same terms.
--
-- WHY PAIRING MATTERS: a lone `*` is multiplication, not emphasis. Concealing every marker token
-- would eat real asterisks out of prose. Only a token that FINDS its partner is concealed; an
-- unmatched one is left exactly as written.
--
-- AND WHY PAIRING ALONE IS NOT ENOUGH: `~/.config/nvim/.snapshots` has two `/` that pair
-- perfectly, and concealing them turns the path into `~.confignvim.snapshots` — a lie about the
-- file's contents (reported from a screenshot; the same bug ate the slashes out of every URL).
-- Org itself does not call those emphasis, because of `org-emphasis-regexp-components`: a marker
-- opens only at a word BOUNDARY (start of line or after whitespace/an opening bracket, and
-- immediately before a non-space) and closes only at one (immediately after a non-space, and
-- before end of line, whitespace or closing punctuation). Those rules are implemented below, and
-- they are what makes a slash in a path different from the `/` in `/italic/`.

---@type table<string, "emphasis"|"code">  org marker token → what it makes
local ORG_MARKERS = {
    ["*"] = "emphasis",
    ["/"] = "emphasis",
    ["_"] = "emphasis",
    ["+"] = "emphasis",
    ["="] = "code",
    ["~"] = "code",
}

-- `org-emphasis-regexp-components`, as org ships them. PRE is what may sit immediately before an
-- OPENING marker, POST what may sit immediately after a CLOSING one; the "border" rule (no space
-- just inside the markers) is the two `%s` tests in the predicates.
local ORG_PRE =
    { [""] = true, [" "] = true, ["\t"] = true, ["-"] = true, ["("] = true, ["{"] = true, ["'"] = true, ['"'] = true }
local ORG_POST = {
    [""] = true,
    [" "] = true,
    ["\t"] = true,
    ["-"] = true,
    ["."] = true,
    [","] = true,
    [":"] = true,
    ["!"] = true,
    ["?"] = true,
    [";"] = true,
    ["'"] = true,
    ['"'] = true,
    [")"] = true,
    ["}"] = true,
    ["["] = true,
    ["]"] = true,
    ["\\"] = true,
}

--- May a marker at [col, ecol) on `line` OPEN an emphasis run? (0-based byte columns.)
---@param line string
---@param col integer
---@param ecol integer
---@return boolean
local function org_can_open(line, col, ecol)
    local before = col > 0 and line:sub(col, col) or ""
    local after = line:sub(ecol + 1, ecol + 1)
    return ORG_PRE[before] == true and after ~= "" and after:match("%s") == nil
end

--- May a marker at [col, ecol) on `line` CLOSE one?
---@param line string
---@param col integer
---@param ecol integer
---@return boolean
local function org_can_close(line, col, ecol)
    local before = col > 0 and line:sub(col, col) or ""
    local after = line:sub(ecol + 1, ecol + 1)
    return before ~= "" and before:match("%s") == nil and ORG_POST[after] == true
end

--- Is this expr an org link (`[[target]]` or `[[target][label]]`)? Returns its parts in byte
--- columns, or nil.
---@param node TSNode
---@param buf integer
---@return { row: integer, s: integer, e: integer, sep: integer|nil, mid: integer|nil }|nil
local function org_link_parts(node, buf)
    local text = ts.get_node_text(node, buf)
    if text:sub(1, 2) ~= "[[" or text:sub(-2) ~= "]]" or text:find("\n") ~= nil then
        return nil
    end
    local row, col = node:range()
    -- `][` splits target from label; without it the whole inside is the target.
    local sep = text:find("][", 3, true)
    return {
        row = row,
        s = col,
        e = col + #text,
        sep = sep ~= nil and (col + sep - 1) or nil,
        mid = sep ~= nil and (col + sep + 1) or nil,
    }
end

--- Emphasis, verbatim/code spans and links inside one org paragraph or headline title.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_org_markup(ctx, node)
    local sr, _, er = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    local econf = ctx.fconf.emphasis
    local iconf = ctx.fconf.inline_code
    local lconf = ctx.fconf.links

    ---@type table<string, { row: integer, col: integer, ecol: integer }>
    local open = {}
    for expr in node:iter_children() do
        if expr:type() == "expr" then
            local links_on = lconf ~= nil and lconf.enabled
            local link = links_on and org_link_parts(expr, ctx.buf) or nil
            if link ~= nil and lconf ~= nil then
                if lconf.conceal then
                    if link.mid ~= nil then
                        -- `[[target][label]]`: the target and both bracket runs go, the label stays.
                        op(ctx, link.row, link.s, { end_col = link.mid, conceal = "" })
                        op(ctx, link.row, link.e - 2, { end_col = link.e, conceal = "" })
                    else
                        -- `[[target]]`: only the brackets go — the target IS the visible text.
                        op(ctx, link.row, link.s, { end_col = link.s + 2, conceal = "" })
                        op(ctx, link.row, link.e - 2, { end_col = link.e, conceal = "" })
                    end
                end
                if lconf.icons.link ~= "" then
                    op(ctx, link.row, link.mid or (link.s + 2), {
                        virt_text = highlights.icon_chunks(lconf.icons.link, "LvimRenderLink"),
                        virt_text_pos = "inline",
                    })
                end
            else
                for token in expr:iter_children() do
                    local kind = ORG_MARKERS[token:type()]
                    if kind ~= nil then
                        local trow, tcol, _, tecol = token:range()
                        local tline = line_at(ctx, trow)
                        local prev = open[token:type()]
                        if prev == nil then
                            -- Only a marker at a word boundary OPENS. Without this the two slashes
                            -- of `~/.config/nvim` pair and the path renders as `~.confignvim`.
                            if org_can_open(tline, tcol, tecol) then
                                open[token:type()] = { row = trow, col = tcol, ecol = tecol }
                            end
                        elseif not org_can_close(tline, tcol, tecol) then
                            -- Not a close either. If it could open, it becomes the new candidate
                            -- (`*a *b*` — the second `*` starts the run that the third finishes);
                            -- otherwise the pending one stands and this token is plain text.
                            if org_can_open(tline, tcol, tecol) then
                                open[token:type()] = { row = trow, col = tcol, ecol = tecol }
                            end
                        else
                            open[token:type()] = nil
                            if kind == "code" then
                                if iconf ~= nil and iconf.enabled then
                                    -- The pill spans marker to marker; the markers themselves
                                    -- conceal to the padding, exactly as markdown's backticks do.
                                    op(ctx, prev.row, prev.col, {
                                        end_row = trow,
                                        end_col = tecol,
                                        hl_group = "LvimRenderCodeInline",
                                        hl_mode = "combine",
                                        priority = config.priorities.band,
                                    })
                                    local pad = iconf.pad ~= "" and iconf.pad or ""
                                    op(ctx, prev.row, prev.col, {
                                        end_col = prev.ecol,
                                        conceal = pad,
                                        hl_group = "LvimRenderCodeInline",
                                    })
                                    op(ctx, trow, tcol, {
                                        end_col = tecol,
                                        conceal = pad,
                                        hl_group = "LvimRenderCodeInline",
                                    })
                                end
                            elseif econf ~= nil and econf.enabled then
                                op(ctx, prev.row, prev.col, { end_col = prev.ecol, conceal = "" })
                                op(ctx, trow, tcol, { end_col = tecol, conceal = "" })
                            end
                        end
                    end
                end
            end
        end
    end
end

--- An org `[ ]` / `[X]` checkbox: a node of its own here, unlike markdown's bare token run.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_org_checkbox(ctx, node)
    local cconf = ctx.fconf.checkboxes
    if cconf == nil or not cconf.enabled then
        return
    end
    local sr, sc, _, ec = node:range()
    if revealed(ctx, sr, sr) then
        return
    end
    local text = ts.get_node_text(node, ctx.buf)
    local char = text:sub(2, 2)
    for index, spec in ipairs(cconf.states) do
        if spec.char == char and spec.icon ~= "" then
            op(ctx, sr, sc, { end_col = ec, conceal = spec.icon, hl_group = highlights.checkbox_group(index) })
            return
        end
    end
end

--- An org `#+begin_… / #+end_…` block. Its KIND decides which element it is: `src` (and
--- `example`) is a code block, `quote` is a quote. One node type, two renderings — so the kind is
--- read rather than assumed.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_org_block(ctx, node)
    local kind = org_block_kind(node, ctx.buf)
    if kind == "quote" then
        local qconf = ctx.fconf.quotes
        if qconf == nil or not qconf.enabled or qconf.border == "" then
            return
        end
        local sr, _, er, ec = node:range()
        local end_row = ec == 0 and er - 1 or er
        if revealed(ctx, sr, end_row) then
            return
        end
        -- The markers themselves conceal, leaving two blank rows around the quotation: unlike a
        -- code fence there is no language to keep on them, so `#+begin_quote` is pure syntax.
        local delimiters = ctx.shape.code_parts(node, ctx.buf)
        for _, delim in ipairs(delimiters) do
            local dr, dc, _, dec = delim:range()
            op(ctx, dr, dc, { end_col = dec, conceal = "" })
        end
        -- The border is drawn on the CONTENT rows only: the `#+begin_quote` line is the marker,
        -- not part of the quotation, and bordering it would claim otherwise.
        for child in node:iter_children() do
            if child:type() == "contents" then
                local csr, _, cer, cec = child:range()
                local clast = cec == 0 and cer - 1 or cer
                for row = math.max(csr, ctx.first), math.min(clast, ctx.last) do
                    op(ctx, row, 0, {
                        virt_text = { { qconf.border, highlights.quote_group(1) } },
                        virt_text_pos = "inline",
                    })
                end
            end
        end
        return
    end
    emit_codeblock(ctx, node)
end

-- ── the long-tail inline emitters ────────────────────────────────────────────

--- An OPENING basic tag: conceal it, find its close among the following siblings, style the
--- span between and conceal the close. A tag without a close (or outside the basic set —
--- `<sub>`, custom elements) stays raw: honesty over guessing.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_html(ctx, node)
    if ctx.fconf.html == nil or not ctx.fconf.html.enabled then
        return
    end
    local sr, sc, er, ec = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    local close, grp = html_pair(node, ctx.buf)
    if close == nil or grp == nil then
        return
    end
    local csr, csc, _, cec = close:range()
    op(ctx, sr, sc, { end_col = ec, conceal = "" })
    op(ctx, csr, csc, { end_col = cec, conceal = "" })
    op(ctx, sr, ec, {
        end_row = csr,
        end_col = csc,
        hl_group = grp,
        hl_mode = "combine",
        priority = config.priorities.band,
    })
end

---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_autolink(ctx, node)
    local lconf = ctx.fconf.links
    if lconf == nil or not lconf.enabled then
        return
    end
    local sr, sc, er, ec = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    op(ctx, sr, sc, { end_col = sc + 1, conceal = "" })
    op(ctx, er, ec - 1, { end_col = ec, conceal = "" })
    if lconf.icons.auto ~= "" then
        op(ctx, sr, sc + 1, {
            virt_text = highlights.icon_chunks(lconf.icons.auto, "LvimRenderLink"),
            virt_text_pos = "inline",
        })
    end
end

---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_escape(ctx, node)
    local econf = ctx.fconf.escapes
    if econf == nil or not econf.enabled then
        return
    end
    local sr, sc, er = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    -- The backslash goes; the escaped character shows plain.
    op(ctx, sr, sc, { end_col = sc + 1, conceal = "" })
end

--- The refdef line: `[id]: url` gets its icon; the definition stays readable (it is metadata
--- the reader may genuinely want to see).
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_refdef(ctx, node)
    local rconf = ctx.fconf.refdefs
    if rconf == nil or not rconf.enabled then
        return
    end
    local sr, sc = node:range()
    if revealed(ctx, sr, sr) then
        return
    end
    if rconf.icon ~= "" then
        op(ctx, sr, sc, {
            virt_text = highlights.icon_chunks(rconf.icon, "LvimRenderLink"),
            virt_text_pos = "inline",
        })
    end
end

--- Frontmatter (`---` YAML / `+++` TOML): a banded block; the injected yaml/toml colours ride
--- on top of a background-only group.
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_meta(ctx, node)
    local mconf = ctx.fconf.frontmatter
    if mconf == nil or not mconf.enabled then
        return
    end
    local sr, _, er, ec = node:range()
    local end_row = ec == 0 and er - 1 or er
    if revealed(ctx, sr, end_row) then
        return
    end
    for row = math.max(sr, ctx.first), math.min(end_row, ctx.last) do
        op(ctx, row, 0, {
            end_row = row + 1,
            end_col = 0,
            hl_group = "LvimRenderMetadata",
            hl_eol = true,
            hl_mode = "combine",
            priority = config.priorities.band,
        })
    end
end

-- ── the row scans: elements the grammar does not name ────────────────────────
--
-- `==mark==`, `:emoji:` and `#tag` have NO nodes (measured: bare `=`/`:`/`#` anon tokens), so
-- they are found by a per-row scan — guarded by the PROTECTED ranges the inline pass collected
-- (code spans, math spans, autolinks), so a `==` inside `code` is never decorated.

--- Is a byte range inside any protected range of its row?
---@param ctx LvimRenderWalkCtx
---@param row integer
---@param s integer
---@param e integer
---@return boolean
local function protected(ctx, row, s, e)
    for _, r in ipairs(ctx.protect[row] or {}) do
        if s < r[2] and e > r[1] then
            return true
        end
    end
    return false
end

---@param ctx LvimRenderWalkCtx
---@param row integer
local function emit_row_scans(ctx, row)
    if ctx.skip_rows[row] or row_revealed(ctx, row) then
        return
    end
    local fconf = ctx.fconf
    local line = line_at(ctx, row)

    if fconf.mark ~= nil and fconf.mark.enabled then
        for s0, _, e0 in line:gmatch("()==([^=]+)==()") do
            if not protected(ctx, row, s0 - 1, e0 - 1) then
                op(ctx, row, s0 - 1, { end_col = s0 + 1, conceal = "" })
                op(ctx, row, e0 - 3, { end_col = e0 - 1, conceal = "" })
                op(ctx, row, s0 + 1, {
                    end_col = e0 - 3,
                    hl_group = "LvimRenderMark",
                    hl_mode = "combine",
                    priority = config.priorities.band,
                })
            end
        end
    end

    if fconf.emoji ~= nil and fconf.emoji.enabled then
        for s0, name, e0 in line:gmatch("():([%w_%+%-]+):()") do
            local glyph = fconf.emoji.extra[name] or emoji[name]
            if glyph ~= nil and fn.strchars(glyph) == 1 and not protected(ctx, row, s0 - 1, e0 - 1) then
                op(ctx, row, s0 - 1, { end_col = e0 - 1, conceal = glyph })
            end
        end
    end

    if fconf.tags ~= nil and fconf.tags.enabled then
        for s0, tag, e0 in line:gmatch("()#([%w_/%-]+)()") do
            local before = s0 == 1 and " " or line:sub(s0 - 1, s0 - 1)
            if before:match("%s") and not tag:match("^%d+$") and not protected(ctx, row, s0 - 1, e0 - 1) then
                op(ctx, row, s0 - 1, {
                    end_col = e0 - 1,
                    hl_group = "LvimRenderTag",
                    hl_mode = "combine",
                    priority = config.priorities.band,
                })
            end
        end
    end
end

-- ── inline emitters ──────────────────────────────────────────────────────────

---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_code_span(ctx, node)
    local iconf = ctx.fconf.inline_code
    if iconf == nil or not iconf.enabled then
        return
    end
    local sr, sc, er, ec = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    -- The pill: one range highlight over the whole span (background-only group), delimiters
    -- concealed TO the pad character — the padding cells ARE the old backtick cells.
    op(ctx, sr, sc, {
        end_row = er,
        end_col = ec,
        hl_group = "LvimRenderCodeInline",
        hl_mode = "combine",
        priority = config.priorities.band,
    })
    for child in node:iter_children() do
        if ctx.shape.code_delims[child:type()] then
            local dr, dc, _, dec = child:range()
            op(ctx, dr, dc, {
                end_col = dec,
                conceal = iconf.pad ~= "" and iconf.pad or "",
                hl_group = "LvimRenderCodeInline",
            })
        end
    end
end

---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_emphasis(ctx, node)
    local econf = ctx.fconf.emphasis
    if econf == nil or not econf.enabled then
        return
    end
    local sr, _, er = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    for child in node:iter_children() do
        if ctx.shape.emphasis_delims[child:type()] then
            local dr, dc, _, dec = child:range()
            op(ctx, dr, dc, { end_col = dec, conceal = "" })
        end
    end
end

---@param ctx LvimRenderWalkCtx
---@param node TSNode
---@param image boolean
local function emit_link(ctx, node, image)
    local lconf = ctx.fconf.links
    if lconf == nil or not lconf.enabled then
        return
    end
    local sr, sc, er, ec = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    ---@type TSNode|nil
    local label = nil
    for child in node:iter_children() do
        local kind = child:type()
        if kind == "link_text" or kind == "image_description" then
            label = child
        end
    end
    if label == nil then
        return
    end
    local icon = image and lconf.icons.image or lconf.icons.link
    -- An EMBED (`![[target]]`) parses as an image whose description holds a shortcut link:
    -- descend to the inner text and use the embed icon.
    if image then
        for child in label:iter_children() do
            if child:type() == "shortcut_link" then
                for sub in child:iter_children() do
                    if sub:type() == "link_text" then
                        label = sub
                        icon = lconf.icons.embed
                    end
                end
            end
        end
    end
    local lsr, lsc, ler, lec = label:range()
    if lconf.conceal then
        op(ctx, sr, sc, { end_row = lsr, end_col = lsc, conceal = "" })
        op(ctx, ler, lec, { end_row = er, end_col = ec, conceal = "" })
    end
    if icon ~= "" then
        op(ctx, lsr, lsc, {
            virt_text = highlights.icon_chunks(icon, "LvimRenderLink"),
            virt_text_pos = "inline",
        })
    end
end

--- A `[[wikilink]]` / `[[target|alias]]`: the grammar sees `[` + shortcut_link + `]`, so the
--- outer brackets are the give-away. Target and pipes conceal, the alias (or the target when
--- there is none) stays behind the wiki icon. A bare `[word]` is NOT a wikilink and gets
--- nothing of ours (its brackets are the runtime's own conceal).
---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_wikilink(ctx, node)
    local lconf = ctx.fconf.links
    if lconf == nil or not lconf.enabled then
        return
    end
    -- An embed's inner shortcut (`![[x]]` → image > image_description > shortcut_link) belongs
    -- to the image emitter; decorating it here too gave the token two icons (measured by the
    -- longtail fixture).
    local parent = node:parent()
    if parent ~= nil and parent:type() == "image_description" then
        return
    end
    local sr, sc, er, ec = node:range()
    if sr ~= er then
        return
    end
    local line = line_at(ctx, sr)
    if line:sub(sc, sc) ~= "[" or line:sub(ec + 1, ec + 1) ~= "]" then
        return
    end
    if revealed(ctx, sr, er) then
        return
    end
    ---@type TSNode|nil
    local label = nil
    for child in node:iter_children() do
        if child:type() == "link_text" then
            label = child
        end
    end
    if label == nil then
        return
    end
    local _, lsc, _, lec = label:range()
    local text = line:sub(lsc + 1, lec)
    local pipe = text:find("|", 1, true)
    local shown = pipe ~= nil and (lsc + pipe) or lsc
    if lconf.conceal then
        op(ctx, sr, sc - 1, { end_col = shown, conceal = "" })
        op(ctx, sr, lec, { end_col = ec + 1, conceal = "" })
    end
    if lconf.icons.wiki ~= "" then
        op(ctx, sr, shown, {
            virt_text = highlights.icon_chunks(lconf.icons.wiki, "LvimRenderLink"),
            virt_text_pos = "inline",
        })
    end
end

---@param ctx LvimRenderWalkCtx
---@param node TSNode
local function emit_entity(ctx, node)
    local econf = ctx.fconf.entities
    if econf == nil or not econf.enabled then
        return
    end
    local sr, sc, er, ec = node:range()
    if revealed(ctx, sr, er) then
        return
    end
    local name = ts.get_node_text(node, ctx.buf):match("^&(%w+);$")
    local glyph = name ~= nil and (econf.extra[name] or entities[name]) or nil
    -- `conceal` takes exactly one character; a multi-char mapping cannot render and stays raw.
    if glyph ~= nil and fn.strchars(glyph) == 1 then
        op(ctx, sr, sc, { end_row = er, end_col = ec, conceal = glyph })
    end
end

--- The span of the boxed table `row` is inside, or nil. Public: the navigation keys need to know
--- where the box BEGINS (its anchor is the row above `first`) to scroll the view through it.
---@param buf integer
---@param row integer  0-based
---@return { first: integer, last: integer }|nil
function M.boxed_span(buf, row)
    local st = state.get(buf)
    for first, last in pairs(st ~= nil and st.boxed or {}) do
        if row >= first and row <= last then
            return { first = first, last = last }
        end
    end
    return nil
end

-- ── the walk ─────────────────────────────────────────────────────────────────

--- Compute the decoration ops for one window's visible rows.
---@param win integer
---@param buf integer
---@param top integer  0-based first visible row
---@param bot integer  0-based last visible row (a guess is fine; extra rows cost nothing)
---@return LvimRenderOp[] ops
---@return { first: integer, last: integer }|nil reveal  the EFFECTIVE raw span for this window
---@return { first: integer, last: integer }|nil extend  rows outside the visible range whose
---   persistent marks this pass owns (a boxed table crossing the viewport edge)
function M.collect(win, buf, top, bot)
    local st = state.get(buf)
    if st == nil or not st.enabled or st.inert ~= nil or st.raw then
        return {}, nil
    end
    local fconf = rawget(config, st.format) --[[@as LvimRenderFormatConfig|nil]]
    if fconf == nil or not fconf.enabled then
        return {}, nil
    end

    -- The reveal applies to the window the cursor is IN; other windows showing the same buffer
    -- have no cursor of the reader's and render fully. A MIRROR never reveals at all, even when
    -- focused: it is a projection of someone else's file, so there is nothing in it to edit and
    -- nothing the reader needs to see raw — showing markers there would defeat its only purpose.
    local current = win == api.nvim_get_current_win() and not require("lvim-render.split").is_mirror(buf)
    local mode = api.nvim_get_mode().mode
    if current and not M.mode_allowed(mode) then
        return {}, nil
    end

    ---@type LvimRenderWalkCtx
    local ctx = {
        buf = buf,
        win = win,
        format = st.format,
        fconf = fconf,
        shape = SHAPE[st.format] or SHAPE.markdown,
        first = 0,
        last = 0,
        ops = {},
        reveal = nil,
        eff_first = 0,
        eff_last = -1,
        lines = {},
        text_width = nil,
        protect = {},
        skip_rows = {},
        extend = nil,
    }
    if current and M.mode_reveals(mode) then
        local cur = api.nvim_win_get_cursor(win)[1] - 1
        ctx.reveal = { first = cur - config.reveal.lines, last = cur + config.reveal.lines }
        ctx.eff_first, ctx.eff_last = ctx.reveal.first, ctx.reveal.last
    end

    local ok, parser = pcall(ts.get_parser, buf, st.lang)
    if not ok or parser == nil then
        return {}, ctx.reveal
    end

    local last_row = api.nvim_buf_line_count(buf) - 1
    ctx.first = math.max(0, top - M.SLACK)
    ctx.last = math.min(bot + M.SLACK, last_row)

    local trees = parser:parse({ ctx.first, ctx.last })
    local root = trees and trees[1] and trees[1]:root()
    if root == nil then
        return {}, ctx.reveal
    end

    -- The inline layer is resolved up front: the TABLE emitter measures cells through it, and
    -- the inline pass below reuses the same query and trees.
    local ispec = INLINE_SRC[st.format]
    local iq = ispec ~= nil and query_for(inline_queries, st.format, ispec.lang, ispec.src) or nil
    local ichild = iq ~= nil and parser:children()[ispec.lang] or nil

    local bq = query_for(block_queries, st.format, st.lang, BLOCK_SRC[st.format])
    if bq ~= nil then
        for id, node in bq:iter_captures(root, buf, ctx.first, ctx.last + 1) do
            local name = bq.captures[id]
            if name == "heading" then
                emit_heading(ctx, node, false)
            elseif name == "heading_setext" then
                emit_heading(ctx, node, true)
            elseif name == "rule" then
                emit_rule(ctx, node)
            elseif name == "bullet" then
                emit_bullet(ctx, node)
            elseif name == "codeblock" then
                local bsr, _, ber, bec = node:range()
                for r = bsr, (bec == 0 and ber - 1 or ber) do
                    ctx.skip_rows[r] = true
                end
                emit_codeblock(ctx, node)
            elseif name == "quote" then
                emit_quote(ctx, node)
            elseif name == "table" then
                emit_table(ctx, node, ichild, iq)
            elseif name == "meta" then
                local bsr, _, ber, bec = node:range()
                for r = bsr, (bec == 0 and ber - 1 or ber) do
                    ctx.skip_rows[r] = true
                end
                emit_meta(ctx, node)
            elseif name == "refdef" then
                emit_refdef(ctx, node)
            -- Typst carries its inline elements in the SAME tree as its blocks, so the captures
            -- below arrive from this one pass rather than from the injected-inline pass.
            elseif name == "term" then
                emit_typst_term(ctx, node)
            elseif name == "math" then
                protect_node(ctx, node)
                emit_typst_math(ctx, node)
            elseif name == "code" then
                protect_node(ctx, node)
                emit_code_span(ctx, node)
            elseif name == "emphasis" then
                emit_emphasis(ctx, node)
            elseif name == "autolink" then
                protect_node(ctx, node)
                emit_typst_url(ctx, node)
            elseif name == "label" then
                emit_typst_label(ctx, node)
            elseif name == "ref" then
                emit_typst_ref(ctx, node)
            elseif name == "escape" then
                emit_escape(ctx, node)
            -- LaTeX: one tree, and only the macros the config names.
            elseif name == "tex_env" then
                emit_latex_environment(ctx, node)
            elseif name == "tex_item" then
                emit_latex_item(ctx, node)
            elseif name == "tex_math" then
                protect_node(ctx, node)
                emit_latex_math(ctx, node)
            elseif name == "tex_command" then
                emit_latex_command(ctx, node)
            elseif name == "tex_link" then
                protect_node(ctx, node)
                emit_latex_link(ctx, node)
            elseif name == "tex_label" then
                emit_latex_reference(ctx, node, ctx.fconf.labels, "LvimRenderTag")
            elseif name == "tex_ref" then
                emit_latex_reference(ctx, node, ctx.fconf.refs, "LvimRenderLink")
            elseif name == "tex_cite" then
                emit_latex_reference(ctx, node, ctx.fconf.citations, "LvimRenderLink")
            -- Org: one node type per element, and the inline markup scanned per paragraph.
            elseif name == "markup" then
                emit_org_markup(ctx, node)
            elseif name == "checkbox" then
                emit_org_checkbox(ctx, node)
            elseif name == "block" then
                local bsr, _, ber, bec = node:range()
                for r = bsr, (bec == 0 and ber - 1 or ber) do
                    ctx.skip_rows[r] = true
                end
                emit_org_block(ctx, node)
            end
        end
    end

    if iq ~= nil then
        local child = ichild
        if child ~= nil then
            for _, tree in pairs(child:trees()) do
                local iroot = tree:root()
                local isr, _, ier = iroot:range()
                if isr <= ctx.last and ier >= ctx.first then
                    for id, node in iq:iter_captures(iroot, buf, ctx.first, ctx.last + 1) do
                        ---@type string?
                        local name = iq.captures[id]
                        local nrow = node:range()
                        if ctx.skip_rows[nrow] then
                            -- A row another element OWNS outright (a wrapped table box redraws its
                            -- rows from scratch; a fenced block and frontmatter are not prose).
                            name = nil
                        end
                        if name == "code" then
                            protect_node(ctx, node)
                            emit_code_span(ctx, node)
                        elseif name == "emphasis" then
                            emit_emphasis(ctx, node)
                        elseif name == "link" then
                            emit_link(ctx, node, false)
                        elseif name == "link_shortcut" then
                            emit_wikilink(ctx, node)
                        elseif name == "image" then
                            emit_link(ctx, node, true)
                        elseif name == "entity" then
                            emit_entity(ctx, node)
                        elseif name == "math" then
                            protect_node(ctx, node)
                            emit_math(ctx, node)
                        elseif name == "html" then
                            emit_html(ctx, node)
                        elseif name == "autolink" then
                            protect_node(ctx, node)
                            emit_autolink(ctx, node)
                        elseif name == "escape" then
                            emit_escape(ctx, node)
                        end
                    end
                end
            end
        end
    end

    -- The elements of the user's own that are sized (config.sizing[format]).
    emit_user_sized(ctx, root, st.lang)

    -- The grammarless elements (==mark==, :emoji:, #tag), after the inline pass has recorded
    -- what to stay out of.
    for row = ctx.first, ctx.last do
        emit_row_scans(ctx, row)
    end

    local reveal = ctx.reveal
    if reveal ~= nil then
        reveal = { first = ctx.eff_first, last = ctx.eff_last }
    end
    return ctx.ops, reveal, ctx.extend
end

return M
