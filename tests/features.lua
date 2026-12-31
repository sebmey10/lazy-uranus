-- Headless feature test: nvim --headless -u NONE -c "luafile tests/features.lua"
-- Covers run-all outputs (shell/iopub race), plots as colored blocks,
-- rendered markdown cells, the toolbar and the IPython diagnostics filter.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
vim.cmd("runtime plugin/uraynus.lua")
require("uraynus").setup({})
vim.o.termguicolors = true
vim.o.columns = 120

local failures = 0
local function check(cond, msg)
  print((cond and "ok   " or "FAIL ") .. msg)
  if not cond then
    failures = failures + 1
  end
end

local api = vim.api
local nb = require("uraynus.notebook")
local path = vim.fn.tempname() .. ".ipynb"
vim.cmd.edit(path)
local buf = api.nvim_get_current_buf()
local has_mpl = vim.fn.system({ "python3", "-c", "import matplotlib" }) == "" and vim.v.shell_error == 0
api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# %% [markdown]",
  "# # Title",
  "# Some **bold**, *italic*, `code` and [a link](https://example.org).",
  "# - item",
  "# > quote",
  "",
  "# %%",
  has_mpl and "import matplotlib.pyplot as plt; plt.plot([1, 2, 3]); plt.show()" or "1",
  "",
  "# %%",
  "print('last')",
})

-- the last cell's output must show even when execute_reply beats iopub
nb.run("all")
local st = nb.bufs[buf]
local function done_count()
  local n = 0
  for _, c in pairs(st.cells) do
    if c.state == "done" then
      n = n + 1
    end
  end
  return n
end
check(vim.wait(60000, function()
  return done_count() == 2
end, 50), "run all finished both code cells")
vim.wait(200)

