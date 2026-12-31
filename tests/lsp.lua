-- What Python tools see of a notebook, and what comes back. The second half needs `ruff`
-- and `basedpyright` (pip install) and is skipped without them.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
vim.cmd("runtime plugin/uraynus.lua")
require("uraynus").setup({})
local api = vim.api
local nb = require("uraynus.notebook")
local ipython = require("uraynus.ipython")
local lsp = require("uraynus.lsp")

local failures = 0
local function check(cond, msg)
  print((cond and "ok   " or "FAIL ") .. msg)
  if not cond then
    failures = failures + 1
  end
end

local dir = vim.fs.normalize(vim.fn.tempname())
vim.fn.mkdir(dir, "p")
local count = 0
--- A new notebook with these buffer lines.
local function open(lines)
  count = count + 1
  vim.cmd.edit(("%s/%d (é, x).ipynb"):format(dir, count)) -- characters that every program escapes in its own way
  local buf = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  nb.sync(buf)
  return buf
end
local function text(buf)
  return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

-- ───────────── masking: one cell in, the lines a tool sees out ─────────────
local function mask(lines, formatter)
  local cell = { row = 0, start = 0, first = 1, last = #lines, anchor = #lines, kind = "code", text = table.concat(lines, "\n") }
  local all = vim.list_extend({ "# %%" }, lines)
  local m = ipython.mask(all, { cell }, formatter)
  check(#m.lines == #all + 1, "rows stay where they are: " .. lines[1])
  local seen = vim.list_slice(m.lines, 2, #all)
  local back = vim.split(ipython.restore(table.concat(seen, "\n"), m.originals), "\n")
  check(vim.deep_equal(back, lines), "and the original comes back")
  return vim.tbl_map(function(l)
    return (l:gsub("%s*# uraynus:%d+$", ""))
  end, seen), m
end
for _, case in ipairs({
  { "a line magic", { "%matplotlib inline", "x = 1" }, { "None", "x = 1" } },
  { "shell", { "if x:", "    !ls 'it", "    y" }, { "if x:", "    None", "    y" } },
  { "shell over two lines", { "!pip install a \\", "  b", "x" }, { "None", "", "x" } },
  { "help", { "np.array?", "?np", "x??  # why" }, { "None", "None", "None" } },
  { "captured shell output", { "files, b = !ls", "a.b = %who" }, { "files, b = get_ipython()", "a.b = get_ipython()" } },
  { "%time keeps the assignment and its columns", { "%time x = f(1)" }, { "if 1: x = f(1)" } },
  { "another language", { "%%bash", "echo \"don't", "", "  if [" }, { "None", "", "", "" } },
  { "%%time is Python", { "%%time", "x = 1" }, { "None", "x = 1" } },
  { "%%capture defines a name", { "%%capture out --no-stderr", "x = 1" }, { "out = get_ipython()", "x = 1" } },
  { "%% only on the first line", { "x = 1", "%%time" }, { "x = 1", "None" } },
  { "modulo at a line start", { "(a", " % b)", "x = 5 % 3" }, { "(a", " % b)", "x = 5 % 3" } },
  { "strings", { 's = """', "%magic", "!ls", '"""', "'%s?' # ok?" }, { 's = """', "%magic", "!ls", '"""', "'%s?' # ok?" } },
  { "a string with quotes and escapes", { [[a = 'it\'s (' + "#"]], "!ls" }, { [[a = 'it\'s (' + "#"]], "None" } },
  { "continued line", { "x = 1 \\", "  % 2" }, { "x = 1 \\", "  % 2" } },
  { "a subscript with a string", { 'd["k"] = !pwd', "s = 'a=%d'" }, { 'd["k"] = get_ipython()', "s = 'a=%d'" } },
  { "%time with a loop", { "%time for i in x: f(i)" }, { "None" } },
  { "an indented cell", { "  %matplotlib inline" }, { "None" } },
  { "automatic calls", { "/f 1 2", ",g a b" }, { "None", "None" } },
  { "not equal", { "a != b", "a %= 2" }, { "a != b", "a %= 2" } },
}) do
  local seen = mask(case[2])
  check(vim.deep_equal(seen, case[3]), case[1] .. ": " .. table.concat(seen, " | "))
end
check(mask({ "%time x = f(1)" }, true)[1] == "None", "a formatter gets one simple statement for %time")
local _, m = mask({ "!echo {os.getcwd()} for", "plot(x);  # done" })
check(m.lines[#m.lines] == "(None, cwd, echo, getcwd, os)" or m.lines[#m.lines] == "(None, echo, getcwd, os)", "names in hidden lines count as used: " .. m.lines[#m.lines])
check(m.semicolon[1] and m.shown[2], "the last statement and its `;` are known")
local code = { "f(", "  1)  # c", "# end" }
ipython.keep_semicolon(code)
check(code[2] == "  1);  # c", "`;` goes back before the comment")

-- ───────────── with real servers ─────────────
if vim.fn.executable("ruff") == 0 or vim.fn.executable("basedpyright-langserver") == 0 then
  print("SKIP language servers: ruff and basedpyright not installed")
else
  local function start(buf, name)
    local cmd = name == "ruff" and { "ruff", "server" } or { "basedpyright-langserver", "--stdio" }
    return vim.lsp.start({
      name = name,
      cmd = cmd,
      root_dir = dir,
      settings = name ~= "ruff" and { basedpyright = { analysis = { typeCheckingMode = "standard" } } } or nil,
    }, { bufnr = buf })
  end
  --- Wait until the diagnostics say what is expected: {"row:code", ...}
  local function expect(buf, want, label)
    local got
    vim.wait(20000, function()
      got = {}
      for _, d in ipairs(vim.diagnostic.get(buf, { severity = { min = vim.diagnostic.severity.INFO } })) do
        got[#got + 1] = ("%d:%s"):format(d.lnum, d.code or d.message)
      end
      table.sort(got)
      return vim.deep_equal(got, want)
    end, 100)
    vim.wait(500) -- and that it stays so
    check(vim.deep_equal(got, want), label .. ": " .. table.concat(got, " "))
  end

  -- (servers read the folder when they start)
  local util = {}
  for i = 1, 60 do
    util[i] = "# " .. i
  end
  vim.list_extend(util, { "def helper():", "    return 1" })
  vim.fn.writefile(util, dir .. "/util_of_test.py")

  local lines = {
    "# %% [markdown]",
    "# x = 1  two spaces stay  ",
    "#no space",
    "",
    "# %%",
    "from __future__ import annotations",
    "",
    "%matplotlib inline",
    "",
    "# %%",
    "import os",
    "",
    "!pip install \"it's",
    "",
    "# %%",
    "%%bash",
    "echo \"don't",
    "",
    "# %%",
    "%time total = 1 + 1",
    "!echo {os.getcwd()}",
    "",
    "# %%",
    "import asyncio",
    "",
    "total",
    "",
    "# %%",
    "await asyncio.sleep(0)",
    "display(total)",
    "missing_name",
    "total == 3;",
  }
  local buf = open(lines)
  start(buf, "ruff")
  expect(buf, { "30:B018", "30:F821" }, "ruff reports what is wrong, and only that")
  start(buf, "basedpyright")
  expect(buf, { "30:B018", "30:F821", "30:reportUndefinedVariable", "30:reportUnusedExpression" }, "basedpyright too")

  local function request(name, method, row, col, extra)
    local client = vim.lsp.get_clients({ name = name, bufnr = buf })[1]
    local params = vim.tbl_extend("force", {
      textDocument = vim.lsp.util.make_text_document_params(buf),
      position = { line = row, character = col },
    }, extra or {})
    local res = client:request_sync(method, params, 10000, buf)
    return res and res.result, client
  end
  local def = request("basedpyright", "textDocument/definition", 25, 1)
  check(def and def[1] and def[1].range.start.line == 19 and def[1].range.start.character == 6, "go to definition finds `%time total = …`")
  local hover = request("basedpyright", "textDocument/hover", 25, 1)
  check(hover and vim.inspect(hover):find("total", 1, true) ~= nil, "hover works")
  local refs = request("basedpyright", "textDocument/references", 25, 1, { context = { includeDeclaration = true } })
  local last = 0
  for _, r in ipairs(refs or {}) do
    last = math.max(last, r.range.start.line)
  end
  check(last == 31, "references stay inside the buffer")
  local rename, client = request("basedpyright", "textDocument/rename", 25, 1, { newName = "result" })
  vim.lsp.util.apply_workspace_edit(rename, client.offset_encoding)
  local renamed = text(buf)
  check(renamed:find("%time result = 1 + 1", 1, true) and renamed:find("display(result)", 1, true), "rename reaches the %time line")
  check(not renamed:find("uraynus", 1, true) and renamed:find("%%bash\necho \"don't", 1, true) ~= nil, "and touches nothing else")

  -- a rename that reaches another file, further down than the notebook is long
  buf = open({ "# %%", "from util_of_test import helper", "", "# %%", "helper()", "!echo {helper()}" })
  start(buf, "basedpyright")
  vim.wait(2000)
  local uses = request("basedpyright", "textDocument/references", 4, 1, { context = { includeDeclaration = true } })
  local at = vim.tbl_map(function(r)
    return vim.fs.basename(r.uri) .. ":" .. r.range.start.line
  end, uses or {})
  table.sort(at)
  check(#at == 3 and at[3] == "util_of_test.py:60", "references in other files: " .. table.concat(at, " "))
  rename, client = request("basedpyright", "textDocument/rename", 4, 1, { newName = "assist" })
  vim.lsp.util.apply_workspace_edit(rename, client.offset_encoding)
  check(text(buf):find("import assist\n\n# %%\nassist()", 1, true) ~= nil, "rename in the notebook")
  check(api.nvim_buf_get_lines(vim.fn.bufnr(dir .. "/util_of_test.py"), 60, 61, false)[1] == "def assist():", "and in the module")

  -- a completion that adds an import, in a notebook that starts with text
  buf = open({ "# %% [markdown]", "# Title", "", "# %%", "OrderedDic" })
  start(buf, "basedpyright")
  vim.wait(1500)
  local items = request("basedpyright", "textDocument/completion", 4, 10)
  local edit
  for _, item in ipairs((items or {}).items or {}) do
    if item.label == "OrderedDict" and item.labelDetails.description == "collections" then
      local c = vim.lsp.get_clients({ name = "basedpyright" })[1]
      edit = c:request_sync("completionItem/resolve", item, 10000, buf).result.additionalTextEdits
      vim.lsp.util.apply_text_edits(edit, buf, c.offset_encoding)
    end
  end
  check(text(buf):find("# %%\nfrom collections import OrderedDict", 1, true) ~= nil, "auto-import lands in the code cell")

  -- formatting
  lines = {
    "# %% [markdown]",
    "#   a  list  ",
    "",
    "# %%",
    "%time x = f( 1 )",
    "import os,sys",
    "files = !ls *.py",
    "y = {  'a':1 }",
    "plot(y );",
    "",
    "# %%",
    "%%html",
    "<b  >",
    "",
    "# %%",
    "def g( a ):",
    "  %timeit a",
    "  return a",
    "",
    "",
    "",
    "# %%",
    "%load_ext x",
    "g( 1 ) # shown",
  }
  buf = open(lines)
  start(buf, "ruff")
  vim.wait(1000)
  local cursor_line = 24
  api.nvim_win_set_cursor(0, { cursor_line, 2 })
  lsp.format(buf)
  local want = table.concat({
    "# %% [markdown]",
    "#   a  list  ",
    "",
    "# %%",
    "%time x = f( 1 )",
    "import os, sys",
    "",
    "files = !ls *.py",
    'y = {"a": 1}',
    "plot(y);",
    "",
    "# %%",
    "%%html",
    "<b  >",
    "",
    "# %%",
    "def g(a):",
    "    %timeit a",
    "    return a",
    "",
    "",
    "",
    "# %%",
    "%load_ext x",
    "g(1)  # shown",
  }, "\n")
  check(text(buf) == want, "cells are formatted, everything else is left alone")
  if text(buf) ~= want then
    print(vim.diff(want .. "\n", text(buf) .. "\n"))
  end
  check(api.nvim_win_get_cursor(0)[1] == cursor_line + 1, "the cursor stays on its line")
  local tick = api.nvim_buf_get_changedtick(buf)
  lsp.format(buf)
  check(api.nvim_buf_get_changedtick(buf) == tick, "formatting twice changes nothing more")
  api.nvim_buf_set_lines(buf, 8, 9, false, { "y = {  'a':1 }" })
  vim.lsp.buf.format({ timeout_ms = 3000 })
  vim.wait(1000)
  check(text(buf) == want, "vim.lsp.buf.format() is as safe")

  -- gq: a code cell is formatted, prose is wrapped with its comment leader
  api.nvim_buf_set_lines(buf, 8, 9, false, { "y = {  'a':1 }" })
  api.nvim_win_set_cursor(0, { 9, 0 })
  vim.cmd("normal! gqq")
  check(text(buf) == want, "gq formats the cell")
  vim.bo[buf].textwidth = 30
  api.nvim_buf_set_lines(buf, 1, 2, false, { "# one two three four five six seven" })
  api.nvim_win_set_cursor(0, { 2, 0 })
  vim.cmd("normal! gqq")
  check(text(buf):find("# one two three four five six\n# seven\n", 1, true) ~= nil, "gq wraps prose")

  -- a formatter that fails
  local real_format, real_notify, said = vim.lsp.buf.format, vim.notify, nil
  vim.lsp.buf.format = function()
    error("no formatter today")
  end
  vim.notify = function(message)
    said = message
  end
  require("uraynus.config").options.format_on_save = true
  local before = text(buf)
  vim.cmd.write()
  vim.lsp.buf.format, vim.notify = real_format, real_notify
  check(not vim.bo[buf].modified and text(buf) == before, "a failing formatter doesn't stop the save")
  check(said and said:find("no formatter today", 1, true) ~= nil, "but says so: " .. tostring(said))
  check(#vim.fn.getbufinfo({ buflisted = 0 }) == #vim.tbl_filter(function(b)
    return not b.name:find("uraynus%-cells")
  end, vim.fn.getbufinfo({ buflisted = 0 })), "no scratch buffers left")

  -- an ordinary Python file next to it
  vim.fn.writefile({ "%x", "import os", "1 + 1" }, dir .. "/plain.py")
  vim.cmd.edit(dir .. "/plain.py")
  buf = api.nvim_get_current_buf()
  vim.bo[buf].filetype = "python"
  start(buf, "ruff")
  vim.wait(5000, function()
    return #vim.diagnostic.get(buf) > 0
  end, 50)
  check(#vim.diagnostic.get(buf) > 0, "a .py file keeps its diagnostics")
end

for _, c in ipairs(vim.lsp.get_clients()) do
  c:stop(true)
end
for _, b in ipairs(api.nvim_list_bufs()) do
  vim.bo[b].modified = false
end
vim.fn.delete(dir, "rf")
print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
vim.cmd(failures == 0 and "qa!" or "cq!")
