-- The toolbar in the window bar (Run all, + Code, + Text, Outline, kernel menu), and the
-- kernel in lualine for those who turn the toolbar off.
local M = {}

local api = vim.api

-- `%@…@` click regions want a function name.
vim.cmd([[
function! UraynusClick(minwid, clicks, button, mods) abort
  call v:lua.require'uraynus.toolbar'.click(a:minwid)
endfunction
]])

local EXPR = "%{%v:lua.require'uraynus.toolbar'.render()%}"

local function add_cell(kind)
  return function()
    require("uraynus.actions").insert("below", kind)
    vim.cmd("startinsert!")
  end
end

-- Only what a reader reaches for all the time. Running one cell is the ▶ on the cell;
-- restarting, clearing and changing the kernel are in the kernel menu on the right.
---@type {icon: string, label: string, hl: string, busy?: boolean, fn: fun()}[]
M.buttons = {
  { icon = "▶", label = "Run all", hl = "UraynusButtonRun", fn = function() require("uraynus.actions").run("all") end },
  { icon = "+", label = "Code", hl = "UraynusButton", fn = add_cell("code") },
  { icon = "¶", label = "Text", hl = "UraynusButton", fn = add_cell("markdown") },
  { icon = "≡", label = "Outline", hl = "UraynusButton", fn = function() require("uraynus.sections").outline() end },
  { icon = "■", label = "Stop", hl = "UraynusButtonStop", busy = true, fn = function() require("uraynus.kernel").interrupt() end },
}
local KERNEL = 99 -- number of the kernel's click region

local states = {
  off = { "not started", "UraynusFaint" },
  idle = { "idle", "UraynusPromptDone" },
  busy = { "busy", "UraynusPromptRunning" },
  starting = { "starting…", "UraynusPromptRunning" },
  preparing = { "setting up Python…", "UraynusPromptRunning" },
  dead = { "stopped", "UraynusPromptError" },
  missing = { "no kernel found", "UraynusPromptError" },
}

local function escape(s)
  return (s:gsub("%%", "%%%%"))
end

--- Contents of the window bar of the window being drawn.
function M.render()
  local win = vim.g.statusline_winid or api.nvim_get_current_win()
  local st = require("uraynus.notebook").bufs[api.nvim_win_get_buf(win)]
  if not st then
    return ""
  end
  local busy = require("uraynus.kernel").is_busy(st)
  local state = states[st.kernel.state] or { st.kernel.state, "UraynusFaint" }
  local name = " " .. (st.kernel.display_name or "no kernel") .. (st.kernel.gpu and "  GPU" or "") .. "  "
  local what = (" %s ▾ "):format(state[1])

  ---@return string bar, integer width
  local function build(labels, with_name)
    local parts, used = {}, 0
    for i, b in ipairs(M.buttons) do
      if busy or not b.busy then
        local text = labels and (" %s %s "):format(b.icon, b.label) or (" %s "):format(b.icon)
        used = used + api.nvim_strwidth(text) + 1
        parts[#parts + 1] = ("%%#%s#%%%d@UraynusClick@%s%%X"):format(b.hl, i, text)
      end
    end
    local left = with_name and name or " "
    used = used + api.nvim_strwidth(left .. "●" .. what)
    return ("%s%%#UraynusToolbar#%%=%%%d@UraynusClick@%%#UraynusButton#%s%%#%s#●%%#UraynusButton#%s%%X"):format(
      table.concat(parts, "%#UraynusToolbar# "),
      KERNEL,
      escape(left),
      state[2],
      escape(what)
    ), used
  end
  -- the richest one that fits
  local width = api.nvim_win_get_width(win)
  for _, try in ipairs({ { true, true }, { true, false }, { false, true } }) do
    local bar, used = build(try[1], try[2])
    if used <= width then
      return bar
    end
  end
  return (build(false, false))
end

function M.click(number)
  -- actions apply to the notebook in the current window
  local win = vim.fn.getmousepos().winid
  if api.nvim_win_is_valid(win) then
    api.nvim_set_current_win(win)
  end
  vim.schedule(number == KERNEL and require("uraynus.kernel").menu or M.buttons[number].fn)
end

--- Show the toolbar in a window, unless it has a window bar of its own.
function M.attach(win)
  if require("uraynus.config").toolbar and vim.wo[win].winbar == "" then
    api.nvim_set_option_value("winbar", EXPR, { scope = "local", win = win })
  end
end

-- ── statusline: add the kernel status to lualine once it is loaded ──
local function add_lualine()
  local ok, lualine = pcall(require, "lualine")
  if not ok or not lualine.get_config then
    return
  end
  local cfg = lualine.get_config()
  local x = cfg.sections and cfg.sections.lualine_x
  if type(x) ~= "table" then
    return
  end
  for _, c in ipairs(x) do
    if type(c) == "table" and c.uraynus then
      return
    end
  end
  table.insert(x, 1, {
    function()
      return require("uraynus").status()
    end,
    cond = function()
      return require("uraynus").is_notebook() and not require("uraynus.config").toolbar
    end,
    uraynus = true,
  })
  lualine.setup(cfg)
end

function M.setup_statusline()
  if not require("uraynus.config").statusline then
    return
  end
  if package.loaded["lualine"] then
    vim.schedule(add_lualine)
  end
  api.nvim_create_autocmd("User", {
    group = api.nvim_create_augroup("uraynus.lualine", { clear = true }),
    pattern = "LazyLoad",
    callback = function(ev)
      if ev.data == "lualine.nvim" then
        vim.schedule(add_lualine)
        return true
      end
    end,
  })
end

return M
