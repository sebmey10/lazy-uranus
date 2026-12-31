-- Language servers and formatters in a notebook.
--
-- The buffer is Python with `# %%` lines, but notebook code is not a script: it has IPython
-- syntax, shows bare expressions, and imports things halfway. So
--   * Python servers are sent the masked text (ipython.lua) instead of the buffer's,
--   * diagnostics that are only true for a script are dropped,
--   * formatting works on the code of each cell and never sees anything else.
local ipython = require("uraynus.ipython")
local ui = require("uraynus.ui")
local M = {}

local api = vim.api

--- Cells of a notebook buffer, or nil for any other buffer.
local function cells_of(buf)
  local nb = require("uraynus.notebook")
  return nb.bufs[buf] and api.nvim_buf_is_loaded(buf) and nb.layout(buf)
end

local function is_python(buf)
  return vim.bo[buf].filetype == "python"
end

local masks = {} ---@type table<integer, {tick: integer, mask: uraynus.Masked}>

--- The buffer as Python servers see it (computed once per change).
---@return uraynus.Masked?
local function masked(buf)
  if not cells_of(buf) or not api.nvim_buf_is_loaded(buf) then
    masks[buf] = nil -- closed, before the server's answer came
    return nil
  end
  local tick = api.nvim_buf_get_changedtick(buf)
  local memo = masks[buf]
  if not memo or memo.tick ~= tick then
    memo = { tick = tick, mask = ipython.mask(api.nvim_buf_get_lines(buf, 0, -1, false), cells_of(buf)) }
    masks[buf] = memo
  end
  return memo.mask
end

-- ─────────────────────────── language servers ───────────────────────────

local python_servers = {}
for _, name in ipairs({ "pyright", "basedpyright", "ruff", "ty", "pyrefly", "pylsp", "jedi_language_server", "zuban", "pylyzer" }) do
  python_servers[name] = true
end

local function uri_of(buf)
  return vim.lsp.util.make_text_document_params(buf).uri
end

--- One spelling for a file: servers escape more characters than Neovim does (`(`, `,`), and
--- write the drive in lower case.
local function plain(uri)
  return (vim.uri_decode(uri):gsub("^file:///%a:", string.lower))
end

---@return integer? buf the notebook a request or notification is about
function M.notebook_of(params)
  local uri = vim.tbl_get(params or {}, "textDocument", "uri")
  if not uri then
    return
  end
  uri = plain(uri)
  for buf in pairs(require("uraynus.notebook").bufs) do
    if plain(uri_of(buf)) == uri then
      return buf
    end
  end
end

local function is_import(text)
  return text:match("^%s*import%s") or text:match("^%s*from%s")
end

--- The notebook a part of an answer is about: what it says itself, else its surroundings.
local function subject(value, around)
  local uri = value.uri or value.targetUri or vim.tbl_get(value, "textDocument", "uri")
  if uri then
    return M.notebook_of({ textDocument = { uri = uri } })
  end
  return around
end

--- Is this place in the line at the end that only the masked text has (names used in hidden
--- lines), or a hint inside a hidden line?
local function is_outside(item, buf, mask)
  local count = api.nvim_buf_line_count(buf)
  local line = vim.tbl_get(item, "range", "start", "line")
  local hint = vim.tbl_get(item, "position", "line")
  return line and line >= count or hint and (hint >= count or mask.hidden[hint])
end

--- Turn an answer about masked text into one about the buffer, in place. An answer can be
--- about several files (a rename), and about none of them being a notebook.
---@param buf? integer the notebook this part is about
local function restore_answer(value, buf)
  if type(value) ~= "table" then
    return
  end
  buf = subject(value, buf)
  local mask = buf and masked(buf)
  if vim.islist(value) then
    for i = #value, 1, -1 do
      local about = type(value[i]) == "table" and subject(value[i], buf)
      if about and masked(about) and is_outside(value[i], about, masked(about)) then
        table.remove(value, i)
      end
    end
  end
  if type(value.newText) == "string" then
    if not mask then
      return
    end
    value.newText = ipython.restore(value.newText, mask.originals)
    local range = value.range
    local at_row_start = range and range.start.character == 0 and vim.deep_equal(range.start, range["end"])
    if at_row_start and mask.hidden[range.start.line] and is_import(value.newText) then
      -- an automatic import outside a code cell: put it in the first one
      for _, c in ipairs(cells_of(buf)) do
        if c.kind == "code" and c.row then
          range.start.line, range["end"].line = c.first, c.first
          break
        end
      end
    end
    return
  end
  for key, v in pairs(value) do
    if key == "changes" then
      for uri, edits in pairs(v) do
        restore_answer(edits, M.notebook_of({ textDocument = { uri = uri } }))
      end
    else
      restore_answer(v, buf)
    end
  end
