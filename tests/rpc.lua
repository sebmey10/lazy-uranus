-- The connection to the engine: blocking requests, a crash, picking up after it.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
vim.cmd("runtime plugin/uraynus.lua")
require("uraynus").setup({})
local rpc = require("uraynus.rpc")
local failures = 0
local function check(cond, msg)
  print((cond and "ok   " or "FAIL ") .. msg)
  if not cond then
    failures = failures + 1
  end
end
local notes = {}
vim.notify = function(msg)
  table.insert(notes, msg)
end
local function pid() -- of the newest engine
  return tonumber(vim.fn.systemlist({ "pgrep", "-n", "-P", tostring(vim.fn.getpid()), "uraynus" })[1])
end

local path = vim.fn.tempname() .. ".ipynb"
local opened = rpc.request_sync("open", { path = path })
check(opened and opened.nb == path, "open answers")

-- nothing else runs while a request blocks, and answers keep their order
local order = {}
rpc.request("hello", {}, function()
  table.insert(order, "first")
end)
vim.schedule(function()
  table.insert(order, "scheduled")
end)
local res = rpc.request_sync("hello", {})
check(res.version ~= nil and vim.deep_equal(order, { "first" }), "blocking request: " .. table.concat(order, " "))

-- what comes right after the answer waits until the caller is done with the answer: it may be
-- about the notebook that is just being opened
local late, vim_wait = false, vim.wait
vim.wait = function(...)
  vim.wait = vim_wait
  rpc.request("hello", {}, function()
    late = true
  end)
  vim.uv.sleep(100)
  return vim_wait(...)
end
rpc.request_sync("hello", {})
check(not late and vim.wait(1000, function() return late end), "what comes after the answer is handled later")

-- a message much bigger than a pipe's buffer
local lines = { "# %%" }
for i = 1, 60000 do
  lines[#lines + 1] = ("x%d = %q"):format(i, ("é"):rep(20))
end
res = rpc.request_sync("sync", { nb = path, lines = lines, markers = { { line = 0, id = opened.markers[1].id } } })
check(res and res.markers[1].id == opened.markers[1].id, "3 MB notebook synced")
res = rpc.request_sync("open", { path = path })
check(res and #res.lines == #lines and res.lines[60001] == lines[60001], "and read back")

local _, err = rpc.request_sync("open", { path = "/dev/null/x.ipynb", reload = true })
_, err = rpc.request_sync("sync", { nb = "nope" })
check(err == "notebook is not open", "errors come back as errors")

-- a broken handler is reported and doesn't stop the rest
local kept = rpc.handlers.log
rpc.handlers.log = function()
  error("oops")
end
notes = {}
local seen = false
rpc.request("hello", { x = 1 }, function()
  error("oops too")
end)
rpc.request("hello", {}, function()
  seen = true
end)
check(vim.wait(2000, function() return seen end), "a failing callback stops nothing")
check(#notes == 1 and notes[1]:find("oops too") ~= nil, "and is reported once")
rpc.handlers.log = kept

-- the engine is killed while a request waits
notes = {}
local old = pid()
local exits = 0
local on_exit = rpc.handlers._exit
rpc.handlers._exit = function()
  exits = exits + 1
end
vim.uv.kill(old, "sigstop")
local timer = assert(vim.uv.new_timer())
timer:start(200, 0, function()
  vim.uv.kill(old, "sigkill")
end)
local start = vim.uv.hrtime()
res, err = rpc.request_sync("sync", { nb = path })
check(res == nil and err ~= nil and (vim.uv.hrtime() - start) / 1e6 < 1500, "a dead engine fails the request at once: " .. tostring(err))
check(vim.wait(2000, function() return exits == 1 end), "exit handler called once")
check(#notes == 1 and notes[1]:find("signal 9") ~= nil, "one message says so")
check(not rpc.running(), "not running")

-- the next request starts a new one, which gets the buffer as it is
res = rpc.request_sync("open", {
  path = path,
  lines = { "# %%", "a = 1", "# %%", "b = 2" },
  markers = { { line = 0, id = "one" }, { line = 2, id = "two" } },
})
check(res and res.markers[2].id == "two" and res.lines[2] == "a = 1", "a new engine takes over the buffer")
check(pid() ~= old, "in a new process")

-- an engine that hangs
vim.uv.kill(pid(), "sigstop")
start = vim.uv.hrtime()
res, err = rpc.request_sync("sync", { nb = path }, 1300)
check(res == nil and err:find("does not answer") ~= nil and (vim.uv.hrtime() - start) / 1e6 < 2000, "a hanging engine doesn't hang Neovim")
vim.uv.kill(pid(), "sigcont")
check(rpc.request_sync("hello", {}) ~= nil, "and it can come back")

-- stopped on purpose
notes = {}
old = pid()
rpc.stop()
check(exits == 2 and not rpc.running(), "stop")
check(rpc.request_sync("hello", {}) ~= nil and pid() ~= old, "the next request starts another")
vim.wait(1500, function() return vim.uv.kill(old, 0) ~= 0 end)
check(vim.uv.kill(old, 0) ~= 0 and #notes == 0, "the old one went quietly")
rpc.handlers._exit = on_exit

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
vim.cmd(failures == 0 and "qa!" or "cq!")
