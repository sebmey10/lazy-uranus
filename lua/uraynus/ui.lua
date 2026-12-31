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

local function get_hl(name)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  return ok and hl or {}
end

function M.setup_highlights()
  local links = {
    UraynusHeader = "Title",
    UraynusRule = "WinSeparator",
    UraynusPromptIn = "Function",
    UraynusPromptQueued = "DiagnosticHint",
    UraynusPromptRunning = "DiagnosticWarn",
    UraynusPromptDone = "DiagnosticOk",
    UraynusPromptError = "DiagnosticError",
    UraynusMarkdownLabel = "Special",
    UraynusTime = "Comment",
    UraynusOutPrompt = "Constant",
    UraynusOutput = "Normal",
    UraynusStderr = "UraynusQuiet",
    UraynusWarning = "DiagnosticWarn",
    UraynusError = "DiagnosticError",
    UraynusDim = "Comment",
    UraynusImage = "Special",
    UraynusStale = "DiagnosticWarn",
    UraynusBorder = "Comment",
    UraynusAnsiBold = "Bold",
    UraynusMdHeading = "Title",
    UraynusButton = "UraynusQuiet",
    UraynusButtonRun = "DiagnosticOk",
    UraynusButtonStop = "DiagnosticError",
    UraynusButtonKernel = "Special",
    UraynusToolbar = "WinBar",
  }
  for k, v in pairs(links) do
    vim.api.nvim_set_hl(0, k, { link = v, default = true })
  end
  -- Markdown cells follow the colorscheme's markdown (treesitter) groups.
  local function pick(...)
    for _, g in ipairs({ ... }) do
      if next(get_hl(g)) then
        return g
      end
    end
    return "Title"
  end
  local normal = get_hl("Normal")
  local dark = vim.o.background == "dark"
  -- Transparent themes have no Normal background: assume the terminal's is near black/white.
  local base_bg = normal.bg or (dark and 0x101010 or 0xf8f8f8)
  local base_fg = normal.fg or (dark and 0xe0e0e0 or 0x202020)
  local accent = get_hl("Function").fg or get_hl("Title").fg
  M.page = { bg = ("#%06x"):format(base_bg), fg = ("#%06x"):format(base_fg) }
  -- Labels and buttons: present, but quieter than code and results.
  local quiet = M.blend(base_bg, base_fg, 0.62)
  local faint = M.blend(base_bg, base_fg, 0.42)
  vim.api.nvim_set_hl(0, "UraynusQuiet", { fg = quiet, default = true })
  vim.api.nvim_set_hl(0, "UraynusFaint", { fg = faint, default = true })
  -- A terminal can't use a bigger font, so heading levels differ by weight and colour:
  -- accent with a rule, bold, then quieter. No level may look like an error.
  vim.api.nvim_set_hl(0, "UraynusMdH1", { fg = accent or base_fg, bold = true, default = true })
  vim.api.nvim_set_hl(0, "UraynusMdH1Rule", { fg = accent or base_fg, default = true })
  vim.api.nvim_set_hl(0, "UraynusMdH2", { fg = base_fg, bold = true, default = true })
  for i = 3, 6 do
    vim.api.nvim_set_hl(0, "UraynusMdH" .. i, { fg = quiet, bold = true, italic = i > 3, default = true })
  end
  vim.api.nvim_set_hl(0, "UraynusMdUnderline", { underline = true, default = true })
  vim.api.nvim_set_hl(0, "UraynusMdTable", { fg = M.blend(base_bg, base_fg, 0.3), default = true })
  local md = {
    UraynusMdCode = { "@markup.raw.markdown_inline", "@markup.raw", "@text.literal", "String" },
    UraynusMdLink = { "@markup.link.label.markdown_inline", "@markup.link", "@text.reference", "Underlined" },
    UraynusMdBullet = { "@markup.list.markdown", "@markup.list", "Special" },
    UraynusMdQuote = { "@markup.quote.markdown", "@markup.quote", "Comment" },
    UraynusMdMath = { "@markup.math", "Number" },
    UraynusMdFence = { "Comment" },
  }
  for k, v in pairs(md) do
    vim.api.nvim_set_hl(0, k, { link = pick(unpack(v)), default = true })
  end
  vim.api.nvim_set_hl(0, "UraynusMdBold", { bold = true, default = true })
  vim.api.nvim_set_hl(0, "UraynusMdItalic", { italic = true, default = true })
  vim.api.nvim_set_hl(0, "UraynusMdStrike", { strikethrough = true, default = true })
  vim.api.nvim_set_hl(0, "UraynusRaw", { link = "Comment", default = true })
  -- Markdown prose: normal text colour, not italic comment colour.
  -- nocombine: the comment syntax underneath must not leak its italic.
  vim.api.nvim_set_hl(0, "UraynusMarkdown", { fg = normal.fg, nocombine = true, default = true })
  vim.api.nvim_set_hl(0, "UraynusMarkdownMarker", { fg = normal.bg, bg = normal.bg, nocombine = true, default = true })
  -- Code cell box (Colab style): Normal background nudged towards the text colour.
  local blend = M.blend
  local cell_bg
  if normal.bg then
    local fg = normal.fg or (vim.o.background == "dark" and 0xffffff or 0)
    cell_bg = blend(normal.bg, fg, vim.o.background == "dark" and 0.07 or 0.05)
  else
    cell_bg = get_hl("CursorLine").bg or get_hl("ColorColumn").bg
  end
  vim.api.nvim_set_hl(0, "UraynusCell", { bg = cell_bg, default = true })
  local active_bg = normal.bg
      and blend(normal.bg, normal.fg or (vim.o.background == "dark" and 0xffffff or 0), vim.o.background == "dark" and 0.12 or 0.09)
    or cell_bg
  vim.api.nvim_set_hl(0, "UraynusPlaceholder", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "UraynusInsertRule", { link = "WinSeparator", default = true })
  vim.api.nvim_set_hl(0, "UraynusInsertButton", { link = "UraynusQuiet", default = true })
  vim.api.nvim_set_hl(0, "UraynusCellActive", { bg = active_bg, default = true })
  -- Outlined boxes: quiet border, accent border on the selected cell, shaded button column
  local fg = normal.fg or (vim.o.background == "dark" and 0xffffff or 0)
  local border = normal.bg and blend(normal.bg, fg, 0.28) or nil
  vim.api.nvim_set_hl(0, "UraynusCellBorder", border and { fg = border, default = true } or { link = "WinSeparator", default = true })
  vim.api.nvim_set_hl(0, "UraynusCellBorderActive", accent and { fg = accent, default = true } or { link = "FloatBorder", default = true })
  -- The button column must not look like the cursor line: with a transparent theme
  -- cell_bg falls back to CursorLine's colour, so tint it with the run colour instead.
  local ok_fg = get_hl("DiagnosticOk").fg or get_hl("String").fg
  local err_fg = get_hl("DiagnosticError").fg or get_hl("ErrorMsg").fg
  local cul_bg = get_hl("CursorLine").bg
  local strip_bg = cell_bg
  if ok_fg and (not normal.bg or (cul_bg and ("#%06x"):format(cul_bg) == cell_bg)) then
    strip_bg = blend(base_bg, ok_fg, 0.12)
  end
  vim.api.nvim_set_hl(0, "UraynusStrip", { bg = strip_bg, default = true })
  vim.api.nvim_set_hl(0, "UraynusStripRun", { fg = ok_fg, bg = strip_bg, bold = true, default = true })
  vim.api.nvim_set_hl(0, "UraynusStripStop", { fg = err_fg, bg = strip_bg, bold = true, default = true })
  -- cursor line drawn by the plugin inside the box (see notebook.lua: draw_cursorline)
  vim.api.nvim_set_hl(0, "UraynusCursorLine", { link = "CursorLine", default = true })
  -- Run above / Run below / Delete on the selected cell
  vim.api.nvim_set_hl(0, "UraynusCellAction", { link = "UraynusQuiet", default = true })
  vim.api.nvim_set_hl(0, "UraynusCellActionDelete", { link = "UraynusQuiet", default = true })
  vim.api.nvim_set_hl(0, "UraynusErrorTitle", { fg = err_fg, bold = true, default = true })
  for i, name in ipairs(ansi) do
    local c = vim.g["terminal_color_" .. (i - 1)] or fallback[i]
    local b = vim.g["terminal_color_" .. (i + 7)] or fallback[i + 8]
    vim.api.nvim_set_hl(0, "UraynusAnsi" .. name, { fg = c, default = true })
    vim.api.nvim_set_hl(0, "UraynusAnsiBright" .. name, { fg = b, default = true })
  end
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
    vim.api.nvim_set_hl(0, hl[1], { fg = named_colour(fg) })
    vim.api.nvim_set_hl(0, hl[2], { bg = named_colour(bg) })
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
    vim.api.nvim_set_hl(0, name, spec)
  end
  M.defined[name] = hl
  return hl
