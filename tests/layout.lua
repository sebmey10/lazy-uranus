-- The incremental cell layout against a full parse, under random edits:
-- nvim --headless -u NONE -c "luafile tests/layout.lua"   (LU_SEED=<n> does only that run)
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

--- Everything that has to hold after any edit. Returns what doesn't.
local verify = [[
  local v = view.views[vim.api.nvim_get_current_win()]
  local fields = { "kind", "title", "row", "start", "first", "last", "anchor", "text", "id" }
  local function copy()
    return vim.tbl_map(function(x)
      local y = {}
      for _, f in ipairs(fields) do y[f] = x[f] end
      return y
    end, cells.layout(buf))
  end
  local kept = copy()
  local seen = {}
  for _, x in ipairs(kept) do
    if x.id and seen[x.id] then return "two cells have the id " .. x.id end
    if x.id then seen[x.id] = true end
  end
  -- the virtual lines hang where their cell ends
  local count = 0
  for _, x in ipairs(cells.layout(buf)) do
    for _, mark in ipairs(v.marks[x] or {}) do
      local m = vim.api.nvim_buf_get_extmark_by_id(buf, v.ns, mark, { details = true })
      count = count + 1
      if m[3].virt_lines_leftcol and m[1] ~= (v:separator(x) or x.last) then
        return ("the lines after cell %s are at row %d, it ends at %d"):format(x.id, m[1], v:separator(x) or x.last)
      end
    end
  end
  local all = #vim.api.nvim_buf_get_extmarks(buf, v.ns, 0, -1, {})
  if all ~= count then return ("%d marks for %d known ones"):format(all, count) end
  -- the same as parsing everything again
  nb.bufs[buf].tick = -1
  local full = copy()
  seen = {}
  for _, x in ipairs(full) do -- a cut that was undone after the paste: only one keeps the id
    if x.id and seen[x.id] then x.id = nil end
    if x.id then seen[x.id] = true end
  end
  for i = 1, math.max(#kept, #full) do
    if not vim.deep_equal(kept[i], full[i]) then
      return "cell " .. i .. ": " .. vim.inspect({ kept = kept[i], full = full[i] })
    end
  end
  return ""
]]

local function any(t)
  return t[math.random(#t)]
end
local edits = {
  "dd", "p", "P", "yyp", "u", "u", "<C-r>", "o# %%<Esc>", "Onew<Esc>", "o<Esc>", "ccx<Esc>", "J", "dj", "3dd", "D", "x",
  ":silent! m+3<CR>", ":silent! m-3<CR>", ":t.<CR>", "Vjjd", "Vjp", "<C-v>jd", "dG", "gg", "G", ":%s/line/LINE/e<CR>", ":%s/LINE/line/e<CR>",
  "ggVG=", ":g/^$/d<CR>", ":%sort<CR>", "o# %% [markdown]<CR># text<Esc>", "i# %% <Esc>", ".", ".", "qaoq<Esc>q@a", ">>", "~",
}
local calls = {
  "require('uraynus.actions').insert('below')", "require('uraynus.actions').insert('above', 'markdown')",
  "require('uraynus.actions').delete()", "require('uraynus.actions').split()", "require('uraynus.actions').merge_below()",
  "require('uraynus.actions').move(1)", "require('uraynus.actions').move(-1)", "require('uraynus.actions').toggle_text()",
  "nb.sync(buf)", "require('uraynus.actions').go(1)", "vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.api.nvim_buf_get_lines(buf, 0, -1, false))",
}

local list = {}
for i = 1, 12 do
  local kind = i % 4 == 0 and "markdown" or "code"
  list[i] = { ("line %d a\nif b:\n    line %d c\n\nlast %d"):format(i, i, i), kind, kind == "code" and i % 2 == 0 and "out " .. i .. "\n" or nil }
end

--- 400 edits. Returns the first problem.
local function run(c)
  for step = 1, 400 do
    local edit = math.random() < 0.75 and any(edits) or any(calls)
    local ok, problem = pcall(function()
      c.lua("vim.fn.cursor(math.random(vim.fn.line('$')), 1)")
      if vim.list_contains(edits, edit) then
        c.api("input", edit)
        c.api("eval", "1")
        c.api("eval", "1")
      else
        c.lua(edit)
      end
      c.lua("view.sync(buf)")
      return c.lua(verify)
    end)
    if problem ~= "" then
      return ("step %d, after %s: %s"):format(step, edit, problem)
    end
    if c.lua("return vim.fn.line('$')") < 8 then
      c.lua("vim.cmd('edit!')")
    end
  end
end

local first = os.time()
for seed = tonumber(vim.env.LU_SEED) or first, tonumber(vim.env.LU_SEED) or first + 7 do
  math.randomseed(seed)
  local c = child.new({ columns = 80, lines = 40 })
  c.open(list)
  c.lua("vim.fn.setreg('\"', 'first\\n') math.randomseed(...)", seed)
  local problem = run(c)
  check(not problem, ("400 random edits, seed %d: %s"):format(seed, problem or "layout, ids and virtual lines all right"))
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end
finish()
