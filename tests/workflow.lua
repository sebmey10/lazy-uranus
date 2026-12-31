-- Everyday work with a kernel: running a selection, the output window, messages, questions,
-- restarts: nvim --headless -u NONE -c "luafile tests/workflow.lua"   (needs ipykernel)
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

local setup = [[
  vim.g.mapleader = " "
  _G.told = {}
  vim.notify = function(m) told[#told + 1] = m end
]]
local function start(size)
  return child.new(vim.tbl_extend("force", { lines = 50, columns = 100, setup = setup }, size or {}))
end

local function wait(c, code, ms)
  return vim.wait(ms or 30000, function()
    return c.lua("return (" .. code .. ") and true or false")
  end, 30)
end
local function cell_is(c, n, state, ms)
  return wait(c, ("(nb.bufs[buf].cells[(cells.layout(buf)[%d] or {}).id] or {}).state == '%s'"):format(n, state), ms)
end
local function to(c, n)
  c.lua("vim.api.nvim_win_set_cursor(0, { cells.layout(buf)[...].first + 1, 0 })", n)
end
local function told(c)
  return c.lua("local t = table.concat(told, ' / ') told = {} return t")
end
local function selection(c, state)
  return wait(c, ("(nb.bufs[buf].cells.selection or {}).state == '%s'"):format(state or "done"))
end

-- ───────────── running code that is no cell ─────────────
do
  local c = start()
  c.open({ { "x = 20\nx + 1", "code", "old\n" }, { "for i in range(3):\n    print('row', i)\n\nx * 2" }, { "words", "markdown" } })
  c.keys("j jl")
  check(selection(c), "a line runs")
  c.settle()
  check(c.find("no output") ~= nil, "and says that it is done")
  c.keys("j jl")
  selection(c, "queued")
  selection(c)
  c.settle()
  if not check(c.find("│ 21") ~= nil, "its value is shown in a small window") then
    c.show()
  end
  check(c.lua("local cs = nb.bufs[buf].cells.cell1 return cs.count .. cs.rendered.lines[1][1][1]") == "1old", "the cell keeps its number and output")
  check(not c.lua("return vim.bo.modified"), "and the notebook is unchanged")
  c.keys("k")
  c.settle()
  check(c.find("│ 21") == nil, "it goes away with the next move")
  to(c, 2)
  c.keys("jj")
  c.keys("Vj jl")
  selection(c)
  c.settle()
  check(c.find("│ 40") ~= nil, "a selection runs")
  c.keys(" jo")
  check(c.lua("return vim.bo.filetype") == "uraynus_output" and c.lua("return vim.fn.getline(1)") == "40", "<leader>jo opens it")
  c.keys("q")
  to(c, 1)
  c.keys("wviw jl")
  selection(c, "error")
  c.settle()
  check(c.find("invalid syntax") ~= nil or c.find("NameError") ~= nil, "a piece of a line runs too, and says what is wrong")
  c.keys("<Esc>j")
  to(c, 3)
  c.keys(" jl")
  check(told(c):find("no code here", 1, true) ~= nil, "text doesn't run")
  -- several cells
  to(c, 1)
  c.keys("VG:Uraynus run<CR>")
  check(cell_is(c, 1, "done") and cell_is(c, 2, "done"), ":Uraynus run with a selection")
  c.keys(" jC")
  to(c, 1)
  c.keys("VG jr")
  check(cell_is(c, 1, "done") and cell_is(c, 2, "done"), "a selection over several cells runs the cells")
  c.settle()
  check(c.find("row 2") ~= nil, "with output where it belongs")
  check(c.lua("return nb.bufs[buf].cells[cells.layout(buf)[2].id].count") == 4, "selections don't count")
  for _, at in ipairs({ "zt", "z-" }) do
    c.lua("vim.api.nvim_buf_set_lines(0, -1, -1, false, { '# %%', '[print(n) for n in range(20)] and None' }) vim.cmd('normal! G" .. at .. "')")
    c.settle()
    c.keys(" jl")
    vim.wait(300)
    selection(c)
    c.settle()
    if not check(c.find("[print(n)") ~= nil and c.find("│ 5 ") ~= nil, "a long result leaves the code in view, " .. at) then
      c.show()
    end
  end
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- ───────────── the output window ─────────────
do
  local c = start({ setup = setup .. [[
    local function paste() return copied end
    local function copy(lines) _G.copied = lines end
    vim.g.clipboard = { name = "test", copy = { ["+"] = copy, ["*"] = copy }, paste = { ["+"] = paste, ["*"] = paste } }
  ]] })
  local file = vim.fn.tempname() .. "_mod.py"
  vim.fn.writefile({ "def f(x):", "    y = x", "    return y / 0" }, file)
  c.open({
    { "for i in range(200): print('\\033[31mline', i, '\\033[0m')" },
    { ("import runpy\nf = runpy.run_path(%q)['f']\n\ndef g():\n    return f(1)\ng()"):format(file) },
    { "import time\nfor i in range(8):\n    print('tick', i, flush=True)\n    time.sleep(0.4)" },
    { "import warnings; warnings.warn('careful')" },
    { "pass" },
  })
  c.keys(" jr")
  cell_is(c, 1, "done")
  c.keys(" jo")
  check(c.lua("return vim.fn.line('$')") == 200 and c.lua("return vim.fn.line('.')") == 1, "all of a long output, from the top")
  check(c.lua([[
    local m = vim.api.nvim_buf_get_extmarks(0, -1, 0, -1, { details = true })
    return #m > 0 and m[1][4].hl_group ~= nil
  ]]), "in colour")
  c.keys("/line 150<CR>yy")
  check(c.lua("return vim.fn.getreg('\"')"):find("line 150"), "it can be searched and yanked")
  c.keys("<Esc>")
  check(c.lua("return vim.bo.filetype") == "python", "<Esc> closes it")
  c.keys(" jY")
  check(c.lua("return #vim.fn.getreg('+', 1, true)") == 200 and told(c):find("Copied 200 lines"), "<leader>jY copies the output")

  to(c, 2)
  c.keys(" jr")
  check(cell_is(c, 2, "error"), "a cell fails in a file")
  c.keys(" jo")
  local function on(pattern)
    c.lua("vim.fn.cursor(vim.fn.search(...), 1)", pattern)
  end
  on("^-*> 6 g()")
  c.keys("<CR>")
  check(c.lua("return vim.fn.getline('.')") == "g()", "<CR> on a traceback line goes to the line in the cell")
  c.keys(" jo")
  on("return f(1)")
  c.keys("gf")
  check(c.lua("return vim.fn.getline('.')") == "    return f(1)", "also in a function further up")
  c.keys(" jo")
  on("return y / 0")
  c.keys("gf")
  check(c.lua("return vim.fn.getline('.')") == "    return y / 0" and c.lua("return vim.fn.expand('%:t')"):find("_mod.py"), "and to the line in a file")
  c.keys(":b#<CR>")
  c.lua("vim.fn.delete(...)", file)

  to(c, 3)
  c.keys(" jr")
  c.keys(" jo")
  wait(c, "vim.fn.getline('$'):find('tick 3') ~= nil", 8000)
  local early = c.lua("return { vim.fn.line('.'), vim.fn.line('$') }")
  check(early[1] == early[2] and early[1] >= 3, "the window follows a cell that runs")
  c.keys("gg")
  wait(c, "vim.fn.getline('$'):find('tick 7') ~= nil", 8000)
  check(c.lua("return vim.fn.line('.')") == 1 and c.lua("return vim.fn.line('$')") == 8, "until the cursor leaves the end")
  c.keys("q")
  to(c, 5)
  told(c)
  c.keys(" jr")
  cell_is(c, 5, "done")
  c.keys(" jo jY jI")
  check(told(c):find("no output", 1, true) ~= nil, "a cell without output says so")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- ───────────── messages ─────────────
do
  local c = start({ setup = setup .. "require('uraynus.config').options.notify_after = 0.5" })
  c.open({ { "import time; time.sleep(0.8)" }, { "time.sleep(0.3)" }, { "time.sleep(0.4)" }, { "time.sleep(0.6); 1/0" } })
  c.keys(" jr")
  cell_is(c, 1, "done")
  vim.wait(100)
  check(told(c) == "", "nothing is said about a cell one is looking at")
  c.keys(" jr:enew<CR>")
  c.lua("_G.nbuf = vim.fn.bufnr('#')")
  check(wait(c, "#told > 0", 5000), "a run that ends elsewhere is told")
  local text = told(c)
  check(text:find("^Done after") ~= nil and not text:find("/"), text)
  c.keys(":b#<CR>")
  to(c, 2)
  c.keys("2 jr:enew<CR>")
  wait(c, "#told > 0", 5000)
  text = told(c)
  check(text:find("^2 cells done after") ~= nil, "several cells are one message: " .. text)
  c.keys(":b#<CR>")
  c.lua("vim.api.nvim_exec_autocmds('FocusLost', {})")
  c.lua("_G.sent = nil vim.api.nvim_ui_send = function(s) sent = s end")
  to(c, 4)
  c.keys(" jr")
  wait(c, "#told > 0", 5000)
  text = told(c)
  check(text:find("^Failed after .-ZeroDivisionError") ~= nil, "a failure too, when the terminal has no focus: " .. text)
  check(c.lua("return sent") ~= nil, "and the terminal is told")
  c.lua("sent = nil")
  to(c, 1)
  c.keys(" jr")
  cell_is(c, 1, "running")
  vim.wait(550)
  c.keys(" ji")
  cell_is(c, 1, "error")
  vim.wait(100)
  check(told(c) == "" and c.lua("return sent == nil"), "not when it was stopped")
  local sequences = c.lua([[
    local s = require("uraynus.notify").sequence
    return {
      s({ TERM = "xterm-kitty" }, "a;b", "c\27]d"), s({ TERM = "foot" }, "a", "b"),
      s({ TERM = "tmux-256color", TMUX = "x" }, "a", "b"), s({ TERM = "xterm" }, "a", "b"),
    }
  ]])
  check(vim.deep_equal(sequences, {
    "\27]99;i=uraynus:d=0;a b\27\\\27]99;i=uraynus:d=1:p=body;c ]d\27\\", "\27]777;notify;a;b\27\\", "\a", "\a",
  }), "each terminal gets what it knows")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- ───────────── questions ─────────────
do
  -- Neovim's own prompt blocks the child, so use one that doesn't
  local ask = setup .. [[
    vim.ui.input = function(opts, done) _G.asked = { prompt = opts.prompt, done = done } end
  ]]
  local c = start({ setup = ask })
  c.open({ { "names = []\nwhile len(names) < 2:\n    names.append(input('Name? '))\nprint(names)" }, { "print('after')" } })
  local function answer(value)
    local ok = wait(c, "asked ~= nil", 10000)
    local prompt = ok and c.lua("return asked.prompt")
    c.lua("local a = asked asked = nil a.done(...)", value)
    return prompt
  end
  c.keys(" jr")
  check(answer("Ada") == "Name? " and answer("Bob") == "Name? ", "input() in a loop asks each time")
  check(cell_is(c, 1, "done") and c.lua("return vim.inspect(nb.bufs[buf].cells.cell1.rendered.lines)"):find("Bob"), "and gets the answers")
  c.keys(" jr")
  answer(nil)
  check(cell_is(c, 1, "error", 5000), "<Esc> stops the cell instead of asking for ever")
  -- while the user is elsewhere
  told(c)
  c.keys(" jr:enew<CR>")
  wait(c, "#told > 0", 5000)
  check(told(c):find("asks: Name?", 1, true) ~= nil and c.lua("return asked == nil"), "elsewhere there is a message, not a prompt")
  c.keys(":b#<CR>")
  check(answer("Cid") == "Name? ", "it asks when one comes back")
  wait(c, "asked ~= nil", 5000)
  c.lua("asked = nil")
  c.keys(" ji")
  check(cell_is(c, 1, "error", 5000), "a cell that waits for an answer can be stopped")
  -- while typing
  c.keys("Go")
  c.lua("require('uraynus.actions').go_to_number(vim.v.count)")
  c.keys("<Esc>u")
  to(c, 1)
  c.keys(" jri")
  vim.wait(500)
  check(c.lua("return asked == nil"), "it doesn't open while one is typing")
  c.settle()
  check(c.find("waits for your answer") ~= nil, "the cell says that it waits")
  c.keys("<Esc>")
  check(answer("Dee") == "Name? ", "it asks after <Esc>")
  answer("Eve")
  check(cell_is(c, 1, "done"), "and the cell ends")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- ───────────── restart, stop, going around ─────────────
do
  local c = start()
  c.open({ { "x = 1", "code", "old\n" }, { "print(x)" }, { "import time; time.sleep(30)" }, { "1/0" } })
  local function earlier(n)
    return c.lua("return (nb.bufs[buf].cells[cells.layout(buf)[...].id] or {}).earlier and true or false", n)
  end
  check(earlier(1), "outputs from the file are from an earlier session")
  c.keys(" ji")
  check(told(c) == "Nothing is running", "stop, with nothing to stop")
  to(c, 2)
  c.keys(" jU")
  check(cell_is(c, 2, "done") and cell_is(c, 1, "done"), "restart and run up to here")
  check(not earlier(1) and not earlier(2) and c.lua("return nb.bufs[buf].cells[cells.layout(buf)[3].id] == nil"), "that far and no further")
  to(c, 4)
  c.keys(" jr")
  cell_is(c, 4, "error")
  c.keys("gg]J")
  check(c.lua("return vim.fn.getline('.')") == "1/0", "]J goes to the cell that failed")
  to(c, 3)
  c.keys(" jrgg jg")
  cell_is(c, 3, "running")
  c.keys("gg jg")
  check(c.lua("return vim.fn.getline('.')"):find("sleep"), "<leader>jg goes to the running cell")
  check(c.lua("return nb.bufs[buf].cells[cells.layout(buf)[3].id].follow ~= nil"), "and keeps its output in view")
  c.keys("1 jg")
  check(c.lua("return vim.fn.getline('.')") == "x = 1", "with a number to that cell")
  c.keys("99 jg")
  check(told(c):find("No cell has the number 99"), "or says that there is none")
  c.keys(" ji")
  c.settle()
  check(cell_is(c, 3, "error", 5000), "stopped")
  c.keys("gg]J")
  check(c.lua("return vim.fn.getline('.')") == "1/0", "which is not a failure")
  c.keys(" j0")
  check(wait(c, "nb.bufs[buf].kernel.state == 'idle'"), "restarted")
  check(earlier(1) and earlier(2), "what is there is from an earlier session now")
  if not check(vim.wait(2000, function() return c.find("▾   old") == nil and c.find("▾   1") ~= nil end, 20), "and still shown") then
    c.show()
  end
  to(c, 2)
  c.keys(" jr")
  cell_is(c, 2, "error")
  check(not earlier(2) and earlier(1), "running a cell brings it up to date")
  c.lua("nb.send(buf, 'shutdown')")
  wait(c, "nb.bufs[buf].kernel.state == 'off'")
  c.keys("gg jJ jo jz jh jk<Esc>")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- ───────────── new notebooks, moved files ─────────────
do
  local c = start()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir .. "/with space", "p")
  dir = vim.fs.normalize(vim.uv.fs_realpath(dir)) -- a new file has one buffer per spelling
  c.lua("vim.cmd.cd((...))", dir)
  c.keys(":Uraynus new with space/a b<CR>")
  c.keys("x = 1<Esc>")
  check(vim.uv.fs_stat(dir .. "/with space/a b.ipynb") and c.lua("return vim.fn.getline(2)") == "x = 1", "new: a path with blanks, ready to type")
  c.keys(":Uraynus new with\\ space/<CR><Esc>")
  c.keys(":w<CR>:Uraynus new " .. dir .. "/deep/er<CR><Esc>")
  check(vim.uv.fs_stat(dir .. "/deep/er.ipynb") ~= nil, "new: folders are made")
  c.keys(":Uraynus new with space/<CR><Esc>")
  check(vim.uv.fs_stat(dir .. "/with space/Untitled.ipynb") ~= nil, "new: a folder gets Untitled.ipynb")
  c.keys(":Uraynus new deep/er.ipynb<CR>")
  check(c.lua("return vim.fn.expand('%:t') .. vim.api.nvim_get_mode().mode") == "er.ipynbn", "new: a file that exists is opened")
  c.lua("vim.o.hidden = false")
  c.keys("Ax<Esc>:Uraynus new other<CR><Esc>")
  c.lua("vim.o.hidden = true")
  check(c.lua("return vim.fn.expand('%:t') .. vim.fn.getbufinfo(...)[1].changed", dir .. "/deep/er.ipynb") == "other.ipynb1", "new: a notebook with changes stays in the background, also with 'nohidden'")
  c.keys(":b deep/er.ipynb<CR>:w<CR>")

  -- moved by a file explorer, the way snacks.nvim does it
  c.keys("cckept = 7<Esc> jr:w<CR>")
  cell_is(c, 1, "done")
  c.keys(":w<CR>")
  c.lua([[
    local from, new = vim.api.nvim_buf_get_name(0), ...
    vim.fn.rename(from, new)
    local old = vim.fn.bufnr(from)
    local b = vim.fn.bufadd(new)
    vim.bo[b].buflisted = true
    vim.cmd("buffer " .. b)
    vim.api.nvim_buf_delete(old, { force = true })
  ]], dir .. "/moved.ipynb")
  c.settle()
  check(c.lua("return nb.bufs[buf].kernel.state") == "idle", "a notebook that was moved keeps its kernel")
  c.keys("ccprint(kept)<Esc> jr")
  check(cell_is(c, 1, "done") and c.lua("return vim.inspect(nb.bufs[buf].cells[cells.layout(buf)[1].id].rendered.lines)"):find('"7"'), "and its variables")
  c.keys(":w<CR>")
  check(vim.uv.fs_stat(dir .. "/deep/er.ipynb") == nil and table.concat(vim.fn.readfile(dir .. "/moved.ipynb")):find("print%(kept%)"), "and is saved where it is now")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- ───────────── a Jupyter server ─────────────
