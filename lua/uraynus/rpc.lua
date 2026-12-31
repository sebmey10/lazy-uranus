-- JSON-lines RPC with the `uraynus` engine process.
local M = {}

local job = nil ---@type integer?
local partial = ""
local next_id = 0
local callbacks = {} ---@type table<integer, fun(err?: string, result?: any)>
M.handlers = {} ---@type table<string, fun(params: table)>
M.version = nil

local function dispatch(line)
  if line == "" then
    return
  end
  local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  if not ok or type(msg) ~= "table" then
    return
  end
  if msg.id ~= nil then
    local cb = callbacks[msg.id]
    callbacks[msg.id] = nil
    if cb then
      cb(msg.error, msg.result)
    end
  elseif msg.event and not M.stopping then
    -- (while Neovim quits, the engine reports kernels going away: nothing to show)
    local h = M.handlers[msg.event]
    if h then
      local okh, err = pcall(h, msg.params or {})
      if not okh then
        vim.notify("lazy-uraynus: " .. tostring(err), vim.log.levels.ERROR)
      end
    end
  end
end

local function on_stdout(_, data)
  if not data then
    return
  end
  data[1] = partial .. data[1]
  partial = data[#data]
  for i = 1, #data - 1 do
    dispatch(data[i])
  end
end

function M.running()
  return job ~= nil
end

---@return boolean ok
function M.start()
  if job then
    return true
  end
  local bin = require("uraynus.install").bin()
  if not bin then
    return false
  end
  partial = ""
  local stderr = {}
  local id = vim.fn.jobstart({ bin }, {
    on_stdout = on_stdout,
    on_stderr = function(_, data)
      for _, l in ipairs(data or {}) do
        if l ~= "" then
          table.insert(stderr, l)
        end
      end
    end,
    on_exit = function(_, code)
      job = nil
      local cbs = callbacks
      callbacks = {}
      for _, cb in pairs(cbs) do
        cb("engine exited", nil)
      end
      if code ~= 0 and code ~= 143 and code ~= 129 then
        vim.notify(
          ("lazy-uraynus engine exited (%d)\n%s"):format(code, table.concat(stderr, "\n")),
          vim.log.levels.ERROR
        )
      end
      if M.handlers._exit then
        M.handlers._exit({ code = code })
      end
    end,
  })
  if id <= 0 then
    vim.notify("lazy-uraynus: could not start " .. bin, vim.log.levels.ERROR)
    return false
  end
  job = id
  M.configure()
  M.request("hello", {}, function(_, res)
    M.version = res and res.version
    local want = require("uraynus.install").version()
    if M.version and want and M.version ~= want and not M._warned then
      M._warned = true
      vim.notify(
        ("lazy-uraynus: engine v%s does not match the plugin (v%s). Run :Uraynus build (or :Lazy build lazy-uraynus)."):format(
          M.version,
          want
        ),
        vim.log.levels.WARN
      )
    end
  end)
  return true
end

--- Send the display options to a running engine.
function M.configure()
  if not job then
    return
  end
  local cfg = require("uraynus.config")
  M.request("configure", {
    max_lines = cfg.max_output_lines,
    blocks = require("uraynus.ui").blocks_option(),
    page = cfg.recolor_plots and require("uraynus.ui").page or false,
    width = vim.o.columns - 14,
    auto_kernel = cfg.auto_kernel,
  })
end

--- Close the engine's stdin: it shuts every kernel down and exits.
---@param wait? integer ms to wait for it (used when Neovim exits)
function M.stop(wait)
  local j = job
  if j then
    M.stopping = wait ~= nil
    pcall(vim.fn.chanclose, j, "stdin")
    if wait then
      vim.fn.jobwait({ j }, wait)
    end
  end
end

---@param method string
---@param params table
---@param cb? fun(err?: string, result?: any)
function M.request(method, params, cb)
  if not job and not M.start() then
    if cb then
      cb("engine not available", nil)
    end
    return
  end
  next_id = next_id + 1
  if cb then
    callbacks[next_id] = cb
  end
  local line = vim.json.encode({ id = next_id, method = method, params = params }) .. "\n"
  vim.fn.chansend(job, line)
end

--- Blocking request (used for open / save / sync, which are fast).
---@return any result, string? err
function M.request_sync(method, params, timeout)
  local done, err, res = false, nil, nil
  M.request(method, params, function(e, r)
    done, err, res = true, e, r
  end)
  if not vim.wait(timeout or 10000, function()
    return done
  end, 2) then
    return nil, "timed out waiting for the engine"
  end
  return res, err
end

return M
