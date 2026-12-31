-- The left side of the cell boxes, in 'statuscolumn': ┃ ▶
--
-- It isn't text and it isn't in the text: the cursor can't enter it, every wrapped line and
-- foreign virtual line gets it, and the columns of the code are the real ones. The user's
-- own status column (line numbers, signs, folds) is kept in front of it.
local box = require("uraynus.box")
local cells = require("uraynus.cells")

local M = {}

local api = vim.api

M.EXPR = "%!v:lua.require'uraynus.column'.render()"
M.WIDTH = 6

local BLANK = (" "):rep(M.WIDTH)

--- What the window would show without us, as a status column format.
local function user_column(win, format)
  if vim.startswith(format, "%!") then
    local ok, text = pcall(api.nvim_eval, format:sub(3))
    return ok and text or ""
  elseif format ~= "" then
    return format
  end
  local w = vim.wo[win]
  local numbers = (w.number or w.relativenumber) and ("%%=%%%dl "):format(w.numberwidth - 1)
  return "%C%s" .. (numbers or "")
end

--- Chunks as text for 'statuscolumn'.
local function format(chunks)
  local out = {}
  for i, chunk in ipairs(chunks) do
    out[i] = ("%%#%s#%s"):format(chunk[2], chunk[1])
  end
  return table.concat(out) .. "%*"
end

local function box_part(view, st, row, virtnum)
  local c = cells.drawn_at(st, row)
  local virtual = virtnum < 0
  if c and row == c.row and view.folded[c] == "all" then
    return virtual and BLANK or "%#UraynusFaint#  ▸%*" .. (" "):rep(M.WIDTH - 2 - api.nvim_strwidth("▸"))
  elseif not c or c.kind ~= "code" then
    return BLANK
  end
  if row == c.row and virtnum == 0 then
    return format(box.top_left(view, c))
  elseif row == view:separator(c) then
    return virtual and BLANK or format(box.bottom_left(view, c))
  elseif virtual and row == c.last then
    return BLANK -- below the bottom edge
  end
  return format(box.side(view, c, row == c.first and virtnum == 0))
end

function M.render()
  local win = vim.g.statusline_winid
  local view = require("uraynus.view").views[win]
  local user = user_column(win, view and view.user_column or vim.go.statuscolumn)
  local st = view and require("uraynus.notebook").bufs[api.nvim_win_get_buf(win)]
  if not st then
    return user
  end
  if not user:find("%=", 1, true) then
    user = user .. "%=" -- ours stays at the right, next to the text
  end
  local row = vim.v.lnum - 1
  if vim.v.virtnum >= 0 then
    -- Neovim before 0.13 names the line before when the window starts with virtual lines
    row = math.max(row, view.top or 0)
  end
  return user .. box_part(view, st, row, vim.v.virtnum)
end

return M
