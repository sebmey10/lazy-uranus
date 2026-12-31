-- Highlight groups and small UI helpers.
local M = {}

local ansi = { "Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White" }
local fallback = {
  "#45475a", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#bac2de",
  "#585b70", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#a6adc8",
}

--- Mix two 0xRRGGBB colours: t = 0 gives a, t = 1 gives b.
function M.blend(a, b, t)
  local function ch(x, sh)
    return math.floor(x / 2 ^ sh) % 256
  end
  local r = {}
  for _, sh in ipairs({ 16, 8, 0 }) do
    r[#r + 1] = math.floor(ch(a, sh) * (1 - t) + ch(b, sh) * t + 0.5)
  end
  return ("#%02x%02x%02x"):format(r[1], r[2], r[3])
end

--- Contrast of two colours, 1 to 21 (WCAG: text wants 4.5).
local function contrast(a, b)
  local function luminance(x)
    local sum = 0
    for i, weight in ipairs({ 0.2126, 0.7152, 0.0722 }) do
      local v = math.floor(x / 256 ^ (3 - i)) % 256 / 255
      sum = sum + weight * (v <= 0.04045 and v / 12.92 or ((v + 0.055) / 1.055) ^ 2.4)
    end
    return sum
  end
  local la, lb = luminance(a), luminance(b)
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05)
end

--- The colour nearest to `from`, on the way to `to`, that can be read on `bg`: "#rrggbb".
local function readable(from, to, bg, ratio)
  for t = 0, 1, 0.02 do
    local mixed = M.blend(from, to, t)
    if contrast(tonumber(mixed:sub(2), 16), bg) >= ratio then
      return mixed
    end
  end
  return ("#%06x"):format(to)
end

local function get_hl(name)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  return ok and hl or {}
end

