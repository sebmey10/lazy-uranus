-- Rendered look for markdown cells, done with extmarks on the commented
-- lines of the percent buffer: markers are concealed (they come back on the
-- cursor line, like Jupyter's edit mode) and spans get highlight groups.
local M = {}

local api = vim.api
local PICTURE = "▣ " -- in front of the name of an image

---@class uraynus.MarkdownLine
---@field marks table[] {col, options}: highlights and hidden characters, drawn with the line
---@field inline table[] {col, chunks}: text shown in between the line's own
---@field whole? table chunks shown instead of the line
---@field empty? table chunks for the rows that are left over when the source of a table's
---  line is longer than what is shown
---@field above? table virtual line
---@field below? table virtual line

---@param line uraynus.MarkdownLine
---@param s integer byte col where it starts
---@param e integer byte col where it ends (exclusive)
---@param opts table extmark options
local function mark(line, s, e, opts)
  opts.end_col = e
  opts.priority = opts.priority or 210
  line.marks[#line.marks + 1] = { s, opts }
end

local function conceal(line, s, e, char)
  mark(line, s, e, { conceal = char or "" })
end

local function insert(line, col, chunks)
  line.inline[#line.inline + 1] = { col, chunks }
end

--- Show `chunks` instead of the line.
local function replace(line, chunks)
  conceal(line, line.s, line.s + #line.text)
  line.whole = chunks
end

--- Inline spans: code, bold, italic, strike, links, images, math.
---@param text string the markdown text of one line
---@param off integer byte offset of `text` in the buffer line
local function inline(line, text, off)
  local taken = {} -- byte ranges already handled (code spans win)
  local function free(a, b)
    for _, r in ipairs(taken) do
      if a <= r[2] and b >= r[1] then
        return false
      end
    end
    return true
  end
  local function take(a, b)
    taken[#taken + 1] = { a, b }
  end

  -- `code`
  local i = 1
  while true do
    local a, b, ticks = text:find("(`+)[^`]", i)
    if not a then
      break
    end
    local close = text:find(ticks, b, true)
    if not close then
      break
    end
    local z = close + #ticks - 1
    conceal(line, off + a - 1, off + a - 1 + #ticks)
    mark(line, off + a - 1 + #ticks, off + close - 1, { hl_group = "UraynusMdCode" })
    conceal(line, off + close - 1, off + z)
    take(a, z)
    i = z + 1
  end

  -- $math$ and $$math$$ (kept visible, just coloured)
  for a, z in text:gmatch("()%$%$?[^%$]+%$%$?()") do
    if free(a, z - 1) then
      mark(line, off + a - 1, off + z - 1, { hl_group = "UraynusMdMath" })
      take(a, z - 1)
    end
  end

  -- ![alt](src) and [text](url)
  i = 1
  while true do
    local a, b, bang, label, url = text:find("(!?)%[([^%]]*)%]%(([^%)]*)%)", i)
    if not a then
      break
    end
    if free(a, b) then
      local ls = a + #bang + 1 -- first byte of label
      if bang == "!" then
        conceal(line, off + a - 1, off + ls - 1)
        insert(line, off + a - 1, { { PICTURE, "UraynusMdLink" } })
      else
        conceal(line, off + a - 1, off + ls - 1)
      end
      if #label > 0 then
        mark(line, off + ls - 1, off + ls - 1 + #label, { hl_group = "UraynusMdLink" })
      elseif bang == "!" then
        insert(line, off + a - 1, { { vim.fn.fnamemodify(url, ":t"), "UraynusMdLink" } })
      end
      conceal(line, off + ls - 1 + #label, off + b)
      take(a, b)
    end
    i = b + 1
  end

  -- **bold**, __bold__, ~~strike~~, *italic*, _italic_
  local spans = {
    { "%*%*", 2, "UraynusMdBold" },
    { "__", 2, "UraynusMdBold" },
    { "~~", 2, "UraynusMdStrike" },
    { "%*", 1, "UraynusMdItalic" },
    { "_", 1, "UraynusMdItalic" },
  }
  for _, sp in ipairs(spans) do
    local pat, n, hl = sp[1], sp[2], sp[3]
    i = 1
    while true do
      local a = text:find(pat .. "[^%s]", i)
      if not a then
        break
      end
      local close = text:find("[^%s]" .. pat, a + n)
      if not close then
        break
      end
      close = close + 1
      local z = close + n - 1
      -- `_` inside words (snake_case) is not emphasis
      local word_inside = n == 1
        and pat == "_"
        and ((a > 1 and text:sub(a - 1, a - 1):match("%w")) or text:sub(z + 1, z + 1):match("%w"))
      if free(a, z) and not word_inside then
        conceal(line, off + a - 1, off + a - 1 + n)
        mark(line, off + a - 1 + n, off + close - 1, { hl_group = hl })
        conceal(line, off + close - 1, off + z)
        take(a, z)
        i = z + 1
      else
        i = a + 1
      end
    end
  end
end

-- ───────────── HTML and full-line rendering (notebooks from the web love HTML) ─────────────

local entities = {
  nbsp = " ", amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", mdash = "—", ndash = "–",
  hellip = "…", copy = "©", reg = "®", trade = "™", rarr = "→", larr = "←", uarr = "↑",
  darr = "↓", harr = "↔", times = "×", divide = "÷", deg = "°", plusmn = "±", middot = "·",
  bull = "•", laquo = "«", raquo = "»", le = "≤", ge = "≥", ne = "≠", infin = "∞", check = "✓",
}

local function decode(s)
  s = s:gsub("&#[xX](%x+);", function(h)
    return vim.fn.nr2char(tonumber(h, 16))
  end)
  s = s:gsub("&#(%d+);", function(d)
    return vim.fn.nr2char(tonumber(d))
  end)
  return (s:gsub("&(%a+);", function(n)
    return entities[n] or ("&" .. n .. ";")
  end))
end

local tag_hl = {
  b = "UraynusMdBold", strong = "UraynusMdBold",
  i = "UraynusMdItalic", em = "UraynusMdItalic", cite = "UraynusMdItalic",
  u = "UraynusMdUnderline", ins = "UraynusMdUnderline",
  s = "UraynusMdStrike", del = "UraynusMdStrike", strike = "UraynusMdStrike",
  code = "UraynusMdCode", tt = "UraynusMdCode", kbd = "UraynusMdCode", samp = "UraynusMdCode", pre = "UraynusMdCode",
  a = "UraynusMdLink",
  h1 = "UraynusMdH1", h2 = "UraynusMdH2", h3 = "UraynusMdH3", h4 = "UraynusMdH4", h5 = "UraynusMdH5", h6 = "UraynusMdH6",
}

local function attr(attrs, name)
  return attrs:match(name .. '%s*=%s*"([^"]*)"') or attrs:match(name .. "%s*=%s*'([^']*)'")
end

local function has_html(text)
  return text:find("<%/?%a[%w]*[^<>]*>") or text:find("<!%-%-") or text:find("&#?%w+;")
end

--- Markdown inline syntax → chunks. `base` is the list of highlight groups around it.
local function md_chunks(text, base, out)
  local function emit(str, extra)
    if str ~= "" then
      local hl = vim.list_extend({}, base)
      if extra then
        table.insert(hl, extra)
      end
      table.insert(out, { decode(str), #hl > 0 and hl or "UraynusMarkdown" })
    end
  end
  local i, plain = 1, {}
  local function flush()
    emit(table.concat(plain))
    plain = {}
  end
  while i <= #text do
    local c2 = text:sub(i, i + 1)
    local c = text:sub(i, i)
    local a, b, inner, url
    if c == "`" then
      a, b, inner = text:find("^`+([^`]+)`+", i)
      if a then
        flush()
        emit(inner, "UraynusMdCode")
      end
    elseif c2 == "![" then
      a, b, inner, url = text:find("^!%[([^%]]*)%]%(([^%)]*)%)", i)
      if a then
        flush()
        emit(PICTURE .. (inner ~= "" and inner or vim.fn.fnamemodify(url, ":t")), "UraynusMdLink")
      end
    elseif c == "[" then
      a, b, inner = text:find("^%[([^%]]*)%]%([^%)]*%)", i)
      if a then
        flush()
        md_chunks(inner, vim.list_extend(vim.list_extend({}, base), { "UraynusMdLink" }), out)
      end
    elseif c2 == "**" or c2 == "__" or c2 == "~~" then
      a, b, inner = text:find("^" .. vim.pesc(c2) .. "(%S.-)" .. vim.pesc(c2), i)
      if a then
        flush()
        local hl = c2 == "~~" and "UraynusMdStrike" or "UraynusMdBold"
        md_chunks(inner, vim.list_extend(vim.list_extend({}, base), { hl }), out)
      end
    elseif (c == "*" or c == "_") and not (c == "_" and i > 1 and text:sub(i - 1, i - 1):match("%w")) then
      a, b, inner = text:find("^" .. vim.pesc(c) .. "(%S[^" .. c .. "]-)" .. vim.pesc(c), i)
      if a and c == "_" and text:sub(b + 1, b + 1):match("%w") then
        a = nil -- snake_case
      end
      if a then
        flush()
        md_chunks(inner, vim.list_extend(vim.list_extend({}, base), { "UraynusMdItalic" }), out)
      end
    end
    if a then
      i = b + 1
    else
      table.insert(plain, c)
      i = i + 1
    end
  end
  flush()
  return out
end

--- One line of markdown with inline HTML → virtual text chunks.
---@return table chunks, integer? heading level of a <hN> that opens the line
function M.render_line(text)
  local out, stack = {}, {}
  local function base()
    local hl = {}
    for _, t in ipairs(stack) do
      table.insert(hl, t.hl)
    end
    return hl
  end
  local level = tonumber(text:match("^%s*<[hH]([1-6])[%s>]"))
  local i = 1
  while i <= #text do
    local a, b = text:find("<!%-%-.-%-%->", i)
    local ta, tb, close, name, attrs = text:find("<(/?)(%a[%w]*)([^<>]*)>", i)
    if a and (not ta or a < ta) then
      md_chunks(text:sub(i, a - 1), base(), out)
      i = b + 1
    elseif ta then
      md_chunks(text:sub(i, ta - 1), base(), out)
      name = name:lower()
      if close == "/" then
        for k = #stack, 1, -1 do
          if stack[k].tag == name then
            for _ = k, #stack do
              table.remove(stack)
            end
            break
          end
        end
      elseif name == "br" or name == "p" or name == "div" then
        -- line breaks inside one buffer line: keep words apart
        if #out > 0 then
          table.insert(out, { " ", "UraynusMarkdown" })
        end
      elseif name == "img" then
        local alt = attr(attrs, "alt")
        local src = attr(attrs, "src") or ""
        local label = (alt and alt ~= "") and alt or vim.fn.fnamemodify(src, ":t")
        table.insert(out, { PICTURE .. label, vim.list_extend(base(), { "UraynusMdLink" }) })
      elseif name == "hr" then
        table.insert(out, { string.rep("─", 40), "UraynusRule" })
      elseif name == "li" then
        table.insert(out, { "• ", "UraynusMdBullet" })
      elseif tag_hl[name] and not attrs:find("/%s*$") then
        table.insert(stack, { tag = name, hl = tag_hl[name] })
      end
      i = tb + 1
    else
      md_chunks(text:sub(i), base(), out)
      break
    end
  end
  -- drop leading blanks left by opening tags
  while out[1] and out[1][1]:match("^%s*$") do
    table.remove(out, 1)
  end
  return out, level
end

local function chunks_width(chunks)
  local w = 0
  for _, c in ipairs(chunks) do
    w = w + vim.fn.strdisplaywidth(c[1])
  end
  return w
end

-- ───────────── tables ─────────────

local function is_table_row(text)
  return text:match("^%s*|") ~= nil
end

local function split_row(text)
  local t = text:gsub("^%s*|", ""):gsub("|%s*$", "")
  local cells = {}
  for cell in (t .. "|"):gmatch("(.-)|") do
    table.insert(cells, vim.trim(cell))
  end
  return cells
end

local function is_separator(cells)
  if #cells == 0 then
    return false
  end
  for _, c in ipairs(cells) do
    if not c:match("^:?%-+:?$") then
      return false
    end
  end
  return true
end

--- Draw a block of table lines (GFM pipe table) with borders.
---@param block uraynus.MarkdownLine[]
local function table_block(block)
  local parsed, widths, align = {}, {}, {}
  for k, l in ipairs(block) do
    local cells = split_row(l.text)
    local sep = k == 2 and is_separator(cells)
    local p = { sep = sep, cells = {} }
    for j, c in ipairs(cells) do
      if sep then
        align[j] = (c:match("^:.*:$") and "center") or (c:match(":$") and "right") or "left"
      else
        local chunks = M.render_line(c)
        p.cells[j] = chunks
        widths[j] = math.max(widths[j] or 0, chunks_width(chunks))
      end
      widths[j] = widths[j] or 0
    end
    parsed[k] = p
  end
  local ncol = #widths
  local function rule(l, m, r)
    local parts = {}
    for j = 1, ncol do
      parts[j] = string.rep("─", widths[j] + 2)
    end
    return { { l .. table.concat(parts, m) .. r, "UraynusMdTable" } }
  end
  local empty = { { (rule("│", "│", "│")[1][1]:gsub("─", " ")), "UraynusMdTable" } }
  for k, l in ipairs(block) do
    local p = parsed[k]
    local chunks
    if p.sep then
      chunks = rule("├", "┼", "┤")
    else
      chunks = { { "│", "UraynusMdTable" } }
      for j = 1, ncol do
        local cell = p.cells[j] or {}
        local pad = widths[j] - chunks_width(cell)
        local left = (align[j] == "right" and pad) or (align[j] == "center" and math.floor(pad / 2)) or 0
        table.insert(chunks, { string.rep(" ", left + 1), "UraynusMarkdown" })
        vim.list_extend(chunks, cell)
        table.insert(chunks, { string.rep(" ", pad - left + 1), "UraynusMarkdown" })
        table.insert(chunks, { "│", "UraynusMdTable" })
      end
    end
    replace(l, chunks)
    l.empty = empty
  end
  block[1].above = rule("┌", "┬", "┐")
  block[#block].below = rule("└", "┴", "┘")
end

--- A terminal can't use a bigger font: an H1 gets a rule as long as its text.
---@param chunks table the rendered heading, to measure it
local function heading_rule(line, level, chunks)
  if level == 1 then
    line.below = { { string.rep("━", math.max(1, chunks_width(chunks))), "UraynusMdH1Rule" } }
  end
end

--- One line outside of code fences and tables.
local function plain_line(line)
  local s, text = line.s, line.text
  local e = s + #text
  local hashes, title = text:match("^(#+)%s+(.*)$")
  local level = hashes and #hashes <= 6 and #hashes
  if has_html(text) then
    local chunks, html_level = M.render_line(level and title or text)
    level = level or html_level
    if level then
      for _, c in ipairs(chunks) do
        local hl = c[2]
        if hl == "UraynusMarkdown" then
          c[2] = "UraynusMdH" .. level
        else
          c[2] = vim.list_extend({ "UraynusMdH" .. level }, type(hl) == "table" and hl or { hl })
        end
      end
      heading_rule(line, level, chunks)
      mark(line, s, e, { hl_group = "UraynusMdH" .. level, priority = 205 })
    end
    replace(line, chunks)
    return
  end
  if level then
    mark(line, s, e, { hl_group = "UraynusMdH" .. level, priority = 205 })
    heading_rule(line, level, (M.render_line(title)))
    local skip = #text - #title
    conceal(line, s, s + skip)
    inline(line, title, s + skip)
    return
  end
  if text:match("^%s*[-*_]%s*[-*_]%s*[-*_][-*_%s]*$") then
    replace(line, { { string.rep("─", 60), "UraynusRule" } })
    return
  end
  local quote = text:match("^(%s*>+%s?)") or ""
  if quote ~= "" then
    mark(line, s, e, { hl_group = "UraynusMdQuote", priority = 205 })
    conceal(line, s, s + #quote, "▎")
  end
  local body = text:sub(#quote + 1)
  local at = s + #quote
  local indent, bullet = body:match("^(%s*)([-*+])%s")
  local number
  if bullet then
    at = at + #indent
    conceal(line, at, at + 1, #indent >= 2 and "◦" or "•")
    mark(line, at, at + 1, { hl_group = "UraynusMdBullet" })
    local box = body:match("^%s*[-*+]%s(%[[ xX]%])")
    if box then
      conceal(line, at + 2, at + 5, box == "[ ]" and "☐" or "☑")
    end
  else
    indent, number = body:match("^(%s*)(%d+[.)])%s")
    if number then
      mark(line, at + #indent, at + #indent + #number, { hl_group = "UraynusMdBullet" })
    end
  end
  inline(line, text, s)
end

--- Work out how each line of a text cell looks. Kept with the cell until its text changes.
---@param text string the cell's buffer lines
---@param comment string comment leader of the notebook's language
---@param raw boolean a raw cell: no markdown in it
---@return uraynus.MarkdownLine[]
function M.parse(text, comment, raw)
  local config = require("uraynus.config")
  local lines = {}
  for i, l in ipairs(vim.split(text, "\n", { plain = true })) do
    local s = 0
    if l:sub(1, #comment) == comment then
      s = #comment + (l:sub(#comment + 1, #comment + 1) == " " and 1 or 0)
    end
    lines[i] = { s = s, text = l:sub(s + 1), marks = {}, inline = {} }
    mark(lines[i], s, #l, { hl_group = raw and "UraynusRaw" or "UraynusMarkdown", priority = 200 })
  end

  local fence
  local k = raw and #lines + 1 or 1
  while k <= #lines do
    local line = lines[k]
    local s, e = line.s, line.s + #line.text
    local ticks = line.text:match("^%s*(```+)") or line.text:match("^%s*(~~~+)")
    if fence or ticks then
      mark(line, s, e, { hl_group = "UraynusMdCode", hl_eol = true, priority = 205 })
      if not fence then
        fence = ticks
        replace(line, { { line.text:match("^%s*[`~]+%s*(%S*)"), "UraynusMdFence" } })
      elseif ticks and ticks:sub(1, 1) == fence:sub(1, 1) and #ticks >= #fence then
        fence = nil
        conceal(line, s, e)
      end
    elseif is_table_row(line.text) and lines[k + 1] and is_separator(split_row(lines[k + 1].text)) then
      local block = { line }
      while lines[k + 1] and is_table_row(lines[k + 1].text) do
        k = k + 1
        block[#block + 1] = lines[k]
      end
      table_block(block)
    else
      plain_line(line)
    end
    k = k + 1
  end

  if not config.conceal_markdown then
    for _, line in ipairs(lines) do
      line.inline, line.whole, line.above, line.below = {}, nil, nil, nil
      line.marks = vim.tbl_filter(function(m)
        return not m[2].conceal
      end, line.marks)
    end
  end
  return lines
end

--- Does a line shown in place of another one take more than a row? Then it has to be part
--- of the line, for Neovim to wrap it.
---@param width? integer of the text area, when lines wrap
local function is_long(line, width)
  return width and chunks_width(line.whole) > width
end

--- Draw one line while Neovim draws it.
---@param line uraynus.MarkdownLine
---@param show "all"|"source"|"typing" source: the cursor is here, only the comment sign is
---  hidden; typing: nothing is hidden
---@param width? integer of the text area, when lines wrap
function M.draw(buf, ns, row, line, show, width)
  local function put(col, opts)
    opts.ephemeral = true
    opts.strict = false
    api.nvim_buf_set_extmark(buf, ns, row, col, opts)
  end
  if show ~= "typing" and line.s > 0 and require("uraynus.config").conceal_markdown then
    put(0, { end_col = line.s, conceal = "", priority = 210 })
  end
  for _, m in ipairs(line.marks) do
    if show == "all" or not m[2].conceal then
      put(m[1], m[2])
    end
  end
  if show == "all" and line.whole and not is_long(line, width) then
    if width and line.empty then
      put(0, { virt_text = line.empty, virt_text_win_col = 0, virt_text_repeat_linebreak = true, priority = 300 })
    end
    put(0, { virt_text = line.whole, virt_text_win_col = 0, hl_mode = "combine", priority = 301 })
  end
end

--- Place what takes room of its own: rules, table borders, text shown in between.
---@param lines uraynus.MarkdownLine[]
---@param first integer row of the first line
---@param cursor_row integer that line shows its source
---@param width? integer of the text area, when lines wrap
---@param place fun(row: integer, col: integer, opts: table) set an extmark
function M.place(lines, first, cursor_row, width, place)
  for i, line in ipairs(lines) do
    local row = first + i - 1
    if line.above then
      place(row, 0, { virt_lines = { line.above }, virt_lines_above = true })
    end
    if line.below then
      place(row, 0, { virt_lines = { line.below }, right_gravity = false })
    end
    if row ~= cursor_row then
      for _, part in ipairs(line.inline) do
        place(row, part[1], { virt_text = part[2], virt_text_pos = "inline", strict = false })
      end
      if line.whole and is_long(line, width) then
        place(row, line.s, { virt_text = line.whole, virt_text_pos = "inline", strict = false })
      end
    end
  end
end

return M