end

--- Requests whose answer holds edits, or places all over the file.
local restored_methods = {
  ["textDocument/codeAction"] = true,
  ["codeAction/resolve"] = true,
  ["completionItem/resolve"] = true,
  ["textDocument/rename"] = true,
  ["textDocument/references"] = true,
  ["textDocument/documentHighlight"] = true,
  ["textDocument/inlayHint"] = true,
}

local format_methods = {
  ["textDocument/formatting"] = true,
  ["textDocument/rangeFormatting"] = true,
  ["textDocument/rangesFormatting"] = true,
  ["textDocument/onTypeFormatting"] = true,
}

--- Hover: the variable's value in the kernel, above what the server says about it.
local function with_live_value(buf, params, callback)
  return function(err, result)
    local static = result and vim.lsp.util.convert_input_to_markdown_lines(result.contents) or {}
    require("uraynus.complete").hover(buf, params.position, #static > 0, function(live)
      if live then
        local text = #static > 0 and live .. "\n---\n" .. table.concat(static, "\n") or live
        result = { contents = { kind = "markdown", value = text }, range = result and result.range }
      end
      callback(err, result)
    end)
  end
end

--- The notebook that completion items and code actions were last asked for: resolving one
--- doesn't say where it came from. nil when that was another file.
local last_asked ---@type integer?

--- Stand between Neovim and a Python server, for notebook buffers only.
local function wrap(client)
  local rpc = client.rpc
  local notify, request = rpc.notify, rpc.request

  function rpc.notify(method, params)
    local buf = M.notebook_of(params)
    local mask = buf and masked(buf)
    if mask and method == "textDocument/didOpen" then
      params = vim.deepcopy(params)
      params.textDocument.text = table.concat(mask.lines, "\n") .. "\n"
    elseif mask and method == "textDocument/didChange" then
      params = {
        textDocument = params.textDocument,
        contentChanges = { { text = table.concat(mask.lines, "\n") .. "\n" } },
      }
    end
    return notify(method, params)
  end

  function rpc.request(method, params, callback, ...)
    local buf = M.notebook_of(params)
    if buf and format_methods[method] then
      -- e.g. vim.lsp.buf.format(): the server would format the masked text
      vim.schedule(function()
        if method ~= "textDocument/onTypeFormatting" then
          M.format(buf)
        end
        callback(nil, nil)
      end)
      return true, -1
    end
    if method == "textDocument/completion" or method == "textDocument/codeAction" then
      last_asked = buf
    end
    if buf and method == "textDocument/completion" then
      callback = require("uraynus.complete").listen(buf, params, callback)
    elseif buf and method == "textDocument/hover" and client.name ~= "ruff" then
      callback = with_live_value(buf, params, callback)
    end
    if restored_methods[method] then
      local about, original = buf or method:find("/resolve$") and last_asked or nil, callback
      callback = function(err, result)
        restore_answer(result, about)
        original(err, result)
      end
    end
    return request(method, params, callback, ...)
  end

  client.handlers["workspace/applyEdit"] = function(err, params, ctx)
    restore_answer(params.edit)
    return vim.lsp.handlers["workspace/applyEdit"](err, params, ctx)
  end
end

local ours = {} ---@type table<integer, string> client id → the Python we set

--- Make Pyright / basedpyright look for packages where the kernel does, so imports that
--- work when the cell runs aren't marked as missing. A `pythonPath` the user set wins.
---@param python? string
function M.use_python(buf, python)
  if not python then
    return
  end
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    local current = vim.tbl_get(client.settings or {}, "python", "pythonPath")
    local checks_imports = client.name == "pyright" or client.name == "basedpyright"
    if checks_imports and current ~= python and (not current or current == ours[client.id]) then
      ours[client.id] = python
      client.settings = vim.tbl_deep_extend("force", client.settings or {}, { python = { pythonPath = python } })
      client:notify("workspace/didChangeConfiguration", { settings = client.settings })
    end
  end
end

local wrapped = {} ---@type table<integer, boolean> client ids

