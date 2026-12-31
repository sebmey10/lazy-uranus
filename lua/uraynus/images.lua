-- Pictures: plots, and those of text cells.
--
-- To Neovim a picture is rows of characters, so it is moved, covered and erased like any
-- text. With the kitty protocol these are the protocol's placeholders, which the terminal
-- shows as parts of the picture. With sixel they are blanks, and sixel.lua paints on them.
--
-- Only what is on screen is given to the terminal; what hasn't been for a while is taken
-- back when there gets to be too much.
local config = require("uraynus.config")
local rpc = require("uraynus.rpc")
local terminal = require("uraynus.terminal")

local M = {}

local api = vim.api

local KEEP = 150e6 -- bytes of pictures the terminal may hold (kitty and Ghostty stop at 320 MB)
local KEEP_COUNT = 400

---@class uraynus.Picture a picture file at a size
---@field id integer
---@field key string
---@field path string
---@field cols integer
---@field rows integer
---@field width integer pixels
---@field height integer
---@field state? "asked"|"there"|"failed" does the terminal have it?
---@field used integer when it was last on screen
---@field dropped? boolean its id may belong to another one now: get it again
---@field waiting fun()[] called when it is there
---@field strips? string[] sixel, one for each row
---@field parts? table<string, string[]|false> the same for a part of the columns

local pictures = {} ---@type table<string, uraynus.Picture>
local by_id = {} ---@type table<integer, uraynus.Picture>
local clock = 0
local on_screen = {} ---@type uraynus.Picture[]

-- One picture is on its way to the terminal at a time. Over a slow connection what is typed
-- would wait behind all of them, and an animated plot has a newer one by then.
local underway ---@type table?
local refused = {} ---@type fun()[] called when the next one can go

--- How real pictures are shown here, or nil: block characters, or not at all.
---@return "kitty"|"sixel"|nil
function M.protocol()
  local wanted = config.images
  if wanted == "kitty" or wanted == "sixel" and terminal.can_paint() then
    return wanted
  end
  return wanted == true and terminal.protocol or nil
end

--- The size a picture is shown at: its own, unless there is less room.
---@param image {width: integer, height: integer} pixels, as the notebook has it
---@param cols integer
---@param rows integer
---@return integer cols, integer rows, integer width, integer height
local function fit(image, cols, rows)
  local cell = terminal.cell()
  -- enlarge on screens with very small pixels, else plots would be tiny next to the text
  local scale = cell.height < 28 and 1 or math.floor(cell.height / 17 * 2) / 2
  scale = math.min(scale, cols * cell.width / image.width, rows * cell.height / image.height)
  local width = math.max(math.floor(image.width * scale), 1)
  local height = math.max(math.floor(image.height * scale), 1)
  return math.ceil(width / cell.width), math.ceil(height / cell.height), width, height
end

--- Ids are used again: each has a highlight group, and there is no end to the pictures of
--- an animated plot.
local function new_id()
  -- other programs in the same terminal count from 1
  local id = (vim.fn.getpid() % 200 + 50) * 65536
  repeat
    id = id + 1
  until not by_id[id]
  return id
end

-- ───────────────────────────── kitty ─────────────────────────────

