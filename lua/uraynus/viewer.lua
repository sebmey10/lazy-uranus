-- A table that fills the screen: DataFrames, arrays and tensors of any size.
--
-- Only a block of rows and columns around the ones on screen is here; the rest stays in the
-- kernel, which also sorts and filters (src/explore.py). In the buffer a row is a line, so
-- moving, scrolling and searching are Neovim's own; the block follows the cursor.
local api = vim.api
local rpc = require("uraynus.rpc")
local ui = require("uraynus.ui")

local M = {}

local ns = api.nvim_create_namespace("uraynus.viewer")
local GAP = 2 -- blanks between columns
local WIDEST = 40 -- columns of screen for one of the table; longer text is cut
local SMALL = 40000 -- cells: a table with fewer is loaded whole

---@class uraynus.Column a column of the block, as the kernel tells it
---@field name string
---@field dtype string
---@field right boolean numbers: aligned on the right
---@field cells string[]
---@field nulls integer[] 0-based rows of the block without a value

---@class uraynus.Table
---@field nb integer the notebook's buffer
---@field target {name?: string, out?: integer} what it shows
---@field title string
---@field buf integer
---@field win integer
---@field col integer 0-based column of the table the cursor is in
---@field left integer first column on screen
---@field spots {col: integer, from: integer, to: integer}[] screen columns of the table's columns
---@field widths table<integer, integer>
---@field block? table the answer of `table` in explore.py
---@field sort? {col: integer, descending: boolean}
---@field filter? {col: integer, text: string}
---@field index? (integer|":")[] which part of an array with more than two dimensions
---@field wanted {sort?: table, filter?: table, index?: table} what the kernel was asked for last
---@field stats table<integer, string>
---@field note? string says what is going on, in place of the stats
---@field asked integer number of the last question for a block
---@field waiting? boolean for a block
---@field going? integer the row to go to when it comes

local open ---@type uraynus.Table? there is one at a time

--- Ask the kernel of a notebook something (`explore` in docs/PROTOCOL.md).
---@param done fun(answer: any, err?: string)
---@param cell? string only if the running kernel ran this cell
function M.ask(nb, what, args, done, cell)
  local st = require("uraynus.notebook").bufs[nb]
  if not st or st.detached then
    return done(nil, "The kernel isn't running.")
  end
  rpc.request("explore", { nb = st.nb, what = what, args = args or {}, cell = cell }, function(err, answer)
    vim.schedule(function()
      done(answer, err)
    end)
  end)
end

local function width_of(text)
  return api.nvim_strwidth(text)
end

--- `text` cut or padded to `width` screen columns.
local function fit(text, width, right)
  local w = width_of(text)
  if w > width then
    text = vim.fn.strcharpart(text, 0, width)
    while width_of(text) > width - 1 do
      text = vim.fn.strcharpart(text, 0, vim.fn.strchars(text) - 1)
    end
    text = text .. "…"
    w = width_of(text)
  end
  local blanks = (" "):rep(width - w)
  return right and blanks .. text or text .. blanks
end
M.fit = fit

local function thousands(n)
  local s = tostring(n)
  repeat
    local k
    s, k = s:gsub("^(%d+)(%d%d%d)", "%1,%2")
  until k == 0
  return s
end
M.thousands = thousands

-- ───────────────────────────── drawing ─────────────────────────────

local function column(t, c)
  return t.block.columns[c - t.block.left + 1]
end

local function head(t, c)
  local sorted = t.sort and t.sort.col == c
  return column(t, c).name .. (sorted and (t.sort.descending and " ↓" or " ↑") or "")
end

--- Columns only get wider while one looks around, so that nothing jumps.
local function measure(t)
  for i, col in ipairs(t.block.columns) do
    local c = t.block.left + i - 1
    local w = math.max(t.widths[c] or 3, width_of(head(t, c)))
    for _, cell in ipairs(col.cells) do
      w = math.max(w, width_of(cell))
    end
    t.widths[c] = math.min(w, WIDEST)
  end
  t.label_width = t.label_width or 1
  for _, label in ipairs(t.block.labels) do
    t.label_width = math.min(math.max(t.label_width, width_of(label)), 24)
  end
