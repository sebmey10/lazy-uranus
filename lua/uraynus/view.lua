-- One view per window that shows a notebook: everything drawn around the text.
--
-- * What belongs to a line (box edges, labels, markdown styling) is drawn while Neovim
--   draws that line, by a decoration provider. Nothing is stored, so typing doesn't depend
--   on the size of the notebook.
-- * What takes room between lines (the bottom edge, outputs) has to be stored: one extmark
--   per cell, replaced only when that cell changed. They live in a namespace only this
--   window shows, so windows of different widths each get their own.
local api = vim.api
local config = require("uraynus.config")
local cells = require("uraynus.cells")
local box = require("uraynus.box")
local vtext = require("uraynus.vtext")
local column = require("uraynus.column")
local images = require("uraynus.images")
local output = require("uraynus.output")
local markdown = require("uraynus.markdown")
local sixel = require("uraynus.sixel")
local ui = require("uraynus.ui")

local M = {}

---@class uraynus.View
---@field win integer
---@field buf integer
---@field slot integer number of its namespace
---@field ns integer virtual lines of this window
---@field user_column string the window's own 'statuscolumn'
---@field textoff integer width of the status column
---@field width integer columns of the text area; a box's right edge is in the last one
---@field pad string blanks as wide as the user's part of the status column
---@field row integer cursor row
---@field cell? uraynus.Cell the selected cell: the one the cursor is in
---@field open boolean the selected cell has no separator to show its bottom edge on
---@field inserting boolean typing in this window
---@field folding? boolean a fold was closed over the cursor, or opened again
---@field left? {first: integer, cursor: integer[]} where the cursor was in the closed fold it is on
---@field wrap boolean
---@field conceal boolean 'conceallevel' lets text be hidden
---@field marks table<uraynus.Cell, integer[]> extmarks of each cell
---@field drawn table<uraynus.Cell, integer> `rev` of the cell when those were made
---@field titles table<uraynus.Cell, integer> extmark that hides the text under a long title
---@field shown table<uraynus.Cell, table> the extmark with its virtual lines, as it was set
---@field placed table<uraynus.Cell, table<uraynus.MarkdownLine, uraynus.PlacedLine>> extmarks of a text cell's lines
---@field placed_tick table<uraynus.Cell, integer> 'changedtick' when they were set or looked at
---@field parts table<uraynus.Cell, string[]> what each virtual line of a cell is
---@field room table<uraynus.Cell, integer> virtual lines a running cell had before
---@field folded table<uraynus.Cell, "all"|"end"> cells that are, or end, in a closed fold
---@field fold_end table<uraynus.Cell, integer> how far that fold reaches, from the cell's last line
---@field visual boolean text is being selected
---@field pictures table<uraynus.Cell, table<any, uraynus.Picture>> the pictures in its virtual lines
---@field spots table<uraynus.Cell, string> where in those lines they are
---@field below table<uraynus.Cell, integer> virtual lines of markdown under a text cell's last line
---@field selected? integer[] first and last selected row
---@field top? integer rows on screen
---@field bottom_row? integer
local View = {}
View.__index = View

---@type table<integer, uraynus.View>
M.views = {}

local ns = api.nvim_create_namespace("uraynus.view")
local PRIORITY = 65535 -- the highest: edges go over other plugins' virtual text

local function state(buf)
  return require("uraynus.notebook").bufs[buf]
end

-- ───────────────────────── where a box ends ─────────────────────────
--
-- A box is made of the cell's own lines: its top edge is drawn on the `# %%` line, its
-- bottom edge on the blank line in front of the next cell. So the cursor is in or on a box
-- wherever it goes, and moving it never moves anything on the screen. While something is
-- typed on that blank line, or where there is none, the bottom edge is a virtual line.

---@return uraynus.CellState
function View:state_of(c)
  return c.id and state(self.buf).cells[c.id] or {}
end

--- The blank line that separates a cell from the next one: it shows the bottom edge.
---@return integer? row
function View:separator(c)
  local typing = self.inserting and self.row == c.last
  if c.last > c.anchor and not typing and c.last + 1 < api.nvim_buf_line_count(self.buf) then
    return c.last
  end
end

--- Last row inside a cell's box.
function View:bottom(c)
  return self:separator(c) and c.last - 1 or c.last
end

--- How many virtual lines of its own a text cell has below its last line (a heading's rule,
--- a picture): they come before those in `parts`.
function View:rules_below(c)
  return self.below[c] or 0
end

-- ─────────────────────── drawn with the line ───────────────────────

local function put(buf, row, col, opts)
  opts.ephemeral = true
  opts.priority = opts.priority or PRIORITY
  api.nvim_buf_set_extmark(buf, ns, row, col, opts)
end

local function text_at(buf, row)
  return api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

