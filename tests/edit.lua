-- Changing cells with counts, selections, `.` and undo, and folding sections:
-- nvim --headless -u NONE -c "luafile tests/edit.lua". No kernel needed.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

--- The cells as one line: "a b [c]": the selected one in brackets, text cells with a #,
--- `*` after those with an output.
local function shape(c)
  return c.lua([[
    local out = {}
    local _, at = cells.cell_at(buf, vim.fn.line(".") - 1)
    for i, x in ipairs(cells.layout(buf)) do
      local name = (x.kind == "code" and "" or "#") .. x.text:gsub("^# ", ""):gsub("\n", "|")
      name = name .. (x.id and nb.bufs[buf].cells[x.id] and "*" or "")
      out[i] = i == at and "[" .. name .. "]" or name
    end
    return table.concat(out, " ")
  ]])
end

local function to(c, n)
  c.lua("vim.api.nvim_win_set_cursor(0, { cells.layout(buf)[...].first + 1, 0 })", n)
end

do
  local c = child.new({ lines = 60 })
  local function is(want, what)
    local got = shape(c)
    if not check(got == want, what) then
      print("     want " .. want .. "\n     got  " .. got)
    end
  end
  c.lua("vim.g.mapleader = ' '")
  local letters = {}
  for i, l in ipairs({ "a", "b", "c", "d", "e", "f" }) do
    letters[i] = { l, "code", i <= 4 and l .. "!\n" or nil }
  end
  local all = "a* b* c* d* e f"
  local function fresh()
    c.lua("vim.cmd('silent! bwipeout!')")
    c.lua("vim.g.mapleader = ' '")
    c.open(letters)
  end
  local function undone(what)
    c.keys("u")
    local got = shape(c):gsub("[%[%]]", "")
    check(got == all, "one u takes back: " .. what .. (got == all and "" or " (" .. got .. ")"))
  end
  fresh()
  is("[a*] b* c* d* e f", "a notebook with outputs")

  to(c, 2)
  c.keys(" jd")
  is("a* [c*] d* e f", "delete")
  undone("delete")
  to(c, 2)
  c.keys("3 jd")
  is("a* [e] f", "delete with a count")
  undone("delete with a count")
  to(c, 1)
  c.keys(" jd")
  c.keys(".")
  is("[c*] d* e f", ". deletes one more")
  c.keys("2.")
  is("[e] f", "2. deletes two more")
  c.keys("uuu")
  check(shape(c):gsub("[%[%]]", "") == all, "three u bring them all back")
  to(c, 2)
  c.keys("Vjjjj jd")
  is("a* [d*] e f", "delete the cells a selection touches")
  undone("delete a selection")

  to(c, 1)
  c.keys("2 jd")
  to(c, 3)
  c.keys(" jp")
  is("c* d* e [a*] b* f", "cut and paste: the outputs come along")
  c.keys("uu")
  to(c, 2)
  c.keys("yaj")
  to(c, 4)
  c.keys(" jP")
  is("a* b* c* [b] d* e f", "yank a cell and paste it above")
  c.keys("u")
  c.lua("vim.fn.setreg('\"', { 'x = 1', 'y = 2' }, 'l')")
  to(c, 6)
  c.keys(" jp")
  is("a* b* c* d* e f [x = 1|y = 2]", "any text pastes as a code cell")
  undone("paste")
  to(c, 1)
  c.keys("2 jD")
  is("a* b* [a] b c* d* e f", "duplicate two cells")
  undone("duplicate")

  to(c, 1)
  c.keys(" jJ")
  is("b* [a*] c* d* e f", "move down")
  c.keys("..")
  is("b* c* d* [a*] e f", "and twice more with .")
  c.keys("9 jK")
  is("[a*] b* c* d* e f", "9 up stops at the top")
  to(c, 2)
  c.keys("Vjjj jJ")
  is("a* d* b* [c*] e f", "move a selection of cells")
  c.keys(" jJ")
  is("a* d* e b* [c*] f", "it stays selected: again")
  c.keys("<Esc>uu")
  check(shape(c):gsub("[%[%]]", "") == all, "two u take both moves back")

  to(c, 1)
  c.keys(" jM")
  is("[a|b*] c* d* e f", "merge with the next keeps the first output")
  undone("merge")
  to(c, 2)
  c.keys("Vjjjjjj jM")
  is("a* [b|c|d*] e f", "merge a selection")
  undone("merge a selection")

  to(c, 1)
  c.keys("2 jm")
  is("[#a*] #b* c* d* e f", "two cells to text")
  undone("change of kind")
  to(c, 1)
  c.keys(" jt.")
  is("[a*] b* c* d* e f", "toggle, and . toggles back")
  c.keys("uu")
  to(c, 1)
  c.keys(" jm")
  c.keys("jj")
  c.keys("k jM")
  is("[#a|#|# b*] c* d* e f", "code merged into text becomes text")
  c.lua("vim.cmd('silent! undo 0')")
  check(c.errors() == "", "no errors " .. c.errors())

  c.keys(":set nomodifiable<CR>")
  c.keys(" jd jb js jJ jp")
  check(shape(c):gsub("[%[%]]", "") == all and c.errors() == "", "a buffer that can't be changed is left alone " .. c.errors())
  c.keys(":set modifiable<CR>")

  -- the only cell
  c.open({ { "x", "code", "out\n" } })
  c.keys("9 jd")
  is("[]", "deleting everything leaves an empty cell")
  c.keys("ihello<Esc>")
  is("[hello]", "to type in")
  c.keys("ggdG jd jp jM jJ jK js jD jy jm jt jo jY jI jz jg]J[J]j[j jl")
  check(c.errors() == "", "every key in an empty buffer " .. c.errors())
  c.keys(":%d<CR>ix = 1<CR>y<Esc>gg jm")
  is("[#x = 1|# y]", "text above the first cell is one too")
  c.keys("u jJ jK jD")
  check(c.errors() == "", "and works with every key " .. c.errors())
  c.stop()
