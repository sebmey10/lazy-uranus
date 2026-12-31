-- Keys of notebook buffers. The commands themselves are listed in actions.lua.
local M = {}

local api = vim.api
local actions = require("uraynus.actions")
local cells = require("uraynus.cells")

--- Run a command. Whatever goes wrong is told in one line.
---@param fn fun(...)
function M.guard(fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then
    vim.schedule(function() -- not from inside a :normal, which would fail in its turn
      require("uraynus.ui").notify("That didn't work: " .. tostring(err), "ERROR")
    end)
  end
end

local last ---@type {command: uraynus.Command, count: integer} what `.` does again

--- 'operatorfunc' of the commands that change text: that is how `.` learns about them.
function M.again()
  if vim.v.count > 0 then
    last.count = vim.v.count
  end
  M.guard(last.command.fn, nil, last.count)
end

---@param command uraynus.Command
local function press(command)
  if not command.changes then
    return M.guard(command.fn, nil, vim.v.count1)
  elseif not vim.bo.modifiable then
    return require("uraynus.ui").notify("This buffer can't be changed", "WARN")
  elseif api.nvim_get_mode().mode ~= "n" then
    return M.guard(command.fn, nil, vim.v.count1)
  end
  last = { command = command, count = vim.v.count1 }
  vim.o.operatorfunc = "v:lua.require'uraynus.keys'.again"
  vim.cmd("normal! g@l")
end

function M.setup(buf)
  local config = require("uraynus.config")
  local function map(modes, lhs, rhs, desc, opts)
    vim.keymap.set(modes, lhs, rhs, vim.tbl_extend("force", { buffer = buf, desc = desc }, opts or {}))
  end
  if config.mouse then
    for _, click in ipairs({ "<LeftMouse>", "<2-LeftMouse>", "<3-LeftMouse>", "<4-LeftMouse>" }) do
      local function on_click()
        M.guard(require("uraynus.mouse").click, click)
      end
      -- also outside of notebooks: a click on ▶ may come while another window has the focus
      for _, mode in ipairs({ "n", "i" }) do
        if vim.fn.maparg(click, mode) == "" then
          vim.keymap.set(mode, click, on_click, { desc = "Click (notebook buttons)" })
        end
      end
      map({ "n", "i", "x" }, click, on_click, "Click (▶ runs the cell)")
    end
  end
  if not config.keys then
    return
  end

  for _, command in ipairs(actions.commands) do
    if command.key then
      local whole = command.key:find("^<") or command.key:find("^[%[%]]")
      map(command.modes or "n", whole and command.key or config.prefix .. command.key, function()
        press(command)
      end, command.desc)
    end
  end

  -- the cell as a text object: through mini.ai where it is used (LazyVim)
  if pcall(require, "mini.ai") then
    local ai = vim.b[buf].miniai_config or {}
    ai.custom_textobjects = ai.custom_textobjects or {}
    ai.custom_textobjects.j = function(kind)
      return actions.region(kind == "a")
    end
    vim.b[buf].miniai_config = ai
  else
    map({ "x", "o" }, "ij", function() actions.select(false) end, "inner cell")
    map({ "x", "o" }, "aj", function() actions.select(true) end, "a cell")
  end

  -- <CR> on a cell's top edge runs it, like a click on ▶
  map("n", "<CR>", function()
    local row = api.nvim_win_get_cursor(0)[1] - 1
    local c = cells.cell_at(buf, row)
    if c and c.row == row and c.kind == "code" then
      vim.schedule(function() M.guard(actions.run, "cell") end)
      return ""
    end
    return "<CR>"
  end, "Run cell (on its top edge)", { expr = true })

  local ok, which_key = pcall(require, "which-key")
  if ok and which_key.add then
    which_key.add({ { config.prefix, group = "jupyter", buffer = buf, mode = { "n", "x" } } })
  end
end

return M
