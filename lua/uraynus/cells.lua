-- The cells of a notebook buffer: where each one starts and ends, and which id it has.
--
-- The layout is parsed once and then kept up to date from the lines that changed, so a
-- keystroke costs the same in a small and in a huge notebook. A cell keeps the same Lua
-- table for as long as it exists, so other modules can use it as a key.
local M = {}

local api = vim.api
local ns = api.nvim_create_namespace("uraynus.cells") -- one extmark per `# %%` line → cell id

---@class uraynus.Cell
---@field kind "code"|"markdown"|"raw"
---@field id? string known to the engine; nil until a new cell is synced
---@field title string text after `# %%`
---@field row? integer 0-based row of the `# %%` line (nil: text above the first one)
---@field start integer first row (`row`, or `first` when there is no `# %%` line)
---@field first integer first row below the `# %%` line
---@field last integer last row, blank lines at the end included
---@field anchor integer last row that isn't blank, or the one blank line of an empty cell
---@field text string the lines without blank ones at the end (what the kernel gets)
---@field rev integer goes up when the cell or its output changes
---@field gone? boolean no longer in the buffer

local function state(buf)
  return require("uraynus.notebook").bufs[buf]
end

local kinds = { markdown = "markdown", md = "markdown", raw = "raw", code = "code" }

--- Is this line a cell marker? Same rules as the engine (src/notebook.rs).
---@return string? kind, string? title
local function parse_marker(line, pattern)
  local rest = line:find("%%", 1, true) and line:match(pattern)
  if not rest or not (rest == "" or rest:find("^[ \t%[]")) then
    return nil
  end
  rest = vim.trim(rest)
  local tag, title = rest:match("^%[([^%]]*)%](.*)$")
  local kind = tag and kinds[tag:lower()]
  if kind then
    return kind, vim.trim(title)
  end
  return "code", rest
end

local function marker_pattern(comment)
  return "^[ \t]*" .. vim.pesc(comment) .. "[ \t]*%%%%(.*)$"
end

---@param comment string comment leader of the language
function M.is_marker(line, comment)
  return parse_marker(line, marker_pattern(comment)) ~= nil
end

--- Parse `lines`, which start at buffer row `from`.
local function parse(lines, from, comment)
  local pattern = marker_pattern(comment)
  local cells = {}
  local cur
  local function close(last)
    cur.last = last
    local anchor = cur.start
    for r = last, cur.first, -1 do
      if lines[r - from + 1]:find("%S") then
        anchor = r
        break
      end
    end
    if cur.row and anchor == cur.row and cur.first <= last then
      anchor = cur.first -- an empty cell: its blank line is the place to type
    end
    cur.anchor = anchor
    cur.text = anchor >= cur.first and table.concat(lines, "\n", cur.first - from + 1, anchor - from + 1) or ""
    -- blank lines above the first cell are nothing
    if cur.row or lines[anchor - from + 1]:find("%S") then
      cells[#cells + 1] = cur
    end
  end
  for i, line in ipairs(lines) do
    local row = from + i - 1
    local kind, title = parse_marker(line, pattern)
    if kind then
      if cur then
        close(row - 1)
      end
      cur = { kind = kind, title = title, row = row, start = row, first = row + 1, rev = 1 }
    elseif not cur then
      cur = { kind = "code", title = "", start = row, first = row, rev = 1 }
    end
  end
  if cur then
    close(from + #lines - 1)
  end
  return cells
end

--- Index of the last cell that starts at or above `row` (0: none).
local function find(cells, row)
  local lo, hi = 0, #cells
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if cells[mid].start <= row then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return lo
end

--- Ids of the markers in rows [from, to), by row.
local function ids_in(buf, st, from, to)
  local by_row = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, ns, { from, 0 }, { to, 0 }, { details = true })) do
    local id = st.ids[m[1]]
    if id and not m[4].invalid and m[2] < to then
      by_row[m[2]] = id
    end
  end
  return by_row
end

local function mark(buf, st, c, id)
  if c.id ~= id then
    c.id, c.rev = id, c.rev + 1 -- it may come with an output
  end
  -- invalidate: hidden while its line is deleted, back with undo
  st.ids[api.nvim_buf_set_extmark(buf, ns, c.row, 0, { invalidate = true })] = id
end

--- Forget which cell a `# %%` line belonged to.
local function unmark(buf, st, row)
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, ns, { row, 0 }, { row, -1 }, {})) do
    api.nvim_buf_del_extmark(buf, ns, m[1])
    st.ids[m[1]] = nil
  end
end

