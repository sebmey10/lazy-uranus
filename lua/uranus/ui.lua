-- Highlight groups and small UI helpers.
local M = {}

local ansi = { "Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White" }
local fallback = {
  "#45475a", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#bac2de",
  "#585b70", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#a6adc8",
}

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
  -- Markdown prose: normal text colour, not italic comment colour.
  local normal = get_hl("Normal")
  vim.api.nvim_set_hl(0, "UranusMarkdown", { fg = normal.fg, italic = false, default = true })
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
  end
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
