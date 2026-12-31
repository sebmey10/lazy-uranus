-- What is on the box of a cell: its lines, the button in the left column, the label and
-- buttons on its edges. Nothing here draws; view.lua, column.lua and mouse.lua ask.
--
-- Every function takes the window's view (view.lua) and a cell. Columns are those of the
-- text area.
local api = vim.api
local config = require("uraynus.config")
local cells = require("uraynus.cells")
local output = require("uraynus.output")

local M = {}

local HEAVY = { tl = "┏", tr = "┓", bl = "┗", br = "┛", h = "━", v = "┃" }
local THIN = { tl = "╭", tr = "╮", bl = "╰", br = "╯", h = "─", v = "│" }
--- With 'ambiwidth' "double" those are two columns wide.
local ASCII = { tl = "+", tr = "+", bl = "+", br = "+", h = "-", v = "|" }

---@return table characters, string highlight
function M.border(view, c)
  local selected = c == view.cell
  local heavy = config.border == "heavy" or config.border == "auto" and selected
  local lines = heavy and HEAVY or THIN
  return vim.o.ambiwidth == "double" and ASCII or lines, selected and "UraynusCellBorderActive" or "UraynusCellBorder"
end

--- The button in the left column. Every cell has one, but only the selected cell and
--- cells that are running show it.
---@return string text, string highlight
function M.button(view, c)
  local now = view:state_of(c).state
  if now == "running" then
    return "■", "UraynusStripStop"
  elseif now == "queued" then
    return "■", "UraynusFaint"
  elseif c == view.cell then
    return "▶", "UraynusStripRun"
  end
  return " ", "UraynusStrip"
end

function M.seconds(s)
  if s < 1 then
    return ("%dms"):format(math.floor(s * 1000 + 0.5))
  elseif s < 59.95 then
    return ("%.1fs"):format(s)
  elseif s < 3600 then
    return ("%dm%02ds"):format(math.floor(s / 60), math.floor(s % 60))
  end
  return ("%dh%02dm"):format(math.floor(s / 3600), math.floor(s % 3600 / 60))
end

