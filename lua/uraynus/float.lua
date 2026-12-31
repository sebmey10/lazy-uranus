-- Windows with output in them: everything a cell printed (`<leader>jo`), and what a piece of
-- code that was run by itself said. The output is ordinary text there, to search and yank,
-- in its colours.
local api = vim.api
local cells = require("uraynus.cells")
local notebook = require("uraynus.notebook")
local output = require("uraynus.output")
local ui = require("uraynus.ui")

local M = {}

local ns = api.nvim_create_namespace("uraynus.float")
M.SELECTION = "selection" -- the engine's id for code that is no cell

---@class uraynus.Float
---@field win integer
---@field buf integer its own buffer
---@field notebook integer the notebook's buffer
---@field id string cell
---@field images? table[] pictures and the line each is on
---@field files? string[] web pages
---@field from? integer rows of the code that was run
---@field to? integer
---@field pending? boolean

local full ---@type uraynus.Float? the window with everything
local peek ---@type uraynus.Float? the small one below the code that was run

--- Lines of {text, highlight} chunks as text of a buffer.
local function fill(buf, lines)
  local text, marks = {}, {}
  for row, line in ipairs(lines) do
    local parts, col = {}, 0
    for _, chunk in ipairs(line) do
      local part = chunk[1]:gsub("\n", " ")
      parts[#parts + 1] = part
      if chunk[2] and part ~= "" then
        marks[#marks + 1] = { row - 1, col, col + #part, ui.resolve_hl(chunk[2]) }
      end
      col = col + #part
    end
    text[row] = table.concat(parts)
  end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, text)
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, m in ipairs(marks) do
    api.nvim_buf_set_extmark(buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
end

local function is_open(float)
  return float and api.nvim_win_is_valid(float.win)
end

local function close(float)
  if is_open(float) then
    api.nvim_win_close(float.win, true)
  end
end

local function scratch(filetype)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = filetype
  return buf
end

local function open_window(buf, enter, opts)
  opts.style = "minimal"
  opts.border = vim.o.winborder ~= "" and vim.o.winborder or "rounded"
  local win = api.nvim_open_win(buf, enter, opts)
  local colours = "NormalFloat:Normal,FloatBorder:UraynusCellBorder,FloatTitle:UraynusQuiet,FloatFooter:UraynusFaint"
  local options = { wrap = true, foldenable = false, statuscolumn = " ", winhighlight = colours }
  for name, value in pairs(options) do
    api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end
  return win
end

--- "12 · 3.4s", "running", …
local function describe(cs)
  if cs.state == "running" or cs.state == "queued" then
    return cs.state
  elseif cs.state == "aborted" then
    return "skipped"
  end
  local time = cs.elapsed and require("uraynus.box").seconds(cs.elapsed)
  if cs.state == "error" then
    return (output.was_stopped(cs) and "stopped" or "failed") .. (time and " after " .. time or "")
  end
  return time or "done"
end

-- ───────────────────────────── everything ─────────────────────────────

--- What `<leader>jo` shows: lines, images and files. Nil and a message when there is nothing.
---@return {lines: table, images: table, files: string[]}?
function M.fetch(buf, id)
  local st = notebook.bufs[buf]
  if not id or not st.cells[id] then
    ui.notify("This cell has no output")
    return nil
  end
  local res, err = notebook.call(buf, "output_text", { cell = id })
  if not res then
    ui.notify(tostring(err), "WARN")
  end
  return res
end

--- A picture or a chart is a program's to show, not a line of text saying that it is there.
local function has_text(res)
  for _, line in ipairs(res.lines) do
    if line[1] and line[1][2] ~= "UraynusImage" then
      for _, chunk in ipairs(line) do
        if chunk[1]:find("%S") then
          return true
        end
      end
    end
  end
  return false
end

--- Pictures and web pages of an output, in their own programs.
local function open_attachments(res, title)
  local items = {}
  for _, image in ipairs(res.images) do
    items[#items + 1] = { ("Picture %d×%d"):format(image.width, image.height), function() ui.open(image.path) end }
  end
  for _, path in ipairs(res.files) do
    items[#items + 1] = { "In the browser", function() ui.open(path) end }
  end
  if #items == 0 then
    ui.notify("There is no picture or web page in this output")
  elseif #items == 1 then
    items[1][2]()
  else
    ui.menu(title, items)
  end
end

--- Where a line of a traceback points to.
---@return {cell?: integer, file?: string, line: integer, code?: string}?
function M.place(lines, at)
  local function header(text)
    local count = text:match("Cell In%s*%[(%d+)%]") or text:match("<ipython%-input%-(%d+)%-")
    if count then
      return { cell = tonumber(count), line = tonumber(text:match(",? line (%d+)")) }
    end
    local file, line = text:match('^%s*File "(.-)", line (%d+)')
    if not file then
      file, line = text:match("^%s*File (.-):(%d+)")
    end
    if not file then
      file, line = text:match("^(%S.-%.%w+):(%d+):") -- warnings
    end
    return file and { file = file, line = tonumber(line) }
  end
  -- "----> 5 code", "      6 code": lines of the frame above
  local number = lines[at]:match("^%s*%-*>?%s*(%d+)%s") or lines[at]:match("^%s*%-*>?%s*(%d+)$")
  for i = at, 1, -1 do
    local place = header(lines[i])
    if place then
      place.line = i < at and tonumber(number) or place.line or 1
      place.code = i < at and number and lines[at]:match("^%s*%-*>?%s*%d+%s+(.-)%s*$") or nil
      return place
    elseif lines[i] == "" or i < at and not number and not lines[at]:find("^%s") then
      return nil
    end
  end
end

--- Go to the code a traceback line is about, or open the picture on this line.
local function follow(float)
  local row = api.nvim_win_get_cursor(float.win)[1]
  for _, image in ipairs(float.images) do
    if image.line + 1 == row then
      return ui.open(image.path)
    end
  end
  local place = M.place(api.nvim_buf_get_lines(float.buf, 0, -1, false), row)
  if not place then
    return
  end
  local nb_win = vim.fn.bufwinid(float.notebook)
  if place.file then
    local path = vim.fn.fnamemodify(place.file, ":p")
    if not vim.uv.fs_stat(path) then
      return ui.notify("There is no file " .. place.file, "WARN")
    end
    close(float)
    if nb_win ~= -1 then
      api.nvim_set_current_win(nb_win)
    end
    vim.cmd("normal! m'")
    vim.cmd.edit(vim.fn.fnameescape(path))
  else
    local st = notebook.bufs[float.notebook]
    local target
    for _, c in ipairs(st and cells.layout(float.notebook) or {}) do
      local cs = c.id and st.cells[c.id]
      target = cs and cs.count == place.cell and c or target
    end
    if not target then
      return ui.notify(("No cell has the number %d any more"):format(place.cell), "WARN")
    end
    close(float)
    if nb_win ~= -1 then
      api.nvim_set_current_win(nb_win)
    end
    vim.cmd("normal! m'")
    place.line = cells.row_of(target, place.line, place.code) + 1
  end
  api.nvim_win_set_cursor(0, { math.min(place.line, api.nvim_buf_line_count(0)), 0 })
  vim.cmd("normal! ^zv")
end

local function show_full(float, res)
  float.images, float.files = res.images, res.files
  local at_end = api.nvim_win_get_cursor(float.win)[1] == api.nvim_buf_line_count(float.buf)
  local lines = #res.lines > 0 and res.lines or { { { "no output yet", "UraynusFaint" } } }
  fill(float.buf, lines)
  local cs = (notebook.bufs[float.notebook] or { cells = {} }).cells[float.id] or {}
  local footer = {}
  if #res.images + #res.files > 0 then
    footer[#footer + 1] = "gx opens the picture"
    footer[1] = #res.images == 0 and "gx opens it in the browser" or footer[1]
  end
  footer[#footer + 1] = "q closes"
  api.nvim_win_set_config(float.win, {
    title = (" Output%s · %s "):format(cs.count and " of " .. cs.count or "", describe(cs)),
    footer = " " .. table.concat(footer, " · ") .. " ",
    footer_pos = "right",
  })
  if at_end then
    api.nvim_win_set_cursor(float.win, { #lines, 0 })
  end
end

--- The whole output of a cell; it follows a cell that runs.
---@param id string cell
function M.open(buf, id)
  local res = M.fetch(buf, id)
  if not res then
    return
  end
  local state = notebook.bufs[buf].cells[id].state
  local running = state == "running" or state == "queued"
  if not running and not has_text(res) then
    if #res.images + #res.files > 0 then
      return open_attachments(res, "Output")
    end
    return ui.notify("This cell has no output")
  end
  close(full)
  close(peek)
  local float = { buf = scratch("uraynus_output"), notebook = buf, id = id, images = {}, files = {} }
  local width = math.max(math.floor(vim.o.columns * 0.85), math.min(40, vim.o.columns - 4))
  local most = math.floor(vim.o.lines * 0.8)
  local height = running and most or math.max(math.min(#res.lines, most), 3)
  float.win = open_window(float.buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(math.floor((vim.o.lines - height) / 2) - 1, 0),
    col = math.floor((vim.o.columns - width) / 2) - 1,
    title = " Output ",
  })
  full = float
  if not running then
    -- a cursor on the last line follows: start at the top instead
    api.nvim_buf_set_lines(float.buf, 0, -1, false, { "", "" })
  end
  show_full(float, res)
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = float.buf, nowait = true, desc = desc })
  end
  local function quit() close(float) end
  local function go() follow(float) end
  map("q", quit, "Close")
  map("<Esc>", quit, "Close")
  map("<CR>", go, "Go to the code of this traceback line")
  map("gf", go, "Go to the code of this traceback line")
  map("gx", function() open_attachments(float, "Open") end, "Open the picture or web page")
end

-- ───────────────────────── code that is no cell ─────────────────────────

--- Below the code that was run, or above it where there is more room: never over it.
---@param wanted integer rows
---@return vim.api.keyset.win_config
local function place_for(float, parent, wanted)
  local count = api.nvim_buf_line_count(float.notebook) -- lines can be deleted while it runs
  local first = vim.fn.screenpos(parent, math.min(float.from + 1, count), 1).row
  local last = vim.fn.screenpos(parent, math.min(float.to + 1, count), 1).row
  local above, below = first - 3, vim.o.lines - vim.o.cmdheight - 1 - last - 2
  local up = first > 0 and wanted > below and above > below
  return {
    relative = "win",
    win = parent,
    bufpos = { up and float.from or float.to, 0 },
    anchor = up and "SW" or "NW",
    row = up and 0 or 1,
    col = 0,
    height = math.max(math.min(wanted, math.floor(vim.o.lines * 0.4), up and above or below), 1),
  }
end

local show_peek

--- Pictures in place of the lines that announce them, where the terminal can.
local function put_pictures(float, lines, list, cols)
  local images = require("uraynus.images")
  if images.protocol() ~= "kitty" then
    return -- block characters are in `lines` already; sixel can't be drawn in a window
  end
  for i = #list, 1, -1 do
    local picture = images.get(list[i], cols, math.floor(vim.o.lines * 0.4) - 1)
    images.load(picture, function()
      if is_open(float) then
        show_peek(float)
      end
    end)
    local at = list[i].line + 1
    table.remove(lines, at)
    for k, row in ipairs(images.rows(picture)) do
      table.insert(lines, at + k - 1, row)
    end
  end
end

function show_peek(float)
  local parent = vim.fn.bufwinid(float.notebook)
  if parent == -1 then
    return
  end
  local cs = notebook.bufs[float.notebook].cells[M.SELECTION]
  local r = cs.rendered or {}
  local lines = vim.deepcopy(r.lines or {})
  local room = api.nvim_win_get_width(parent) - 10
  put_pictures(float, lines, r.images or {}, room - 2)
  if #lines == 0 then
    lines = { { { cs.state == "done" and "no output" or "…", "UraynusFaint" } } }
  end
  fill(float.buf, lines)
  local title = " " .. describe(cs) .. " "
  local width = api.nvim_strwidth(title)
  for _, line in ipairs(api.nvim_buf_get_lines(float.buf, 0, -1, false)) do
    width = math.max(width, api.nvim_strwidth(line))
  end
  width = math.max(math.min(width + 2, room), 12)
  api.nvim_win_set_width(float.win, width)
  local place = place_for(float, parent, api.nvim_win_text_height(float.win, {}).all)
  local hl = cs.state == "error" and not output.was_stopped(cs) and "UraynusPromptError" or "UraynusQuiet"
  place.width, place.title = width, { { title, hl } }
  api.nvim_win_set_config(float.win, place)
  local following = cs.state == "running"
  api.nvim_win_set_cursor(float.win, { following and #lines or 1, 0 })
end

--- Show what the code in these rows says. It goes away with the next move of the cursor, once
--- the code is done.
function M.peek(buf, from, to)
  close(peek)
  local float = { buf = scratch("uraynus_output"), notebook = buf, id = M.SELECTION, from = from, to = to }
  float.win = open_window(float.buf, false, {
    relative = "win",
    bufpos = { to, 0 },
    width = 20,
    height = 1,
    zindex = 45,
  })
  peek = float
  show_peek(float)
  local group = api.nvim_create_augroup("uraynus.peek", {})
  local tick = api.nvim_buf_get_changedtick(buf)
  local at = api.nvim_win_get_cursor(0)
  local function leave()
    local cs = (notebook.bufs[buf] or { cells = {} }).cells[M.SELECTION] or {}
    local moved = api.nvim_get_current_buf() ~= buf
      or tick ~= api.nvim_buf_get_changedtick(buf)
      or not vim.deep_equal(at, api.nvim_win_get_cursor(0))
    if api.nvim_get_current_win() == float.win then
      return
    elseif not is_open(float) or moved and cs.state ~= "running" and cs.state ~= "queued" then
      close(float)
      api.nvim_create_augroup("uraynus.peek", {})
    end
  end
  api.nvim_create_autocmd({ "CursorMoved", "InsertEnter", "WinEnter", "BufEnter" }, { group = group, callback = leave })
  api.nvim_create_autocmd("BufWinLeave", {
    group = group,
    buffer = buf,
    callback = function() close(float) end,
  })
end

--- The notebook whose selection is on screen now, for `<leader>jo`.
function M.peeking(buf)
  return is_open(peek) and peek.notebook == buf
end

-- ───────────────────────────── following ─────────────────────────────

--- A cell's output or state changed.
function M.changed(buf, id)
  if is_open(peek) and peek.notebook == buf and id == M.SELECTION then
    show_peek(peek)
  end
  local float = full
  if not is_open(float) or float.notebook ~= buf or float.id ~= id or float.pending then
    return
  end
  -- getting all of a long output takes longer than drawing its end
  float.pending = true
  vim.defer_fn(function()
    float.pending = nil
    if is_open(float) and notebook.bufs[buf] then
      local res = notebook.call(buf, "output_text", { cell = id })
      if res then
        show_full(float, res)
      end
    end
  end, 100 + math.floor(#api.nvim_buf_get_lines(float.buf, 0, -1, false) / 50))
end

return M