--- The plugin's colours, made from the colorscheme's own. Few on purpose: one accent for
--- the selected cell, one for what is running, red for failures, and two greys for what one
--- doesn't need to read. The greys have the same contrast in every colorscheme.
--- `default = true`: a colorscheme or the user can set any of them.
function M.setup_highlights()
  local function set(name, opts)
    opts.default = true
    vim.api.nvim_set_hl(0, name, opts)
  end
  local function first(...)
    for _, name in ipairs({ ... }) do
      if next(get_hl(name)) then
        return name
      end
    end
  end

  local normal = get_hl("Normal")
  local dark = vim.o.background == "dark"
  -- transparent themes have no Normal background: assume the terminal's is near black/white
  local bg = normal.bg or (dark and 0x101010 or 0xf8f8f8)
  local fg = normal.fg or (dark and 0xe0e0e0 or 0x202020)
  M.page = { bg = ("#%06x"):format(bg), fg = ("#%06x"):format(fg) }

  --- A colour of the colorscheme, made lighter or darker until it can be read.
  local function colour(ratio, cterm, ...)
    local hl = get_hl(first(...) or "Normal")
    return { fg = readable(hl.fg or fg, dark and 0xffffff or 0, bg, ratio), ctermfg = hl.ctermfg or cterm }
  end
  --- Between background and text, but with a share of the text's own contrast at most: some
  --- colorschemes have pale text. The numbers are for 'notermguicolors', from the 24 greys
  --- of a 256 colour terminal.
  local text = contrast(fg, bg)
  local function grey(ratio, share, on_dark, on_light)
    return { fg = readable(bg, fg, bg, math.min(ratio, share * text)), ctermfg = dark and on_dark or on_light }
  end
  local function bold(hl)
    return vim.tbl_extend("force", hl, { bold = true })
  end
  local accent = colour(3, 4, "Function", "Title") -- lines and headings, not small text
  local running = colour(4.5, 3, "DiagnosticWarn", "WarningMsg")
  local failed = colour(4.5, 1, "DiagnosticError", "ErrorMsg")
  local run = colour(4.5, 2, "DiagnosticOk", "String")

  -- labels and buttons: there, but quieter than code and results
  set("UraynusQuiet", grey(5.8, 0.9, 248, 240))
  set("UraynusFaint", grey(4.5, 0.78, 245, 242))

  -- boxes
  set("UraynusCellBorder", grey(1.9, 1, 239, 250))
  set("UraynusCellBorderActive", accent)
  set("UraynusStrip", {})
  set("UraynusStripRun", run)
  set("UraynusPromptRunning", running)
  set("UraynusPromptError", failed)
  set("UraynusErrorTitle", bold(failed))
  for name, link in pairs({
    UraynusStripStop = "UraynusPromptRunning",
    UraynusCellAction = "UraynusQuiet",
    UraynusPlaceholder = "UraynusFaint",
    UraynusStale = "UraynusQuiet",
    UraynusPromptQueued = "UraynusQuiet",
    UraynusPromptDone = "UraynusStripRun",
    -- toolbar
    UraynusToolbar = "WinBar",
    UraynusButton = "UraynusQuiet",
    UraynusButtonRun = "UraynusStripRun",
    UraynusButtonStop = "UraynusPromptRunning",
    -- output (the engine names these)
    UraynusOutput = "Normal",
    UraynusStderr = "UraynusQuiet",
    UraynusWarning = "UraynusPromptRunning",
    UraynusError = "UraynusPromptError",
    UraynusDim = "UraynusFaint",
    UraynusImage = "Special",
  }) do
    set(name, { link = link })
  end
  for i, name in ipairs(ansi) do
    set("UraynusAnsi" .. name, { fg = vim.g["terminal_color_" .. (i - 1)] or fallback[i], ctermfg = i - 1 })
    set("UraynusAnsiBright" .. name, { fg = vim.g["terminal_color_" .. (i + 7)] or fallback[i + 8], ctermfg = i + 7 })
  end

  -- variables panel and table viewer
  local rule = M.blend(bg, fg, 0.28)
  set("UraynusTableHead", { fg = M.blend(bg, fg, 0.62), sp = rule, underline = true })
  set("UraynusTableHeadCurrent", { fg = fg, sp = rule, underline = true, bold = true })
  set("UraynusTableHeadName", { fg = fg, bold = true })
  set("UraynusTableRow", { bg = M.blend(bg, fg, 0.06) })
  set("UraynusTableCell", { bg = M.blend(bg, fg, 0.18) })
  set("UraynusVariable", { link = first("@variable", "Identifier", "Normal") })

  -- Text cells. nocombine: they are comments underneath, whose italic must not show.
  -- Heading levels differ by weight and colour, as a terminal has one font size.
  set("UraynusMarkdown", { fg = normal.fg, ctermfg = normal.ctermfg, nocombine = true })
  set("UraynusRaw", { link = "UraynusQuiet" })
  set("UraynusMdH1", bold(accent))
  set("UraynusMdH1Rule", accent)
  set("UraynusMdH2", { fg = fg, ctermfg = normal.ctermfg, bold = true })
  for i = 3, 6 do
    local quiet = bold(grey(5.8, 0.9, 248, 240))
    quiet.italic = i > 3
    set("UraynusMdH" .. i, quiet)
  end
  set("UraynusMdBold", { bold = true })
  set("UraynusMdItalic", { italic = true })
  set("UraynusMdStrike", { strikethrough = true })
  set("UraynusMdUnderline", { underline = true })
  set("UraynusMdTable", { link = "UraynusCellBorder" })
  set("UraynusMdTableHead", { link = "UraynusMdBold" })
  set("UraynusMdBlock", { bg = M.blend(bg, fg, 0.06) })
  set("UraynusMdQuote", { fg = M.blend(bg, fg, 0.75) })
  set("UraynusMdQuoteBar", { link = "UraynusCellBorder" })
  set("UraynusMdBullet", { link = "UraynusQuiet" })
  set("UraynusMdCode", { link = first("@markup.raw.markdown_inline", "@markup.raw", "String") })
  set("UraynusMdLink", { link = first("@markup.link.label.markdown_inline", "@markup.link", "Underlined") })
  -- close to the text: its signs set it apart
  set("UraynusMdMath", { fg = M.blend(fg, get_hl(first("Function", "Title") or "Normal").fg or fg, 0.4), nocombine = true })
  M.defined = {}
end

M.defined = {}

--- A colour in a group name: "ff8700", "none", or the text colour of `Uraynus<name>`.
local function named_colour(name)
  if name == "none" then
    return nil
  end
  return name:match("^%x%x%x%x%x%x$") and "#" .. name or get_hl("Uraynus" .. name).fg
end

--- The nearest of the 256 colours of a terminal without true colour ('notermguicolors').
---@param colour? string|integer "#rrggbb" or 0xRRGGBB
---@return integer?
local function nearest(colour)
  local rgb = type(colour) == "string" and tonumber(colour:sub(2), 16) or colour
  if not rgb then
    return nil
  end
  local c = { math.floor(rgb / 65536), math.floor(rgb / 256) % 256, rgb % 256 }
  local function off(r, g, b)
    return (c[1] - r) ^ 2 + (c[2] - g) ^ 2 + (c[3] - b) ^ 2
  end
  -- a cube of 6×6×6 colours, and 24 greys
  local level = vim.tbl_map(function(v)
    return v < 48 and 0 or v < 115 and 1 or math.floor((v - 35) / 40)
  end, c)
  local value = vim.tbl_map(function(l)
    return l == 0 and 0 or 55 + 40 * l
  end, level)
  local grey = math.max(0, math.min(23, math.floor(((c[1] + c[2] + c[3]) / 3 - 3) / 10)))
  local g = 8 + 10 * grey
  if off(g, g, g) < off(unpack(value)) then
    return 232 + grey
  end
  return 16 + 36 * level[1] + 6 * level[2] + level[3]
