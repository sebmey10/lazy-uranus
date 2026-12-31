-- Typing in text cells. Their lines are comments in the buffer; this keeps the comment sign
-- out of the way: the cursor doesn't enter it, new and pasted lines get it, lists go on.
local cells = require("uraynus.cells")

local M = {}

local api = vim.api

--- The start of a list item or quote. Wrapped rows and formatted lines (gw) are lined up with
--- the text behind it. Vim looks for it with the comment sign in front, and without.
local ITEM = [[\s*\%(>\s*\)*\%([-*+]\s\+\%(\[[ xX]\]\s\+\)\?\|\d\+[.)]\s\+\)\?]]

local function state(buf)
  return require("uraynus.notebook").bufs[buf]
end

---@return uraynus.Cell? the text cell a row is in
local function text_cell(buf, row)
  local c = cells.cell_at(buf, row)
  return c and c.kind == "markdown" and row >= c.first and c or nil
end

local function line_at(buf, row)
  return api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

--- Bytes of the comment sign and the blank after it.
local function sign_width(st, line)
  if not vim.startswith(line, st.comment) then
    return 0
  end
  return #st.comment + (line:sub(#st.comment + 1, #st.comment + 1) == " " and 1 or 0)
end

--- Keep the cursor behind the comment sign, which isn't shown.
local function push_cursor(st, buf)
  local row, col = unpack(api.nvim_win_get_cursor(0))
  if col > #st.comment + 1 or not require("uraynus.config").conceal_markdown or not text_cell(buf, row - 1) then
    return
  end
  local width = sign_width(st, line_at(buf, row - 1))
  if col < width then
    local view = vim.fn.winsaveview()
    vim.fn.winrestview({ col = width, curswant = view.curswant }) -- j and k keep their column
  end
end

--- What the next line of a list or quote starts with, "" when the list ends here (an empty
--- item), nil outside of lists.
local function continued(text)
  text = text .. " " -- Vim takes the blanks off an empty item
  local quote, rest = text:match("^([%s>]*>%s?)(.*)$")
  rest = rest or text
  local indent, bullet, gap, item = rest:match("^(%s*)([-*+])(%s+)(.*)$")
  if not bullet then
    local number, dot
    indent, number, dot, gap, item = rest:match("^(%s*)(%d+)([.)])(%s+)(.*)$")
    bullet = number and tonumber(number) + 1 .. dot
  end
  if not bullet then
    return quote and (rest:find("%S") and quote or "") or nil
  end
  local box, task = item:match("^(%[[ xX]%]%s+)(.*)$")
  if not (task or item):find("%S") then
    return ""
  end
  return (quote or "") .. indent .. bullet .. gap .. (box and "[ ] " or "")
end

