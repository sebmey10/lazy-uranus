-- Headless end-to-end test: nvim --headless -u NONE -l tests/e2e.lua  (or -S)
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
vim.cmd("runtime plugin/uraynus.lua")
require("uraynus").setup({})

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
local path = dir .. "/test.ipynb"
local failures = 0
local function check(cond, msg)
  if cond then
    print("ok   " .. msg)
  else
    failures = failures + 1
    print("FAIL " .. msg)
  end
end

vim.cmd.edit(path)
local buf = vim.api.nvim_get_current_buf()
local nb = require("uraynus.notebook")
check(nb.bufs[buf] ~= nil, "new notebook buffer attached")
check(vim.bo[buf].filetype == "python", "filetype is python")
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# %% [markdown]",
  "# # Title",
  "",
  "# %%",
  "import sys",
  "print('hello from', sys.version_info.major)",
  "",
  "# %%",
  "21 * 2",
  "",
  "# %%",
  "raise ValueError('boom')",
})
vim.api.nvim_win_set_cursor(0, { 5, 0 })
nb.run("all")

local function cell_states()
  local st = nb.bufs[buf]
  local n, done = 0, 0
  for _, cs in pairs(st.cells) do
    n = n + 1
    if cs.state == "done" or cs.state == "error" or cs.state == "aborted" then
      done = done + 1
    end
  end
  return n, done
end
local finished = vim.wait(60000, function()
  local n, done = cell_states()
  return n == 3 and done == 3
end, 50)
check(finished, "all cells executed")
vim.wait(100)
nb.render(buf)

local marks = vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace("uraynus.out"), 0, -1, { details = true })
local texts = {}
for _, m in ipairs(marks) do
  for _, vl in ipairs(m[4].virt_lines or {}) do
    local s = ""
    for _, ch in ipairs(vl) do
      s = s .. ch[1]
    end
    table.insert(texts, s)
  end
end
local all = table.concat(texts, "\n")
check(all:find("hello from 3", 1, true) ~= nil, "stdout rendered")
check(all:find("42", 1, true) ~= nil and not all:find("Out[", 1, true), "execute_result rendered without a label")
check(all:find("ValueError: boom", 1, true) ~= nil, "traceback rendered")

local ui_marks = vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace("uraynus.ui"), 0, -1, { details = true })
local header
for _, m in ipairs(ui_marks) do
  if m[2] == 3 and m[4].virt_text then
    local t = {}
    for _, c in ipairs(m[4].virt_text) do t[#t + 1] = c[1] end
    header = table.concat(t)
  end
end
check(header and header:find(" 1 ", 1, true) and (header:find("▶", 1, true) or header:find(require("uraynus.notebook")._box(true).tl, 1, true)), "prompt shows execution count (" .. tostring(header) .. ")")

vim.cmd.write()
local json = vim.fn.json_decode(table.concat(vim.fn.readfile(path), "\n"))
check(#json.cells == 4, "saved 4 cells")
check(json.cells[1].cell_type == "markdown" and json.cells[1].source[1] == "# Title", "markdown cell saved")
check(json.cells[3].outputs[1].data["text/plain"][1] == "42", "outputs saved")
check(json.metadata.kernelspec.name == "python3", "kernelspec recorded")
check(not vim.bo[buf].modified, "buffer not modified after write")

-- cell operations keep outputs attached to their cells
vim.api.nvim_win_set_cursor(0, { 9, 0 })
nb.move_cell(-1)
nb.render(buf)
local layout = nb.layout(buf)
check(layout[2].id == json.cells[3].id, "moved cell keeps its id")
check(nb.bufs[buf].cells[layout[2].id].count == 2, "moved cell keeps its output")
nb.set_kind("markdown")
check(nb.layout(buf)[2].kind == "markdown", "convert cell to markdown")
vim.cmd("silent! undo")

-- reopen from disk
vim.cmd("bwipeout!")
vim.cmd.edit(path)
buf = vim.api.nvim_get_current_buf()
nb.render(buf)
local n = 0
for _ in pairs(nb.bufs[buf].cells) do
  n = n + 1
end
check(n == 3, "outputs restored when reopening (" .. n .. ")")

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
vim.cmd(failures == 0 and "qa!" or "cq!")
