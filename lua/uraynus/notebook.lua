-- A notebook buffer: loading / saving .ipynb through the engine, tracking cells,
-- drawing Jupyter-style prompts and outputs, and all cell actions.
local config = require("uraynus.config")
local rpc = require("uraynus.rpc")
local ui = require("uraynus.ui")
local markdown = require("uraynus.markdown")

local M = {}

local api = vim.api
local ns_cells = api.nvim_create_namespace("uraynus.cells") -- one extmark per cell marker → cell id
local ns_ui = api.nvim_create_namespace("uraynus.ui") -- prompts, markdown styling
local ns_out = api.nvim_create_namespace("uraynus.out") -- output virtual lines
local ns_cur = api.nvim_create_namespace("uraynus.cursor") -- cursor line inside the box
local has_invalidate = vim.fn.has("nvim-0.10") == 1
local uv = vim.uv or vim.loop

---@class uraynus.CellState
---@field state? string queued|running|done|error|aborted|idle
---@field count? integer
---@field rendered? {lines: table, images: table, files: table, truncated: integer}
---@field started? number
---@field elapsed? number
---@field ran? string source the shown outputs belong to
---@field folded? boolean outputs hidden

---@class uraynus.Buf
---@field nb string
---@field comment string
---@field pattern string
---@field ids table<integer, string> extmark id → cell id
---@field cells table<string, uraynus.CellState>
---@field out_marks table<string, integer>
---@field images table<string, any>
---@field kernel table

---@type table<integer, uraynus.Buf>
M.bufs = {}
local by_nb = {} ---@type table<string, integer>

-- ───────────────────────────── cells ─────────────────────────────

local function marker_kind(line, st)
  if not line:match(st.pattern) then
    return nil
  end
  local tag = line:match("%%%%%s*%[(%w+)%]")
  tag = tag and tag:lower()
  if tag == "markdown" or tag == "md" then
    return "markdown"
  elseif tag == "raw" then
    return "raw"
  end
  return "code"
end

---@class uraynus.Cell
---@field row? integer 0-based marker row (nil for a preamble without marker)
---@field first integer first body row
---@field last integer last row (incl. trailing blanks)
---@field anchor integer last non-blank row: outputs attach here
---@field kind string
---@field id? string

