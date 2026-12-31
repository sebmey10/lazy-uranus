-- Headless test of crash recovery and of files that can't be opened as notebooks:
--   nvim --headless -u NONE -c "luafile tests/recovery.lua"
-- It drives lua/uraynus/recovery.lua and the engine without the rest of the front end,
-- and starts itself again as the Neovim that crashes.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/tests/lib/?.lua;" .. package.path
local engine = require("engine")
require("uraynus").setup({})
local rpc = require("uraynus.rpc")
local recovery = require("uraynus.recovery")
local api = vim.api

api.nvim_create_autocmd("VimLeavePre", {
  callback = function()
    recovery.leave()
    rpc.stop(2000)
  end,
})

local function read(path)
  local f = io.open(path, "rb")
  local s = f and f:read("a")
  if f then
    f:close()
  end
  return s
end

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

--- What the front end does with a notebook, without any of the looks.
local function open(path, recover, buf)
  local res, err = rpc.request_sync("open", { path = path, reload = true, recover = recover })
  assert(res, err)
  if not buf then
    vim.cmd.enew()
    buf = api.nvim_get_current_buf()
    api.nvim_buf_set_name(buf, path)
  end
  api.nvim_buf_set_lines(buf, 0, -1, false, res.lines)
  vim.bo[buf].modified = recover or false
  recovery.attach(buf, function()
    return { nb = res.nb, lines = api.nvim_buf_get_lines(buf, 0, -1, false), markers = res.markers }
  end)
  recovery.opened(buf, res, function()
    open(path, true, buf)
  end)
  return buf, res
end

-- ───────────── the Neovim that crashes ─────────────
if vim.env.LU_CHILD then
  local path, how = vim.env.LU_CHILD, vim.env.LU_HOW
  local buf = open(path)
  api.nvim_buf_set_lines(buf, 1, 2, false, { "typed = 'in " .. how .. "'" })
  -- a hangup comes when the text was just sent, a crash when the copy is on disk
  vim.defer_fn(function()
    if how == "quit" then
      vim.cmd("qa!")
    end
    write(path .. ".ready", "")
  end, how == "hangup" and 1200 or 4500)
  return
end

local failures = 0
local function check(ok, msg, ...)
  print((ok and "ok   " or "FAIL ") .. msg)
  if not ok then
    failures = failures + 1
    print(vim.inspect({ ... }))
  end
end

local dir = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(dir, "p")
vim.env.XDG_STATE_HOME = dir .. "/state"
local copies = engine.recovery_folder(vim.env.XDG_STATE_HOME)

local function notebook(name)
  local path = dir .. "/" .. name .. ".ipynb"
  write(
    path,
    '{"cells":[{"cell_type":"code","execution_count":1,"metadata":{},"source":["x = 1"],'
      .. '"outputs":[{"output_type":"stream","name":"stdout","text":["hi"]}]}],'
      .. '"metadata":{},"nbformat":4,"nbformat_minor":4}'
  )
  return path
end

local function copies_of(name)
  return vim.fn.glob(copies .. "/" .. name .. "-*.ipynb", false, true)
end

local messages, asked, answer = {}, {}, nil
vim.notify = function(msg)
  table.insert(messages, msg)
end
vim.ui.select = function(items, opts, cb)
  table.insert(asked, opts.prompt)
  local a = table.remove(answer or {}, 1)
  assert(a == nil or vim.tbl_contains(items, a))
  cb(a)
end

local function run_child(path, how, signal)
  local job = vim.fn.jobstart(
    { vim.v.progpath, "--headless", "-u", "NONE", "-c", "luafile " .. root .. "/tests/recovery.lua" },
    { env = { LU_CHILD = path, LU_HOW = how } }
  )
  if signal then
    assert(vim.wait(20000, function()
      return vim.uv.fs_stat(path .. ".ready") ~= nil
    end, 50))
    vim.uv.kill(vim.fn.jobpid(job), signal)
  end
  vim.fn.jobwait({ job }, 20000)
  vim.wait(800) -- its engine follows
end

-- ───────────── crashes ─────────────
local ways = { { "crash", "sigkill" } }
if vim.fn.has("win32") == 0 then
  table.insert(ways, { "hangup", "sighup" }) -- on Windows only a console window can send it