--- After <CR> in a list item: start the next one.
local function go_on(st, buf)
  local row, col = unpack(api.nvim_win_get_cursor(0))
  row = row - 1
  local line = line_at(buf, row)
  local width = sign_width(st, line)
  if col > width or not text_cell(buf, row - 1) then
    return -- not just begun
  end
  local above = line_at(buf, row - 1)
  local start = continued(above:sub(sign_width(st, above) + 1))
  if start == nil and width > 0 then
    return
  end
  local sign, rest = st.comment .. " ", line:sub(width + 1)
  if start == "" and rest == "" then
    -- <CR> on an empty item ends the list
    api.nvim_buf_set_lines(buf, row - 1, row + 1, false, { sign })
    api.nvim_win_set_cursor(0, { row, #sign })
  else
    sign = sign .. (start or "")
    api.nvim_buf_set_lines(buf, row, row + 1, false, { sign .. rest })
    api.nvim_win_set_cursor(0, { row + 1, #sign })
  end
end

--- Lines that came into a text cell without a comment sign (pasted from elsewhere).
local function add_signs(st, buf, first, last)
  local c = first < last and text_cell(buf, first) and text_cell(buf, last - 1)
  if not c or c ~= text_cell(buf, first) then
    return
  end
  local lines = api.nvim_buf_get_lines(buf, first, last, false)
  local missing = false
  for _, line in ipairs(lines) do
    missing = missing or line:find("%S") ~= nil and sign_width(st, line) == 0
  end
  if not missing then
    return
  end
  for i, line in ipairs(lines) do
    lines[i] = (st.comment .. " " .. line):gsub("%s+$", "")
  end
  pcall(vim.cmd.undojoin)
  api.nvim_buf_set_lines(buf, first, last, false, lines)
  if api.nvim_get_mode().mode == "i" then
    api.nvim_win_set_cursor(0, { last, #lines[#lines] }) -- behind what was pasted
  end
end

local own_options = {} ---@type table<integer, {formatoptions: string, comments: string, place: string, set: string}>

--- New lines are comments in a text cell, and must not be after a code cell's `# %%` line,
--- which is a comment itself (LazyVim has `r` and `o` in 'formatoptions'). Vim only has these
--- options by buffer, so they follow the cursor.
---@param place "text"|"edge"|"code" what the cursor is in
local function use_options(st, buf, place)
  local bo, own = vim.bo[buf], own_options[buf]
  if own and bo.formatoptions ~= own.set then
    own, own_options[buf] = nil, nil -- somebody else set them meanwhile: these are the user's
  end
  if place == (own and own.place or "code") then
    return
  end
  if own then
    bo.formatoptions, bo.comments = own.formatoptions, own.comments
    own_options[buf] = nil
  end
  if place == "code" then
    return
  end
  own_options[buf] = { formatoptions = bo.formatoptions, comments = bo.comments, place = place }
  if place == "edge" then
    bo.formatoptions = bo.formatoptions:gsub("[ro]", "")
  else
    -- gw knows lists; text isn't broken while it is typed
    bo.formatoptions = bo.formatoptions:gsub("[ronqtc]", "") .. "ronq"
    bo.comments = ("n:%s,n:>"):format(st.comment)
  end
  own_options[buf].set = bo.formatoptions
end

local function place_of(buf, row)
  local c = cells.cell_at(buf, row)
  if c and c.kind == "code" and c.row == row then
    return "edge"
  end
  return text_cell(buf, row) and "text" or "code"
end

--- Set the options for where the cursor is.
---@param place? "code" before the buffer is read again: filetype plugins see the user's own
function M.set_options(buf, place)
  local st = state(buf)
  if st and api.nvim_get_current_buf() == buf then
    use_options(st, buf, place or place_of(buf, api.nvim_win_get_cursor(0)[1] - 1))
  end
end

--- Follow a notebook buffer.
function M.setup(buf)
  local group = api.nvim_create_augroup("uraynus.prose." .. buf, {})
  local added ---@type {first: integer, last: integer, seq: integer}?
  local function on(events, callback)
    api.nvim_create_autocmd(events, {
      group = group,
      buffer = buf,
      callback = function()
        local st = state(buf)
        if st and vim.bo[buf].modifiable then
          callback(st)
        end
      end,
    })
  end
  local comment = vim.fn.escape(state(buf).comment, [[\/.*$^~[]])
  vim.bo[buf].formatlistpat = ([[^\%%(%s\s\zs\)\?%s]]):format(comment, ITEM)
  api.nvim_buf_attach(buf, false, {
    on_lines = function(_, _, _, first, last, new_last)
      if not state(buf) then
        return true
      end
      added = new_last > last and { first = first + (last > first and 1 or 0), last = new_last } or nil
    end,
  })
  on({ "CursorMoved", "CursorMovedI", "InsertEnter", "BufEnter" }, function(st)
    if api.nvim_get_current_buf() ~= buf then
      return
    end
    M.set_options(buf)
    if not api.nvim_get_mode().mode:find("^[vV\22no]") or api.nvim_get_mode().mode == "n" then
      push_cursor(st, buf)
    end
  end)
  on({ "TextChanged", "TextChangedI" }, function(st)
    local new = added
    added = nil
    if not new then
      return
    end
    local tree = vim.fn.undotree()
    if tree.seq_cur < tree.seq_last then
      return -- it came back by undo
    end
    if api.nvim_get_mode().mode == "i" and new.last - new.first == 1 then
      go_on(st, buf)
    else
      add_signs(st, buf, new.first, new.last)
    end
  end)
end

return M
