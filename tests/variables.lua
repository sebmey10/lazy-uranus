-- The variables panel and the table viewer, in a real Neovim with a real kernel:
-- nvim --headless -u NONE -c "luafile tests/variables.lua"
-- Needs a Python with ipykernel, numpy and pandas; torch is used when it is there.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

local c = child.new({ lines = 30, columns = 130, setup = [[
  _G.notes = {}
  vim.notify = function(m) table.insert(_G.notes, m) end
  vim.ui.input = function(opts, done) _G.asked = opts; done(_G.reply) end
  vim.ui.select = function(items, opts, done)
    _G.offered = vim.tbl_map(opts.format_item or tostring, items)
    done(items[_G.choice or 1])
  end
  vim.g.mapleader = " "
]] })

local function wait_for(text, ms)
  return vim.wait(ms or 20000, function()
    return c.find(text) ~= nil
  end, 50)
end
local function shows(text, message)
  local ok = wait_for(text, 8000)
  if not check(ok, message .. " (" .. text .. ")") then
    c.show()
  end
end
local function idle()
  return vim.wait(60000, function()
    return c.lua([[
      local st = nb.bufs[vim.fn.bufnr("%")] or select(2, next(nb.bufs))
      return st.kernel.state == "idle" and not nb.is_busy(st)
    ]])
  end, 50)
end
local function run(name)
  c.lua(("vim.fn.search([[^%s]], 'w')"):format(name))
  c.lua("require('uraynus.actions').run('cell')")
  vim.wait(100)
  idle()
  vim.wait(200)
end
local function current_line()
  return c.lua("return vim.api.nvim_get_current_line()")
end
local function filetype()
  return c.lua("return vim.bo.filetype")
end
local function windows()
  return c.lua("return #vim.api.nvim_list_wins()")
end

c.open({
  { "import numpy as np, pandas as pd\nn = 5000\ndf = pd.DataFrame({'id': np.arange(n), 'city': np.array(['Paris', 'Rome', '東京'])[np.arange(n) % 3], 'x': np.arange(n) / 8})\nfor i in range(40): df[f'col{i}'] = i * 1000\ndf.head()" },
  { "count = 41" },
  { "cube = np.arange(2 * 3 * 4).reshape(2, 3, 4)" },
  { "count = 42\ncity = 'Knoxville'" },
  { "import time; time.sleep(3)" },
  { "empty = pd.DataFrame({'a': []})" },
})

-- ── the panel ──
c.keys(" jv")
shows("Run a cell to see its variables", "says what to do before there is a kernel")
check(filetype() == "uraynus-variables" and windows() == 2, "a split of its own")
c.keys("<C-w>h")
run("import numpy")
shows("5,000 × 43", "a DataFrame with its rows and columns")
check(filetype() == "python", "the cursor stays in the notebook")
local _, _, row = c.find("5,000 × 43")
check(row:find("df .*5,000 × 43 .*DataFrame .*%d MB"), "name, shape, type and size on a line")
check(not c.find("np "), "no modules")
run("count = 41")
shows("count  41", "refreshes after a cell")
run("cube")
run("count = 42")
local city, count, frame = c.find("city   'Knoxville'"), c.find("count  42"), c.find("5,000 × 43")
check(city and count and frame and city < count and count < frame, "newest first")
c.keys(" jv")
check(filetype() == "uraynus-variables", "the same key goes back to the panel")
c.keys("s")
city, count = c.find("city   'Knoxville'"), c.find("count  42")
check(c.find("by name") and city < count and count < c.find("cube "), "s: by name")
c.keys("/count<CR>K")
shows("int · 42", "K: everything about it")
c.keys("q")
c.lua("_G.choice = 2")
c.keys("d")
check(c.find("count  42"), "d asks first")
c.lua("_G.choice = 1")
c.keys("d")
check(vim.wait(5000, function() return not c.find("count  42") end, 50), "d: deleted from the kernel")