local server = vim.env.JUPYTER_SERVER or vim.fn.exepath("jupyter-server")
if server == "" then
  print("skip the Jupyter server (no jupyter-server)")
else
  local token, socket = "s3cret", assert(vim.uv.new_tcp())
  socket:bind("127.0.0.1", 0)
  local port = socket:getsockname().port -- a free one
  socket:close()
  local job = vim.fn.jobstart({ server, "--port=" .. port, "--no-browser", "--allow-root" }, {
    env = { JUPYTER_TOKEN = token, PATH = vim.fs.dirname(server) .. (vim.fn.has("win32") == 1 and ";" or ":") .. vim.env.PATH },
    cwd = vim.fn.fnamemodify(vim.fn.tempname(), ":h"),
  })
  local url = ("http://127.0.0.1:%d"):format(port)
  vim.wait(60000, function()
    vim.fn.system({ "curl", "-sf", "--noproxy", "127.0.0.1", url .. "/api" })
    return vim.v.shell_error == 0
  end, 200)

  local c = start({ setup = setup .. [[
    vim.ui.select = function(items, opts, done)
      _G.offered = vim.tbl_map(opts.format_item or tostring, items)
      _G.pick = function(i) offered = nil done(items[i], i) end
    end
    _G.secrets = {}
    vim.fn.inputsecret = function() return table.remove(secrets, 1) or "" end
  ]] })
  c.open({ { "x = 3" }, { "print(x + 1)" } })
  c.keys(":Uraynus disconnect<CR>")
  check(told(c):find("not connected") ~= nil, "nothing to leave")
  c.keys(":Uraynus connect http://127.0.0.1:1/<CR>")
  check(wait(c, "#told > 1") and told(c):find("could not reach 127.0.0.1", 1, true) ~= nil, "a server that isn't there is an error")
  c.lua("secrets = { 'wrong' }")
  c.keys((":Uraynus connect %s/lab?token=nope<CR>"):format(url))
  check(wait(c, "#told > 1") and told(c):find("valid token") ~= nil, "a wrong token too")
  c.lua("secrets = { ... }", token)
  c.keys((":Uraynus connect %s<CR>"):format(url))
  check(wait(c, "offered ~= nil"), "without one it asks for the token")
  local offered = c.lua("return offered")
  check(offered[1]:find("start a new one"), "what there is: " .. table.concat(offered, " | "))
  c.lua("pick(1)")
  wait(c, "nb.bufs[buf].kernel.state == 'idle'")
  check(c.find("on 127.0.0.1", 1, true) ~= nil, "the toolbar says where the kernel is")
  c.keys("j jr")
  check(cell_is(c, 1, "done"), "a cell runs there")
  local all = c.lua([[
    vim.cmd("wshada! " .. vim.fn.tempname())
    return vim.inspect({ vim.fn.execute("history all"), vim.fn.execute("registers"), nb.bufs[buf], told, vim.fn.execute("messages") })
  ]])
  check(not all:find(token, 1, true) and not all:find("nope", 1, true), "the token is nowhere to be seen")
  c.keys(":Uraynus disconnect<CR>")
  check(wait(c, "#told > 0") and told(c):find("Its kernel goes on") ~= nil and c.find("not started") ~= nil, "leaving it")
  c.lua("secrets = { ... }", token)
  c.keys((":Uraynus connect %s<CR>"):format(url))
  wait(c, "offered ~= nil")
  check(c.lua("return offered[1]"):find("running") ~= nil, "it is still there: " .. (c.lua("return offered[1]") or ""))
  c.lua("pick(1)")
  wait(c, "nb.bufs[buf].kernel.state == 'idle'")
  to(c, 2)
  c.keys(" jr")
  check(cell_is(c, 2, "done") and c.lua("return vim.inspect(nb.bufs[buf].cells.cell2.rendered.lines)"):find('"4"'), "with its variables")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
  vim.fn.jobstop(job)
end
finish()
