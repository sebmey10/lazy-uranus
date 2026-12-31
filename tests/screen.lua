-- What is on the screen, and where the cursor is: nvim --headless -u NONE -c "luafile tests/screen.lua"
-- Keys and clicks go to a second Neovim (tests/lib/child.lua). No kernel needed.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

-- ───────────── the cursor never leaves the box ─────────────
do
  local c = child.new()
  c.open({ { "x = 1\n\ny = 2", "code", "out\n" }, { "# Title", "markdown" }, { "" }, { "z = 3" } })
  local function inside(what)
    local row, col = c.cursor()
    local line = c.screen()[row]
    local column = line:match("^%s*%d+ ┃     ") or line:match("^%s*%d+ ┃ ▶   ") or line:match("^%s*%d+ ┗━━━━━")
    local code = vim.api.nvim_strwidth(column or "") + 1 -- where code starts
    local at = c.lua("return vim.fn.getline('.') == '' and 1 or vim.fn.virtcol('.')")
    if not check(column ~= nil and col == code + at - 1, "the cursor stays in the box: " .. what) then
      print(("     cursor at %d,%d, code starts at %d: %s"):format(row, col, code, line))
      c.show()
    end
  end
  c.keys("jj")
  inside("empty line inside a cell")
  c.keys("i")
  inside("insert mode on an empty line")
  c.keys("abc")
  inside("typed on the empty line")
  c.keys("<Esc>u")
  inside("undo on the empty line")
  c.keys("jo")
  inside("o after the last line")
  c.keys("<CR><CR>")
  inside("Enter twice at the end of a cell")
  c.keys("<Esc>")
  inside("back in normal mode at the end of a cell")
  c.keys("u")
  c.keys("j")
  inside("the blank line between two cells")
  c.keys("kO")
  inside("O above the last line")
  c.keys("<Esc>ucc")
  inside("cc")
  c.keys("<Esc>u0i    <Esc>")
  c.keys("cc<Esc>u")
  c.keys("o   <Esc>")
  inside("a line with only spaces")
  c.keys("u4j")
  c.lua("vim.api.nvim_win_set_cursor(0, { nb.layout(buf)[3].first + 1, 0 })")
  inside("an empty cell")
  c.keys("i")
  inside("an empty cell, insert mode")
  c.keys("<Esc>")
  c.keys("\\")
  c.lua("require('uraynus.actions').insert('below')")
  inside("a new cell")
  c.keys("i")
  inside("a new cell, insert mode")
  c.keys("<Esc>Go")
  inside("o on the last line of the buffer")
  c.keys("<Esc>")
  inside("the last, empty line of the buffer")
  c.lua("vim.api.nvim_win_set_cursor(0, { 2, 0 })")
  local before = c.lua("return vim.api.nvim_buf_get_lines(0, 0, 3, false)")
  for _, key in ipairs({ "i", "<BS>", "<C-u>", "y", "<BS>", "<BS>" }) do
    c.keys(key)
  end
  inside("<BS> at the start of a cell")
  check(vim.deep_equal(before, c.lua("return vim.api.nvim_buf_get_lines(0, 0, 3, false)")), "<BS> doesn't join a cell with its edge")
  check(c.lua("return nb.layout(buf)[1].id") == "cell1", "it is still the same cell")
  c.keys("<Esc>ggdG")
  c.keys("i# %%<CR>")
  inside("a cell typed by hand")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- ───────────── a box is closed on every row ─────────────
--- Every row from a top edge to its bottom edge ends in the same screen column.
local function boxes_closed(c, what)
  local width, bad
  local boxes = 0
  local screen = c.screen()
  for r = 1, #screen - 2 do -- without the status line and the command line
    local line = screen[r]
    if line:find("┏━━━━", 1, true) or line:find("╭────", 1, true) then
      width = vim.api.nvim_strwidth(line)
      boxes = boxes + 1
      bad = bad or not (vim.endswith(line, "┓") or vim.endswith(line, "╮")) and r
    elseif width then
      bad = bad or vim.api.nvim_strwidth(line) ~= width and r
      if line:find("┗━━━━", 1, true) or line:find("╰────", 1, true) then
        width = nil
      end
    end
  end
  if not check(not bad and boxes > 0, what) then
    print("     row " .. tostring(bad))
    c.show()
  end
end