-- busy: the list stays, nothing is asked
c.keys("<C-w>h")
c.lua("vim.fn.search('^import time')")
c.lua("require('uraynus.actions').run('cell')")
vim.wait(500)
check(c.find("5,000 × 43") ~= nil, "the list stays while a cell runs")
c.keys(" jT")
vim.wait(300)
check(c.lua("return _G.notes[#_G.notes] or ''"):find("busy"), "a table can't be opened meanwhile, and says so")
idle()

-- ── a table from an output ──
c.lua("_G.choice, _G.notes = 2, {}")
c.lua("vim.fn.search('^df.head')")
c.keys(" jo")
check(vim.deep_equal(vim.list_slice(c.lua("return _G.offered"), 1, 3), { "Open df.head() as a table", "Open df as a table", "All of the output" }), "jo offers the output and all of df")
shows("row 1 of 5,000", "all rows of df")
check(filetype() == "uraynus-table", "in a window of its own")
shows("id  int64  nulls 0 · min 0 · max 4,999 · mean 2499.5", "about the column under the cursor")
local loaded = c.lua("return vim.api.nvim_buf_line_count(0)")
check(loaded < 300, "only the rows around are loaded (" .. loaded .. ")")
c.keys("10j")
shows("row 11 of 5,000", "j moves")
for _ = 1, 12 do
  c.keys("<C-f>")
  vim.wait(60)
end
local at = tonumber(current_line():match("^ (%d+)"))
check(at > 250 and c.find("row " .. (at + 1)), "scrolling loads more on the way (row " .. at .. ")")
c.keys("G")
shows("row 5,000 of 5,000", "G: the last row")
check(current_line():find("^ 4999 .*4999  "), "which is there")
c.keys("1234gg")
shows("row 1,234 of 5,000", "a number and gg")
c.keys("$")
shows("column 43 of 43", "$: the last column")
check(current_line():find("39000%s*$") and current_line():find("^ 1233 "), "rows keep their labels when moving sideways")
c.keys("0l")
shows("city  ", "0 and l")
check(c.find("different 3") or wait_for("different 3"), "text columns say how many values there are")
c.keys("gg")

c.lua("vim.fn.setreg('\"', '')")
c.keys("y")
check(vim.wait(3000, function() return c.lua("return vim.fn.getreg('\"')") == "Paris" end, 20), "y copies the cell")
c.keys("Y")
check(vim.wait(3000, function() return vim.startswith(c.lua("return vim.fn.getreg('\"')"), "0\tParis\t0.0\t0\t1000") end, 20), "Y copies the row")

c.keys("s")
shows("city ↑", "s sorts")
c.keys("s")
shows("city ↓", "then the other way round")
check(current_line():find("東京", 1, true), "last first")
c.keys("ll")
shows("column 4 of 43", "columns are found behind wide characters")
c.keys("hhs")
check(vim.wait(3000, function() return not c.find("city ↓") and not c.find("city ↑") end, 50), "and then as it was")

