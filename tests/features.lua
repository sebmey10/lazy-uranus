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
local actions = require("uraynus.actions")
local view = require("uraynus.view")
local path = vim.fn.tempname() .. ".ipynb"
vim.cmd.edit(path)
local buf = api.nvim_get_current_buf()
vim.fn.system({ "python3", "-c", "import matplotlib" })
local has_mpl = vim.v.shell_error == 0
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
actions.run("all")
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
    view.sync(buf)
    local fg, bg = unpack(require("uraynus.ui").resolve_hl(px))
    local colour = api.nvim_get_hl(0, { name = fg }).fg or api.nvim_get_hl(0, { name = bg }).bg
    check(colour ~= nil, "block highlight has a colour (" .. px .. ")")
  end
else
  print("skip plot checks (matplotlib not installed)")
end

-- text cells: what each line gets
do
  local groups, hidden = {}, 0
  view.sync(buf)
  for _, line in ipairs(nb.layout(buf)[1].markdown) do
    for _, m in ipairs(line.marks) do
      if m[2].hl_group then
        groups[m[2].hl_group] = true
      end
      hidden = hidden + (m[2].conceal and 1 or 0)
    end
  end
  check(groups.UraynusMdH1, "heading highlighted")
  check(groups.UraynusMdBold and groups.UraynusMdItalic, "bold and italic spans")
  check(groups.UraynusMdCode, "inline code span")
  check(groups.UraynusMdLink, "link label")
  check(groups.UraynusMdQuote, "block quote")
  check(groups.UraynusMdBullet, "list bullet")
  check(hidden >= 8, "markdown signs hidden (" .. hidden .. ")")
end

-- new cells
do
  local n = #nb.layout(buf)
  actions.insert("below", "markdown")
  check(#nb.layout(buf) == n + 1 and api.nvim_get_current_line() == "# ", "a new text cell is ready for text")
  actions.delete()
  api.nvim_win_set_cursor(0, { 8, 0 })
  actions.insert("below")
  local row = api.nvim_win_get_cursor(0)[1] - 1
  local c = nb.cell_at(buf, row)
  check(c.kind == "code" and c.anchor == row and c.row == row - 1, "a new code cell has a line to type on")
  actions.delete()
  check(#nb.layout(buf) == n, "and is gone after deleting it")
end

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
view.sync(buf)
do
  local lines = nb.layout(buf)[1].markdown
  local first = text_of(lines[1].whole)
  check(first:find("│ Course: │", 1, true) and not first:find("<h2>", 1, true), "table row drawn with borders, HTML gone")
  check(text_of(lines[2].whole):find("┼", 1, true) and lines[1].above and lines[3].below, "table separator and borders")
  check(vim.fn.strdisplaywidth(lines[5].below[1][1]) == #"Big heading", "H1 has a rule as long as its text")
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
actions.run("all")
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
    vim.o.lines = 60
    view.sync(buf)
    vim.cmd("redraw")
    local rows = {}
    for r = 1, vim.o.lines do
      local t = {}
      for k = 1, vim.o.columns do
        t[k] = vim.fn.screenstring(r, k)
      end
      rows[r] = table.concat(t)
    end
    return table.concat(rows, "\n")
  end
  local out = screen()
  check(out:find("{}['west']    ← KeyError: 'west'", 1, true), "the failing line says why")
  check(out:find("line 2  {}['west']", 1, true) and not out:find("Traceback (most", 1, true), "short traceback")
  check(not out:find("edited since run", 1, true), "fresh outputs aren't marked")
  local c, cs = cells()
  api.nvim_buf_set_lines(buf, c.first, c.first + 1, false, { "x = 'new'" })
  check(screen():find("edited since run", 1, true), "edited cell is marked")
  api.nvim_buf_set_lines(buf, c.first, c.first + 1, false, { "x = 'out'" })
  check(not screen():find("edited since run", 1, true), "undoing the edit clears the mark")
  actions.toggle_output(c)
  view.sync(buf)
  check(cs.folded and screen():find("▸   1 line of output", 1, true) ~= nil, "folded output is one line")
  actions.toggle_output(c)
  view.sync(buf)
  check(screen():find("▾   out", 1, true) ~= nil, "unfolded output is back")
  local heads = {}
  for _, h in ipairs(require("uraynus.sections").headings(buf)) do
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
