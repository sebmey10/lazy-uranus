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
---@param to_tmux? boolean tmux is to read it, not the terminal around it
function M.send(data, to_tmux)
  if vim.env.TMUX and not to_tmux then
    data = "\27Ptmux;" .. data:gsub("\27", "\27\27") .. "\27\\"
  end
  if api.nvim_ui_send then
    api.nvim_ui_send(data)
  else
    io.stdout:write(data) -- Neovim 0.11
    io.stdout:flush()
  end
end

--- Is this the terminal's answer to `CSI c`? Every terminal has one.
local function attributes(ev)
  local answer = type(ev.data) == "table" and ev.data.sequence or ev.data or ""
  return answer:match("^\27%[%?([%d;]+)c")
end

--- Call back when the terminal has dealt with all that was sent so far.
---@param done fun(took: number) milliseconds
function M.when_done(done)
  local start, autocmd = vim.uv.hrtime(), nil
  local function finish()
    if autocmd then
      api.nvim_del_autocmd(autocmd)
      autocmd = nil
      done((vim.uv.hrtime() - start) / 1e6)
    end
  end
  autocmd = api.nvim_create_autocmd("TermResponse", {
    group = api.nvim_create_augroup("uraynus.answer", { clear = false }),
    callback = function(ev)
      if attributes(ev) then
        vim.schedule(finish)
      end
    end,
  })
  vim.defer_fn(finish, 5000) -- in case the answer got lost
  M.send("\27[c", true)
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

--- Ask which terminal this is. `changed` runs when pictures are to be shown in another way, or
--- have to be sent again because it is a new one.
---@param changed fun()
function M.setup(changed)
  local group = api.nvim_create_augroup("uraynus.terminal", {})
  local new, sixel = true, false
  local function found()
    local before = M.protocol
    M.protocol = choose(sixel)
    if M.protocol ~= before or new and M.protocol then
      new = false
      changed()
    end
  end
  local client ---@type integer? process of the terminal that shows the tmux session

  local function ask_tmux()
    -- tmux keeps the answer of the terminal around it to itself
    local format = "#{client_pid}\n#{client_termtype}\n#{client_termname}"
    vim.system({ "tmux", "display", "-p", format }, { text = true }, function(out)
      local pid, termtype, termname = (out.stdout or ""):match("^(%d+)\n(.-)\n(.-)\n")
      vim.schedule(function()
        if not pid then
          return -- nobody is looking
        end
        client, new, cell = tonumber(pid), true, nil
        parse(termtype ~= "" and termtype or termname)
        if PLACEHOLDERS[M.name] then
          -- for this pane only
          vim.system({ "tmux", "set", "-p", "allow-passthrough", "on" }):wait(1000)
        end
        found()
      end)
    end)
  end

  if vim.env.TMUX then
    -- another terminal can take over at any time (detach, attach), and nobody tells
    assert(vim.uv.new_timer()):start(2000, 2000, function()
      if client and vim.uv.kill(client, 0) ~= 0 then
        client = nil
      end
      if not client then
        ask_tmux()
      end
    end)
  end

  local function ask()
    if #api.nvim_list_uis() == 0 then
      return
    end
    cell = nil
    if vim.env.TMUX then
      ask_tmux()
    else
      M.send("\27[>0q\27[c")
    end
  end
  if not vim.env.TMUX then
    api.nvim_create_autocmd("TermResponse", {
      group = group,
      callback = function(ev)
        local answer = type(ev.data) == "table" and ev.data.sequence or ev.data or ""
        local name, features = answer:match("^\27P>|(.+)"), attributes(ev)
        if name then
          parse(name)
          found()
        elseif features then -- of Neovim's own question perhaps, before the name is known
          if M.name == "" and vim.env.WT_SESSION then
            M.name = "windows terminal"
          end
          sixel = (";" .. features .. ";"):find(";4;", 1, true) ~= nil
          found()
        end
      end,
    })
  end
  api.nvim_create_autocmd("UIEnter", {
    group = group,
    callback = function()
      new, client = true, nil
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