c.lua("_G.reply = 'rom'")
c.keys("f")
shows("1,667 rows: city has rom", "f: text in this column")
check(c.lua("return _G.asked.prompt"):find("city"), "names the column when it asks")
c.lua("_G.reply = 'id > 4000 and city == \"Paris\"'")
c.keys("f")
shows("333 rows: id > 4000 and", "f: a condition")
c.keys("0s")
c.keys("s")
shows("id ↓", "sorted as well")
check(vim.wait(3000, function() return current_line():find("^ 4998 ") end, 50), "both together")
c.lua("_G.reply = 'nonsense >'")
c.keys("f")
vim.wait(500)
check(#c.lua("return _G.notes") > 0 and c.find("333 rows"), "a wrong condition changes nothing")
c.lua("_G.reply = 'id < 0'")
c.keys("f")
shows("No rows match", "no rows")
c.keys("jlhGgg$syY<CR>")
c.lua("_G.reply = ''")
c.keys("f")
shows("row 1 of 5,000", "an empty filter: all rows again")
c.keys("0s")
shows(" 0       0  Paris", "in their own order")
c.keys("/^ 66 <CR>")
check(current_line():find("^ 66 "), "/ searches what is loaded")
c.keys("q")
check(filetype() == "python", "q goes back")

-- ── an array with three dimensions ──
c.lua("vim.fn.search('^cube')")
c.keys(" jT")
shows("cube [0, :, :] · ndarray · 2 × 3 × 4", "the first slice")
c.keys("]")
shows("[1, :, :]", "] the next one")
check(c.find(" 0   12   13   14   15"), "with its numbers")
c.keys("]")
shows("[1, :, :]", "and stops at the last")
c.keys("jl")
shows(" [1, 1, 1] ", "the place in the array")
c.lua("_G.reply = ':, 1, :'")
c.keys("i")
shows("[:, 1, :]", "i: other dimensions")
check(c.find(" 1   16   17   18   19"), "with theirs")
c.keys("q")
c.lua("vim.cmd('Uraynus table cube[0].T')")
shows("4 × 3", "a command that takes an expression")
c.keys("q")
c.lua("_G.notes = {}")
c.lua("vim.cmd('Uraynus table city')")
check(vim.wait(3000, function() return c.lua("return _G.notes[1] or ''"):find("can't be shown as a table") end, 50), "not everything is a table")

-- ten thousand columns
c.lua("vim.cmd('Uraynus table np.arange(200000).reshape(20,-1)')")
shows("20 × 10,000", "a wide array")
c.keys("$")
shows(" [0, 9999] ", "its last column")
check(c.find(" 0  ") and current_line():find("9999$"), "is on screen")
c.keys("30h")
shows(" [0, 9969] ", "a count and h")
c.keys("j0")
shows(" [1, 0] ", "and back")
c.keys("5000l")
shows(" [1, 5000] ", "into the middle")
check(current_line():find("15000"), "with its numbers")
for _ = 1, 60 do
  c.keys("l")
end
shows(" [1, 5060] ", "column by column")
check(current_line():find("15060"), "loading on the way")
c.keys("q")

run("empty")
c.lua("vim.cmd('Uraynus table empty')")
shows("No rows", "a table without rows")
c.keys("jkhl$0Ggg s")
c.keys("q")

-- ── windows ──
c.lua("vim.o.columns = 100")
c.settle()
c.keys(" jv")
check(filetype() == "uraynus-variables" and c.find("Variables"), "a smaller screen")
c.keys("q")
c.keys(" jv")
check(c.lua("return vim.api.nvim_win_get_config(0).relative") == "editor", "the panel floats when there is little room")
wait_for("5,000 × 43") -- it asks the kernel first
c.keys("/df<CR><CR>")
shows("row 1 of 5,000", "<CR> opens a table")
c.lua("vim.o.columns, vim.o.lines = 60, 16")
c.settle()
check(c.find("row 1 of 5,000") and c.lua("return vim.api.nvim_win_get_width(0)") == 58, "it follows the size of the screen")
c.keys("qq")
check(windows() == 1, "all closed")
c.lua("vim.o.columns, vim.o.lines = 130, 30")
c.keys(" jv<C-w>h")
c.lua("require('uraynus.kernel').restart(false)")
vim.wait(200)
idle()
shows("No variables yet", "empty after a restart")

-- another notebook
local first = c.path
c.open({ { "other = 7" } })
run("other")
shows("other  7", "the panel follows the notebook in focus")
c.lua("vim.cmd('buffer ' .. vim.fn.bufnr(...))", first)
shows("No variables yet", "and back")

c.lua("vim.cmd('bdelete!')")
check(vim.wait(3000, function() return windows() == 1 and not c.find("Variables") end, 50), "the panel goes with its notebook")

-- :q with only the panel left
local errors = c.errors()
c.lua("vim.cmd('silent buffer 1.ipynb')")
c.keys(" jv<C-w>h")
check(windows() == 2, "open once more")
c.lua("vim.bo.modified = false")
pcall(c.keys, ":q<CR>")
check(vim.wait(5000, function() return not pcall(c.api, "eval", "1") end, 50), "the panel doesn't keep Neovim open")
check(errors == "", "no errors" .. (errors ~= "" and ": " .. errors or ""))
c.stop()
finish()
