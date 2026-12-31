-- Pictures by sixel, for terminals like foot.
--
-- Neovim knows nothing of sixels, but it does know what it put on the screen. A picture is a
-- block of blanks there, each row in a colour that says which picture and which row it is.
-- That makes everything else follow:
-- * where another row or text comes, Neovim writes to the terminal, which erases what was
--   painted there;
-- * after each redraw the screen itself tells where which row has to be painted, so
--   scrolling, folds, splits and cut off pictures need no code of their own.
-- Only when text is about to move, the paint is wiped off first: Neovim lets the terminal
-- scroll a part of the screen, and foot then moves the pictures outside of it too.
-- All this is sent in one go with Neovim's own drawing, so nothing flickers.
local rpc = require("uraynus.rpc")
local terminal = require("uraynus.terminal")

local M = {}

local api = vim.api

local MARK = 0xA00000 -- a row's "special" colour (that of underlines, which blanks don't have)

local slots = {} ---@type table<integer, uraynus.Picture> 0 … 4095
---@type table<integer, {place: string, rows: table<integer, uraynus.Paint>, height: integer, pictures?: boolean}> by window
local painted = {}

---@class uraynus.Paint one screen row of a picture
---@field picture uraynus.Picture
---@field col integer where it starts
---@field what string
---@field spans integer[][] columns {from, to}
---@field background? integer

-- A screen full of plots is 100 KB and more, each time it scrolls. Over ssh the terminal can
-- fall behind, and what is typed would wait for all of that. So after every painting it is
-- asked for an answer: nothing is painted before that comes, and when it takes long, only
-- when the screen has been still for a moment.
local SLOW, STILL = 100, 150 -- milliseconds
local behind = false -- no answer yet
local slow = false -- the last one took long
local still = assert(vim.uv.new_timer())

local paint ---@type fun(later?: boolean)
local waiting = false -- to paint later, when Neovim has written everything or the screen is still

local function pixels(cells, size)
  return math.floor(cells * size + 0.5)
end

local stored = false -- the terminal has our colours stored

--- Write without moving the cursor or changing the colours Neovim has set.
local function send(parts)
  if #parts > 0 then
    stored = true
    terminal.send("\0277" .. table.concat(parts) .. "\0278")
  end
end

--- A highlight group for each row.
function M.group(picture)
  if not picture.slot then
    local slot = 0
    while slots[slot] do
      slot = slot + 1
    end
    slots[slot], picture.slot = picture, slot
  end
  local groups = {}
  for row = 1, picture.rows do
    groups[row] = ("UraynusSixel%d_%d"):format(picture.slot, row)
    api.nvim_set_hl(0, groups[row], { sp = MARK + picture.slot * 256 + row })
  end
  return groups
end

function M.row(picture)
  return (" "):rep(picture.cols)
end

function M.request()
  return { strip = pixels(1, terminal.cell().height), bg = require("uraynus.ui").page.bg }
end

function M.receive(picture, answer, free)
  picture.strips, picture.parts = answer.strips, {}
  vim.schedule(paint)
  free() -- painting waits for the terminal by itself
end

function M.forget(picture)
  if picture.slot then
    slots[picture.slot] = nil
  end
end

--- The picture and its row that Neovim shows at a place (0-based), if any, and the colours.
---@param grid integer 1: the screen, without floating windows. Those have a grid of their own
local function at(grid, row, col)
  local cell = api.nvim__inspect_cell(grid, row, col)
  local special = cell[2] and cell[2].special
  if special and special > MARK and special < MARK + 0x100000 then
    local slot, n = math.floor((special - MARK) / 256), special % 256
    return slots[slot], n, cell[2].background, cell[2].foreground
  end
end

local grids = {} ---@type table<integer, integer> of floating windows

--- The grid of a floating window with a picture in it. Neovim doesn't tell which it is, but it
--- has given out about as many numbers for grids as for windows.
---@param info vim.fn.getwininfo.ret.item
---@param col integer where pictures start in it
---@return integer?
local function grid_of(info, col)
  local function has_picture(grid)
    for row = 0, info.height do
      if at(grid, row, col) then
        return true
      end
    end
  end
  local known = grids[info.winid]
  if known and pcall(at, known, 0, 0) then
    return known
  end
  for grid = 2, info.winid - 1000 + 20 do
    local ok, found = pcall(has_picture, grid)
    if ok and found then
      grids[info.winid] = grid
      return grid
    end
  end