end

--- Which columns are on screen, and where. The last one may be cut.
local function place(t)
  local width = api.nvim_win_get_width(t.win)
  local at = 1 + t.label_width + GAP
  t.spots = {}
  for c = t.left, t.block.left + #t.block.columns - 1 do
    if at >= width then
      break
    end
    t.spots[#t.spots + 1] = { col = c, from = at, to = math.min(at + t.widths[c], width) }
    at = at + t.widths[c] + GAP
  end
end

local function spot_of(t, c)
  return t.spots[c - t.left + 1]
end

--- The names above the columns, in the window bar: they stay when one scrolls.
local function draw_header(t)
  local bar = { "%#UraynusTableHead#", (" "):rep(1 + t.label_width) }
  for _, spot in ipairs(t.spots) do
    local text = fit(head(t, spot.col), spot.to - spot.from, column(t, spot.col).right):gsub("%%", "%%%%")
    local hl = spot.col == t.col and "UraynusTableHeadCurrent" or "UraynusTableHead"
    bar[#bar + 1] = ("%%#UraynusTableHead#%s%%#%s#%s"):format((" "):rep(GAP), hl, text)
  end
  vim.wo[t.win][0].winbar = table.concat(bar) .. "%#UraynusTableHead#"
end

--- The cell under the cursor as one would write it in Python: `0, 3, 17`.
local function place_in_array(t)
  local b = t.block
  local at = { b.labels[api.nvim_win_get_cursor(t.win)[1]], tostring(t.col) }
  if #b.shape < 2 then
    return at[1]
  end
  local parts = {}
  for i = 1, #b.shape do
    local index = b.index and b.index[i] or ":"
    parts[i] = index == ":" and table.remove(at, 1) or tostring(index)
  end
  return table.concat(parts, ", ")
end

--- The top and bottom of the frame: what one looks at, and about the column and the row.
local function draw_frame(t)
  local b = t.block
  local width = api.nvim_win_get_width(t.win)
  local function edge(left, right)
    -- the right part goes first when there is little room
    local used = 0
    for _, chunk in ipairs(left) do
      used = used + width_of(chunk[1])
    end
    local room = width - used - width_of(right)
    if room > 0 then
      left[#left + 1] = { ("─"):rep(room), "UraynusCellBorder" }
      left[#left + 1] = { right, "UraynusFaint" }
    end
    return left
  end
  local title = { { " " .. t.title .. " ", "UraynusTableHeadName" } }
  local footer = {}
  local about = {}
  if b then
    if b.index then
      about[1] = ("[%s]"):format(table.concat(vim.tbl_map(tostring, b.index), ", "))
    end
    about[#about + 1] = b.type
    about[#about + 1] = table.concat(vim.tbl_map(thousands, b.shape), " × ")
    if t.filter then
      about[#about + 1] = ("%s rows: %s"):format(thousands(b.rows), b.filtered)
    end
    local col = column(t, t.col)
    if col then
      local name = b.array and b.rows > 0 and ("[%s]"):format(place_in_array(t)) or col.name
      footer[1] = { " " .. name .. " ", "UraynusTableHeadName" }
      footer[2] = { " " .. col.dtype .. "  " .. (t.note or t.stats[t.col] or "") .. " ", "UraynusQuiet" }
    end
    local row = b.rows > 0 and thousands(b.first + api.nvim_win_get_cursor(t.win)[1]) or "0"
    footer = edge(footer, (" row %s of %s · column %d of %d "):format(row, thousands(b.rows), b.cols > 0 and t.col + 1 or 0, b.cols))
  else
    footer = edge({ { " " .. (t.note or "") .. " ", "UraynusQuiet" } }, "")
  end
  title[2] = { table.concat(about, " · ") .. " ", "UraynusQuiet" }
  api.nvim_win_set_config(t.win, {
    title = edge(title, " s sort  f filter  y copy  g? keys  q close "),
    footer = footer,
  })
end

local function draw_cursor(t)
  api.nvim_buf_clear_namespace(t.buf, ns, 0, -1)
  local spot = spot_of(t, t.col)
  if t.block.rows > 0 and spot then
    local row = api.nvim_win_get_cursor(t.win)[1]
    local line = api.nvim_buf_get_lines(t.buf, row - 1, row, false)[1]
    local from = vim.fn.virtcol2col(t.win, row, spot.from + 1) - 1
    local to = spot.to > spot.from and vim.fn.virtcol2col(t.win, row, spot.to) or from
    to = to + vim.str_utf_end(line, math.max(to, 1))
    api.nvim_buf_set_extmark(t.buf, ns, row - 1, math.max(from, 0), { end_col = math.min(to, #line), hl_group = "UraynusTableCell" })
  end
end

local text_ns = api.nvim_create_namespace("uraynus.viewer.text")

--- Put the block in the buffer.
local function draw_rows(t)
  local b = t.block
  local lines, marks = {}, {}
  for r = 1, #b.labels do
    lines[r] = " " .. fit(b.labels[r], t.label_width)
    marks[r] = { { 0, #lines[r], "UraynusFaint" } }
  end
  for _, spot in ipairs(t.spots) do
    local col = column(t, spot.col)
    local null = {}
    for _, r in ipairs(col.nulls) do
      null[r + 1] = true
    end
    for r, cell in ipairs(col.cells) do
      local from = #lines[r] + GAP
      lines[r] = lines[r] .. (" "):rep(GAP) .. fit(cell, spot.to - spot.from, col.right)
      if null[r] then
        table.insert(marks[r], { from, #lines[r], "UraynusFaint" })
      end
    end
  end
  if #lines == 0 then
    lines[1] = t.filter and " No rows match." or " No rows."
  end
  vim.bo[t.buf].modifiable = true
  api.nvim_buf_set_lines(t.buf, 0, -1, false, lines)
  vim.bo[t.buf].modifiable = false
  for r, list in ipairs(marks) do
    for _, m in ipairs(list) do
      api.nvim_buf_set_extmark(t.buf, text_ns, r - 1, m[1], { end_col = m[2], hl_group = m[3] })
    end
  end
end

--- Put the cursor in the column `t.col`, on its last digit or first letter.
local function put_cursor(t, row)
  local spot = spot_of(t, t.col)
  row = math.min(math.max(row or api.nvim_win_get_cursor(t.win)[1], 1), api.nvim_buf_line_count(t.buf))
  local at = spot and (column(t, t.col).right and spot.to or spot.from + 1) or 1
  api.nvim_win_set_cursor(t.win, { row, math.max(vim.fn.virtcol2col(t.win, row, at) - 1, 0) })
end

--- About the column under the cursor, once it stays there for a moment.
local function ask_stats(t)
  local c = t.col
  if t.stats[c] or t.waiting then
    return
  end
  t.timer:start(120, 0, vim.schedule_wrap(function()
    if open ~= t or t.col ~= c or t.waiting then
      return
    end
    local asked = t.asked
    M.ask(t.nb, "table_stats", { col = c }, function(answer, err)
      if open == t and t.asked == asked then
        local words = {}
        for _, pair in ipairs(answer or {}) do
          words[#words + 1] = pair[1] .. " " .. pair[2]
        end
        t.stats[c] = not err and table.concat(words, " · ") or nil
        draw_frame(t)
      end
    end)
  end))
end

-- ───────────────────────────── loading ─────────────────────────────

--- The table is shown from column `t.left`; is `t.col` wholly on screen?
local function show_column(t)
  if t.col < t.left then
    t.left = t.col
  end
  place(t)
  local spot = spot_of(t, t.col)
  while t.left < t.col and (not spot or spot.to - spot.from < t.widths[t.col]) do
    t.left = t.left + 1
    place(t)
    spot = spot_of(t, t.col)
  end
end

local function draw(t, row)
  show_column(t)
  draw_header(t)
  draw_rows(t)
  put_cursor(t, row)
  draw_cursor(t)
  draw_frame(t)
end

---@class uraynus.Want
---@field row? integer 0-based row to go to; default: stay
---@field reload? boolean look at the variable again
---@field quiet? boolean nobody pressed a key for it: don't interrupt with an error

--- Load the block around a row and the columns on screen, with the order, filter and slice
--- in `with`, which are only kept if the kernel can do them.
---@param want? uraynus.Want
---@param with? {sort?: table|false, filter?: table|false, index?: table|false}
local function load(t, want, with)
  want = want or {}
  for key, value in pairs(with or {}) do
    t.wanted[key] = value or nil
  end
  local wanted = vim.deepcopy(t.wanted)
  t.going = want.row or t.waiting and t.going or nil -- an answer still to come may be left out
  local b = t.block
  local height = api.nvim_win_get_height(t.win)
  local row = t.going or b and b.first + api.nvim_win_get_cursor(t.win)[1] - 1 or 0
  local first, last = math.max(0, row - 4 * height), row + 4 * height
  local columns = math.ceil(api.nvim_win_get_width(t.win) / (3 + GAP))
  local left = math.max(0, math.min(t.left, t.col) - columns)
  local right = math.max(t.left, t.col) + 2 * columns
  t.asked = t.asked + 1
  t.waiting = true
  local asked = t.asked
  vim.defer_fn(function()
    if open == t and t.waiting and t.asked == asked then
      t.note = "working …"
      draw_frame(t)
    end
  end, 250)
  M.ask(t.nb, "table", {
    target = t.target,
    rows = { first, last },
    cols = { left, right },
    small = SMALL,
    reload = want.reload,
    sort = wanted.sort,
    filter = wanted.filter,
    index = wanted.index,
  }, function(answer, err)
    if open ~= t or t.asked ~= asked then
      return
    end
    t.waiting, t.note = false, nil
    if err then
      if want.quiet then
        t.note = err
      else
        ui.notify(err, "WARN")
      end
      t.wanted = { sort = t.sort, filter = t.filter, index = t.index }
      return draw_frame(t)
    end
    local before = t.block
    if want.reload or not before or before.cols ~= answer.cols then
      t.widths, t.label_width = {}, nil
    end
    if want.reload or not vim.deep_equal(wanted.filter, t.filter) or not vim.deep_equal(answer.index, t.index) then
      t.stats = {}
    end
    t.sort, t.filter, t.index, t.block = wanted.sort, wanted.filter, answer.index, answer
    t.wanted.index = answer.index
    t.col = math.max(0, math.min(t.col, answer.cols - 1))
    t.left = math.min(t.left, t.col)
    measure(t)
    -- the window keeps its place on the rows, wherever the cursor has gone meanwhile
    local top = before and before.first + vim.fn.line("w0", t.win) - 1 or 0
    local at = t.going or before and before.first + api.nvim_win_get_cursor(t.win)[1] - 1 or 0
    draw(t, at - answer.first + 1)
    if not t.going then
      api.nvim_win_call(t.win, function()
        vim.fn.winrestview({ topline = math.max(1, top - answer.first + 1) })
      end)
    end
    ask_stats(t)
  end)
end

--- Load more when the end of the block comes near.
local function follow(t)
  local b = t.block
  if not b or t.waiting then
    return
  end
  local margin = 2 * api.nvim_win_get_height(t.win)
  local top, bottom = vim.fn.line("w0", t.win), vim.fn.line("w$", t.win)
  if (b.first > 0 and top <= margin) or (b.first + #b.labels < b.rows and bottom > #b.labels - margin) then
    load(t, { quiet = true })
  end
end

local function go_to_column(t, c)
  local b = t.block
  if not b or b.cols == 0 then
    return
  end
  t.col = math.max(0, math.min(c, b.cols - 1))
  local loaded = t.col >= b.left and t.col < b.left + #b.columns
  if loaded then
    local left = t.left
    show_column(t)
    if t.left ~= left then
      draw_rows(t)
    end
    put_cursor(t)
    draw_cursor(t)
    draw_header(t)
    draw_frame(t)
    ask_stats(t)
  end
  -- have the columns next to these ready
  local last = t.spots[#t.spots].col
  if not loaded or (last >= b.left + #b.columns - 1 and last < b.cols - 1) or (t.left <= b.left and b.left > 0) then
    if not loaded then
      t.left = math.min(t.left, t.col)
    end
    load(t)
  end
end

local function go_to_row(t, row)
  local b = t.block
  if not b or b.rows == 0 then
    return
  end
  row = math.max(0, math.min(row, b.rows - 1))
  if row >= b.first and row < b.first + #b.labels then
    vim.cmd("normal! m'")
    put_cursor(t, row - b.first + 1)
  else
    load(t, { row = row })
  end
end

--- The cursor was moved by a motion, a search or the mouse: which column is that?
local function cursor_moved(t)
  if not t.block or t.block.rows == 0 or #t.spots == 0 then
    return
  end
  t.note = t.waiting and t.note or nil
  local at = vim.fn.virtcol(".")
  local spot = t.spots[1]
  for _, s in ipairs(t.spots) do
    spot = s.from < at and s or spot
  end
  if spot.col ~= t.col then
    go_to_column(t, spot.col)
  else
    draw_cursor(t)
    draw_frame(t)
  end
  follow(t)
end

-- ───────────────────────────── keys ─────────────────────────────

local function here(t)
  return t.block.first + api.nvim_win_get_cursor(t.win)[1] - 1
end

--- Largest or last first, then the other way round, then as it was.
local function sort(t)
  local now = t.wanted.sort and t.wanted.sort.col == t.col and t.wanted.sort
  local next_ = { col = t.col, descending = false }
  if now then
    next_ = not now.descending and { col = t.col, descending = true } or false
  end
  t.widths[t.col] = nil
  load(t, { row = 0 }, { sort = next_ })
end

local function filter(t)
  local name = column(t, t.col).name
  vim.ui.input({
    prompt = ("Rows where %s contains, or a condition like > 5: "):format(name),
    default = t.filter and t.filter.text or "",
  }, function(text)
    if not text or open ~= t then
      return
    end
    text = vim.trim(text)
    load(t, { row = 0 }, { filter = text ~= "" and { col = t.col, text = text } or false })
  end)
end

--- The next or previous part of an array with more than two dimensions, like an odometer.
local function turn(t, by)
  local index = vim.deepcopy(t.wanted.index)
  if not index then
    return
  end
  local place_, total = {}, 1
  for i = #index, 1, -1 do
    if index[i] ~= ":" then
      place_[#place_ + 1] = { i, total }
      total = total * t.block.shape[i]
    end
  end
  local n = by
  for _, p in ipairs(place_) do
    n = n + index[p[1]] % t.block.shape[p[1]] * p[2]
  end
  n = math.max(0, math.min(n, total - 1))
  for _, p in ipairs(place_) do
    index[p[1]] = math.floor(n / p[2]) % t.block.shape[p[1]]
  end
  load(t, nil, { index = index })
end

local function choose_index(t)
  if not t.index then
    return
  end
  vim.ui.input({
    prompt = "Slice, with : for the two dimensions to show: ",
    default = table.concat(vim.tbl_map(tostring, t.index), ", "),
  }, function(text)
    if not text or open ~= t then
      return
    end
    local index = {}
    for part in text:gmatch("[^,%s%[%]]+") do
      index[#index + 1] = tonumber(part) or ":"
    end
    t.left, t.col = 0, 0
    load(t, { row = 0 }, { index = index })
  end)
end

--- Put text where a yank would, and show what was taken.
local function copy(t, text, from, to)
  vim.fn.setreg(vim.v.register, text)
  local row = api.nvim_win_get_cursor(t.win)[1] - 1
  vim.hl.range(t.buf, ns, "IncSearch", { row, from }, { row, to }, { timeout = 150 })
end

local function copy_cell(t)
  M.ask(t.nb, "table_cell", { row = here(t), col = t.col }, function(answer, err)
    if open ~= t then
      return
    elseif err then
      return ui.notify(err, "WARN")
    end
    local mark = api.nvim_buf_get_extmarks(t.buf, ns, 0, -1, { details = true })[1]
    copy(t, answer.copy, mark and mark[3] or 0, mark and mark[4].end_col or -1)
  end)
end

local function copy_row(t)
  M.ask(t.nb, "table_row", { row = here(t) }, function(answer, err)
    if open ~= t then
      return
    elseif err then
      return ui.notify(err, "WARN")
    end
    copy(t, answer, 0, -1)
  end)
end

local function show_cell(t)
  local name = column(t, t.col).name
  M.ask(t.nb, "table_cell", { row = here(t), col = t.col }, function(answer, err)
    if err then
      return ui.notify(err, "WARN")
    end
    ui.show_text(name, answer.text)
  end)
end

local HELP = [[
h l  0 $      previous / next, first / last column
j k  C-d C-u  up and down, as everywhere
gg G  42G     first, last, 42nd row
/             search in the rows that are loaded

s             sort by this column: up, down, as it was
f             show some rows only:
                paris             this column contains it
                > 5               a condition on this column
                age > 30 and ok   a condition on any (pandas query, SQL for polars,
                                  value > 0.5 for arrays)
                (nothing)         all rows again
[ ]           previous / next slice of an array with more dimensions
i             choose the slice, or the two dimensions to show

<CR>          the whole value of this cell
y             copy it, as it is and not as shown
Y             copy the row, with tabs between the values
R             look at the variable again
q             close]]

local function set_keys(t)
  local function map(lhs, fn, always)
    vim.keymap.set("n", lhs, function()
      if t.block and (always or t.block.rows > 0 and t.block.cols > 0) or lhs == "q" then
        fn(vim.v.count1)
      end
    end, { buffer = t.buf, nowait = true })
  end
  for _, lhs in ipairs({ "h", "<Left>", "b" }) do
    map(lhs, function(n) go_to_column(t, t.col - n) end)
  end
  for _, lhs in ipairs({ "l", "<Right>", "w" }) do
    map(lhs, function(n) go_to_column(t, t.col + n) end)
  end
  map("$", function() go_to_column(t, t.block.cols - 1) end)
  map("0", function() go_to_column(t, 0) end)
  map("^", function() go_to_column(t, 0) end)
  map("gg", function() go_to_row(t, vim.v.count1 - 1) end)
  map("G", function() go_to_row(t, vim.v.count > 0 and vim.v.count - 1 or t.block.rows - 1) end)
  map("s", function() sort(t) end)
  map("f", function() filter(t) end, true)
  map("[", function(n) turn(t, -n) end, true)
  map("]", function(n) turn(t, n) end, true)
  map("i", function() choose_index(t) end, true)
  map("<CR>", function() show_cell(t) end)
  map("y", function() copy_cell(t) end)
  map("Y", function() copy_row(t) end)
  map("R", function() load(t, { reload = true }) end, true)
  map("g?", function() ui.show_text("Keys", HELP) end, true)
  map("q", function() api.nvim_win_close(t.win, true) end)
end

-- ───────────────────────────── opening ─────────────────────────────

--- The whole screen but for the tab line, status line and command line.
local function size()
  local tabline = vim.o.showtabline == 2 or vim.o.showtabline == 1 and vim.fn.tabpagenr("$") > 1
  local above, below = tabline and 1 or 0, vim.o.cmdheight + (vim.o.laststatus > 0 and 1 or 0)
  return {
    relative = "editor",
    row = above,
    col = 0,
    width = vim.o.columns - 2,
    height = math.max(vim.o.lines - above - below - 2, 3),
  }
end

local function show(nb, target, title)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modifiable = false
  local t = {
    nb = nb, target = target, title = title, buf = buf,
    col = 0, left = 0, spots = {}, widths = {}, stats = {}, wanted = {}, asked = 0,
    timer = assert(vim.uv.new_timer()),
  }
  t.win = api.nvim_open_win(buf, true, vim.tbl_extend("error", size(), { border = "rounded", style = "minimal", title = "" }))
  open = t
  vim.bo[buf].filetype = "uraynus-table"
  for name, value in pairs({
    wrap = false, cursorline = true, scrolloff = 2, sidescrolloff = 0, list = false, winbar = " ",
    winhighlight = "NormalFloat:Normal,CursorLine:UraynusTableRow,WinBar:UraynusTableHead,WinBarNC:UraynusTableHead,FloatBorder:UraynusCellBorder",
  }) do
    vim.wo[t.win][0][name] = value
  end
  set_keys(t)

  local group = api.nvim_create_augroup("uraynus.viewer", {})
  local function on(events, opts, fn)
    api.nvim_create_autocmd(events, vim.tbl_extend("error", opts, { group = group, callback = fn }))
  end
  on("CursorMoved", { buffer = buf }, function() cursor_moved(t) end)
  on("WinScrolled", { pattern = tostring(t.win) }, function() follow(t) end)
  on("VimResized", {}, function()
    api.nvim_win_set_config(t.win, size())
    if t.block then
      draw(t)
      follow(t)
    end
  end)
  on("BufWipeout", { buffer = buf }, function()
    t.timer:close()
    open = nil
    if t.waiting then
      M.ask(nb, "stop", nil, function() end)
    end
    M.ask(nb, "close", nil, function() end)
    api.nvim_del_augroup_by_id(group)
  end)
  draw_frame(t)
  load(t)
end

--- Show a variable, or the result of a cell, as a table.
---@param nb integer the notebook's buffer
---@param target {name?: string, out?: integer} an expression, or the number of an output
---@param title? string
function M.open(nb, target, title)
  if open then
    api.nvim_win_close(open.win, true)
  end
  -- is it one? A window that opens only to say no is annoying
  M.ask(nb, "table", { target = target, rows = { 0, 0 }, cols = { 0, 0 } }, function(_, err)
    if err then
      ui.notify(err, "WARN")
    elseif not open then
      show(nb, target, title or target.name)
    end
  end)
end

--- What a cell shows that can be opened as a table. Quick, and nothing while the kernel is busy.
---@param c uraynus.Cell
---@return {title: string, target: table}[]
function M.tables_of(nb, c)
  local st = require("uraynus.notebook").bufs[nb]
  local cs = st.cells[c.id]
  if st.detached or st.kernel.state ~= "idle" or not (cs and cs.count) then
    return {}
  end
  local params = { nb = st.nb, what = "tables_of", cell = c.id, args = { count = cs.count, code = cs.ran or c.text } }
  return rpc.request_sync("explore", params, 1000) or {}
end

--- The variable at a column of a line, with what it is part of: on `wte` of
--- `model.wte.weight` that is `model.wte`, and on `head` of `df.head()` it is `df`.
local function name_at(line, col)
  for from, path in line:gmatch("()([%a_][%w_.]*)") do
    if from <= col and col < from + #path then
      local to = line:find("[^%w_]", col) or #line + 1
      local name = line:sub(from, to - 1)
      return line:sub(to, to) == "(" and name:match("^(.*)%.") or name
    end
  end
end

--- `:Uraynus table [expression]`: default the name under the cursor.
---@param name? string
function M.command(name)
  local nb = require("uraynus.notebook").current()
  if not nb then
    return
  end
  name = name or name_at(api.nvim_get_current_line(), api.nvim_win_get_cursor(0)[2] + 1)
  if not name then
    return ui.notify("Put the cursor on a variable, or name one: :Uraynus table df")
  end
  M.open(nb, { name = name })
end

return M
