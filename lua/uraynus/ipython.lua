-- What a Python tool may see of a notebook.
--
-- Cells can hold things that are not Python: `%magic`, `!shell`, `name?`, whole `%%bash`
-- cells. Tools (language servers, formatters) get a version in which each such line is
-- replaced by a harmless statement that ends in `# uraynus:<n>`; `restore` turns those
-- back into the original lines. Rows never move, and Python code keeps its columns.
local M = {}

local MARK = "# uraynus:"

--- Cell magics whose body is ordinary Python.
local python_body = {}
for _, name in ipairs({ "time", "timeit", "capture", "prun", "memit", "manim", "px", "autopx", "debug" }) do
  python_body[name] = true
end

local keywords = {}
for word in
  ([[False None True and as assert async await break class continue def del elif else except
     finally for from global if import in is lambda nonlocal not or pass raise return try
     while with yield]]):gmatch("%S+")
do
  keywords[word] = true
end

--- Statements that can't follow `if 1:` on one line.
local compound = {}
for word in ("for while with if try def class async match @"):gmatch("%S+") do
  compound[word] = true
end

--- Follow one line of Python. `open` is what earlier lines left open: a triple quote,
--- a number of brackets, a trailing backslash.
---@return integer code_end byte length of the line without its comment and trailing blanks
local function scan(line, open)
  local i, code_end = 1, #line
  open.backslash = false
  while i <= #line do
    if open.quote then
      local s, e = line:find(open.quote, i, true)
      local escape = line:find("\\", i, true)
      if escape and (not s or escape < s) then
        i = escape + 2
      elseif s then
        open.quote = nil
        i = e + 1
      else
        break
      end
    else
      i = line:find("[\"'#%(%)%[%]{}]", i)
      local c = i and line:sub(i, i)
      if not c then
        break
      elseif c == "#" then
        code_end = i - 1
        break
      elseif c == '"' or c == "'" then
        open.quote = line:sub(i, i + 2) == c:rep(3) and c:rep(3) or c
        i = i + #open.quote
      else
        local opens = c == "(" or c == "[" or c == "{"
        open.depth = math.max(0, open.depth + (opens and 1 or -1))
        i = i + 1
      end
    end
  end
  while code_end > 0 and line:sub(code_end, code_end):find("%s") do
    code_end = code_end - 1
  end
  if line:sub(-1) == "\\" and code_end == #line then
    open.backslash = true
  elseif open.quote and #open.quote == 1 then
    open.quote = nil -- a string can't continue on the next line without a backslash
  end
  return code_end
end

local function is_open(open)
  return open.quote ~= nil or open.depth > 0 or open.backslash
end

---@class uraynus.Masked
---@field lines string[] the text for the tool; one line longer than the buffer
---@field hidden table<integer, boolean> 0-based rows that are not the user's Python
---@field shown table<integer, boolean> rows where a cell's last statement starts: Jupyter displays its value
---@field semicolon table<integer, boolean> cells (by index) that end in `;`
---@field foreign table<integer, boolean> cells (by index) in another language, like `%%bash`
---@field originals {text: string, verbatim?: boolean}[] what `# uraynus:<n>` stands for