end

--- Go to a place and erase what was painted there: an earlier picture may shine through.
local function wipe(row, col, count, background)
  local bg = background or tonumber(require("uraynus.ui").page.bg:sub(2), 16)
  local r, g, b = math.floor(bg / 65536), math.floor(bg / 256) % 256, bg % 256
  return ("\27[%d;%dH\27[0;48;2;%d;%d;%dm\27[%dX"):format(row + 1, col + 1, r, g, b, count)
end

--- How high a window is: a notebook can be in a floating one itself (zen mode).
local function height_of(win)
  local cfg = api.nvim_win_get_config(win)
  return cfg.relative ~= "" and cfg.zindex or 0
end

--- The rectangles that floating windows above a height and the completion menu cover.
local function covers(height)
  local out = {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local cfg = api.nvim_win_get_config(win)
    if height_of(win) > height and not cfg.hide then
      local pos = api.nvim_win_get_position(win)
      local edge = cfg.border and cfg.border ~= "none" and 2 or 0
      out[#out + 1] = {
        top = pos[1],
        left = pos[2],
        bottom = pos[1] + api.nvim_win_get_height(win) + edge,
        right = pos[2] + api.nvim_win_get_width(win) + edge,
      }
    end
  end
  local menu = vim.fn.pum_getpos()
  if menu.row then
    local right = menu.col + menu.width + (menu.scrollbar and 1 or 0)
    out[#out + 1] = { top = menu.row, left = math.max(menu.col - 1, 0), bottom = menu.row + menu.height, right = right }
  end
  return out
end

--- What is left of columns from … to in a screen row.
local function uncovered(row, from, to, rects)
  local spans = { { from, to } }
  for _, r in ipairs(rects) do
    if row >= r.top and row < r.bottom then
      local left = {}
      for _, s in ipairs(spans) do
        if s[1] < r.left then
          left[#left + 1] = { s[1], math.min(s[2], r.left) }
        end
        if s[2] > r.right then
          left[#left + 1] = { math.max(s[1], r.right), s[2] }
        end
      end
      spans = left
    end
  end
  return spans
end

--- The sixels of a row for columns from … to of the picture, or nil while they are made.
local function strip(picture, row, from, to)
  if from == 0 and to == picture.cols then
    return picture.strips[row]
  end
  local key = from .. "-" .. to
  local part = picture.parts[key]
  if part == nil then
    if vim.tbl_count(picture.parts) > 20 then
      picture.parts = {}
    end
    picture.parts[key] = false
    local cell = terminal.cell()
    local params = vim.tbl_extend("error", M.request(), {
      path = picture.path,
      width = picture.width,
      height = picture.height,
      from = pixels(from, cell.width),
      to = pixels(to, cell.width),
    })
    rpc.request("for_terminal", params, function(_, answer)
      picture.parts[key] = answer and answer.strips
      vim.schedule(paint)
    end)
  end
  return part and part[row]
end

--- Paint what isn't on the screen yet.
---@param later? boolean only note what isn't there any more
function paint(later)
  later = later or behind or waiting
  local parts = {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local old = painted[win]
    if old then
      local rects
      local info = vim.fn.getwininfo(win)[1]
      local col = info.wincol - 1 + info.textoff -- where all pictures start
      local grid, top, left = 1, 0, 0
      if old.height > 0 then
        local pos = api.nvim_win_get_position(win)
        top, left = pos[1], pos[2]
        grid = old.pictures and grid_of(info, col - left)
      end
      local right = info.wincol - 1 + info.width
      local rows = {}
      for row = info.winrow - 1, info.winrow + info.height - 1 do
        local picture, n, background, foreground
        if grid then
          picture, n, background, foreground = at(grid, row - top, col - left)
        end
        if picture and picture.strips then
          rects = rects or covers(old.height)
          local spans = uncovered(row, col, math.min(col + picture.cols, right), rects)
          -- Neovim writes the blanks again when their colours change (another window is entered)
          local what, data = { picture.id, n, tostring(background), tostring(foreground) }, {}
          for _, span in ipairs(spans) do
            local from, to = span[1] - col, span[2] - col
            local sixels = strip(picture, n, from, to)
            if sixels then
              what[#what + 1] = ("%d-%d"):format(span[1], span[2])
              data[#data + 1] = wipe(row, span[1], to - from, background) .. sixels
            end
          end
          local new = { picture = picture, col = col, what = table.concat(what, " "), spans = spans, background = background }
          if old.rows[row] and old.rows[row].what == new.what then
            rows[row] = new
          elseif not later then
            rows[row] = new
            vim.list_extend(parts, data)
          end
        end
      end
      old.rows = rows
    end
  end
  send(parts)
  if #parts > 0 then
    behind = true
    terminal.when_done(function(took)
      behind, slow = false, took > SLOW
      paint()
    end)
  end
end

--- Take the paint off.
local function clean()
  local parts = {}
  for _, p in pairs(painted) do
    local rects = covers(p.height)
    for row, paint in pairs(p.rows) do
      for _, span in ipairs(paint.spans) do
        -- not what came on top since then
        for _, part in ipairs(uncovered(row, span[1], span[2], rects)) do
          parts[#parts + 1] = wipe(row, part[1], part[2] - part[1], paint.background)
        end
      end
    end
  end
  painted = {}
  send(parts)
end

local function is_blank()
  for row = 0, vim.o.lines - 1 do
    for col = 0, vim.o.columns - 1 do
      if vim.trim(api.nvim__inspect_cell(1, row, col)[1] or "") ~= "" then
        return false
      end
    end
  end
  return true
end

--- Is the screen empty? Before Neovim draws all of it anew it clears it (`:mode`, <C-l>, a new
--- size), and the terminal has cleared it too when we get to paint.
local function was_cleared()
  for _, p in pairs(painted) do
    local row, paint = next(p.rows)
    if row and p.height == 0 then
      return at(1, row, paint.col) ~= paint.picture
    elseif row then
      return is_blank() -- a floating window keeps what was in it
    end
  end
  return false
end

--- Neovim is about to draw.
---@param places table<integer, string> for each window, something that changes when its text
---  or pictures are going to be elsewhere
function M.before(places)
  if was_cleared() then
    painted = {}
    return
  end
  for win, p in pairs(painted) do
    if places[win] ~= p.place then
      return clean()
    end
  end
end

--- Neovim has drawn, and is about to send it to the terminal.
---@param places table<integer, string> see `before`
---@param narrow boolean there are windows next to each other
---@param pictures table<integer, boolean> the windows that show pictures
function M.after(places, narrow, pictures)
  for win, place in pairs(places) do
    local rows = painted[win] and painted[win].rows or {}
    painted[win] = { place = place, rows = rows, height = height_of(win), pictures = pictures[win] }
  end
  -- Without margins at the left and right the terminal can't scroll a window next to others:
  -- Neovim writes its text again, after everything else, and that would erase the paint.
  paint(narrow or slow)
  if slow then
    waiting = true
    still:start(STILL, 0, vim.schedule_wrap(function()
      waiting = false
      paint()
    end))
  elseif narrow and not waiting then
    waiting = true
    vim.schedule(function()
      require("uraynus.ui").redraw({ flush = true })
      waiting = false
      paint()
    end)
  end
end

--- Messages and long command lines scroll the screen too, at the bottom and without a sign.
local group = api.nvim_create_augroup("uraynus.sixel", {})
api.nvim_create_autocmd({ "CmdlineLeave", "ModeChanged" }, {
  group = group,
  callback = function(ev)
    local scrolled = vim.startswith(ev.match, "r")
    if ev.event == "CmdlineLeave" then
      scrolled = #vim.fn.getcmdline() >= vim.o.columns - 1
    end
    if scrolled and next(painted) then
      vim.schedule(vim.cmd.mode) -- draw everything again
    end
  end,
})

--- Back to the shell, which gets the colours that were stored last.
api.nvim_create_autocmd({ "VimSuspend", "VimLeavePre" }, {
  group = group,
  callback = function()
    if stored then
      terminal.send("\27[0m\0277")
    end
  end,
})

return M
