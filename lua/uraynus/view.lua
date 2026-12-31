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
local column = require("uraynus.column")
local images = require("uraynus.images")
local output = require("uraynus.output")
local markdown = require("uraynus.markdown")
local sixel = require("uraynus.sixel")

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
---@field last integer last row of the selected cell's box
---@field inserting boolean typing in this window
---@field wrap boolean
---@field marks table<uraynus.Cell, integer[]> extmarks of each cell
---@field drawn table<uraynus.Cell, integer> `rev` of the cell when those were made
---@field parts table<uraynus.Cell, string[]> what each virtual line of a cell is
---@field folded table<uraynus.Cell, "all"|"end"> cells that are, or end, in a closed fold
---@field visual boolean text is being selected
---@field pictures table<uraynus.Cell, table<any, uraynus.Picture>> the pictures in its virtual lines
---@field below table<uraynus.Cell, integer> virtual lines of markdown under a text cell's last line
---@field selected? integer[] first and last selected row
---@field top? integer rows on screen
---@field bottom_row? integer
---@field lines_drawn integer in this redraw
---@field drew_top? boolean the first line was among them
local View = {}
View.__index = View

---@type table<integer, uraynus.View>
M.views = {}

local ns = api.nvim_create_namespace("uraynus.view")
local PRIORITY = 65535 -- the highest: edges go over other plugins' virtual text

local function state(buf)
  return require("uraynus.notebook").bufs[buf]
end

-- ───────────────────────────── the box ─────────────────────────────

local BORDERS = {
  heavy = { tl = "┏", tr = "┓", bl = "┗", br = "┛", h = "━", v = "┃", td = "┳", tu = "┻" },
  rounded = { tl = "╭", tr = "╮", bl = "╰", br = "╯", h = "─", v = "│", td = "┬", tu = "┴" },
}

---@return table characters, string highlight
function View:box(c)
  local selected = c == self.cell
  local b = BORDERS[config.border] or (selected and BORDERS.heavy or BORDERS.rounded)
  return b, selected and "UraynusCellBorderActive" or "UraynusCellBorder"
end

--- Last row inside a cell's box. The selected cell also takes in the blank lines at its
--- end down to the cursor, so the line being typed is never below its own output.
function View:bottom(c)
  return c == self.cell and self.last or c.anchor
end

---@return uraynus.CellState
function View:state_of(c)
  return c.id and state(self.buf).cells[c.id] or {}
end

local function is_busy(cs)
  return cs.state == "running" or cs.state == "queued"
end

--- The button in the left column. Every cell has one, but only the selected cell and
--- cells that are running show it.
---@return string text, string highlight
function View:button(c)
  if is_busy(self:state_of(c)) then
    return " ■ ", "UraynusStripStop"
  elseif c == self.cell then
    return " ▶ ", "UraynusStripRun"
  end
  return "   ", "UraynusStrip"
end

local function seconds(s)
  if s < 1 then
    return ("%dms"):format(math.floor(s * 1000 + 0.5))
  elseif s < 59.95 then
    return ("%.1fs"):format(s)
  elseif s < 3600 then
    return ("%dm%02ds"):format(math.floor(s / 60), math.floor(s % 60))
  end
  return ("%dh%02dm"):format(math.floor(s / 3600), math.floor(s % 3600 / 60))
end