end
for _, case in ipairs(ways) do
  local how, signal = case[1], case[2]
  local path = notebook(how)
  run_child(path, how, signal)
  asked, answer = {}, { "Show diff", "Restore" }
  local buf, opened = open(path)
  vim.wait(2000, function()
    return #api.nvim_list_tabpages() == 2
  end, 10)
  check(#api.nvim_list_tabpages() == 2, how .. ": the diff opens in a tab")
  check(api.nvim_get_current_line() ~= "" and vim.wo.diff, how .. ": and shows the unsaved side")
  vim.cmd.tabclose()
  vim.wait(2000, function()
    return vim.bo[buf].modified
  end, 10)
  check(#asked == 2 and asked[1]:find("Unsaved changes to " .. how), how .. ": asked, and again after the diff", asked)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  check(lines[2] == "typed = 'in " .. how .. "'", how .. ": the text is back", lines)
  check(vim.bo[buf].modified, how .. ": as an unsaved change")
  local res, err = rpc.request_sync("save", { nb = opened.nb, lines = lines, markers = {} })
  check(res, how .. ": saves", err)
  check((read(path) or ""):find("typed = 'in " .. how, 1, true), how .. ": the text is in the file")
  check(#copies_of(how) == 0, how .. ": no copies are left", copies_of(how))
  vim.cmd("bwipeout! " .. buf)
end

-- ───────────── leaving on purpose ─────────────
local path = notebook("quit")
run_child(path, "quit")
asked = {}
local buf = open(path)
vim.wait(300)
check(#asked == 0 and #copies_of("quit") == 0, ":qa! gives the changes up", asked)

-- ───────────── two editors ─────────────
messages = {}
local job = vim.fn.jobstart(
  { vim.v.progpath, "--headless", "-u", "NONE", "-c", "luafile " .. root .. "/tests/recovery.lua" },
  { env = { LU_CHILD = notebook("shared"), LU_HOW = "crash" } }
)
vim.wait(3000)
local other = open(dir .. "/shared.ipynb")
check(messages[1] and messages[1]:find("also open in another Neovim"), "a second editor is announced", messages)
open(dir .. "/shared.ipynb", false, other)
vim.uv.kill(vim.fn.jobpid(job), "sigkill")

-- ───────────── undo to the saved text, discard ─────────────
api.nvim_buf_set_lines(buf, 1, 2, false, { "y = 2" })
vim.wait(6000, function()
  return #copies_of("quit") == 1
end, 50)
check(#copies_of("quit") == 1, "a copy appears a moment after typing")
vim.cmd("bwipeout! " .. buf)
vim.wait(1000, function()
  return #copies_of("quit") == 0
end, 50)
check(#copies_of("quit") == 0, "closing the buffer without saving removes it")

-- ───────────── the engine crashes, Neovim doesn't ─────────────
path = notebook("engine")
local res
buf, res = open(path)
local ids = res.markers
api.nvim_buf_set_lines(buf, 1, 2, false, { "y = 2" })
vim.wait(6000, function()
  return #copies_of("engine") == 1
end, 50)
engine.kill(engine.pid())
vim.wait(5000, function()
  return not rpc.running()
end, 10)
local text = api.nvim_buf_get_lines(buf, 0, -1, false)
res = rpc.request_sync("open", { path = path, recover = true, lines = text, markers = ids })
check(res and vim.deep_equal(res.markers, ids), "the engine finds the same cells again", res)
check(res and res.cells[1] and res.cells[1].count == 1, "and their outputs")
rpc.request_sync("save", { nb = res.nb, lines = text, markers = ids })
check(read(path):find('"y = 2"', 1, true) and read(path):find('"hi"', 1, true), "saving works again", read(path))
check(not read(path):find('"id"', 1, true), "without ids in a file that has none")
check(#copies_of("engine") == 0, "no copies are left", copies_of("engine"))

-- ───────────── files that are no notebooks ─────────────
messages = {}
for name, text in pairs({
  conflict = "{\n<<<<<<< HEAD\n}\n",
  dos = "a\r\nb\r\n",
  bom = "\239\187\191{x\n",
  latin1 = "\xe9\n",
  binary = "\xff\xfe{\0\n",
}) do
  local p = dir .. "/" .. name .. ".ipynb"
  write(p, text)
  local _, err = rpc.request_sync("open", { path = p })
  check(err, name .. ": refused")
  vim.cmd.enew()
  local b = api.nvim_get_current_buf()
  recovery.open_raw(b, p, err)
  recovery.write_raw(b, p)
  check(read(p) == text, name .. ": shown as text and written back unchanged", read(p))
end
vim.cmd.enew()
local b = api.nvim_get_current_buf()
write(dir .. "/secret.ipynb", "precious")
recovery.open_raw(b, dir .. "/no such file.ipynb", "no permission")
recovery.write_raw(b, dir .. "/secret.ipynb")
check(read(dir .. "/secret.ipynb") == "precious", "a buffer that shows nothing can't replace a file")
check(not vim.bo[b].modifiable, "and can't be typed in")

vim.fn.delete(dir, "rf")
print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
vim.cmd(failures == 0 and "qa!" or "cquit 1")
