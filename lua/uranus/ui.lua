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
    UranusStale = "DiagnosticWarn",
    UranusBorder = "Comment",
    UranusAnsiBold = "Bold",
    UranusMdHeading = "Title",
    UranusButton = "UranusQuiet",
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
  local normal = get_hl("Normal")
  local dark = vim.o.background == "dark"
  -- Transparent themes have no Normal background: assume the terminal's is near black/white.
  local base_bg = normal.bg or (dark and 0x101010 or 0xf8f8f8)
  local base_fg = normal.fg or (dark and 0xe0e0e0 or 0x202020)
  local accent = get_hl("Function").fg or get_hl("Title").fg
  M.page = dark and { bg = ("#%06x"):format(base_bg), fg = ("#%06x"):format(base_fg) } or nil
  -- Labels and buttons: present, but quieter than code and results.
  local quiet = M.blend(base_bg, base_fg, 0.62)
  local faint = M.blend(base_bg, base_fg, 0.42)
  vim.api.nvim_set_hl(0, "UranusQuiet", { fg = quiet, default = true })
  vim.api.nvim_set_hl(0, "UranusFaint", { fg = faint, default = true })
  -- A terminal can't use a bigger font, so heading levels differ by weight and colour:
  -- accent with a rule, bold, then quieter. No level may look like an error.
  vim.api.nvim_set_hl(0, "UranusMdH1", { fg = accent or base_fg, bold = true, default = true })
  vim.api.nvim_set_hl(0, "UranusMdH1Rule", { fg = accent or base_fg, default = true })
  vim.api.nvim_set_hl(0, "UranusMdH2", { fg = base_fg, bold = true, default = true })
  for i = 3, 6 do
    vim.api.nvim_set_hl(0, "UranusMdH" .. i, { fg = quiet, bold = true, italic = i > 3, default = true })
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
  vim.api.nvim_set_hl(0, "UranusInsertButton", { link = "UranusQuiet", default = true })
  vim.api.nvim_set_hl(0, "UranusCellActive", { bg = active_bg, default = true })
  -- Outlined boxes: quiet border, accent border on the selected cell, shaded button column
  local fg = normal.fg or (vim.o.background == "dark" and 0xffffff or 0)
  local border = normal.bg and blend(normal.bg, fg, 0.28) or nil
  vim.api.nvim_set_hl(0, "UranusCellBorder", border and { fg = border, default = true } or { link = "WinSeparator", default = true })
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
  vim.api.nvim_set_hl(0, "UranusCellAction", { link = "UranusQuiet", default = true })
  vim.api.nvim_set_hl(0, "UranusCellActionDelete", { link = "UranusQuiet", default = true })
  vim.api.nvim_set_hl(0, "UranusErrorTitle", { fg = err_fg, bold = true, default = true })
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
  local fg, bg = name:match("^UranusPx_(%w+)_(%w+)$")
  if fg then
    -- "none" = the page itself: leave the editor's background alone
    vim.api.nvim_set_hl(0, name, {
      fg = fg ~= "none" and "#" .. fg or nil,
      bg = bg ~= "none" and "#" .. bg or nil,
    })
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
  local page = M.page or {}
  return { cols = config.image_max_width, rows = config.image_max_height, bg = page.bg, fg = page.fg }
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
