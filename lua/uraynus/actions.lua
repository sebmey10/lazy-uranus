-- What one can do in a notebook, and the list the keys and `:Uraynus` commands are made
-- from. Changing the cells themselves is in edit.lua.
local api = vim.api
local cells = require("uraynus.cells")
local edit = require("uraynus.edit")
local float = require("uraynus.float")
local kernel = require("uraynus.kernel")
local notebook = require("uraynus.notebook")
local output = require("uraynus.output")
local sections = require("uraynus.sections")
local ui = require("uraynus.ui")
local view = require("uraynus.view")

local M = {}

for name, fn in pairs(edit) do
  M[name] = fn
end

local function cursor_row()
  return api.nvim_win_get_cursor(0)[1] - 1
end

--- The notebook and the cell the cursor is in.
---@return integer? buf, uraynus.Buf st, uraynus.Cell c, integer index
local function here()
  local buf, st = notebook.current()
  if not buf then
    return nil ---@diagnostic disable-line: missing-return-value
  end
  return buf, st, cells.cell_at(buf, cursor_row())
end

-- ───────────────────────────── running ─────────────────────────────

--- Run the code cells first..last.
local function execute(buf, first, last)
  local st = notebook.bufs[buf]
  local res, err = notebook.sync(buf)
  if not res then
    ui.notify("Could not run: " .. tostring(err), "ERROR")
    return
  end
  local layout = cells.layout(buf)
  local ids = {}
  for i = math.max(first, 1), math.min(last, #layout) do
    local c = layout[i]
    if c.id and c.kind == "code" and c.text ~= "" then
      local cs = st.cells[c.id] or {}
      st.cells[c.id] = cs
      cs.runs = c.text
      cs.follow = first == last
      ids[#ids + 1] = c.id
    end
  end
  if #ids > 0 then
    notebook.send(buf, "execute", { cells = ids })
  end
end

--- Run cells. "cell" is the one under the cursor, the selected ones, a folded section, or
--- `count` cells.
---@param which "cell"|"all"|"above"|"below"
---@param opts? {advance?: boolean, count?: integer} advance: go to the next cell, or make one
function M.run(which, opts)
  opts = opts or {}
  local buf, first, last = edit.targets(opts.count)
  if not buf then
    return
  end
  if which == "all" then
    first, last = 1, math.huge
  elseif which == "above" then
    first, last = 1, first - 1
  elseif which == "below" then
    last = math.huge
  end
  execute(buf, first, last)
  if opts.advance then
    local next_one = cells.layout(buf)[last + 1]
    if next_one then
      edit.go_to(buf, next_one)
    else
      if last > 0 then
        edit.go_to(buf, cells.layout(buf)[last])
      end
      edit.insert("below")
    end
  end
end

--- A new kernel, then all cells down to this one, or all there are.
---@param upto "all"|"here"
function M.restart_and_run(upto)
  local buf, _, last = edit.targets()
  if buf then
    kernel.restart(function()
      execute(buf, 1, upto == "all" and math.huge or last)
    end)
  end
end

--- The Python statement at a row, as a range of rows: running the first line of a loop alone
--- makes no sense. Nil when that isn't clear.
local function statement_at(buf, c, row)
  local parser = vim.bo[buf].filetype == "python" and vim.treesitter.get_parser(buf, nil, { error = false })
  local col = (api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""):find("%S")
  if not parser or not col then
    return nil
  end
  parser:parse({ c.first, c.anchor + 1 })
  local node = parser:parse()[1]:root():named_descendant_for_range(row, col - 1, row, col - 1)
  while node and node:parent() and not vim.tbl_contains({ "module", "block" }, node:parent():type()) do
    node = node:parent()
  end
  if not node or not node:parent() or node:has_error() then
    return nil
  end
  local from, _, to, to_col = node:range()
  to = to_col == 0 and to - 1 or to
  if from >= c.first and to <= c.anchor then
    return from, to
  end
end

--- Code to run by itself: the selected text, or the statement under the cursor.
---@return string[]? lines, integer from, integer to rows
local function selected_code(buf, c)
  local mode = api.nvim_get_mode().mode:sub(1, 1)
  if mode:find("[vV\22]") then
    local a, b = vim.fn.getpos("v"), vim.fn.getpos(".")
    local lines = vim.fn.getregion(a, b, { type = mode })
    vim.cmd("normal! \27")
    return lines, math.min(a[2], b[2]) - 1, math.max(a[2], b[2]) - 1
  end
  local row = cursor_row()
  if not c or row < c.first or c.kind ~= "code" then
    return nil, 0, 0
  end
  local from, to = statement_at(buf, c, row)
  from, to = from or row, to or row
  return api.nvim_buf_get_lines(buf, from, to + 1, false), from, to
end

local flash = api.nvim_create_namespace("uraynus.flash")

--- Run the selected text or the statement under the cursor. No cell changes: what it says
--- is shown in a small window below it.
function M.run_code()
  local buf, _, c = here()
  if not buf then
    return
  end
  local lines, from, to = selected_code(buf, c)
  local code = vim.text.indent(0, table.concat(lines or {}, "\n"))
  if not code:find("%S") then
    ui.notify("There is no code here to run")
    return
  end
  local magic = c.text:match("^%%%%[^\n]*") -- a line of a %%bash cell is bash
  if magic and from > c.first and to <= c.anchor then
    code = magic .. "\n" .. code
  end
  local before = notebook.bufs[buf].cells[float.SELECTION] or {}
  if before.state == "running" or before.state == "queued" then
    ui.notify("The code you ran before is still running")
    return
  end
  vim.hl.range(buf, flash, "Visual", { from, 0 }, { to, -1 }, { timeout = 200, regtype = "V" })
  notebook.send(buf, "execute_code", { code = code })
  notebook.bufs[buf].cells[float.SELECTION] = { state = "queued" }
  float.peek(buf, from, to)
end

--- In visual mode: whole cells when it reaches over more than one, else just that text.
function M.run_selection()
  local buf = notebook.current()
  if not buf then
    return
  end
  local _, a = cells.cell_at(buf, vim.fn.line("v") - 1)
  local _, b = cells.cell_at(buf, vim.fn.line(".") - 1)
  if a == b then
    M.run_code()
  else
    M.run("cell")
  end
end

-- ───────────────────────────── moving around ─────────────────────────────

--- To the next or the previous cell; a closed fold counts as one.
---@param direction -1|1
function M.go(direction)
  local buf, _, c, index = here()
  if not c then
    return
  end
  local layout = cells.layout(buf)
  for _ = 1, vim.v.count1 do
    local row = cursor_row() + 1
    local edge = direction > 0 and vim.fn.foldclosedend(row) or vim.fn.foldclosed(row)
    if edge > 0 then
      _, index = cells.cell_at(buf, edge - 1)
    end
    local target = layout[index + direction]
    if not target then
      return
    end
    index = index + direction
    edit.go_to(buf, target)
  end
end

local function jump_to(buf, c)
  vim.cmd("normal! m'")
  edit.go_to(buf, c)
  vim.cmd("normal! zv")
end

--- To the cell with this number on its edge. Without one: to the cell that runs, or else to
--- the one that ran last.
---@param number? integer
function M.go_to_number(number)
  local buf, st = here()
  if not buf then
    return
  end
  local found, running, newest = nil, nil, nil
  for _, c in ipairs(cells.layout(buf)) do
    local cs = c.id and st.cells[c.id] or {}
    if cs.state == "running" then
      running = c
    end
    if cs.count then
      found = cs.count == number and c or found
      local before = newest and st.cells[newest.id]
      -- numbers start again with every kernel
      if not before or (before.earlier and not cs.earlier) or (before.earlier == cs.earlier and cs.count > before.count) then
        newest = c
      end
    end
  end
  local target = running or newest
  if number then
    target = found
  end
  if target then
    jump_to(buf, target)
    if target == running then
      st.cells[target.id].follow = true -- its output is what one wants to see
      view.touch(buf, target)
    end
  else
    ui.notify(number and ("No cell has the number %d"):format(number) or "No cell has run yet")
  end
end

--- To the next or the previous cell that failed.
---@param direction -1|1
function M.go_to_failed(direction)
  local buf, st, _, index = here()
  if not buf then
    return
  end
  local layout = cells.layout(buf)
  for step = 1, #layout do
    local c = layout[(index - 1 + direction * step) % #layout + 1]
    local cs = c.id and st.cells[c.id]
    if cs and (cs.state == "error" and not output.was_stopped(cs) or cs.rendered and cs.rendered.error) then
      jump_to(buf, c)
      local err = cs.rendered and cs.rendered.error
      local row = err and err.count == cs.count and cells.row_of(c, err.line, err.code)
      if row and row <= c.anchor then
        api.nvim_win_set_cursor(0, { row + 1, 0 })
        vim.cmd("normal! ^")
      end
      return
    end
  end
  ui.notify("No cell failed")
end

--- The cell under the cursor as a text object, in mini.ai's format.
---@param around boolean with its `# %%` line and the blank lines at its end
function M.region(around)
  local buf, _, c = here()
  local from = c and (around and c.start or c.first)
  local to = c and (around and c.last or c.anchor)
  if not c or to < from then
    return nil
  end
  local last = api.nvim_buf_get_lines(buf, to, to + 1, false)[1]
  return { from = { line = from + 1, col = 1 }, to = { line = to + 1, col = math.max(#last, 1) }, vis_mode = "V" }
end

function M.select(around)
  local region = M.region(around)
  if not region then
    return
  end
  if api.nvim_get_mode().mode:find("[vV\22]") then
    vim.cmd("normal! \27")
  end
  api.nvim_win_set_cursor(0, { region.from.line, 0 })
  vim.cmd("normal! V")
  api.nvim_win_set_cursor(0, { region.to.line, 0 })
end

-- ───────────────────────────── output ─────────────────────────────

---@param all boolean every cell, not just this one
function M.clear(all)
  local buf, st = notebook.current()
  if not buf or not notebook.sync(buf) then
    return
  end
  local c = cells.cell_at(buf, cursor_row())
  if not c then
    return
  end
  local res, err = notebook.call(buf, "clear", { cells = not all and { c.id } or nil })
  if not res then
    ui.notify(tostring(err), "ERROR")
    return
  end
  for _, id in ipairs(res.cells) do
    local cs = st.cells[id] or {}
    if cs.state == "running" or cs.state == "queued" then
      cs.rendered, cs.count = nil, nil
    else
      st.cells[id] = nil
    end
    view.touch(buf, cells.by_id(buf, id))
  end
  vim.bo[buf].modified = true
end

--- Hide or show a cell's output (the ▾ in front of it).
---@param c? uraynus.Cell default: the one under the cursor
function M.toggle_output(c)
  local buf, st, current = here()
  c = c or current
  local cs = c and c.id and st.cells[c.id]
  if cs and cs.rendered then
    cs.folded = not cs.folded
    view.touch(buf, c)
  end
end

--- The whole output: text in a window, a picture or a chart alone in its own program, a
--- DataFrame or a tensor as a table.
function M.open_output()
  local buf, _, c = here()
  if not c then
    return
  end
  if float.peeking(buf) then
    return float.open(buf, float.SELECTION)
  end
  local viewer = require("uraynus.viewer")
  local items = {}
  for _, t in ipairs(viewer.tables_of(buf, c)) do
    items[#items + 1] = { ("Open %s as a table"):format(t.title), function() viewer.open(buf, t.target, t.title) end }
  end
  if #items == 0 then
    return float.open(buf, c.id)
  end
  items[#items + 1] = { "All of the output", function() float.open(buf, c.id) end }
  ui.menu("Output", items)
end

--- What a cell printed goes to the clipboard, as plain text.
function M.yank_output()
  local buf, _, c = here()
  local res = c and float.fetch(buf, c.id)
  if not res then
    return
  end
  local lines = {}
  for i, line in ipairs(res.lines) do
    lines[i] = table.concat(vim.tbl_map(function(chunk)
      return chunk[1]
    end, line))
  end
  while lines[#lines] and not lines[#lines]:find("%S") do
    lines[#lines] = nil
  end
  if #lines == 0 then
    return ui.notify("This cell has no output")
  end
  local register = vim.fn.has("clipboard") == 1 and "+" or vim.v.register
  vim.fn.setreg(register, lines, "l")
  ui.notify(("Copied %d line%s of output"):format(#lines, #lines == 1 and "" or "s"))
end

--- A picture of the output goes to the clipboard, or to a file.
---@param path? string
function M.copy_image(path)
  local buf, st, c = here()
  local res = c and float.fetch(buf, c.id)
  if not res then
    return
  end
  local function take(image)
    if path then
      return require("uraynus.clipboard").save(image, path)
    end
    local count = st.cells[c.id].count
    local name = ("%s-%s"):format(vim.fn.fnamemodify(api.nvim_buf_get_name(buf), ":r"), count or "output")
    require("uraynus.clipboard").copy(image, name)
  end
  if #res.images == 0 then
    ui.notify("There is no picture in this output")
  elseif #res.images == 1 then
    take(res.images[1])
  else
    local items = {}
    for i, image in ipairs(res.images) do
      items[i] = { ("%d: %d×%d"):format(i, image.width, image.height), function() take(image) end }
    end
    ui.menu("Which picture?", items)
  end
end

--- Documentation of the object under the cursor, from the running kernel.
function M.inspect()
  local buf, _, c = here()
  if not c or cursor_row() < c.first then
    return
  end
  local cursor = api.nvim_win_get_cursor(0)
  local before = api.nvim_buf_get_text(buf, c.first, 0, cursor[1] - 1, math.min(cursor[2] + 1, #api.nvim_get_current_line()), {})
  local params = { code = c.text, cursor_pos = vim.fn.strchars(table.concat(before, "\n")) }
  notebook.send(buf, "inspect", params, function(res)
    if res.found and res.text ~= "" then
      ui.show_text("Inspect", res.text, "markdown")
    else
      ui.notify("Nothing known about this. Run the cell that defines it first.")
    end
  end)
end

---@param path? string default: next to the notebook
---@param force? boolean replace an existing file
function M.export(path, force)
  local buf, st = notebook.current()
  if not buf or not notebook.sync(buf) then
    return
  end
  local filetype = vim.bo[buf].filetype
  path = path or vim.fn.fnamemodify(st.nb, ":r") .. "." .. (({ python = "py", julia = "jl", r = "R" })[filetype] or filetype)
  local _, err = notebook.call(buf, "export", { path = path, force = force })
  if err and err:find("already exists", 1, true) then
    ui.menu(vim.fn.fnamemodify(path, ":~:.") .. " exists", {
      { "Replace it", function()
        M.export(path, true)
      end },
      { "Keep it", function() end },
    })
  elseif err then
    ui.notify(err, "ERROR")
  else
    ui.notify("Exported to " .. vim.fn.fnamemodify(path, ":~:."))
  end
end

-- ───────────────────────────── commands ─────────────────────────────

local function with(fn, ...)
  local args = { ... }
  return function()
    fn(unpack(args))
  end
end

--- A command that takes a count, after `argument` if there is one.
local function change(fn, argument)
  return function(_, count)
    if argument == nil then
      fn(count)
    else
      fn(argument, count)
    end
  end
end

---@class uraynus.Command
---@field name? string `:Uraynus <name>`
---@field key? string after the prefix (<leader>j), or a whole key like <S-CR> or ]j
---@field modes? string[] default: normal mode
---@field desc string
---@field changes? boolean it changes the text: `.` does it again
---@field fn fun(arg?: string, count?: integer)

local nx = { "n", "x" }

--- Everything the keys, which-key and `:Uraynus` offer. A module that adds a command puts
--- it here: `table.insert(require("uraynus.actions").commands, {…})`.
---@type uraynus.Command[]
M.commands = {
  { key = "<S-CR>", modes = { "n", "i" }, desc = "Run cell and advance", fn = with(M.run, "cell", { advance = true }) },
  { key = "<C-CR>", modes = { "n", "i" }, desc = "Run cell", fn = with(M.run, "cell") },
  { key = "<S-CR>", modes = { "x" }, desc = "Run selection", fn = M.run_selection },
  { key = "<C-CR>", modes = { "x" }, desc = "Run selection", fn = M.run_selection },
  { name = "run", key = "r", desc = "Run cell", fn = function(_, count) M.run("cell", { count = count }) end },
  { key = "r", modes = { "x" }, desc = "Run selection, or the selected cells", fn = M.run_selection },
  { name = "run-line", key = "l", modes = nx, desc = "Run just this line or selection", fn = M.run_code },
  { key = "n", desc = "Run cell and advance", fn = with(M.run, "cell", { advance = true }) },
  { name = "run-all", key = "R", desc = "Run all cells", fn = with(M.run, "all") },
  { name = "run-above", key = "u", desc = "Run all above", fn = with(M.run, "above") },
  { name = "run-below", key = "e", desc = "Run cell and everything below", fn = with(M.run, "below") },

  { name = "interrupt", key = "i", desc = "Stop the running cell (interrupt)", fn = kernel.interrupt },
  { name = "restart", key = "0", desc = "Restart kernel", fn = with(kernel.restart) },
  { name = "restart-run-all", key = "X", desc = "Restart kernel and run all", fn = with(M.restart_and_run, "all") },
  { name = "restart-run-here", key = "U", desc = "Restart kernel and run up to here", fn = with(M.restart_and_run, "here") },
  { name = "kernel", key = "k", desc = "Change kernel", fn = with(kernel.select) },
  { name = "connect", desc = "Use a kernel on a Jupyter server", fn = function(url) require("uraynus.remote").connect(url) end },
  { name = "disconnect", desc = "Leave the Jupyter server", fn = function() require("uraynus.remote").disconnect() end },

  { key = "]j", modes = { "n", "x", "o" }, desc = "Next cell", fn = with(M.go, 1) },
  { key = "[j", modes = { "n", "x", "o" }, desc = "Previous cell", fn = with(M.go, -1) },
  { key = "]J", desc = "Next failed cell", fn = with(M.go_to_failed, 1) },
  { key = "[J", desc = "Previous failed cell", fn = with(M.go_to_failed, -1) },
  {
    name = "goto",
    key = "g",
    desc = "Go to the running cell, or cell [count]",
    fn = function(number)
      M.go_to_number(tonumber(number) or vim.v.count > 0 and vim.v.count or nil)
    end,
  },
  { name = "outline", key = "O", desc = "Outline (go to a heading)", fn = sections.outline },

  -- like Jupyter's command mode: a, b, dd, y, m, …
  { key = "a", changes = true, desc = "Insert cell above", fn = with(edit.insert, "above") },
  { key = "b", changes = true, desc = "Insert cell below", fn = with(edit.insert, "below") },
  { key = "B", changes = true, desc = "Insert text cell below", fn = with(edit.insert, "below", "markdown") },
  { key = "d", modes = nx, changes = true, desc = "Delete (cut) cell", fn = change(edit.delete) },
  { key = "p", changes = true, desc = "Paste as cell below", fn = change(edit.paste, "below") },
  { key = "P", changes = true, desc = "Paste as cell above", fn = change(edit.paste, "above") },
  { key = "D", modes = nx, changes = true, desc = "Duplicate cell", fn = change(edit.duplicate) },
  { key = "y", modes = nx, changes = true, desc = "Cell to code", fn = change(edit.set_kind, "code") },
  { key = "m", modes = nx, changes = true, desc = "Cell to text (markdown)", fn = change(edit.set_kind, "markdown") },
  { key = "t", modes = nx, changes = true, desc = "Toggle code / text", fn = change(edit.toggle_text) },
  { key = "s", changes = true, desc = "Split cell at cursor", fn = with(edit.split) },
  { key = "M", modes = nx, changes = true, desc = "Merge with cell below", fn = change(edit.merge_below) },
  { key = "K", modes = nx, changes = true, desc = "Move cell up", fn = change(edit.move, -1) },
  { key = "J", modes = nx, changes = true, desc = "Move cell down", fn = change(edit.move, 1) },

  { name = "output", key = "o", desc = "Open full output, picture, chart", fn = with(M.open_output) },
  { name = "yank-output", key = "Y", desc = "Copy output", fn = with(M.yank_output) },
  { name = "copy-image", key = "I", desc = "Copy picture of the output", fn = M.copy_image },
  { name = "fold-output", key = "z", desc = "Fold / unfold output", fn = with(M.toggle_output) },
  { key = "c", desc = "Clear cell output", fn = with(M.clear, false) },
  { name = "clear", key = "C", desc = "Clear all outputs", fn = with(M.clear, true) },
  { name = "inspect", key = "h", desc = "What the kernel knows about the word here", fn = with(M.inspect) },
  { name = "export", key = "E", desc = "Export as script", fn = M.export },
  { name = "variables", key = "v", desc = "Variables", fn = function() require("uraynus.variables").open() end },
  { name = "table", key = "T", desc = "Table of the variable under the cursor", fn = function(name) require("uraynus.viewer").command(name) end },
}

return M