do
  local long = "result = some_function(" .. ("argument, "):rep(20) .. ")"
  local list = { { "a = 1\n" .. long .. "\nb = 2", "code", "one\ntwo\n" }, { "text", "markdown" }, { "c = 3\nd = 4" } }
  for _, width in ipairs({ 30, 60, 80, 200 }) do
    local c = child.new({ columns = width, lines = 24, setup = "require('uraynus.config').options.wrap = false vim.o.wrap = false" })
    c.open(list)
    boxes_closed(c, ("boxes are closed, %d columns"):format(width))
    c.keys("jj$")
    boxes_closed(c, ("scrolled sideways, %d columns"):format(width))
    check(c.errors() == "", ("no errors, %d columns %s"):format(width, c.errors()))
    c.stop()
  end
  local c = child.new({ columns = 60, lines = 24 })
  c.open(list)
  local rows = {}
  for r, line in ipairs(c.screen()) do
    rows[r] = line:gsub("^.-┃ .   ", ""):gsub("┃$", "")
  end
  check(table.concat(rows):gsub("%s+", ""):find(long:gsub("%s+", ""), 1, true) ~= nil, "a wrapped line shows every character")
  c.lua("vim.api.nvim_win_set_width(0, 60) vim.o.columns = 90")
  c.settle()
  boxes_closed(c, "boxes follow the new size")
  c.stop()
end

do -- text above the first cell, a long title, a cursor that moves without an event
  local c = child.new({ lines = 30 })
  c.open({ { "a = 1" }, { ("name_"):rep(20) .. " = 1", "code" }, { "b = 2" } })
  c.keys("ggOtop = 1<Esc>")
  boxes_closed(c, "a cell written above the first one")
  check(c.lua("return vim.api.nvim_buf_get_lines(buf, 0, 3, false)[2]") == "top = 1", "it got an edge")
  c.keys("u")
  check(c.lua("return vim.api.nvim_buf_get_lines(buf, 0, 3, false)[2]") == "a = 1", "one undo takes it back")
  c.keys("ggO<Esc>")
  check(c.lua("return vim.fn.getline(1)") == "# %%", "a blank line above it goes away")
  c.keys("4GJ")
  if vim.fn.has("nvim-0.13") == 1 then -- before that, hidden text takes its room when lines wrap
    boxes_closed(c, "a title longer than the window")
    c.keys("A x<Esc>")
    boxes_closed(c, "after typing in it")
  end
  c.keys("gg/b = 2") -- still in the command line
  local row = c.find("b = 2  ")
  check(row and c.screen()[row]:find("▶") ~= nil, "the box that is found while searching is the selected one")
  c.keys("<Esc>")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

do -- LazyVim restores the last cursor position, and for a new file that is line 1
  local c = child.new({ setup = "vim.api.nvim_create_autocmd('BufReadPost', { command = 'call cursor(1, 1)' })" })
  c.open({ { "a = 1" } })
  c.lua("vim.cmd.bwipeout() vim.cmd.edit(...)", c.path)
  check(c.lua("return vim.fn.line('.')") == 2, "a notebook opens with the cursor in its first cell")
  c.stop()
end

