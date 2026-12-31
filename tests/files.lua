-- Notebooks as files and buffers: :e, :saveas, :file, :bufdo, sessions, hidden buffers,
-- quitting: nvim --headless -u NONE -c "luafile tests/files.lua"   (needs ipykernel)
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

local function start()
  return child.new({ lines = 40, columns = 100, setup = [[
    vim.g.mapleader = " "
    _G.told = {}
    vim.notify = function(m) told[#told + 1] = m end
  ]] })
end
local function wait(c, code, ms)
  return vim.wait(ms or 30000, function()
    return c.lua("return (" .. code .. ") and true or false")
  end, 30)
end
local function cell_is(c, n, state)
  return wait(c, ("(nb.bufs[buf].cells[(cells.layout(buf)[%d] or {}).id] or {}).state == '%s'"):format(n, state))
end
local function output(c, n)
  return c.lua([[
    local cs = nb.bufs[buf].cells[cells.layout(buf)[...].id]
    local out = {}
    for _, line in ipairs(cs and cs.rendered and cs.rendered.lines or {}) do
      out[#out + 1] = table.concat(vim.tbl_map(function(x) return x[1] end, line))
    end
    return table.concat(out, "|")
  ]], n)
end
local function to(c, n)
  c.lua("vim.api.nvim_win_set_cursor(0, { cells.layout(buf)[...].first + 1, 0 })", n)
end
local function source(path)
  local ok, json = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
  end)
  return ok and vim.tbl_map(function(x)
    return type(x.source) == "table" and table.concat(x.source) or x.source
  end, json.cells) or {}
end

do
  local c = start()
  c.open({ { "x = 5" }, { "import time\nfor i in range(6): print(i, flush=True); time.sleep(0.2)" }, { "print(x)" } })
  local dir = vim.fs.dirname(c.path)
  c.keys("j jr")
  cell_is(c, 1, "done")
  c.keys(":w<CR>")
  -- reading it again while a cell runs
  to(c, 2)
  c.keys(" jr")
  cell_is(c, 2, "running")
  check(c.lua("return vim.bo.modified"), "a notebook whose cell runs has unsaved changes")
  c.keys(":q<CR>")
  check(c.errors():find("E37") ~= nil, "so :q refuses")
  c.keys("<CR>:messages clear<CR>:e!<CR>")
  check(cell_is(c, 2, "done") and output(c, 2) == "0|1|2|3|4|5", "the cell goes on over an :e!, output and all " .. output(c, 2))
  check(c.lua("return vim.bo.modified"), "and is unsaved")
  c.keys(":w<CR>:e<CR>")
  check(output(c, 2) == "0|1|2|3|4|5" and not c.lua("return vim.bo.modified"), ":w and :e")

  -- another name
  local a, b = dir .. "/saved as.ipynb", dir .. "/named.ipynb"
  c.keys(":saveas " .. a:gsub(" ", "\\ ") .. "<CR>")
  to(c, 3)
  c.keys(" jr")
  check(cell_is(c, 3, "done") and output(c, 3) == "5", ":saveas keeps the kernel")
  c.keys("oprint('new name')<Esc>:w<CR>")
  check(source(a)[3] == "print(x)\nprint('new name')" and source(c.path)[3] == "print(x)", "and writes the new file only")
  c.keys(":file " .. b .. "<CR>:w<CR>")
  to(c, 3)
  c.keys(" jr")
  check(cell_is(c, 3, "done") and output(c, 3) == "5|new name" and source(b)[3] ~= nil, ":file and :w too")
  c.keys(":w<CR>:file " .. c.path .. "<CR>:e!<CR>")
  c.settle()
  check(source(c.path)[3] == "print(x)" and c.lua("return cells.layout(buf)[3].text") == "print(x)", ":file and :e shows the other file")
  c.keys(":w<CR>")
  check(source(b)[3]:find("new name") ~= nil, "and leaves the first one alone")
  check(c.errors() == "", "no errors " .. c.errors())

  -- many at once
  for i = 1, 3 do
    c.lua("vim.cmd.edit((...)) ", ("%s/many%d.ipynb"):format(dir, i))
    c.keys("ccn = " .. i .. "<Esc>")
  end
  c.keys(":silent wall<CR>:silent bufdo %s/n = /m = /e<CR>:silent bufdo update<CR>")
  check(source(dir .. "/many1.ipynb")[1] == "m = 1" and source(dir .. "/many3.ipynb")[1] == "m = 3", ":wall, :bufdo")
  check(c.errors() == "", "no errors " .. c.errors())

  -- a cell that ends out of sight
  c.keys("ggjccimport time; time.sleep(0.5); print('hidden')<Esc> jr")
  cell_is(c, 1, "running")
  c.keys(":enew<CR>")
  local hidden = ("(function() for _, st in pairs(nb.bufs) do for _, cs in pairs(st.cells) do if cs.state == 'running' then return false end end end return true end)()")
  check(wait(c, hidden), "a cell ends in a hidden buffer")
  c.keys(":b#<CR>")
  check(output(c, 1) == "hidden" and c.find("▾   hidden") ~= nil, "and its output is there")
  check(c.errors() == "", "no errors " .. c.errors())

  -- a session
  c.keys(":w<CR>:e " .. c.path .. "<CR>:split<CR>")
  c.lua("vim.o.sessionoptions = 'buffers,curdir,tabpages,winsize,help,globals,skiprtp,folds'")
  to(c, 2)
  c.keys("zc")
  local session = vim.fn.tempname() .. ".vim"
  c.lua("vim.cmd('mksession! ' .. ...)", session)
  c.stop()

  c = start()
  c.lua("vim.cmd.source((...))", session)
  c.settle()
  local windows = c.lua([[
    local n = 0
    for _, w in ipairs(vim.api.nvim_list_wins()) do n = n + (view.views[w] and 1 or 0) end
    return n
  ]])
  if not check(windows == 2 and c.find("print(x)") ~= nil and c.find("╭") ~= nil, "a session brings the notebooks back") then
    c.show()
  end
  check(c.lua("return vim.wo.statuscolumn"):find("uraynus") and c.lua("return vim.wo.foldmethod") == "expr", "as notebooks")
  check(c.find("▸   import time") ~= nil, "folded as they were")
  c.keys("j jr")
  check(cell_is(c, 1, "done"), "that run")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- opened in a new session: Neovim knows marks and the last position in it before the text is
-- there, and snacks.nvim takes a file with long lines (a plot) for one without highlighting
do
  local c = child.new({ setup = [[
    vim.cmd("filetype on")
    vim.filetype.add({ pattern = { [".*"] = function() return "bigfile" end } })
    vim.api.nvim_create_autocmd("BufReadPre", { command = [=[call setpos("'\"", [0, 5, 2, 0]) | call setpos("'a", [0, 4, 1, 0])]=] })
    vim.api.nvim_create_autocmd("BufReadPost", { command = [=[normal! g`"]=] })
    _G.types = {}
    vim.api.nvim_create_autocmd("FileType", { callback = function(ev) table.insert(types, ev.match) end })
  ]] })
  c.open({ { "a = 1" }, { "b = 2\nccc = 3" } })
  check(vim.deep_equal(c.lua("return vim.fn.getpos([['\"]])"), { 0, 5, 2, 0 }), "the last position is where it was")
  check(c.lua("return vim.fn.line([['a]])") == 4, "and so are marks")
  check(c.lua("return table.concat(types, ' ')") == "python", "a notebook is never a big file: " .. c.lua("return table.concat(types, ' ')"))
  c.stop()
end
finish()