--- The text on the top edge: how the last run went. Why it failed is in the output.
---@return table[] chunks
function M.label(view, c)
  local cs = view:state_of(c)
  local out = {}
  local function add(text, hl)
    out[#out + 1] = { (#out > 0 and "  " or "") .. text, hl }
  end
  if cs.state == "running" then
    local so_far = cs.started and math.floor(vim.uv.hrtime() / 1e9 - cs.started) or 0
    local what = cs.asking and "● waits for your answer" or cs.stopping and "● stopping…"
    add(what or so_far < 1 and "● running" or "● running  " .. (M.seconds(so_far):gsub("%.0s", "s")), "UraynusPromptRunning")
  elseif cs.state == "queued" then
    add("queued", "UraynusPromptQueued")
  elseif cs.state == "aborted" then
    add("skipped, an earlier cell stopped", "UraynusStale")
  else
    if cs.count then
      -- the number of an earlier session says nothing about this kernel's variables
      add(tostring(cs.count), cs.earlier and "UraynusFaint" or "UraynusQuiet")
    end
    if cs.state == "error" and output.was_stopped(cs) then
      add("stopped", "UraynusQuiet")
    elseif cs.state == "error" then
      add("failed", "UraynusPromptError")
    end
    if cs.elapsed and not cs.earlier and (cs.state == "done" or cs.state == "error") then
      add(M.seconds(cs.elapsed), "UraynusFaint")
    end
    if cells.is_stale(c, cs) then
      add("edited since run", "UraynusStale")
    end
  end
  if c.title ~= "" then
    add(c.title, "UraynusQuiet")
  end
  return out
end

function M.width_of(chunks)
  local w = 0
  for _, chunk in ipairs(chunks) do
    w = w + api.nvim_strwidth(chunk[1])
  end
  return w
end

--- Cut chunks to at most `width` columns.
function M.cut(chunks, width)
  if M.width_of(chunks) <= width then
    return chunks
  end
  local out, room = {}, width - 1
  for _, chunk in ipairs(chunks) do
    local w = api.nvim_strwidth(chunk[1])
    if w > room then
      out[#out + 1] = { vim.fn.strcharpart(chunk[1], 0, math.max(room, 0)) .. (width > 0 and "…" or ""), chunk[2] }
      break
    end
    out[#out + 1] = chunk
    room = room - w
  end
  return out
end

local ACTIONS = {
  { name = "above", long = "↑ Run above", short = "↑" },
  { name = "below", long = "↓ Run below", short = "↓" },
  { name = "delete", long = "× Delete", short = "×" },
}
local ADD = {
  { name = "code", long = "+ Code" },
  { name = "markdown", long = "+ Text" },
}

---@class uraynus.Buttons
---@field chunks table[]
---@field spots {name: string, s: integer, e: integer}[] columns of each button
---@field start integer first column
---@field stop integer first column after them

--- Buttons at the right end of an edge, leaving `taken` columns at its left free. With too
--- little room only their signs, or nothing.
---@return uraynus.Buttons
local function buttons(view, c, list, taken)
  local b, border = M.border(view, c)
  local code = c.kind == "code" -- a text cell has no edge, but the same places
  local stop = view.width - 2
  for _, size in ipairs({ "long", "short" }) do
    local chunks, spots, width = {}, {}, 0
    for i, button in ipairs(list) do
      if not button[size] then
        return { chunks = {}, spots = {}, start = stop, stop = stop }
      end
      if i > 1 then
        chunks[#chunks + 1] = code and { b.h, border } or { " " }
        width = width + 1
      end
      local text = " " .. button[size] .. " "
      chunks[#chunks + 1] = { text, "UraynusCellAction" }
      spots[i] = { name = button.name, s = width, e = width + api.nvim_strwidth(text) }
      width = spots[i].e
    end
    local start = stop - width
    if start >= taken then
      for _, s in ipairs(spots) do
        s.s, s.e = s.s + start, s.e + start
      end
      return { chunks = chunks, spots = spots, start = start, stop = stop }
    end
  end
  return { chunks = {}, spots = {}, start = stop, stop = stop }
end

--- "Run above / Run below / Delete" on the selected cell's `# %%` row.
function M.actions(view, c)
  local wanted = c == view.cell and config.cell_actions
  local taken = c.kind == "code" and M.width_of(M.label(view, c)) + 3 or 0
  return buttons(view, c, wanted and ACTIONS or {}, taken)
end

--- "+ Code  + Text" on the selected cell's bottom edge, right below those.
function M.adding(view, c)
  local wanted = c == view.cell and config.insert_buttons
  return buttons(view, c, wanted and ADD or {}, 0)
end

--- An edge with something at its left and buttons at its right, as wide as the text area
--- and the right border.
---@param chunks table[] what is at the left; added to
---@param used integer columns that takes
---@param right uraynus.Buttons
---@param corner string
function M.edge(view, c, chunks, used, right, corner)
  local b, border = M.border(view, c)
  if #right.chunks > 0 and used < right.start then
    chunks[#chunks + 1] = { b.h:rep(right.start - used), border }
    vim.list_extend(chunks, right.chunks)
    used = right.stop
  end
  chunks[#chunks + 1] = { b.h:rep(view.width - 1 - used) .. corner, border }
  return chunks
end

--- The bottom edge, without its left end (that is in the left column).
function M.bottom_edge(view, c)
  return M.edge(view, c, {}, 0, M.adding(view, c), (M.border(view, c)).br)
end

--- A text cell has no edges: its buttons on an empty row.
function M.bare(view, right)
  local chunks = vim.list_extend({ { (" "):rep(right.start) } }, right.chunks)
  chunks[#chunks + 1] = { (" "):rep(view.width - right.stop) }
  return chunks
end

--- The left column on a line of the box: `┃ ▶   `. As wide as column.WIDTH.
---@param button boolean the line that has the button
---@return table[] chunks
function M.side(view, c, button)
  local b, border = M.border(view, c)
  local text, hl = " ", "UraynusStrip"
  if button then
    text, hl = M.button(view, c)
  end
  return { { b.v, border }, { " " .. text .. (" "):rep(4 - api.nvim_strwidth(text)), hl } }
end

--- The left ends of the edges.
function M.top_left(view, c)
  local b, border = M.border(view, c)
  return { { b.tl .. b.h:rep(4) .. (#M.label(view, c) > 0 and " " or b.h), border } }
end

function M.bottom_left(view, c)
  local b, border = M.border(view, c)
  return { { b.bl .. b.h:rep(5), border } }
end

return M