--- The text on a box's top edge. Quiet unless something needs attention.
---@return table[] chunks
function View:label(c)
  local cs = self:state_of(c)
  local out = {}
  local function add(text, hl)
    out[#out + 1] = { (#out > 0 and "  " or "") .. text, hl }
  end
  if cs.state == "running" then
    local so_far = cs.started and math.floor(vim.uv.hrtime() / 1e9 - cs.started) or 0
    add(so_far < 1 and "● running" or "● " .. (seconds(so_far):gsub("%.0s", "s")), "UraynusPromptRunning")
  elseif cs.state == "queued" then
    add("queued", "UraynusPromptQueued")
  elseif cs.state == "aborted" then
    add("skipped, an earlier cell failed", "UraynusStale")
  else
    local failed = cs.state == "error"
    if cs.count then
      add(tostring(cs.count), failed and "UraynusPromptError" or "UraynusQuiet")
    end
    if failed then
      add(cs.elapsed and "failed after " .. seconds(cs.elapsed) or "failed", "UraynusPromptError")
    elseif cs.elapsed and cs.state == "done" then
      add(seconds(cs.elapsed), "UraynusFaint")
    end
    if cells.is_stale(c, cs) then
      add("edited since run", "UraynusStale")
    end
  end
  if c.title ~= "" then
    add(c.title, "UraynusQuiet")
  end
  return out
end

local function width_of(chunks)
  local w = 0
  for _, chunk in ipairs(chunks) do
    w = w + api.nvim_strwidth(chunk[1])
  end
  return w
end

--- Cut chunks to at most `width` columns.
local function cut(chunks, width)
  if width_of(chunks) <= width then
    return chunks
  end
  local out, room = {}, width - 1
  for _, chunk in ipairs(chunks) do
    local w = api.nvim_strwidth(chunk[1])
    if w > room then
      out[#out + 1] = { vim.fn.strcharpart(chunk[1], 0, math.max(room, 0)) .. (width > 0 and "…" or ""), chunk[2] }
      break
    end
    out[#out + 1] = chunk
    room = room - w
  end
  return out
end

local ACTIONS = {
  { name = "above", icon = "↑", text = "Run above" },
  { name = "below", icon = "↓", text = "Run below" },
  { name = "delete", icon = "×", text = "Delete" },
}
local ADD = {
  { name = "code", icon = "+", text = "Code" },
  { name = "markdown", icon = "+", text = "Text" },
}

---@param room integer columns there are
---@param between string
---@return table[] chunks, {name: string, s: integer, e: integer}[] buttons, integer width
local function buttons(list, hl, room, between, between_hl)
  for _, long in ipairs({ true, false }) do
    local chunks, spots, col = {}, {}, 0
    for i, b in ipairs(list) do
      if i > 1 then
        chunks[#chunks + 1] = { between, between_hl }
        col = col + api.nvim_strwidth(between)
      end
      local text = (" %s%s "):format(b.icon, long and " " .. b.text or "")
      chunks[#chunks + 1] = { text, hl }
      spots[i] = { name = b.name, s = col, e = col + api.nvim_strwidth(text) }
      col = spots[i].e
    end
    if col <= room then
      return chunks, spots, col
    end
  end
  return {}, {}, 0
end

--- "Run above / Run below / Delete" on the selected cell's `# %%` row, at the right.
--- Columns are relative to the text area.
---@return table[] chunks, table[] buttons, integer start
function View:actions(c)
  if c ~= self.cell or not config.cell_actions then
    return {}, {}, self.width
  end
  local b, border = self:box(c)
  local code = c.kind == "code"
  local right = self.width - (code and 2 or 0)
  local taken = code and width_of(self:label(c)) + 4 or 10
  local chunks, spots, w = buttons(ACTIONS, "UraynusCellAction", right - taken, code and b.h or " ", border)
  for _, s in ipairs(spots) do
    s.s, s.e = s.s + right - w, s.e + right - w
  end
  return chunks, spots, right - w
end

--- The "+ Code  + Text" bar under the selected cell, centred.
---@return table chunks, table[] buttons
function View:insert_bar()
  local chunks, spots, w = buttons(ADD, "UraynusInsertButton", self.width, "   ")
  local left = math.floor((self.width - w) / 2)
  for _, s in ipairs(spots) do
    s.s, s.e = s.s + left, s.e + left
  end
  table.insert(chunks, 1, { (" "):rep(left) })
  chunks[#chunks + 1] = { (" "):rep(self.width - left - w) }
  return chunks, spots
end

--- How many virtual lines of its own a text cell has below its last line (a heading's rule,
--- a picture): they come before those in `parts`.
function View:rules_below(c)
  return self.below[c] or 0
end

--- The blank buffer line after the selected cell that shows the insert bar, if there is one.
function View:bar_row(c)
  if config.insert_buttons and c == self.cell and self.last < c.last then
    return self.last + 1
  end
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
  local b, border = self:box(c)
  local line = text_at(self.buf, c.row)
  local typing = self.inserting and c.row == self.row -- then the line stays readable
  local chunks, used
  if typing then
    chunks, used = {}, vim.fn.strdisplaywidth(line) + 1
  else
    chunks = cut(self:label(c), self.width - 3)
    if #chunks > 0 then
      chunks[#chunks + 1] = { " " }
    end
    used = width_of(chunks)
  end
  local actions, _, start = self:actions(c)
  if #actions > 0 and used < start then
    chunks[#chunks + 1] = { b.h:rep(start - used), border }
    vim.list_extend(chunks, actions)
    used = self.width - 2
  end
  chunks[#chunks + 1] = { b.h:rep(self.width - 1 - used) .. b.tr, border }
  put(self.buf, c.row, 0, {
    virt_text = chunks,
    virt_text_pos = typing and "eol" or nil,
    virt_text_win_col = not typing and 0 or nil,
    hl_mode = self.visual and "combine" or "replace", -- show that it is selected
  })
  if not typing and #line > self.width then
    put(self.buf, c.row, 0, { end_col = #line, conceal = "" }) -- a long title would show on the next row
  end
end

--- The right edge, on every screen row of a line that has room for it: a wrapped line of
--- code goes through the edge instead of losing a character to it.
function View:draw_right(c, row)
  local b, border = self:box(c)
  local function edge(col, gap)
    put(self.buf, row, col, { virt_text = { { gap .. b.v, border } }, virt_text_win_col = self.width - #gap - 1 })
  end
  local lnum, width = row + 1, self.width
  local size = vim.fn.virtcol({ lnum, "$" }, false, self.win) - 1
  if size < width - 1 then
    return edge(0, " ") -- keep some air after a diagnostic that is cut off here
  elseif not self.wrap or size < width then
    return edge(0, "")
  end
  local text = text_at(self.buf, row)
  for from = 1, size, width do
    local to = from + width - 1
    if to > size or text:sub(vim.fn.virtcol2col(self.win, lnum, to)):find("^%s") then
      edge(vim.fn.virtcol2col(self.win, lnum, from) - 1, "")
    end
  end
end

--- Why the cell failed, next to the line that did.
function View:draw_error(c, row)
  local cs = self:state_of(c)
  local err = cs.state == "error" and cs.rendered and cs.rendered.error
  if not err or err.count ~= cs.count or c.first + err.line - 1 ~= row or cells.is_stale(c, cs) then
    return
  end
  local room = self.width - vim.fn.strdisplaywidth(text_at(self.buf, row)) - 7
  if room >= 12 then
    put(self.buf, row, 0, {
      virt_text = cut({ { "   ← " .. err.message, "UraynusError" } }, room + 5),
      virt_text_pos = "eol",
      priority = 90,
    })
  end
end

--- A cell folded from its `# %%` line down: say what is in there.
function View:draw_folded(c)
  local first = c.text:match("[^\n]*%S[^\n]*") or ""
  if c.kind ~= "code" then
    first = first:gsub("^" .. vim.pesc(state(self.buf).comment) .. "[%s#]*", "")
  end
  local count = ("  %d lines"):format(c.last - c.start + 1)
  local text = cut({ { "▸ " .. vim.trim(first), "UraynusQuiet" } }, self.width - #count - 1)
  text[#text + 1] = { count, "UraynusFaint" }
  text[#text + 1] = { (" "):rep(math.max(self.width - width_of(text), 0)) }
  put(self.buf, c.row, 0, { virt_text = text, virt_text_win_col = 0, hl_mode = "combine" })
end

function View:draw_markdown(c, row)
  if row == c.row then
    if self.inserting and row == self.row then
      return
    end
    local actions_, _, start = self:actions(c)
    local line = { { (" "):rep(start) } }
    put(self.buf, row, 0, { virt_text = vim.list_extend(line, actions_), virt_text_win_col = 0, hl_mode = "combine" })
    return
  end
  if row == c.first and not c.text:find("%w") then
    put(self.buf, row, 0, { virt_text = { { "Write text here", "UraynusPlaceholder" } }, virt_text_pos = "eol" })
  end
end

function View:draw_line(row)
  local c = cells.drawn_at(state(self.buf), row)
  if not c then
    return
  end
  if row == c.row and self.folded[c] == "all" then
    self:draw_folded(c)
  elseif row == self:bar_row(c) then
    put(self.buf, row, 0, { virt_text = self:insert_bar(), virt_text_win_col = 0 })
  elseif c.kind ~= "code" then
    self:draw_markdown(c, row)
  elseif row == c.row then
    self:draw_top(c)
  elseif row <= self:bottom(c) then
    self:draw_right(c, row)
    self:draw_error(c, row)
  end
end

-- ─────────────────────── lines between lines ───────────────────────

--- Is the end of a cell in a closed fold of the current window?
---@return "all"|"end"|nil what of the cell is folded
---@return integer last row of the fold
function View:fold(c)
  local lnum = self:bottom(c) + 1
  local first = vim.fn.foldclosed(lnum)
  if first > 0 then
    return first - 1 <= c.start and "all" or "end", vim.fn.foldclosedend(lnum) - 1
  end
  return nil, 0
end

--- A picture as virtual lines. While the terminal doesn't have a new picture yet, the one
--- it takes the place of stays: an animated plot must not blink.
---@param place any which of the cell's pictures it is
---@param image {path: string, width: integer, height: integer}
---@return table[] virtual lines
function View:picture(c, place, image)
  local picture = images.get(image, math.min(self.width - 1, config.image_max_width), self.picture_rows)
  local old = self.old_pictures and self.old_pictures[place]
  if old and old ~= picture and old.state == "there" and images.load(picture, function()
    M.touch(self.buf, c)
  end) then
    picture = old
  end
  self.pictures[c] = self.pictures[c] or {}
  self.pictures[c][place] = picture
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
        vim.list_extend(out, self:picture(c, i .. ":" .. k, found))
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
  local function add(part, line)
    lines[#lines + 1], parts[#parts + 1] = line, part
  end
  local bottom = self:bottom(c)
  local blank = self.pad .. (" "):rep(column.WIDTH)
  if c.kind == "code" then
    local b, border = self:box(c)
    if bottom < c.first then
      -- nothing under the `# %%` line yet: show the empty box all the same
      local button, hl = self:button(c)
      add("body", {
        { self.pad },
        { b.v, border },
        { button, hl },
        { b.v, border },
        { (" "):rep(self.width) },
        { b.v, border },
      })
    end
    add("edge", { { self.pad }, { b.bl .. b.h:rep(3) .. b.tu .. b.h:rep(self.width) .. b.br, border } })
    local cs = self:state_of(c)
    if output.has(cs) then
      local function picture(place, image)
        return self:picture(c, place, image)
      end
      for i, line in ipairs(output.lines(cs, self.width, self.pad, picture)) do
        add(i == 1 and "fold" or "output", line)
      end
    end
  end
  -- there is always a gap before the next cell, and the insert bar is in it
  if bottom == c.last then
    if c == self.cell and config.insert_buttons then
      add("bar", vim.list_extend({ { blank } }, (self:insert_bar())))
    elseif c.kind == "code" then
      add("gap", { { "" } })
    end
  end
  return lines, parts
end

function View:clear(c)
  for _, id in ipairs(self.marks[c] or {}) do
    api.nvim_buf_del_extmark(self.buf, self.ns, id)
  end
  self.marks[c], self.parts[c], self.drawn[c], self.pictures[c] = nil, nil, nil, nil
end

--- Rebuild the virtual lines of one cell.
function View:update(c)
  self.old_pictures = self.pictures[c]
  self:clear(c)
  local marks = {}
  local function mark(row, col, opts)
    opts.undo_restore = false
    marks[#marks + 1] = api.nvim_buf_set_extmark(self.buf, self.ns, row, col, opts)
  end
  if c.kind ~= "code" then
    if c.markdown_text ~= c.text then
      c.markdown_text = c.text
      c.markdown = markdown.parse(c.text, state(self.buf).comment, c.kind == "raw", function()
        c.markdown_text = nil
        M.touch(self.buf, c)
      end)
    end
    self.below[c] = markdown.place(c.markdown, c.first, self.row, self.selected, self.width - 1, mark, function(line, i)
      return self:text_pictures(c, line, i)
    end)
  end

  local folded, last
  if self.win == api.nvim_get_current_win() then
    folded, last = self:fold(c)
  else
    api.nvim_win_call(self.win, function()
      folded, last = self:fold(c)
    end)
  end
  self.folded[c] = folded
  local row, above = self:bottom(c), false
  if folded == "end" and last + 1 < api.nvim_buf_line_count(self.buf) then
    row, above = last + 1, true -- lines in a closed fold can't have virtual lines
  end
  local lines, parts = self:lines_after(c)
  if #lines > 0 then
    mark(row, 0, {
      virt_lines = lines,
      virt_lines_leftcol = true,
      virt_lines_above = above,
      -- in front of virtual lines others put at the same place, but after markdown's own
      right_gravity = c.kind ~= "code",
    })
  end
  self.marks[c], self.parts[c], self.drawn[c] = marks, parts, c.rev
end

-- ───────────────────────────── keeping up ─────────────────────────────

local function redraw(win, from, to)
  -- Neovim draws when all changes are made; while a command is typed only when told to
  local flush = api.nvim_get_mode().mode:find("^[cr]") ~= nil
  api.nvim__redraw({ win = win, range = { from, to }, flush = flush })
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

--- Follow the cursor. Cells that look different now lose their `drawn`.
---@return uraynus.Cell[] changed
function View:follow()
  local row = api.nvim_win_get_cursor(self.win)[1] - 1
  local c = cells.cell_at(self.buf, row)
  local last = c and (row > c.anchor and row <= c.last and row or c.anchor) or 0
  local old = self.cell
  local moved = row ~= self.row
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
        self.drawn[layout[k]] = nil
        changed[#changed + 1] = layout[k]
      end
    end
  end
  if c ~= old or last ~= self.last then
    changed[#changed + 1] = old and not old.gone and old or nil
    if c and c ~= old then
      changed[#changed + 1] = c
    end
  elseif moved and c and c.kind ~= "code" then
    changed[#changed + 1] = c -- the cursor's line shows its source
  end
  for _, x in ipairs(changed) do
    self.drawn[x] = nil
  end
  if old and c ~= old then
    self:state_of(old).follow = nil
  end
  self.row, self.cell, self.last = row, c, last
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
  local parts = #(self.parts[c] or {})
  if not cs.follow and c ~= layout[#layout] then
    parts = self.row == self.last and math.min(parts, 1) or 0 -- just the bottom edge
  end
  local line = vim.fn.winline()
  local below = api.nvim_win_text_height(self.win, { start_row = self.row, end_row = self.last }).all - 1 + parts
  local missing = below - (vim.fn.winheight(self.win) - line)
  local scroll = math.min(missing, line - 1 - vim.wo[self.win].scrolloff)
  if parts > 0 and scroll > 0 then
    vim.cmd.normal({ args = { scroll .. vim.keycode("<C-e>") }, bang = true })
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

--- Bring the window up to date with the buffer, the outputs and the cursor.
function View:sync()
  local st = state(self.buf)
  cells.settle(self.buf)
  if self:measure() then
    self.drawn = {}
    redraw(self.win, 0, api.nvim_buf_line_count(self.buf))
  end
  self:follow()
  if self.removals ~= st.removals then
    self.removals = st.removals
    for c in pairs(self.marks) do
      if c.gone then
        self:clear(c)
      end
    end
  end
  local grown = self.cell and self.drawn[self.cell] ~= self.cell.rev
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
  if grown then
    self:reveal()
  end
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
  if v.row == v.last then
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
  if v.cell and v.row == v.cell.row then
    redraw(win, v.row, v.row + 1)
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
    inserting = false,
    marks = {},
    drawn = {},
    parts = {},
    folded = {},
    pictures = {},
    below = {},
    lines_drawn = 0,
  }, View)
  api.nvim__ns_set(v.ns, { wins = { win } })
  M.views[win] = v
  v:sync()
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
end

--- Forget what is drawn (the notebook was loaded again, the colours changed).
function M.reset(buf)
  images.forget_sources(buf)
  for _, v in ipairs(views_of(buf)) do
    api.nvim_buf_clear_namespace(buf, v.ns, 0, -1)
    v.marks, v.drawn, v.parts, v.pictures = {}, {}, {}, {}
    v.cell, v.row, v.last = nil, nil, nil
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
  if v.wrap ~= vim.wo[win].wrap then
    v.wrap = not v.wrap
    v.drawn = {}
    M.schedule(buf)
  end
  v.drawing, v.top, v.bottom_row, v.lines_drawn, v.drew_top = true, top, bottom, 0, false
  v.visual = vim.fn.mode():find("^[vV\22]") ~= nil
  if win == api.nvim_get_current_win() then
    -- was a fold opened or closed over the end of a cell?
    local st = state(buf)
    local _, first = cells.drawn_at(st, top)
    for i = math.max(first, 1), #st.layout do
      local c = st.layout[i]
      if c.start > bottom then
        break
      end
      if v:fold(c) ~= v.folded[c] then
        v.drawn[c] = nil
        M.schedule(buf)
      end
    end
  end
  return true
end

--- How the windows are filled: changes when text or pictures in one are going to move.
---@return table<integer, string> by window
local function places()
  local out = {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    if api.nvim_win_get_config(win).relative == "" then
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
            place[#place + 1] = v.marks[c][#v.marks[c]] -- another one each time its lines are made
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
  local shown, everything, narrow = {}, false, false
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local v = M.views[win]
    if v and v.bottom_row then
      -- the first line and several others: perhaps the screen was cleared
      everything = everything or v.drawing and v.drew_top and v.lines_drawn >= math.min(5, v.bottom_row - v.top)
      narrow = narrow or v.width + v.textoff < vim.o.columns
      for c in v:cells_on_screen(v.top) do
        images.fetch(c)
        for _, picture in pairs(v.pictures[c] or {}) do
          shown[#shown + 1] = picture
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
    sixel.after(places(), everything, narrow)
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
    local v = M.views[win]
    v.lines_drawn = v.lines_drawn + 1
    v.drew_top = v.drew_top or row == v.top
    v:draw_line(row)
  end,
})

return M
