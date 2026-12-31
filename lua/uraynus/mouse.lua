-- What a click in a notebook hits: the button column, the buttons on the edges, the ▾ in
-- front of an output. Everything else is a normal click.
local api = vim.api
local actions = require("uraynus.actions")
local cells = require("uraynus.cells")
local column = require("uraynus.column")
local kernel = require("uraynus.kernel")

local M = {}

--- First and last screen row of a buffer line, or nil when it isn't on screen.
local function screen_rows(view, row)
  local text = api.nvim_buf_get_lines(view.buf, row, row + 1, false)[1] or ""
  local first = vim.fn.screenpos(view.win, row + 1, 1).row
  local last = vim.fn.screenpos(view.win, row + 1, math.max(#text, 1)).row
  if last > 0 then
    return first > 0 and first or last, last
  end
end

--- Neovim reports a click on a virtual line as one on the real line after it (or on the
--- last line of the buffer).
---@return integer row the buffer line that was hit, or that the virtual line hangs on
---@return integer? n which virtual line below that one
local function resolve(view, pos)
  local row = pos.line - 1
  local first, last = screen_rows(view, row)
  if last and pos.screenrow > last then
    return row, pos.screenrow - last
  elseif not first or pos.screenrow >= first or row == 0 then
    return row
  end
  local above = vim.fn.foldclosed(row) -- the line before may be the end of a closed fold
  above = above > 0 and above - 1 or row - 1
  local _, bottom = screen_rows(view, above)
  if not bottom then
    -- scrolled so far that only its virtual lines show: count from the line after them
    local total = api.nvim_win_text_height(view.win, { start_row = row, end_row = row }).fill
    return above, total - (first - pos.screenrow) + 1
  end
  return above, pos.screenrow - bottom
end

local function button_at(spots, col)
  for _, s in ipairs(spots) do
    if col >= s.s and col < s.e then
      return s.name
    end
  end
end

--- What is there to press at this place?
---@param view uraynus.View
---@return fun()? press
---@return boolean? every also for the second click of a double click
local function target(view, pos)
  local row, n = resolve(view, pos)
  local c = cells.cell_at(view.buf, row)
  if not c then
    return nil
  end
  local textoff = vim.fn.getwininfo(view.win)[1].textoff
  local col = pos.wincol - textoff - 1 -- column of the text area
  local in_column = col < 0 and col >= -column.WIDTH
  local bottom = view:bottom(c)
  local part = n and (view.parts[c] or {})[n - (c.kind ~= "code" and view:rules_below(c) or 0)]
  local function select()
    api.nvim_win_set_cursor(view.win, { math.min(c.first, api.nvim_buf_line_count(view.buf) - 1) + 1, 0 })
  end
  local function add(kind)
    return function()
      select()
      actions.insert("below", kind)
      vim.cmd("startinsert!")
    end
  end

  if n and (row ~= bottom and not view.folded[c] or not part) then
    return nil -- a virtual line of another plugin
  end
  if in_column and c.kind == "code" and (part == "body" or part == "edge" or not n and row <= bottom) then
    return function()
      local state = view:state_of(c).state
      select()
      if state == "running" or state == "queued" then
        kernel.interrupt()
      else
        actions.run("cell")
      end
    end
  elseif in_column and part == "fold" then
    return function()
      actions.toggle_output(c)
    end, true
  elseif row == c.row and not n then
    local _, spots = view:actions(c)
    local name = button_at(spots, col)
    return name
      and function()
        select()
        if name == "delete" then
          actions.delete()
        else
          actions.run(name)
        end
      end
  elseif part == "bar" or not n and row == view:bar_row(c) then
    local _, spots = view:insert_bar()
    local kind = button_at(spots, col)
    if kind then
      return add(kind)
    end
    return n and function() end
  elseif part == "body" then
    return function() -- an empty box without a line to type on: make one
      api.nvim_buf_set_lines(view.buf, c.row + 1, c.row + 1, false, { "" })
      api.nvim_win_set_cursor(view.win, { c.row + 2, 0 })
      vim.cmd("startinsert")
    end
  elseif part then
    return function() -- outputs aren't text; a click selects their cell
      if screen_rows(view, bottom) then
        api.nvim_win_set_cursor(view.win, { bottom + 1, 0 })
      end
    end
  end
end

local function press_at(pos, first)
  local view = require("uraynus.view").views[pos.winid]
  if not view or pos.line == 0 then
    return false
  end
  local press, every = target(view, pos)
  if not press then
    return false
  end
  api.nvim_set_current_win(pos.winid)
  if api.nvim_get_mode().mode:find("^[vV\22]") then
    vim.cmd("normal! \27")
  end
  if first or every then
    press() -- else the second half of a double click: the first click did it
  end
  return true
end

---@param key string the click, passed on when there is nothing to press
function M.click(key)
  if not press_at(vim.fn.getmousepos(), key == "<LeftMouse>") then
    api.nvim_feedkeys(vim.keycode(key), "n", false)
  end
end

--- A click on the left column while another window has the focus: the keys of the notebook
--- don't apply there.
function M.column_click(_, clicks, button)
  if button == "l" and require("uraynus.config").mouse then
    local pos = vim.fn.getmousepos()
    vim.schedule(function()
      press_at(pos, clicks == 1)
    end)
  end
end

return M
