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
local actions = require("uraynus.actions")
local view = require("uraynus.view")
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
actions.run("all")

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
view.sync(buf)

local mine = view.views[vim.api.nvim_get_current_win()]
local texts = {}
for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, mine.ns, 0, -1, { details = true })) do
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

local label = {}
for _, chunk in ipairs(require("uraynus.box").label(mine, nb.layout(buf)[2])) do
  label[#label + 1] = chunk[1]
end
check(table.concat(label):match("^1  %d+ms$") ~= nil, "the box shows the count and the time (" .. table.concat(label) .. ")")

vim.cmd.write()
local json = vim.fn.json_decode(table.concat(vim.fn.readfile(path), "\n"))
check(#json.cells == 4, "saved 4 cells")
check(json.cells[1].cell_type == "markdown" and json.cells[1].source[1] == "# Title", "markdown cell saved")
check(json.cells[3].outputs[1].data["text/plain"][1] == "42", "outputs saved")
check(json.metadata.kernelspec.name == "python3", "kernelspec recorded")
check(not vim.bo[buf].modified, "buffer not modified after write")

-- cell operations keep outputs attached to their cells
vim.api.nvim_win_set_cursor(0, { 9, 0 })
actions.move(-1)
view.sync(buf)
local layout = nb.layout(buf)
check(layout[2].id == json.cells[3].id, "moved cell keeps its id")
check(nb.bufs[buf].cells[layout[2].id].count == 2, "moved cell keeps its output")
actions.set_kind("markdown")
check(nb.layout(buf)[2].kind == "markdown", "convert cell to markdown")
vim.cmd("silent! undo")

-- reopen from disk
vim.cmd("bwipeout!")
vim.cmd.edit(path)
buf = vim.api.nvim_get_current_buf()
view.sync(buf)
local n = 0
for _ in pairs(nb.bufs[buf].cells) do
  n = n + 1
end
check(n == 3, "outputs restored when reopening (" .. n .. ")")

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
vim.cmd(failures == 0 and "qa!" or "cq!")
