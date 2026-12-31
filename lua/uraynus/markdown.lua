-- The look of text cells. The buffer holds markdown as comments; here it is made to read
-- like a page. The line with the cursor shows its source.
--
-- Ordinary text stays the buffer's own text: signs are hidden and spans get colours, so
-- searching, spell checking and selecting work as anywhere else. What can't be shown that
-- way (tables, maths on its own, lines of HTML) is replaced by rows of virtual text.
local config = require("uraynus.config")
local inline = require("uraynus.inline")
local rpc = require("uraynus.rpc")

local M = {}

local api = vim.api

---@class uraynus.MarkdownLine
---@field s integer byte column where the markdown starts, after the comment sign
---@field text string the markdown
---@field marks table[] {column, options}: colours and hidden characters
---@field rows? fun(width: integer): table[][] shown instead of the line: rows of chunks
---@field target? boolean it says where a `[name]` leads
---@field hidden? boolean nothing of it is shown
---@field block? {[1]: integer, [2]: integer} lines that show their source together
---@field below? table[] chunks: a virtual line under it
---@field pictures {source: string, alt: string, width?: integer}[] shown below the line
---@field whole string the line as it is in the buffer
---@field alone? boolean it looks like this whatever the other lines are

--- Maths as the engine reads it: source → lines, false while it is asked.
---@type table<string, string[]|false>
local maths = {}
local waiting = {} ---@type fun()[] called when an answer comes

-- ───────────────────────────── one line ─────────────────────────────

