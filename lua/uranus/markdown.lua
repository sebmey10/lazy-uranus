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

--- Decorate the markdown lines of one cell.
---@param buf integer
---@param ns integer
---@param rows {row: integer, s: integer, text: string}[] lines of the cell: buffer row, byte col where the markdown starts, the markdown text
---@param conceal_on boolean
function M.decorate(buf, ns, rows, conceal_on)
  local fence = nil
  for _, l in ipairs(rows) do
    local row, s, text = l.row, l.s, l.text
    local e = s + #text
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
        if lang and #lang > 0 then
          mark(buf, ns, row, s, s, { virt_text = { { lang, "UranusMdFence" } }, virt_text_pos = "inline" })
        end
      end
    else
      local hashes = text:match("^(#+)%s")
      if hashes and #hashes <= 6 then
        local hl = "UranusMdH" .. #hashes
        mark(buf, ns, row, s, e, { hl_group = hl, priority = 205 })
        if conceal_on then
          conceal(buf, ns, row, s, s + #hashes + 1)
          mark(buf, ns, row, s, s, {
            virt_text = { { ({ "󰉫 ", "󰉬 ", "󰉭 ", "󰉮 ", "󰉯 ", "󰉰 " })[#hashes], hl } },
            virt_text_pos = "inline",
          })
          inline(buf, ns, row, text:sub(#hashes + 2), s + #hashes + 1)
        end
      elseif text:match("^%s*[-*_]%s*[-*_]%s*[-*_][-*_%s]*$") then
        if conceal_on then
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
  end
end

return M