local parsed = { "kind", "title", "row", "start", "first", "last", "anchor", "text" }

--- The layout after lines [first, last) became [first, new_last).
local function update(buf, st, first, last, new_last)
  local cells, count = st.layout, api.nvim_buf_line_count(buf)
  local delta = new_last - last
  local i = math.max(find(cells, first - 1), 1)
  local j = math.max(find(cells, last - 1), i)
  local from = i > 1 and cells[i].start or 0
  local to = cells[j + 1] and cells[j + 1].start + delta or count
  local new = parse(api.nvim_buf_get_lines(buf, from, to, false), from, st.comment)

  -- a cell that is still there keeps its table
  local by_row, by_id = {}, {}
  for k = i, math.min(j, #cells) do
    local c = cells[k]
    c.gone = true
    if c.start < first then
      by_row[c.start] = c
    elseif c.start >= last then
      by_row[c.start + delta] = c
    end
    if c.id then
      by_id[c.id] = c
    end
  end
  local ids = ids_in(buf, st, from, to)
  for k, c in ipairs(new) do
    c.id = c.row and ids[c.row]
    local old = c.id and by_id[c.id] or not c.id and by_row[c.start]
    if old and old.gone then
      for _, field in ipairs(parsed) do
        old[field] = c[field]
      end
      old.rev, old.gone = old.rev + 1, nil
      new[k] = old
    else
      st.added[#st.added + 1] = c
    end
  end
  for k = i, math.min(j, #cells) do
    if cells[k].gone then
      st.removed[#st.removed + 1] = cells[k]
      st.removals = st.removals + 1
    end
  end

  -- the rows whose folds sections.lua has to work out again, in one range
  local r = st.refold or { from = from, to = to }
  if st.refold and r.to >= last then
    r.to = r.to + delta
  end
  st.refold = { from = math.min(r.from, from), to = math.max(r.to, to) }

  if cells[j + 1] and cells[j + 1].start == last then
    cells[j + 1].rev = cells[j + 1].rev + 1 -- what hangs on its first line may have stayed behind
  end
  local out = {}
  for k = 1, i - 1 do
    out[k] = cells[k]
  end
  vim.list_extend(out, new)
  for k = j + 1, #cells do
    local c = cells[k]
    c.row = c.row and c.row + delta
    c.start, c.first, c.last, c.anchor = c.start + delta, c.first + delta, c.last + delta, c.anchor + delta
    out[#out + 1] = c
  end
  return out
end

--- Note that lines [first, last) became [first, new_last) (called for every change).
function M.changed(buf, tick, first, last, new_last)
  local st = state(buf)
  if tick <= st.tick then
    return -- already read: another plugin's handler ran first and asked for the layout
  end
  local asked = st.asked
  if asked then -- see sections.foldexpr(); about this change or an earlier one
    local more = new_last - last
    asked.from, asked.to = math.max(asked.from + math.min(more, 0), 0), asked.to + math.max(more, 0)
  end
  local p = st.pending
  if p then
    -- join it with the earlier change: old lines [first, old) are now [first, new)
    local now = math.max(p.new, last)
    p.first, p.old, p.new = math.min(p.first, first), p.old + now - p.new, now + new_last - last
    p.tick = tick
  else
    st.pending = { first = first, old = last, new = new_last, tick = tick }
  end
end

--- The change counter moved without a change of text (a write does that).
function M.touched(buf, tick)
  local st = state(buf)
  local seen = st.pending or st
  if seen.tick == tick - 1 then
    seen.tick = tick
  end
end

--- All cells of the buffer, top to bottom. Read only.
---@return uraynus.Cell[]
function M.layout(buf)
  local st = state(buf)
  local tick = api.nvim_buf_get_changedtick(buf)
  if st.tick ~= tick then
    local p = st.pending
    if not p or p.tick ~= tick then
      local old = st.line_count
      p = { first = 0, old = old, new = api.nvim_buf_line_count(buf) }
    end
    st.layout = update(buf, st, p.first, p.old, p.new)
    st.tick, st.pending, st.line_count = tick, nil, api.nvim_buf_line_count(buf)
  end
  return st.layout
end

--- What this module keeps in the state of a buffer, when nothing is known yet.
---@param st uraynus.Buf
function M.init(st)
  st.ids, st.layout, st.added, st.removed, st.lost = {}, {}, {}, {}, {}
  st.tick, st.pending, st.line_count, st.removals = -1, nil, 0, 0
end

--- Start over: the buffer was just filled with a notebook.
---@param markers {line: integer, id: string}[]
function M.reset(buf, markers)
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  M.init(state(buf))
  M.set_markers(buf, markers)
end

--- The cell at a row, and its index. Rows above the first cell count as the first one.
---@return uraynus.Cell?, integer index
function M.cell_at(buf, row)
  local cells = M.layout(buf)
  local i = math.max(find(cells, row), 1)
  return cells[i], i
end

--- The cell drawn at a row, without parsing anything (used while the screen is drawn).
---@return uraynus.Cell?, integer index
function M.drawn_at(st, row)
  local i = find(st.layout, row)
  return st.layout[i], i
end

--- Was the cell edited after the run its output comes from?
---@param cs uraynus.CellState
function M.is_stale(c, cs)
  return cs.ran ~= nil and cs.count ~= nil and cs.ran ~= c.text
end

--- The row of a line that a traceback names.
---@param line integer 1-based, without the blank lines at the start: IPython takes them off
---@param code? string what the line says: a formatter may have moved it since
function M.row_of(c, line, code)
  local _, blank = (c.text:match("^%s*\n") or ""):gsub("\n", "")
  line = line + blank
  local best
  for i, text in ipairs(code and code ~= "" and vim.split(c.text, "\n") or {}) do
    if vim.trim(text) == code and (not best or math.abs(i - line) < math.abs(best - line)) then
      best = i
    end
  end
  return c.first + (best or line) - 1
end

---@return uraynus.Cell?
function M.by_id(buf, id)
  for _, c in ipairs(M.layout(buf)) do
    if c.id == id then
      return c
    end
  end
end

--- Find out which new cells are old ones: undo, cut and paste and reformatting take a
--- cell away and bring it back. Its outputs then come back with its id.
function M.settle(buf)
  local st = state(buf)
  local cells = M.layout(buf)
  if #st.added == 0 and #st.removed == 0 then
    return
  end
  local ids = ids_in(buf, st, 0, api.nvim_buf_line_count(buf))
  local live = {}
  for _, c in ipairs(cells) do
    local id = c.row and (ids[c.row] or c.id)
    if id and live[id] then
      id = nil -- pasted, and then the cut was undone
      unmark(buf, st, c.row)
    elseif id and not ids[c.row] then
      mark(buf, st, c, id)
    end
    c.id = id
    if id then
      live[id] = c
    end
  end
  local fresh = vim.tbl_filter(function(c)
    return c.row and not c.id and not c.gone
  end, st.added)
  local gone = vim.tbl_filter(function(c)
    return c.id and not live[c.id]
  end, st.removed)
  st.added, st.removed = {}, {}
  vim.list_extend(st.lost, gone)

  -- the same text: cut and pasted
  local rest = {}
  for _, c in ipairs(fresh) do
    for k = #st.lost, 1, -1 do
      local old = st.lost[k]
      if c.text ~= "" and old.kind == c.kind and old.text == c.text then
        if not live[old.id] then
          mark(buf, st, c, old.id)
          live[old.id] = c
        end
        table.remove(st.lost, k)
        if c.id then
          break
        end
      end
    end
    if not c.id then
      rest[#rest + 1] = c
    end
  end
  -- as many cells as before, of the same kinds: rewritten where they are
  gone = vim.tbl_filter(function(c)
    return not live[c.id]
  end, gone)
  local same = #rest == #gone
  for k, c in ipairs(rest) do
    same = same and c.kind == gone[k].kind
  end
  if same then
    for k, c in ipairs(rest) do
      mark(buf, st, c, gone[k].id)
    end
  end
end

--- Where the cells with a known id are, for the engine.
function M.markers(buf)
  M.settle(buf)
  local out = {}
  for _, c in ipairs(M.layout(buf)) do
    if c.row and c.id then
      out[#out + 1] = { line = c.row, id = c.id }
    end
  end
  return out
end

--- Take over the ids the engine gave. A cell it had to rename keeps its outputs.
---@param markers {line: integer, id: string}[]
function M.set_markers(buf, markers)
  local st = state(buf)
  local by_line = {}
  for _, m in ipairs(markers) do
    by_line[m.line] = m.id
  end
  for _, c in ipairs(M.layout(buf)) do
    local id = c.row and by_line[c.row]
    if id and id ~= c.id then
      if c.id then
        st.cells[id], st.cells[c.id] = st.cells[c.id], nil
      end
      M.set_id(buf, c, id)
    end
  end
end

--- Give a cell its id (after a command that rewrote its `# %%` line).
---@param c uraynus.Cell
function M.set_id(buf, c, id)
  local st = state(buf)
  unmark(buf, st, c.row)
  mark(buf, st, c, id)
end

return M
