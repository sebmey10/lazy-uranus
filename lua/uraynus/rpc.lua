-- JSON-lines RPC with the `uraynus` engine process (docs/PROTOCOL.md).
--
-- Messages are read as they come but handled one after the other on the main loop, in
-- order. A blocking request waits without running anything else, so nothing changes
-- under the code that makes it.
local ui = require("uraynus.ui")

local M = {}

local api = vim.api
local NOT_RUNNING = "the notebook engine is not running"

local proc = nil ---@type vim.SystemObj?
local next_id = 0
local callbacks = {} ---@type table<integer, fun(err?: string, result?: any)>
local arrived = {} ---@type table<integer, true> ids of requests whose answer is in the inbox
local inbox, first, last = {}, 1, 0 -- messages read but not handled yet
M.handlers = {} ---@type table<string, fun(params: table)>
M.version = nil

local leaving = false -- Neovim is quitting: don't start another engine
local tell_end ---@type fun()? says that the engine died, before another one starts

local function handle(msg)
  if msg.id ~= nil then
    local cb = callbacks[msg.id]
    callbacks[msg.id], arrived[msg.id] = nil, nil
    if cb then
      cb(msg.error, msg.result)
    end
  elseif msg.event then
    local handler = M.handlers[msg.event]
    if handler then
      handler(msg.params or {})
    end
  end
end

---@param answer? integer id of the request whose answer is the last to handle for now
local function handle_inbox(answer)
  while first <= last do
    local msg = inbox[first]
    inbox[first] = nil
    first = first + 1
    local ok, err = xpcall(handle, debug.traceback, msg)
    if not ok then
      ui.notify(tostring(err), "ERROR")
    end
    if answer and msg.id == answer then
      return vim.schedule(handle_inbox)
    end
  end
end

local function deliver(msg)
  last = last + 1
  inbox[last] = msg
  if first == last then
    vim.schedule(function()
      handle_inbox()
    end)
  end
end

--- Splits what the engine writes into messages. Runs outside the main loop.
local function reader(is_current)
  local parts = {} -- of a line that hasn't ended yet
  return function(_, data)
    if not is_current() then
      return
    end
    local from = 1
    while data do
      local nl = data:find("\n", from, true)
      if not nl then
        table.insert(parts, data:sub(from))
        return
      end
      table.insert(parts, data:sub(from, nl - 1))
      local ok, msg = pcall(vim.json.decode, table.concat(parts), { luanil = { object = true, array = true } })
      parts, from = {}, nl + 1
      if ok and type(msg) == "table" then
        if msg.id ~= nil then
          arrived[msg.id] = true
        end
        deliver(msg)
      end
    end
  end
end

--- Whoever still waits for an answer gets an error instead.
local function fail_all()
  for id in pairs(callbacks) do
    if not arrived[id] then
      arrived[id] = true
      deliver({ id = id, error = NOT_RUNNING })
    end
  end
end

function M.running()
  return proc ~= nil
end

---@return boolean ok
function M.start()
  if proc or leaving then
    return proc ~= nil
  end
  if tell_end then
    tell_end()
  end
  local bin = require("uraynus.install").bin()
  if not bin then
    return false
  end
  local stderr = ""
  local this
  local function is_current()
    return proc == this
  end
  local ok, err = pcall(vim.system, { bin }, {
    stdin = true,
    stdout = reader(is_current),
    stderr = function(_, data)
      stderr = (stderr .. (data or "")):sub(-2000)
    end,
  }, function(done)
    if not is_current() then
      return -- stopped on purpose
    end
    proc = nil
    fail_all()
    tell_end = function()
      tell_end = nil
      local how = done.signal ~= 0 and ("signal %d"):format(done.signal) or ("exit code %d"):format(done.code)
      local msg = "The notebook engine stopped (%s), and the kernels with it. Your text is safe.\n%s"
      ui.notify(vim.trim(msg:format(how, stderr)), "ERROR")
      if M.handlers._exit then
        M.handlers._exit()
      end
    end
    vim.schedule(function()
      if tell_end then
        tell_end()
      end
    end)
  end)
  if not ok then
    err = tostring(err):gsub("^.-%.lua:%d+: ", "") -- where in Neovim it was noticed
    ui.notify(("Could not start the notebook engine (%s): %s"):format(bin, err), "ERROR")
    return false
  end
  this = err --[[@as vim.SystemObj]]
  proc = this
  M.configure()
  M.request("hello", {}, function(_, res)
    M.version = res and res.version
    local want = require("uraynus.install").version()
    if M.version and want and M.version ~= want and not M._warned then
      M._warned = true
      ui.notify(("The notebook engine is v%s, the plugin v%s. Run :Uraynus build"):format(M.version, want), "WARN")
    end
  end)
  return true
end

--- Send the display options to a running engine.
function M.configure()
  if not proc then
    return
  end
  local cfg = require("uraynus.config")
  M.request("configure", {
    max_lines = cfg.max_output_lines,
    blocks = ui.blocks_option(),
    page = cfg.recolor_plots and ui.page or false,
    width = require("uraynus.view").room(),
    auto_kernel = cfg.auto_kernel,
  }, function(_, changed)
    for _, p in ipairs(changed or {}) do
      M.handlers.redrawn(p)
    end
  end)
end

--- Close the engine's stdin: it shuts every kernel down and exits.
---@param wait? integer ms to wait for it, when Neovim exits
function M.stop(wait)
  local p = proc
  if not p then
    return
  end
  proc = nil
  p:write(nil)
  if wait then
    leaving = true
    p:wait(wait)
    return
  end
  fail_all()
  if M.handlers._exit then
    M.handlers._exit()
  end
end

---@param method string
---@param params table
---@param cb? fun(err?: string, result?: any)
---@return integer? id nil if the engine can't be started
function M.request(method, params, cb)
  if not proc and not M.start() then
    if cb then
      cb(NOT_RUNNING, nil)
    end
    return nil
  end
  next_id = next_id + 1
  callbacks[next_id] = cb
  proc:write(vim.json.encode({ id = next_id, method = method, params = params }) .. "\n")
  return next_id
end

--- Blocking request, for what the editor can't go on without (open, sync, save) and the
--- engine answers at once.
---@param timeout? integer ms
---@return any result, string? err
function M.request_sync(method, params, timeout)
  local result, err
  local id = M.request(method, params, function(e, r)
    err, result = e, r
  end)
  local function answered()
    return arrived[id]
  end
  if id and not vim.wait(1000, answered, 1, true) then
    api.nvim_echo({ { "Waiting for the notebook engine…  <C-c> stops waiting" } }, false, {})
    vim.cmd.redraw()
    vim.wait((timeout or 10000) - 1000, answered, 1, true)
    api.nvim_echo({ { "" } }, false, {})
  end
  if id and not answered() then
    callbacks[id] = nil
    return nil, "the notebook engine does not answer"
  end
  -- what came before the answer first, then the answer. What came behind it is newer: a cell
  -- that ended just now must not be "running" again once the answer is put to use
  handle_inbox(id)
  return result, err
end

return M