--- Replace everything that isn't Python.
---@param lines string[] the whole buffer
---@param cells uraynus.Cell[]
---@param formatter? boolean for a formatter, which would break up `if 1: x`
---@return uraynus.Masked
function M.mask(lines, cells, formatter)
  local out = { lines = vim.list_slice(lines), hidden = {}, shown = {}, semicolon = {}, foreign = {}, originals = {} }
  local names = {} -- identifiers in hidden lines, so an import used only there counts as used
  local seen_code = false

  local function hide(row, stand_in, verbatim)
    local line = lines[row + 1]
    table.insert(out.originals, { text = verbatim and line or vim.trim(line), verbatim = verbatim })
    out.lines[row + 1] = ("%s%s%d"):format(stand_in, MARK, #out.originals)
    out.hidden[row] = true
    for word in line:gmatch("%f[%w_][%a_][%w_]*") do
      if not keywords[word] then
        names[word] = true
      end
    end
  end

  for index, c in ipairs(cells) do
    if c.row then
      -- A statement between cells keeps import sorting inside each cell. Not before the
      -- first code: `from __future__` has to be the first statement of the file.
      if seen_code then
        hide(c.row, "None  ")
      end
      out.hidden[c.row] = true
    end
    if c.kind ~= "code" then
      for row = c.first, c.last do
        out.hidden[row] = true
      end
    else
      local open = { depth = 0 }
      local foreign, in_magic, at_top = false, false, true
      local statement -- row where the last unindented statement starts
      for row = c.first, c.last do
        local line = lines[row + 1]
        local code = vim.trim(line)
        local indent = line:match("^%s*")
        local cell_magic, args = code:match("^%%%%([%w_]+)%s*(.*)$")
        if code == "" then
          open.backslash = false
        elseif foreign or in_magic then
          hide(row, "", true)
          in_magic = in_magic and code:sub(-1) == "\\"
        elseif at_top and cell_magic then
          foreign = not python_body[cell_magic]
          out.foreign[index] = foreign
          local captured = cell_magic == "capture" and args:match("^[%a_][%w_]*")
          hide(row, captured and captured .. " = get_ipython()  " or "None  ")
          seen_code = true
        elseif is_open(open) then
          scan(line, open)
          at_top = false
        else
          at_top = false
          -- `files = !ls`, also `d["files"] = !ls`
          local plain = line:gsub("%b[]", function(index)
            return ("i"):rep(#index)
          end)
          local target = plain:match("^%s*[%a_][%w_%s,.]*=%s*%f[!%%]")
          local timed = code:match("^%%time%s+(%S+)")
          if timed and not compound[timed] and not formatter then
            hide(row, indent .. "if 1: " .. code:sub(7) .. "  ") -- same width as "%time "
          elseif code:match("^[%%!?,;/]") then
            -- IPython takes the indentation off a cell that starts with it
            hide(row, (statement and indent or "") .. "None  ", not statement)
            in_magic = code:sub(-1) == "\\"
          elseif target then
            hide(row, line:sub(1, #target) .. "get_ipython()  ")
            in_magic = code:sub(-1) == "\\"
          else
            local code_end = scan(line, open)
            if code_end > 0 and line:sub(code_end, code_end) == "?" then
              hide(row, indent .. "None  ")
              open = { depth = 0 }
            elseif code_end > 0 then
              out.semicolon[index] = line:sub(code_end, code_end) == ";"
            end
          end
          if code:sub(1, 1) ~= "#" then
            seen_code = true
            statement = indent == "" and row or statement
          end
        end
      end
      if statement then
        out.shown[statement] = true
      end
    end
  end

  names = vim.tbl_keys(names)
  table.sort(names)
  table.insert(out.lines, "(" .. table.concat(vim.list_extend({ "None" }, names), ", ") .. ")")
  return out
end

--- Put the original lines back into text that came from a tool.
---@param text string one or more lines
---@param originals table see uraynus.Masked
function M.restore(text, originals)
  if not text:find(MARK, 1, true) then
    return text
  end
  local lines = vim.split(text, "\n", { plain = true })
  for i, line in ipairs(lines) do
    local n = line:match(MARK .. "(%d+)%s*$")
    local original = n and originals[tonumber(n)]
    if original then
      lines[i] = (original.verbatim and "" or line:match("^%s*")) .. original.text
    end
  end
  return table.concat(lines, "\n")
end

--- Put back the `;` that hides a cell's output: formatters for scripts remove it.
---@param lines string[] code of one cell, changed in place
function M.keep_semicolon(lines)
  local open, last, last_end = { depth = 0 }, nil, nil
  for i, line in ipairs(lines) do
    if is_open(open) or not line:match("^%s*[%%!?]") then
      local code_end = scan(line, open)
      if code_end > 0 then
        last, last_end = i, code_end
      end
    end
  end
  local line = last and lines[last]
  if line and line:sub(last_end, last_end) ~= ";" then
    lines[last] = line:sub(1, last_end) .. ";" .. line:sub(last_end + 1)
  end
end

return M