end

--- Can snacks.nvim draw real images (kitty graphics protocol) here?
function M.images_supported()
  local config = require("uraynus.config")
  if not config.images then
    return false
  end
  local ok, snacks = pcall(require, "snacks")
  if not ok or not snacks.image then
    return false
  end
  local ok2, sup = pcall(snacks.image.supports_terminal)
  return ok2 and sup and true or false
end

--- Size of the colored-block fallback for plots, or false when not wanted.
function M.blocks_option()
  local config = require("uraynus.config")
  if not config.images or config.image_blocks == false or M.images_supported() then
    return false
  end
  local fine = vim.startswith(vim.env.TERM or "", "foot") or vim.env.TERM_PROGRAM == "ghostty"
  local dots = config.image_dots or (fine and "octant" or "sextant")
  return { cols = config.image_max_width, rows = config.image_max_height, dots = dots }
end

function M.open(path)
  if vim.ui.open then
    return vim.ui.open(path)
  end
  local cmd = vim.fn.has("mac") == 1 and "open" or vim.fn.has("win32") == 1 and "explorer" or "xdg-open"
  vim.fn.jobstart({ cmd, path }, { detach = true })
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
      keys = { q = "close" },
    })
    return
  end
  local buf = vim.api.nvim_create_buf(false, true)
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
end

return M
