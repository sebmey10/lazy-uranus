-- Rendered look for markdown cells, done with extmarks on the commented
-- lines of the percent buffer: markers are concealed (they come back on the
-- cursor line, like Jupyter's edit mode) and spans get highlight groups.
local M = {}

local api = vim.api

---@param buf integer
---@param ns integer
---@param row integer 0-based
---@param s integer byte col where the markdown text starts
---@param e integer byte col where it ends (exclusive)
---@param opts table extmark options
local function mark(buf, ns, row, s, e, opts)
  opts.end_col = e
  opts.priority = opts.priority or 210
  pcall(api.nvim_buf_set_extmark, buf, ns, row, s, opts)
end

local function conceal(buf, ns, row, s, e, char)
  mark(buf, ns, row, s, e, { conceal = char or "" })
end

--- Inline spans: code, bold, italic, strike, links, images, math.
---@param text string the markdown text of one line
---@param off integer byte offset of `text` in the buffer line
local function inline(buf, ns, row, text, off)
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
    conceal(buf, ns, row, off + a - 1, off + a - 1 + #ticks)
    mark(buf, ns, row, off + a - 1 + #ticks, off + close - 1, { hl_group = "UranusMdCode" })
    conceal(buf, ns, row, off + close - 1, off + z)
    take(a, z)
    i = z + 1
  end

  -- $math$ and $$math$$ (kept visible, just coloured)
  for a, z in text:gmatch("()%$%$?[^%$]+%$%$?()") do
    if free(a, z - 1) then
      mark(buf, ns, row, off + a - 1, off + z - 1, { hl_group = "UranusMdMath" })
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
        conceal(buf, ns, row, off + a - 1, off + ls - 1)
        mark(buf, ns, row, off + a - 1, off + a - 1, {
          virt_text = { { "󰋩 ", "UranusMdLink" } },
          virt_text_pos = "inline",
        })
      else
        conceal(buf, ns, row, off + a - 1, off + ls - 1)
      end
      if #label > 0 then
        mark(buf, ns, row, off + ls - 1, off + ls - 1 + #label, { hl_group = "UranusMdLink" })
      elseif bang == "!" then
        mark(buf, ns, row, off + a - 1, off + a - 1, {
          virt_text = { { vim.fn.fnamemodify(url, ":t"), "UranusMdLink" } },
          virt_text_pos = "inline",
        })
      end
      conceal(buf, ns, row, off + ls - 1 + #label, off + b)
      take(a, b)
    end
    i = b + 1
  end

  -- **bold**, __bold__, ~~strike~~, *italic*, _italic_
  local spans = {
    { "%*%*", 2, "UranusMdBold" },
    { "__", 2, "UranusMdBold" },
    { "~~", 2, "UranusMdStrike" },
    { "%*", 1, "UranusMdItalic" },
    { "_", 1, "UranusMdItalic" },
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
        conceal(buf, ns, row, off + a - 1, off + a - 1 + n)
        mark(buf, ns, row, off + a - 1 + n, off + close - 1, { hl_group = hl })
        conceal(buf, ns, row, off + close - 1, off + z)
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
  b = "UranusMdBold", strong = "UranusMdBold",
  i = "UranusMdItalic", em = "UranusMdItalic", cite = "UranusMdItalic",
  u = "UranusMdUnderline", ins = "UranusMdUnderline",
  s = "UranusMdStrike", del = "UranusMdStrike", strike = "UranusMdStrike",
  code = "UranusMdCode", tt = "UranusMdCode", kbd = "UranusMdCode", samp = "UranusMdCode", pre = "UranusMdCode",
  a = "UranusMdLink",
  h1 = "UranusMdH1", h2 = "UranusMdH2", h3 = "UranusMdH3", h4 = "UranusMdH4", h5 = "UranusMdH5", h6 = "UranusMdH6",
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
      table.insert(out, { decode(str), #hl > 0 and hl or "UranusMarkdown" })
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
        emit(inner, "UranusMdCode")
      end
    elseif c2 == "![" then
      a, b, inner, url = text:find("^!%[([^%]]*)%]%(([^%)]*)%)", i)
      if a then
        flush()
        emit("󰋩 " .. (inner ~= "" and inner or vim.fn.fnamemodify(url, ":t")), "UranusMdLink")
      end
    elseif c == "[" then
      a, b, inner = text:find("^%[([^%]]*)%]%([^%)]*%)", i)
      if a then
        flush()
        md_chunks(inner, vim.list_extend(vim.list_extend({}, base), { "UranusMdLink" }), out)
      end
    elseif c2 == "**" or c2 == "__" or c2 == "~~" then
      a, b, inner = text:find("^" .. vim.pesc(c2) .. "(%S.-)" .. vim.pesc(c2), i)
      if a then
        flush()
        local hl = c2 == "~~" and "UranusMdStrike" or "UranusMdBold"
        md_chunks(inner, vim.list_extend(vim.list_extend({}, base), { hl }), out)
      end
    elseif (c == "*" or c == "_") and not (c == "_" and i > 1 and text:sub(i - 1, i - 1):match("%w")) then
      a, b, inner = text:find("^" .. vim.pesc(c) .. "(%S[^" .. c .. "]-)" .. vim.pesc(c), i)
      if a and c == "_" and text:sub(b + 1, b + 1):match("%w") then
        a = nil -- snake_case
      end
      if a then
        flush()
        md_chunks(inner, vim.list_extend(vim.list_extend({}, base), { "UranusMdItalic" }), out)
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
          table.insert(out, { " ", "UranusMarkdown" })
        end
      elseif name == "img" then
        local alt = attr(attrs, "alt")
        local src = attr(attrs, "src") or ""
        local label = (alt and alt ~= "") and alt or vim.fn.fnamemodify(src, ":t")
        table.insert(out, { "󰋩 " .. label, vim.list_extend(base(), { "UranusMdLink" }) })
      elseif name == "hr" then
        table.insert(out, { string.rep("─", 40), "UranusRule" })
      elseif name == "li" then
        table.insert(out, { "• ", "UranusMdBullet" })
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

--- Show `chunks` instead of the line's text from byte col `s` to `e`.
local function replace(buf, ns, row, s, e, chunks)
  conceal(buf, ns, row, s, e)
  if #chunks > 0 then
    mark(buf, ns, row, s, s, { virt_text = chunks, virt_text_pos = "inline", priority = 215 })
  end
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

--- Render a block of table lines (GFM pipe table) with box-drawing borders.
local function table_block(buf, ns, rows, cursor_row)
  local parsed, widths, align = {}, {}, {}
  for k, l in ipairs(rows) do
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
    return { { l .. table.concat(parts, m) .. r, "UranusMdTable" } }
  end
  for k, l in ipairs(rows) do
    local p = parsed[k]
    if l.row ~= cursor_row then
      local chunks
      if p.sep then
        chunks = rule("├", "┼", "┤")
      else
        chunks = { { "│", "UranusMdTable" } }
        for j = 1, ncol do
          local cell = p.cells[j] or {}
          local pad = widths[j] - chunks_width(cell)
          local left = (align[j] == "right" and pad) or (align[j] == "center" and math.floor(pad / 2)) or 0
          table.insert(chunks, { string.rep(" ", left + 1), "UranusMarkdown" })
          vim.list_extend(chunks, cell)
          table.insert(chunks, { string.rep(" ", pad - left + 1), "UranusMarkdown" })
          table.insert(chunks, { "│", "UranusMdTable" })
        end
      end
      replace(buf, ns, l.row, l.s, l.s + #l.text, chunks)
    end
  end
  mark(buf, ns, rows[1].row, 0, 0, { virt_lines = { rule("┌", "┬", "┐") }, virt_lines_above = true })
  mark(buf, ns, rows[#rows].row, 0, 0, { virt_lines = { rule("└", "┴", "┘") } })
end

--- Headings: a terminal can't use a bigger font, so they get a tinted band and a rule.
local function heading_style(buf, ns, row, level, width)
  if level <= 3 then
    mark(buf, ns, row, 0, 0, { line_hl_group = "UranusMdH" .. level .. "Bg", priority = 190 })
  end
  if level <= 2 and width then
    mark(buf, ns, row, 0, 0, {
      virt_lines = { { { string.rep(level == 1 and "━" or "─", width), "UranusMdH" .. level .. "Rule" } } },
    })
  end
end

--- Decorate the markdown lines of one cell.
---@param buf integer
---@param ns integer
---@param rows {row: integer, s: integer, text: string}[] lines of the cell: buffer row, byte col where the markdown starts, the markdown text
---@param conceal_on boolean
---@param opts? {cursor_row?: integer, width?: integer} the cursor's line shows its raw text
function M.decorate(buf, ns, rows, conceal_on, opts)
  opts = opts or {}
  local width = opts.width
  local fence = nil
  local k = 1
  while k <= #rows do
    local l = rows[k]
    local row, s, text = l.row, l.s, l.text
    local e = s + #text
    local raw = row == opts.cursor_row -- the line being edited: plain text, no virtual text
    local f = text:match("^%s*(```+)") or text:match("^%s*(~~~+)")
    if fence then
      mark(buf, ns, row, s, e, { hl_group = "UranusMdCode", hl_eol = true, priority = 205 })
      if f and f:sub(1, 1) == fence:sub(1, 1) and #f >= #fence then
        fence = nil
        if conceal_on then
          conceal(buf, ns, row, s, e)
        end
      end
    elseif f then
      fence = f
      mark(buf, ns, row, s, e, { hl_group = "UranusMdCode", hl_eol = true, priority = 205 })
      if conceal_on then
        local lang = text:match("^%s*[`~]+%s*(%S*)")
        conceal(buf, ns, row, s, e)
        if lang and #lang > 0 and not raw then
          mark(buf, ns, row, s, s, { virt_text = { { lang, "UranusMdFence" } }, virt_text_pos = "inline" })
        end
      end
    elseif conceal_on and is_table_row(text) and rows[k + 1] and is_separator(split_row(rows[k + 1].text)) then
      local block = { l }
      while rows[k + 1] and is_table_row(rows[k + 1].text) do
        k = k + 1
        table.insert(block, rows[k])
      end
      table_block(buf, ns, block, opts.cursor_row)
    elseif conceal_on and has_html(text) then
      local hashes, rest = text:match("^(#+)%s+(.*)$")
      local level
      if hashes and #hashes <= 6 then
        level = #hashes
      end
      local chunks, hlevel = M.render_line(rest or text)
      level = level or hlevel
      if level then
        for _, c in ipairs(chunks) do
          local hl = c[2]
          if hl == "UranusMarkdown" then
            c[2] = "UranusMdH" .. level
          else
            c[2] = vim.list_extend({ "UranusMdH" .. level }, type(hl) == "table" and hl or { hl })
          end
        end
        heading_style(buf, ns, row, level, width)
        mark(buf, ns, row, s, e, { hl_group = "UranusMdH" .. level, priority = 205 })
      end
      if not raw then
        replace(buf, ns, row, s, e, chunks)
      end
    else
      local hashes = text:match("^(#+)%s")
      if hashes and #hashes <= 6 then
        local hl = "UranusMdH" .. #hashes
        mark(buf, ns, row, s, e, { hl_group = hl, priority = 205 })
        heading_style(buf, ns, row, #hashes, width)
        if conceal_on and not raw then
          conceal(buf, ns, row, s, s + #hashes + 1)
          mark(buf, ns, row, s, s, {
            virt_text = { { ({ "󰉫 ", "󰉬 ", "󰉭 ", "󰉮 ", "󰉯 ", "󰉰 " })[#hashes], hl } },
            virt_text_pos = "inline",
          })
          inline(buf, ns, row, text:sub(#hashes + 2), s + #hashes + 1)
        end
      elseif text:match("^%s*[-*_]%s*[-*_]%s*[-*_][-*_%s]*$") then
        if conceal_on and not raw then
          conceal(buf, ns, row, s, e)
          mark(buf, ns, row, s, s, {
            virt_text = { { string.rep("─", 60), "UranusRule" } },
            virt_text_pos = "inline",
          })
        end
      else
        local body, boff = text, 0
        local q = text:match("^(%s*>+%s?)")
        if q then
          mark(buf, ns, row, s, e, { hl_group = "UranusMdQuote", priority = 205 })
          if conceal_on then
            conceal(buf, ns, row, s, s + #q, "▎")
          end
          body, boff = text:sub(#q + 1), #q
        end
        local ind, bullet = body:match("^(%s*)([-*+])%s")
        if bullet then
          local bs = s + boff + #ind
          if conceal_on then
            conceal(buf, ns, row, bs, bs + 1, (#ind >= 2) and "◦" or "•")
          end
          mark(buf, ns, row, bs, bs + 1, { hl_group = "UranusMdBullet" })
          local box = body:match("^%s*[-*+]%s(%[[ xX]%])")
          if box and conceal_on then
            local cs = bs + 2
            conceal(buf, ns, row, cs, cs + 3, box == "[ ]" and "☐" or "☑")
          end
        else
          local nind, num = body:match("^(%s*)(%d+[.)])%s")
          if num then
            local ns_ = s + boff + #nind
            mark(buf, ns, row, ns_, ns_ + #num, { hl_group = "UranusMdBullet" })
          end
        end
        if conceal_on then
          inline(buf, ns, row, text, s)
        end
      end
    end
    k = k + 1
  end
end

return M
