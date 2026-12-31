-- Every key and every command in every state a notebook can be in. None may end in a Lua
-- error: nvim --headless -u NONE -c "luafile tests/states.lua"   (needs ipykernel)
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

local setup = [[
  vim.g.mapleader = " "
  -- pick something, answer something, open nothing
  vim.ui.select = function(items, _, done) done(items[1], 1) end
  vim.ui.input = function(_, done) done(nil) end
  vim.ui.open = function() end
  vim.fn.inputsecret = function() return "" end
  vim.fn.input = function() return "" end
  -- in the messages, but not as an error: Neovim would wait a second after each one
  vim.notify = function(message) vim.api.nvim_echo({ { message } }, true, {}) end
]]
local cells = {
  { "# Title\n\ntext", "markdown" }, { "x = 1\nprint(x)", "code", "one\n" }, { "import time; time.sleep(0.01)\n1/0" },
  { "## More", "markdown" }, { "y = 2\n\nz = 3", "code", "two\n" },
}

--- Everything there is to press or to type, except what leaves the state for good.
local function try_all(c, what)
  local commands = c.lua([==[
    local out = {}
    for _, command in ipairs(require("uraynus.actions").commands) do
      if command.key then
        local whole = command.key:find("^[<%[%]]")
        for _, mode in ipairs(command.modes or { "n" }) do
          if mode == "n" or mode == "x" then
            out[#out + 1] = (mode == "x" and "Vj" or "") .. (whole and "" or " j") .. command.key .. "<Esc>"
          end
        end
      end
    end
    for name in pairs(require("uraynus").subcommands()) do
      if not vim.tbl_contains({ "build", "install-kernel", "health" }, name) then
        out[#out + 1] = ":Uraynus " .. name .. "<CR><Esc>"
      end
    end
    return out
  ]==])
  local last = c.errors()
  local bad = {}
  for _, count in ipairs({ "", "3" }) do
    for _, keys in ipairs(commands) do
      if keys:sub(1, 1) ~= ":" or count == "" then
        c.lua("pcall(vim.api.nvim_win_set_cursor, 0, { ..., 0 })", c.row or 2)
        c.keys(count .. keys)
        local now = c.errors()
        if now ~= last then
          bad[#bad + 1] = count .. keys .. ": " .. now:sub(#last + 1, #last + 300)
          last = now
        end
        if c.reset then
          c.reset()
        end
      end
    end
  end
  check(#bad == 0, what .. (#bad > 0 and "\n     " .. table.concat(bad, "\n     ") or ""))
end

local function open(size, list)
  local c = child.new(vim.tbl_extend("force", { lines = 40, columns = 100, setup = setup }, size or {}))
  c.open(list or cells)
  local home = c.lua("return vim.api.nvim_get_current_win()")
  function c.reset(command)
    c.lua([[
      vim.cmd("silent! stopinsert")
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(w).relative ~= "" then vim.api.nvim_win_close(w, true) end
      end
      vim.api.nvim_set_current_win((...))
      vim.cmd("silent! " .. (select(2, ...)))
    ]], home, command or "undo 0")
  end
  return c
end
local function wait_kernel(c, state)
  return vim.wait(30000, function()
    return c.lua("return nb.bufs[buf].kernel.state") == state
  end, 30)
end

local c = open({ setup = setup .. "require('uraynus.config').options.auto_kernel = false vim.env.PATH = '/usr/bin:/bin' vim.env.HOME = vim.fn.tempname()" })
try_all(c, "without a kernel to start")
c.stop()

c = open()
for _, row in ipairs({ 2, 7, 8, 1 }) do
  c.row = row
  try_all(c, "kernel comes and goes, cursor in line " .. row)
end
c.lua("require('uraynus.actions').run('cell')")
wait_kernel(c, "idle")
c.lua("nb.send(buf, 'execute_code', { code = 'import os; os._exit(1)' })")
wait_kernel(c, "dead")
try_all(c, "the kernel died")
c.stop()

c = open(nil, { { "import time\nfor i in range(1000): print(i); time.sleep(0.05)" }, { "a = 1" }, { "b" } })
c.lua("require('uraynus.actions').run('cell')")
wait_kernel(c, "busy")
c.row = 5
try_all(c, "a cell is running")
c.stop()

c = open()
c.keys(":%d<CR>")
local reset = c.reset
c.reset = function() reset("%d") end
try_all(c, "an empty buffer")
c.stop()

c = open()
c.lua("vim.api.nvim_buf_set_lines(0, 0, 0, false, { 'before = 1', '' })")
c.lua("vim.o.undolevels = vim.o.undolevels")
c.row = 1
try_all(c, "text above the first cell")
c.stop()

c = open()
c.lua("vim.cmd('setlocal nomodifiable readonly')")
try_all(c, "nomodifiable")
c.stop()

c = open()
c.keys(":split<CR>:vsplit<CR>")
try_all(c, "in three windows")
c.stop()

c = open()
c.keys(":w<CR>:bd<CR>:b1<CR>")
try_all(c, "deleted and opened again")
c.lua("for _, w in ipairs(vim.api.nvim_list_wins()) do pcall(vim.api.nvim_win_close, w, true) end vim.cmd('enew!')")
c.lua([[ for name, fn in pairs(require("uraynus").subcommands()) do
  if not vim.tbl_contains({ "build", "install-kernel", "health", "new" }, name) then vim.cmd("Uraynus " .. name) end
end ]])
check(c.errors() == "", "every command outside a notebook " .. c.errors())
c.stop()

c = open()
c.lua("require('uraynus.rpc').stop() require('uraynus.config').options.binary = vim.fn.tempname() require('uraynus.config').options.auto_install = false")
try_all(c, "the engine is missing")
c.stop()

-- ───────────── :checkhealth ─────────────
do
  c = open()
  c.lua("vim.cmd('checkhealth uraynus')")
  local report
  vim.wait(20000, function()
    report = table.concat(c.api("buf_get_lines", 0, 0, -1, false), "\n")
    return report:find("Other notebook plugins ~\n[^\n]+") ~= nil
  end, 100)
  check(report:find("pictures and HTML output: [^\n]*lazy%-uraynus") ~= nil, "health names the folders the engine writes to")
  check(not report:find("ERROR"), "health finds no error here")
  c.stop()
end

-- ───────────── a config from before the plugin was renamed ─────────────
do
  c = child.new({ setup = [[
    _G.told = {}
    vim.notify = function(m) told[#told + 1] = m end
    require("uranus").setup({ boxed_cells = true, border = "heavy", binary = nil })
  ]] })
  local told = c.lua("return table.concat(told, '\\n')")
  check(told:find('write require("uraynus")', 1, true) and told:find("no option `boxed_cells`", 1, true), "is told what to change: " .. told)
  check(c.lua("return require('uraynus.config').border") == "heavy", "and goes on working")
  c.stop()
end

finish()