end

local function define(name, spec)
  spec.ctermfg, spec.ctermbg = nearest(spec.fg), nearest(spec.bg)
  vim.api.nvim_set_hl(0, name, spec)
end

local ATTRIBUTES = { b = "bold", i = "italic", u = "underline", r = "reverse", s = "strikethrough" }

--- The highlight for a chunk from the engine. Groups whose name describes them (see
--- docs/PROTOCOL.md) are defined on first use. Pixels have a group per colour, not per
--- pair of colours: Neovim has room for 20 000 groups.
function M.resolve_hl(name)
  local known = M.defined[name]
  if known then
    return known
  end
  local hl = name
  local fg, bg = name:match("^UraynusPx_(%w+)_(%w+)$")
  if fg then
    hl = { "UraynusFg_" .. fg, "UraynusBg_" .. bg }
    define(hl[1], { fg = named_colour(fg) })
    define(hl[2], { bg = named_colour(bg) })
  end
  local tfg, tbg, attributes = name:match("^UraynusSgr_(%w+)_(%w+)_(%a*)$")
  if tfg then
    local spec = { fg = named_colour(tfg), bg = named_colour(tbg) }
    for a in attributes:gmatch(".") do
      if a == "d" then
        local text = tonumber((M.page.fg:gsub("#", "")), 16)
        local from = type(spec.fg) == "string" and tonumber(spec.fg:sub(2), 16) or spec.fg or text
        spec.fg = M.blend(tonumber((M.page.bg:gsub("#", "")), 16), from, 0.6)
      else
        spec[ATTRIBUTES[a]] = true
      end
    end
    define(name, spec)
  end
  M.defined[name] = hl
  return hl
end

--- How the engine should draw pictures with block characters, or false when the terminal
--- shows them itself or they aren't wanted.
function M.blocks_option()
  local config = require("uraynus.config")
  local terminal = require("uraynus.terminal")
  if not config.images or config.image_blocks == false or require("uraynus.images").protocol() then
    return false
  end
  local octants = terminal.name == "ghostty" or terminal.name == "foot" and terminal.at_least(1, 20)
  local dots = config.image_dots or (octants and "octant" or "sextant")
  return { cols = config.image_max_width, rows = config.image_max_height, dots = dots }
end

--- Draw a part of the screen again. The function for that isn't part of Neovim's stable API
--- (yet): without it everything is drawn again.
---@param opts {win?: integer, range?: integer[], flush?: boolean}
function M.redraw(opts)
  if vim.api.nvim__redraw then
    vim.api.nvim__redraw(opts)
  else
    vim.cmd("redraw!")
  end
end

---@param level? "INFO"|"WARN"|"ERROR"
function M.notify(message, level)
  vim.notify(message, vim.log.levels[level or "INFO"], { title = "lazy-uraynus" })
end

--- Let the user pick one of `items`: {label, function}.
function M.menu(title, items)
  vim.ui.select(items, {
    prompt = title,
    format_item = function(item)
      return item[1]
    end,
  }, function(item)
    if item then
      item[2]()
    end
  end)
end

--- Open a file in its own program.
function M.open(path)
  local _, err = vim.ui.open(path)
  if err then
    M.notify(err, "WARN")
  end
end

--- Scratch window with text (full output, inspect results).
function M.show_text(title, text, ft)
  local lines = vim.split(text, "\n", { plain = true })
  local ok, snacks = pcall(require, "snacks")
  if ok and snacks.win then
    snacks.win({
      text = lines,
      title = " " .. title .. " ",
      ft = ft or "text",
      width = 0.8,
      height = 0.8,
      border = "rounded",
      wo = { wrap = false },
      keys = { q = "close", ["<esc>"] = "close" },
    })
    return
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = ft or "text"
  vim.bo[buf].modifiable = false
  local w = math.floor(vim.o.columns * 0.8)
  local h = math.floor(vim.o.lines * 0.8)
  vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = w,
    height = h,
    row = math.floor((vim.o.lines - h) / 2),
    col = math.floor((vim.o.columns - w) / 2),
    border = "rounded",
    title = " " .. title .. " ",
    style = "minimal",
  })
  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf })
  vim.keymap.set("n", "<Esc>", "<cmd>close<cr>", { buffer = buf })
end

return M
