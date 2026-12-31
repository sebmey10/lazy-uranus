-- A cell's output as virtual lines: wrapped to the window, or folded to one line.
local ui = require("uraynus.ui")
local config = require("uraynus.config")
local images = require("uraynus.images")

local M = {}

local GUTTER = 6 -- as wide as the box's left column (column.lua), so output lines up with code

local function width_of(text)
  return vim.api.nvim_strwidth(text)
end

--- Split one line of {text, hl} chunks into lines of at most `width` columns.
local function wrap(line, width)
  local total = 0
  for _, chunk in ipairs(line) do
    total = total + width_of(chunk[1])
  end
  if total <= width then
    return { line }
  end
  local out, cur, used = {}, {}, 0
  for _, chunk in ipairs(line) do
    local text, hl = chunk[1], chunk[2]
    while text ~= "" do
      local room = width - used
      if width_of(text) <= room then
        cur[#cur + 1] = { text, hl }
        used = used + width_of(text)
        break
      end
      -- as many characters as fit (wide ones take two columns)
      local n = 0
      local head = vim.fn.strcharpart(text, 0, room)
      while width_of(head) > room do
        n = n + 1
        head = vim.fn.strcharpart(text, 0, room - n)
      end
      if head == "" and used == 0 then
        head = vim.fn.strcharpart(text, 0, 1)
      end
      cur[#cur + 1] = { head, hl }
      text = text:sub(#head + 1)
      out[#out + 1] = cur
      cur, used = {}, 0
    end
  end
  if #cur > 0 then
    out[#out + 1] = cur
  end
  return out
end

--- A picture of block characters as virtual lines.
function M.blocks(lines)
  return vim.tbl_map(function(line)
    return vim.tbl_map(function(chunk)
      return { chunk[1], chunk[2] and ui.resolve_hl(chunk[2]) }
    end, line)
  end, lines)
end

local function is_picture(line)
  local hl = line[1] and line[1][2]
  return type(hl) == "string" and vim.startswith(hl, "UraynusPx_")
end

local function plural(n)
  return ("%d line%s of output"):format(n, n == 1 and "" or "s")
end

--- Does the cell show an output?
---@param cs? uraynus.CellState
function M.has(cs)
  local r = cs and cs.rendered
  return r ~= nil and (#r.lines > 0 or #(r.images or {}) > 0)
end

---@param cs uraynus.CellState
---@param width integer columns of the text area
---@param pad string blanks as wide as everything left of the box
---@param picture fun(place: integer, image: table): table[] draws a real picture
---@return table[] virtual lines
function M.lines(cs, width, pad, picture)
  local r = cs.rendered
  local arrow = { pad .. (cs.folded and "  ▸" or "  ▾") .. (" "):rep(GUTTER - 3), "UraynusFaint" }
  if cs.folded then
    local n = #r.lines + (r.truncated or 0)
    local what = n > 0 and plural(n) or "output hidden"
    return { { arrow, { what, "UraynusFaint" } } }
  end
  local blank = { pad .. (" "):rep(GUTTER) }
  local out = {}
  local function add(line)
    out[#out + 1] = { #out == 0 and arrow or blank, unpack(line) }
  end
  local real = {} -- pictures in place of the line that announces them
  if images.protocol() then
    for place, image in ipairs(r.images or {}) do
      real[image.line + 1] = function()
        return picture(place, image)
      end
    end
  end
  for n, line in ipairs(r.lines) do
    if real[n] then
      for _, row in ipairs(real[n]()) do
        add(row)
      end
    else
      local blocks = is_picture(line)
      line = vim.tbl_map(function(chunk)
        return { chunk[1], chunk[2] and ui.resolve_hl(chunk[2]) }
      end, line)
      if config.wrap_output and not blocks then
        for _, piece in ipairs(wrap(line, math.max(width - 1, 10))) do
          add(piece)
        end
      else
        add(line)
      end
    end
  end
  return out
end

return M
