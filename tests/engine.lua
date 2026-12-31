-- The engine dies while a notebook is open: nvim --headless -u NONE -c "luafile tests/engine.lua"
-- Needs a Python with ipykernel, like e2e.lua.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

local c = child.new({ lines = 40, columns = 100, setup = [[
  _G.events = {}
  vim.api.nvim_create_autocmd("User", {
    pattern = { "UraynusCellDone", "UraynusKernel" },
    callback = function(ev) table.insert(_G.events, { ev.match, ev.data }) end,
  })
  _G.notes = {}
  vim.notify = function(m) table.insert(_G.notes, m) end
]] })
c.open({ { "x = 20 + 1\nprint(x)" }, { "# Notes", "markdown" }, { "y = x * 2\ny" } })

local function wait_for(text, ms)
  return vim.wait(ms or 40000, function()
    return c.find(text) ~= nil
  end, 100)
end
local function kill()
  local pid = c.lua([[
    for _, pid in ipairs(vim.api.nvim_get_proc_children(vim.fn.getpid())) do
      if (vim.api.nvim_get_proc(pid) or {}).name == "uraynus" then return pid end
    end
  ]])
  vim.uv.kill(pid, "sigkill")
  return vim.wait(5000, function()
    return not c.lua("return require('uraynus.rpc').running()")
  end, 20)
end
local function saved()
  return vim.json.decode(table.concat(vim.fn.readfile(c.path), "\n"))
end

c.keys("\\jr")
c.lua("require('uraynus.actions').run('cell')")
check(c.find("starting…") ~= nil or wait_for("starting…", 2000), "the toolbar says that the kernel is starting")
check(wait_for("▾   21"), "the first cell ran")
check(#c.lua("return _G.notes") == 0, "without any message: " .. table.concat(c.lua("return _G.notes"), " | "))
local events = c.lua("return _G.events")
local done, kernel
for _, e in ipairs(events) do
  if e[1] == "UraynusCellDone" then
    done = e[2]
  elseif e[2].state == "idle" then
    kernel = e[2]
  end
end
check(done and done.id == "cell1" and done.state == "done" and done.elapsed and done.buf > 0, "User UraynusCellDone: " .. vim.inspect(done, { newline = " ", indent = "" }))
check(kernel and kernel.buf == done.buf, "User UraynusKernel")

-- unsaved edits, then a crash
c.keys("ggjA + 1<Esc>Goz = 5<Esc>")
local before = c.lua("return vim.tbl_map(function(x) return x.id end, nb.layout(buf))")
check(kill(), "engine killed")
check(c.find("▾   21") ~= nil, "outputs are still shown")
c.keys("oedited = True<Esc>")
c.lua("vim.cmd.write()")
local json = saved()
check(#json.cells == 3 and table.concat(json.cells[3].source):find("edited = True", 1, true) ~= nil, "saving works, with the edits")
check(json.cells[1].id == "cell1" and table.concat(json.cells[1].source):find("20 + 1 + 1", 1, true) ~= nil, "in the right cells")
check(vim.deep_equal(before, c.lua("return vim.tbl_map(function(x) return x.id end, nb.layout(buf))")), "cells keep their ids")
check(c.find("▾   21") ~= nil, "and their outputs")
check(c.find("edited since run") ~= nil, "which are marked as old")

check(kill(), "engine killed again")
c.keys("gg")
c.lua("require('uraynus.actions').run('cell')")
check(wait_for("▾   22"), "running works after a crash")
check(c.errors() == "", "no errors " .. c.errors())
c.stop()
finish()
