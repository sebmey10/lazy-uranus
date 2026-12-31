-- The inside of a line of markdown: emphasis, code, links, maths, HTML tags. A line becomes
-- segments, which are shown either as marks on the buffer's text (markdown.lua) or as chunks
-- of virtual text (tables).
local M = {}

---@class uraynus.Segment a part of a line, in order and without gaps
---@field from integer first byte, 1-based
---@field to integer last byte
---@field hl string[] highlight groups, outermost first
---@field show? string shown instead of the text; "" = hidden
---@field url? string
---@field newline? boolean a <br>: a new row starts after it

---@class uraynus.Inline
---@field segments uraynus.Segment[]
---@field pictures {source: string, alt: string, width?: integer}[]

local DEEPEST = 20 -- styles in each other; more is no text but an attempt to hang the editor

M.PICTURE = "▣ " -- in front of the name of a picture

-- stylua: ignore
local ENTITIES = {
  nbsp = " ", ensp = " ", emsp = "  ", thinsp = " ", amp = "&", lt = "<", gt = ">", quot = '"', apos = "'",
  mdash = "—", ndash = "–", hellip = "…", lsquo = "‘", rsquo = "’", ldquo = "“", rdquo = "”", laquo = "«",
  raquo = "»", copy = "©", reg = "®", trade = "™", deg = "°", middot = "·", bull = "•", sect = "§",
  larr = "←", rarr = "→", uarr = "↑", darr = "↓", harr = "↔", lArr = "⇐", rArr = "⇒", hArr = "⇔",
  times = "×", divide = "÷", plusmn = "±", minus = "−", le = "≤", ge = "≥", ne = "≠", asymp = "≈", equiv = "≡",
  infin = "∞", sum = "∑", prod = "∏", int = "∫", radic = "√", part = "∂", nabla = "∇", isin = "∈", notin = "∉",
  cap = "∩", cup = "∪", sub = "⊂", sup = "⊃", forall = "∀", exist = "∃", empty = "∅", sdot = "⋅", prime = "′",
  frac12 = "½", frac14 = "¼", frac34 = "¾", sup1 = "¹", sup2 = "²", sup3 = "³", check = "✓", hearts = "♥",
  alpha = "α", beta = "β", gamma = "γ", delta = "δ", epsilon = "ε", zeta = "ζ", eta = "η", theta = "θ",
  iota = "ι", kappa = "κ", lambda = "λ", mu = "μ", nu = "ν", xi = "ξ", pi = "π", rho = "ρ", sigma = "σ",
  tau = "τ", upsilon = "υ", phi = "φ", chi = "χ", psi = "ψ", omega = "ω", Gamma = "Γ", Delta = "Δ",
  Theta = "Θ", Lambda = "Λ", Pi = "Π", Sigma = "Σ", Phi = "Φ", Psi = "Ψ", Omega = "Ω",
}

local function entity(name)
  local code = tonumber(name:match("^#(%d+)$") or (name:gsub("^#[xX]", "0x")))
  if code and code >= 32 and code < 0x110000 then
    return vim.fn.nr2char(code)
  end
  return ENTITIES[name]
end

local STYLES = {
  b = "UraynusMdBold", strong = "UraynusMdBold", summary = "UraynusMdBold", th = "UraynusMdBold",
  i = "UraynusMdItalic", em = "UraynusMdItalic", cite = "UraynusMdItalic", dfn = "UraynusMdItalic",
  u = "UraynusMdUnderline", ins = "UraynusMdUnderline",
  s = "UraynusMdStrike", del = "UraynusMdStrike", strike = "UraynusMdStrike",
  code = "UraynusMdCode", tt = "UraynusMdCode", kbd = "UraynusMdCode", samp = "UraynusMdCode",
  h1 = "UraynusMdH1", h2 = "UraynusMdH2", h3 = "UraynusMdH3", h4 = "UraynusMdH4", h5 = "UraynusMdH5",
  h6 = "UraynusMdH6", a = "UraynusMdLink",
}

--- What a tag puts in the text.
local SHOWN = { li = "• ", hr = ("─"):rep(20), summary = "▾ ", td = "  ", th = "  " }

