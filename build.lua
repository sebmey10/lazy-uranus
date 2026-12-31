-- Run by lazy.nvim after an install or update: get the engine that belongs to this version.
-- lazy.nvim runs it in a coroutine; what is yielded shows as the plugin's status.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
package.loaded["uraynus.install"] = nil -- an update may have changed it
local install = require("uraynus.install")

if install.bin() and not install.built_here() then
  return -- this update didn't touch the engine
end

local task = require("lazy.async").running()
local status, result
install.install(function(text, done)
  status = text .. (done and (" %d%%"):format(math.floor(done * 20) * 5) or "")
end, function(ok, message)
  result = { ok = ok, message = message }
end)
local shown
while not result do
  if status ~= shown then
    shown = status
    coroutine.yield(status)
  end
  task:sleep(100)
end
if not result.ok then
  error(result.message, 0)
end
