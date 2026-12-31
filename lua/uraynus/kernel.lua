-- What the engine reports about kernels and running cells, and the kernel menu.
local api = vim.api
local cells = require("uraynus.cells")
local rpc = require("uraynus.rpc")
local ui = require("uraynus.ui")
local view = require("uraynus.view")

local M = {}

local SELECTION = "selection" -- the engine's name for code that was run without being a cell

local function notebook()
  return require("uraynus.notebook")
end

--- Tell other modules and the user's config: `User UraynusCellDone`, `User UraynusKernel`.
local function announce(event, data)
  api.nvim_exec_autocmds("User", { pattern = event, data = data, modeline = false })
end

---@param st uraynus.Buf
function M.is_busy(st)
  return st.kernel.state == "busy" or M.is_waiting(st)
end

--- Does a cell run or wait for its turn?
function M.is_waiting(st)
  for _, cs in pairs(st.cells) do
    if cs.state == "running" or cs.state == "queued" then
      return true
    end
  end
  return false
end

-- ───────────────────────── running cells ─────────────────────────

local clock ---@type uv.uv_timer_t?
--- Count the seconds on the cells that are running.
local function tick()
  local running = false
  for buf, st in pairs(notebook().bufs) do
    for id, cs in pairs(st.cells) do
      local c = cs.state == "running" and cells.by_id(buf, id)
      if c then
        running = true
        view.redraw(buf, c)
      end
    end
  end
  if not running and clock then
    clock:stop()
    clock = nil
  end
end

local function start_clock()
  if not clock then
    clock = assert(vim.uv.new_timer())
    clock:start(1000, 1000, vim.schedule_wrap(tick))
  end
end

--- An output that was cleared stays a moment: most often the next one follows at once (a plot
--- that is drawn again and again), and what is below would jump up and down.
local function show_output(buf, id, cs, rendered)
  local empty = #rendered.lines == 0 and #rendered.images == 0
  cs.next = nil
  if empty and cs.rendered and cs.state == "running" then
    cs.next = rendered
    vim.defer_fn(function()
      if cs.next == rendered and notebook().bufs[buf] then
        cs.rendered, cs.next = rendered, nil
        view.touch(buf, cells.by_id(buf, id))
      end
    end, 400)
  else
    cs.rendered = rendered
  end
end

rpc.handlers.cell = function(p)
  local buf, st = notebook().by_path(p.nb)
  if not st then
    return
  end
  local cs = st.cells[p.cell] or {}
  st.cells[p.cell] = cs
  local before = cs.state
  local finished = p.state == "done" or p.state == "error"
  local notify = require("uraynus.notify")
  if (p.state == "running" or finished) and not cs.started then
    cs.ran, cs.runs = cs.runs or cs.ran, nil -- from here on the output is that of this text
  elseif p.state == "aborted" or p.state == "idle" then
    cs.runs = nil
  end
  if p.state == "queued" then
    cs.started, cs.elapsed = nil, nil
  elseif p.state == "running" and not cs.started then
    cs.started = vim.uv.hrtime() / 1e9
    cs.interrupted = nil
    start_clock()
    notify.started(buf)
  elseif finished and cs.started then
    cs.elapsed = vim.uv.hrtime() / 1e9 - cs.started
  end
  if p.state ~= "running" then
    cs.started, cs.stopping = nil, nil
    if before == "running" then
      require("uraynus.input").cancel(buf)
    end
  end
  if p.state == "idle" and (before == "queued" or before == "running") then
    p.state = cs.count and "done" or nil -- interrupted before it ran, or the kernel died
  end
  cs.state = p.state
  if p.count ~= nil then
    cs.count = p.count
  end
  if p.rendered then
    show_output(buf, p.cell, cs, p.rendered)
    cs.earlier = nil
  end
  if p.rendered and p.cell ~= SELECTION and api.nvim_buf_is_loaded(buf) then
    vim.bo[buf].modified = true -- new outputs, or none yet, are unsaved changes
  end
  view.touch(buf, cells.by_id(buf, p.cell))
  require("uraynus.float").changed(buf, p.cell)
  if before ~= cs.state then
    vim.cmd.redrawstatus() -- the toolbar's Stop button
    if finished then
      -- a failure takes the waiting cells with it
      notify.finished(buf, p.cell, cs, cs.state == "done" and M.is_waiting(st))
      announce("UraynusCellDone", { buf = buf, id = p.cell, state = cs.state, elapsed = cs.elapsed })
    end
  end
end

--- An output looks different now: other colours, another width.
rpc.handlers.redrawn = function(p)
  local buf, st = notebook().by_path(p.nb)
  local cs = st and st.cells[p.cell]
  if cs and not vim.deep_equal(cs.rendered, p.rendered) then
    cs.rendered = p.rendered
    view.touch(buf, cells.by_id(buf, p.cell))
  end
end

--- Nothing is running any more (restart, engine gone).
function M.forget_running(buf)
  local st = notebook().bufs[buf]
  for id, cs in pairs(st.cells) do
    if cs.state == "queued" or cs.state == "running" then
      cs.state, cs.started, cs.stopping = nil, nil, nil
      view.touch(buf, cells.by_id(buf, id))
      require("uraynus.float").changed(buf, id)
    end
  end
  require("uraynus.notify").forget(buf)
  require("uraynus.input").cancel(buf)
end

--- The kernel that made the outputs is gone, and its variables with it.
local function mark_earlier(buf)
  for id, cs in pairs(notebook().bufs[buf].cells) do
    if cs.count and not cs.earlier then
      cs.earlier = true
      local c = cells.by_id(buf, id)
      if c then
        view.redraw(buf, c)
      end
    end
  end
end