function View:draw_top(c)
  local corner = box.border(self, c).tr
  local actions = box.actions(self, c)
  if self.inserting and c.row == self.row then -- the line stays readable while one types
    local used = vim.fn.strdisplaywidth(text_at(self.buf, c.row)) + 1
    local edge = box.edge(self, c, {}, used, actions, corner)
    return put(self.buf, c.row, 0, { virt_text = edge, virt_text_pos = "eol" })
  end
  local label = vtext.cut(box.label(self, c), self.width - 3)
  if #label > 0 then
    label[#label + 1] = { " " }
  end
  self:draw_over(c.row, box.edge(self, c, label, vtext.width(label), actions, corner))
end

--- Draw over a whole line. What it hides is hidden with its colours (a search match), but
--- one can see that the line is selected or that the cursor is there.
function View:draw_over(row, chunks)
  local c = cells.drawn_at(state(self.buf), row)
  local bare = c.kind ~= "code" and self.folded[c] ~= "all" -- a box or a fold shows the cursor well enough
  local selected = self.visual and self.selected
  selected = selected and selected[1] <= row and row <= selected[2]
  local combine = selected or bare and row == self.row
  if bare and not selected then -- the cursor belongs at the left, not in text one can't see
    put(self.buf, row, 0, { end_col = #text_at(self.buf, row), conceal = "" })
  end
  put(self.buf, row, 0, { virt_text = chunks, virt_text_win_col = 0, hl_mode = combine and "combine" or "replace" })
end

--- The right edge, on every screen row of a line that has room for it: a wrapped line of
--- code goes through the edge instead of losing a character to it.
function View:draw_right(c, row)
  local b, border = box.border(self, c)
  local lnum, width = row + 1, self.width
  --- `used`: columns of text on that screen row. With room for it there is some air between
  --- the edge and a diagnostic that is cut off there.
  local function edge(col, used)
    put(self.buf, row, col, { virt_text = { { b.v, border } }, virt_text_win_col = width - 1 })
    if used < width - 1 then
      put(self.buf, row, col, { virt_text = { { " " } }, virt_text_win_col = width - 2, hl_mode = "combine" })
    end
  end
  local size = vim.fn.virtcol({ lnum, "$" }, false, self.win) - 1
  if not self.wrap or size < width then
    return edge(0, size)
  end
  local text = text_at(self.buf, row)
  --- Is there text in this column, the last one of a row? A line that is broken at a word
  --- leaves some free at the end of the row; to Neovim they belong to the character before them.
  --- So does a wide character that has no room there and goes to the next row.
  local function taken(virtcol)
    local col = vim.fn.virtcol2col(self.win, lnum, virtcol)
    local char = vim.fn.strcharpart(text:sub(col), 0, 1)
    local first, last = unpack(vim.fn.virtcol({ lnum, col }, true, self.win))
    local fits = last <= virtcol -- a wide character that doesn't goes to the next row
    return not char:find("^%s") and fits and first + vim.fn.strdisplaywidth(char) > virtcol
  end
  for from = 1, size, width do
    local to = from + width - 1
    if to > size or not taken(to) then
      -- held by a character inside the row: the first one, when it is wide and did not fit
      -- at the end of the row before, counts as part of that row
      local col = to > size and #text or vim.fn.virtcol2col(self.win, lnum, from + 2) - 1
      edge(col, math.min(size - from + 1, width))
    end
  end
end

--- Point at the line that failed. The message is in the output below; with that hidden, here.
function View:draw_error(c, row)
  local cs = self:state_of(c)
  local err = cs.state == "error" and cs.rendered and cs.rendered.error
  if not err or err.count ~= cs.count or cells.row_of(c, err.line, err.code) ~= row or cells.is_stale(c, cs) then
    return
  end
  local room = self.width - vim.fn.strdisplaywidth(text_at(self.buf, row)) - 3
  if room > 0 then
    local text = "  ←" .. (cs.folded and " " .. err.message or "")
    put(self.buf, row, 0, {
      virt_text = vtext.cut({ { text, "UraynusPromptError" } }, room),
      virt_text_pos = "eol",
      hl_mode = "combine",
      priority = 90,
    })
  end
end

--- A cell or a section folded from its `# %%` line down: say what is in there.
function View:draw_folded(c)
  local text = vtext.cut(require("uraynus.sections").summary(self.buf, c), self.width)
  text[#text + 1] = { (" "):rep(math.max(self.width - vtext.width(text), 0)), { "UraynusMarkdown" } }
  local folded_to = vim.fn.foldclosedend(c.row + 1) - 1
  if self.row >= c.row and self.row <= folded_to then
    for _, chunk in ipairs(text) do
      table.insert(chunk[2], "CursorLine")
    end
  end
  self:draw_over(c.row, text)
end

function View:draw_markdown(c, row)
  if row == c.row then
    if self.inserting and row == self.row then
      return
    end
    return self:draw_over(row, box.bare(self, box.actions(self, c)))
  end
  if row == c.first and not c.text:find("%w") then
    local hint = { { "Write text here", "UraynusPlaceholder" } }
    put(self.buf, row, 0, { virt_text = hint, virt_text_pos = "eol", hl_mode = "combine" })
  end
end

function View:draw_line(row)
  local c = cells.drawn_at(state(self.buf), row)
  if not c then
    return
  end
  local code = c.kind == "code"
  if self.folded[c] == "all" then
    if row == c.row then
      self:draw_folded(c)
    end
  elseif row == self:separator(c) then
    self:draw_over(row, code and box.bottom_edge(self, c) or box.bare(self, box.adding(self, c)))
  elseif not code then
    self:draw_markdown(c, row)
  elseif row == c.row then
    self:draw_top(c)
  else
    self:draw_right(c, row)
    self:draw_error(c, row)
  end
end

-- ─────────────────────── lines between lines ───────────────────────

--- Is a cell, or the end of it, in a closed fold of the current window?
---@return "all"|"end"|nil what of the cell is folded
---@return integer? last row of the fold
function View:fold(c)
  local first, last = vim.fn.foldclosed(c.start + 1), vim.fn.foldclosedend(c.start + 1)
  if first > 0 and last > self:bottom(c) then
    return "all", last - 1
  end
  local lnum = (self:separator(c) or c.last) + 1
  if vim.fn.foldclosed(lnum) > 0 then
    return "end", vim.fn.foldclosedend(lnum) - 1
  end
end

--- A picture as virtual lines. While the terminal doesn't have a new picture yet, the one
--- it takes the place of stays: an animated plot must not blink.
---@param place any which of the cell's pictures it is
---@param image {path: string, width: integer, height: integer}
---@param above integer virtual lines in front of it
---@return table[] virtual lines
function View:picture(c, place, image, above)
  local picture = images.get(image, math.min(self.width - 1, config.image_max_width), self.picture_rows)
  local old = self.old_pictures and self.old_pictures[place]
  if old and old ~= picture and old.state == "there" and images.load(picture, function()
    M.touch(self.buf, c)
  end) then
    picture = old
  end
  self.pictures[c] = self.pictures[c] or {}
  self.pictures[c][place] = picture
  self.spots[c] = ("%s %s+%d"):format(self.spots[c] or "", place, above)
  return images.rows(picture)
end

--- The pictures of a line of text, below each other.
---@param line uraynus.MarkdownLine
---@param i integer number of the line
---@return table[] virtual lines
function View:text_pictures(c, line, i)
  local out = {}
  if config.images then
    for k, wanted in ipairs(line.pictures) do
      local found, note = images.find(self.buf, c, wanted)
      if found and found.lines then
        vim.list_extend(out, output.blocks(found.lines))
      elseif found then
        vim.list_extend(out, self:picture(c, i .. ":" .. k, found, #out))
      elseif note then
        local name = vim.fs.basename(wanted.source):sub(1, 40)
        out[#out + 1] = { { ("▣ %s: %s"):format(name, note), "UraynusFaint" } }
      end
    end
  end
  return out
end

--- The virtual lines after a cell, and what each of them is.
function View:lines_after(c)
  local lines, parts = {}, {}
  local function add(part, ...)
    local line = { { self.pad } }
    for _, chunks in ipairs({ ... }) do
      vim.list_extend(line, chunks)
    end
    lines[#lines + 1], parts[#parts + 1] = line, part
  end
  local separator = self:separator(c)
  if c.kind ~= "code" then
    if not separator and c == self.cell then
      add("edge", { { (" "):rep(column.WIDTH) } }, box.bare(self, box.adding(self, c)))
    end
    return lines, parts
  end
  if c.last < c.first then
    -- nothing under the `# %%` line yet: show the empty box all the same
    local b, border = box.border(self, c)
    add("body", box.side(self, c, true), { { (" "):rep(self.width - 1) }, { b.v, border } })
  end
  if not separator then
    add("edge", box.bottom_left(self, c), box.bottom_edge(self, c))
  end
  local cs = self:state_of(c)
  if output.has(cs) then
    local function picture(place, image, above)
      return self:picture(c, place, image, #lines + above)
    end
    for i, line in ipairs(output.lines(cs, self.width, self.pad, picture)) do
      lines[#lines + 1], parts[#parts + 1] = line, i == 1 and "fold" or "output"
    end
  end
  local gap = c.last + 1 < api.nvim_buf_line_count(self.buf) and 1 or 0
  -- a cell that runs again keeps the room of its last output: what is below doesn't jump up
  -- and down again
  for _ = #lines + gap + 1, not cs.folded and self.room[c] or 0 do
    add("output")
  end
  if gap > 0 then
    add("gap")
  end
  return lines, parts
end

function View:clear_marks(c)
  for _, id in ipairs(self.marks[c] or {}) do
    api.nvim_buf_del_extmark(self.buf, self.ns, id)
  end
  self.marks[c] = nil
end

--- Set the marks of a text cell's lines: of those that look different now, since this happens
--- for every move of the cursor.
function View:place_text(c)
  local before, now = self.placed[c] or {}, {}
  local placed
  local tick = api.nvim_buf_get_changedtick(self.buf)
  local edited = self.placed_tick[c] ~= tick
  self.placed_tick[c] = tick
  --- Are its marks as they were set? Text that goes away and comes back leaves them empty.
  local function is_whole(row)
    for _, m in ipairs(placed) do
      local at = api.nvim_buf_get_extmark_by_id(self.buf, self.ns, m.id, { details = true })
      if at[1] ~= row or at[2] ~= m.col or at[3].end_col ~= m.end_col then
        return false
      end
    end
    return true
  end
  local function start(line, row, look)
    placed = before[line]
    if placed and placed.look == look and #line.pictures == 0 and (not edited or is_whole(row)) then
      before[line], now[line] = nil, placed
      return placed, true
    end
    placed = { look = look, size = #line.whole }
    now[line] = placed
    return placed, false
  end
  local function set(row, col, opts)
    opts.undo_restore = false
    local id = api.nvim_buf_set_extmark(self.buf, self.ns, row, col, opts)
    local end_col = opts.end_col and math.min(opts.end_col, placed.size) or opts.end_row and 0 or nil
    placed[#placed + 1] = { id = id, col = col, end_col = end_col }
  end
  local function picture(line, i)
    return self:text_pictures(c, line, i)
  end
  local hide = config.conceal_markdown and self.conceal
  self.below[c] = markdown.place(c.markdown, c.first, self.row, self.selected, self.width - 1, hide, start, set, picture)
  self:clear_text(before)
  self.placed[c] = now
end

---@param lines? table<uraynus.MarkdownLine, uraynus.PlacedLine>
function View:clear_text(lines)
  for _, placed in pairs(lines or {}) do
    for _, m in ipairs(placed) do
      api.nvim_buf_del_extmark(self.buf, self.ns, m.id)
    end
  end
end

--- Are these the virtual lines a code cell has already, at the same place?
function View:has_lines(c, row, opts)
  local id, old = (self.marks[c] or {})[1], self.shown[c]
  local at = id and old and api.nvim_buf_get_extmark_by_id(self.buf, self.ns, id, {})[1]
  return at == row and old.virt_lines_above == opts.virt_lines_above and vim.deep_equal(old.virt_lines, opts.virt_lines)
end

--- Hide the text under a long title, or it would take several rows.
function View:hide_title(c)
  local title = c.row and not (self.inserting and self.row == c.row) and text_at(self.buf, c.row) or ""
  local id = self.titles[c]
  if #title >= self.width then
    local opts = { id = id, end_col = #title, conceal = "", undo_restore = false }
    self.titles[c] = api.nvim_buf_set_extmark(self.buf, self.ns, c.row, 0, opts)
  elseif id then
    api.nvim_buf_del_extmark(self.buf, self.ns, id)
    self.titles[c] = nil
  end
end

--- Rebuild the virtual lines of one cell.
function View:update(c)
  if self:state_of(c).state ~= "running" then
    self.room[c] = nil
  elseif not self.room[c] then
    self.room[c] = #(self.parts[c] or {})
  end
  self.old_pictures, self.pictures[c], self.spots[c] = self.pictures[c], nil, nil
  local marks = {}
  local function mark(row, col, opts)
    opts.undo_restore = false
    marks[#marks + 1] = api.nvim_buf_set_extmark(self.buf, self.ns, row, col, opts)
  end
  self:hide_title(c)
  if c.kind ~= "code" then
    self:clear_marks(c)
    if c.markdown_text ~= c.text then
      c.markdown_text = c.text
      c.markdown = markdown.parse(c.text, state(self.buf).comment, c.kind == "raw", function()
        c.markdown_text, c.markdown = nil, nil
        M.touch(self.buf, c)
      end, c.markdown)
    end
    self:place_text(c)
  elseif self.placed[c] then
    self:clear_text(self.placed[c]) -- it was a text cell
    self.placed[c] = nil
  end

  local folded, last
  if self.win == api.nvim_get_current_win() then
    folded, last = self:fold(c)
  else
    api.nvim_win_call(self.win, function()
      folded, last = self:fold(c)
    end)
  end
  self.folded[c], self.fold_end[c] = folded, last and last - c.last
  local row, above = self:separator(c) or c.last, false
  if folded and last >= row and last + 1 < api.nvim_buf_line_count(self.buf) then
    row, above = last + 1, true -- lines in a closed fold can't have virtual lines
  end
  local lines, parts = {}, {}
  if folded ~= "all" then
    lines, parts = self:lines_after(c)
  elseif above and last == c.last then -- the fold took the blank line before the next cell too
    lines, parts = { { { "" } } }, { "gap" }
  end
  local below = {
    virt_lines = lines,
    virt_lines_leftcol = true,
    virt_lines_above = above,
    -- in front of virtual lines others put at the same place, but after markdown's own
    right_gravity = c.kind ~= "code",
  }
  if c.kind == "code" and self:has_lines(c, row, below) then
    marks = self.marks[c] -- while typing: setting them again draws all of the window
  else
    if c.kind == "code" then
      self:clear_marks(c)
    end
    if #lines > 0 then
      mark(row, 0, below)
    end
  end
  self.shown[c] = below
  self.marks[c], self.parts[c], self.drawn[c] = marks, parts, c.rev
end

-- ───────────────────────────── keeping up ─────────────────────────────

local function redraw(win, from, to)
  -- Neovim draws when all changes are made; while a command is typed only when told to
  local flush = api.nvim_get_mode().mode:find("^[cr]") ~= nil
  ui.redraw({ win = win, range = { from, to }, flush = flush })
end

function View:redraw_cell(c)
  redraw(self.win, c.start, c.last + 1)
end

--- How wide the status column is going to be. Neovim itself only knows after drawing it,
--- and forgets it whenever the number of lines changes.
function View:expect_textoff(lines)
  self.digits = #tostring(lines)
  return api.nvim_eval_statusline(column.EXPR, { winid = self.win, use_statuscol_lnum = lines }).width
end

--- Room for text in the window. Returns true when it changed.
function View:measure()
  local lines = api.nvim_buf_line_count(self.buf)
  if self.digits ~= #tostring(lines) then
    self.textoff = self:expect_textoff(lines)
  end
  local width = math.max(api.nvim_win_get_width(self.win) - self.textoff, 1)
  local pad = (" "):rep(self.textoff - column.WIDTH)
  local picture_rows = math.max(math.min(config.image_max_height, api.nvim_win_get_height(self.win) - 2), 4)
  if width == self.width and pad == self.pad and picture_rows == self.picture_rows then
    return false
  end
  self.width, self.pad, self.picture_rows = width, pad, picture_rows
  return true
end

--- Rows that are selected, when this is the current window.
local function selection(win)
  if win == api.nvim_get_current_win() and vim.fn.mode():find("^[vV\22]") then
    local a, b = vim.fn.line("v") - 1, vim.fn.line(".") - 1
    return { math.min(a, b), math.max(a, b) }
  end
end

--- In a closed fold with virtual lines above it, Neovim draws the cursor too high unless it
--- is in the first line. So it waits there, and goes back when the fold is opened.
function View:enter_fold()
  if self.win ~= api.nvim_get_current_win() or api.nvim_get_mode().mode ~= "n" then
    return
  end
  local cursor = api.nvim_win_get_cursor(self.win)
  local first, left = vim.fn.foldclosed(cursor[1]), self.left
  if first > 0 and first < cursor[1] then
    local c = cells.drawn_at(state(self.buf), first - 1)
    if c and c.start == first - 1 then
      self.left = { first = first, cursor = cursor }
      api.nvim_win_set_cursor(self.win, { first, 0 })
    end
  elseif left and first < 0 then
    self.left = nil
    if left.cursor[1] <= api.nvim_buf_line_count(self.buf) then
      api.nvim_win_set_cursor(self.win, left.cursor)
    end
  end
end

--- Follow the cursor. Cells that look different now lose their `drawn`.
---@return uraynus.Cell[] changed
function View:follow()
  local row = api.nvim_win_get_cursor(self.win)[1] - 1
  local c = cells.cell_at(self.buf, row)
  local old, before_row = self.cell, self.row
  self.row, self.cell = row, c
  if self.left and self.left.first ~= row + 1 then
    self.left = nil
  end
  local open = c ~= nil and not self:separator(c)
  local changed = {}
  local before, selected = self.selected, selection(self.win)
  self.selected = selected
  if (before or selected) and not vim.deep_equal(before, selected) then
    -- replaced lines of text cells show it themselves
    local from = math.min(before and before[1] or row, selected and selected[1] or row)
    local to = math.max(before and before[2] or row, selected and selected[2] or row)
    local layout = state(self.buf).layout
    local _, i = cells.drawn_at(state(self.buf), from)
    for k = math.max(i, 1), #layout do
      if layout[k].start > to then
        break
      elseif layout[k].kind ~= "code" then
        changed[#changed + 1] = layout[k]
      end
    end
  end
  if c ~= old then
    changed[#changed + 1] = old and not old.gone and old or nil
    changed[#changed + 1] = c
    if old then
      self:state_of(old).follow = nil
    end
  elseif c and open ~= self.open then
    changed[#changed + 1] = c
  elseif c and row ~= before_row then
    -- the cursor's line shows its source: in text cells, and an edge while one types
    if c.kind ~= "code" or self.inserting and (row == c.row or before_row == c.row) then
      changed[#changed + 1] = c
    end
  end
  self.open = open
  for _, x in ipairs(changed) do
    self.drawn[x] = nil
  end
  return changed
end

--- Scroll so that lines after the selected cell can be seen: Neovim itself only keeps the
--- cursor in view, so a cell at the bottom would hide its output. The cursor stays put.
function View:reveal()
  local c = self.cell
  if not c or self.win ~= api.nvim_get_current_win() then
    return
  end
  local cs, layout = self:state_of(c), state(self.buf).layout
  local before = vim.fn.winsaveview()
  local top = before.topline .. ":" .. before.topfill
  if cs.follow == true then
    cs.follow = top
  elseif cs.follow ~= top then
    cs.follow = nil -- the user scrolled: leave the window alone
  end
  local last = self:separator(c) or c.last
  local parts = #(self.parts[c] or {})
  if not cs.follow and c ~= layout[#layout] then
    if self.row < self:bottom(c) then
      return
    end
    parts = self.open and 1 or 0 -- just the bottom edge
  end
  local line = vim.fn.winline()
  local below = api.nvim_win_text_height(self.win, { start_row = self.row, end_row = last }).all - 1 + parts
  local missing = below - (vim.fn.winheight(self.win) - line)
  local scroll = math.min(missing, line - 1 - vim.wo[self.win].scrolloff)
  if scroll > 0 then
    local cursor = api.nvim_win_get_cursor(self.win)
    vim.cmd.normal({ args = { scroll .. vim.keycode("<C-e>") }, bang = true })
    api.nvim_win_set_cursor(self.win, cursor) -- while typing at a line's end it moved
    local after = vim.fn.winsaveview()
    cs.follow = cs.follow and after.topline .. ":" .. after.topfill
  end
end

--- The cells on screen, from the one before `top`: its output may still be there.
---@param top integer first row on screen
---@return fun(): uraynus.Cell?
function View:cells_on_screen(top)
  local layout = state(self.buf).layout
  local _, i = cells.drawn_at(state(self.buf), top - 1)
  i = math.max(i, 1) - 1
  return function()
    i = i + 1
    local c = layout[i]
    return c and c.start <= self.bottom_row and c or nil
  end
end

--- Update the cells first..last that changed since they were drawn.
---@param deadline? integer stop when it's later than this
---@return boolean finished
function View:catch_up(layout, first, last, deadline)
  for i = first, last do
    local c = layout[i]
    if self.drawn[c] ~= c.rev then
      if deadline and vim.uv.hrtime() > deadline then
        return false
      end
      self:update(c)
      self:redraw_cell(c)
    end
  end
  return true
end

--- Were folds opened or closed over the end of a cell? Then its lines have another place.
--- For the current window.
---@param top integer first row on screen
---@return boolean
function View:check_folds(top)
  local changed = false
  local function check(c)
    local folded, last = self:fold(c)
    if folded ~= self.folded[c] or folded and last - c.last ~= self.fold_end[c] then
      self.drawn[c] = nil
      changed = true
    end
  end
  for c in self:cells_on_screen(top) do
    check(c)
  end
  for c, folded in pairs(self.folded) do
    if folded == "end" and not c.gone then
      check(c) -- its lines are below the fold, perhaps far below the cell
    end
  end
  return changed
end

--- Bring the window up to date with the buffer, the outputs and the cursor.
function View:sync()
  local st = state(self.buf)
  cells.settle(self.buf)
  if self.folding then
    self.folding = nil
    self:enter_fold()
  end
  if self:measure() then
    self.drawn = {}
    redraw(self.win, 0, api.nvim_buf_line_count(self.buf))
    M.refit()
  end
  self:follow()
  if self.removals ~= st.removals then
    self.removals = st.removals
    for c in pairs(self.marks) do
      if c.gone then
        self:clear_marks(c)
        self:clear_text(self.placed[c])
        self.placed[c], self.placed_tick[c] = nil, nil
        if self.titles[c] then
          api.nvim_buf_del_extmark(self.buf, self.ns, self.titles[c])
          self.titles[c] = nil
        end
        self.folded[c], self.fold_end[c] = nil, nil
        self.parts[c], self.drawn[c], self.shown[c], self.pictures[c], self.spots[c] = nil, nil, nil, nil, nil
      end
    end
  end
  if self.win ~= api.nvim_get_current_win() and self.bottom_row then
    api.nvim_win_call(self.win, function()
      self:check_folds(vim.fn.line("w0") - 1)
    end)
  end
  local grown = self.cell and self.drawn[self.cell] ~= self.cell.rev
  local line = self.win == api.nvim_get_current_win() and vim.fn.winline()
  -- the cells on screen now; the others too unless there are very many (a big notebook that
  -- was just opened or got another width): then they follow bit by bit
  local _, first = cells.drawn_at(st, vim.fn.line("w0", self.win) - 1)
  local _, bottom = cells.drawn_at(st, vim.fn.line("w$", self.win) - 1)
  self:catch_up(st.layout, math.max(first, 1), bottom)
  if not self:catch_up(st.layout, 1, #st.layout, vim.uv.hrtime() + 3e7) then
    vim.defer_fn(function()
      if state(self.buf) then
        M.sync(self.buf)
      end
    end, 5)
  end
  if not grown and line and self.cell and self.row >= self:bottom(self.cell) then
    grown = vim.fn.winline() ~= line -- an output above pushed the cell down
  end
  if grown then
    self:reveal()
  end
end

--- Columns there are for output. The engine lays tables out once for all windows, so it is
--- the narrowest one that counts.
function M.room()
  local width = math.huge
  for _, v in pairs(M.views) do
    width = math.min(width, v.width - 1)
  end
  return width < math.huge and width or vim.o.columns - 14
end

local fitted, refits = nil, 0
--- Windows got another width: have the tables laid out again once that is over.
function M.refit()
  refits = refits + 1
  local this = refits
  vim.defer_fn(function()
    if this == refits and M.room() ~= fitted then
      fitted = M.room()
      require("uraynus.rpc").configure()
    end
  end, 150)
end

--- All windows of a buffer.
---@return uraynus.View[]
local function views_of(buf)
  local out = {}
  for _, v in pairs(M.views) do
    if v.buf == buf then
      out[#out + 1] = v
    end
  end
  return out
end

function M.sync(buf)
  for _, v in ipairs(views_of(buf)) do
    if api.nvim_win_is_valid(v.win) and api.nvim_win_get_buf(v.win) == buf then
      v:sync()
    else
      M.detach(v.win)
    end
  end
end

local scheduled = {}
--- Sync soon, once for all the changes until then.
function M.schedule(buf)
  if scheduled[buf] then
    return
  end
  scheduled[buf] = true
  vim.schedule(function()
    scheduled[buf] = nil
    if state(buf) then
      M.sync(buf)
    end
  end)
end

--- A cell's output or state changed.
---@param c? uraynus.Cell
function M.touch(buf, c)
  if c then
    c.rev = c.rev + 1
    M.schedule(buf)
  end
end

--- Draw a cell's lines again, nothing between them changed.
---@param c uraynus.Cell
function M.redraw(buf, c)
  for _, v in ipairs(views_of(buf)) do
    v:redraw_cell(c)
  end
end

--- The cursor moved in a window.
function M.cursor_moved(win)
  local v = M.views[win]
  if not v then
    return
  end
  if state(v.buf).tick ~= api.nvim_buf_get_changedtick(v.buf) then
    return M.sync(v.buf)
  end
  for _, c in ipairs(v:follow()) do
    v:update(c)
    v:redraw_cell(c)
  end
  if v.cell and v.row >= v:bottom(v.cell) then
    v:reveal()
  end
end

--- Typing started or stopped: a `# %%` line and markdown show their source meanwhile.
function M.mode_changed(win, inserting)
  local v = M.views[win]
  if not v or v.inserting == inserting then
    return
  end
  v.inserting = inserting
  if state(v.buf).tick ~= api.nvim_buf_get_changedtick(v.buf) then
    return M.sync(v.buf)
  end
  v:follow() -- the cell it knew may be gone
  local c = v.cell
  if c and (c.kind ~= "code" or v.row == c.row or v.row == c.last) then
    v:update(c)
    v:redraw_cell(c)
  end
end

-- ───────────────────────────── windows ─────────────────────────────

local function set(win, name, value)
  -- local to this window *and* buffer: Neovim puts the window's own value back when
  -- another buffer is shown in it
  api.nvim_set_option_value(name, value, { scope = "local", win = win })
end

--- Start drawing the notebook in a window.
function M.attach(win)
  local buf = api.nvim_win_get_buf(win)
  local v = M.views[win]
  if v and v.buf ~= buf then
    M.detach(win)
    v = nil
  end
  if not state(buf) then
    return
  end
  local format = vim.wo[win].statuscolumn
  if format ~= column.EXPR then
    set(win, "statuscolumn", column.EXPR)
  else
    format = v and v.user_column or vim.go.statuscolumn
  end
  require("uraynus.sections").attach(win)
  if v then
    v.user_column = format
    return
  end
  require("uraynus.toolbar").attach(win)
  if config.conceal_markdown then
    set(win, "conceallevel", 2)
    set(win, "concealcursor", "nvic") -- the cursor's line decides for itself what to hide
  end
  if config.wrap then
    set(win, "wrap", true)
    set(win, "linebreak", true)
    set(win, "breakindent", true)
    set(win, "breakindentopt", "list:-1") -- under the text of a list item, see markdown.lua
  end
  local taken, slot = {}, 1
  for _, other in pairs(M.views) do
    taken[other.slot] = true
  end
  while taken[slot] do
    slot = slot + 1
  end
  v = setmetatable({
    win = win,
    buf = buf,
    slot = slot,
    ns = api.nvim_create_namespace("uraynus.view." .. slot),
    user_column = format,
    wrap = vim.wo[win].wrap,
    conceal = vim.wo[win].conceallevel > 0,
    inserting = false,
    marks = {},
    drawn = {},
    parts = {},
    room = {},
    folded = {},
    fold_end = {},
    pictures = {},
    spots = {},
    titles = {},
    shown = {},
    placed = {},
    placed_tick = {},
    below = {},
  }, View)
  if api.nvim__ns_set then -- else a notebook in two windows shows the outputs of both in each
    api.nvim__ns_set(v.ns, { wins = { win } })
  end
  M.views[win] = v
  v:sync()
end

--- With 'splitkeep' (LazyVim sets it) Neovim doesn't count virtual lines when a window gets
--- smaller, and the cursor can end up below the window.
function M.resized(win)
  if M.views[win] and api.nvim_win_is_valid(win) then
    api.nvim_win_call(win, function()
      if vim.fn.winline() > vim.fn.winheight(0) then
        vim.cmd("normal! zb")
      end
    end)
  end
end

function M.detach(win)
  local v = M.views[win]
  if not v then
    return
  end
  M.views[win] = nil
  if api.nvim_buf_is_valid(v.buf) then
    api.nvim_buf_clear_namespace(v.buf, v.ns, 0, -1)
  end
  M.refit()
end

--- Forget what is drawn (the notebook was loaded again, the colours changed).
function M.reset(buf)
  images.forget_sources(buf)
  for _, v in ipairs(views_of(buf)) do
    api.nvim_buf_clear_namespace(buf, v.ns, 0, -1)
    v.marks, v.titles, v.placed, v.drawn, v.parts, v.room, v.pictures = {}, {}, {}, {}, {}, {}, {}
    v.folded, v.fold_end = {}, {}
    v.cell, v.row = nil, nil
    v:sync()
  end
end

--- Draw all notebooks anew.
function M.reset_all()
  for buf in pairs(require("uraynus.notebook").bufs) do
    M.reset(buf)
  end
end

local function on_win(_, win, buf, top, bottom)
  local v = M.views[win]
  if not state(buf) then
    return false
  end
  if not v or v.buf ~= buf or vim.wo[win].statuscolumn ~= column.EXPR then
    -- a window no event told us about (a plugin's float, :set statuscolumn=…)
    vim.schedule(function()
      if api.nvim_win_is_valid(win) then
        M.attach(win)
      end
    end)
    return false
  end
  local wrap, conceal = vim.wo[win].wrap, vim.wo[win].conceallevel > 0
  if v.wrap ~= wrap or v.conceal ~= conceal then
    v.wrap, v.conceal = wrap, conceal
    v.drawn = {}
    M.schedule(buf)
  end
  local lnum = api.nvim_win_get_cursor(win)[1]
  if v.row ~= lnum - 1 then
    M.schedule(buf) -- it moves without an event while one searches, jumps with labels, …
  end
  v.drawing, v.top, v.bottom_row = true, top, bottom
  v.visual = vim.fn.mode():find("^[vV\22]") ~= nil
  if win == api.nvim_get_current_win() then
    local first = vim.fn.foldclosed(lnum)
    if first > 0 and first < lnum or v.left and first < 0 then
      v.folding = true
      M.schedule(buf)
    end
    if v:check_folds(top) then
      M.schedule(buf)
    end
  else
    M.schedule(buf) -- only `sync` can ask about folds of another window
  end
  return true
end

--- How the windows are filled: changes when text or pictures in one are going to move.
---@return table<integer, string> by window
local function places()
  local out = {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    if M.views[win] or api.nvim_win_get_config(win).relative == "" then
      local info, top = vim.fn.getwininfo(win)[1], vim.fn.line("w0", win) - 1
      local lines = api.nvim_buf_line_count(info.bufnr)
      local range = { start_row = math.min(top, lines - 1), max_height = info.height }
      local height = api.nvim_win_text_height(win, range)
      local above = vim.fn.screenpos(win, top + 1, 1).row -- lower when virtual lines come first
      local place = { info.winrow, info.wincol, info.width, info.height, info.textoff, info.bufnr }
      vim.list_extend(place, { lines, top, above, height.all, height.end_row })
      local v = M.views[win]
      if v and v.bottom_row then
        for c in v:cells_on_screen(top) do
          if v.pictures[c] then
            place[#place + 1] = v.spots[c]
            local bottom = math.min(v:bottom(c), lines - 1)
            if bottom >= top then
              place[#place + 1] = api.nvim_win_text_height(win, { start_row = top, end_row = bottom }).all
            end
          end
        end
      end
      out[win] = table.concat(place, " ")
    end
  end
  return out
end

--- Hand the pictures on screen to the terminal.
local function show_pictures()
  local shown, narrow, with_pictures = {}, false, {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local v = M.views[win]
    if v and v.bottom_row then
      narrow = narrow or v.width + v.textoff < vim.o.columns
      for c in v:cells_on_screen(v.top) do
        images.fetch(c)
        for _, picture in pairs(v.pictures[c] or {}) do
          shown[#shown + 1] = picture
          with_pictures[win] = true
          if picture.dropped then
            v.drawn[c] = nil
            M.schedule(v.buf)
          end
        end
      end
    end
  end
  images.show(shown)
  if images.protocol() == "sixel" then
    sixel.after(places(), narrow, with_pictures)
  end
end

--- The window was drawn: now its size and that of its status column are known for sure.
local function on_end()
  show_pictures()
  for win, v in pairs(M.views) do
    if v.drawing then
      v.drawing = nil
      local info = vim.fn.getwininfo(win)[1]
      if info and (info.textoff ~= v.textoff or math.max(info.width - info.textoff, 1) ~= v.width) then
        v.textoff = info.textoff
        M.schedule(v.buf)
      end
    end
  end
end

api.nvim_set_decoration_provider(ns, {
  on_start = function()
    if images.protocol() == "sixel" then
      sixel.before(places())
    end
  end,
  on_win = on_win,
  on_end = on_end,
  on_line = function(_, win, _, row)
    M.views[win]:draw_line(row)
  end,
})

return M
