-- Headless feature test: nvim --headless -u NONE -c "luafile tests/features.lua"
-- Covers run-all outputs (shell/iopub race), plots as colored blocks,
-- rendered markdown cells, the toolbar and the IPython diagnostics filter.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
vim.cmd("runtime plugin/uranus.lua")
require("uranus").setup({})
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
local nb = require("uranus.notebook")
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
    if l[1] and type(l[1][2]) == "string" and l[1][2]:find("^UranusPx_") then
      px = l[1][2]
      break
    end
  end
  check(px ~= nil, "plot is drawn with colored blocks when the terminal has no image support")
  if px then
    nb.render(buf)
    local hl = api.nvim_get_hl(0, { name = px })
    check(hl.fg ~= nil and hl.bg ~= nil, "block highlight has fg and bg (" .. px .. ")")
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
check(groups.UranusMdH1, "heading highlighted")
check(groups.UranusMdBold and groups.UranusMdItalic, "bold and italic spans")
check(groups.UranusMdCode, "inline code span")
check(groups.UranusMdLink, "link label")
check(groups.UranusMdQuote, "block quote")
check(groups.UranusMdBullet, "list bullet")
check(concealed >= 8, "markdown markers concealed (" .. concealed .. ")")

-- Colab-style boxes: code rows carry the cell panel, the cursor's cell is brighter
vim.api.nvim_win_set_cursor(0, { 11, 0 }) -- inside the last code cell
nb.render(buf)
if vim.fn.has("nvim-0.10") == 1 then
  -- outlined boxes: ╭───┬ top on the prompt row, │ ▶ │ button column on code rows
  local strip, top = {}, {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
    local d = m[4]
    if d.virt_text_pos == "inline" and d.virt_text and d.virt_text[1][1] == "│" then
      strip[m[2]] = (strip[m[2]] or "") .. d.virt_text[2][1]
      strip.hl = strip.hl or {}
      strip.hl[m[2]] = d.virt_text[1][2]
    elseif d.virt_text_pos == "overlay" and d.virt_text and d.virt_text[1][1]:find("╭", 1, true) then
      top[m[2]] = true
    end
  end
  check(top[6] and top[9], "code cells are outlined boxes")
  check(strip[7] and strip[10] and strip[10]:find("▶", 1, true), "left button column with ▶")
  check(strip.hl and strip.hl[10] == "UranusCellBorderActive" and strip.hl[7] == "UranusCellBorder", "selected cell box is highlighted")
  check(strip[1] == nil and strip[2] == nil, "markdown cells have no box")
else
  local panel = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
    if m[4].line_hl_group then
      panel[m[2]] = m[4].line_hl_group
    end
  end
  check(panel[6] == "UranusCell" and panel[7] == "UranusCell", "code cell rows sit in a shaded box")
  check(panel[9] == "UranusCellActive" and panel[10] == "UranusCellActive", "selected cell box is highlighted")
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

-- toolbar
local tb = require("uranus.toolbar")
local bar = tb.render()
check(bar:find("UranusClick", 1, true) and bar:find("Run", 1, true), "toolbar has clickable Run buttons")
check(vim.wo.winbar:find("uranus", 1, true) ~= nil, "toolbar attached to the window")
vim.cmd("vsplit")
vim.cmd("vertical resize 40")
check(not tb.render():find("Run all", 1, true), "narrow window: icons only")
vim.cmd("only")

-- diagnostics filter: IPython syntax is not an error, real errors stay
local lsp = require("uranus.lsp")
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
