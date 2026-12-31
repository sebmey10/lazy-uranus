-- What one can do with cells, and the list the keys and `:Uraynus` commands are made from.
local api = vim.api
local cells = require("uraynus.cells")
local kernel = require("uraynus.kernel")
local markdown = require("uraynus.markdown")
local notebook = require("uraynus.notebook")
local ui = require("uraynus.ui")
local view = require("uraynus.view")

local M = {}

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

local function set_lines(buf, first, last, lines)
  api.nvim_buf_set_lines(buf, first, last, false, lines)
end

--- Put the cursor where one starts typing in a cell.
local function go_to(buf, c)
  api.nvim_win_set_cursor(0, { math.min(c.first, api.nvim_buf_line_count(buf) - 1) + 1, 0 })
end

local function marker(st, kind)
  return st.comment .. (kind == "code" and " %%" or (" %%%% [%s]"):format(kind))
end

-- ───────────────────────────── running ─────────────────────────────

---@param which "cell"|"all"|"above"|"below"
---@param opts? {advance?: boolean, buf?: integer} advance: go to the next cell, or make one
function M.run(which, opts)
  opts = opts or {}
  local buf = opts.buf or notebook.current()
  local st = buf and notebook.bufs[buf]
  if not st then
    return
  end
  local res, err = notebook.sync(buf)
  if not res then
    ui.notify("Could not run: " .. tostring(err), "ERROR")
    return
  end
  local _, index = cells.cell_at(buf, which == "all" and 0 or cursor_row())
  local layout = cells.layout(buf)
  local ids = {}
  for i, c in ipairs(layout) do
    local wanted = which == "all"
      or which == "cell" and i == index
      or which == "above" and i < index
      or which == "below" and i >= index
    if wanted and c.id and c.kind == "code" then
      st.cells[c.id] = st.cells[c.id] or {}
      st.cells[c.id].ran = c.text
      st.cells[c.id].follow = which == "cell"
      ids[#ids + 1] = c.id
    end
  end
  if #ids > 0 then
    notebook.send(buf, "execute", { cells = ids })
  end
  if opts.advance then
    if layout[index + 1] then
      go_to(buf, layout[index + 1])
    else
      M.insert("below")
    end
  end
end

-- ───────────────────────────── editing ─────────────────────────────

--- Add a cell and put the cursor in it.
---@param where "above"|"below"
---@param kind? "code"|"markdown"
function M.insert(where, kind)
  local buf, st, c = here()
  if not buf then
    return
  end
  -- text cells are comments: with the sign there, what is typed first is already text
  local body = kind == "markdown" and st.comment .. " " or ""
  local new = { marker(st, kind or "code"), body }
  local row
  if where == "above" then
    row = c and c.start or 0
    new[3] = ""
  else
    row = c and c.last + 1 or api.nvim_buf_line_count(buf)
    if row < api.nvim_buf_line_count(buf) then
      new[3] = ""
    end
    if (api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""):find("%S") or c.anchor == c.last then
      table.insert(new, 1, "")
    end
  end
  set_lines(buf, row, row, new)
  local at = row + (new[1] == "" and 2 or 1)
  api.nvim_win_set_cursor(0, { at + 1, #body })
end

function M.delete()
  local buf, st, c = here()
  if not c then
    return
  end
  vim.fn.setreg('"', api.nvim_buf_get_lines(buf, c.start, c.last + 1, false), "l")
  set_lines(buf, c.start, c.last + 1, {})
  if #cells.layout(buf) == 0 then
    set_lines(buf, 0, -1, { marker(st, "code"), "" })
    api.nvim_win_set_cursor(0, { 2, 0 })
  end
end

---@param kind "code"|"markdown"|"raw"
function M.set_kind(kind)
  local buf, st, c = here()
  if not c or c.kind == kind then
    return
  end
  local comment, id = st.comment, c.id
  local lines = {}
  for i, l in ipairs(api.nvim_buf_get_lines(buf, c.first, c.anchor + 1, false)) do
    if kind == "code" then
      l = l:gsub("^" .. vim.pesc(comment) .. " ?", "")
    elseif c.kind == "code" then
      l = l == "" and i > 1 and comment or comment .. " " .. l
    end
    lines[i] = l
  end
  local title = c.title ~= "" and " " .. c.title or ""
  set_lines(buf, c.start, c.anchor + 1, { marker(st, kind) .. title, unpack(lines) })
  if id then
    cells.set_id(buf, cells.cell_at(buf, c.start), id)
  end
end

function M.toggle_text()
  local _, _, c = here()
  if c then
    M.set_kind(c.kind == "code" and "markdown" or "code")
  end
end

--- Start a new cell at the cursor's line.
function M.split()
  local buf, st, c = here()
  if not c then
    return
  end
  local row = math.max(cursor_row(), c.first)
  set_lines(buf, row, row, { "", marker(st, c.kind) })
  api.nvim_win_set_cursor(0, { math.min(row + 3, api.nvim_buf_line_count(buf)), 0 })
end

function M.merge_below()
  local buf, _, c, index = here()
  local below = c and cells.layout(buf)[index + 1]
  if below then
    set_lines(buf, c.anchor + 1, below.first, {})
  end
end

---@param direction -1|1
function M.move(direction)
  local buf, _, c, index = here()
  local other = c and cells.layout(buf)[index + direction]
  if not other or not c.row or not other.row then
    return
  end
  local upper, lower = c, other
  if direction < 0 then
    upper, lower = other, c
  end
  local first, last = upper.row, lower.anchor
  local up = api.nvim_buf_get_lines(buf, lower.row, lower.anchor + 1, false)
  local down = api.nvim_buf_get_lines(buf, upper.row, upper.anchor + 1, false)
  local below = first + #up + 1 -- where the upper cell goes
  local up_id, down_id = lower.id, upper.id
  local line = cursor_row() - c.row
  local blank = { "" }
  set_lines(buf, first, last + 1, vim.list_extend(vim.list_extend(up, blank), down))
  for row, id in pairs({ [first] = up_id, [below] = down_id }) do
    cells.set_id(buf, cells.cell_at(buf, row), id)
  end
  local start = direction < 0 and first or below
  api.nvim_win_set_cursor(0, { math.min(start + line, start + (direction < 0 and #up or #down)) + 1, 0 })
end

-- ───────────────────────────── moving around ─────────────────────────────

---@param direction -1|1
function M.go(direction)
  local buf, _, _, index = here()
  if not buf then
    return
  end
  local layout = cells.layout(buf)
  local target = layout[math.min(math.max(index + direction * vim.v.count1, 1), #layout)]
  if target then
    go_to(buf, target)
  end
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

--- Headings of the text cells, in order.
---@return {row: integer, level: integer, text: string}[]
function M.headings(buf)
  local comment = "^" .. vim.pesc(notebook.bufs[buf].comment) .. " ?"
  local out = {}
  for _, c in ipairs(cells.layout(buf)) do
    local fenced = false
    for i, line in ipairs(c.kind == "markdown" and vim.split(c.text, "\n", { plain = true }) or {}) do
      local text = line:gsub(comment, "")
      if text:find("^%s*```") or text:find("^%s*~~~") then
        fenced = not fenced
      end
      local hashes, title = text:match("^(#+)%s+(.-)%s*$")
      if not fenced and hashes and #hashes <= 6 and title ~= "" then
        local plain = {}
        for _, chunk in ipairs((markdown.render_line(title))) do
          plain[#plain + 1] = chunk[1]
        end
        out[#out + 1] = { row = c.first + i - 1, level = #hashes, text = table.concat(plain) }
      end
    end
  end
  return out
end

--- Pick a heading and go there.
function M.outline()
  local buf = notebook.current()
  if not buf then
    return
  end
  local items = M.headings(buf)
  if #items == 0 then
    ui.notify("No headings yet. Start a line in a text cell with # to add one.")
    return
  end
  local win = api.nvim_get_current_win()
  vim.ui.select(items, {
    prompt = "Outline",
    format_item = function(h)
      return ("  "):rep(h.level - 1) .. h.text
    end,
  }, function(h)
    if h and api.nvim_win_is_valid(win) then
      api.nvim_win_call(win, function()
        vim.cmd("normal! m'")
        api.nvim_win_set_cursor(win, { h.row + 1, 0 })
        vim.cmd("normal! zt")
      end)
    end
  end)
end

-- ───────────────────────────── output ─────────────────────────────

---@param all boolean every cell, not just this one
function M.clear(all)
  local buf, st = notebook.current()
  if not buf or not notebook.sync(buf) then
    return
  end
  local c = cells.cell_at(buf, cursor_row())
  local res, err = notebook.call(buf, "clear", { cells = not all and { c.id } or nil })
  if not res then
    ui.notify(tostring(err), "ERROR")
    return
  end
  for _, id in ipairs(res.cells) do
    local cs = st.cells[id] or {}
    require("uraynus.images").close(cs)
    if cs.state == "running" or cs.state == "queued" then
      cs.rendered = nil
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

--- The whole output: text in a window, pictures and web pages in their own programs.
function M.open_output()
  local buf, st, c = here()
  if not c then
    return
  end
  if not st.cells[c.id] then
    ui.notify("This cell has no output")
    return
  end
  local res, err = notebook.call(buf, "output_text", { cell = c.id })
  if not res then
    ui.notify(tostring(err), "WARN")
    return
  end
  local items = {}
  for _, t in ipairs(require("uraynus.viewer").tables_of(buf, c)) do
    items[#items + 1] = { ("Open %s as a table"):format(t.title), function() require("uraynus.viewer").open(buf, t.target, t.title) end }
  end
  if res.text:find("%S") then
    items[#items + 1] = { "Show the text", function() ui.show_text("Output", res.text) end }
  end
  for _, image in ipairs(res.images) do
    items[#items + 1] = { "Open the " .. image.mime:gsub("^image/", ""):upper() .. " image", function() ui.open(image.path) end }
  end
  for _, path in ipairs(res.files) do
    items[#items + 1] = { "Open the web page", function() ui.open(path) end }
  end
  if #items == 0 then
    ui.notify("This cell has no output")
  elseif #items == 1 then
    items[1][2]()
  else
    ui.menu("Output", items)
  end
end

--- Documentation of the object under the cursor, from the running kernel.
function M.inspect()
  local buf, _, c = here()
  if not c then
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

---@class uraynus.Command
---@field name? string `:Uraynus <name>`
---@field key? string after the prefix (<leader>j), or a whole key like <S-CR>
---@field modes? string[] default: normal mode
---@field desc string
---@field fn fun(arg?: string)

--- Everything the keys, which-key and `:Uraynus` offer. A module that adds a command puts
--- it here: `table.insert(require("uraynus.actions").commands, {…})`.
---@type uraynus.Command[]
M.commands = {
  { key = "<S-CR>", modes = { "n", "i" }, desc = "Run cell and advance", fn = with(M.run, "cell", { advance = true }) },
  { key = "<C-CR>", modes = { "n", "i" }, desc = "Run cell", fn = with(M.run, "cell") },
  { name = "run", key = "r", desc = "Run cell", fn = with(M.run, "cell") },
  { key = "n", desc = "Run cell and advance", fn = with(M.run, "cell", { advance = true }) },
  { name = "run-all", key = "R", desc = "Run all cells", fn = with(M.run, "all") },
  { name = "run-above", key = "u", desc = "Run all above", fn = with(M.run, "above") },
  { name = "run-below", key = "e", desc = "Run cell and everything below", fn = with(M.run, "below") },

  { name = "interrupt", key = "i", desc = "Interrupt kernel", fn = kernel.interrupt },
  { name = "restart", key = "0", desc = "Restart kernel", fn = with(kernel.restart, false) },
  { name = "restart-run-all", key = "X", desc = "Restart kernel and run all", fn = with(kernel.restart, true) },
  { name = "kernel", key = "k", desc = "Select kernel", fn = kernel.select },

  -- like Jupyter's command mode: a, b, dd, y, m, …
  { key = "a", desc = "Insert cell above", fn = with(M.insert, "above") },
  { key = "b", desc = "Insert cell below", fn = with(M.insert, "below") },
  { key = "B", desc = "Insert text cell below", fn = with(M.insert, "below", "markdown") },
  { key = "d", desc = "Delete cell", fn = M.delete },
  { key = "y", desc = "Cell to code", fn = with(M.set_kind, "code") },
  { key = "m", desc = "Cell to text (markdown)", fn = with(M.set_kind, "markdown") },
  { key = "t", desc = "Toggle code / text", fn = M.toggle_text },
  { key = "s", desc = "Split cell at cursor", fn = M.split },
  { key = "M", desc = "Merge with cell below", fn = M.merge_below },
  { key = "K", desc = "Move cell up", fn = with(M.move, -1) },
  { key = "J", desc = "Move cell down", fn = with(M.move, 1) },

  { name = "output", key = "o", desc = "Open full output / image / HTML", fn = M.open_output },
  { name = "fold-output", key = "z", desc = "Fold / unfold output", fn = with(M.toggle_output) },
  { key = "c", desc = "Clear cell output", fn = with(M.clear, false) },
  { name = "clear", key = "C", desc = "Clear all outputs", fn = with(M.clear, true) },
  { name = "inspect", key = "h", desc = "Documentation of the object under the cursor", fn = M.inspect },
  { name = "export", key = "E", desc = "Export as script", fn = M.export },
  { name = "variables", key = "v", desc = "Variables", fn = function() require("uraynus.variables").open() end },
  { name = "table", key = "T", desc = "Table of the variable under the cursor", fn = function(name) require("uraynus.viewer").command(name) end },
  { name = "outline", key = "O", desc = "Outline (go to a heading)", fn = M.outline },
}

return M
