-- The variables panel: what the kernel of the notebook knows, next to it.
local api = vim.api
local notebook = require("uraynus.notebook")
local ui = require("uraynus.ui")
local viewer = require("uraynus.viewer")

local M = {}

local ns = api.nvim_create_namespace("uraynus.variables")
local NARROW = 110 -- columns of screen: below that the panel floats above the notebook

---@class uraynus.Variable
---@field name string
---@field type string
---@field info string what matters about it: shape, length, value, …
---@field size? integer bytes
---@field table boolean can be opened as a table

---@class uraynus.Panel
---@field buf integer
---@field win integer
---@field nb integer the notebook it is about
---@field answer? {variables: uraynus.Variable[], total: integer, memory: table[]}
---@field message? string why there is nothing to show
---@field first integer line of the first variable
---@field by_name? boolean

local panel ---@type uraynus.Panel? one for all notebooks: it follows the one in focus

local function bytes(n)
  if not n or n < 1000 then
    return "" -- too little to matter
  end
  for _, unit in ipairs({ "kB", "MB", "GB", "TB" }) do
    n = n / 1000
    if n < 999.5 then
      return (n < 9.95 and "%.1f %s" or "%.0f %s"):format(n, unit)
    end
  end
  return ("%.0f PB"):format(n / 1000)
end

local function listed(p)
  local list = vim.list_slice(p.answer.variables)
  if p.by_name then
    table.sort(list, function(a, b)
      return a.name:lower() < b.name:lower()
    end)
  end
  return list
end

--- One line about a GPU: how full it is, and how much of that are this notebook's tensors.
local function memory_line(m)
  local line = " " .. m.device .. "  "
  if m.total then
    line = line .. ("%s of %s in use · "):format(bytes(m.used), bytes(m.total))
  end
  return line .. bytes(m.tensors) .. " in tensors"
end

