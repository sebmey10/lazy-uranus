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

local function plural(n, what)
  return ("%d %s%s"):format(n, what, n == 1 and "" or "s")
end

--- What is hidden while an output is folded: "12 lines, 1 picture".
local function summary(r)
  local pictures, lines, hidden = {}, 0, r.truncated or 0
  for _, image in ipairs(r.images or {}) do
    pictures[(image.line or #r.lines) + 1] = true
  end
  for n, line in ipairs(r.lines) do
    lines = lines + (pictures[n] and 0 or is_picture(line) and 0 or 1)
  end
  lines = lines - (hidden > 0 and 1 or 0) + hidden -- one line says how many are left out
  local parts = {}
  if lines > 0 then
    parts[1] = plural(lines, "line")
  end
  if #(r.images or {}) > 0 then
    parts[#parts + 1] = plural(#r.images, "picture")
  end
  return #parts > 0 and table.concat(parts, ", ") .. " hidden" or "hidden"
end

--- Did the user stop the cell? The engine then ends its output with a line that says so
--- (src/render/traceback.rs) in place of an error.
---@param cs uraynus.CellState
function M.was_stopped(cs)
  local r = cs.rendered
  local last = r and not r.error and r.lines[#r.lines]
  return last and last[1] ~= nil and last[1][2] == "UraynusDim" and vim.startswith(last[1][1], "stopped")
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
---@param picture fun(place: integer, image: table, above: integer): table[] draws a real
---  picture, with so many lines above it
---@return table[] virtual lines
function M.lines(cs, width, pad, picture)
  local r = cs.rendered
  local sign = cs.folded and "  ▸" or "  ▾"
  local arrow = { pad .. sign .. (" "):rep(GUTTER - width_of(sign)), "UraynusFaint" }
  if cs.folded then
    return { { arrow, { summary(r), "UraynusFaint" } } }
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
        return picture(place, image, #out)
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