--- Current cell layout of the buffer.
---
--- `anchor` is where the cell's box ends and its outputs hang. It is the last non-blank
--- line, except that the box also takes in:
---   * the blank line of an empty cell (so a new cell has a real line to type on), and
---   * a trailing blank line holding the cursor (after `o` at the end of a cell), so
---     the line being typed never sits below the box, its outputs and the insert bar.
---@return uraynus.Cell[]
function M.layout(buf)
  local st = M.bufs[buf]
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local crow = api.nvim_get_current_buf() == buf and (api.nvim_win_get_cursor(0)[1] - 1) or -1
  local idrow = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, ns_cells, 0, -1, { details = true })) do
    local id = st.ids[m[1]]
    if id and not (m[4] and m[4].invalid) then
      idrow[m[2]] = id -- newest mark wins
    end
  end
  local cells = {}
  local cur
  local function close(last)
    if not cur then
      return
    end
    cur.last = last
    cur.anchor = cur.row or cur.first
    for r = last, cur.first, -1 do
      if lines[r + 1] and lines[r + 1]:match("%S") then
        cur.anchor = r
        break
      end
    end
    if cur.row and cur.anchor == cur.row and cur.first <= last then
      cur.anchor = cur.first -- empty cell: its blank line is the place to type
    end
    if crow > cur.anchor and crow <= last and (cur.row or cur.first) <= crow then
      cur.anchor = crow
    end
    if cur.row or cur.anchor ~= cur.first or (lines[cur.first + 1] or ""):match("%S") then
      table.insert(cells, cur)
    end
  end
  for i, l in ipairs(lines) do
    local row = i - 1
    local kind = marker_kind(l, st)
    if kind then
      close(row - 1)
      cur = { row = row, first = row + 1, kind = kind, id = idrow[row] }
    elseif not cur then
      cur = { first = row, kind = "code" }
    end
  end
  close(#lines - 1)
  return cells
end

---@return uraynus.Cell?, integer index
function M.cell_at(buf, row, layout)
  layout = layout or M.layout(buf)
  local found, idx = nil, 0
  for i, c in ipairs(layout) do
    if (c.row or c.first) <= row then
      found, idx = c, i
    end
  end
  return found or layout[1], found and idx or 1
end

local function set_marker(buf, row, id)
  local st = M.bufs[buf]
  local opts = { right_gravity = true }
  if has_invalidate then
    opts.invalidate = true
  end
  local mid = api.nvim_buf_set_extmark(buf, ns_cells, row, 0, opts)
  st.ids[mid] = id
end

local function set_markers(buf, markers)
  local st = M.bufs[buf]
  api.nvim_buf_clear_namespace(buf, ns_cells, 0, -1)
  st.ids = {}
  for _, m in ipairs(markers or {}) do
    set_marker(buf, m.line, m.id)
  end
end

local function current_markers(buf)
  local out = {}
  for _, c in ipairs(M.layout(buf)) do
    if c.row and c.id then
      table.insert(out, { line = c.row, id = c.id })
    end
  end
  return out
end

--- Push the buffer text to the engine so it knows every cell (assigns ids to new ones).
---@return table? result, string? err
function M.sync(buf, method, path)
  local st = M.bufs[buf]
  -- text above the first marker becomes its own cell: give it a marker so it keeps an id
  local layout = M.layout(buf)
  if layout[1] and not layout[1].row then
    api.nvim_buf_set_lines(buf, 0, 0, false, { st.comment .. " %%" })
  end
  local res, err = rpc.request_sync(method or "sync", {
    nb = st.nb,
    lines = api.nvim_buf_get_lines(buf, 0, -1, false),
    markers = current_markers(buf),
    path = path,
  })
  if res and res.markers then
    set_markers(buf, res.markers)
  end
  return res, err
end

-- ─────────────────────────── rendering ───────────────────────────

local rule = string.rep("─", 400)

local function fmt_time(s)
  if not s then
    return nil
  end
  if s < 1 then
    return ("%dms"):format(math.floor(s * 1000 + 0.5))
  elseif s < 60 then
    return ("%.1fs"):format(s)
  end
  return ("%dm%02ds"):format(math.floor(s / 60), math.floor(s % 60))
end

local function cursor_row()
  return api.nvim_win_get_cursor(0)[1] - 1
end

--- Outlined code boxes need inline virtual text (Neovim 0.10+); 0.9 gets shaded panels.
local has_inline = vim.fn.has("nvim-0.10") == 1
local function outline()
  return config.boxed_cells and has_inline
end
M._outline = outline

-- Box geometry: ┃ ▶ ┃ code …  ┃   (the left column is the run button)
local STRIP = 5 -- display cells of "┃ ▶ ┃"

local BORDERS = {
  heavy = { tl = "┏", tr = "┓", bl = "┗", br = "┛", h = "━", v = "┃", td = "┳", tu = "┻" },
  rounded = { tl = "╭", tr = "╮", bl = "╰", br = "╯", h = "─", v = "│", td = "┬", tu = "┴" },
}
--- Characters of the box outline (config.border). "auto": thick = selected.
local function bx(active)
  return BORDERS[config.border] or (active and BORDERS.heavy or BORDERS.rounded)
end
M._box = bx

--- A cell's code without trailing blanks, to notice edits made after it ran.
local function cell_source(c, lines)
  return (table.concat(lines, "\n", c.first + 1, math.max(c.first, c.last + 1)):gsub("%s+$", ""))
end

--- Was the cell edited after the run its outputs come from?
function M.is_stale(c, cs, lines)
  return cs.ran ~= nil and cs.count ~= nil and cs.count ~= vim.NIL and cell_source(c, lines) ~= cs.ran
end

--- Label on a box's top edge: {text, hl} chunks. Quiet unless something needs attention.
local function cell_label(cs, stale)
  local state = cs.state
  local count = cs.count and cs.count ~= vim.NIL and tostring(cs.count) or nil
  if state == "running" then
    return { { "● running", "UraynusPromptRunning" } }
  elseif state == "queued" then
    return { { "queued", "UraynusPromptQueued" } }
  elseif state == "aborted" then
    return { { "skipped, an earlier cell failed", "UraynusStale" } }
  end
  local out = {}
  local function add(text, hl)
    table.insert(out, { (#out > 0 and "  " or "") .. text, hl })
  end
  if count then
    add(count, state == "error" and "UraynusPromptError" or "UraynusQuiet")
  end
  if state == "error" then
    add(cs.elapsed and "failed after " .. fmt_time(cs.elapsed) or "failed", "UraynusPromptError")
  elseif state == "done" and cs.elapsed then
    add(fmt_time(cs.elapsed), "UraynusFaint")
  end
  if stale then
    add("edited since run", "UraynusStale")
  end
  return out
end

--- Top edge of an outlined box: ┏━━━┳━ 3  1.2s ━━━━━┓
local function box_top(cs, width, bhl, active, stale)
  local b = bx(active)
  local chunks = { { b.tl .. b.h:rep(3) .. b.td .. b.h, bhl } }
  local used = 6
  local label = cell_label(cs or {}, stale)
  if #label > 0 then
    table.insert(chunks, { " ", bhl })
    used = used + 2
    for _, l in ipairs(label) do
      table.insert(chunks, l)
      used = used + vim.fn.strdisplaywidth(l[1])
    end
    table.insert(chunks, { " ", bhl })
  end
  table.insert(chunks, { b.h:rep(math.max(1, width - used)) .. b.tr, bhl })
  return chunks
end

local function header(c, cs, width, active, stale)
  if c.kind == "code" and outline() then
    return box_top(cs, width, c.box_hl or "UraynusCellBorder", active, stale)
  end
  if c.kind == "markdown" and config.boxed_cells then
    -- Colab style: markdown is plain prose, the marker row stays quiet
    return { { string.rep(" ", width or 200), "UraynusMarkdownMarker" } }
  elseif c.kind == "markdown" then
    return { { " Markdown ", "UraynusMarkdownLabel" }, { rule, "UraynusRule" } }
  elseif c.kind == "raw" then
    return { { " Raw ", "UraynusMarkdownLabel" }, { rule, "UraynusRule" } }
  end
  cs = cs or {}
  local state = cs.state
  local count = (state == "queued" or state == "running") and "*" or (cs.count and tostring(cs.count) or " ")
  local hl = ({
    queued = "UraynusPromptQueued",
    running = "UraynusPromptRunning",
    error = "UraynusPromptError",
    aborted = "UraynusPromptError",
  })[state] or "UraynusPromptIn"
  local busy = state == "queued" or state == "running"
  local chunks = {
    { busy and " ■ " or " ▶ ", busy and "UraynusButtonStop" or "UraynusButtonRun" },
    config.boxed_cells and { ("[%s] "):format(count), hl } or { ("In [%s]: "):format(count), hl },
  }
  local status
  if state == "running" then
    status = { "● running ", "UraynusPromptRunning" }
  elseif state == "queued" then
    status = { "◌ queued ", "UraynusPromptQueued" }
  elseif state == "error" then
    status = { "✗ " .. (fmt_time(cs.elapsed) or "") .. " ", "UraynusPromptError" }
  elseif state == "aborted" then
    status = { "⊘ skipped ", "UraynusPromptError" }
  elseif state == "done" and cs.elapsed then
    status = { "✓ " .. fmt_time(cs.elapsed) .. " ", "UraynusPromptDone" }
  end
  if status then
    table.insert(chunks, status)
  end
  if config.boxed_cells then
    -- pad so the marker text underneath never shows through
    table.insert(chunks, { string.rep(" ", width or 200), "UraynusCell" })
  else
    table.insert(chunks, { rule, "UraynusRule" })
  end
  return chunks
end

local function images_supported()
  return ui.images_supported()
end

local function clear_images(st, cell_id, keep)
  for key, pl in pairs(st.images) do
    if key:sub(1, #cell_id + 1) == cell_id .. ":" and not (keep and keep[key]) then
      pcall(function()
        pl:close()
      end)
      st.images[key] = nil
    end
  end
end

local function draw_images(buf, st, c, cs)
  if not images_supported() then
    return
  end
  local keep = {}
  for _, img in ipairs(not cs.folded and (cs.rendered or {}).images or {}) do
    local key = c.id .. ":" .. img.path
    keep[key] = true
    if not st.images[key] then
      local ok, pl = pcall(Snacks.image.placement.new, buf, img.path, {
        pos = { c.anchor + 1, 0 },
        inline = true,
        max_height = config.image_max_height,
        max_width = config.image_max_width,
      })
      if ok then
        st.images[key] = pl
      end
    end
  end
  clear_images(st, c.id, keep)
end

--- Split one virtual line (list of {text, hl}) into lines of at most `width` cells.
local function wrap_chunks(line, width)
  if not width or width < 10 then
    return { line }
  end
  local out, cur, used = {}, {}, 0
  for _, chunk in ipairs(line) do
    local text, hl = chunk[1], chunk[2]
    while text ~= "" do
      local w = vim.fn.strdisplaywidth(text)
      if used + w <= width then
        table.insert(cur, { text, hl })
        used = used + w
        break
      end
      -- take as many characters as fit
      local n = vim.fn.strchars(text)
      local lo, hi = 0, n
      while lo < hi do
        local mid = math.floor((lo + hi + 1) / 2)
        if used + vim.fn.strdisplaywidth(vim.fn.strcharpart(text, 0, mid)) <= width then
          lo = mid
        else
          hi = mid - 1
        end
      end
      if lo == 0 and used == 0 then
        lo = 1
      end
      if lo > 0 then
        table.insert(cur, { vim.fn.strcharpart(text, 0, lo), hl })
      end
      text = vim.fn.strcharpart(text, lo)
      table.insert(out, cur)
      cur, used = {}, 0
    end
  end
  table.insert(out, cur)
  return out
end

--- VS Code-style "+ Code  + Text" bar. Returns the virtual line and the
--- buttons' text-column ranges (0-based, end exclusive).
local function insert_bar(width)
  local labels = { { " + Code ", "code" }, { " + Text ", "markdown" } }
  local inner = 0
  for i, l in ipairs(labels) do
    inner = inner + vim.fn.strdisplaywidth(l[1]) + (i > 1 and 2 or 0)
  end
  local w = width or 80
  local left = math.max(2, math.floor((w - inner) / 2))
  local line = { { string.rep("─", left - 1) .. " ", "UraynusInsertRule" } }
  local buttons, col = {}, left
  for i, l in ipairs(labels) do
    if i > 1 then
      table.insert(line, { "  ", "UraynusInsertRule" })
      col = col + 2
    end
    local lw = vim.fn.strdisplaywidth(l[1])
    table.insert(line, { l[1], "UraynusInsertButton" })
    table.insert(buttons, { kind = l[2], s = col, e = col + lw })
    col = col + lw
  end
  table.insert(line, { " " .. string.rep("─", math.max(0, w - col - 1)), "UraynusInsertRule" })
  return line, buttons
end

--- "Run above / Run below / Delete" buttons for the selected cell, right-aligned so
--- they end at text column `right` (exclusive). Returns the chunks, the column where
--- they start and the buttons' text-column ranges (0-based, end exclusive).
local ACTIONS = {
  { "above", "↑", "Run above", "UraynusCellAction" },
  { "below", "↓", "Run below", "UraynusCellAction" },
  { "delete", "󰆴", "Delete", "UraynusCellActionDelete" },
}
local function action_buttons(right, join, join_hl)
  local function build(labels)
    local chunks, ranges, col = {}, {}, 0
    for i, a in ipairs(ACTIONS) do
      if i > 1 then
        table.insert(chunks, { join, join_hl })
        col = col + vim.fn.strdisplaywidth(join)
      end
      local text = labels and (" %s %s "):format(a[2], a[3]) or (" %s "):format(a[2])
      local w = vim.fn.strdisplaywidth(text)
      table.insert(chunks, { text, a[4] })
      table.insert(ranges, { action = a[1], s = col, e = col + w })
      col = col + w
    end
    return chunks, ranges, col
  end
  local chunks, ranges, w = build(true)
  if w > right / 2 then
    chunks, ranges, w = build(false)
  end
  local start = right - w
  if start < 20 then
    return nil
  end
  for _, r in ipairs(ranges) do
    r.s, r.e = r.s + start, r.e + start
  end
  return chunks, start, ranges
end

local function output_lines(cs, width, head)
  local out = {}
  for _, l in ipairs(head or {}) do
    table.insert(out, l)
  end
  local r = cs and cs.rendered
  if not r or not r.lines or #r.lines == 0 then
    return #out > 0 and out or nil
  end
  local border = config.output_border or ""
  local first = border
  if outline() then
    -- outputs line up with the code inside the box; the first line has the fold arrow
    border = string.rep(" ", STRIP + 1)
    first = (cs.folded and "  ▸" or "  ▾") .. string.rep(" ", STRIP - 2)
  elseif config.boxed_cells then
    table.insert(out, { { "", "UraynusOutput" } })
  end
  if cs.folded then
    local n = #r.lines + (r.truncated or 0)
    table.insert(out, { { first, "UraynusFaint" }, { ("%d line%s of output"):format(n, n == 1 and "" or "s"), "UraynusFaint" } })
    return out
  end
  local bw = vim.fn.strdisplaywidth(border)
  for n, line in ipairs(r.lines) do
    local chunks = {}
    for _, chunk in ipairs(line) do
      local hl = chunk[2]
      if hl and (vim.startswith(hl, "UraynusAnsi_") or vim.startswith(hl, "UraynusPx_")) then
        ui.ensure_hl(hl)
      end
      table.insert(chunks, { chunk[1], hl })
    end
    local pixels = line[1] and type(line[1][2]) == "string" and vim.startswith(line[1][2], "UraynusPx_")
    local pieces = (config.wrap_output and not pixels) and wrap_chunks(chunks, width and (width - bw)) or { chunks }
    for i, piece in ipairs(pieces) do
      local lead = i > 1 and string.rep(" ", bw) or n == 1 and first or border
      table.insert(piece, 1, { lead, outline() and "UraynusFaint" or "UraynusBorder" })
      table.insert(out, piece)
    end
  end
  return out
end

local function text_width(buf)
  local win = vim.fn.win_findbuf(buf)[1]
  if not win then
    -- hidden notebook (another buffer is in its window): render for a full-width window
    return vim.o.columns - 8
  end
  local info = vim.fn.getwininfo(win)[1]
  return api.nvim_win_get_width(win) - (info and info.textoff or 0) - 1
end

function M.render(buf)
  local st = M.bufs[buf]
  if not st or not api.nvim_buf_is_valid(buf) then
    return
  end
  local layout = M.layout(buf)
  api.nvim_buf_clear_namespace(buf, ns_ui, 0, -1)
  local width = text_width(buf)
  local seen = {}
  local active_row = api.nvim_get_current_buf() == buf and cursor_row() or -1
  st.active = false
  st.active_key = false
  st.md_row = nil
  st.bar = nil
  st.actions = nil
  local clen = #st.comment
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  st.box_heads = {}
  for _, c in ipairs(layout) do
    local cs = c.id and st.cells[c.id] or nil
    local active = active_row >= (c.row or c.first) and active_row <= c.last
    local stale = c.kind == "code" and cs and M.is_stale(c, cs, lines)
    local head -- virtual lines that close the code box, before the outputs
    if c.kind == "code" and config.boxed_cells and active then
      st.active = c.id or c.first
    end
    if active then
      st.active_key = M._cell_key(c)
      if c.kind ~= "code" then
        st.md_row = active_row
      end
    end
    if c.kind == "code" and outline() then
      c.box_hl = active and "UraynusCellBorderActive" or "UraynusCellBorder"
    end
    if c.row then
      api.nvim_buf_set_extmark(buf, ns_ui, c.row, 0, {
        virt_text = header(c, cs, width, active, stale),
        virt_text_pos = "overlay",
        hl_mode = "combine",
        priority = 200,
      })
      if active and config.cell_actions then
        -- on the box's top edge (code) or the quiet marker row (markdown), like VS Code
        local boxed = c.kind == "code" and outline()
        local chunks, start, ranges = action_buttons(boxed and width - 1 or width + 1, boxed and bx(true).h or " ", c.box_hl)
        if chunks then
          api.nvim_buf_set_extmark(buf, ns_ui, c.row, 0, {
            virt_text = chunks,
            virt_text_win_col = start,
            priority = 210,
          })
          st.actions = { row = c.row, buttons = ranges }
        end
      end
    end
    if c.kind == "code" and outline() then
      -- outlined box; the left column is one big run (■ stop) button
      local bhl = c.box_hl
      local b = bx(active)
      local busy = cs and (cs.state == "running" or cs.state == "queued")
      local btn = busy and " ■ " or " ▶ "
      local btn_hl = busy and "UraynusStripStop" or "UraynusStripRun"
      local first_body = c.row and c.row + 1 or c.first
      local body_last = c.anchor
      local mid = math.floor((first_body + body_last) / 2)
      local function strip(show)
        return {
          { b.v, bhl },
          -- every column is clickable, but only the selected (or busy) cell shows it
          { show and (active or busy) and btn or "   ", active and (show and btn_hl or "UraynusStrip") or busy and show and btn_hl or "" },
          { b.v, bhl },
          { " ", "" },
        }
      end
      for r = first_body, body_last do
        api.nvim_buf_set_extmark(buf, ns_ui, r, 0, {
          virt_text = strip(r == mid),
          virt_text_pos = "inline",
          priority = 150,
          right_gravity = false,
        })
        api.nvim_buf_set_extmark(buf, ns_ui, r, 0, {
          virt_text = { { b.v, bhl } },
          virt_text_win_col = width,
          priority = 150,
        })
      end
      -- the line that failed says why
      local err = cs and cs.state ~= "running" and not stale and (cs.rendered or {}).error
      if err and err ~= vim.NIL and err.count == cs.count then
        local r = c.first + err.line - 1
        if r >= first_body and r <= body_last then
          local room = width - STRIP - 2 - vim.fn.strdisplaywidth(lines[r + 1] or "") - 6
          local msg = err.message
          if vim.fn.strdisplaywidth(msg) > room then
            msg = vim.fn.strcharpart(msg, 0, math.max(0, room - 1)) .. "…"
          end
          if room >= 12 then
            api.nvim_buf_set_extmark(buf, ns_ui, r, 0, {
              virt_text = { { "    ← " .. msg, "UraynusError" } },
              virt_text_pos = "eol",
              priority = 90,
            })
          end
        end
      end
      head = {}
      if body_last < first_body then
        -- empty cell: one virtual row so the button has somewhere to live
        local row = strip(true)
        table.insert(row, { string.rep(" ", math.max(0, width - STRIP - 1)), "" })
        table.insert(row, { b.v, bhl })
        table.insert(head, row)
      end
      table.insert(head, { { b.bl .. b.h:rep(3) .. b.tu .. b.h:rep(math.max(0, width - STRIP)) .. b.br, bhl } })
      st.box_heads[c.id or c.first] = #head
    elseif c.kind == "code" and config.boxed_cells then
      -- Neovim 0.9: a shaded panel from the prompt row to the last code line
      head = { { { string.rep(" ", width + 1), active and "UraynusCellActive" or "UraynusCell" } } }
      for r = c.row or c.first, c.anchor do
        api.nvim_buf_set_extmark(buf, ns_ui, r, 0, {
          line_hl_group = active and "UraynusCellActive" or "UraynusCell",
          priority = 50,
        })
      end
    end
    if c.kind ~= "code" then
      local md = {}
      for r = c.first, c.last do
        local l = lines[r + 1] or ""
        if l:sub(1, clen) == st.comment then
          local body_start = clen + (l:sub(clen + 1, clen + 1) == " " and 1 or 0)
          if config.conceal_markdown and body_start > 0 then
            api.nvim_buf_set_extmark(buf, ns_ui, r, 0, { end_col = body_start, conceal = "", priority = 200 })
          end
          api.nvim_buf_set_extmark(buf, ns_ui, r, body_start, {
            end_col = #l,
            hl_group = c.kind == "markdown" and "UraynusMarkdown" or "UraynusRaw",
            priority = 200,
          })
          md[#md + 1] = { row = r, s = body_start, text = l:sub(body_start + 1) }
        end
      end
      if c.kind == "markdown" then
        markdown.decorate(buf, ns_ui, md, config.conceal_markdown, {
          cursor_row = active and active_row or nil,
        })
        -- an empty markdown cell would be invisible: show where to type
        local empty = true
        for r = c.first, c.last do
          local l = (lines[r + 1] or ""):gsub("^" .. vim.pesc(st.comment) .. "%s?", "")
          if l:match("%S") then
            empty = false
            break
          end
        end
        if empty and c.row and c.first <= c.last then
          api.nvim_buf_set_extmark(buf, ns_ui, c.first, 0, {
            virt_text = { { "󰍔 Markdown: type here", "UraynusPlaceholder" } },
            virt_text_pos = "eol",
            priority = 100,
          })
        end
      end
      if config.insert_buttons and active_row >= (c.row or c.first) and active_row <= c.last then
        local bar, buttons = insert_bar(width)
        api.nvim_buf_set_extmark(buf, ns_ui, c.anchor, 0, { virt_lines = { bar }, priority = 100 })
        st.bar = { row = c.anchor, index = 0, buttons = buttons }
      end
    end
    -- outputs
    local bar_before = st.bar
    if c.id and (cs or head) then
      local vl = c.kind == "code" and output_lines(cs, width, head) or nil
      if vl and config.insert_buttons and st.active == (c.id or c.first) then
        local bar, buttons = insert_bar(width)
        table.insert(vl, { { "", "UraynusOutput" } })
        table.insert(vl, bar)
        st.bar = { row = c.anchor, index = #vl - 1, buttons = buttons }
      end
      if vl then
        seen[c.id] = true
        st.out_marks[c.id] = api.nvim_buf_set_extmark(buf, ns_out, c.anchor, 0, {
          id = st.out_marks[c.id],
          virt_lines = vl,
          priority = 100,
        })
        if cs then
          draw_images(buf, st, c, cs)
        end
      end
    end
    -- a code cell not synced yet (no id): box edge and insert bar on a UI mark
    if c.kind == "code" and not c.id then
      local vl = head and vim.deepcopy(head) or {}
      if config.insert_buttons and st.bar == bar_before and active then
        local bar, buttons = insert_bar(width)
        table.insert(vl, bar)
        st.bar = { row = c.anchor, index = #vl - 1, buttons = buttons }
      end
      if #vl > 0 then
        api.nvim_buf_set_extmark(buf, ns_ui, c.anchor, 0, { virt_lines = vl, priority = 100 })
      end
    elseif c.kind == "code" and config.insert_buttons and st.bar == bar_before and active then
      local bar, buttons = insert_bar(width)
      api.nvim_buf_set_extmark(buf, ns_ui, c.anchor, 0, { virt_lines = { bar }, priority = 100 })
      st.bar = { row = c.anchor, index = 0, buttons = buttons }
    end
  end
  for id, mark in pairs(st.out_marks) do
    if not seen[id] then
      pcall(api.nvim_buf_del_extmark, buf, ns_out, mark)
      st.out_marks[id] = nil
      clear_images(st, id)
    end
  end
  M.draw_cursorline(buf)
end

--- Identity of a cell for "did the cursor enter another cell / grow the box".
function M._cell_key(c)
  return ("%s:%d"):format(c.id or c.first, c.anchor)
end

--- The plugin draws the cursor line itself in notebook windows ('cursorlineopt' is
--- "number" there): a plain highlight on the text, which stops where the button
--- column's virtual text starts instead of running through it.
function M.draw_cursorline(buf)
  api.nvim_buf_clear_namespace(buf, ns_cur, 0, -1)
  if api.nvim_get_current_buf() ~= buf or not vim.w.uraynus_cursorline then
    return
  end
  local row = cursor_row()
  pcall(api.nvim_buf_set_extmark, buf, ns_cur, row, 0, {
    end_row = row + 1,
    end_col = 0,
    hl_group = "UraynusCursorLine",
    hl_eol = true,
    priority = 1,
  })
end

--- Take over the cursor line in the current window (see draw_cursorline).
function M.own_cursorline(buf)
  if not outline() or api.nvim_get_current_buf() ~= buf then
    return
  end
  local win = api.nvim_get_current_win()
  if vim.wo[win].cursorline then
    vim.w[win].uraynus_cursorline = true
    api.nvim_set_option_value("cursorlineopt", "number", { scope = "local", win = win })
  end
end

local pending = {}
--- Coalesce redraws (streaming output can produce many events per frame).
function M.schedule_render(buf, delay)
  if pending[buf] then
    return
  end
  pending[buf] = true
  vim.defer_fn(function()
    pending[buf] = nil
    if M.bufs[buf] then
      M.render(buf)
    end
  end, delay or 16)
end

-- ─────────────────────────── engine events ───────────────────────────

local function now()
  return uv.hrtime() / 1e9
end

rpc.handlers.cell = function(p)
  local buf = by_nb[p.nb]
  local st = buf and M.bufs[buf]
  if not st then
    return
  end
  local cs = st.cells[p.cell] or {}
  st.cells[p.cell] = cs
  if p.state == "queued" then
    cs.started, cs.elapsed = nil, nil
  elseif p.state == "running" and not cs.started then
    cs.started = now()
  elseif (p.state == "done" or p.state == "error") and cs.started then
    cs.elapsed = now() - cs.started
    cs.started = nil
  end
  if p.state == "idle" and (cs.state == "queued" or cs.state == "running") then
    p.state = cs.count and "done" or nil -- interrupted before it ran / kernel died
    cs.started = nil
  end
  cs.state = p.state
  if p.count ~= nil then
    cs.count = p.count
  end
  if p.rendered then
    cs.rendered = p.rendered
  end
  -- new outputs are unsaved changes, like Jupyter's "dirty" notebook indicator
  if (p.state == "done" or p.state == "error") and api.nvim_buf_is_valid(buf) then
    vim.bo[buf].modified = true
  end
  M.schedule_render(buf)
end

local kernel_msgs = {}
rpc.handlers.kernel = function(p)
  local buf = by_nb[p.nb]
  local st = buf and M.bufs[buf]
  if not st then
    return
  end
  st.kernel = vim.tbl_extend("force", st.kernel or {}, p)
  require("uraynus.lsp").use_python(buf, p.python)
  if p.state == "preparing" and p.message and kernel_msgs[p.nb] ~= p.message then
    -- a one-time environment setup (ipykernel install, uv sync, ...): can take a while
    kernel_msgs[p.nb] = p.message
    vim.notify(p.message, vim.log.levels.INFO, { title = "lazy-uraynus" })
  elseif p.state == "starting" then
    vim.notify(("Starting kernel %s …"):format(p.display_name or ""), vim.log.levels.INFO, { title = "lazy-uraynus" })
  elseif (p.state == "dead" or p.state == "missing") and p.message and kernel_msgs[p.nb] ~= p.message then
    kernel_msgs[p.nb] = p.message
    vim.notify(p.message, vim.log.levels.ERROR, { title = "lazy-uraynus" })
  elseif p.state == "idle" then
    kernel_msgs[p.nb] = nil
  end
  vim.cmd("redrawstatus")
end

rpc.handlers.input_request = function(p)
  local buf = by_nb[p.nb]
  local st = buf and M.bufs[buf]
  if not st then
    return
  end
  vim.schedule(function()
    local function reply(v)
      rpc.request("input_reply", { nb = p.nb, value = v or "" })
    end
    if p.password then
      local ok, v = pcall(vim.fn.inputsecret, p.prompt ~= "" and p.prompt or "Password: ")
      reply(ok and v or "")
    else
      vim.ui.input({ prompt = p.prompt ~= "" and p.prompt or "input: " }, reply)
    end
  end)
end

rpc.handlers.log = function(p)
  vim.notify(p.message or "", p.level == "error" and vim.log.levels.ERROR or vim.log.levels.INFO, { title = "lazy-uraynus" })
end

rpc.handlers._exit = function()
  for _, st in pairs(M.bufs) do
    st.kernel = { state = "off" }
    for _, cs in pairs(st.cells) do
      if cs.state == "queued" or cs.state == "running" then
        cs.state = nil
      end
    end
  end
end

-- ─────────────────────────── open / save ───────────────────────────

local function apply_open(buf, res)
  local st = M.bufs[buf]
  st.nb = res.nb
  st.comment = res.comment or "#"
  st.pattern = "^%s*" .. vim.pesc(st.comment) .. "%s*%%%%"
  by_nb[res.nb] = buf
  local ul = vim.bo[buf].undolevels
  vim.bo[buf].undolevels = -1
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, res.lines)
  vim.bo[buf].undolevels = ul
  vim.bo[buf].modified = false
  set_markers(buf, res.markers)
  for _, c in ipairs(res.cells or {}) do
    if c ~= vim.NIL and c.cell then
      st.cells[c.cell] = { count = c.count, rendered = c.rendered, state = c.count and "done" or nil }
    end
  end
  -- saved outputs are taken to match the saved code
  local saved = api.nvim_buf_get_lines(buf, 0, -1, false)
  for _, c in ipairs(M.layout(buf)) do
    local cs = c.id and st.cells[c.id]
    if cs and cs.count then
      cs.ran = cell_source(c, saved)
    end
  end
  st.kernel = { state = res.kernel_state or "off", display_name = res.kernel, python = res.python }
  require("uraynus.lsp").use_python(buf, res.python)
end

--- Remember the file's on-disk stamp, to notice changes made by other programs.
local function stamp(buf, path)
  local st = M.bufs[buf]
  local stat = st and uv.fs_stat(path)
  if st then
    st.disk = stat and (stat.mtime.sec .. "." .. stat.mtime.nsec .. ":" .. stat.size) or nil
  end
end
M.stamp = stamp

--- Reload the notebook if another program changed the file (git checkout,
--- Jupyter in a browser, ...). Called on FocusGained / BufEnter / :checktime.
function M.check_disk(buf)
  local st = M.bufs[buf]
  if not st or not st.disk then
    return
  end
  local path = api.nvim_buf_get_name(buf)
  local stat = uv.fs_stat(path)
  if not stat then
    return
  end
  local now_stamp = stat.mtime.sec .. "." .. stat.mtime.nsec .. ":" .. stat.size
  if now_stamp == st.disk then
    return
  end
  st.disk = now_stamp
  if vim.bo[buf].modified then
    vim.notify(
      "lazy-uraynus: " .. vim.fn.fnamemodify(path, ":~:.") .. " changed on disk; you have unsaved edits (:e! to load the disk version, :w to keep yours)",
      vim.log.levels.WARN
    )
  else
    local view = api.nvim_get_current_buf() == buf and vim.fn.winsaveview() or nil
    M.read(buf, path)
    if view then
      vim.fn.winrestview(view)
    end
    vim.notify("lazy-uraynus: reloaded " .. vim.fn.fnamemodify(path, ":~:.") .. " (changed on disk)", vim.log.levels.INFO)
  end
end

--- Run autocommands of other plugins without letting their errors break us.
local function fire(event, buf)
  local ok, e = pcall(api.nvim_exec_autocmds, event, { buffer = buf, modeline = false })
  if not ok then
    vim.notify(("lazy-uraynus: a %s autocommand failed: %s"):format(event, e), vim.log.levels.WARN)
  end
end

function M.read(buf, path)
  path = vim.fn.fnamemodify(path, ":p")
  if not rpc.start() then
    M.engine_missing(buf, path)
    return
  end
  -- Reproduce the normal read sequence (BufReadPre … BufReadPost) that a BufReadCmd
  -- suppresses: LazyVim loads nvim-lspconfig on BufReadPre.
  fire("BufReadPre", buf)
  local res, err = rpc.request_sync("open", { path = path, reload = true }, 30000)
  if not res then
    vim.notify("lazy-uraynus: cannot open notebook: " .. tostring(err), vim.log.levels.ERROR)
    -- fall back to showing the raw JSON so nothing is lost
    local ok, raw = pcall(vim.fn.readfile, path)
    if ok then
      api.nvim_buf_set_lines(buf, 0, -1, false, raw)
      vim.bo[buf].filetype = "json"
    end
    return
  end
  local old = M.bufs[buf]
  M.bufs[buf] = {
    nb = res.nb,
    comment = "#",
    pattern = "",
    ids = {},
    cells = {},
    out_marks = old and old.out_marks or {},
    images = old and old.images or {},
    kernel = {},
  }
  apply_open(buf, res)
  vim.bo[buf].swapfile = false
  vim.b[buf].uraynus = true
  vim.b[buf].uraynus_ft = res.filetype -- picked up by filetype detection (see plugin/uraynus.lua)
  if not old then
    M.attach(buf)
  end
  -- A BufReadCmd replaces the normal read, so BufReadPost never fires on its own.
  -- Fire it: filetype detection, LazyVim's "LazyFile" plugins (LSP, gitsigns, ...),
  -- last-cursor-position and friends all hang off it.
  fire("BufReadPost", buf)
  if api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype ~= res.filetype then
    vim.bo[buf].filetype = res.filetype
  end
  stamp(buf, path)
  M.render(buf)
end

function M.engine_missing(buf, path)
  local msg = "lazy-uraynus: the notebook engine is not installed."
  if not config.auto_install then
    vim.notify(msg .. " Run :Lazy build lazy-uraynus", vim.log.levels.ERROR)
    return
  end
  vim.notify(msg .. " Installing it now…", vim.log.levels.WARN)
  require("uraynus.install").build(function(ok)
    if ok and api.nvim_buf_is_valid(buf) then
      M.read(buf, path)
    end
  end)
end

function M.write(buf, path)
  local st = M.bufs[buf]
  if not st then
    return
  end
  path = vim.fn.fnamemodify(path, ":p")
  -- reformatting doesn't change what the code does: outputs stay up to date
  local function fresh()
    local lines, out = api.nvim_buf_get_lines(buf, 0, -1, false), {}
    for _, c in ipairs(M.layout(buf)) do
      local cs = c.id and st.cells[c.id]
      if cs and cs.ran and not M.is_stale(c, cs, lines) then
        out[c.id] = cell_source(c, lines)
      end
    end
    return out
  end
  local before = fresh()
  require("uraynus.lsp").format_on_save(buf)
  local formatted = api.nvim_buf_get_lines(buf, 0, -1, false)
  for _, c in ipairs(M.layout(buf)) do
    if c.id and before[c.id] then
      st.cells[c.id].ran = cell_source(c, formatted)
    end
  end
  local res, err = M.sync(buf, "save", path)
  if not res then
    vim.notify("lazy-uraynus: save failed: " .. tostring(err), vim.log.levels.ERROR)
    return
  end
  if path == vim.fn.fnamemodify(api.nvim_buf_get_name(buf), ":p") then
    vim.bo[buf].modified = false
    stamp(buf, path)
  end
  -- linters, gitsigns, ... run on BufWritePost (a BufWriteCmd skips it)
  fire("BufWritePost", buf)
  api.nvim_echo({ { ('"%s" written'):format(vim.fn.fnamemodify(path, ":~:.")) } }, false, {})
end

function M.detach(buf)
  local st = M.bufs[buf]
  if not st then
    return
  end
  for _, pl in pairs(st.images) do
    pcall(function()
      pl:close()
    end)
  end
  M.bufs[buf] = nil
  if by_nb[st.nb] == buf then
    by_nb[st.nb] = nil
    if config.shutdown_on_close and rpc.running() then
      rpc.request("close", { nb = st.nb })
    end
  end
end

-- ─────────────────────────── actions ───────────────────────────

local function buf_state(buf)
  buf = buf or api.nvim_get_current_buf()
  local st = M.bufs[buf]
  if not st then
    vim.notify("lazy-uraynus: not a notebook buffer", vim.log.levels.WARN)
  end
  return buf, st
end

--- Run cells. which = "cell" | "all" | "above" | "below"
function M.run(which, opts)
  opts = opts or {}
  local buf, st = buf_state()
  if not st then
    return
  end
  local row = cursor_row()
  local res = M.sync(buf)
  if not res then
    return
  end
  local layout = M.layout(buf)
  local _, idx = M.cell_at(buf, row, layout)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local ids = {}
  for i, c in ipairs(layout) do
    local take = which == "all"
      or (which == "cell" and i == idx)
      or (which == "above" and i < idx)
      or (which == "below" and i >= idx)
    if take and c.id and c.kind == "code" then
      st.cells[c.id] = st.cells[c.id] or {}
      st.cells[c.id].ran = cell_source(c, lines)
      table.insert(ids, c.id)
    end
  end
  if #ids > 0 then
    rpc.request("execute", { nb = st.nb, cells = ids }, function(err)
      if err then
        vim.notify("lazy-uraynus: " .. err, vim.log.levels.ERROR)
      end
    end)
  end
  if opts.advance then
    local nextc = layout[idx + 1]
    if nextc then
      api.nvim_win_set_cursor(0, { math.min(nextc.first, api.nvim_buf_line_count(buf) - 1) + 1, 0 })
    else
      M.insert_cell("below")
    end
  end
end

function M.run_and_advance()
  M.run("cell", { advance = true })
end

function M.insert_cell(where, kind)
  local buf, st = buf_state()
  if not st then
    return
  end
  local c = M.cell_at(buf, cursor_row())
  local marker = st.comment .. (kind == "markdown" and " %% [markdown]" or " %%")
  -- markdown lines are comments: start the body with the comment leader so the
  -- first thing typed is already markdown (Enter continues it via 'formatoptions')
  local body = kind == "markdown" and (st.comment .. " ") or ""
  local row
  if where == "above" then
    row = c and (c.row or c.first) or 0
    api.nvim_buf_set_lines(buf, row, row, false, { marker, body, "" })
    api.nvim_win_set_cursor(0, { row + 2, #body })
  else
    row = c and c.last + 1 or api.nvim_buf_line_count(buf)
    local last = api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    local new = last:match("%S") and { "", marker, body } or { marker, body }
    api.nvim_buf_set_lines(buf, row, row, false, new)
    api.nvim_win_set_cursor(0, { row + #new, #body })
  end
  if api.nvim_get_mode().mode:sub(1, 1) == "i" then
    return
  end
  M.schedule_render(buf, 0)
end

--- A click on one of the selected cell's buttons (Run above / Run below / Delete).
---@param row integer 0-based marker row of the cell
function M.cell_action(row, action)
  local buf = api.nvim_get_current_buf()
  if not M.bufs[buf] then
    return
  end
  local c = M.cell_at(buf, row)
  if not c then
    return
  end
  api.nvim_win_set_cursor(0, { math.min(c.first, api.nvim_buf_line_count(buf) - 1) + 1, 0 })
  if action == "above" then
    M.run("above")
  elseif action == "below" then
    M.run("below")
  elseif action == "delete" then
    M.delete_cell()
  end
end

function M.delete_cell()
  local buf, st = buf_state()
  if not st then
    return
  end
  local c = M.cell_at(buf, cursor_row())
  if not c then
    return
  end
  local from = c.row or c.first
  local text = api.nvim_buf_get_lines(buf, from, c.last + 1, false)
  vim.fn.setreg('"', text, "l")
  api.nvim_buf_set_lines(buf, from, c.last + 1, false, {})
  if api.nvim_buf_line_count(buf) == 1 and api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "" then
    api.nvim_buf_set_lines(buf, 0, -1, false, { st.comment .. " %%", "" })
  end
end

--- Change the cell type (Jupyter's `y` / `m` / `r`).
function M.set_kind(kind)
  local buf, st = buf_state()
  if not st then
    return
  end
  local c = M.cell_at(buf, cursor_row())
  if not c or c.kind == kind then
    return
  end
  local lines = api.nvim_buf_get_lines(buf, c.first, c.last + 1, false)
  -- keep trailing blank separator lines as they are
  local n = #lines
  while n > 0 and not lines[n]:match("%S") do
    n = n - 1
  end
  local com = st.comment
  for i = 1, n do
    local l = lines[i]
    if kind == "code" then
      if l:sub(1, #com + 1) == com .. " " then
        l = l:sub(#com + 2)
      elseif l:sub(1, #com) == com then
        l = l:sub(#com + 1)
      end
    elseif c.kind == "code" then
      l = l == "" and com or (com .. " " .. l)
    end
    lines[i] = l
  end
  local marker = com .. (kind == "code" and " %%" or (" %% [" .. kind .. "]"))
  local id = c.id
  if c.row then
    api.nvim_buf_set_lines(buf, c.row, c.last + 1, false, vim.list_extend({ marker }, lines))
    if id then
      set_marker(buf, c.row, id)
    end
  else
    api.nvim_buf_set_lines(buf, c.first, c.last + 1, false, vim.list_extend({ marker }, lines))
  end
  M.schedule_render(buf, 0)
end

function M.toggle_markdown()
  local buf, st = buf_state()
  if not st then
    return
  end
  local c = M.cell_at(buf, cursor_row())
  M.set_kind(c and c.kind == "code" and "markdown" or "code")
end

function M.split_cell()
  local buf, st = buf_state()
  if not st then
    return
  end
  local row = cursor_row()
  local c = M.cell_at(buf, row)
  local marker = st.comment .. (c and c.kind ~= "code" and (" %% [" .. c.kind .. "]") or " %%")
  api.nvim_buf_set_lines(buf, row, row, false, { "", marker })
  api.nvim_win_set_cursor(0, { row + 3, 0 })
end

function M.merge_below()
  local buf, st = buf_state()
  if not st then
    return
  end
  local layout = M.layout(buf)
  local c, idx = M.cell_at(buf, cursor_row(), layout)
  local nextc = layout[idx + 1]
  if not c or not nextc or not nextc.row then
    return
  end
  -- drop blank separator lines + the next marker
  api.nvim_buf_set_lines(buf, c.anchor + 1, nextc.row + 1, false, {})
end

function M.move_cell(dir)
  local buf, st = buf_state()
  if not st then
    return
  end
  local layout = M.layout(buf)
  local c, idx = M.cell_at(buf, cursor_row(), layout)
  local other = layout[idx + dir]
  if not c or not other or not c.row or not other.row then
    return
  end
  local a, b = dir < 0 and other or c, dir < 0 and c or other
  local function block(x)
    local ls = api.nvim_buf_get_lines(buf, x.row, x.anchor + 1, false)
    return ls
  end
  local la, lb = block(a), block(b)
  local new = vim.list_extend(vim.list_extend(vim.list_extend({}, lb), { "" }), la)
  local offset_in_c = cursor_row() - c.row
  api.nvim_buf_set_lines(buf, a.row, b.anchor + 1, false, new)
  if b.id then
    set_marker(buf, a.row, b.id)
  end
  if a.id then
    set_marker(buf, a.row + #lb + 1, a.id)
  end
  local new_c_row = (c == b) and a.row or (a.row + #lb + 1)
  api.nvim_win_set_cursor(0, { new_c_row + offset_in_c + 1, 0 })
  M.schedule_render(buf, 0)
end

function M.goto_cell(dir)
  local buf, st = buf_state()
  if not st then
    return
  end
  local layout = M.layout(buf)
  local _, idx = M.cell_at(buf, cursor_row(), layout)
  local target = layout[idx + dir * vim.v.count1]
  if target then
    api.nvim_win_set_cursor(0, { math.min(target.first, api.nvim_buf_line_count(buf) - 1) + 1, 0 })
  end
end

--- Region of the cell under the cursor in mini.ai's format.
function M.cell_region(buf, around)
  local c = M.cell_at(buf, cursor_row())
  if not c then
    return nil
  end
  local from = around and (c.row or c.first) or c.first
  local to = around and c.last or c.anchor
  if to < from then
    return nil
  end
  local last = api.nvim_buf_get_lines(buf, to, to + 1, false)[1] or ""
  return { from = { line = from + 1, col = 1 }, to = { line = to + 1, col = math.max(#last, 1) }, vis_mode = "V" }
end

--- Text object: inner = cell body, around = marker + body.
function M.select_cell(around)
  local buf, st = buf_state()
  if not st then
    return
  end
  local c = M.cell_at(buf, cursor_row())
  if not c then
    return
  end
  local from = around and (c.row or c.first) or c.first
  local to = around and c.last or c.anchor
  if to < from then
    return
  end
  local mode = api.nvim_get_mode().mode
  if mode:find("[vV\22]") then
    vim.cmd("normal! \27")
  end
  api.nvim_win_set_cursor(0, { from + 1, 0 })
  vim.cmd("normal! V")
  api.nvim_win_set_cursor(0, { to + 1, 0 })
end

function M.clear(all)
  local buf, st = buf_state()
  if not st then
    return
  end
  M.sync(buf)
  local cells
  if not all then
    local c = M.cell_at(buf, cursor_row())
    if not c or not c.id then
      return
    end
    cells = { c.id }
  end
  local res = rpc.request_sync("clear", { nb = st.nb, cells = cells })
  for _, id in ipairs(res and res.cells or {}) do
    st.cells[id] = nil
  end
  vim.bo[buf].modified = true
  M.render(buf)
end

function M.interrupt()
  local _, st = buf_state()
  if st then
    rpc.request("interrupt", { nb = st.nb })
  end
end

function M.restart(run_all)
  local buf, st = buf_state()
  if not st then
    return
  end
  local function go()
    for _, cs in pairs(st.cells) do
      if cs.state == "queued" or cs.state == "running" then
        cs.state = nil
      end
    end
    rpc.request("restart", { nb = st.nb }, function()
      if run_all then
        vim.schedule(function()
          if api.nvim_get_current_buf() == buf then
            M.run("all")
          end
        end)
      end
    end)
  end
  go()
end

function M.select_kernel()
  local buf, st = buf_state()
  if not st then
    return
  end
  local dir = vim.fn.fnamemodify(st.nb, ":h")
  rpc.request("kernels", { cwd = dir }, function(err, specs)
    vim.schedule(function()
      if err or not specs or #specs == 0 then
        vim.notify("lazy-uraynus: no Jupyter kernels found. Run :Uraynus install-kernel", vim.log.levels.WARN)
        return
      end
      vim.ui.select(specs, {
        prompt = "Select kernel",
        format_item = function(s)
          return ("%s  [%s · %s]"):format(s.display_name, s.language, s.source)
        end,
      }, function(choice)
        if choice then
          rpc.request("set_kernel", { nb = st.nb, name = choice.name })
          vim.bo[buf].modified = true
        end
      end)
    end)
  end)
end

function M.inspect()
  local buf, st = buf_state()
  if not st then
    return
  end
  local c = M.cell_at(buf, cursor_row())
  if not c then
    return
  end
  local lines = api.nvim_buf_get_lines(buf, c.first, c.anchor + 1, false)
  local cur = api.nvim_win_get_cursor(0)
  local pos = 0
  for i = 1, (cur[1] - 1) - c.first do
    pos = pos + vim.fn.strchars(lines[i] or "") + 1
  end
  pos = pos + vim.fn.strchars((lines[(cur[1] - 1) - c.first + 1] or ""):sub(1, cur[2] + 1))
  rpc.request("inspect", { nb = st.nb, code = table.concat(lines, "\n"), cursor_pos = pos }, function(err, res)
    vim.schedule(function()
      if err then
        vim.notify("lazy-uraynus: " .. err, vim.log.levels.WARN)
      elseif not res.found or res.text == "" then
        vim.notify("lazy-uraynus: nothing found", vim.log.levels.INFO)
      else
        ui.show_text("Inspect", res.text, "markdown")
      end
    end)
  end)
end

--- Full output of the cell: text in a float, images / HTML in your viewer.
function M.open_output()
  local buf, st = buf_state()
  if not st then
    return
  end
  local c = M.cell_at(buf, cursor_row())
  if not c or not c.id then
    return
  end
  local res, err = rpc.request_sync("output_text", { nb = st.nb, cell = c.id })
  if not res then
    vim.notify("lazy-uraynus: " .. tostring(err), vim.log.levels.WARN)
    return
  end
  local items = {}
  if res.text and res.text:match("%S") then
    table.insert(items, { label = "Show text output", run = function() ui.show_text("Output", res.text) end })
  end
  for _, img in ipairs(res.images or {}) do
    table.insert(items, { label = "Open " .. img.mime .. " in viewer", run = function() ui.open(img.path) end })
  end
  for _, f in ipairs(res.files or {}) do
    table.insert(items, { label = "Open HTML output in browser", run = function() ui.open(f) end })
  end
  if #items == 0 then
    vim.notify("lazy-uraynus: this cell has no output", vim.log.levels.INFO)
  elseif #items == 1 then
    items[1].run()
  else
    vim.ui.select(items, {
      prompt = "Cell output",
      format_item = function(i)
        return i.label
      end,
    }, function(i)
      if i then
        i.run()
      end
    end)
  end
end

--- Hide or show a cell's outputs (the ▾ in front of them).
---@param id? string cell id, default: the cell under the cursor
function M.toggle_output(id)
  local buf, st = buf_state()
  if not st then
    return
  end
  id = id or (M.cell_at(buf, cursor_row()) or {}).id
  local cs = id and st.cells[id]
  if cs and cs.rendered then
    cs.folded = not cs.folded
    M.render(buf)
  end
end

--- Headings of the markdown cells, in order.
---@return {row: integer, level: integer, text: string}[]
function M.headings(buf)
  local st = M.bufs[buf]
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local out = {}
  for _, c in ipairs(M.layout(buf)) do
    local fenced = false
    for r = c.first, c.kind == "markdown" and c.last or -1 do
      local text = (lines[r + 1] or ""):gsub("^" .. vim.pesc(st.comment) .. " ?", "")
      if text:match("^%s*```") or text:match("^%s*~~~") then
        fenced = not fenced
      end
      local hashes, title = text:match("^(#+)%s+(.-)%s*$")
      if not fenced and hashes and #hashes <= 6 and title ~= "" then
        local plain = {}
        for _, chunk in ipairs((markdown.render_line(title))) do
          plain[#plain + 1] = chunk[1]
        end
        out[#out + 1] = { row = r, level = #hashes, text = table.concat(plain) }
      end
    end
  end
  return out
end

--- Pick a heading and go there.
function M.goto_heading()
  local buf, st = buf_state()
  if not st then
    return
  end
  local win = api.nvim_get_current_win()
  local items = M.headings(buf)
  if #items == 0 then
    vim.notify("No headings yet. Start a line in a text cell with # to add one.", vim.log.levels.INFO, { title = "lazy-uraynus" })
    return
  end
  vim.ui.select(items, {
    prompt = "Outline",
    format_item = function(h)
      return ("  "):rep(h.level - 1) .. h.text
    end,
  }, function(h)
    if h and api.nvim_win_is_valid(win) then
      api.nvim_win_set_cursor(win, { h.row + 1, 0 })
      api.nvim_win_call(win, function()
        vim.cmd("normal! zt")
      end)
    end
  end)
end

--- Everything about the kernel in one menu (the kernel name in the toolbar).
function M.kernel_menu()
  local _, st = buf_state()
  if not st then
    return
  end
  local items = {
    { "Restart", function() M.restart(false) end },
    { "Restart and run all", function() M.restart(true) end },
    { "Change kernel", M.select_kernel },
    { "Clear all outputs", function() M.clear(true) end },
  }
  if M.is_busy(st) then
    table.insert(items, 1, { "Stop the running cell", M.interrupt })
  end
  vim.ui.select(items, {
    prompt = "Kernel",
    format_item = function(i)
      return i[1]
    end,
  }, function(i)
    if i then
      i[2]()
    end
  end)
end

function M.is_busy(st)
  for _, cs in pairs(st.cells) do
    if cs.state == "running" or cs.state == "queued" then
      return true
    end
  end
  return (st.kernel or {}).state == "busy"
end

function M.export(path)
  local buf, st = buf_state()
  if not st then
    return
  end
  M.sync(buf)
  local ext = ({ python = "py", julia = "jl", r = "R" })[vim.bo[buf].filetype] or vim.bo[buf].filetype
  path = path or vim.fn.fnamemodify(st.nb, ":r") .. "." .. ext
  local _, err = rpc.request_sync("export", { nb = st.nb, path = path })
  if err then
    vim.notify("lazy-uraynus: " .. err, vim.log.levels.ERROR)
  else
    vim.notify("Exported to " .. vim.fn.fnamemodify(path, ":~:."), vim.log.levels.INFO)
  end
end

-- ─────────────────────────── buffer setup ───────────────────────────

function M.attach(buf)
  local group = api.nvim_create_augroup("uraynus.buf." .. buf, { clear = true })
  api.nvim_buf_attach(buf, false, {
    on_lines = function()
      if not M.bufs[buf] then
        return true
      end
      M.schedule_render(buf, 30)
    end,
    on_reload = function()
      M.schedule_render(buf, 0)
    end,
  })
  -- Colab highlights the selected cell: redraw when the cursor enters another cell
  api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = group,
    buffer = buf,
    callback = function()
      local st = M.bufs[buf]
      if not st then
        return
      end
      M.draw_cursorline(buf)
      local row = cursor_row()
      local c = M.cell_at(buf, row)
      local key = c and M._cell_key(c) or false
      -- redraw when the cursor enters another cell (or grows its box), and on every
      -- line change in markdown: the cursor line shows its raw text
      if key ~= st.active_key or (c and c.kind ~= "code" and row ~= st.md_row) then
        M.schedule_render(buf, 0)
      end
    end,
  })
  api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = buf,
    callback = function()
      if config.conceal_markdown and vim.wo.conceallevel == 0 then
        vim.wo.conceallevel = 2
      end
      M.own_cursorline(buf)
      M.schedule_render(buf, 0)
    end,
  })
  api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
    group = group,
    buffer = buf,
    callback = function()
      M.detach(buf)
      pcall(api.nvim_del_augroup_by_id, group)
    end,
  })
  if config.conceal_markdown and api.nvim_get_current_buf() == buf and vim.wo.conceallevel == 0 then
    vim.wo.conceallevel = 2
  end
  M.own_cursorline(buf)
  if outline() then
    -- Indent guides are drawn at window columns that don't know about the button
    -- column's inline text: they land on the box's left edge. Turn them off here.
    vim.b[buf].snacks_indent = false
    vim.b[buf].miniindentscope_disable = true
  end
  require("uraynus.keys").setup(buf)
end

-- ─────────────────────────── statusline ───────────────────────────

function M.status(buf)
  local st = M.bufs[buf or api.nvim_get_current_buf()]
  if not st then
    return ""
  end
  local k = st.kernel or {}
  local icon = ({
    idle = "○",
    busy = "●",
    starting = "◌",
    preparing = "◌",
    dead = "✗",
    missing = "✗",
    off = "◌",
  })[k.state or "off"] or "○"
  local name = k.display_name
  if name == vim.NIL or not name then
    name = "no kernel"
  end
  local label = (k.state == "off" or not k.state) and "" or (" " .. k.state)
  local gpu = (k.gpu and k.gpu ~= vim.NIL) and " · GPU" or ""
  return ("󰠮 %s %s%s%s"):format(name, icon, label, gpu)
end

return M
