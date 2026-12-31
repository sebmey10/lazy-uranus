-- Text cells: what is on the screen, and typing in them.
--   nvim --headless -u NONE -c "luafile tests/markdown.lua"
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

--- The text of a cell as it is shown, without line numbers and the empty column.
local function shown(c)
  local out = {}
  for _, line in ipairs(c.screen()) do
    out[#out + 1] = (line:sub(11):gsub("%s+$", ""))
  end
  return out
end

local function look(text, wanted, size)
  local c = child.new(vim.tbl_extend("force", { columns = 70, lines = 60 }, size or {}))
  c.open({ { "" }, { text, "markdown" } })
  vim.wait(150) -- maths and pictures come from the engine
  c.settle()
  local all = table.concat(shown(c), "\n")
  for _, want in ipairs(wanted) do
    if not check(all:find(want, 1, true) ~= nil, "shows " .. want:gsub("\n", " / ")) then
      print(all)
    end
  end
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- ───────────── inline ─────────────
look(
  table.concat({
    "**bold** and *it*, ***both***, ~~gone~~, snake_case_word, 2 * 3 * 4",
    "`code *x*` and ``a ` b``, \\*stars\\*, [link](https://a.b/c(d)) [ref][r] [r]",
    "costs $5 and $6, but $x_i^2$; &alpha; &lt;b&gt; &nosuch; note[^1]",
    "<b>bold</b><br>second <font color='red'>red</font> <!-- hidden -->end",
    '<img src="pics/plot.png" alt="A plot"> [![Badge](https://x.y/z.svg)](https://x.y)',
    "",
    "[r]: https://example.com",
    "[^1]: The note",
    "<div>",
    "after a line of tags",
  }, "\n"),
  {
    "bold and it, both, gone, snake_case_word, 2 * 3 * 4",
    "code *x* and a ` b, *stars*, link ref r",
    "costs $5 and $6, but xᵢ²; α <b> &nosuch; note[1]",
    "bold\nsecond red end",
    "▣ A plot Badge",
    "[1]: The note\nafter a line of tags",
  },
  { columns = 110 }
)

-- ───────────── blocks ─────────────
look(
  table.concat({
    "# Big *title*",
    "Second",
    "------",
    "- one two three four five six seven eight nine ten eleven twelve thirteen",
    "  * nested",
    "- [x] task",
    "3. third",
    "> quoted words that go on and on until the end of the window is near and over",
    "> [!WARNING]",
    "***",
    "```python",
    "x = '$y$'",
    "```",
    "| a | much | `z` |",
    "|---|-----:|:---:|",
    "| 1 | 2 \\| 3 | **b** |",
    "| $\\alpha$ |",
    "$$",
    "\\frac{a}{b} = c",
    "$$",
    "$$x^2$$",
    "\\begin{equation}",
    "y",
    "\\end{equation}",
    "![x](nothing.png)",
  }, "\n"),
  {
    "Big title\n━━━━━━━━━\n",
    "Second\n• one two three four five six seven eight nine ten eleven\n  twelve thirteen\n  ◦ nested\n☑ task\n3. third",
    "▎ quoted words that go on and on until the end of the\n▎ window is near and over\n▎ Warning",
    "───────────\n",
    "python\nx = '$y$'\n",
    "a    much   z\n─────────────\n1   2 | 3   b\nα\n",
    "   a\n  ─── = c\n   b\n  x²\n  y",
    "▣ nothing.png: no such file",
  }
)

-- a table that is too wide, and one that fills the window
look("|name|text|\n|-|-|\n|a|" .. ("word "):rep(30) .. "|\n|b|" .. ("x"):rep(80) .. "|", {
  "name   text",
  "a      word word",
  "       word word",
  "b      xxxxx",
}, { columns = 60 })

-- ───────────── the cursor's line ─────────────
do
  local c = child.new({ columns = 70 })
  c.open({ { "" }, { "# T\n\n|a|b|\n|-|-|\n|1|<b>2</b>|\n\n$$\n\\alpha\n$$\n[link](https://a.b)", "markdown" }, { "c" } })
  vim.wait(150)
  c.keys("/|1|<CR>")
  check(c.find("|1|<b>2</b>|") ~= nil and c.find("a   b") ~= nil, "the cursor's table row shows its source")
  c.keys("2j")
  check(c.find("$$") ~= nil and c.find("\\alpha") ~= nil and not c.find("α"), "maths shows all of its source")
  c.keys("/link<CR>")
  check(c.find("  α") ~= nil and not c.find("$$"), "and is shown again")
  check(c.find("[link](https://a.b)") ~= nil, "a link shows its address")
  check(c.lua("return vim.ui._get_urls()[1]") == "https://a.b", "gx knows it")
  c.keys("gg")
  check(c.find("# T") == nil and c.find("https://a.b") == nil, "the comment sign is never shown")
  c.keys(":set conceallevel=0<CR>")
  c.keys("j")
  check(c.find("# |1|<b>2</b>|") ~= nil and c.find("a   b") == nil, "without 'conceallevel' all lines show their source")
  c.stop()
end

-- ───────────── typing ─────────────
local function type_in(text, row, keys, want, name)
  local c = child.new()
  c.open({ { text, "markdown" }, { "x = 1" } })
  c.keys((row + 1) .. "G")
  for _, k in ipairs(keys) do
    c.keys(k)
  end
  local lines = c.lua("return vim.api.nvim_buf_get_lines(0, 1, nb.layout(buf)[1].anchor + 1, false)")
  if not check(vim.deep_equal(lines, want), name) then
    print(vim.inspect(lines))
  end
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

type_in("- one", 1, { "A", "<CR>", "two", "<CR>", "<CR>", "end" }, { "# - one", "# - two", "# end" }, "lists go on, an empty item ends them")
type_in("9. nine", 1, { "o", "ten" }, { "# 9. nine", "# 10. ten" }, "numbers count on")
type_in("- [x] a b", 1, { "$i", "<CR>" }, { "# - [x] a ", "# - [ ] b" }, "an item is split in two tasks")
type_in("> a", 1, { "A", "<CR>", "b" }, { "# > a", "# > b" }, "quotes go on")
type_in("text", 1, { "0ix" }, { "# xtext" }, "the cursor doesn't enter the comment sign")
type_in("a\n- b", 2, { "I", "<BS>" }, { "# a- b" }, "<BS> joins with the line above")
type_in("a\n\nb", 2, { "A", "<BS>", "c" }, { "# ac", "# b" }, "and takes an empty line away")
type_in("a", 1, { "I", "<BS>", "<C-w>", "b" }, { "# ba" }, "but not the cell's edge")
type_in("a\nb", 2, { "cc", "## H" }, { "# a", "# ## H" }, "a line that was emptied stays text")
type_in("a b", 1, { "A", "<C-u>", "<C-u>", "#", " H" }, { "# # H" }, "also with <C-u>")
type_in("a b", 1, { "0D", "i", "c" }, { "# c" }, "typing starts behind the comment sign")
type_in("a", 2, { "i", "## H" }, { "# a", "# ## H" }, "so does what is typed on the blank line below it")
type_in("a", 1, { "O", "x" }, { "# x", "# a" }, "O makes a line of text")
type_in("a", 0, { "o", "## H" }, { "# ## H", "# a" }, "and o on the cell's edge")
type_in("a", 1, { ":let @a = \"## H\\n\\nb\\n\"<CR>", "\"ap" }, { "# a", "# ## H", "#", "# b" }, "pasted lines become text")
type_in("a", 1, { ":let @a = \"## H\\n\\nb\\n\"<CR>", "\"ap", "u" }, { "# a" }, "with one undo")
type_in("- " .. ("word "):rep(8) .. "end", 1, { ":set tw=30<CR>", "gww" }, { "# - word word word word word", "#   word word word end" }, "gw keeps items lined up")

-- lines are joined and parted while one types: the undo history has to survive it
for _, keys in ipairs({
  { "7G", "i", "<BS>", "<BS>", "<BS>" }, { "6G", "A", "<CR>", "<CR>", "<BS>", "<BS>", "<BS>", "x" }, { "2G", "i", "<BS>", "<BS>", "y", "<BS>", "<BS>" },
}) do
  local c = child.new()
  c.open({ { "x = 1" }, { "a\n- b\nc", "markdown" } })
  local before = c.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)")
  for _, k in ipairs(keys) do
    c.keys(k)
  end
  c.keys("<Esc>")
  c.lua("while vim.fn.undotree().seq_cur > 0 do vim.cmd('silent undo') end")
  check(vim.deep_equal(before, c.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)")), "undo after " .. table.concat(keys))
  c.stop()
end

do
  local c = child.new()
  c.open({ { "x = 1" }, { "text", "markdown" } })
  c.keys("4GOy = 2<Esc>")
  check(c.lua("return vim.api.nvim_buf_get_lines(0, 3, 4, false)[1]") == "y = 2", "O on a text cell's edge writes code in the cell above")
  for _, k in ipairs({ "G", "o", "<CR>", "# %%", "<CR>", "z" }) do
    c.keys(k)
  end
  local new = c.lua("local new = nb.layout(buf)[3] return new and { kind = new.kind, text = new.text } or false")
  check(new and new.kind == "code" and new.text == "z", "a cell can be started by hand below text")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

do
  local c = child.new()
  c.open({ { "x = 1  # note" }, { "text", "markdown" } })
  c.keys("2GA<CR>y")
  check(c.lua("return vim.api.nvim_buf_get_lines(0, 2, 3, false)[1]") == "y", "comments in code don't go on")
  c.keys("<Esc>")
  c.lua("vim.api.nvim_win_set_cursor(0, { 3, 0 }) vim.paste({ 'a = 1', 'b = 2', '' }, -1)")
  c.settle()
  check(c.lua("return vim.api.nvim_buf_get_lines(0, 2, 4, false)[1]") == "ya = 1", "nor does pasted code become text")
  c.stop()
end

finish()
