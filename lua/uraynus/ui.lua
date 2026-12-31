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

--- The plugin's colours, made from the colorscheme's own. Few on purpose: one accent for
--- the selected cell, red for failures, and two greys for everything one doesn't need to
--- read. `default = true`: a colorscheme or the user can set any of them.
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
  local accent = get_hl("Function").fg or get_hl("Title").fg or fg
  local red = get_hl("DiagnosticError").fg or get_hl("ErrorMsg").fg
  local green = get_hl("DiagnosticOk").fg or get_hl("String").fg
  M.page = dark and { bg = ("#%06x"):format(bg), fg = ("#%06x"):format(fg) } or nil

  -- labels and buttons: there, but quieter than code and results
  set("UraynusQuiet", { fg = M.blend(bg, fg, 0.62) })
  set("UraynusFaint", { fg = M.blend(bg, fg, 0.42) })

  -- boxes
  set("UraynusCellBorder", { fg = M.blend(bg, fg, 0.28) })
  set("UraynusCellBorderActive", { fg = accent })
  set("UraynusStrip", {})
  set("UraynusStripRun", { fg = green, bold = true })
  set("UraynusStripStop", { fg = red, bold = true })
  for name, link in pairs({
    UraynusCellAction = "UraynusQuiet",
    UraynusInsertButton = "UraynusQuiet",
    UraynusPlaceholder = "UraynusFaint",
    UraynusStale = "DiagnosticWarn",
    UraynusPromptQueued = "UraynusQuiet",
    UraynusPromptRunning = "DiagnosticWarn",
    UraynusPromptDone = "DiagnosticOk",
    UraynusPromptError = "DiagnosticError",
    -- toolbar
    UraynusToolbar = "WinBar",
    UraynusButton = "UraynusQuiet",
    UraynusButtonRun = "DiagnosticOk",
    UraynusButtonStop = "DiagnosticError",
    -- output (the engine names these)
    UraynusOutput = "Normal",
    UraynusStderr = "DiagnosticWarn",
    UraynusError = "DiagnosticError",
    UraynusDim = "Comment",
    UraynusImage = "Special",
    UraynusRule = "WinSeparator",
    UraynusAnsiBold = "Bold",
  }) do
    set(name, { link = link })
  end
  set("UraynusErrorTitle", { fg = red, bold = true })
  for i, name in ipairs(ansi) do
    set("UraynusAnsi" .. name, { fg = vim.g["terminal_color_" .. (i - 1)] or fallback[i] })
    set("UraynusAnsiBright" .. name, { fg = vim.g["terminal_color_" .. (i + 7)] or fallback[i + 8] })
  end

  -- Text cells. nocombine: they are comments underneath, whose italic must not show.
  -- Heading levels differ by weight and colour, as a terminal has one font size.
  set("UraynusMarkdown", { fg = normal.fg, nocombine = true })
  set("UraynusRaw", { link = "Comment" })
  set("UraynusMdH1", { fg = accent, bold = true })
  set("UraynusMdH1Rule", { fg = accent })
  set("UraynusMdH2", { fg = fg, bold = true })
  for i = 3, 6 do
    set("UraynusMdH" .. i, { fg = M.blend(bg, fg, 0.62), bold = true, italic = i > 3 })
  end
  set("UraynusMdBold", { bold = true })
  set("UraynusMdItalic", { italic = true })
  set("UraynusMdStrike", { strikethrough = true })
  set("UraynusMdUnderline", { underline = true })
  set("UraynusMdTable", { link = "UraynusCellBorder" })
  set("UraynusMdFence", { link = "Comment" })
  set("UraynusMdCode", { link = first("@markup.raw.markdown_inline", "@markup.raw", "String") })
  set("UraynusMdLink", { link = first("@markup.link.label.markdown_inline", "@markup.link", "Underlined") })
  set("UraynusMdBullet", { link = first("@markup.list.markdown", "@markup.list", "Special") })
  set("UraynusMdQuote", { link = first("@markup.quote.markdown", "@markup.quote", "Comment") })
  set("UraynusMdMath", { link = first("@markup.math", "Number") })
  M.defined = {}
end

M.defined = {}

--- Make sure a colour the engine named by its value (UraynusAnsi_rrggbb) exists.
---@param name? string
function M.ensure_hl(name)
  if not name or M.defined[name] then
    return
  end
  M.defined[name] = true
  local hex = name:match("^UraynusAnsi_(%x%x%x%x%x%x)$")
  if hex then
    vim.api.nvim_set_hl(0, name, { fg = "#" .. hex })
    return
  end
  local fg, bg = name:match("^UraynusPx_(%w+)_(%w+)$")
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
  local config = require("uraynus.config")
  if not config.images then
    return false
  end
  local ok, snacks = pcall(require, "snacks")
  if not ok or not snacks.image then
    return false
  end
  -- images in the middle of text need placeholder characters: kitty and Ghostty have them,
  -- WezTerm doesn't
  local ok2, env = pcall(snacks.image.terminal.env)
  return ok2 and snacks.image.supports_terminal() and env.placeholders or false
end

--- Size of the colored-block fallback for plots, or false when not wanted.
function M.blocks_option()
  local config = require("uraynus.config")
  if not config.images or config.image_blocks == false or M.images_supported() then
    return false
  end
  local page = M.page or {}
  return { cols = config.image_max_width, rows = config.image_max_height, bg = page.bg, fg = page.fg }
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