--- An attribute of an HTML tag.
function M.attribute(tag, name)
  local rest = tag:match("%s" .. name .. "%s*=%s*(.*)")
  return rest and (rest:match('^"([^"]*)"') or rest:match("^'([^']*)'") or rest:match("^[^%s>]+"))
end

--- Is a picture's alt text only the name of a file, or nothing?
function M.is_file_name(alt)
  return alt == "" or alt:find("^%S+%.%a%a%a%a?$") ~= nil or alt:lower() == "image"
end

--- The target of a link, without its title: `url "title"`, `<url>`.
local function target(s)
  return s:match("^%s*<([^>]*)>") or s:match("^%s*(%S*)")
end

---@param text string
---@param links? table<string, string> targets of `[name]: target` lines, by lower case name
---@param maths fun(source: string): string? maths as text, nil: not known (yet)
---@return uraynus.Inline
function M.parse(text, links, maths)
  links = links or {}
  local segments, pictures = {}, {}
  local open = {} ---@type {tag: string, hl?: string, url?: string}[] HTML tags

  local plain ---@type {[1]: integer, [2]: integer, [3]: string[], [4]?: table}? text before this
  local add

  local function flush()
    local p = plain
    plain = nil
    if p then
      add(unpack(p, 1, 4))
    end
  end

  function add(from, to, hl, more)
    if to < from then
      return
    end
    flush()
    local seg = { from = from, to = to, hl = hl }
    if #open > 0 then
      seg.hl = vim.list_extend({}, hl)
      for _, tag in ipairs(open) do
        seg.hl[#seg.hl + 1] = tag.hl
        seg.url = tag.url or seg.url
      end
    end
    segments[#segments + 1] = more and vim.tbl_extend("force", seg, more) or seg
  end
  local function hide(from, to)
    add(from, to, {}, { show = "" })
  end

  local unclosed = {} ---@type table<string, boolean> marks with no end from some place on
  --- Where emphasis that opened with `mark` before `from` ends, if it does.
  local function closing(mark, from, last)
    if unclosed[mark .. last] then
      return nil
    end
    local i = from
    while i <= last do
      local c = text:sub(i, i)
      if c == "\\" then
        i = i + 2
      elseif c == "`" then
        local ticks = text:match("^`+", i)
        local _, e = text:find("[^`]" .. ticks .. "%f[^`]", i + #ticks)
        i = (e or i + #ticks - 1) + 1
      elseif c == mark:sub(1, 1) then
        local run = #text:match("^%" .. c .. "+", i)
        local spaced = i == from or text:sub(i - 1, i - 1):find("%s")
        local in_word = c == "_" and text:sub(i + run, i + run):find("%w")
        if run >= #mark and (run ~= 2 or #mark ~= 1) and not spaced and not in_word then
          -- "***" ends the inner one first
          return i + (run > #mark and #mark == 2 and run - #mark or 0)
        end
        i = i + run
      else
        i = i + 1
      end
    end
    unclosed[mark .. last] = true
  end

  local function with(hl, group)
    local out = vim.list_extend({}, hl)
    out[#out + 1] = group
    return out
  end

  local parse

  --- Things that start with this character: where they end (nil: it is only a character).
  ---@type table<string, fun(i: integer, last: integer, hl: string[], more?: table): integer?>
  local starts = {}

  starts["\\"] = function(i, last, hl, more)
    local open_, close = text:sub(i, i + 2), nil
    if open_ == "\\\\(" then
      close = text:find("\\\\)", i + 3, true)
      local shown = close and maths(text:sub(i + 3, close - 1))
      if shown then
        add(i, close + 2, with(hl, "UraynusMdMath"), { show = shown })
        return close + 2
      end
    end
    if i == last then
      hide(i, i) -- a hard line break
      return i
    elseif text:find("^%p", i + 1) then
      hide(i, i)
      add(i + 1, i + 1, hl, more)
      return i + 1
    end
  end

  starts["`"] = function(i, last, hl, more)
    local ticks = text:match("^`+", i)
    local from = i + #ticks
    local at, e = text:find("[^`]" .. ticks .. "%f[^`]", from)
    if e and e <= last then
      hide(i, from - 1)
      -- one blank at both ends is only there to keep ticks apart
      local pad = at > from and text:sub(from, from) == " " and text:sub(at, at) == " " and 1 or 0
      hide(from, from + pad - 1)
      add(from + pad, at - pad, with(hl, "UraynusMdCode"), more)
      hide(at - pad + 1, e)
      return e
    end
    add(i, from - 1, hl, more)
    return from - 1
  end

  starts["$"] = function(i, last, hl)
    local double = text:sub(i, i + 1) == "$$"
    local from = i + (double and 2 or 1)
    local to = from
    repeat
      to = text:find("$", to + 1, true)
    until not to or text:sub(to - 1, to - 1) ~= "\\"
    if not to or to > last then
      return nil
    end
    local e = to
    if double then
      if text:sub(to + 1, to + 1) ~= "$" then
        return nil
      end
      e = to + 1
    elseif text:find("^%s", from) or text:sub(to - 1, to - 1):find("%s") or text:find("^%d", to + 1) then
      return nil -- money: "$5 and $6"
    end
    local shown = maths("$" .. text:sub(from, to - 1) .. "$")
    add(i, e, with(hl, "UraynusMdMath"), shown and { show = shown } or nil)
    return e
  end

  starts["!"] = function(i, last, hl)
    local alt, dest, e = text:match("^!(%b[])(%b())()", i)
    if not e then
      local name
      alt, name, e = text:match("^!(%b[])(%b[])()", i)
      dest = name and links[name:sub(2, -2):lower()]
      dest = dest and "(" .. dest .. ")"
    end
    if not dest or e - 1 > last then
      return nil
    end
    alt = alt:sub(2, -2)
    local source = target(dest:sub(2, -2))
    pictures[#pictures + 1] = { source = source, alt = alt }
    local name = M.is_file_name(alt) and vim.fs.basename(source):sub(1, 40) or alt
    add(i, e - 1, with(hl, "UraynusMdLink"), { show = M.PICTURE .. name, picture = true })
    return e - 1
  end

  starts["["] = function(i, last, hl, more)
    local note = text:match("^%[%^([^%]]+)%]", i)
    if note then
      add(i, i + #note + 2, with(hl, "UraynusMdLink"), { show = "[" .. note .. "]" })
      return i + #note + 2
    end
    local label, rest = text:match("^(%b[])()", i)
    if not label then
      return nil
    end
    local dest, e = text:match("^(%b())()", rest)
    local url = dest and target(dest:sub(2, -2))
    if not dest then
      local name, after = text:match("^(%b[])()", rest)
      name = name and name ~= "[]" and name or label
      url, e = links[name:sub(2, -2):lower()], after or rest
    end
    if not url or e - 1 > last then
      return nil
    end
    more = vim.tbl_extend("force", more or {}, { url = url })
    hide(i, i)
    local inner = label:sub(2, -2)
    local badge = inner:match("^!(%b[])%b()$")
    if badge then -- a button: its text will do
      local alt = badge:sub(2, -2)
      add(i + 1, i + #inner, with(hl, "UraynusMdLink"), { show = alt ~= "" and alt or url, url = url })
    else
      parse(i + 1, i + #inner, with(hl, "UraynusMdLink"), more)
    end
    hide(i + #label - 1, e - 1)
    return e - 1
  end

  starts["<"] = function(i, last, hl)
    local url = text:match("^<(%a[%w+.-]*:[^%s<>]+)>", i) or text:match("^<([^%s<>@]+@[^%s<>]+)>", i)
    if url then
      hide(i, i)
      add(i + 1, i + #url, with(hl, "UraynusMdLink"), { url = url })
      hide(i + #url + 1, i + #url + 1)
      return i + #url + 1
    end
    if text:sub(i, i + 3) == "<!--" then
      local _, e = text:find("-->", i + 4, true)
      hide(i, e or last)
      return e or last
    end
    local slash, name, e = text:match("^<(/?)(%a%w*)[^<>]*>()", i)
    if not name or e - 1 > last then
      return nil
    end
    local tag = text:sub(i, e - 1)
    name = name:lower()
    if name == "img" and slash == "" then
      local source = M.attribute(tag, "src")
      local alt = M.attribute(tag, "alt") or ""
      if source then
        local width = tonumber((M.attribute(tag, "width") or tag:match("width:%s*(%d+)px") or ""):match("^(%d+)p?x?$"))
        pictures[#pictures + 1] = { source = source, alt = alt, width = width }
        local label = M.is_file_name(alt) and vim.fs.basename(source):sub(1, 40) or alt
        add(i, e - 1, with(hl, "UraynusMdLink"), { show = M.PICTURE .. label, picture = true })
      else
        hide(i, e - 1)
      end
    elseif slash == "/" then
      flush()
      for k = #open, 1, -1 do
        if open[k].tag == name then
          for _ = k, #open do
            table.remove(open)
          end
          break
        end
      end
      hide(i, e - 1)
    else
      add(i, e - 1, with(hl, "UraynusMdBullet"), { show = SHOWN[name] or "", newline = name == "br" or nil })
      if STYLES[name] and not tag:find("/>$") and #open < DEEPEST then
        open[#open + 1] = { tag = name, hl = STYLES[name], url = name == "a" and M.attribute(tag, "href") or nil }
      end
    end
    return e - 1
  end

  starts["&"] = function(i, last, hl, more)
    local name = text:match("^&(#?%w+);", i)
    local shown = name and entity(name)
    if shown and i + #name + 1 <= last then
      add(i, i + #name + 1, hl, vim.tbl_extend("force", more or {}, { show = shown }))
      return i + #name + 1
    end
  end

  local function emphasis(i, last, hl, more)
    local c = text:sub(i, i)
    local run = #text:match("^%" .. c .. "+", i)
    local before = i > 1 and text:sub(i - 1, i - 1) or " "
    local opens = not text:find("^%s", i + run) and i + run <= last
    if opens and not (c == "_" and before:find("%w")) and (c ~= "~" or run == 2) and run <= 3 then
      local n = run == 1 and 1 or 2
      local mark = c:rep(n)
      local e = closing(mark, i + n + (run == 3 and 1 or 0), last)
      if e and e + n - 1 <= last then
        hide(i, i + n - 1)
        local group = c == "~" and "UraynusMdStrike" or n == 2 and "UraynusMdBold" or "UraynusMdItalic"
        parse(i + n, e - 1, with(hl, group), more)
        hide(e, e + n - 1)
        return e + n - 1
      end
    end
    add(i, i + run - 1, hl, more)
    return i + run - 1
  end
  starts["*"], starts["_"], starts["~"] = emphasis, emphasis, emphasis

  starts["h"] = function(i, last, hl, more)
    local url = text:match("^https?://[^%s<>\"'`|]+", i)
    if not url or i > 1 and text:sub(i - 1, i - 1):find("%w") then
      return nil
    end
    url = url:gsub("[.,;:!?*_]+$", "")
    if not url:find("(", 1, true) then
      url = url:gsub("%)+$", "")
    end
    local e = math.min(i + #url - 1, last)
    add(i, e, with(hl, "UraynusMdLink"), vim.tbl_extend("keep", more or {}, { url = url }))
    return e
  end

  function parse(from, last, hl, more)
    local i, begin = from, from
    while i <= last and #hl < DEEPEST do
      local start = starts[text:sub(i, i)]
      plain = start and begin < i and { begin, i - 1, hl, more } or nil
      local e = start and start(i, last, hl, more)
      if e then
        flush()
        i, begin = e + 1, e + 1
      else
        i = i + 1
      end
    end
    plain = nil
    add(begin, last, hl, more)
  end

  parse(1, #text, {})
  return { segments = segments, pictures = pictures }
end

--- The segments as rows of chunks of virtual text.
---@param line uraynus.Inline
---@param text string what was parsed
---@param base? string|string[] highlight below everything
---@return table[][]
function M.chunks(line, text, base)
  local rows = { {} }
  for _, seg in ipairs(line.segments) do
    local shown = seg.show or text:sub(seg.from, seg.to)
    if shown ~= "" then
      local hl = vim.list_extend(type(base) == "table" and { unpack(base) } or { base or "UraynusMarkdown" }, seg.hl)
      table.insert(rows[#rows], { shown, hl })
    end
    if seg.newline then
      rows[#rows + 1] = {}
    end
  end
  return rows
end

return M
