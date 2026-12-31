-- Completion and hover from the running kernel, through Neovim's LSP client like any
-- completion plugin does it. Needs ipykernel and pandas; the last part basedpyright.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
vim.cmd("runtime plugin/uraynus.lua")
require("uraynus").setup({})
local api = vim.api
local nb = require("uraynus.notebook")

local failures = 0
local function check(cond, msg)
  print((cond and "ok   " or "FAIL ") .. msg)
  if not cond then
    failures = failures + 1
  end
  return cond
end

local dir = vim.fs.normalize(vim.fn.tempname())
vim.fn.mkdir(dir, "p")
vim.fn.writefile({ "a,b" }, dir .. "/data.csv")
vim.cmd.edit(dir .. "/a.ipynb")
local buf = api.nvim_get_current_buf()

--- Replace the last cell by one line and put the cursor behind it (or at `|`).
local function type_line(text)
  local col = (text:find("|", 1, true) or #text + 1) - 1
  text = text:gsub("|", "")
  local last = nb.layout(buf)
  last = last[#last]
  api.nvim_buf_set_lines(buf, last.first, -1, false, { text })
  api.nvim_win_set_cursor(0, { last.first + 1, math.min(col, math.max(0, #text)) })
  return { line = last.first, character = vim.str_utfindex(text, "utf-16", col) }
end
local function request(name, method, position)
  local client = vim.lsp.get_clients({ name = name, bufnr = buf })[1]
  local res = client:request_sync(method, { textDocument = vim.lsp.util.make_text_document_params(buf), position = position }, 5000, buf)
  return res and res.result
end
--- Labels offered behind `text`, and what the line becomes with the first that fits.
---@param once? boolean don't ask again when the kernel wasn't fast enough for a menu
local function complete(text, once)
  local answer
  vim.wait(once and 0 or 20000, function()
    answer = request("uraynus", "textDocument/completion", type_line(text))
    return not answer.isIncomplete
  end, 50)
  local labels = {}
  for _, item in ipairs(answer.items) do
    table.insert(labels, item.label)
  end
  local typed = text:gsub("|.*", ""):match("[%w_%%\128-\255]*$")
  local after
  for _, item in ipairs(answer.items) do
    if not after and vim.startswith(item.label, typed) then
      vim.lsp.util.apply_text_edits({ item.textEdit }, buf, "utf-16")
      after = api.nvim_buf_get_lines(buf, -2, -1, false)[1]
    end
  end
  return labels, after, answer
end

api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# %%",
  "import pandas as pd, numpy as np",
  "df = pd.DataFrame({'price': [1, 2], 'my col': [3, 4], '日本': [5, 6]})",
  "d = {'alpha': {'x': 1}, 'it': 2}",
  "class Thing: pass",
  "thing = Thing(); thing.made_up = 1",
  "array = np.zeros((3, 4), 'float32')",
  "exec('hidden_name = [1, 2, 3]')",
  "",
  "# %%",
  "",
})
check(#vim.lsp.get_clients({ name = "uraynus", bufnr = buf }) == 1, "the server is attached")
local labels, _, answer = complete('df["', true)
check(#labels == 0 and answer.isIncomplete, "nothing before a kernel runs")

api.nvim_win_set_cursor(0, { 2, 0 })
nb.run("cell")
local function idle()
  local st = nb.bufs[buf]
  return st.kernel.state == "idle" and not nb.is_busy(st) and nb.layout(buf)[1].id and (st.cells[nb.layout(buf)[1].id] or {}).state == "done"
end
if not check(vim.wait(120000, idle, 20), "kernel ready") then
  print(vim.inspect({ nb.bufs[buf].kernel, nb.bufs[buf].cells, nb.bufs[buf].nb }))
end

local after
labels, after = complete('df["')
check(table.concat(labels, ",") == "my col,price,日本", "columns: " .. table.concat(labels, ","))
labels, after = complete('df["pr|"]')
check(after == 'df["price"]', "the typed part is replaced: " .. tostring(after))
labels, after = complete('"😀日本", df["日|"]')
check(after == '"😀日本", df["日本"]', "with wide characters before it: " .. tostring(after))
labels = complete('d["alpha"]["')
check(table.concat(labels, ",") == "x", "keys of a nested dict")
labels = complete("thing.")
check(table.concat(labels, ",") == "made_up", "attributes set at run time")
labels, after = complete("  hidden_n")
check(after == "  hidden_name", "names the source doesn't show: " .. table.concat(labels, ","))
labels, after = complete("%mat")
check(after == "%matplotlib", "magics: " .. tostring(after))
labels = complete("mat")
check(not vim.list_contains(labels, "%matplotlib"), "but only after %")
labels = complete('open("')
check(#labels == 0, "nothing for a string just opened")
labels, after = complete('open("da|")')
check(after == 'open("data.csv")', "files: " .. tostring(after))
labels = complete('df.groupby("')
check(#labels == 0, "no magics inside strings")

-- hover
---@param expect? string ask again until the answer has this: the kernel may take too long at first
local function hover(text, expect, server)
  local answer
  vim.wait(expect and 10000 or 0, function()
    local result = request(server or "uraynus", "textDocument/hover", type_line(text))
    answer = result and result.contents.value or ""
    return expect and answer:find(expect, 1, true) ~= nil
  end, 50)
  return answer
end
local text = hover("d|f", "DataFrame")
check(text:find("**DataFrame** rows 2", 1, true) and text:find("price", 1, true), "hover on a DataFrame: " .. text:gsub("\n.*", ""))
text = hover("arr|ay", "float32")
check(text:find("**ndarray** 3 × 4 · float32", 1, true) ~= nil, "hover on an array: " .. text:gsub("\n.*", ""))
text = hover("np.zeros((3, 4))|")
check(text == "", "nothing where there is no name")
api.nvim_win_set_cursor(0, { 2, 0 })
text = hover("d['alpha']; hidden_n|ame", "length")
check(text:find("**list** length 3", 1, true) ~= nil, "hover on a list: " .. text:gsub("\n.*", ""))
text = hover("pd.read_c|sv", "```python")
check(text:find("Signature", 1, true) == nil and text:find("```python\npd.read_csv(", 1, true) ~= nil, "hover on a function shows its signature")

-- a busy kernel is not asked
type_line("import time; time.sleep(3)")
nb.run("cell")
vim.wait(1000, function()
  return nb.is_busy(nb.bufs[buf])
end, 5)
api.nvim_buf_set_lines(buf, -1, -1, false, { "", "# %%", "" })
local started = vim.uv.hrtime()
labels, _, answer = complete('df["', true)
local took = (vim.uv.hrtime() - started) / 1e6
check(#labels == 0 and answer.isIncomplete and took < 100, ("busy kernel: empty answer after %.0f ms"):format(took))
vim.wait(10000, function()
  return not nb.is_busy(nb.bufs[buf])
end, 20)

if vim.fn.executable("basedpyright-langserver") == 0 then
  print("SKIP together with basedpyright: not installed")
else
  local python = nb.bufs[buf].kernel.python
  local id = vim.lsp.start({ name = "basedpyright", cmd = { "basedpyright-langserver", "--stdio" }, root_dir = dir }, { bufnr = buf })
  local client = assert(vim.lsp.get_client_by_id(id))
  vim.wait(5000, function()
    return client.initialized
  end)
  check(vim.tbl_get(client.settings, "python", "pythonPath") == python, "basedpyright uses the kernel's Python")
  --- Ask both at once, like blink.cmp does, until basedpyright knows pandas.
  local function both(line, known)
    local seen
    vim.wait(40000, function()
      local position = type_line(line)
      vim.wait(300)
      local params = { textDocument = vim.lsp.util.make_text_document_params(buf), position = position }
      local res = vim.lsp.buf_request_sync(buf, "textDocument/completion", params, 10000) or {}
      seen = {}
      for id, r in pairs(res) do
        local name = vim.lsp.get_client_by_id(id).name
        seen[name] = vim.tbl_map(function(item)
          return item.label
        end, r.result and (r.result.items or r.result) or {})
      end
      return vim.list_contains(seen.basedpyright or {}, known)
    end, 200)
    return seen
  end
  local seen = both("df.", "groupby")
  check(vim.list_contains(seen.basedpyright, "groupby"), "basedpyright lists DataFrame methods")
  check(#seen.uraynus > 0 and vim.list_contains(seen.uraynus, "price") and not vim.list_contains(seen.uraynus, "groupby"), "the kernel only adds the rest: " .. table.concat(seen.uraynus, ","))
  text = hover("d|f", "rows 2", "basedpyright")
  check(text:find("^%*%*DataFrame%*%* rows 2") and text:find("(variable) df", 1, true) ~= nil, "one hover with the value and the type")
  local own = vim.lsp.get_clients({ name = "uraynus" })[1]
  check(not own:supports_method("textDocument/hover"), "and not a second one")
  client:stop(true)
  vim.wait(3000, function()
    return own:supports_method("textDocument/hover")
  end)
  check(own:supports_method("textDocument/hover"), "without basedpyright the kernel answers alone")
end

vim.bo[buf].modified = false
vim.fn.delete(dir, "rf")
print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
vim.cmd(failures == 0 and "qa!" or "cq!")
