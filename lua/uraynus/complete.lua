-- Completion and hover from the running kernel: DataFrame columns, dict keys, attributes
-- of live objects, magics; the type, shape and value of a variable.
--
-- It is a small language server that lives inside Neovim, so every completion plugin (and
-- Neovim's own completion) uses it without configuration. It only adds what the Python
-- language server doesn't know, and says nothing while the kernel is busy: typing never
-- waits for a cell to finish.
local rpc = require("uraynus.rpc")
local M = {}

local api = vim.api
local TIMEOUT = 400 -- ms a menu may wait for the kernel
local Kind = vim.lsp.protocol.CompletionItemKind

--- State of a notebook whose kernel can answer now, or nil.
local function ready(buf)
  local st = require("uraynus.notebook").bufs[buf]
  local kernel = st and (st.kernel or {}).state
  if kernel ~= "idle" and kernel ~= "busy" then
    return nil
  end
  for _, cell in pairs(st.cells) do
    if cell.state == "running" or cell.state == "queued" then
      return nil
    end
  end
  return st
end

---@return uraynus.Cell? cell the code cell at a row, table? state when its kernel can answer
local function ready_cell(buf, row)
  local st = ready(buf)
  if not st then
    return nil
  end
  local nb = require("uraynus.notebook")
  for _, c in ipairs(nb.layout(buf)) do
    if c.kind == "code" and row >= c.first and row <= c.last then
      return c, st
    end
  end
end

--- A cell's text up to a position, with that position counted the way Jupyter does it
--- (in characters).
---@return {code: string, pos: integer, line: string, line_start: integer}
local function code_before(buf, cell, position)
  local lines = api.nvim_buf_get_lines(buf, cell.first, position.line + 1, false)
  local last = lines[#lines] or ""
  local line = last:sub(1, vim.str_byteindex(last, "utf-16", position.character, false))
  lines[#lines] = line
  local code = table.concat(lines, "\n")
  local pos = vim.str_utfindex(code, "utf-32")
  return { code = code, pos = pos, line = line, line_start = pos - vim.str_utfindex(line, "utf-32") }
end

-- ─────────────────────────── other servers ───────────────────────────

-- What the Python language server answers for the same word (lsp.lua lets us listen), so
-- the same name isn't listed twice.
local others = { key = nil, labels = {}, pending = {}, on_done = nil }

--- Text before the word being typed: stays the same while the word grows.
local function word_key(buf, position, line)
  return ("%d:%d:%s"):format(buf, position.line, line:gsub("[%w_\128-\255]*$", ""))
end

--- Listen to another server's completion answer.
---@return fun(err, result) callback to use in place of `callback`
function M.listen(buf, params, callback)
  local position = params.position
  local text = api.nvim_buf_get_lines(buf, position.line, position.line + 1, false)[1] or ""
  local key = word_key(buf, position, text:sub(1, vim.str_byteindex(text, "utf-16", position.character, false)))
  if others.key ~= key then
    others = { key = key, labels = {}, pending = {} }
  end
  local mine = others
  local function reply(err, result)
    if mine.pending[reply] then
      mine.pending[reply] = nil
      callback(err, result)
      if mine.on_done and not next(mine.pending) then
        mine.on_done()
      end
    end
  end
  mine.pending[reply] = true
  return function(err, result)
    for _, item in ipairs(result and (result.items or result) or {}) do
      -- a description is the module of an automatic import: another thing with that name
      if not vim.tbl_get(item, "labelDetails", "description") then
        mine.labels[item.label:match("^[^%(%s]+") or item.label] = true
      end
    end
    reply(err, result)
  end
end

--- Answer for the other server: it has nothing to add, and can take seconds to say so.
local function skip_others()
  for reply in pairs(vim.tbl_extend("force", {}, others.pending)) do
    reply(nil, { isIncomplete = false, items = {} })
  end
end

-- ─────────────────────────── completion ───────────────────────────

local kinds = {
  ["dict key"] = Kind.Field,
  ["function"] = Kind.Function,
  class = Kind.Class,
  module = Kind.Module,
  magic = Kind.Keyword,
  path = Kind.File,
  property = Kind.Property,
  param = Kind.Variable,
}

local asking = false -- one question to the kernel at a time; it answers them in order
local next_question ---@type fun()?
local last_answer = {} -- the kernel's answer for the word being typed

local function ask_kernel(st, before, key, cb)
  local typed = before.line:match("[%w_\128-\255]*$")
  if last_answer.key == key and vim.startswith(typed, last_answer.typed) and vim.uv.now() - last_answer.at < 5000 then
    return vim.schedule(function()
      cb(last_answer.reply)
    end)
  end
  if asking then
    next_question = function()
      ask_kernel(st, before, key, cb)
    end
    return
  end
  asking = true
  rpc.request("complete", { nb = st.nb, code = before.code, cursor_pos = before.pos }, function(_, reply)
    asking = false
    last_answer = { key = key, typed = typed, at = vim.uv.now(), reply = reply }
    if next_question then
      local ask = next_question
      next_question = nil
      ask()
    end
    cb(reply)
  end)
end

--- Is a match worth showing here: "always", only when it is "new" to the user's language
--- server, or not at all?
---@return "always"|"new"|nil
local function relevance(kind, line)
  local magic = line:match("^%s*%%+[%w_]*$") ~= nil
  if kind == "magic" or magic then
    return kind == "magic" and magic and "always" or nil
  elseif kind == "dict key" then
    return "always"
  elseif kind == "path" then
    return line:match("[\"'][^\"']+$") and "always" or nil -- not for a string just opened
  elseif kind == "keyword" or line:match("^%s*import%s") or line:match("^%s*from%s") or line:match("^%s*!") then
    return nil
  end
  return "new"
end

local function complete(params, reply)
  local buf, position = require("uraynus.lsp").notebook_of(params), params.position
  local cell, st = ready_cell(buf, position.line)
  if not cell then
    return reply({ isIncomplete = true, items = {} })
  end
  local before = code_before(buf, cell, position)
  local key = word_key(buf, position, before.line)
  local too_late = false
  local timer = vim.defer_fn(function()
    too_late = true
    reply({ isIncomplete = true, items = {} }) -- asked again at the next key
  end, TIMEOUT)

  ask_kernel(st, before, key, function(found)
    if too_late then
      return
    end
    timer:close()
    if not found or not found.matches then
      return reply({ isIncomplete = true, items = {} })
    end
    local typed = vim.tbl_get(found, "metadata", "_jupyter_types_experimental") or {}
    local always, new, in_string = {}, {}, false
    for i, text in ipairs(found.matches) do
      local info = typed[i] or {}
      local show = relevance(info.type, before.line)
      if show then
        local start = math.max(0, (info.start or found.cursor_start) - before.line_start)
        local start_byte = vim.str_byteindex(before.line, "utf-32", start, false)
        local lead = before.line:sub(start_byte, start_byte)
        in_string = in_string or lead == '"' or lead == "'"
        table.insert(show == "always" and always or new, {
          label = text,
          kind = kinds[info.type] or lead == "." and Kind.Property or Kind.Variable,
          sortText = "0" .. text, -- few and specific: before what the language server lists
          data = show == "new" and before.line:sub(1, start_byte):match("[%w_%.\128-\255]*$") .. text or nil,
          textEdit = {
            newText = text,
            range = {
              start = { line = position.line, character = vim.str_utfindex(before.line, "utf-16", start_byte) },
              ["end"] = position,
            },
          },
        })
      end
    end
    local function finish()
      if others.key == key then
        new = vim.tbl_filter(function(item)
          return not others.labels[item.label]
        end, new)
      end
      reply({ isIncomplete = false, items = vim.list_extend(always, new) })
    end
    if others.key ~= key or not next(others.pending) then
      finish()
    elseif in_string then
      skip_others() -- keys and files in a string: the kernel has them all
      finish()
    elseif #new > 0 then
      others.on_done = finish -- a menu waits for every server anyway
    else
      finish()
    end
  end)
end

-- ─────────────────────────── hover ───────────────────────────

--- Fields of IPython's `obj?` text: { Type = "list", ["String form"] = "[1, 2]", ... }
local function parse_inspect(text)
  local fields, name = {}, nil
  for line in vim.gsplit(text, "\n") do
    local field, rest = line:match("^(%u[%a ]+):%s*(.*)$")
    if field and (field:find("ocstring") or field:find("ignature") or vim.list_contains({ "Type", "String form", "Length", "File", "Source", "Subclasses" }, field)) then
      name = field
      fields[name] = rest
    elseif name then
      fields[name] = fields[name] .. "\n" .. line
    end
  end
  for key, value in pairs(fields) do
    fields[key] = vim.trim(value) ~= "" and value:gsub("^\n", ""):gsub("%s+$", "") or nil
  end
  return fields
end

local function clip(text, max)
  local lines = vim.split(text, "\n")
  if #lines > max then
    lines = vim.list_slice(lines, 1, max)
    table.insert(lines, "…")
  end
  return table.concat(lines, "\n")
end

--- Functions, classes and modules are described by their documentation, not their value.
local function is_definition(info)
  return info["Init signature"] ~= nil
    or vim.list_contains({ "module", "function", "method", "builtin_function_or_method", "ufunc" }, info.Type)
end

--- Markdown about the name at a position, or nil.
---@param documented boolean the language server already described it: only add live values
---@param cb fun(markdown?: string)
function M.hover(buf, position, documented, cb)
  local cell, st = ready_cell(buf, position.line)
  local line = cell and api.nvim_buf_get_lines(buf, position.line, position.line + 1, false)[1] or ""
  local byte = vim.str_byteindex(line, "utf-16", position.character, false)
  local left = line:sub(1, byte):match("[%w_%.\128-\255]*$")
  local name = left .. line:sub(byte + 1):match("^[%w_\128-\255]*")
  local lead = line:sub(1, byte - #left):sub(-1)
  if name == "" or name:match("^[%d%.]") or lead:match("[%)%]\"']") then
    return cb(nil)
  end

  local parts = { "", ".shape", ".dtype", ".device" }
  local found, waiting, done = {}, #parts, false
  local function finish()
    if done then
      return
    end
    done = true
    local it = found[""]
    if not it or not it.Type then
      return cb(nil)
    end
    if is_definition(it) then
      if documented then
        return cb(nil)
      end
      local signature = it.Signature or it["Init signature"]
      local doc = it.Docstring or it["Init docstring"]
      return cb((signature and "```python\n" .. signature .. "\n```\n" or "") .. (doc and "```text\n" .. clip(doc, 20) .. "\n```" or ""))
    end
    local facts = {}
    local value = it["String form"] or ""
    local shape = found[".shape"] and (found[".shape"]["String form"] or ""):match("^[%a%.]*%(%[?([%d, ]*)%]?%)$")
    local rows, columns = value:match("%[(%d+) rows x (%d+) columns%]%s*$") -- pandas, when shortened
    if shape then
      local sizes = vim.iter(shape:gmatch("%d+")):totable()
      table.insert(facts, #sizes > 0 and table.concat(sizes, " × ") or "scalar")
    elseif rows then
      table.insert(facts, rows .. " × " .. columns)
    elseif it.Length then
      table.insert(facts, (it.Type:match("^DataFrame$") and "rows " or "length ") .. it.Length)
    end
    local dtype = found[".dtype"] and found[".dtype"]["String form"]
    if dtype and not dtype:match("^<") then -- (`<property object …>` in pandas)
      table.insert(facts, (dtype:gsub("^torch%.", "")))
      local device = it.Type ~= "ndarray" and found[".device"] and found[".device"]["String form"]
      if device then
        table.insert(facts, device)
      end
    end
    cb(("**%s** %s\n```text\n%s\n```"):format(it.Type, table.concat(facts, " · "), clip(value, 12)))
  end
  vim.defer_fn(finish, TIMEOUT)
  for _, part in ipairs(parts) do
    local code = name .. part
    rpc.request("inspect", { nb = st.nb, code = code, cursor_pos = vim.str_utfindex(code, "utf-32") }, function(_, res)
      if res and res.found then
        found[part] = parse_inspect(res.text)
      end
      waiting = waiting - 1
      if waiting == 0 then
        finish()
      end
    end)
  end
end

--- Documentation for the selected completion item.
local function resolve(item, reply)
  local st = ready(api.nvim_get_current_buf())
  if not item.data or not st then
    return reply(item)
  end
  rpc.request("inspect", { nb = st.nb, code = item.data, cursor_pos = vim.str_utfindex(item.data, "utf-32") }, function(_, res)
    local info = res and res.found and parse_inspect(res.text) or {}
    local signature = info.Signature or info["Init signature"]
    item.detail = signature or info["String form"] and clip(info["String form"], 12)
    -- a value's docstring is only its class's
    item.documentation = signature and info.Docstring and { kind = "plaintext", value = clip(info.Docstring, 30) } or nil
    reply(item)
  end)
end

-- ─────────────────────────── the server ───────────────────────────

local function server()
  local closing, id = false, 0
  local handlers = {
    initialize = function(_, reply)
      reply({
        serverInfo = { name = "uraynus" },
        capabilities = {
          positionEncoding = "utf-16",
          hoverProvider = true,
          completionProvider = { triggerCharacters = { ".", "[", '"', "'", "%", "/" }, resolveProvider = true },
        },
      })
    end,
    ["textDocument/completion"] = complete,
    ["completionItem/resolve"] = resolve,
    ["textDocument/hover"] = function(params, reply)
      M.hover(require("uraynus.lsp").notebook_of(params), params.position, false, function(text)
        reply(text and { contents = { kind = "markdown", value = text } })
      end)
    end,
    shutdown = function(_, reply)
      closing = true
      reply(nil)
    end,
  }
  return {
    request = function(method, params, callback, on_reply)
      id = id + 1
      local mine = id
      local handler = handlers[method]
      if not handler then
        callback({ code = -32601, message = "not supported: " .. method })
        return true, mine
      end
      handler(params, function(result)
        if on_reply then
          on_reply(mine)
        end
        callback(nil, result)
      end)
      return true, mine
    end,
    notify = function()
      return true
    end,
    is_closing = function()
      return closing
    end,
    terminate = function()
      closing = true
    end,
  }
end

function M.attach(buf)
  vim.lsp.start({
    name = "uraynus",
    cmd = server,
    reuse_client = function(client)
      return client.name == "uraynus"
    end,
  }, { bufnr = buf })
end

return M