---@return {[1]: string, [2]: string}[][] lines of {text, highlight}
local function build(p, width)
  local lines = {}
  if not p.answer then
    return { { { " " .. (p.message or ""), "UraynusFaint" } } }
  end
  for _, m in ipairs(p.answer.memory) do
    lines[#lines + 1] = { { memory_line(m), "UraynusQuiet" } }
  end
  if #lines > 0 then
    lines[#lines + 1] = {}
  end
  p.first = #lines + 1
  local list = listed(p)
  p.list = list
  if #list == 0 then
    lines[#lines + 1] = { { " No variables yet.", "UraynusFaint" } }
    return lines
  end
  local names, types, sizes = 0, 0, 0
  for _, v in ipairs(list) do
    names = math.max(names, api.nvim_strwidth(v.name))
    types = math.max(types, api.nvim_strwidth(v.type))
    sizes = math.max(sizes, #bytes(v.size))
  end
  names = math.min(names, math.floor(width * 0.35))
  types = math.min(types, 14)
  local info = width - names - sizes - types - 8
  if info < 16 then -- the type is what one misses least: the rest mostly gives it away
    info, types = info + types + 2, 0
  end
  for _, v in ipairs(list) do
    lines[#lines + 1] = {
      { " " .. viewer.fit(v.name, names) .. "  ", "UraynusVariable" },
      { viewer.fit(v.info, info) .. "  ", "UraynusOutput" },
      { types > 0 and viewer.fit(v.type, types) .. "  " or "", "UraynusQuiet" },
      { viewer.fit(bytes(v.size), sizes, true) .. " ", "UraynusFaint" },
    }
  end
  if p.answer.total > #list then
    lines[#lines + 1] = { { (" and %s more"):format(viewer.thousands(p.answer.total - #list)), "UraynusFaint" } }
  end
  lines[#lines + 1] = {}
  lines[#lines + 1] = { { " <CR> open  K details  s order  d delete  q close", "UraynusFaint" } }
  return lines
end

local function draw()
  local p = panel
  if not p or not notebook.bufs[p.nb] or not api.nvim_win_is_valid(p.win) then
    return
  end
  local width = api.nvim_win_get_width(p.win)
  local row = api.nvim_win_get_cursor(p.win)[1]
  local current = p.list and p.list[row - p.first + 1]
  local texts, marks = {}, {}
  for r, line in ipairs(build(p, width)) do
    local text = ""
    for _, chunk in ipairs(line) do
      marks[#marks + 1] = { r - 1, #text, #text + #chunk[1], chunk[2] }
      text = text .. chunk[1]
    end
    texts[r] = text
  end
  vim.bo[p.buf].modifiable = true
  api.nvim_buf_set_lines(p.buf, 0, -1, false, texts)
  vim.bo[p.buf].modifiable = false
  for _, m in ipairs(marks) do
    api.nvim_buf_set_extmark(p.buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
  -- stay on the same variable, unless one looks at the newest
  row = p.first
  for i, v in ipairs(p.list or {}) do
    if current and v.name == current.name and current ~= p.top then
      row = p.first + i - 1
    end
  end
  p.top = p.list and p.list[1]
  api.nvim_win_set_cursor(p.win, { math.min(row, #texts), 0 })

  local title = " Variables"
  local file = vim.fn.fnamemodify(api.nvim_buf_get_name(p.nb), ":t")
  local order = p.by_name and "by name" or "newest first"
  local room = width - #title - #order - 5
  vim.wo[p.win][0].winbar = ("%%#UraynusTableHeadName#%s%%#UraynusFaint# %s%%=%s "):format(
    title,
    viewer.fit(file, math.max(room, 1)):gsub("%%", "%%%%"),
    order
  )
end

--- Ask the kernel again, unless it has something better to do: then this is called again
--- when it is done.
function M.refresh()
  local p = panel
  if not p then
    return
  end
  local st = notebook.bufs[p.nb]
  if not st then
    return M.close()
  end
  local state = st.kernel.state
  if state == "busy" or require("uraynus.kernel").is_busy(st) then
    p.message = "Waiting for the kernel …"
    return draw()
  elseif state ~= "idle" then
    p.answer, p.list = nil, nil
    p.message = "Run a cell to see its variables here."
    return draw()
  end
  local nb = p.nb
  viewer.ask(nb, "variables", nil, function(answer, err)
    if panel ~= p or p.nb ~= nb then
      return
    end
    if answer then
      p.answer = answer
    elseif not err:find("busy", 1, true) then
      p.answer, p.list, p.message = nil, nil, err
    end
    draw()
  end)
end

function M.close()
  local p = panel
  panel = nil
  if p then
    api.nvim_create_augroup("uraynus.variables", {})
    if not api.nvim_win_is_valid(p.win) then
      return
    elseif not pcall(api.nvim_win_close, p.win, true) then
      -- it is the last window (:bdelete closed the notebook's): make it an ordinary one
      api.nvim_win_call(p.win, function()
        vim.cmd("enew | setlocal number< relativenumber< signcolumn< foldcolumn< list< cursorline< winfixwidth<")
      end)
    end
  end
end

-- ───────────────────────────── keys ─────────────────────────────

--- Everything about a variable: for people and for `K`.
local function details(p, v)
  viewer.ask(p.nb, "details", { name = v.name }, function(answer, err)
    if err then
      return ui.notify(err, "WARN")
    end
    if bytes(answer.size) ~= "" then
      table.insert(answer.about, bytes(answer.size))
    end
    ui.show_text(v.name, table.concat(answer.about, " · ") .. "\n\n" .. answer.text)
  end)
end

local function delete(p, v)
  local size = v.size and v.size > 1e6 and (" (%s)"):format(bytes(v.size)) or ""
  ui.menu(("Delete %s%s from the kernel?"):format(v.name, size), {
    { "Delete it", function()
      viewer.ask(p.nb, "delete", { name = v.name }, function(_, err)
        if err then
          ui.notify(err, "WARN")
        end
        M.refresh()
      end)
    end },
    { "Keep it", function() end },
  })
end

local function set_keys(p)
  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = p.buf, nowait = true })
  end
  local function on_variable(fn)
    return function()
      local v = p.list and p.list[api.nvim_win_get_cursor(p.win)[1] - p.first + 1]
      if v then
        fn(p, v)
      end
    end
  end
  local open = on_variable(function(_, v)
    if v.table then
      viewer.open(p.nb, { name = v.name })
    else
      details(p, v)
    end
  end)
  map("<CR>", open)
  map("<2-LeftMouse>", open)
  map("K", on_variable(details))
  map("d", on_variable(delete))
  map("s", function()
    p.by_name = not p.by_name
    draw()
  end)
  map("R", M.refresh)
  map("q", M.close)
end

-- ───────────────────────────── the window ─────────────────────────────

local function float_size()
  local width = math.min(vim.o.columns - 4, 80)
  local height = math.floor((vim.o.lines - 4) * 0.7)
  return {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
  }
end

--- Go to the panel, and open it if need be.
function M.open()
  if panel then
    if api.nvim_win_get_tabpage(panel.win) == api.nvim_get_current_tabpage() then
      return api.nvim_set_current_win(panel.win)
    end
    M.close() -- it was in another tab page
  end
  local nb = notebook.current()
  if not nb then
    return
  end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modifiable = false
  local float = vim.o.columns < NARROW
  local config = float and vim.tbl_extend("error", float_size(), { border = "rounded" })
    or { split = "right", win = -1, width = math.max(46, math.floor(vim.o.columns * 0.43)) }
  config.style = "minimal"
  local p = { buf = buf, nb = nb, first = 1, message = "" }
  p.win = api.nvim_open_win(buf, true, config)
  panel = p
  vim.bo[buf].filetype = "uraynus-variables"
  for name, value in pairs({
    wrap = false, cursorline = true, winfixwidth = true, list = false, statuscolumn = "",
    winhighlight = "NormalFloat:Normal,CursorLine:UraynusTableRow,WinBar:Normal,WinBarNC:Normal,FloatBorder:UraynusCellBorder",
  }) do
    vim.wo[p.win][0][name] = value
  end
  set_keys(p)

  local group = api.nvim_create_augroup("uraynus.variables", {})
  local function on(events, opts, fn)
    api.nvim_create_autocmd(events, vim.tbl_extend("error", opts, { group = group, callback = fn }))
  end
  on("User", { pattern = { "UraynusCellDone", "UraynusKernel" } }, function(ev)
    if ev.data.buf == p.nb then
      vim.schedule(M.refresh) -- the kernel may be about to start the next cell
    end
  end)
  on("BufEnter", {}, function(ev)
    if notebook.bufs[ev.buf] and ev.buf ~= p.nb and not float then
      p.nb, p.answer, p.list, p.message = ev.buf, nil, nil, ""
      M.refresh()
    end
  end)
  on({ "BufDelete", "BufWipeout" }, {}, function(ev)
    if ev.buf == p.buf or ev.buf == p.nb then
      vim.schedule(M.close)
    end
  end)
  on("WinResized", {}, function()
    if vim.list_contains(vim.v.event.windows, p.win) then
      draw()
    end
  end)
  on("VimResized", {}, function()
    if float then
      api.nvim_win_set_config(p.win, float_size())
      draw()
    end
  end)
  -- the panel alone must not keep Neovim open after :q
  on("QuitPre", {}, function()
    local others = vim.tbl_filter(function(win)
      return win ~= p.win and win ~= api.nvim_get_current_win() and api.nvim_win_get_config(win).relative == ""
    end, api.nvim_tabpage_list_wins(0))
    if #others == 0 and api.nvim_get_current_win() ~= p.win then
      M.close()
    end
  end)
  M.refresh()
end

return M
