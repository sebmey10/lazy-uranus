-- What the engine reports about kernels and running cells, and the kernel menu.
local api = vim.api
local cells = require("uraynus.cells")
local rpc = require("uraynus.rpc")
local ui = require("uraynus.ui")
local view = require("uraynus.view")

local M = {}

local function notebook()
  return require("uraynus.notebook")
end

--- Tell other modules and the user's config: `User UraynusCellDone`, `User UraynusKernel`.
local function announce(event, data)
  api.nvim_exec_autocmds("User", { pattern = event, data = data, modeline = false })
end

---@param st uraynus.Buf
function M.is_busy(st)
  for _, cs in pairs(st.cells) do
    if cs.state == "running" or cs.state == "queued" then
      return true
    end
  end
  return st.kernel.state == "busy"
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
      if cs.next == rendered then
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
  if p.state == "queued" then
    cs.started, cs.elapsed = nil, nil
  elseif p.state == "running" and not cs.started then
    cs.started = vim.uv.hrtime() / 1e9
    start_clock()
  elseif finished and cs.started then
    cs.elapsed = vim.uv.hrtime() / 1e9 - cs.started
  end
  if p.state ~= "running" then
    cs.started = nil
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
  end
  if finished then
    vim.bo[buf].modified = true -- new outputs are unsaved changes
  end
  view.touch(buf, cells.by_id(buf, p.cell))
  if before ~= cs.state then
    vim.cmd.redrawstatus() -- the toolbar's Stop button
    if finished then
      announce("UraynusCellDone", { buf = buf, id = p.cell, state = cs.state, elapsed = cs.elapsed })
    end
  end
end

--- An output looks different now: other colours, another width.
rpc.handlers.redrawn = function(p)
  local buf, st = notebook().by_path(p.nb)
  local cs = st and st.cells[p.cell]
  if cs then
    cs.rendered = p.rendered
    view.touch(buf, cells.by_id(buf, p.cell))
  end
end

--- Nothing is running any more (restart, engine gone).
function M.forget_running(buf)
  local st = notebook().bufs[buf]
  for id, cs in pairs(st.cells) do
    if cs.state == "queued" or cs.state == "running" then
      cs.state, cs.started = nil, nil
      view.touch(buf, cells.by_id(buf, id))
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
  if p.state ~= before then
    announce("UraynusKernel", { buf = buf, state = p.state, name = p.name, message = p.message })
  end
end

rpc.handlers.input_request = function(p)
  local _, st = notebook().by_path(p.nb)
  if not st then
    return
  end
  local function reply(value)
    rpc.request("input_reply", { nb = p.nb, value = value or "" })
  end
  local prompt = p.prompt ~= "" and p.prompt or nil
  vim.schedule(function()
    if p.password then
      local ok, value = pcall(vim.fn.inputsecret, prompt or "Password: ")
      reply(ok and value or "")
    else
      vim.ui.input({ prompt = prompt or "input: " }, reply)
    end
  end)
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
  end
  vim.cmd.redrawstatus()
end

function M.interrupt()
  local buf = notebook().current()
  if buf then
    notebook().send(buf, "interrupt")
  end
end

---@param run_all boolean
function M.restart(run_all)
  local buf = notebook().current()
  if not buf then
    return
  end
  M.forget_running(buf)
  notebook().send(buf, "restart", nil, function()
    if run_all and api.nvim_buf_is_valid(buf) then
      require("uraynus.actions").run("all", { buf = buf })
    end
  end)
end

function M.select()
  local buf, st = notebook().current()
  if not buf then
    return
  end
  notebook().send(buf, "kernels", { cwd = vim.fs.dirname(st.nb) }, function(specs)
    if #specs == 0 then
      ui.notify("No Jupyter kernels found. Run :Uraynus install-kernel", "WARN")
      return
    end
    vim.ui.select(specs, {
      prompt = "Select kernel",
      format_item = function(s)
        return ("%s  [%s · %s]"):format(s.display_name, s.language, s.source)
      end,
    }, function(choice)
      if choice then
        notebook().send(buf, "set_kernel", { name = choice.name })
        vim.bo[buf].modified = true
      end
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
    { "Restart", function() M.restart(false) end },
    { "Restart and run all", function() M.restart(true) end },
    { "Change kernel", M.select },
    { "Clear all outputs", function() require("uraynus.actions").clear(true) end },
  }
  if M.is_busy(st) then
    table.insert(items, 1, { "Stop the running cell", M.interrupt })
  end
  ui.menu("Kernel", items)
end

--- One line for a statusline: `Python 3 ● busy`.
function M.status(buf)
  local st = notebook().bufs[buf or api.nvim_get_current_buf()]
  if not st then
    return ""
  end
  local k = st.kernel
  local icon = ({ idle = "○", busy = "●", dead = "✗", missing = "✗" })[k.state] or "◌"
  local label = k.state == "off" and "" or " " .. k.state
  return ("%s %s%s%s"):format(k.display_name or "no kernel", icon, label, k.gpu and " · GPU" or "")
end

return M
