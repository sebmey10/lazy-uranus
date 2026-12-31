-- Interrupt, restart and image outputs.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
vim.cmd("runtime plugin/uraynus.lua")
require("uraynus").setup({})
local failures = 0
local function check(cond, msg)
  print((cond and "ok   " or "FAIL ") .. msg)
  if not cond then
    failures = failures + 1
  end
end
local path = vim.fn.tempname() .. ".ipynb"
vim.cmd.edit(path)
local buf = vim.api.nvim_get_current_buf()
local nb = require("uraynus.notebook")
local actions, kernel = require("uraynus.actions"), require("uraynus.kernel")
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# %%",
  "import time; x = 7; time.sleep(30)",
  "# %%",
  "import matplotlib.pyplot as plt; plt.plot([1, 2, 3]); plt.show()",
})
vim.api.nvim_win_set_cursor(0, { 2, 0 })
actions.run("cell")
local function cell(i)
  return nb.bufs[buf].cells[nb.layout(buf)[i].id] or {}
end
check(vim.wait(30000, function() return cell(1).state == "running" end, 50), "cell running")
vim.wait(500) -- let the code actually enter time.sleep (same race exists in Jupyter)
kernel.interrupt()
check(vim.wait(10000, function() return cell(1).state == "error" end, 50), "interrupt -> error state")
local txt = vim.inspect(cell(1).rendered)
check(txt:find("stopped at line") ~= nil and not txt:find("KeyboardInterrupt"), "says where it stopped, not an error wall")

vim.api.nvim_win_set_cursor(0, { 4, 0 })
actions.run("cell")
check(vim.wait(120000, function() return cell(2).state == "done" end, 50), "plot cell done") -- the first import takes long
local imgs = (cell(2).rendered or {}).images or {}
check(#imgs == 1 and vim.uv.fs_stat(imgs[1].path) ~= nil, "plot written as image file")

kernel.restart()
check(vim.wait(30000, function() return (nb.bufs[buf].kernel or {}).state == "idle" end, 50), "kernel restarted")
vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "# %%", "'x' in dir()" })
vim.api.nvim_win_set_cursor(0, { 6, 0 })
actions.run("cell")
check(vim.wait(30000, function() return cell(3).state == "done" end, 50), "ran after restart")
check(vim.inspect(cell(3).rendered):find("False") ~= nil, "restart cleared the namespace")
print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
vim.cmd(failures == 0 and "qa!" or "cq!")