end

-- ───────────── sections ─────────────
do
  local c = child.new({ lines = 50 })
  c.lua("vim.g.mapleader = ' '")
  local list = {
    { "# One", "markdown" }, { "a = 1", "code", "out a\n" }, { "## Sub", "markdown" }, { "b = 2\nb" }, { "c = 3" },
    { "# Two\n\nwords", "markdown" }, { "d = 4" }, { "text\n\n## Late\n\nmore", "markdown" }, { "e = 5" },
  }
  c.open(list)
  local function lines_of(...)
    return c.find((...)) ~= nil
  end
  check(c.lua("return vim.wo.foldmethod") == "expr" and lines_of("a = 1"), "everything is open at first")
  to(c, 1)
  c.keys("kza")
  local row = c.find("▸   One")
  if not check(row and not c.find("a = 1") and not c.find("Sub") and c.find("4 cells") and c.find("Two"), "za on a heading folds its section") then
    c.show()
  end
  c.keys("j")
  check(c.find("d = 4") ~= nil and shape(c):find("%[## Two") ~= nil, "the section is one line for j")
  c.keys("[j")
  check(c.lua("return vim.fn.foldclosed('.')") == 1, "and for [j")
  c.keys("]j")
  check(shape(c):find("%[## Two") ~= nil, "and for ]j")
  c.keys("gg jJ")
  if not check(shape(c):find("^## Two|#|# words %[## One%] a = 1%* ### Sub") ~= nil, "it moves as one") then
    print("     " .. shape(c))
  end
  c.keys("u")
  c.keys("ggzRggza")
  c.keys(" jd")
  check(shape(c):find("^%[## Two") ~= nil, "and is deleted as one: " .. shape(c))
  c.keys("u")
  check(shape(c):gsub("[%[%]]", ""):find("^#One a = 1%* ###? Sub") ~= nil or shape(c):find("a = 1%*") ~= nil, "undo brings it back")
  c.keys("zR")
  check(c.find("a = 1") and c.find("b = 2") and c.find("e = 5"), "zR opens everything")
  c.keys("zM")
  check(c.find("▸   One") and c.find("▸   Two") and not c.find("Sub") and not c.find("d = 4"), "zM closes everything")
  local bare = c.lua([[
    return vim.tbl_filter(function(chunk)
      return chunk[2][1] ~= "Folded"
    end, require("uraynus.sections").summary(buf, nb.layout(buf)[1]))
  ]])
  check(#bare == 0, "all of the text is on the fold's bar")
  c.keys("zR")
  to(c, 5)
  c.keys("zc")
  check(c.find("▸   c = 3") and c.find("1 line") and c.find("b = 2"), "zc in a cell folds the cell")
  c.keys("zc")
  check(c.find("▸   Sub") and c.find("a = 1"), "zc again its section")
  c.keys("zR")
  c.lua("vim.api.nvim_win_set_cursor(0, { cells.layout(buf)[8].first + 3, 0 })")
  c.keys("zc")
  check(c.find("Late") and not c.find("e = 5") and c.find("text"), "a heading further down in a text cell folds from there")
  c.keys("zR")
  -- a heading that goes away
  c.lua("vim.api.nvim_win_set_cursor(0, { cells.layout(buf)[3].first + 1, 0 })")
  c.keys("dd")
  to(c, 4)
  check(c.lua("return vim.fn.foldlevel('.')") == 2, "without the heading its cells are one level up")
  c.keys("u")
  to(c, 4)
  check(c.lua("return vim.fn.foldlevel('.')") == 3, "and with it down again")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- what Jupyter had folded
do
  local c = child.new({ lines = 50 })
  c.open({ { "# One", "markdown" }, { "a = 1" }, { "# Two", "markdown" }, { "b = 2\nb", "code", "bee\n" }, { "c = 3", "code", "sea\n" } })
  local json = vim.json.decode(table.concat(vim.fn.readfile(c.path), "\n"))
  json.cells[1].metadata = { ["jp-MarkdownHeadingCollapsed"] = true }
  json.cells[4].metadata = { jupyter = { source_hidden = true } }
  json.cells[5].metadata = { collapsed = true }
  vim.fn.writefile({ vim.json.encode(json) }, c.path)
  c.lua("vim.cmd('edit!')")
  c.settle()
  local ok = c.find("▸   One") and not c.find("a = 1") and c.find("▸   b = 2") and not c.find("bee") and c.find("c = 3") and c.find("1 line ")
  if not check(ok, "sections, code and output are folded as they were in Jupyter") then
    c.show()
  end
  check(not c.lua("return vim.bo.modified"), "which changes nothing")
  c.keys("ggOx = 5<Esc>")
  check(c.lua("return vim.fn.getline('.')") == "x = 5", "O on a folded section writes code")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end
-- ───────────── folds after any edit are what a fresh look at every line gives ─────────────
do
  local c = child.new({ lines = 40 })
  c.open({ { "# One", "markdown" }, { "a = 1\nb = 2" }, { "text\n\n## Sub\n\nmore", "markdown" }, { "c = 3" }, { "# Two", "markdown" }, { "d = 4" } })
  math.randomseed(3)
  local edits = { "dd", "2dd", "u", "<C-r>", "ox = 1<Esc>", "o# %%<Esc>", "o# %% [markdown]<CR># New<Esc>", "p", "P", "J", "ddp", "o# ## H<Esc>", "Vjjd", "x", " jd", " jK" }
  local wrong = 0
  for _ = 1, 80 do
    c.keys(math.random(c.lua("return vim.fn.line('$')")) .. "G" .. edits[math.random(#edits)])
    wrong = wrong + c.lua([[
      local function levels()
        return vim.tbl_map(vim.fn.foldlevel, vim.fn.range(1, vim.fn.line("$")))
      end
      local before = levels()
      vim.cmd("setlocal foldmethod=expr")
      return vim.deep_equal(before, levels()) and 0 or 1
    ]])
  end
  check(wrong == 0, "folds are right after 80 random edits, wrong after " .. wrong)
  c.stop()
end

finish()