do -- wide characters that have no room at the end of a row
  local c = child.new({ columns = 40, lines = 30 })
  c.open({ { "s = '日本語のテキスト、とても長い文字列' + '🎉🎊 emoji' + 'x'  # コメント" } })
  local open = {}
  for width = 24, 60 do
    c.lua("vim.o.columns = ...", width)
    c.settle()
    for _, line in ipairs(vim.list_slice(c.screen(), 1, 28)) do
      if (line:find("┃") or line:find("│")) and vim.api.nvim_strwidth(line) < width then
        open[#open + 1] = width .. ": " .. line
      end
    end
  end
  check(#open == 0, "boxes with wide characters are closed at every width " .. table.concat(open, "\n"))
  c.keys(":set ambiwidth=double<CR>")
  check(c.find("+--") and not c.find("┏"), "where lines are two columns wide, boxes are made of others")
  c.stop()
end

-- ───────────── moving the cursor moves nothing else ─────────────
do
  local c = child.new({ lines = 50 })
  c.open({
    { "a1 = 1\n\na2 = 2", "code", "out1\n" },
    { "b1 = 1" },
    { "# Head1\n\n|cc1|cc2|\n|-|-|\n|cc3|cc4|", "markdown" },
    { "Text1", "markdown" },
    { "" },
    { "d1 = 1", "code", "out2\nout3\n" },
    { "e1 = 1" },
  })
  --- The screen row of every word that has a number in it.
  local function where()
    local at = {}
    for r, line in ipairs(c.screen()) do
      for word in line:sub(5):gmatch("%a+%d+") do
        at[#at + 1] = word .. " " .. r
      end
    end
    return table.concat(at, ", ")
  end
  local before, moved = where(), nil
  for key in ("jjjjjjjjjjjjjjjjjjjjjjjjjjjjjjkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk"):gmatch(".") do
    c.keys(key)
    if where() ~= before and not moved then
      moved = c.lua("return vim.fn.line('.')")
      c.show()
    end
  end
  check(not moved, "nothing moves when the cursor does" .. (moved and ": it did at line " .. moved or ""))
  c.keys("gg3jo")
  check(where() ~= before, "a new line does make room")
  c.keys("<Esc>u")
  check(where() == before, "and undo takes it back")
  c.stop()
end

-- ───────────── a notebook is not a big file ─────────────
do
  -- what snacks.nvim's bigfile (on in LazyVim) does with every file over 1.5 MB, or with more
  -- than 1000 bytes a line: a notebook with some plots is that, its buffer isn't
  local c = child.new({ setup = [[
    vim.cmd("filetype on")
    vim.filetype.add({ pattern = { [".*"] = function() return "bigfile" end } })
    _G.types = {}
    vim.api.nvim_create_autocmd("FileType", { callback = function(ev) table.insert(_G.types, ev.match) end })
  ]] })
  c.open({ { "a = 1" } })
  c.keys(":e!<CR>")
  local types = c.lua("return _G.types")
  check(#types > 0 and not vim.tbl_contains(types, "bigfile"), "a notebook with plots is not a big file: " .. table.concat(types, " "))
  c.stop()
end

-- ───────────── another plugin's input box, one row high ─────────────
do
  local c = child.new()
  c.open({ { "a = 1" } })
  c.lua([[vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true,
    { relative = "editor", row = 5, col = 5, width = 20, height = 1, style = "minimal" })]])
  c.keys("<C-w>c:1split<CR>")
  check(c.errors() == "", "no room for a toolbar is no error " .. c.errors())
  c.stop()
end

-- ───────────── running a cell again doesn't make the rest jump ─────────────
do
  local c = child.new()
  c.open({ { "a = 1", "code", "one\ntwo\nthree\n" }, { "b = 2" } })
  local before = c.find("b = 2")
  --- Does the cell below end up in this row, with `lines` above it?
  local function becomes(run, lines, row)
    c.lua([[
      local run, lines = ...
      local x = nb.layout(buf)[1]
      local cs = nb.bufs[buf].cells[x.id]
      cs.state, cs.count = run, 1
      cs.rendered = { lines = vim.tbl_map(function(l) return { { l } } end, lines), images = {}, files = {}, truncated = 0 }
      view.touch(buf, x)
    ]], run, lines)
    local shown = lines[#lines]
    return vim.wait(3000, function()
      return c.find("b = 2") == row and (shown and c.find(shown) or not shown and not c.find("two")) and true
    end, 10)
  end
  check(becomes("running", {}, before), "it starts: the old output goes, its room stays")
  check(becomes("running", { "first" }, before), "the first line comes")
  check(becomes("running", { "a", "b", "c", "fourth" }, before + 1), "more than last time makes room")
  check(becomes("done", { "last" }, before - 2), "done: as long as it is")
  c.stop()
end

do -- an output above pushes the cell one types in down
  local c = child.new({ lines = 20 })
  c.open({ { "a = 1" }, { "b = 2" } })
  c.keys("GA3")
  vim.wait(400)
  c.lua([[
    local x = nb.layout(buf)[1]
    nb.bufs[buf].cells[x.id] = { state = "done", count = 1, rendered = { lines = {}, images = {}, files = {}, truncated = 0 } }
    for i = 1, 14 do nb.bufs[buf].cells[x.id].rendered.lines[i] = { { "line " .. i } } end
    view.touch(buf, x)
  ]])
  c.settle()
  check(c.find("b = 23") ~= nil and c.find("+ Code ━") ~= nil, "its box stays whole on the screen")
  c.stop()
end

do -- LazyVim's 'splitkeep': a panel that opens below must not cover the cursor
  local c = child.new({ lines = 40, setup = "vim.o.splitkeep, vim.o.scrolloff = 'screen', 4" })
  c.open({ { "a = 1", "code", ("line\n"):rep(12) }, { ("x\n"):rep(14) .. "last = 1" }, { "b = 2" } })
  c.keys("/last<CR>")
  c.lua("vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, { split = 'below', win = -1, height = 12 })")
  c.settle()
  check(c.lua("return vim.fn.winline() <= vim.fn.winheight(0)") and c.find("last = 1") ~= nil, "the cursor stays in a window that gets smaller")
  c.stop()
end

do -- the cursor in a closed fold is drawn on it
  local c = child.new({ lines = 30 })
  c.open({ { "a = 1", "code", "one\ntwo\n" }, { "b = 2\nc = 3" }, { "d = 4" } })
  c.keys("/c = 3<CR>zc")
  c.settle()
  check(c.find("▸   b = 2") == c.cursor(), "the cursor is on the closed fold")
  c.keys("zo")
  c.settle()
  check(c.lua("return vim.fn.getline('.')") == "c = 3", "and back in its line when that opens")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

do -- folds of a window that isn't the current one
  local c = child.new({ lines = 30, columns = 120 })
  c.open({ { "a = 1", "code", "one\ntwo\n" }, { "b = 2" }, { "c = 3" } })
  c.keys(":vsplit<CR>zM<C-w>w")
  c.lua([[
    local other = vim.fn.win_getid(vim.fn.winnr("#"))
    vim.api.nvim_win_call(other, function() vim.cmd("normal! zR") end)
    _G.syncs, _G.sync = 0, view.sync
    view.sync = function(...) syncs = syncs + 1 return sync(...) end
  ]])
  c.settle()
  local _, boxes = c.screen()[c.find("b = 2")]:gsub("│     b = 2", "")
  check(boxes == 2, "a fold opened in another window: its boxes are whole")
  local before = c.lua("return syncs")
  vim.wait(200)
  check(c.lua("return syncs") <= before + 1, "nothing goes on when nothing happens")
  c.stop()
end

-- ───────────── outputs follow their cells ─────────────
do
  local c = child.new({ lines = 40 })
  c.open({ { "a = 1", "code", "first\n" }, { "b = 2", "code", "second\n" }, { "c = 3", "code", "third\n" } })
  --- Outputs on screen, top to bottom, each after the code it was found under.
  local function outputs()
    local out, code = {}, nil
    for _, line in ipairs(c.screen()) do
      code = line:match("%d [┃│].-  (%a = %d)") or code
      local text = line:match("▾   (%a+)")
      if text then
        out[#out + 1] = code:sub(1, 1) .. ":" .. text
      end
    end
    return table.concat(out, " ")
  end
  local function shows(want, what)
    local got = outputs()
    if not check(got == want, what) then
      print("     " .. got)
      c.show()
    end
  end
  shows("a:first b:second c:third", "outputs under their cells")
  c.lua("vim.api.nvim_win_set_cursor(0, { nb.layout(buf)[2].row + 1, 0 })")
  c.keys("3dd")
  shows("a:first c:third", "a deleted cell takes its output with it")
  c.keys("u")
  shows("a:first b:second c:third", "undo brings it back")
  c.keys("3dd")
  c.lua("nb.sync(buf)")
  c.keys("u")
  shows("a:first b:second c:third", "undo brings it back after the engine forgot the cell")
  c.keys("3ddGp")
  shows("a:first c:third b:second", "cut and pasted at the end")
  c.keys("uu")
  c.lua("vim.api.nvim_win_set_cursor(0, { nb.layout(buf)[2].row + 1, 0 })")
  c.keys("\\jd")
  c.keys("\\jp")
  shows("a:first c:third b:second", "cut and pasted with the notebook's keys")
  c.keys("uu")
  shows("a:first b:second c:third", "both undone")
  c.keys("<C-r><C-r>")
  shows("a:first c:third b:second", "and redone")
  c.keys("uu")
  c.lua("require('uraynus.actions').move(1)")
  shows("a:first c:third b:second", "moved down")
  c.keys("u")
  shows("a:first b:second c:third", "move undone")
  c.keys("gg3yyP")
  shows("a:first b:second c:third", "a copied cell has no output of its own")
  c.keys("u")
  c.lua("vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '# %%', 'a = 10', '', '# %%', 'b = 20', '', '# %%', 'c = 30' })")
  c.settle()
  shows("a:first b:second c:third", "everything rewritten by a formatter")
  c.keys("u")
  c.keys(":%s/=/==/<CR>")
  c.keys(":%s/==/=/<CR>")
  shows("a:first b:second c:third", "after :s over all cells")
  c.lua("require('uraynus.actions').set_kind('markdown')")
  c.settle()
  c.keys("u")
  shows("a:first b:second c:third", "turned into text and back")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- ───────────── typing a cell by hand, its marker readable meanwhile ─────────────
do
  local c = child.new()
  c.open({ { "a = 1", "code", "out\n" } })
  c.keys("Go<CR># %% [mark")
  check(c.find("# %% [mark") ~= nil, "the marker line can be read while it is typed")
  c.keys("down]")
  check(c.find("# %% [markdown]") ~= nil, "also when it is complete")
  c.keys("<CR># Hello **you**<Esc>")
  check(not c.find("# %%"), "the marker is hidden after that")
  check(c.lua("return nb.layout(buf)[2].kind") == "markdown", "and made a text cell")
  check(c.find("**you**") ~= nil, "the cursor's line shows its source")
  c.keys("gg")
  check(c.find("Hello you") ~= nil and not c.find("**you**"), "and is rendered when the cursor leaves")
  c.stop()
end

-- ───────────── windows ─────────────
do
  local options = { "statuscolumn", "winbar", "conceallevel", "concealcursor", "cursorlineopt", "number", "relativenumber", "signcolumn", "foldcolumn", "wrap" }
  local c = child.new({ columns = 120, setup = "vim.o.statuscolumn = '%s%l MINE '" })
  local read = "local t = {} for _, o in ipairs(...) do t[o] = vim.wo[o] end return t"
  c.lua("vim.cmd.edit(vim.fn.tempname() .. '.py')")
  local before = c.lua(read, options)
  c.lua("_G.other = buf")
  c.open({ { "a = 1", "code", "out\n" }, { "b = 2" } })
  check(c.find("MINE ┏━━━━") ~= nil, "the user's own status column stays in front of the boxes")
  c.lua("vim.cmd.buffer(_G.other)")
  check(vim.deep_equal(before, c.lua(read, options)), "the window is as it was when another buffer is shown")
  c.lua("vim.cmd.buffer('#')")
  c.settle()
  check(c.find("MINE ┏━━━━") ~= nil, "and has boxes again with the notebook")
  c.lua("vim.cmd('split') vim.cmd.buffer(_G.other)")
  check(vim.deep_equal(before, c.lua(read, options)), "a split that shows another buffer")
  c.lua("vim.cmd.close()")

  c.lua("vim.cmd('vsplit') vim.cmd('vertical resize 40')")
  c.settle()
  local line = c.screen()[2]
  local _, tops = line:gsub("┏━━━━", "")
  local ends = vim.api.nvim_strwidth(line:match("^.-┓"))
  if not check(tops == 2 and ends == 40 and vim.api.nvim_strwidth(line) == 120, "two windows of different widths, both boxes closed") then
    c.show()
  end
  local count = c.lua("return #vim.tbl_keys(view.views)")
  c.lua("vim.cmd.close()")
  check(count == 2 and c.lua("return #vim.tbl_keys(view.views)") == 1, "a closed window is forgotten")

  c.lua([[
    local win = vim.api.nvim_open_win(buf, true, { relative = "editor", row = 3, col = 20, width = 50, height = 12, style = "minimal", border = "single" })
  ]])
  c.settle()
  c.settle()
  if not check(c.find("│┏━━━━ 1") ~= nil or c.find("MINE ┏━━━━ 1") ~= nil, "a floating window has boxes") then
    c.show()
  end
  c.lua("vim.cmd.close()")
  c.settle()
  local rows = table.concat(c.screen(), "\n")
  check(select(2, rows:gsub("┏━━━━", "")) == 1, "nothing of it is left after closing it")

  -- options changed while the notebook is shown
  c.keys(":set nonumber signcolumn=yes<CR>")
  c.settle()
  boxes_closed(c, "boxes are closed after :set nonumber signcolumn=yes")
  c.keys(":set statuscolumn=%l\\ NEW\\ <CR>")
  c.settle()
  check(c.find("NEW ┏━━━━") ~= nil, "a new status column is taken over")
  c.lua("vim.fn.append(vim.fn.line('$'), vim.fn['repeat']({ 'x' }, 1200))")
  c.settle()
  boxes_closed(c, "boxes are closed after the line numbers got wider")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()

  -- no status column of one's own: signs and numbers as Neovim shows them
  c = child.new()
  c.open({ { "a = 1" } })
  c.lua("vim.fn.sign_define('T', { text = '>>' }) vim.fn.sign_place(1, '', 'T', buf, { lnum = 2 })")
  if not check(c.find(">>  2 ┃ ▶   a = 1") ~= nil, "signs and numbers without a status column") then
    c.show()
  end
  c.keys(":set nonumber<CR>")
  check(c.find(">>┃ ▶   a = 1") ~= nil, "signs only")
  c.stop()
end

-- ───────────── wrapped lines ─────────────
do
  local c = child.new({ columns = 60 })
  -- 47 of 50 columns, then a word that doesn't fit: the row ends in free columns
  c.open({ { ("a"):rep(46) .. "," .. ("b"):rep(20) .. "\nb = 2" }, { ("a"):rep(46) .. ", " .. ("b"):rep(20) } })
  boxes_closed(c, "the edge is there on a row that a word leaves early")
  c.keys("jA<Esc>")
  boxes_closed(c, "also with the cursor in it")
  c.stop()
end

-- ───────────── characters of two columns ─────────────
do
  local c = child.new({ columns = 60 })
  -- the "b" leaves one column free at the end of the row
  c.open({ { "a = 1" }, { "b" .. ("数据"):rep(20) }, { "b" .. ("数据"):rep(13) .. "据" }, { "b" .. ("数据"):rep(40) } })
  boxes_closed(c, "the edge is there on rows of wide characters")
  c.lua("vim.api.nvim_buf_set_lines(buf, nb.layout(buf)[2].row, nb.layout(buf)[2].row + 1, false, { '# %% " .. ("数据"):rep(30) .. "' })")
  c.settle()
  if vim.fn.has("nvim-0.13") == 1 then -- before that, hidden text takes its room when lines wrap
    boxes_closed(c, "a title is cut to fit")
  end
  c.stop()
end

-- ───────────── the toolbar fits ─────────────
do
  local c = child.new({ columns = 120 })
  c.open({ { "a = 1" } })
  local bad
  for width = 24, 120, 4 do
    c.lua("vim.o.columns = ... nb.bufs[buf].kernel = { state = 'preparing', display_name = 'Python 3.12 · project', gpu = true }", width)
    c.lua("vim.cmd.redrawstatus()")
    local line = c.screen()[1]
    bad = bad or not (vim.startswith(line, " ▶") and vim.endswith(line, "▾")) and width .. ": " .. line
  end
  check(not bad, "the toolbar fits in every width " .. (bad or ""))
  c.stop()
end

-- ───────────── what comes after a cell stays in view ─────────────
do
  local c = child.new({ lines = 20, setup = "vim.o.scrolloff = 4" })
  local list = {}
  for i = 1, 6 do
    list[i] = { ("a%d = 1\nb%d = 2\nc%d = 3"):format(i, i, i) }
  end
  list[6][3] = "the end\n"
  c.open(list)
  c.keys("G")
  if not check(c.find("the end") ~= nil and c.find("+ Code") ~= nil, "G shows the last cell's output and the insert bar") then
    c.show()
  end
  c.keys("o")
  for key in ("x = f(1)|if x:|  y|z"):gmatch(".") do
    c.keys(key == "|" and "<CR>" or key)
  end
  local typed = c.lua("return vim.api.nvim_buf_get_lines(buf, -5, -1, false)")
  check(table.concat(typed, "|") == "x = f(1)|if x:|  y|  z", "scrolling doesn't disturb typing: " .. table.concat(typed, "|"))
  check(c.find("┗━━━━") ~= nil, "typing at the end keeps the bottom edge in view")
  c.keys("<Esc>u")
  c.keys("gg")
  local fits = true
  for _ = 1, 25 do
    c.keys("j")
    local row = c.lua("local v = view.views[vim.api.nvim_get_current_win()] return v.row == v.last")
    fits = fits and (not row or c.find("┗━━━━") ~= nil)
  end
  check(fits, "the bottom edge is in view when the cursor is on the last line of a cell")
  c.keys("gg13jzb")
  c.lua([[
    local x = nb.cell_at(buf, vim.fn.line(".") - 1)
    local out = {}
    for i = 1, 6 do out[i] = { { "result " .. i } } end
    nb.bufs[buf].cells[x.id] = { follow = true, state = "done", count = 1, rendered = { lines = out, images = {}, files = {}, truncated = 0 } }
    view.touch(buf, x)
  ]])
  c.settle()
  if not check(c.find("result 6") ~= nil, "a cell that was run shows its output") then
    c.show()
  end
  -- output that keeps coming
  local more = [[
    local x = nb.cell_at(buf, vim.fn.line(".") - 1)
    local cs = nb.bufs[buf].cells[x.id]
    table.insert(cs.rendered.lines, { { "result " .. #cs.rendered.lines + 1 } })
    view.touch(buf, x)
  ]]
  c.lua(more)
  c.settle()
  check(c.find("result 7") ~= nil, "and what is added to it")
  c.keys("3<C-y>")
  c.lua(more)
  c.settle()
  check(not c.find("result 8"), "but not after the user scrolled away")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- ───────────── folds ─────────────
do
  local c = child.new({ setup = "require('uraynus.config').options.folds = false vim.o.foldmethod = 'manual' vim.o.foldtext = ''" })
  c.open({ { "a = 1\ndef f():\n    pass\n    return", "code", "out\n" }, { "# Title\n\nmore", "markdown" }, { "b = 2" } })
  c.keys(":3,5fold<CR>gg")
  boxes_closed(c, "the end of a cell folded away")
  local edge, out = c.find("┗━━━━"), c.find("▾   out")
  check(edge and out == edge + 1, "its bottom edge and output are still there")
  c.keys(":3foldopen<CR>")
  boxes_closed(c, "opened again")
  check(select(2, table.concat(c.screen(), "\n"):gsub("▾   out", "")) == 1, "the output is there once")
  c.keys("zE:1,5fold<CR>")
  check(c.find("▸   a = 1") ~= nil and not c.find("out"), "a whole cell folded: one line that says what it is")
  c.keys("zE:1,6fold<CR>")
  check(c.find("Title") - c.find("▸   a = 1") == 3, "with the blank line below it folded too, there is still a gap")
  c.keys("zE:7,10fold<CR>")
  if not check(c.find("▸   Title") ~= nil, "a folded text cell says what it is") then
    c.show()
  end
  c.keys("zE")
  boxes_closed(c, "all folds gone")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- ───────────── clicks ─────────────
do
  local c = child.new({ lines = 40, columns = 90 })
  c.open({ { "a = 1\nb = 2", "code", "out\nmore\n" }, { "text", "markdown" }, { "c = 3" }, { "" } })
  c.lua([[
    _G.ran = {}
    local actions, kernel = require("uraynus.actions"), require("uraynus.kernel")
    actions.run = function(which) table.insert(_G.ran, which .. nb.cell_at(buf, vim.fn.line(".") - 1).start) end
    kernel.interrupt = function() table.insert(_G.ran, "stop") end
  ]])
  local function ran(want, what)
    local got = table.concat(c.lua("local r = _G.ran _G.ran = {} return r"), " ")
    if not check(got == want, "click on " .. what) then
      print("     " .. got)
      c.show()
    end
  end
  local top = c.find("┏━━━━")
  local _, left = c.find("┏━━━━")
  c.click(top + 1, left + 2)
  ran("cell0", "▶")
  c.click(top, left + 1)
  ran("cell0", "the left end of the top edge")
  c.click(top + 2, left)
  ran("cell0", "the column on another line of the cell")
  c.click(top + 3, left + 2)
  ran("cell0", "the column on the bottom edge")
  c.click(top + 1, left + 2, 2)
  ran("cell0", "▶ twice, quickly")
  check(c.lua("return vim.fn.mode()") == "n", "a double click there doesn't select text")
  local row, col = c.find("c = 3")
  c.click(row, col - 4)
  ran("cell7", "the column of another cell")
  c.keys("gg")
  for _, name in ipairs({ "above", "below" }) do
    row, col = c.find("Run " .. name)
    c.click(row, col)
    ran(name .. "0", "Run " .. name)
  end
  row, col = c.find("▾   out")
  c.click(row, col)
  check(c.find("▸   2 lines hidden") ~= nil and not c.find("more"), "click on ▾ folds the output")
  c.click(row, col)
  check(c.find("more") ~= nil, "and again unfolds it")
  row, col = c.find("more")
  c.keys("G")
  c.click(row, col)
  check(c.lua("return vim.fn.line('.')") == 3, "click on an output selects its cell")
  row, col = c.find("b = 2")
  c.click(row, col + 2)
  check(vim.deep_equal(c.lua("return vim.api.nvim_win_get_cursor(0)"), { 3, 2 }), "click on code puts the cursor there")
  c.click(row, col, 2)
  check(c.lua("return vim.fn.mode()") == "v", "double click selects a word")
  c.keys("<Esc>")
  vim.wait(200) -- not a part of the double click
  c.api("input_mouse", "left", "press", "", 0, row - 2, col - 1)
  c.settle()
  c.api("input_mouse", "left", "drag", "", 0, row - 1, col + 2)
  c.api("input_mouse", "left", "release", "", 0, row - 1, col + 2)
  local function dragged()
    local at = c.lua("return { vim.fn.mode(), vim.fn.line('.') }")
    return at[1] == "v" and at[2] == 3
  end
  if not check(vim.wait(1000, dragged, 10), "dragging selects") then
    print(vim.inspect({ row, col, c.lua("return { vim.fn.mode(), vim.fn.getpos('v'), vim.fn.getpos('.') }") }))
    c.show()
  end
  c.keys("<Esc>")

  row, col = c.find("+ Text")
  c.click(row, col)
  check(c.lua("return nb.layout(buf)[2].kind .. #nb.layout(buf) .. vim.fn.mode()") == "markdown5i", "+ Text adds a text cell and starts typing")
  c.keys("hello<Esc>")
  row, col = c.find("+ Code")
  c.click(row, col)
  check(c.lua("return nb.layout(buf)[3].kind .. #nb.layout(buf) .. vim.fn.mode()") == "code6i", "+ Code adds a code cell after it")
  c.keys("new = 1<Esc>")
  row, col = c.find("Delete")
  c.click(row, col)
  check(c.lua("return #nb.layout(buf)") == 5 and not c.find("new = 1"), "Delete removes the cell")

  -- from another window
  c.lua("vim.cmd('topleft vnew') vim.cmd('vertical resize 20')")
  c.settle()
  row, col = c.find("b = 2")
  c.click(row, col)
  check(c.lua("return vim.b.uraynus") == true, "a click focuses the notebook's window")
  c.lua("vim.cmd.wincmd('h')")
  row, col = c.find("b = 2")
  c.click(row, col - 4)
  ran("cell0", "the column from another window")
  c.lua("vim.cmd.wincmd('h')")
  row, col = c.find("+ Code")
  c.click(row, col)
  check(c.lua("return #nb.layout(buf)") == 6, "+ Code in the toolbar, from another window")
  c.keys("<Esc>")
  row, col = c.find("Outline")
  c.click(row, col)
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

do -- IPython counts from the first line that isn't blank
  local c = child.new()
  c.open({ { "\n\na = 1\n1 / 0" }, { "b = 2" } })
  c.lua([[
    local x = nb.layout(buf)[1]
    local lines = { { { "ZeroDivisionError: division by zero" } } }
    nb.bufs[buf].cells[x.id] = { state = "error", count = 1, ran = x.text, rendered = { lines = lines, images = {}, files = {}, truncated = 0, error = { line = 2, count = 1, message = "" } } }
    view.touch(buf, x)
  ]])
  c.settle()
  check(c.find("1 / 0   ←") ~= nil, "the arrow is at the line that failed, below blank lines too")
  c.keys("G[J")
  check(c.lua("return vim.fn.getline('.')") == "1 / 0", "and so is the cursor after [J")
  c.lua([[
    local x = nb.layout(buf)[1]
    nb.bufs[buf].cells[x.id].rendered.error.code = "1 / 0"
    vim.api.nvim_buf_set_lines(buf, x.first, x.last + 1, false, { "a = 1", "", "", "", "1 / 0", "" })
    nb.bufs[buf].cells[x.id].ran = nb.layout(buf)[1].text
    view.touch(buf, nb.layout(buf)[1])
  ]])
  c.settle()
  check(c.find("1 / 0   ←") ~= nil, "and after a formatter moved it")
  c.stop()
end

-- ───────────── Neovim's private functions may go any day ─────────────
do
  local c = child.new({ setup = "local api = vim.api api.nvim__redraw, api.nvim__ns_set, api.nvim__inspect_cell = nil, nil, nil" })
  c.open({ { "x = 1", "code", "out\n" }, { "y = 2" } })
  c.keys("Gox")
  c.keys("<Esc>")
  check(c.find("┃ ▶   y = 2") and c.find("▾   out"), "boxes and outputs without them")
  c.lua([[
    local st = nb.bufs[buf]
    require("uraynus.rpc").handlers.cell({ nb = st.nb, cell = "cell1", state = "done", rendered = { lines = { { { "new" } } }, images = {}, files = {} } })
  ]])
  check(vim.wait(3000, function() return c.find("▾   new") ~= nil end), "a new output is drawn")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

finish()
