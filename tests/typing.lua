-- Typing next to a `# %%` line, with the options LazyVim sets.
-- nvim --headless -u NONE -c "luafile tests/typing.lua"
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

local c = child.new({ setup = "vim.o.formatoptions = 'jcroqlnt' vim.o.comments = 'b:#' vim.o.autoindent = true" })
--- Like a person: Neovim has dealt with each key before the next one comes.
local function type_keys(keys)
  for _, key in ipairs(keys) do
    c.keys(key)
  end
end
local function lines()
  return table.concat(c.lua("return vim.api.nvim_buf_get_lines(buf, 0, -1, false)"), "|")
end

local function start(cells)
  c.open(cells)
  c.keys("G")
  c.keys("gg")
end
start({ { "a = 1" } })
type_keys({ "o", "b", "<Esc>" })
check(lines() == "# %%|b|a = 1", "o on a code cell's top edge starts a line of code: " .. lines())
type_keys({ "G", "o", "#", " ", "%", "%", "<CR>", "c", "<Esc>" })
check(lines() == "# %%|b|a = 1|# %%|c", "and so does Enter after a `# %%` typed by hand: " .. lines())
type_keys({ "o", "#", " ", "n", "<CR>", "m", "<Esc>" })
check(lines():find("# n|# m", 1, true) ~= nil, "comments still go on as the user wants: " .. lines())
start({ { "Text", "markdown" } })
type_keys({ "o", "x", "<Esc>" })
check(lines() == "# %% [markdown]|# x|# Text", "text cells stay text: " .. lines())
c.keys(":e!<CR>")
start({ { "a = 1" } })
c.keys("G")
check(c.lua("return vim.bo.formatoptions") == "jcroqlnt", "code has the option as the user set it")

-- on the last row of the window a new cell needs room for its box
local many = {}
for i = 1, 30 do
  many[i] = "x" .. i
end
start({ { table.concat(many, "\n") } })
type_keys({ "25Gzb", "o", "#", " ", "%", "%", " ", "T", "<CR>", "y", "<Esc>" })
check(lines():find("|# %% T|y|", 1, true) ~= nil, "typing a cell at the bottom of the window: " .. lines():sub(-80))
check(c.errors() == "", "no errors " .. c.errors())
c.stop()
finish()
