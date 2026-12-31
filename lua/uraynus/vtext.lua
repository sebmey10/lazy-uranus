-- Virtual text is a list of {text, highlight}. How wide such a list is, and how to cut it.
local M = {}

local width_of = vim.api.nvim_strwidth

--- Screen columns of a list of chunks.
function M.width(chunks)
  local total = 0
  for _, chunk in ipairs(chunks) do
    total = total + width_of(chunk[1])
  end
  return total
end

--- As many characters from the start of `text` as fit in `width` columns, and the rest.
--- (Not `strcharpart` alone: a wide character takes two columns.)
---@param least? integer characters to take even when they don't fit
---@return string head, string rest
function M.split(text, width, least)
  local n = math.max(width, least or 0)
  local head = vim.fn.strcharpart(text, 0, n)
  while width_of(head) > width and n > (least or 0) do
    n = n - 1
    head = vim.fn.strcharpart(text, 0, n)
  end
  return head, text:sub(#head + 1)
end

--- The chunks in at most `width` columns, with "…" where they were cut.
function M.cut(chunks, width)
  if M.width(chunks) <= width then
    return chunks
  end
  local out, room = {}, width - 1
  for _, chunk in ipairs(chunks) do
    local w = width_of(chunk[1])
    if w > room then
      out[#out + 1] = { M.split(chunk[1], room) .. (width > 0 and "…" or ""), chunk[2] }
      break
    end
    out[#out + 1] = chunk
    room = room - w
  end
  return out
end

return M
