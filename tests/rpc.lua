-- The connection to the engine: blocking requests, a crash, picking up after it.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/tests/lib/?.lua;" .. package.path
local engine = require("engine")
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
local path = vim.fn.tempname() .. ".ipynb"
local opened = rpc.request_sync("open", { path = path })
check(opened and vim.fs.normalize(opened.nb) == vim.fs.normalize(path), "open answers")
local id = opened.nb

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

-- what comes right behind an answer waits until the answer is put to use: a cell can end at
-- the moment its notebook is read again
local turns = {}
engine.freeze(engine.pid())
local soon = assert(vim.uv.new_timer())
soon:start(50, 0, function()
  rpc.request("hello", {}, function()
    table.insert(turns, "behind")
  end)
  soon:start(50, 0, function()
    engine.thaw(engine.pid())
    vim.uv.sleep(200) -- then both are there
  end)
end)
res = rpc.request_sync("hello", {})
table.insert(turns, "used")
vim.wait(2000, function() return #turns == 2 end)
check(res and vim.deep_equal(turns, { "used", "behind" }), "nothing comes between an answer and its use: " .. table.concat(turns, " "))

-- a message much bigger than a pipe's buffer
local lines = { "# %%" }
for i = 1, 60000 do
  lines[#lines + 1] = ("x%d = %q"):format(i, ("é"):rep(20))
end
res = rpc.request_sync("sync", { nb = id, lines = lines, markers = { { line = 0, id = opened.markers[1].id } } })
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
local old = engine.pid()
local exits = 0
local on_exit = rpc.handlers._exit
rpc.handlers._exit = function()
  exits = exits + 1
end
engine.freeze(old)
local timer = assert(vim.uv.new_timer())
timer:start(200, 0, function()
  engine.kill(old)
end)
local start = vim.uv.hrtime()
res, err = rpc.request_sync("sync", { nb = id })
check(res == nil and err ~= nil and (vim.uv.hrtime() - start) / 1e6 < 1500, "a dead engine fails the request at once: " .. tostring(err))
check(vim.wait(2000, function() return exits == 1 end), "exit handler called once")
check(#notes == 1 and notes[1]:find("notebook engine stopped") ~= nil, "one message says so")
check(not rpc.running(), "not running")

-- the next request starts a new one, which gets the buffer as it is
res = rpc.request_sync("open", {
  path = path,
  lines = { "# %%", "a = 1", "# %%", "b = 2" },
  markers = { { line = 0, id = "one" }, { line = 2, id = "two" } },
})
check(res and res.markers[2].id == "two" and res.lines[2] == "a = 1", "a new engine takes over the buffer")
check(engine.pid() ~= old, "in a new process")

-- an engine that hangs
engine.freeze(engine.pid())
start = vim.uv.hrtime()
res, err = rpc.request_sync("sync", { nb = id }, 1300)
check(res == nil and err:find("does not answer") ~= nil and (vim.uv.hrtime() - start) / 1e6 < 2000, "a hanging engine doesn't hang Neovim")
engine.thaw(engine.pid())
check(rpc.request_sync("hello", {}) ~= nil, "and it can come back")

-- stopped on purpose
notes = {}
old = engine.pid()
rpc.stop()
check(exits == 2 and not rpc.running(), "stop")
check(rpc.request_sync("hello", {}) ~= nil and engine.pid() ~= old, "the next request starts another")
vim.wait(1500, function() return vim.uv.kill(old, 0) ~= 0 end)
check(vim.uv.kill(old, 0) ~= 0 and #notes == 0, "the old one went quietly")

-- it dies, and a request comes before anybody could say so: first the end of the old one, or
-- it would be taken for the end of the new one
exits = 0
engine.kill(engine.pid())
vim.wait(5000, function() return not rpc.running() end, 1, true) -- without what is scheduled
local before = exits
local at_start
rpc.request("hello", {}, function() end)
at_start = exits
vim.wait(200)
check(before == 0 and at_start == 1 and exits == 1 and rpc.running(), "a new engine starts when the end of the old one is told")
rpc.handlers._exit = on_exit

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
vim.cmd(failures == 0 and "qa!" or "cq!")
