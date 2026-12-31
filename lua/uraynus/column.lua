-- The left side of the cell boxes, in 'statuscolumn': ┃ ▶ ┃
--
-- It isn't text and it isn't in the text: the cursor can't enter it, every wrapped line and
-- foreign virtual line gets it, and the columns of the code are the real ones. The user's
-- own status column (line numbers, signs, folds) is kept in front of it.
local cells = require("uraynus.cells")

local M = {}

local api = vim.api

M.EXPR = "%!v:lua.require'uraynus.column'.render()"
M.WIDTH = 6

local BLANK = (" "):rep(M.WIDTH)
local FOLDED = "%#UraynusFaint#  ▸%*   "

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

local function box_part(view, st, row, virtual)
  local c = cells.drawn_at(st, row)
  if c and row == c.row and view.folded[c] == "all" then
    return virtual and BLANK or FOLDED
  elseif not c or c.kind ~= "code" then
    return BLANK
  end
  local bottom = view:bottom(c)
  if row > bottom or (virtual and row == bottom) then
    return BLANK
  end
  local b, border = view:box(c)
  if row == c.row and not virtual then
    local label = #view:label(c) > 0
    return ("%%#%s#%s%s"):format(border, b.tl .. b.h:rep(3) .. b.td, label and " " or b.h)
  end
  local button, hl = "   ", "UraynusStrip"
  if row == c.first and vim.v.virtnum == 0 then
    button, hl = view:button(c)
  end
  return ("%%#%s#%s%%#%s#%s%%#%s#%s%%* "):format(border, b.v, hl, button, border, b.v)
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
  return user .. box_part(view, st, vim.v.lnum - 1, vim.v.virtnum < 0)
end

return M
