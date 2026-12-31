-- The terminal Neovim runs in: what it is, how it can show pictures, how big its characters
-- are. It is asked, not guessed from the environment: that is inherited by a terminal started
-- from another one, and missing over ssh.
local M = {}

local api = vim.api

---@type "kitty"|"sixel"|nil the protocol for real pictures; nil: block characters
M.protocol = nil
---@type string what it calls itself, in lower case: "kitty", "ghostty", "foot", …
M.name = ""
---@type integer[] numbers of its version
M.version = {}

--- Write to the terminal, in step with what Neovim draws.
function M.send(data)
  if vim.env.TMUX then -- handed through to the terminal around it
    data = "\27Ptmux;" .. data:gsub("\27", "\27\27") .. "\27\\"
  end
  if api.nvim_ui_send then
    api.nvim_ui_send(data)
  else
    io.stdout:write(data) -- Neovim 0.11
    io.stdout:flush()
  end
end

--- Terminals with the Unicode placeholders of the kitty protocol: a picture is made of
--- characters there, so it scrolls, is covered and is erased like text. WezTerm has the
--- protocol without them.
local PLACEHOLDERS = { kitty = true, ghostty = true }

--- Where drawing sixels in step with Neovim was tried and works. Others can be told to with
--- `images = "sixel"`; not xterm, which only keeps the last 16 pictures.
local SIXEL = { foot = true }

--- Can sixels be painted in step with Neovim's own drawing? Not in tmux, where places on the
--- screen are other ones.
function M.can_paint()
  return api.nvim_ui_send ~= nil and api.nvim__inspect_cell ~= nil and not vim.env.TMUX
end

local function choose(sixel)
  if PLACEHOLDERS[M.name] and vim.o.termguicolors then
    return "kitty"
  elseif sixel and SIXEL[M.name] and M.can_paint() then
    return "sixel"
  end
end

local function parse(name)
  -- "kitty(0.32.2)", "ghostty 1.2.0", "foot(1.16.2)", "WezTerm 20240203-…", "xterm-kitty"
  M.name = (name:gsub("^xterm%-", ""):match("^[%a ]*%a") or ""):lower() -- "xterm-256color": none
  M.version = vim.tbl_map(tonumber, vim.split(name:match("[%d.]+") or "", ".", { plain = true, trimempty = true }))
end

function M.at_least(major, minor)
  local a, b = M.version[1] or 0, M.version[2] or 0
  return a > major or a == major and b >= minor
end

local cell ---@type {width: number, height: number}?
--- Size of a character in pixels.
function M.cell()
  if cell then
    return cell
  end
  cell = { width = 9, height = 19 }
  if M.name == "windows terminal" then
    cell = { width = 10, height = 20 } -- sixel is always scaled to this there
    return cell
  end
  local request = vim.fn.has("linux") == 1 and 0x5413 or vim.fn.has("win32") == 0 and 0x40087468
  if request then
    local ffi = require("ffi")
    pcall(ffi.cdef, "int ioctl(int, unsigned long, ...);")
    local size = ffi.new("unsigned short[4]") -- rows, columns, width, height
    if ffi.C.ioctl(1, request, size) == 0 and size[0] > 0 and size[1] > 0 and size[2] > 0 and size[3] > 0 then
      cell = { width = size[2] / size[1], height = size[3] / size[0] }
    end
  end
  return cell
end

--- Ask the terminal. `changed` runs when the answer makes a difference.
---@param changed fun()
function M.setup(changed)
  local group = api.nvim_create_augroup("uraynus.terminal", {})
  local asked = false
  local function found(sixel)
    local before = M.protocol
    M.protocol = choose(sixel)
    if M.protocol ~= before then
      changed()
    end
  end
  local function ask()
    if #api.nvim_list_uis() == 0 or asked then
      return
    end
    asked = true
    cell = nil
    if not vim.env.TMUX then
      api.nvim_create_autocmd("TermResponse", {
        group = group,
        callback = function(ev)
          local answer = type(ev.data) == "table" and ev.data.sequence or ev.data or ""
          local name = answer:match("^\27P>|(.+)")
          if name then
            parse(name)
            found(false)
          elseif answer:find("^\27%[%?[%d;]+c") then
            if M.name == "" and vim.env.WT_SESSION then
              M.name = "windows terminal"
            end
            found((";" .. answer:match("[%d;]+") .. ";"):find(";4;", 1, true) ~= nil)
            return true -- the last answer
          end
        end,
      })
      return M.send("\27[>0q\27[c")
    end
    -- tmux keeps the answer of the terminal around it to itself
    vim.system({ "tmux", "display", "-p", "#{client_termtype}\n#{client_termname}" }, { text = true }, function(out)
      local termtype, termname = (out.stdout or ""):match("^(.-)\n(.-)\n")
      vim.schedule(function()
        parse(termtype and termtype ~= "" and termtype or termname or "")
        if PLACEHOLDERS[M.name] then
          -- for this pane only
          vim.system({ "tmux", "set", "-p", "allow-passthrough", "on" }):wait(1000)
        end
        found(false)
      end)
    end)
  end
  api.nvim_create_autocmd("UIEnter", {
    group = group,
    callback = function()
      asked = false
      ask()
    end,
  })
  api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      cell = nil -- the font may have another size now
    end,
  })
  ask()
end

return M
