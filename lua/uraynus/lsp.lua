-- Make LSP diagnostics and formatting notebook-aware.
--
-- The buffer is valid Python for the LSP, but a notebook allows things a script does not:
--   * IPython syntax: `%magic`, `%%cellmagic`, `!shell`, `obj?`, top-level `await`
--   * a bare expression on the last line of a cell (Jupyter displays it)
-- Diagnostics about those are dropped in notebook buffers.
local M = {}

local api = vim.api

local unused_expr_codes = {
  B018 = true, -- ruff: useless expression
  reportUnusedExpression = true, -- pyright / basedpyright
  reportUnusedCallResult = true,
}

local block_keywords = {}
for _, k in ipairs({ "def", "class", "for", "while", "if", "elif", "else", "with", "try", "except", "finally", "async", "match", "case", "return", "import", "from" }) do
  block_keywords[k] = true
end

local function is_unused_expr(d)
  if d.code and unused_expr_codes[tostring(d.code)] then
    return true
  end
  local m = (d.message or ""):lower()
  return m:find("useless expression", 1, true) ~= nil
    or m:find("expression value is unused", 1, true) ~= nil
    or (m:find("result of call expression", 1, true) ~= nil and m:find("not used", 1, true) ~= nil)
end

local function is_ipython_line(l)
  local t = l:match("^%s*(.-)%s*$")
  local c = t:sub(1, 1)
  return c == "%" or c == "!" or c == "?" or t:match("^[%w_.]+%?%??$") ~= nil
end

--- Decide which diagnostics to keep for a notebook buffer.
---@return table[] kept, boolean changed
function M.filter(buf, diags)
  local nb = require("uraynus.notebook")
  local st = nb.bufs[buf]
  if not st or #diags == 0 then
    return diags, false
  end
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  -- per row: is it inside a cell-magic cell? which rows hold a cell's last top-level statement?
  local cellmagic, last_stmt = {}, {}
  for _, c in ipairs(nb.layout(buf)) do
    if c.kind == "code" then
      local first_body
      for r = c.first, c.anchor do
        if (lines[r + 1] or ""):match("%S") then
          first_body = r
          break
        end
      end
      if first_body and lines[first_body + 1]:match("^%s*%%%%") then
        for r = c.first, c.last do
          cellmagic[r] = true
        end
      end
      -- last top-level statement: from the last unindented line to the anchor
      for r = c.anchor, c.first, -1 do
        local l = lines[r + 1] or ""
        if l:match("^%S") and not l:match("^#") then
          -- only an expression statement is displayed; a block (def/for/if/...) is not
          local kw = l:match("^([%a_]+)")
          local block = l:match(":%s*$") or (kw and block_keywords[kw])
          if not block then
            for k = r, c.anchor do
              last_stmt[k] = true
            end
          end
          break
        end
      end
    end
  end
  local kept, changed = {}, false
  for _, d in ipairs(diags) do
    local l = lines[d.lnum + 1] or ""
    local drop = cellmagic[d.lnum]
      or is_ipython_line(l)
      or (last_stmt[d.lnum] and is_unused_expr(d))
      or ((d.message or ""):find('"await" allowed only within async', 1, true) and l:match("^await"))
    if drop then
      changed = true
    else
      table.insert(kept, d)
    end
  end
  return kept, changed
end

local import_servers = { pyright = true, basedpyright = true }
local ours = {} ---@type table<integer, string> client id → the Python we set

--- Make Pyright / basedpyright look for packages where the kernel does, so imports that
--- work when the cell runs aren't marked as missing. A `pythonPath` the user set wins.
---@param python? string
function M.use_python(buf, python)
  if not python or python == vim.NIL or not vim.lsp.get_clients then
    return
  end
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    local current = vim.tbl_get(client.settings or {}, "python", "pythonPath")
    if import_servers[client.name] and current ~= python and (not current or current == ours[client.id]) then
      ours[client.id] = python
      client.settings = vim.tbl_deep_extend("force", client.settings or {}, { python = { pythonPath = python } })
      local params = { settings = client.settings }
      if vim.fn.has("nvim-0.11") == 1 then
        client:notify("workspace/didChangeConfiguration", params)
      else
        client.notify("workspace/didChangeConfiguration", params)
      end
    end
  end
end

local busy = false
function M.setup()
  local group = api.nvim_create_augroup("uraynus.lsp", { clear = true })
  api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(ev)
      local st = require("uraynus.notebook").bufs[ev.buf]
      if st then
        M.use_python(ev.buf, (st.kernel or {}).python)
      end
    end,
  })
  api.nvim_create_autocmd("DiagnosticChanged", {
    group = group,
    callback = function(ev)
      if busy or not vim.b[ev.buf].uraynus then
        return
      end
      local by_ns = {}
      for _, d in ipairs(vim.diagnostic.get(ev.buf)) do
        by_ns[d.namespace] = by_ns[d.namespace] or {}
        table.insert(by_ns[d.namespace], d)
      end
      busy = true
      for ns, diags in pairs(by_ns) do
        local kept, changed = M.filter(ev.buf, diags)
        if changed then
          pcall(vim.diagnostic.set, ns, ev.buf, kept)
        end
      end
      busy = false
    end,
  })
end

--- Format before saving, following LazyVim's autoformat toggles (`<leader>uf` / `<leader>uF`).
--- A BufWriteCmd write never fires BufWritePre, so the usual format-on-save hook can't run.
function M.format_on_save(buf)
  local cfg = require("uraynus.config")
  if cfg.format_on_save == false then
    return
  end
  if rawget(_G, "LazyVim") and LazyVim.format then
    pcall(LazyVim.format, { buf = buf })
  elseif cfg.format_on_save == true then
    local ok, conform = pcall(require, "conform")
    if ok then
      pcall(conform.format, { bufnr = buf, lsp_format = "fallback", timeout_ms = 3000 })
    else
      pcall(vim.lsp.buf.format, { bufnr = buf, timeout_ms = 3000 })
    end
  end
end

return M