--- One hover answer per name: our own server only gives it when no Python server does
--- (some interfaces, like noice.nvim, can't show two).
local function choose_hover(buf, leaving)
  local other, own = false, nil
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    if client.name == "uraynus" then
      own = client
    elseif client.id ~= leaving and wrapped[client.id] and client.name ~= "ruff" then
      other = other or client:supports_method("textDocument/hover")
    end
  end
  if own then
    own.server_capabilities.hoverProvider = not other
  end
end

local function on_attach(buf, client)
  local st = require("uraynus.notebook").bufs[buf]
  if not st or not client then
    return
  end
  if python_servers[client.name] and is_python(buf) then
    if not wrapped[client.id] then
      wrapped[client.id] = true
      wrap(client)
      -- it was opened with the plain text just before
      client:notify("textDocument/didChange", {
        textDocument = { uri = uri_of(buf), version = vim.lsp.util.buf_versions[buf] },
        contentChanges = {},
      })
    end
    M.use_python(buf, (st.kernel or {}).python)
  end
  choose_hover(buf)
end

-- ─────────────────────────── diagnostics ───────────────────────────

--- Rules about scripts and modules that don't hold in a notebook.
local script_only = {
  E402 = true, -- import not at the top of the file
  E703 = true, -- `;` at the end: hides a cell's output
  F404 = true, -- `from __future__` not at the top
  D100 = true, -- module without docstring
  INP001 = true, -- not part of a package
  I001 = true, -- imports not sorted: cells import what they need; format on save still sorts
  W391 = true, -- blank lines at the end of the file
  E302 = true, -- two blank lines around functions: the edges of a cell do that
  E305 = true,
}

local unused_value = {
  B018 = true,
  B015 = true,
  reportUnusedExpression = true,
  reportUnusedCallResult = true,
}

--- Names every notebook has.
local function is_ipython_name(name)
  return name:match("^_+$")
    or name:match("^_i*%d*$")
    or vim.list_contains({ "display", "get_ipython", "In", "Out", "exit", "quit" }, name)
end

--- Is this row inside a function or class?
local function in_definition(lines, row)
  while row > 0 and not (lines[row + 1] or ""):match("^[%w_@]") do
    row = row - 1
  end
  local line = lines[row + 1] or ""
  return line:match("^def%s") or line:match("^async%s+def%s") or line:match("^class%s")
end

--- Drop the diagnostics that aren't true in a notebook.
---@return table[] kept, boolean changed
function M.filter(buf, diags)
  local mask = is_python(buf) and masked(buf)
  if not mask or #diags == 0 then
    return diags, false
  end
  local count = api.nvim_buf_line_count(buf)
  local kept = vim.tbl_filter(function(d)
    local code, message = tostring(d.code or ""), d.message or ""
    if mask.hidden[d.lnum] or d.lnum >= count or script_only[code] then
      return false
    end
    if mask.shown[d.lnum] and unused_value[code] then
      return false
    end
    if code == "F821" or code == "reportUndefinedVariable" then
      return not is_ipython_name(message:match("[\"'`]([%w_]+)[\"'`]") or "")
    end
    if message:find("allowed only within async", 1, true) or code == "F704" or code == "PLE1142" then
      return in_definition(mask.lines, d.lnum) ~= nil
    end
    return not message:find("__future__ must be at the beginning", 1, true)
  end, diags)
  return kept, #kept ~= #diags
end

local function filter_diagnostics(buf)
  for ns in pairs(vim.diagnostic.get_namespaces()) do
    local kept, changed = M.filter(buf, vim.diagnostic.get(buf, { namespace = ns }))
    if changed then
      vim.diagnostic.set(ns, buf, kept)
    end
  end
end

-- ─────────────────────────── formatting ───────────────────────────

local CELL = "None  # uraynus-cell "

local function has_syntax_error(code)
  local ok, tree = pcall(function()
    return vim.treesitter.get_string_parser(code, "python"):parse()[1]
  end)
  return ok and tree:root():has_error()
end

local function trim_blank(lines)
  local first, last = 1, #lines
  while first <= last and not lines[first]:match("%S") do
    first = first + 1
  end
  while last >= first and not lines[last]:match("%S") do
    last = last - 1
  end
  return vim.list_slice(lines, first, last)
end

--- Clients that can format, other than through us.
local function format_clients(buf)
  return vim.lsp.get_clients({ bufnr = buf, method = "textDocument/formatting" })
end

--- Do something other plugins' autocommands don't notice. Never while waiting: a `:wall` that a
--- timer runs meanwhile would go past us, too, and write the buffer's text into the .ipynb.
local function unnoticed(fn)
  local ignored = vim.o.eventignore
  vim.o.eventignore = "all"
  local ok, err = pcall(fn)
  vim.o.eventignore = ignored
  if not ok then
    error(err, 0)
  end
end

--- Format lines with whatever the user has set up for Python (conform.nvim or a language
--- server), in a scratch buffer next to the notebook so the project's settings apply.
---@return string[]? lines, string? err
local function run_formatter(buf, lines)
  local path = vim.fs.joinpath(vim.fs.dirname(api.nvim_buf_get_name(buf)), ("uraynus-cells-%d.py"):format(vim.uv.os_getpid()))
  local scratch
  local ok, err = pcall(function()
    unnoticed(function()
      scratch = api.nvim_create_buf(false, false)
      api.nvim_buf_set_name(scratch, path)
      vim.bo[scratch].buftype = "nofile" -- an autosave plugin doesn't write it
      vim.bo[scratch].swapfile = false
      vim.bo[scratch].filetype = "python"
      vim.bo[scratch].expandtab, vim.bo[scratch].shiftwidth = vim.bo[buf].expandtab, vim.bo[buf].shiftwidth
      api.nvim_buf_set_lines(scratch, 0, -1, false, lines)
      for _, client in ipairs(format_clients(buf)) do
        vim.lsp.buf_attach_client(scratch, client.id)
      end
    end)
    -- inside the scratch buffer: LSP format requests are always about the current one
    api.nvim_buf_call(scratch, function()
      local has_conform, conform = pcall(require, "conform")
      if has_conform then
        for _, f in ipairs(conform.list_formatters(scratch)) do
          if f.name == "isort" then
            vim.fn.writefile({}, path) -- it leaves the text alone when there is no such file
          end
        end
        local failed
        conform.format({ bufnr = scratch, async = false, quiet = true, timeout_ms = 3000, lsp_format = "fallback" }, function(e)
          failed = e
        end)
        if failed then
          error(failed, 0)
        end
      elseif #format_clients(scratch) > 0 then
        vim.lsp.buf.format({ bufnr = scratch, timeout_ms = 3000 })
      end
    end)
  end)
  local result = ok and api.nvim_buf_get_lines(scratch, 0, -1, false) or nil
  pcall(unnoticed, function()
    api.nvim_buf_delete(scratch, { force = true })
  end)
  vim.uv.fs_unlink(path)
  return result, not ok and tostring(err):gsub("\nstack traceback.*", "") or nil
end

local formatting = false -- a save may come while we wait for the formatter

--- Format the code cells of a notebook. Text cells, `%%bash`-like cells and cells with a
--- syntax error stay as they are. When anything looks off afterwards, nothing changes.
---@param only? integer index of the one cell to format
function M.format(buf, only)
  local cells = cells_of(buf)
  if not cells or not is_python(buf) or formatting then
    return
  end
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local mask = ipython.mask(lines, cells, true)
  local input, sent = {}, {}
  for i, c in ipairs(cells) do
    local body = vim.list_slice(mask.lines, c.first + 1, c.anchor + 1)
    local code = table.concat(body, "\n")
    local wanted = c.kind == "code" and not mask.foreign[i] and (not only or only == i)
    if wanted and code:match("%S") and not has_syntax_error(code) then
      table.insert(sent, i)
      table.insert(input, CELL .. i)
      vim.list_extend(input, body)
    end
  end
  if #sent == 0 then
    return
  end
  -- names used in what the formatter can't see, or a fixer would remove their imports
  table.insert(input, CELL .. "end")
  table.insert(input, mask.lines[#mask.lines])

  formatting = true
  local output, err = run_formatter(buf, input)
  formatting = false
  if output and not vim.deep_equal(lines, api.nvim_buf_get_lines(buf, 0, -1, false)) then
    return -- a plugin changed the text meanwhile
  end
  if not output then
    ui.notify("Could not format the notebook: " .. err, "WARN")
    return
  end
  local formatted, order, current = {}, {}, nil
  for _, l in ipairs(output) do
    local id = l:match("^" .. vim.pesc(CELL) .. "(%w+)$")
    if id then
      current = {}
      table.insert(order, tonumber(id))
      formatted[tonumber(id) or id] = current
    elseif current then
      table.insert(current, l)
    end
  end
  local function hidden_ids(text)
    return table.concat(vim.iter(text:gmatch("# uraynus:%d+")):totable(), " ")
  end
  if not vim.deep_equal(order, sent) or hidden_ids(table.concat(input, "\n")) ~= hidden_ids(table.concat(output, "\n")) then
    ui.notify("The formatter changed the cells themselves, so its result was not used", "WARN")
    return
  end

  for n = #sent, 1, -1 do
    local c = cells[sent[n]]
    local new = trim_blank(formatted[sent[n]])
    new = vim.split(ipython.restore(table.concat(new, "\n"), mask.originals), "\n")
    if mask.semicolon[sent[n]] then
      ipython.keep_semicolon(new)
    end
    local old = vim.list_slice(lines, c.first + 1, c.anchor + 1)
    local hunks = vim.diff(table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n", { result_type = "indices" })
    for h = #hunks, 1, -1 do
      local from, count, new_from, new_count = unpack(hunks[h])
      local at = c.first + (count == 0 and from or from - 1)
      api.nvim_buf_set_lines(buf, at, at + count, false, vim.list_slice(new, new_from, new_from + new_count - 1))
    end
  end
end

--- 'formatexpr' (`gq`): format the cell, but wrap the prose of a text cell like Vim does.
function M.formatexpr()
  local buf, row = api.nvim_get_current_buf(), vim.v.lnum - 1
  for i, c in ipairs(cells_of(buf) or {}) do
    if row >= c.first and row <= c.last and c.kind == "code" and api.nvim_get_mode().mode ~= "i" then
      M.format(buf, i)
      return 0
    end
  end
  return 1 -- Vim's own formatting
end

--- Format before saving. By default this follows LazyVim's autoformat toggles
--- (`<leader>uf` / `<leader>uF`). A formatter's failure never stops the save.
function M.format_on_save(buf)
  local choice = require("uraynus.config").format_on_save
  local ok, err = true, nil
  if choice == true then
    ok, err = pcall(M.format, buf)
  elseif choice == nil and _G.LazyVim then
    ok, err = pcall(LazyVim.format, { buf = buf })
  end
  if not ok then
    ui.notify("Could not format the notebook: " .. tostring(err), "WARN")
  end
end

--- `<leader>cf`, `:LazyFormat` and format-on-save use this in notebooks instead of conform.
local function register_with_lazyvim()
  LazyVim.format.register({
    name = "lazy-uraynus",
    primary = true,
    priority = 200, -- before conform.nvim (100)
    format = M.format,
    sources = function(buf)
      if not cells_of(buf) or not is_python(buf) then
        return {}
      end
      local names = vim.tbl_map(function(client)
        return client.name
      end, format_clients(buf))
      local has_conform, conform = pcall(require, "conform")
      for _, f in ipairs(has_conform and conform.list_formatters(buf) or {}) do
        table.insert(names, f.name)
      end
      return names
    end,
  })
end

-- ─────────────────────────── setup ───────────────────────────

function M.setup()
  local group = api.nvim_create_augroup("uraynus.lsp", { clear = true })
  api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(ev)
      on_attach(ev.buf, vim.lsp.get_client_by_id(ev.data.client_id))
    end,
  })
  api.nvim_create_autocmd("LspDetach", {
    group = group,
    callback = function(ev)
      if vim.b[ev.buf].uraynus then
        choose_hover(ev.buf, ev.data.client_id)
      end
    end,
  })
  local busy = false
  api.nvim_create_autocmd("DiagnosticChanged", {
    group = group,
    callback = function(ev)
      if not busy and vim.b[ev.buf].uraynus then
        busy = true
        filter_diagnostics(ev.buf)
        busy = false
      end
    end,
  })
  api.nvim_create_autocmd("FileType", {
    group = group,
    callback = function(ev)
      if vim.b[ev.buf].uraynus and vim.bo[ev.buf].filetype == "python" then
        vim.bo[ev.buf].formatexpr = "v:lua.require'uraynus.lsp'.formatexpr()"
        require("uraynus.complete").attach(ev.buf)
      end
    end,
  })
  api.nvim_create_autocmd("BufDelete", {
    group = group,
    callback = function(ev)
      masks[ev.buf] = nil
    end,
  })
  if _G.LazyVim then
    register_with_lazyvim()
  end
end

return M
