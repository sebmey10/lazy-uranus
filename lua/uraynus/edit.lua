-- Changing cells: insert, delete, paste, move, split, merge, code or text. A cell is just
-- lines, so undo, registers and `.` work as for any other text.
local api = vim.api
local cells = require("uraynus.cells")
local notebook = require("uraynus.notebook")

local M = {}

local function set_lines(buf, first, last, lines)
  api.nvim_buf_set_lines(buf, first, last, false, lines)
end

local function get_lines(buf, first, last)
  return api.nvim_buf_get_lines(buf, first, last + 1, false)
end

local function marker(st, kind)
  return st.comment .. (kind == "code" and " %%" or (" %%%% [%s]"):format(kind))
end

local function is_blank(line)
  return not (line or ""):find("%S")
end

--- Put the cursor where one starts typing in a cell.
---@param c uraynus.Cell
function M.go_to(buf, c)
  api.nvim_win_set_cursor(0, { math.min(c.first, api.nvim_buf_line_count(buf) - 1) + 1, 0 })
end

local function cell_on(buf, row)
  return (cells.cell_at(buf, row))
end

-- ───────────────────────────── which cells ─────────────────────────────

--- The cells a command is about: those touched by the selection, a closed fold (so a folded
--- section is one thing), or `count` cells from the cursor on. Leaves visual mode.
---@param count? integer default 1
---@return integer? buf, integer first, integer last indices in the layout (1, 0: no cells)
---@return boolean? visual it was a selection
function M.targets(count)
  local buf = notebook.current()
  if not buf then
    return nil, 0, 0
  end
  local from, to = vim.fn.line("."), vim.fn.line(".")
  local visual = false
  if api.nvim_get_mode().mode:find("^[vVsS\22\19]") then
    from, to = math.min(from, vim.fn.line("v")), math.max(from, vim.fn.line("v"))
    vim.cmd("normal! \27")
    visual = true
  end
  from = vim.fn.foldclosed(from) > 0 and vim.fn.foldclosed(from) or from
  to = math.max(to, vim.fn.foldclosedend(to))
  local layout = cells.layout(buf)
  if #layout == 0 then
    return buf, 1, 0, visual
  end
  local _, first = cells.cell_at(buf, from - 1)
  local _, last = cells.cell_at(buf, to - 1)
  if first == last then
    last = first + (count or 1) - 1
  end
  return buf, math.min(first, #layout), math.min(last, #layout), visual
end

-- ───────────────────────────── insert, delete ─────────────────────────────

--- Put a block of lines (whole cells) between two others, with a blank line on each side.
---@param at integer the row it starts at: a cell's first one, or the end of the buffer
---@return integer row the block's first line
local function put(buf, at, lines)
  local count = api.nvim_buf_line_count(buf)
  local block = vim.deepcopy(lines)
  if at < count and not is_blank(block[#block]) then
    block[#block + 1] = ""
  end
  if at > 0 then
    local above = cell_on(buf, at - 1)
    if above and above.start < at and above.anchor == above.last then
      table.insert(block, 1, "")
      set_lines(buf, at, at, block)
      return at + 1
    end
  end
  set_lines(buf, at, at, block)
  return at
end

--- Add a cell and put the cursor in it.
---@param where "above"|"below"
---@param kind? "code"|"markdown"
function M.insert(where, kind)
  local buf, first, last = M.targets()
  if not buf then
    return
  end
  local st, layout = notebook.bufs[buf], cells.layout(buf)
  -- text cells are comments: with the sign there, what is typed first is already text
  local body = kind == "markdown" and st.comment .. " " or ""
  local at = #layout == 0 and 0 or where == "above" and layout[first].start or layout[last].last + 1
  local new = { marker(st, kind or "code"), body }
  if body == "" and at < api.nvim_buf_line_count(buf) then
    new[3] = ""
  end
  local row = put(buf, at, new)
  api.nvim_win_set_cursor(0, { row + 2, #body })
end

--- Cut cells into the register: `p` puts them back, outputs included.
function M.delete(count)
  local buf, first, last = M.targets(count)
  if not buf then
    return
  end
  local layout = cells.layout(buf)
  if last < first then
    return
  end
  local from, to = layout[first].start, layout[last].last
  vim.fn.setreg(vim.v.register, get_lines(buf, from, to), "l")
  set_lines(buf, from, to + 1, {})
  if #cells.layout(buf) == 0 then
    cells.settle(buf) -- the new cell isn't the old one
    set_lines(buf, 0, -1, { marker(notebook.bufs[buf], "code"), "" })
  end
  M.go_to(buf, cell_on(buf, math.min(from, api.nvim_buf_line_count(buf) - 1)))
end

--- Put the register between cells: cells as they are, anything else as a new code cell.
---@param where "above"|"below"
function M.paste(where, count)
  local buf, first, last = M.targets()
  if not buf then
    return
  end
  local st = notebook.bufs[buf]
  local lines = vim.fn.getreg(vim.v.register, 1, true)
  while is_blank(lines[#lines]) and #lines > 1 and is_blank(lines[#lines - 1]) do
    lines[#lines] = nil
  end
  while is_blank(lines[1]) and #lines > 0 do
    table.remove(lines, 1)
  end
  if #lines == 0 then
    require("uraynus.ui").notify("The register is empty")
    return
  end
  if not cells.is_marker(lines[1], st.comment) then
    table.insert(lines, 1, marker(st, "code"))
  end
  local layout = cells.layout(buf)
  local at = #layout == 0 and 0 or where == "above" and layout[first].start or layout[last].last + 1
  local row
  for _ = 1, count or 1 do
    row = put(buf, at, lines)
  end
  M.go_to(buf, cell_on(buf, row))
end

function M.duplicate(count)
  local buf, first, last = M.targets(count)
  if not buf then
    return
  end
  local layout = cells.layout(buf)
  if layout[last] then
    local row = put(buf, layout[last].last + 1, M.lines_of(buf, first, last))
    M.go_to(buf, cell_on(buf, row))
  end
end

--- The lines of cells first..last, each with its `# %%` line and one blank line in between.
function M.lines_of(buf, first, last)
  local st, layout = notebook.bufs[buf], cells.layout(buf)
  local out = {}
  for i = first, last do
    local c = layout[i]
    if i > first then
      out[#out + 1] = ""
    end
    if not c.row then
      out[#out + 1] = marker(st, "code")
    end
    vim.list_extend(out, get_lines(buf, c.start, c.anchor))
  end
  return out
end

-- ───────────────────────────── change ─────────────────────────────

--- A cell's lines as those of another kind: text cells are comments.
---@param kind "code"|"markdown"|"raw"
local function as_kind(buf, c, kind)
  local comment = notebook.bufs[buf].comment
  local lines = get_lines(buf, c.first, c.anchor)
  if (kind == "code") == (c.kind == "code") then
    return lines
  end
  for i, l in ipairs(lines) do
    if kind == "code" then
      lines[i] = l:gsub("^" .. vim.pesc(comment) .. " ?", "")
    else
      lines[i] = l == "" and i > 1 and comment or comment .. " " .. l
    end
  end
  return lines
end

---@param kind "code"|"markdown"|"raw"|fun(c: uraynus.Cell): "code"|"markdown"
function M.set_kind(kind, count)
  local buf, first, last = M.targets(count)
  if not buf then
    return
  end
  local st, at = notebook.bufs[buf], api.nvim_win_get_cursor(0)
  for i = first, last do
    local c = cells.layout(buf)[i]
    local new = c and (type(kind) == "function" and kind(c) or kind) --[[@as string]]
    if c and c.kind ~= new then
      local id = c.id
      local title = c.title ~= "" and " " .. c.title or ""
      local lines = as_kind(buf, c, new)
      table.insert(lines, 1, marker(st, new) .. title)
      set_lines(buf, c.start, c.anchor + 1, lines)
      if id then
        cells.set_id(buf, cell_on(buf, c.start), id)
      end
    end
  end
  api.nvim_win_set_cursor(0, { math.min(at[1], api.nvim_buf_line_count(buf)), at[2] })
end

function M.toggle_text(count)
  M.set_kind(function(c)
    return c.kind == "code" and "markdown" or "code"
  end, count)
end

--- Start a new cell at the cursor's line. The upper half keeps the output.
function M.split()
  local buf = notebook.current()
  local c = buf and cell_on(buf, vim.fn.line(".") - 1)
  if not c then
    return
  end
  local row = math.max(vim.fn.line(".") - 1, c.first)
  set_lines(buf, row, row, { "", marker(notebook.bufs[buf], c.kind) })
  api.nvim_win_set_cursor(0, { math.min(row + 3, api.nvim_buf_line_count(buf)), 0 })
end

--- Join the selected cells, or the cell and the next one. The first one's kind and output stay.
function M.merge_below(count)
  local buf, first, last, visual = M.targets((count or 1) + 1)
  if not buf then
    return
  end
  local layout = cells.layout(buf)
  local c, id = layout[first], layout[first] and layout[first].id
  if not c or first == last then
    return
  end
  local lines = get_lines(buf, c.start, c.anchor)
  for i = first + 1, last do
    if c.kind == "markdown" then
      lines[#lines + 1] = notebook.bufs[buf].comment -- a new paragraph
    end
    vim.list_extend(lines, as_kind(buf, layout[i], c.kind))
  end
  local start = c.start
  set_lines(buf, start, layout[last].anchor + 1, lines)
  if id then
    cells.set_id(buf, cell_on(buf, start), id)
  end
  if visual then
    M.go_to(buf, cell_on(buf, start))
  end
end

--- Move cells up or down, past `count` others. Selected cells stay selected.
---@param direction -1|1
function M.move(direction, count)
  local buf, first, last, visual = M.targets()
  if not buf then
    return
  end
  local layout = cells.layout(buf)
  local other = math.max(1, math.min(#layout, (direction < 0 and first or last) + direction * (count or 1)))
  local steps = direction < 0 and first - other or other - last
  if last < first or steps <= 0 then
    return
  end
  -- two blocks change places
  local top, bottom = math.min(first, other), math.max(last, other)
  local split = direction < 0 and first or last + 1 -- where the lower block starts
  local ids = {}
  for i = top, bottom do
    ids[i < split and i + bottom - split + 1 or i - split + top] = layout[i].id
  end
  local start = layout[top].start
  local line = vim.fn.line(".") - 1 - layout[first].start
  local lines = M.lines_of(buf, split, bottom)
  lines[#lines + 1] = ""
  vim.list_extend(lines, M.lines_of(buf, top, split - 1))
  set_lines(buf, start, layout[bottom].anchor + 1, lines)
  for i, id in pairs(ids) do
    cells.set_id(buf, cells.layout(buf)[i], id)
  end
  layout = cells.layout(buf)
  local to = direction < 0 and top or bottom - (last - first)
  if visual then
    api.nvim_win_set_cursor(0, { layout[to].start + 1, 0 })
    vim.cmd("normal! V")
    api.nvim_win_set_cursor(0, { layout[to + last - first].anchor + 1, 0 })
    return
  end
  local moved = layout[to]
  api.nvim_win_set_cursor(0, { math.min(moved.start + math.max(line, 0), moved.last) + 1, 0 })
end

return M
