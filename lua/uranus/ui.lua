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
    UranusHeader = "Title",
    UranusRule = "WinSeparator",
    UranusPromptIn = "Function",
    UranusPromptQueued = "DiagnosticHint",
    UranusPromptRunning = "DiagnosticWarn",
    UranusPromptDone = "DiagnosticOk",
    UranusPromptError = "DiagnosticError",
    UranusMarkdownLabel = "Special",
    UranusTime = "Comment",
    UranusOutPrompt = "Constant",
    UranusOutput = "Normal",
    UranusStderr = "DiagnosticWarn",
    UranusError = "DiagnosticError",
    UranusDim = "Comment",
    UranusImage = "Special",
    UranusBorder = "Comment",
    UranusAnsiBold = "Bold",
    UranusMdHeading = "Title",
    UranusButton = "TabLine",
    UranusButtonRun = "DiagnosticOk",
    UranusButtonStop = "DiagnosticError",
    UranusButtonKernel = "Special",
    UranusToolbar = "WinBar",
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
  local colors = { "Title", "Constant", "Function", "Type", "Identifier", "Special" }
  local normal = get_hl("Normal")
  local dark = vim.o.background == "dark"
  -- Transparent themes have no Normal background: assume the terminal's is near black/white.
  local base_bg = normal.bg or (dark and 0x101010 or 0xf8f8f8)
  for i = 1, 6 do
    local target = pick("@markup.heading." .. i .. ".markdown", "@markup.heading." .. i, "markdownH" .. i, colors[i])
    local hfg = get_hl(target).fg or normal.fg
    -- A terminal can't use a bigger font, so headings get weight instead: bold text on a
    -- tinted band (H1–H3), with a rule under H1 and H2.
    vim.api.nvim_set_hl(0, "UranusMdH" .. i, { fg = hfg, bold = true, default = true })
    if hfg then
      local t = ({ 0.30, 0.22, 0.15 })[i]
      if t then
        vim.api.nvim_set_hl(0, "UranusMdH" .. i .. "Bg", { bg = M.blend(base_bg, hfg, t), default = true })
      end
      vim.api.nvim_set_hl(0, "UranusMdH" .. i .. "Rule", { fg = hfg, default = true })
    else
      vim.api.nvim_set_hl(0, "UranusMdH" .. i .. "Bg", { link = "CursorLine", default = true })
      vim.api.nvim_set_hl(0, "UranusMdH" .. i .. "Rule", { link = target, default = true })
    end
  end
  vim.api.nvim_set_hl(0, "UranusMdUnderline", { underline = true, default = true })
  vim.api.nvim_set_hl(0, "UranusMdTable", { link = "WinSeparator", default = true })
  local md = {
    UranusMdCode = { "@markup.raw.markdown_inline", "@markup.raw", "@text.literal", "String" },
    UranusMdLink = { "@markup.link.label.markdown_inline", "@markup.link", "@text.reference", "Underlined" },
    UranusMdBullet = { "@markup.list.markdown", "@markup.list", "Special" },
    UranusMdQuote = { "@markup.quote.markdown", "@markup.quote", "Comment" },
    UranusMdMath = { "@markup.math", "Number" },
    UranusMdFence = { "Comment" },
  }
  for k, v in pairs(md) do
    vim.api.nvim_set_hl(0, k, { link = pick(unpack(v)), default = true })
  end
  vim.api.nvim_set_hl(0, "UranusMdBold", { bold = true, default = true })
  vim.api.nvim_set_hl(0, "UranusMdItalic", { italic = true, default = true })
  vim.api.nvim_set_hl(0, "UranusMdStrike", { strikethrough = true, default = true })
  vim.api.nvim_set_hl(0, "UranusRaw", { link = "Comment", default = true })
  -- Markdown prose: normal text colour, not italic comment colour.
  -- nocombine: the comment syntax underneath must not leak its italic.
  vim.api.nvim_set_hl(0, "UranusMarkdown", { fg = normal.fg, nocombine = true, default = true })
  vim.api.nvim_set_hl(0, "UranusMarkdownMarker", { fg = normal.bg, bg = normal.bg, nocombine = true, default = true })
  -- Code cell box (Colab style): Normal background nudged towards the text colour.
  local blend = M.blend
  local cell_bg
  if normal.bg then
    local fg = normal.fg or (vim.o.background == "dark" and 0xffffff or 0)
    cell_bg = blend(normal.bg, fg, vim.o.background == "dark" and 0.07 or 0.05)
  else
    cell_bg = get_hl("CursorLine").bg or get_hl("ColorColumn").bg
  end
  vim.api.nvim_set_hl(0, "UranusCell", { bg = cell_bg, default = true })
  local active_bg = normal.bg
      and blend(normal.bg, normal.fg or (vim.o.background == "dark" and 0xffffff or 0), vim.o.background == "dark" and 0.12 or 0.09)
    or cell_bg
  vim.api.nvim_set_hl(0, "UranusPlaceholder", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "UranusInsertRule", { link = "WinSeparator", default = true })
  vim.api.nvim_set_hl(0, "UranusInsertButton", { fg = normal.fg, bg = active_bg, bold = true, default = true })
  vim.api.nvim_set_hl(0, "UranusCellActive", { bg = active_bg, default = true })
  -- Outlined boxes: quiet border, accent border on the selected cell, shaded button column
  local fg = normal.fg or (vim.o.background == "dark" and 0xffffff or 0)
  local border = normal.bg and blend(normal.bg, fg, 0.28) or nil
  vim.api.nvim_set_hl(0, "UranusCellBorder", border and { fg = border, default = true } or { link = "WinSeparator", default = true })
  local accent = get_hl("Function").fg or get_hl("Title").fg
  vim.api.nvim_set_hl(0, "UranusCellBorderActive", accent and { fg = accent, default = true } or { link = "FloatBorder", default = true })
  -- The button column must not look like the cursor line: with a transparent theme
  -- cell_bg falls back to CursorLine's colour, so tint it with the run colour instead.
  local ok_fg = get_hl("DiagnosticOk").fg or get_hl("String").fg
  local err_fg = get_hl("DiagnosticError").fg or get_hl("ErrorMsg").fg
  local cul_bg = get_hl("CursorLine").bg
  local strip_bg = cell_bg
  if ok_fg and (not normal.bg or (cul_bg and ("#%06x"):format(cul_bg) == cell_bg)) then
    strip_bg = blend(base_bg, ok_fg, 0.12)
  end
  vim.api.nvim_set_hl(0, "UranusStrip", { bg = strip_bg, default = true })
  vim.api.nvim_set_hl(0, "UranusStripRun", { fg = ok_fg, bg = strip_bg, bold = true, default = true })
  vim.api.nvim_set_hl(0, "UranusStripStop", { fg = err_fg, bg = strip_bg, bold = true, default = true })
  -- cursor line drawn by the plugin inside the box (see notebook.lua: draw_cursorline)
  vim.api.nvim_set_hl(0, "UranusCursorLine", { link = "CursorLine", default = true })
  -- Run above / Run below / Delete on the selected cell
  vim.api.nvim_set_hl(0, "UranusCellAction", { fg = normal.fg, bg = active_bg, default = true })
  vim.api.nvim_set_hl(0, "UranusCellActionDelete", { fg = err_fg, bg = active_bg, default = true })
  for i, name in ipairs(ansi) do
    local c = vim.g["terminal_color_" .. (i - 1)] or fallback[i]
    local b = vim.g["terminal_color_" .. (i + 7)] or fallback[i + 8]
    vim.api.nvim_set_hl(0, "UranusAnsi" .. name, { fg = c, default = true })
    vim.api.nvim_set_hl(0, "UranusAnsiBright" .. name, { fg = b, default = true })
  end
  M.defined = {}
end

M.defined = {}

--- Make sure dynamic truecolor groups (UranusAnsi_rrggbb) exist.
function M.ensure_hl(name)
  if M.defined[name] then
    return
  end
  M.defined[name] = true
  local hex = name:match("^UranusAnsi_(%x%x%x%x%x%x)$")
  if hex then
    vim.api.nvim_set_hl(0, name, { fg = "#" .. hex })
    return
  end
  local fg, bg = name:match("^UranusPx_(%x%x%x%x%x%x)_(%x%x%x%x%x%x)$")
  if fg then
    -- upper half block: fg paints the top pixel, bg the bottom one
    vim.api.nvim_set_hl(0, name, { fg = "#" .. fg, bg = "#" .. bg })
  end
end

--- Can snacks.nvim draw real images (kitty graphics protocol) here?
function M.images_supported()
  local config = require("uranus.config")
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
  local config = require("uranus.config")
  if not config.images or config.image_blocks == false or M.images_supported() then
    return false
  end
  return { cols = config.image_max_width, rows = config.image_max_height }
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
