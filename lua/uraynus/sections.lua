-- Headings: the outline, and folds. A heading's fold holds everything down to the next
-- heading of its level, a cell's fold the cell, and code folds inside as it does in a .py
-- file. They are ordinary folds: zc, zo, za, zM, zR work, and a closed section is one line
-- for dd, for moving and for running.
local api = vim.api
local cells = require("uraynus.cells")
local inline = require("uraynus.inline")
local output = require("uraynus.output")
local ui = require("uraynus.ui")

local M = {}

M.EXPR = "v:lua.require'uraynus.sections'.foldexpr(v:lnum)"

local function state(buf)
  return require("uraynus.notebook").bufs[buf]
end

--- A title without its markdown signs.
local function plain_text(title)
  local out = {}
  local line = inline.parse(title, nil, function(source)
    return source -- maths as it is written
  end)
  for _, row in ipairs(inline.chunks(line, title)) do
    for _, chunk in ipairs(row) do
      out[#out + 1] = chunk[1]
    end
  end
  return table.concat(out)
end

---@class uraynus.Heading
---@field row integer
---@field level integer
---@field text string

--- Headings of one text cell. `row` counts from the cell's first line.
---@return uraynus.Heading[], integer? first row that isn't blank
local function headings_in(c, comment)
  if c.headings_text == c.text then
    return c.headings, c.first_text
  end
  local out, first = {}, nil
  local fenced = false
  for i, line in ipairs(vim.split(c.text, "\n", { plain = true })) do
    local text = line:gsub("^" .. vim.pesc(comment) .. " ?", "")
    first = first or text:find("%S") and i - 1
    if text:find("^%s*```") or text:find("^%s*~~~") then
      fenced = not fenced
    end
    local hashes, title = text:match("^(#+)%s+(.-)%s*$")
    if not fenced and hashes and #hashes <= 6 and title ~= "" then
      out[#out + 1] = { row = i - 1, level = #hashes, text = plain_text(title) }
    end
  end
  c.headings, c.headings_text, c.first_text = out, c.text, first
  return out, first
end

--- Headings of the text cells, in order.
---@return uraynus.Heading[]
function M.headings(buf)
  local out = {}
  for _, c in ipairs(cells.layout(buf)) do
    for _, h in ipairs(c.kind == "markdown" and headings_in(c, state(buf).comment) or {}) do
      out[#out + 1] = { row = c.first + h.row, level = h.level, text = h.text }
    end
  end
  return out
end

--- Pick a heading and go there.
function M.outline()
  local buf = require("uraynus.notebook").current()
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
        vim.cmd("normal! zvzt")
      end)
    end
  end)
end

-- ───────────────────────────── folds ─────────────────────────────

---@class uraynus.Section how a cell folds
---@field depth integer how many sections the cell's first line is in, its own included
---@field heading? uraynus.Heading the cell starts with it: folding it folds the section
---@field inner {row: integer, depth: integer}[] sections that start further down in it

--- How every cell folds, worked out once per change.
---@return table<uraynus.Cell, uraynus.Section>
local function sections(st)
  local layout = st.layout
  if st.sections_tick == st.tick then
    return st.sections
  end
  local out, open, shape = {}, {}, {}
  for _, c in ipairs(layout) do
    local found, first = {}, nil
    if c.kind == "markdown" then
      found, first = headings_in(c, st.comment)
    end
    local section = { inner = {}, depth = #open }
    for _, h in ipairs(found) do
      while open[#open] and open[#open] >= h.level do
        open[#open] = nil
      end
      open[#open + 1] = h.level
      if h.row == first then
        section.heading, section.depth = h, #open
      else
        table.insert(section.inner, { row = c.first - c.start + h.row, depth = #open })
      end
    end
    out[c] = section
    shape[#shape + 1] = ("%d%s%d"):format(c.start, section.heading and "h" or ":", section.depth)
    for _, h in ipairs(section.inner) do
      shape[#shape + 1] = ("%d+%d"):format(h.row, h.depth)
    end
  end
  st.sections, st.sections_tick, st.sections_shape = out, st.tick, table.concat(shape, " ")
  return out
end

function M.foldexpr(lnum)
  local st = state(api.nvim_get_current_buf())
  if not st then
    return "0"
  end
  if st.tick ~= api.nvim_buf_get_changedtick(api.nvim_get_current_buf()) then
    -- Neovim asks in the middle of a change: this is about the layout as it was. M.sync() makes
    -- it ask again for these lines
    local asked = st.asked or { from = lnum - 1, to = lnum }
    st.asked = { from = math.min(asked.from, lnum - 1), to = math.max(asked.to, lnum) }
  end
  local c = cells.drawn_at(st, lnum - 1)
  local s = c and sections(st)[c]
  if not s then
    return "0"
  end
  local row = lnum - 1 - c.start
  for i = #s.inner, 1, -1 do
    local inner = s.inner[i]
    if row >= inner.row then
      return (row == inner.row and ">" or "") .. inner.depth
    end
  end
  if s.heading then
    return (row == 0 and ">" or "") .. s.depth
  elseif row == 0 then
    return ">" .. s.depth + 1
  end
  local start, inside = "", 0
  if c.kind == "code" then
    start, inside = tostring(vim.treesitter.foldexpr(lnum)):match("^(>?)(%d+)$")
  end
  return (start or "") .. s.depth + 1 + (tonumber(inside) or 0)
end

--- Work out the folds again after a change: those of the cells that changed, or all of them,
--- since a heading or cell that comes or goes moves everything below it.
function M.sync(buf)
  cells.layout(buf)
  local st = state(buf)
  sections(st)
  local changed = st.refold or st.asked
  if not changed then
    return
  end
  local asked = st.asked or changed
  local from, to = math.min(changed.from, asked.from), math.max(changed.to, asked.to)
  -- and the cells next to them: what Neovim asked for meanwhile may have cut their folds short
  local before, after = cells.drawn_at(st, from - 1), cells.drawn_at(st, to)
  from, to = before and before.start or 0, after and after.last + 1 or to
  local same = st.folded_shape == st.sections_shape and vim._foldupdate
  st.refold, st.asked, st.folded_shape = nil, nil, st.sections_shape
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.wo[win].foldexpr ~= M.EXPR or vim.wo[win].foldmethod ~= "expr" then
      -- the user's own folds
    elseif same then
      vim._foldupdate(win, from, to)
    else
      api.nvim_win_call(win, function()
        vim.cmd("setlocal foldmethod=expr") -- setting it again looks at every line
      end)
    end
  end
end

--- Fold a window by sections and cells, and close what Jupyter had closed. Called whenever
--- the window is entered.
function M.attach(win)
  if not require("uraynus.config").folds or vim.wo[win].diff then
    return
  end
  local function set(name, value)
    api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end
  if vim.wo[win].foldexpr ~= M.EXPR then
    set("foldexpr", M.EXPR)
    set("foldmethod", "expr")
    set("foldtext", "")
    set("foldlevel", 99) -- everything open
  end
  local buf = api.nvim_win_get_buf(win)
  local st = state(buf)
  local closed = st.folds
  st.folds = nil
  if closed then
    M.sync(buf)
    api.nvim_win_call(win, function()
      local layout = cells.layout(buf)
      for i = #layout, 1, -1 do -- a section after the cells in it
        local what = closed[layout[i].id or ""]
        if what == "section" or what == "source" then
          pcall(vim.cmd.foldclose, { range = { layout[i].start + 1 } })
        end
      end
    end)
  end
end

--- What a closed fold that starts with this cell holds, for its one line on the screen.
---@return table[] chunks
function M.summary(buf, c)
  local st = state(buf)
  local layout = st.layout -- as it was: this is asked while the screen is drawn
  local section = sections(st)[c]
  local _, first = cells.drawn_at(st, c.start)
  local last = first
  local title, count
  if section.heading then
    local function ends_in(one) -- a heading further down in a cell ends the section there
      return vim.iter(one.inner):any(function(h) return h.depth <= section.depth end)
    end
    while layout[last + 1] and not ends_in(sections(st)[layout[last]]) do
      local next_one = sections(st)[layout[last + 1]]
      if next_one.heading and next_one.depth <= section.depth then
        break
      end
      last = last + 1
    end
    title = { section.heading.text, "UraynusMdH" .. section.heading.level }
    count = last == first and "" or ("%d cell%s"):format(last - first, last - first == 1 and "" or "s")
  else
    local line = c.text:match("[^\n]*%S[^\n]*") or ""
    if c.kind ~= "code" then
      line = line:gsub("^" .. vim.pesc(st.comment) .. " ?", "")
    end
    title = { vim.trim(line), "UraynusQuiet" }
    count = ("%d line%s"):format(c.anchor - c.first + 1, c.anchor == c.first and "" or "s")
  end
  if vim.trim(title[1]) == "" then
    title[1] = "empty"
  end
  local running, failed
  for i = first, last do
    local cs = st.cells[layout[i].id or ""] or {}
    running = running or cs.state == "running" or cs.state == "queued"
    failed = failed or cs.state == "error" and not output.was_stopped(cs)
  end
  local chunks = {
    title,
    { "   " .. count, "UraynusFaint" },
    running and { "  ● running", "UraynusPromptRunning" } or failed and { "  failed", "UraynusPromptError" } or nil,
  }
  return vim.tbl_map(function(chunk)
    return { chunk[1], { "Folded", chunk[2] } } -- on the same bar as the rest of the line
  end, chunks)
end

return M
