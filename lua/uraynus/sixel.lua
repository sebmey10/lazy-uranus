-- Pictures by sixel, for terminals like foot.
--
-- Neovim knows nothing of sixels, but it does know what it put on the screen. A picture is a
-- block of blanks there, each row in a colour that says which picture and which row it is.
-- That makes everything else follow:
-- * whenever such a row moves, Neovim writes blanks to the terminal, which erases what was
--   painted there;
-- * after each redraw the screen itself tells where which row has to be painted, so
--   scrolling, folds, splits and cut off pictures need no code of their own.
-- The paint is sent in the same go as Neovim's own drawing, so nothing flickers.
local rpc = require("uraynus.rpc")
local terminal = require("uraynus.terminal")

local M = {}

local api = vim.api

local MARK = 0xA00000 -- a row's "special" colour (that of underlines, which blanks don't have)

local slots = {} ---@type table<integer, uraynus.Picture> 0 … 4095
local painted = {} ---@type table<integer, string> screen row → what was painted there

local function pixels(cells, size)
  return math.floor(cells * size + 0.5)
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

function M.receive(picture, answer)
  picture.strips, picture.parts = answer.strips, {}
  vim.schedule(function()
    M.paint()
  end)
end

function M.forget(picture)
  if picture.slot then
    slots[picture.slot] = nil
  end
end

--- The picture and its row that Neovim shows at a place (0-based), if any.
local function at(row, col)
  local cell = api.nvim__inspect_cell(1, row, col)
  local special = cell[2] and cell[2].special
  if special and special > MARK and special < MARK + 0x100000 then
    local slot, n = math.floor((special - MARK) / 256), special % 256
    return slots[slot], n
  end
end

--- The rectangles that floating windows and the completion menu cover.
local function covers()
  local out = {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local cfg = api.nvim_win_get_config(win)
    if cfg.relative ~= "" and not cfg.hide then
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
      vim.schedule(function()
        M.paint()
      end)
    end)
  end
  return part and part[row]
end

--- Paint what isn't on the screen yet.
---@param again? boolean the terminal may have lost everything
function M.paint(again)
  if again then
    painted = {}
  end
  local wanted, out, rects = {}, {}, nil
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    if vim.b[api.nvim_win_get_buf(win)].uraynus and api.nvim_win_get_config(win).relative == "" then
      local info = vim.fn.getwininfo(win)[1]
      local col = info.wincol - 1 + info.textoff -- where all pictures start
      for row = info.winrow - 1, info.winrow + info.height - 1 do
        local picture, n = at(row, col)
        if picture and picture.strips then
          rects = rects or covers()
          local right = math.min(col + picture.cols, info.wincol - 1 + info.width)
          for _, span in ipairs(uncovered(row, col, right, rects)) do
            local from, to = span[1] - col, span[2] - col
            local what = ("%d:%d:%d-%d "):format(picture.id, n, from, to)
            local data = strip(picture, n, from, to)
            if data then
              wanted[row] = (wanted[row] or "") .. col .. "+" .. what
              out[#out + 1] = { row, ("\27[%d;%dH"):format(row + 1, span[1] + 1) .. data }
            end
          end
        end
      end
    end
  end
  local parts = {}
  for _, o in ipairs(out) do
    if painted[o[1]] ~= wanted[o[1]] then
      parts[#parts + 1] = o[2]
    end
  end
  painted = wanted
  if #parts > 0 then
    terminal.send("\0277" .. table.concat(parts) .. "\0278")
  end
end

--- Neovim has drawn, and is about to send it to the terminal.
---@param everything boolean it may have sent all of the screen again
---@param narrow boolean there are windows next to each other
function M.redrawn(everything, narrow)
  if narrow then
    -- Without margins at the left and right the terminal can't scroll such a window: Neovim
    -- writes its text again, after everything else, and that would erase the paint.
    vim.schedule(function()
      M.paint(everything)
    end)
  else
    M.paint(everything)
  end
end

return M