---@param line uraynus.MarkdownLine
---@param s integer byte column where it starts
---@param e integer byte column where it ends (exclusive)
---@param opts table extmark options
local function mark(line, s, e, opts)
  if e > s then
    opts.end_col = e
    opts.priority = opts.priority or 210
    line.marks[#line.marks + 1] = { s, opts }
  end
end

local function conceal(line, s, e, char, hl)
  mark(line, s, e, { conceal = char or "", hl_group = hl })
end

--- Show `chunks` at a column, in front of the text there.
local function insert(line, col, chunks)
  line.marks[#line.marks + 1] = { col, { virt_text = chunks, virt_text_pos = "inline", conceal = "" } }
end

---@class uraynus.MarkdownContext what the lines of a cell have in common
---@field links table<string, string>
---@field missing string[] maths that has to be asked for

---@param ctx uraynus.MarkdownContext
local function read(ctx, text)
  return inline.parse(text, ctx.links, function(source)
    local shown = maths[source]
    if not shown then
      ctx.missing[#ctx.missing + 1] = source
    end
    return shown and table.concat(shown, " ") or nil
  end)
end

--- A line of markdown as plain text (for the outline).
function M.plain(text)
  local out = {}
  for _, row in ipairs(inline.chunks(read({ links = {}, missing = {} }, text), text)) do
    for _, chunk in ipairs(row) do
      out[#out + 1] = chunk[1]
    end
  end
  return table.concat(out)
end

--- Style a part of the line as inline markdown.
---@param from integer byte in line.text, 1-based
---@param base? string highlight of all of it
local function styled(line, ctx, from, base)
  local text = line.text:sub(from)
  local parsed = read(ctx, text)
  local off = line.s + from - 2 -- column in the buffer before the first byte of `text`
  if base then
    mark(line, off + 1, off + 1 + #text, { hl_group = base, priority = 205 })
  end
  vim.list_extend(line.pictures, parsed.pictures)
  local alone = #parsed.pictures == 1
  local newline = false
  for _, seg in ipairs(parsed.segments) do
    local shown = seg.show or text:sub(seg.from, seg.to)
    alone = alone and (seg.picture or shown:find("^%s*$") ~= nil)
    newline = newline or seg.newline and seg.to < #text
  end
  if newline then
    line.rows = function(width)
      local rows = {}
      for _, row in ipairs(inline.chunks(parsed, text, base)) do
        vim.list_extend(rows, M.wrap(row, width))
      end
      return rows
    end
    return
  end
  local anything = text:lower():find("<br") ~= nil
  for _, seg in ipairs(parsed.segments) do
    local s, e = off + seg.from, off + seg.to + 1
    if seg.picture and alone and inline.is_file_name(parsed.pictures[1].alt) then
      seg.show = "" -- the picture says it all
    elseif seg.picture and alone then
      seg.show, seg.hl = parsed.pictures[1].alt, { "UraynusFaint" }
    end
    if #seg.hl > 0 or seg.url then
      mark(line, s, e, { hl_group = seg.hl, url = seg.url })
    end
    if seg.show then
      conceal(line, s, e)
      if seg.show ~= "" then
        insert(line, s, { { seg.show, base and vim.list_extend({ base }, seg.hl) or seg.hl } })
      end
    end
    anything = anything or (seg.show or text:sub(seg.from, seg.to)):find("%S") ~= nil
  end
  -- a line of tags only
  line.hidden = not anything and from == 1 and #line.pictures == 0 and text:find("%S") ~= nil
end

-- ───────────────────────────── rows of virtual text ─────────────────────────────

local function width_of(chunks)
  local w = 0
  for _, c in ipairs(chunks) do
    w = w + api.nvim_strwidth(c[1])
  end
  return w
end

--- Break chunks at blanks into rows of at most `width` columns.
---@param chunks table[]
---@param width integer
---@return table[][]
function M.wrap(chunks, width)
  if width_of(chunks) <= width then
    return { chunks }
  end
  local rows, row, used = {}, {}, 0
  local function next_row()
    rows[#rows + 1], row, used = row, {}, 0
  end
  local blank, word = nil, {} -- a word can have several colours
  local function put_word()
    local w, gap = width_of(word), blank and api.nvim_strwidth(blank[1]) or 0
    if used > 0 and used + gap + w > width then
      next_row()
    elseif blank then
      row[#row + 1] = blank
      used = used + gap
    end
    for _, piece in ipairs(word) do
      local text = piece[1]
      while used + api.nvim_strwidth(text) > width do -- a word that is wider than a row
        local n = width - used
        while n > 0 and api.nvim_strwidth(vim.fn.strcharpart(text, 0, n)) > width - used do
          n = n - 1
        end
        n = math.max(n, used == 0 and 1 or 0)
        row[#row + 1] = { vim.fn.strcharpart(text, 0, n), piece[2] }
        text = vim.fn.strcharpart(text, n)
        next_row()
      end
      row[#row + 1] = { text, piece[2] }
      used = used + api.nvim_strwidth(text)
    end
    blank, word = nil, {}
  end
  for _, chunk in ipairs(chunks) do
    for space, text in chunk[1]:gmatch("(%s*)(%S*)") do
      if space ~= "" then
        put_word()
        blank = { space, chunk[2] }
      end
      if text ~= "" then
        word[#word + 1] = { text, chunk[2] }
      end
    end
  end
  put_word()
  if #row > 0 then
    next_row()
  end
  return rows
end

--- Show `rows` instead of the lines first … last.
---@param rows fun(width: integer): table[][]
local function replace(lines, first, last, rows)
  local count = last - first + 1
  for i = first, last do
    lines[i].block = { first, last }
    local n = i - first + 1
    lines[i].rows = function(width)
      local all = rows(width)
      if i < last then
        return { all[n] }
      end
      return vim.list_slice(all, count) -- what is left goes below the last line
    end
  end
end

-- ───────────────────────────── tables ─────────────────────────────

local function split_row(text)
  local cells, cell, i = {}, "", 1
  text = text:gsub("^%s*|", ""):gsub("|%s*$", "")
  while i <= #text do
    local c = text:sub(i, i)
    local code = c == "`" and text:match("^`+[^`]+`+", i)
    if text:sub(i, i + 1) == "\\|" then
      cell, i = cell .. "|", i + 2
    elseif c == "|" then
      cells[#cells + 1], cell, i = vim.trim(cell), "", i + 1
    else
      cell, i = cell .. (code or c), i + #(code or c)
    end
  end
  cells[#cells + 1] = vim.trim(cell)
  return cells
end

--- `|:--|--:|` → how the columns are aligned.
local function alignment(text)
  if not text or not text:find("-", 1, true) or not text:find("^[%s|:-]+$") then
    return nil
  end
  local align = {}
  for i, c in ipairs(split_row(text)) do
    if not c:find("^:?%-+:?$") then
      return nil
    end
    align[i] = c:find("^:.*:$") and "center" or c:find(":$") and "right" or "left"
  end
  return align
end

local GAP = 3 -- blanks between columns

--- Column widths that fit in `room`: the widest ones give way first.
local function fit(widths, room)
  local limit = 0
  for _, w in ipairs(widths) do
    limit = math.max(limit, w)
  end
  local function total()
    local sum = GAP * (#widths - 1)
    for _, w in ipairs(widths) do
      sum = sum + math.min(w, limit)
    end
    return sum
  end
  while total() > room and limit > 6 do
    limit = limit - 1
  end
  return vim.tbl_map(function(w)
    return math.min(w, limit)
  end, widths)
end

--- A table: its header, a thin rule, its rows. Like the tables of outputs.
---@param first integer
---@param last integer
local function table_block(lines, first, last, align, ctx)
  local columns = #align
  local cells = {} -- by line, by column: chunks
  local widths = {}
  for c = 1, columns do
    widths[c] = 1
  end
  for i = first, last do
    cells[i] = {}
    if i ~= first + 1 then
      local texts = split_row(lines[i].text)
      for c = 1, columns do
        local text = texts[c] or ""
        local base = i == first and "UraynusMdTableHead" or nil
        local rows = inline.chunks(read(ctx, text), text, base)
        local chunks = {}
        for k, row in ipairs(rows) do
          if k > 1 then
            chunks[#chunks + 1] = { " ", "UraynusMarkdown" }
          end
          vim.list_extend(chunks, row)
        end
        cells[i][c] = chunks
        widths[c] = math.max(widths[c], width_of(chunks))
      end
    end
  end
  for i = first, last do
    lines[i].rows = function(width)
      local fitted = fit(widths, width)
      if i == first + 1 then
        local total = GAP * (columns - 1)
        for _, w in ipairs(fitted) do
          total = total + w
        end
        return { { { ("─"):rep(math.min(total, width)), "UraynusMdTable" } } }
      end
      local wrapped, height = {}, 1
      for c = 1, columns do
        wrapped[c] = M.wrap(cells[i][c], fitted[c])
        height = math.max(height, #wrapped[c])
      end
      local rows = {}
      for r = 1, height do
        local row = {}
        for c = 1, columns do
          local part = wrapped[c][r] or {}
          local pad = fitted[c] - width_of(part)
          local left = align[c] == "right" and pad or align[c] == "center" and math.floor(pad / 2) or 0
          row[#row + 1] = { (" "):rep(left + (c > 1 and GAP or 0)), "UraynusMarkdown" }
          vim.list_extend(row, part)
          row[#row + 1] = { (" "):rep(pad - left), "UraynusMarkdown" }
        end
        rows[r] = row
      end
      return rows
    end
  end
end

-- ───────────────────────────── code and maths ─────────────────────────────

--- Colour the code between two fences as its language.
local function highlight_code(lines, first, last, language)
  local lang = vim.treesitter.language.get_lang(language:lower()) or language:lower()
  local text = {}
  for i = first, last do
    text[#text + 1] = lines[i].text
  end
  local source = table.concat(text, "\n")
  local ok, parser = pcall(vim.treesitter.get_string_parser, source, lang)
  local query = ok and vim.treesitter.query.get(lang, "highlights")
  if not query then
    return
  end
  local root = parser:parse()[1]:root()
  for id, node in query:iter_captures(root, source) do
    local name = query.captures[id]
    if not name:find("^_") and name ~= "spell" and name ~= "nospell" then
      local r1, c1, r2, c2 = node:range()
      for r = r1, math.min(r2, last - first) do
        local line = lines[first + r]
        local s, e = r == r1 and c1 or 0, r == r2 and c2 or #line.text
        mark(line, line.s + s, line.s + math.min(e, #line.text), { hl_group = "@" .. name .. "." .. lang, priority = 206 })
      end
    end
  end
end

---@param last integer the closing fence, or the last line when there is none
local function code_block(lines, first, last, closed)
  local language = lines[first].text:match("^%s*[`~]+%s*{?%.?([%w_+#-]*)") or ""
  for i = first, last do
    local line = lines[i]
    if i == first or closed and i == last then
      line.rows = function(width)
        local label = i == first and language or ""
        local blank = (" "):rep(math.max(width - #label - 2, 0))
        return { { { blank .. label .. "  ", { "UraynusMdBlock", "UraynusFaint" } } } }
      end
    end
    line.fill = "UraynusMdBlock"
  end
  local to = closed and last - 1 or last
  if to > first and language ~= "" then
    highlight_code(lines, first + 1, to, language)
  end
end

--- Maths on its own lines.
local function maths_block(lines, first, last, ctx)
  local text = {}
  for i = first, last do
    text[#text + 1] = lines[i].text
    mark(lines[i], lines[i].s, lines[i].s + #lines[i].text, { hl_group = "UraynusMdMath", priority = 205 })
  end
  local source = vim.trim(table.concat(text, "\n"))
  local shown = maths[source]
  if not shown then
    ctx.missing[#ctx.missing + 1] = source
  end
  if not shown or #shown == 0 then
    return
  end
  replace(lines, first, last, function(width)
    if #shown == 1 then
      return M.wrap({ { "  " .. shown[1], "UraynusMdMath" } }, width)
    end
    return vim.tbl_map(function(row)
      return { { "  " .. row, "UraynusMdMath" } }
    end, shown)
  end)
end

--- Does maths on its own start here? Returns how its last line looks.
local function maths_end(text)
  local rest = text:match("^%s*%$%$(.*)$")
  if rest then
    if rest:find("%$%$") then
      return rest:find("^.-%$%$%s*$") and "" or nil -- on one line, or inside a sentence
    end
    return "%$%$%s*$"
  end
  local environment = text:match("^%s*\\begin{(%a+%*?)}")
  return environment and ("\\end{%s}"):format(vim.pesc(environment)) or text:find("^%s*\\\\%[") and "\\\\%]" or nil
end

-- ───────────────────────────── other lines ─────────────────────────────

local function heading(line, ctx, level, from)
  local group = "UraynusMdH" .. level
  conceal(line, line.s, line.s + from - 1)
  styled(line, ctx, from, group)
  -- "## Title ##"
  local tail = line.text:match("()%s+#+%s*$")
  if tail and tail > from then
    conceal(line, line.s + tail - 1, line.s + #line.text)
  end
  if level == 1 then
    -- a terminal has one size of letters: a rule as long as the title makes it larger
    local title = line.text:sub(from):gsub("%s+#+%s*$", "")
    local width = 0
    for _, row in ipairs(inline.chunks(read(ctx, title), title)) do
      width = math.max(width, width_of(row))
    end
    line.below = { { ("━"):rep(math.max(width, 1)), "UraynusMdH1Rule" } }
  end
end

local CALLOUTS = {
  note = "DiagnosticInfo", tip = "DiagnosticOk", important = "DiagnosticInfo",
  warning = "DiagnosticWarn", caution = "DiagnosticError",
}

local BULLETS = { "•", "◦", "▪" }

--- A line of a paragraph, list or quote.
local function text_line(line, ctx)
  local text, from = line.text, 1
  local blank = text:match("()%s+$") -- two blanks are a line break; 'list' would show them
  if blank then
    conceal(line, line.s + blank - 1, line.s + #text)
  end
  local base
  while true do -- quotes in quotes
    local sign = text:match("^%s*>%s?", from)
    if not sign then
      break
    end
    local at = line.s + from - 1
    base = "UraynusMdQuote"
    conceal(line, at, at + #sign - 1, "▎", "UraynusMdQuoteBar")
    if #sign == 1 then
      conceal(line, at, at + 1, "▎", "UraynusMdQuoteBar")
    elseif #sign > 1 and not sign:find("%s$") then
      conceal(line, at + #sign - 1, at + #sign)
    end
    -- the bar goes on where the line wraps
    line.marks[#line.marks + 1] = {
      line.s,
      {
        virt_text = { { "▎", "UraynusMdQuoteBar" } },
        virt_text_win_col = from - 1,
        virt_text_repeat_linebreak = true,
        conceal = "",
      },
    }
    from = from + #sign
  end
  local kind = base and text:match("^%[!(%a+)%]%s*$", from)
  if kind and CALLOUTS[kind:lower()] then
    kind = kind:lower()
    local name = kind:sub(1, 1):upper() .. kind:sub(2)
    conceal(line, line.s + from - 1, line.s + #text)
    insert(line, line.s + from - 1, { { name, { CALLOUTS[kind], "UraynusMdBold" } } })
    return
  end
  local indent, bullet, gap = text:match("^(%s*)([-*+])(%s+)", from)
  if bullet then
    local at = line.s + from - 1 + #indent
    from = from + #indent + 1 + #gap
    local box = text:match("^%[([ xX])%]%s", from)
    if box then
      -- "- [ ] task" → "☐ task"
      conceal(line, at, at + 1 + #gap)
      local col = line.s + from - 1
      conceal(line, col, col + 3, box == " " and "☐" or "☑", "UraynusMdBullet")
      from = from + 4
    else
      local level = math.min(math.floor(#indent:gsub("\t", "  ") / 2) + 1, #BULLETS)
      conceal(line, at, at + 1, BULLETS[level], "UraynusMdBullet")
    end
  else
    local number
    indent, number = text:match("^(%s*)(%d+[.)])%s", from)
    if number then
      local at = line.s + from - 1 + #indent
      mark(line, at, at + #number, { hl_group = "UraynusMdBullet" })
      from = from + #indent + #number
    end
  end
  styled(line, ctx, from, base)
end

local function is_rule(text)
  local signs = text:gsub("%s", "")
  return #signs >= 3 and (signs:find("^%-+$") or signs:find("^%*+$") or signs:find("^_+$")) ~= nil
end

--- Index of the first line from `i` on that matches, or nil.
local function find(lines, i, pattern)
  for k = i, #lines do
    if lines[k].text:find(pattern) then
      return k
    end
  end
end

--- Work out how each line of a text cell looks. Kept with the cell until its text changes.
---@param text string the cell's buffer lines
---@param comment string comment leader of the notebook's language
---@param raw boolean a raw cell: no markdown in it
---@param changed fun() called when it looks different: maths was read
---@param before? uraynus.MarkdownLine[] what it was until now: lines that are the same are kept
---@return uraynus.MarkdownLine[]
function M.parse(text, comment, raw, changed, before)
  local lines = {}
  local known = {} ---@type table<string, uraynus.MarkdownLine[]>
  for _, line in ipairs(before or {}) do
    if line.alone then
      known[line.whole] = known[line.whole] or {}
      table.insert(known[line.whole], line)
    end
  end
  local ctx = { links = {}, missing = {} } ---@type uraynus.MarkdownContext
  for i, l in ipairs(vim.split(text, "\n", { plain = true })) do
    local s = 0
    if l:sub(1, #comment) == comment then
      s = #comment + (l:sub(#comment + 1, #comment + 1) == " " and 1 or 0)
    end
    local line = { s = s, text = l:sub(s + 1), whole = l, marks = {}, pictures = {} }
    lines[i] = line
    mark(line, s, #l, { hl_group = raw and "UraynusRaw" or "UraynusMarkdown", priority = 200 })
    local name, url = line.text:match("^%s*%[([^%]^][^%]]*)%]:%s*<?([^%s>]+)")
    if name then
      ctx.links[name:lower()] = url
      line.target = true
    end
  end

  local i = raw and #lines + 1 or 1
  while i <= #lines do
    local line = lines[i]
    local t = line.text
    local fence = t:match("^%s*(```+)[^`]*$") or t:match("^%s*(~~~+)")
    local align = t:find("|", 1, true) and lines[i + 1] and alignment(lines[i + 1].text)
    local formula = maths_end(t)
    local level = #(t:match("^#+%f[%s]") or "")
    local next_text = lines[i + 1] and lines[i + 1].text or ""
    if fence then
      local close = find(lines, i + 1, "^%s*" .. fence .. fence:sub(1, 1) .. "*%s*$")
      code_block(lines, i, close or #lines, close ~= nil)
      i = close or #lines
    elseif formula then
      local close = formula == "" and i or find(lines, i, formula)
      if close == i and formula ~= "" and t:find("^%s*%$%$") then
        close = find(lines, i + 1, formula) -- the opening signs aren't the closing ones
      end
      if close then
        maths_block(lines, i, close, ctx)
        i = close
      else
        text_line(line, ctx)
      end
    elseif align and #align > 0 then
      local last = i + 1
      while lines[last + 1] and lines[last + 1].text:find("|", 1, true) do
        last = last + 1
      end
      table_block(lines, i, last, align, ctx)
      i = last
    elseif line.target then
      mark(line, line.s, line.s + #t, { hl_group = "UraynusFaint", priority = 205 })
    elseif level >= 1 and level <= 6 then
      heading(line, ctx, level, #t:match("^#+%s*") + 1)
    elseif t:find("^%s*<!%-%-") and not t:find("-->", 1, true) then
      local close = find(lines, i, "%-%->") or i
      for k = i, close do
        lines[k].hidden = true
      end
      i = close
    elseif t:find("^%S") and not t:find("^[-*+>|]") and next_text:find("^=+%s*$") then
      heading(line, ctx, 1, 1)
      local rule = line.below
      line.below, lines[i + 1].rows = nil, function()
        return { rule }
      end
      i = i + 1
    elseif t:find("^%S") and not t:find("^[-*+>|]") and next_text:find("^%-%-+%s*$") then
      heading(line, ctx, 2, 1)
      lines[i + 1].hidden = true
      i = i + 1
    elseif is_rule(t) then
      line.rows = function(width)
        return { { { ("─"):rep(math.min(width, 60)), "UraynusMdTable" } } }
      end
    elseif next(ctx.links) == nil and next(known[line.whole] or {}) then
      lines[i] = table.remove(known[line.whole])
    else
      local missing = #ctx.missing
      text_line(line, ctx)
      line.alone = next(ctx.links) == nil and #ctx.missing == missing
    end
    i = i + 1
  end

  if #ctx.missing > 0 then
    M.read_maths(ctx.missing, changed)
  end
  return lines
end

--- Ask the engine for maths as text.
function M.read_maths(sources, done)
  waiting[#waiting + 1] = done
  sources = vim.tbl_filter(function(source)
    local new = maths[source] == nil
    maths[source] = false
    return new
  end, sources)
  if #sources == 0 then
    return -- another cell asked
  end
  rpc.request("maths", { sources = sources }, function(_, answers)
    for i, source in ipairs(sources) do
      maths[source] = answers and answers[i] or {}
    end
    local callbacks = waiting
    waiting = {}
    for _, f in ipairs(callbacks) do
      f()
    end
  end)
end

-- ───────────────────────────── placing it ─────────────────────────────

---@class uraynus.PlacedLine
---@field look string
---@field below integer virtual lines under it
---@field [integer] {[1]: integer, [2]: integer} its extmarks: id and column

--- Set the marks of a text cell.
---@param lines uraynus.MarkdownLine[]
---@param first integer row of the first line
---@param cursor_row integer that line shows its source
---@param selected? integer[] rows from … to that are selected
---@param width integer columns of the text area
---@param start fun(line: uraynus.MarkdownLine, row: integer, look: string): uraynus.PlacedLine, boolean
---  called for each line; the second result says that it looks like that already
---@param set fun(row: integer, col: integer, opts: table) set an extmark of that line
---@param picture fun(line: uraynus.MarkdownLine, i: integer): table[] the pictures of a line, as rows
---@return integer below how many virtual lines there are under the last line
function M.place(lines, first, cursor_row, selected, width, start, set, picture)
  local hide = config.conceal_markdown
  local function is_selected(row)
    return selected ~= nil and row >= selected[1] and row <= selected[2]
  end
  local function visible(chunks, row)
    if not is_selected(row) then
      return chunks
    end
    return vim.tbl_map(function(c)
      return { c[1], vim.list_extend(type(c[2]) == "table" and { unpack(c[2]) } or { c[2] }, { "Visual" }) }
    end, chunks)
  end
  local function place(line, i, row, source)
    if line.fill then
      set(row, 0, { line_hl_group = line.fill, priority = 150 })
    end
    if line.s > 0 and hide then
      set(row, 0, { end_col = line.s, conceal = "", priority = 210 })
    end
    for _, m in ipairs(line.marks) do
      if not (source and m[2].conceal) then
        set(row, m[1], vim.tbl_extend("force", { strict = false }, m[2]))
      end
    end
    local below = line.below and hide and { line.below } or {}
    if not source and line.hidden then
      set(row, 0, { end_row = row, conceal_lines = "" })
    elseif not source and line.rows then
      local rows = line.rows(width)
      if rows[1] then
        set(row, line.s, { end_col = line.s + #line.text, conceal = "", priority = 211 })
        set(row, 0, { virt_text = visible(rows[1], row), virt_text_win_col = 0, hl_mode = "combine", priority = 301 })
      else
        set(row, 0, { end_row = row, conceal_lines = "" })
      end
      below = vim.list_slice(rows, 2)
      for k, r in ipairs(below) do
        below[k] = visible(r, row)
      end
    end
    if #line.pictures > 0 then
      vim.list_extend(below, picture(line, i))
    end
    if #below > 0 then
      set(row, 0, { virt_lines = below, right_gravity = false })
    end
    return #below
  end
  local placed, known
  for i, line in ipairs(lines) do
    local row = first + i - 1
    local block = line.block or { i, i }
    local source = not hide or cursor_row - first + 1 >= block[1] and cursor_row - first + 1 <= block[2]
    placed, known = start(line, row, ("%s %s %d"):format(source, is_selected(row), width))
    if not known then
      placed.below = place(line, i, row, source)
    end
  end
  return placed.below
end

return M