-- The marks that number rows and columns (kitty's rowcolumn-diacritics.txt).
-- stylua: ignore
local RANGES = {
  0x305,0x305, 0x30D,0x30E, 0x310,0x310, 0x312,0x312, 0x33D,0x33F, 0x346,0x346, 0x34A,0x34C, 0x350,0x352,
  0x357,0x357, 0x35B,0x35B, 0x363,0x36F, 0x483,0x487, 0x592,0x595, 0x597,0x599, 0x59C,0x5A1, 0x5A8,0x5A9,
  0x5AB,0x5AC, 0x5AF,0x5AF, 0x5C4,0x5C4, 0x610,0x617, 0x657,0x65B, 0x65D,0x65E, 0x6D6,0x6DC, 0x6DF,0x6E2,
  0x6E4,0x6E4, 0x6E7,0x6E8, 0x6EB,0x6EC, 0x730,0x730, 0x732,0x733, 0x735,0x736, 0x73A,0x73A, 0x73D,0x73D,
  0x73F,0x741, 0x743,0x743, 0x745,0x745, 0x747,0x747, 0x749,0x74A, 0x7EB,0x7F1, 0x7F3,0x7F3, 0x816,0x819,
  0x81B,0x823, 0x825,0x827, 0x829,0x82D, 0x951,0x951, 0x953,0x954, 0xF82,0xF83, 0xF86,0xF87, 0x135D,0x135F,
  0x17DD,0x17DD, 0x193A,0x193A, 0x1A17,0x1A17, 0x1A75,0x1A7C, 0x1B6B,0x1B6B, 0x1B6D,0x1B73, 0x1CD0,0x1CD2,
  0x1CDA,0x1CDB, 0x1CE0,0x1CE0, 0x1DC0,0x1DC1, 0x1DC3,0x1DC9, 0x1DCB,0x1DCC, 0x1DD1,0x1DE6, 0x1DFE,0x1DFE,
  0x20D0,0x20D1, 0x20D4,0x20D7, 0x20DB,0x20DC, 0x20E1,0x20E1, 0x20E7,0x20E7, 0x20E9,0x20E9, 0x20F0,0x20F0,
}
local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)
local numbers = {}
for i = 1, #RANGES, 2 do
  for code = RANGES[i], RANGES[i + 1] do
    numbers[#numbers + 1] = vim.fn.nr2char(code)
  end
end

local kitty = {}

function kitty.group(picture)
  local group = "UraynusPicture" .. picture.id
  api.nvim_set_hl(0, group, { fg = picture.id })
  return group
end

--- Every character says which row and column it is, so any of them can be covered.
function kitty.row(picture, row)
  local out = {}
  for col = 1, picture.cols do
    out[col] = PLACEHOLDER .. numbers[row] .. numbers[col]
  end
  return table.concat(out)
end

function kitty.request(picture)
  local cell = terminal.cell()
  -- exactly as large as its characters: the terminal would centre it otherwise
  return { canvas = { math.ceil(picture.cols * cell.width), math.ceil(picture.rows * cell.height) } }
end

---@param free fun() call it when the terminal has it all
function kitty.receive(picture, answer, free)
  local data = answer.png
  local out = {}
  local function command(keys, payload)
    out[#out + 1] = ("\27_G%s,q=2;%s\27\\"):format(keys, payload or "")
  end
  for from = 1, #data, 4096 do
    local more = from + 4096 <= #data and 1 or 0
    local keys = from == 1 and ("a=t,f=100,t=d,i=%d,m=%d"):format(picture.id, more) or ("m=%d"):format(more)
    command(keys, data:sub(from, from + 4095))
  end
  command(("a=p,U=1,i=%d,c=%d,r=%d"):format(picture.id, picture.cols, picture.rows))
  for _, part in ipairs(out) do
    terminal.send(part)
  end
  terminal.when_done(free)
end

function kitty.forget(picture)
  terminal.send(("\27_Ga=d,d=I,i=%d,q=2\27\\"):format(picture.id))
end

-- ───────────────────────────── both ─────────────────────────────

---@param image {path: string, width: integer, height: integer}
---@param cols integer room there is
---@param rows integer
---@return uraynus.Picture
function M.get(image, cols, rows)
  local c, r, width, height = fit(image, math.min(cols, #numbers), math.min(rows, #numbers))
  local key = ("%s %dx%d %dx%d"):format(image.path, c, r, width, height)
  local picture = pictures[key]
  if not picture then
    picture = {
      id = new_id(),
      key = key,
      path = image.path,
      cols = c,
      rows = r,
      width = width,
      height = height,
      used = clock,
      waiting = {},
    }
    pictures[key], by_id[picture.id] = picture, picture
  end
  return picture
end

local function backend()
  return M.protocol() == "sixel" and require("uraynus.sixel") or kitty
end

--- A picture as virtual lines: lists of chunks.
---@param picture uraynus.Picture
---@return table[]
function M.rows(picture)
  if picture.state == "failed" then
    return { { { "a picture that can't be read", "UraynusFaint" } } }
  end
  local b = backend()
  local out = {}
  local group = b.group(picture)
  for row = 1, picture.rows do
    out[row] = { { b.row(picture, row), type(group) == "string" and group or group[row] } }
  end
  return out
end

local function forget(picture)
  if picture.state == "there" then
    backend().forget(picture)
  end
  picture.dropped = true
  pictures[picture.key], by_id[picture.id] = nil, nil
end

--- Give a picture to the terminal.
---@param done? fun() called when it can be seen; not if that is so already
---@return boolean wait it isn't there yet
function M.load(picture, done)
  if picture.state == "there" or picture.state == "failed" then
    return false
  end
  if picture.state ~= "asked" and underway then
    refused[#refused + 1] = done
    return true
  end
  picture.waiting[#picture.waiting + 1] = done
  if picture.state == "asked" then
    return true
  end
  local this = {}
  picture.state, underway = "asked", this
  local function free()
    if underway == this then
      underway = nil
      local again = refused
      refused = {}
      for _, f in ipairs(again) do
        f()
      end
      M.show(on_screen)
    end
  end
  local params = { path = picture.path, width = picture.width, height = picture.height }
  params = vim.tbl_extend("error", params, backend().request(picture))
  rpc.request("for_terminal", params, function(_, answer)
    if picture.dropped then
      return free()
    end
    picture.state = answer and "there" or "failed"
    if answer then
      backend().receive(picture, answer, free)
      M.tidy()
    end
    local waiting = picture.waiting
    picture.waiting = {}
    for _, f in ipairs(waiting) do
      f()
    end
    if not answer then
      free()
    end
  end)
  return true
end

--- These pictures are on screen now.
---@param shown uraynus.Picture[]
function M.show(shown)
  clock, on_screen = clock + 1, shown
  for _, picture in ipairs(shown) do
    picture.used = clock
    if not picture.dropped then
      M.load(picture)
    end
  end
end

--- Drop what was on screen longest ago, if there is too much.
function M.tidy()
  local all, bytes = vim.tbl_values(pictures), 0
  for _, picture in ipairs(all) do
    bytes = bytes + (picture.state == "there" and picture.width * picture.height * 4 or 0)
  end
  if bytes < KEEP and #all < KEEP_COUNT then
    return
  end
  table.sort(all, function(a, b)
    return a.used < b.used
  end)
  local count = #all
  for _, picture in ipairs(all) do
    if picture.used == clock or bytes < KEEP * 0.7 and count < KEEP_COUNT * 0.7 then
      break
    end
    bytes = bytes - (picture.state == "there" and picture.width * picture.height * 4 or 0)
    count = count - 1
    forget(picture)
  end
end

-- ───────────────────────────── text cells ─────────────────────────────

---@type table<integer, table<string, {image?: table, note?: string}>> by buffer, by source
local sources = {}

--- A picture that a text cell names: its file and size, or its rows drawn with characters.
--- Until it is read (or if it can't be) there is none.
---@param c uraynus.Cell
---@param wanted {source: string, width?: integer}
---@return {path: string, width: integer, height: integer, lines?: table}?
---@return string? note why there is none
function M.find(buf, c, wanted)
  sources[buf] = sources[buf] or {}
  -- names of attachments are the cell's own
  local owner = vim.startswith(wanted.source, "attachment:") and c.id or ""
  local key = ("%s\n%s\n%s"):format(owner, wanted.source, wanted.width or "")
  local entry = sources[buf][key]
  if not entry then
    entry = {}
    sources[buf][key] = entry
    c.unread = c.unread or {}
    c.unread[#c.unread + 1] = function()
      local params = {
        nb = require("uraynus.notebook").bufs[buf].nb,
        cell = c.id,
        source = wanted.source,
        width = wanted.width,
        remote = config.remote_images,
      }
      rpc.request("picture", params, function(err, answer)
        entry.note = err
        if answer then
          entry.image = answer.images[1]
          entry.image.lines = not M.protocol() and answer.lines or nil
        end
        require("uraynus.view").touch(buf, c)
      end)
    end
    if wanted.source:find("^https?:") then
      entry.note = "loading…"
    else
      M.fetch(c)
    end
  end
  return entry.image, entry.note
end

--- Read the pictures of a text cell that is on screen now.
function M.fetch(c)
  local unread = c.unread
  c.unread = nil
  for _, read in ipairs(unread or {}) do
    read()
  end
end

--- Read them again: the notebook was loaded again, or the colours changed.
function M.forget_sources(buf)
  sources[buf] = nil
end

--- Neovim is in another terminal now.
function M.reset()
  for _, picture in pairs(pictures) do
    picture.dropped = true
  end
  pictures, by_id, on_screen, underway, refused = {}, {}, {}, nil, {}
end

--- Neovim quits: leave nothing behind in the terminal.
function M.leave()
  for _, picture in pairs(pictures) do
    forget(picture)
  end
end

return M