-- ───────────────────────────── kernel ─────────────────────────────

local told = {} ---@type table<string, string> notebook → last message shown

rpc.handlers.kernel = function(p)
  local buf, st = notebook().by_path(p.nb)
  if not st then
    return
  end
  local before = st.kernel.state
  st.kernel = vim.tbl_extend("force", st.kernel, p)
  require("uraynus.lsp").use_python(buf, p.python)
  -- The toolbar shows the state. A message is for problems, and for the one-time setup of a
  -- Python environment: that can take minutes.
  local problem = p.state == "dead" or p.state == "missing"
  if (problem or p.state == "preparing") and p.message and told[p.nb] ~= p.message then
    told[p.nb] = p.message
    ui.notify(p.message, problem and "ERROR" or "INFO")
  elseif p.state == "idle" then
    told[p.nb] = nil
  end
  vim.cmd.redrawstatus()
  if p.state == "starting" or p.state == "dead" or p.state == "off" then
    mark_earlier(buf)
  end
  if p.state ~= before then
    announce("UraynusKernel", { buf = buf, state = p.state, name = p.name, message = p.message })
  end
end

rpc.handlers.input_request = function(p)
  require("uraynus.input").request(p)
end

rpc.handlers.log = function(p)
  ui.notify(p.message, p.level:upper())
end

--- The engine stopped. The notebooks stay open and are handed to a new one when needed.
rpc.handlers._exit = function()
  for buf, st in pairs(notebook().bufs) do
    st.detached = true
    st.kernel = { state = "off", display_name = st.kernel.display_name }
    M.forget_running(buf)
    mark_earlier(buf)
  end
  vim.cmd.redrawstatus()
end

function M.interrupt()
  local buf, st = notebook().current()
  if not buf then
    return
  end
  local starting = st.kernel.state == "starting" or st.kernel.state == "preparing"
  if not M.is_busy(st) and not starting then
    ui.notify("Nothing is running")
    return
  end
  for id, cs in pairs(st.cells) do
    if cs.state == "running" then
      cs.stopping, cs.interrupted = true, true
      local c = cells.by_id(buf, id)
      if c then
        view.redraw(buf, c)
      end
    end
  end
  notebook().send(buf, "interrupt")
end

---@param done? fun() called when the engine is at it: what runs then waits for the new kernel
function M.restart(done)
  local buf, st = notebook().current()
  if not buf then
    return
  end
  M.forget_running(buf)
  mark_earlier(buf)
  -- said at once: the old kernel gets a moment to end before the engine starts the new one
  st.kernel.state = "starting"
  vim.cmd.redrawstatus()
  announce("UraynusKernel", { buf = buf, state = "starting", name = st.kernel.name })
  notebook().send(buf, "restart", nil, function()
    if done and notebook().bufs[buf] then
      done()
    end
  end)
end

--- "Python 3.12 · demo   ~/code/demo/.venv   gets ipykernel first"
---@param specs table[]
---@return fun(spec: table): string
local function describe(specs)
  local widest = 0
  for _, spec in ipairs(specs) do
    widest = math.max(widest, api.nvim_strwidth(spec.display_name))
  end
  return function(spec)
    if not spec.name then
      return spec.display_name
    end
    local gap = (" "):rep(widest - api.nvim_strwidth(spec.display_name) + 3)
    local where = spec.path and vim.fn.fnamemodify(spec.path, ":~") or spec.language
    return spec.display_name .. gap .. where .. (spec.needs_ipykernel and "   gets ipykernel first" or "")
  end
end

function M.select()
  local buf, st = notebook().current()
  if not buf then
    return
  end
  notebook().send(buf, "kernels", { cwd = vim.fs.dirname(st.nb) }, function(specs)
    if #specs == 0 then
      ui.notify("No Jupyter kernels found. Run :Uraynus install-kernel", "WARN")
    end
    specs[#specs + 1] = { display_name = "On a Jupyter server…" }
    vim.ui.select(specs, { prompt = "Change kernel", format_item = describe(specs) }, function(choice)
      if not choice or not notebook().bufs[buf] then
        return
      elseif not choice.name then
        return require("uraynus.remote").connect()
      end
      notebook().send(buf, "set_kernel", { name = choice.name })
      vim.bo[buf].modified = true
    end)
  end)
end

--- Everything about the kernel in one menu (the kernel's name in the toolbar).
function M.menu()
  local _, st = notebook().current()
  if not st then
    return
  end
  local items = {
    { "Restart", function() M.restart() end },
    { "Restart and run all", function() require("uraynus.actions").restart_and_run("all") end },
    { "Restart and run up to here", function() require("uraynus.actions").restart_and_run("here") end },
    { "Change kernel", M.select },
    { "Clear all outputs", function() require("uraynus.actions").clear(true) end },
  }
  if st.kernel.remote then
    items[#items + 1] = { "Leave " .. st.kernel.remote, require("uraynus.remote").disconnect }
  end
  if M.is_busy(st) then
    table.insert(items, 1, { "Stop the running cell", M.interrupt })
  end
  ui.menu("Kernel", items)
end

--- One line for a statusline: `Python 3 ● busy`. The name comes from the notebook: a `%` in
--- it must not be read as code.
function M.status(buf)
  local st = notebook().bufs[buf or api.nvim_get_current_buf()]
  if not st then
    return ""
  end
  local k = st.kernel
  local icon = ({ idle = "○", busy = "●", dead = "✗", missing = "✗" })[k.state] or "◌"
  local label = k.state == "off" and "" or " " .. k.state
  local name = (k.display_name or "no kernel"):gsub("%%", "%%%%")
  return ("%s %s%s%s"):format(name, icon, label, k.gpu and " · GPU" or "")
end

return M