local layout = nb.layout(buf)
local plot_cell, last_cell = st.cells[layout[2].id], st.cells[layout[3].id]
local function text_of(cs)
  local t = {}
  for _, l in ipairs((cs.rendered or {}).lines or {}) do
    for _, ch in ipairs(l) do
      t[#t + 1] = ch[1]
    end
  end
  return table.concat(t)
end
check(text_of(last_cell):find("last", 1, true) ~= nil, "last cell output is shown after run all")

if has_mpl then
  local px
  for _, l in ipairs(plot_cell.rendered.lines) do
    if l[1] and type(l[1][2]) == "string" and l[1][2]:find("^UraynusPx_") then
      for _, ch in ipairs(l) do
        px = (not px or px:find("none")) and ch[2] or px
      end
    end
  end
  check(px ~= nil, "plot is drawn with colored blocks when the terminal has no image support")
  if px then
    nb.render(buf)
    local fg, bg = unpack(require("uraynus.ui").resolve_hl(px))
    local colour = api.nvim_get_hl(0, { name = fg }).fg or api.nvim_get_hl(0, { name = bg }).bg
    check(colour ~= nil, "block highlight has a colour (" .. px .. ")")
  end
else
  print("skip plot checks (matplotlib not installed)")
end

-- markdown cell is decorated
nb.render(buf)
local marks = api.nvim_buf_get_extmarks(buf, -1, { 1, 0 }, { 4, -1 }, { details = true })
local groups, concealed = {}, 0
for _, m in ipairs(marks) do
  local d = m[4]
  if d.hl_group then
    groups[d.hl_group] = true
  end
  if d.conceal then
    concealed = concealed + 1
  end
end
check(groups.UraynusMdH1, "heading highlighted")
check(groups.UraynusMdBold and groups.UraynusMdItalic, "bold and italic spans")
check(groups.UraynusMdCode, "inline code span")
check(groups.UraynusMdLink, "link label")
check(groups.UraynusMdQuote, "block quote")
check(groups.UraynusMdBullet, "list bullet")
check(concealed >= 8, "markdown markers concealed (" .. concealed .. ")")

-- Colab-style boxes: code rows carry the cell panel, the cursor's cell is brighter
vim.api.nvim_win_set_cursor(0, { 11, 0 }) -- inside the last code cell
nb.render(buf)
if vim.fn.has("nvim-0.10") == 1 then
  -- outlined boxes: ╭───┬ top on the prompt row, │ ▶ │ button column on code rows
  local strip, top = {}, {}
  local B, S = nb._box(), nb._box(true) -- other cells, selected cell
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
    local d = m[4]
    if d.virt_text_pos == "inline" and d.virt_text and (d.virt_text[1][1] == B.v or d.virt_text[1][1] == S.v) then
      strip[m[2]] = (strip[m[2]] or "") .. d.virt_text[2][1]
      strip.hl = strip.hl or {}
      strip.hl[m[2]] = d.virt_text[1][2]
    elseif d.virt_text_pos == "overlay" and d.virt_text and (d.virt_text[1][1]:find(B.tl, 1, true) or d.virt_text[1][1]:find(S.tl, 1, true)) then
      top[m[2]] = true
    end
  end
  check(top[6] and top[9], "code cells are outlined boxes")
  check(strip[7] and strip[10] and strip[10]:find("▶", 1, true), "left button column with ▶")
  check(not strip[7]:find("▶", 1, true) and B.v ~= S.v, "only the selected cell has ▶ and a thick border")
  check(strip.hl and strip.hl[10] == "UraynusCellBorderActive" and strip.hl[7] == "UraynusCellBorder", "selected cell box is highlighted")
  check(strip[1] == nil and strip[2] == nil, "markdown cells have no box")
else
  local panel = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
    if m[4].line_hl_group then
      panel[m[2]] = m[4].line_hl_group
    end
  end
  check(panel[6] == "UraynusCell" and panel[7] == "UraynusCell", "code cell rows sit in a shaded box")
  check(panel[9] == "UraynusCellActive" and panel[10] == "UraynusCellActive", "selected cell box is highlighted")
  check(panel[1] == nil, "markdown cells have no box")
end

-- VS Code-style "+ Code / + Markdown" bar under the selected cell
local bar = nb.bufs[buf].bar
check(bar and #bar.buttons == 2 and bar.buttons[1].kind == "code" and bar.buttons[2].kind == "markdown",
  "insert bar with + Code and + Markdown under the selected cell")
local n_before = #nb.layout(buf)
nb.insert_cell("below", "markdown")
local cur = api.nvim_get_current_line()
check(#nb.layout(buf) == n_before + 1 and cur == "# ", "+ Markdown adds a cell ready for markdown text")
vim.cmd("undo")

-- a new code cell: its (blank) line is inside the box, so typing lands in the box
api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# %% [markdown]",
  "# Text",
  "",
  "# %%",
  "x = 1",
  "",
  "# %%",
  "y = 2",
  "z = 3",
})
api.nvim_win_set_cursor(0, { 5, 0 })
nb.insert_cell("below")
nb.render(buf)
do
  local row = api.nvim_win_get_cursor(0)[1] - 1
  local c = nb.cell_at(buf, row)
  check(c and c.kind == "code" and c.anchor == row, "new code cell: the line to type on is inside its box")
  local strip_here = false
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, -1, { row, 0 }, { row, -1 }, { details = true })) do
    if m[4].virt_text_pos == "inline" and m[4].virt_text and m[4].virt_text[1][1] == nb._box(true).v then
      strip_here = true
    end
  end
  check(strip_here, "new code cell: the button column is drawn on its line")
  -- Run above / Run below / Delete buttons on the selected cell
  local acts = nb.bufs[buf].actions
  local names = {}
  for _, b in ipairs(acts and acts.buttons or {}) do
    names[#names + 1] = b.action
  end
  check(acts and acts.row == c.row and table.concat(names, ",") == "above,below,delete", "selected cell has Run above / Run below / Delete")
  local n = #nb.layout(buf)
  nb.cell_action(c.row, "delete")
  check(#nb.layout(buf) == n - 1, "Delete button removes the cell")
end
-- `o` at the end of a cell: the new blank line stays inside the box
api.nvim_win_set_cursor(0, { 5, 0 })
api.nvim_buf_set_lines(buf, 5, 5, false, { "" })
api.nvim_win_set_cursor(0, { 6, 0 })
do
  local row = api.nvim_win_get_cursor(0)[1] - 1
  check(nb.cell_at(buf, row).anchor == row, "blank line under the cursor stays inside the box")
end
-- the cursor line is drawn by the plugin and the window's own one is off
nb.own_cursorline(buf)
check(vim.wo.cursorlineopt == "number" or not vim.wo.cursorline, "window cursor line limited to the number column")

-- HTML, entities and tables in markdown cells
local md = require("uraynus.markdown")
local function text_of(chunks)
  local t = {}
  for _, c in ipairs(chunks) do
    t[#t + 1] = c[1]
  end
  return table.concat(t)
end
local ch, lvl = md.render_line('<h5><b>Teacher:</b> Mike &amp; co, <a href="https://x.org" target="_blank">x.org</a></h5>')
check(text_of(ch) == "Teacher: Mike & co, x.org" and lvl == 5, "HTML tags and entities rendered (" .. text_of(ch) .. ")")
ch = md.render_line('<img src="pics/plot.png" alt="A plot"> and <i>it</i> <!-- hidden -->')
check(text_of(ch):find("A plot", 1, true) and not text_of(ch):find("hidden", 1, true), "img alt shown, comments hidden")
api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# %% [markdown]",
  "# |<h2>Course:</h2>|<h1>Title</h1>|",
  "# |-|:-:|",
  "# |a|b|",
  "# <br>",
  "# # Big heading",
  "",
  "# %%",
  "1",
})
api.nvim_win_set_cursor(0, { 9, 0 })
nb.render(buf)
do
  local inline_rows, above, rule = {}, false, nil
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
    local d = m[4]
    if d.virt_text_pos == "inline" and d.virt_text then
      inline_rows[m[2]] = (inline_rows[m[2]] or "") .. text_of(d.virt_text)
    end
    if d.virt_lines_above then
      above = true
    end
    if d.virt_lines and d.virt_lines[1][1] and d.virt_lines[1][1][2] == "UraynusMdH1Rule" then
      rule = vim.fn.strdisplaywidth(d.virt_lines[1][1][1])
    end
  end
  check((inline_rows[1] or ""):find("│ Course: │", 1, true) and not (inline_rows[1] or ""):find("<h2>", 1, true), "table row drawn with borders, HTML gone")
  check((inline_rows[2] or ""):find("┼", 1, true) and above, "table separator and top border")
  check(rule == #"Big heading", "H1 has a rule as long as its text")
end

-- toolbar
local tb = require("uraynus.toolbar")
local bar = tb.render()
check(bar:find("UraynusClick", 1, true) and bar:find("Run", 1, true), "toolbar has clickable Run buttons")
check(vim.wo.winbar:find("uraynus", 1, true) ~= nil, "toolbar attached to the window")
vim.cmd("vsplit")
vim.cmd("vertical resize 40")
check(not tb.render():find("Run all", 1, true), "narrow window: icons only")
vim.cmd("only")

-- edited since run, folded outputs, error on its line, outline
vim.cmd("only")
api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# %% [markdown]",
  "# # One **bold**",
  "# ```",
  "# # not a heading",
  "# ```",
  "# ## Two",
  "",
  "# %%",
  "x = 'out'",
  "print(x)",
  "",
  "# %%",
  "y = 1",
  "{}['west']",
})
nb.run("all")
do
  local function cells()
    local l = nb.layout(buf)
    return l[2], st.cells[l[2].id] or {}, l[3], st.cells[l[3].id] or {}
  end
  check(vim.wait(20000, function()
    local _, a, _, b = cells()
    return a.state == "done" and b.state == "error"
  end, 50), "cells ran (one fails on purpose)")
  local function screen()
    nb.render(buf)
    local t = {}
    for _, m in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
      if m[4].virt_text then
        t[#t + 1] = m[2] .. ":" .. text_of(m[4].virt_text)
      end
      for _, l in ipairs(m[4].virt_lines or {}) do
        t[#t + 1] = text_of(l)
      end
    end
    return table.concat(t, "\n")
  end
  local out = screen()
  check(out:find("13:    ← KeyError: 'west'", 1, true), "the failing line says why")
  check(out:find("line 2  {}['west']", 1, true) and not out:find("Traceback (most", 1, true), "short traceback")
  check(not out:find("edited since run", 1, true), "fresh outputs aren't marked")
  local c, cs = cells()
  api.nvim_buf_set_lines(buf, c.first, c.first + 1, false, { "x = 'new'" })
  check(screen():find("edited since run", 1, true), "edited cell is marked")
  api.nvim_buf_set_lines(buf, c.first, c.first + 1, false, { "x = 'out'" })
  check(not screen():find("edited since run", 1, true), "undoing the edit clears the mark")
  nb.toggle_output(c.id)
  check(cs.folded and screen():find("▸  1 line of output", 1, true) ~= nil or screen():find("▸   1 line of output", 1, true) ~= nil, "folded output is one line")
  nb.toggle_output(c.id)
  check(screen():find("▾   out", 1, true) ~= nil, "unfolded output is back")
  local heads = {}
  for _, h in ipairs(nb.headings(buf)) do
    heads[#heads + 1] = h.level .. h.text .. "@" .. h.row
  end
  check(table.concat(heads, ",") == "1One bold@1,2Two@5", "outline skips code fences (" .. table.concat(heads, ",") .. ")")
end

-- diagnostics filter: IPython syntax is not an error, real errors stay
local lsp = require("uraynus.lsp")
api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# %%",
  "%matplotlib inline",
  "!ls",
  "undefined_name",
  "",
  "# %%",
  "def f():",
  "    x",
})
nb.sync(buf)
local kept = lsp.filter(buf, {
  { lnum = 1, col = 0, message = "Expected expression", source = "Pyright" },
  { lnum = 2, col = 0, message = "Expected expression", source = "Pyright" },
  { lnum = 3, col = 0, message = "Expression value is unused", code = "reportUnusedExpression" },
  { lnum = 3, col = 0, message = '"undefined_name" is not defined', code = "reportUndefinedVariable" },
  { lnum = 7, col = 4, message = "Expression value is unused", code = "reportUnusedExpression" },
})
local msgs = {}
for _, d in ipairs(kept) do
  msgs[#msgs + 1] = d.lnum .. ":" .. d.message
end
check(#kept == 2, "filter keeps real diagnostics only (" .. table.concat(msgs, " | ") .. ")")

vim.bo[buf].modified = false
print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
vim.cmd(failures == 0 and "qa!" or "cq!")
