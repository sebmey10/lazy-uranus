-- Things that go wrong only where two parts meet: found by tests/roundtrip.lua, kept small here.
-- nvim --headless -u NONE -c "luafile tests/seams.lua"
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

local setup = [[
  _G.told = {}
  vim.notify = function(m) told[#told + 1] = m end
  vim.env.XDG_STATE_HOME = vim.fn.tempname()
]]

local function start(list, size)
  local c = child.new(vim.tbl_extend("force", { columns = 90, lines = 40, setup = setup }, size or {}))
  c.open(list)
  return c
end

local function wait(c, condition, ms)
  return vim.wait(ms or 20000, function()
    return c.lua("return " .. condition) == true
  end, 10)
end

local function is(c, i, state)
  return wait(c, ("(nb.bufs[buf].cells[cells.layout(buf)[%d].id] or {}).state == %q"):format(i, state))
end

local function stop(c)
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

--- Give the cursor's line, the screen row of a text, … a name in the output of a failure.
local function see(c, ok, message)
  if not check(ok, message) then
    c.show()
  end
end

-- ───────────── the engine, and what Neovim knows ─────────────
do
  local c = start({ { "import time\nfor i in range(40):\n    print(i, flush=True)\n    time.sleep(0.02)" }, { "print('b')" } })
  c.keys("\\jr")
  is(c, 1, "running")
  c.lua("vim.cmd('silent write')")
  for _ = 1, 40 do -- events come between the answer to `open` and the moment it is shown
    c.lua("nb.read(buf, vim.api.nvim_buf_get_name(buf))")
    vim.wait(20)
  end
  check(is(c, 1, "done") and wait(c, "nb.bufs[buf].kernel.state == 'idle'", 3000), "loading again and again while a cell runs misses nothing")

  c.lua("vim.cmd('silent saveas! ' .. ...)", c.path .. "2.ipynb")
  local pid = vim.fn.system({ "pgrep", "-P", c.lua("return vim.fn.getpid()"), "uraynus" })
  vim.uv.kill(tonumber(pid), "sigkill")
  wait(c, "nb.bufs[buf].detached == true")
  c.lua("told = {} vim.cmd('silent write')")
  check(c.lua("return #told") == 0, "after :saveas and a crash of the engine :w works " .. c.lua("return table.concat(told, '\\n')"))

  pid = vim.fn.system({ "pgrep", "-P", c.lua("return vim.fn.getpid()"), "uraynus" })
  c.lua("vim.uv.kill(..., 'sigkill') vim.cmd('silent edit!')", tonumber(pid))
  check(c.lua("return nb.bufs[buf] ~= nil and vim.fn.getline(1)") == "# %%", ":edit in the moment the engine dies still shows a notebook")
  stop(c)
end

-- ───────────── code that isn't what ran ─────────────
do
  local c = start({ { "import time; time.sleep(0.6); 1/0" }, { "x = 1", "code", "old\n" } })
  c.keys("\\jr]jccx = 2<Esc>\\jr")
  is(c, 2, "aborted")
  local function stale()
    return c.lua("local x = cells.layout(buf)[2] return cells.is_stale(x, nb.bufs[buf].cells[x.id])")
  end
  check(stale(), "a cell that was skipped still has the output of its old text")
  c.lua("vim.cmd('1') vim.api.nvim_buf_set_lines(buf, 1, 2, false, { 'time.sleep(0.3)' })")
  c.keys("2\\jr")
  is(c, 2, "done")
  check(not stale(), "and not once it ran")
  stop(c)
end

-- ───────────── loaded again while it runs ─────────────
do
  local c = start({ { "import time; time.sleep(1.2)" }, { "x = 1\nx" } })
  c.keys("\\jr]j\\jrjccx = 2<Esc>")
  is(c, 1, "running")
  local started = c.lua("return nb.bufs[buf].cells.cell1.started")
  c.lua("vim.cmd('silent write | enew | bunload! ' .. buf .. ' | buffer ' .. buf)")
  check(c.lua("return nb.bufs[buf].cells.cell1.started") == started, "a cell that runs keeps its clock")
  is(c, 2, "done")
  check(c.lua("return cells.is_stale(cells.layout(buf)[2], nb.bufs[buf].cells.cell2)"), "one that waited ran with the text it had then")
  stop(c)
end

-- ───────────── an autosave plugin while a formatter works ─────────────
do
  local c = start({ { "x = 1", "code", "out\n" } }, { setup = setup .. [[
    require("uraynus.config").options.format_on_save = true
    package.loaded.conform = {
      list_formatters = function() return {} end,
      format = function(_, done)
        vim.wait(300)
        local at = vim.fn.search("x = 1", "nw")
        vim.api.nvim_buf_set_lines(0, at - 1, at, false, { "x = 11" })
        done()
      end,
    }
  ]] })
  local seen = {}
  c.keys("Goy = 2<Esc>")
  c.lua("local path = ... vim.fn.timer_start(100, function() vim.cmd('silent! wall') _G.between = table.concat(vim.fn.readfile(path), ' ') end)", c.path)
  c.api("input", ":w<CR>")
  check(wait(c, "between ~= nil and vim.fn.getline(2) == 'x = 11' and not vim.bo.modified", 3000), "a save while the formatter works")
  seen[1], seen[2] = c.lua("return between"), table.concat(vim.fn.readfile(c.path), " ")
  for i, text in ipairs(seen) do
    local ok, json = pcall(vim.json.decode, text)
    check(ok and json.cells[1].outputs[1] ~= nil, ("the file is a notebook %s"):format(i == 1 and "after the save in between" or "in the end") .. (ok and "" or ": " .. text))
  end
  check(c.lua("return #told") == 0, "without a word " .. c.lua("return table.concat(told, [[ ]])"))
  stop(c)
end

-- `autocmd InsertLeave * write` in somebody's config
do
  local c = start({ { "x = 1", "code", "out\n" } })
  c.lua("vim.cmd('autocmd InsertLeave * silent! write')")
  c.keys("Goy = 2<Esc>")
  local text = table.concat(vim.fn.readfile(c.path), " ")
  local ok, json = pcall(vim.json.decode, text)
  check(ok and json.cells[1].outputs[1] ~= nil and text:find("y = 2") ~= nil, "a write in an autocommand leaves a notebook behind " .. (ok and "" or text))
  check(not c.lua("return vim.bo.modified"), "and it is saved")
  stop(c)
end

-- ───────────── leaving while a cell runs ─────────────
do
  local c = start({ { "import time; print('go'); time.sleep(3); print('end')" } })
  c.keys("\\jr")
  is(c, 1, "running")
  for _, command in ipairs({ "wqa", "wq", "x", "qa", "q" }) do
    c.api("input", ":silent! " .. command .. "<CR>")
    vim.wait(60)
    check(pcall(c.api, "eval", "1"), (":%s doesn't end a cell that runs"):format(command))
  end
  c.keys(":w<CR>")
  check(c.lua("return vim.fn.getline(1)") == "# %%" and c.find("still running", 1, true) ~= nil, ":w says why")
  check(is(c, 1, "done"), "it ends by itself")
  c.api("input", ":wq<CR>")
  check(vim.wait(3000, function() return not pcall(c.api, "eval", "1") end), "then :wq quits")
  check(table.concat(vim.fn.readfile(c.path)):find("end%f[%W]") ~= nil, "with all of the output")
end

-- ───────────── a session with several notebooks after a crash ─────────────
do
  local size = { env = { XDG_STATE_HOME = vim.fn.tempname() }, setup = [[
    _G.asked, _G.told = {}, {}
    vim.notify = function(m) told[#told + 1] = m end
    vim.ui.select = function(items, opts, done) asked[#asked + 1] = { opts.prompt, items[1], done } end
  ]] }
  local c = start({ { "a = 1" } }, size)
  local paths = { c.path, c.path .. "2.ipynb" }
  vim.fn.writefile(vim.fn.readfile(c.path), paths[2])
  c.keys("ccfirst = 1<Esc>")
  c.lua("vim.cmd.edit(...)", paths[2])
  c.keys("jccsecond = 2<Esc>")
  vim.wait(10000, function()
    return #vim.fn.glob(size.env.XDG_STATE_HOME .. "/lazy-uraynus/recovery/*.ipynb", false, true) == 2
  end, 50)
  vim.uv.kill(c.lua("return vim.fn.getpid()"), "sigkill")
  vim.wait(1500, function() -- its engine lets go of the notebooks
    return #vim.fn.glob(size.env.XDG_STATE_HOME .. "/lazy-uraynus/recovery/*.lock", false, true) == 0
  end, 20)
  c = child.new(vim.tbl_extend("force", { columns = 90, lines = 40 }, size))
  c.lua("for i, path in ipairs({ ... }) do vim.cmd((i == 1 and 'edit ' or 'tabedit ') .. path) end", paths[1], paths[2])
  c.settle()
  check(c.lua("return #asked") == 1 and c.lua("return asked[1][1]"):find("2.ipynb", 1, true), "one question at a time, about the notebook in focus")
  c.lua("asked[1][3](asked[1][2])")
  c.settle()
  check(c.lua("return vim.fn.getline(2)") == "second = 2", "its changes are back")
  c.keys("gt")
  check(wait(c, "#asked == 2", 2000), "the other one asks when one gets there")
  c.lua("asked[2][3](asked[2][2])")
  c.settle()
  check(c.lua("return vim.fn.getline(2)") == "first = 1", "and has them too")
  stop(c)
end

-- ───────────── lines that go away under something ─────────────
do
  local c = start({ { "import time\nx = 1" }, { "y = 2" }, { "time.sleep(0.5); print('peek')" } })
  c.keys("\\jr")
  is(c, 1, "done")
  c.keys("G\\jl:%d<CR>")
  wait(c, "nb.bufs[buf].cells.selection.state == 'done'")
  c.settle()
  check(c.lua("return #told") == 0, "the lines that run are deleted meanwhile " .. c.lua("return table.concat(told, '\\n')"))

  c.keys("u")
  c.lua([[
    local viewer = require("uraynus.viewer")
    local ask = viewer.ask
    viewer.ask = function(b, what, args, done)
      ask(b, what, args, function(...)
        vim.cmd("noautocmd bdelete! " .. b)
        nb.detach(b)
        done(...)
      end)
    end
    require("uraynus.variables").open()
  ]])
  vim.wait(400)
  check(c.errors() == "", "a notebook is closed before the kernel says what variables it has")
  stop(c)
end

-- ───────────── drawing ─────────────
do
  local c = start({ { "for i in range(9): print('out', i)" }, { "b = 2" }, { "c = 3\n" .. ("x = 1\n"):rep(40) } })
  c.keys("gg\\jr")
  is(c, 1, "done")
  c.settle()
  c.lua("local c = cells.layout(buf)[2] vim.fn.winrestview({ topline = c.start + 1, lnum = c.first + 1, topfill = 4 })")
  c.settle()
  local corner
  for _, row in ipairs(c.screen()) do
    corner = corner or row:find("┓", 1, true) and row
  end
  see(c, corner ~= nil and corner:find("┏", 1, true) ~= nil and c.find("out 8") ~= nil and c.find("out 1") == nil,
    "a cell keeps its corner when the output above it is partly scrolled away")
  stop(c)
end

do
  local c = start({ { "# Part", "markdown" }, { "a = 1" }, { "words\n\n# Next", "markdown" }, { "import time; time.sleep(60)" } })
  c.keys("G\\jrggzc")
  is(c, 4, "running")
  c.settle()
  local line = c.find("Part")
  see(c, line ~= nil and c.screen()[line]:find("2 cells", 1, true) ~= nil and c.screen()[line]:find("running") == nil,
    "a closed section ends where a heading further down in a cell starts the next one")
  stop(c)
end

do
  local long = "import threading, time; threading.Thread(target=lambda: [time.sleep(0.2), print('late')]).start()"
  local c = start({ { "a = 1" }, { long }, { "b = 1\nc = 2\nd = 3" }, { "e = 5" } })
  c.keys(":5<CR>ztGkkkkkJ")
  local _, _, row = c.find(".start()")
  see(c, row and row:find("│$"), "a wrapped line keeps its right edge when lines below go away")

  --- Is the screen the same when everything is drawn anew?
  local function right(message)
    c.settle()
    local before = c.screen()
    c.lua("view.reset_all()")
    c.settle()
    local same = vim.deep_equal(before, c.screen())
    if not check(same, message) then
      print("\n" .. table.concat(before, "\n"))
      c.show()
    end
  end
  c.keys("gg:vsplit<CR>zM<C-w>wzMGzo")
  right("folds in two windows")
  c.keys("Go<CR># %%<CR>f = 6<Esc>\\jtu")
  right("a cell more")
  c.keys("gg<C-w>w3\\jt")
  right("cells change their kind")
  c.keys("<C-w>w:only<CR>zRzM:undo 0<CR>")
  right("undo under closed folds")
  c.keys("ggzjddzjzoddzku")
  right("a fold loses its blank line")
  stop(c)
end
finish()
