if vim.g.loaded_uraynus then
  return
end
vim.g.loaded_uraynus = true

local group = vim.api.nvim_create_augroup("uraynus", { clear = true })

-- Notebook buffers take the kernel language's filetype (python, julia, r, ...).
-- Other .ipynb buffers (e.g. raw JSON after an error) stay json.
vim.filetype.add({
  extension = {
    ipynb = function(_, buf)
      return vim.b[buf].uraynus_ft or "json"
    end,
  },
})

local function ensure_setup()
  local u = require("uraynus")
  if not u._setup_done then
    u.setup()
  end
end

vim.api.nvim_create_autocmd("BufReadCmd", {
  group = group,
  pattern = "*.ipynb",
  callback = function(ev)
    ensure_setup()
    require("uraynus.notebook").read(ev.buf, ev.match)
  end,
})

vim.api.nvim_create_autocmd("BufWriteCmd", {
  group = group,
  pattern = "*.ipynb",
  callback = function(ev)
    ensure_setup()
    local nb = require("uraynus.notebook")
    if nb.bufs[ev.buf] then
      nb.write(ev.buf, ev.match)
    else
      -- not opened through uraynus (e.g. showing raw JSON after an error): plain write
      local lines = vim.api.nvim_buf_get_lines(ev.buf, 0, -1, false)
      vim.fn.writefile(lines, ev.match)
      vim.bo[ev.buf].modified = false
    end
  end,
})

-- Toolbar follows notebook buffers from window to window.
vim.api.nvim_create_autocmd("BufWinEnter", {
  group = group,
  callback = function(ev)
    if not package.loaded["uraynus.toolbar"] then
      if not vim.b[ev.buf].uraynus then
        return
      end
    end
    local win = vim.api.nvim_get_current_win()
    if vim.b[ev.buf].uraynus then
      require("uraynus.toolbar").attach_window(win)
    else
      require("uraynus.toolbar").detach_window(win)
    end
  end,
})

vim.api.nvim_create_autocmd("ColorScheme", {
  group = group,
  callback = function()
    require("uraynus.ui").setup_highlights()
    if package.loaded["uraynus.rpc"] then
      require("uraynus.rpc").configure() -- plots are recoloured to match the theme
    end
    if package.loaded["uraynus.notebook"] then
      for buf in pairs(require("uraynus.notebook").bufs) do
        require("uraynus.notebook").schedule_render(buf)
      end
    end
  end,
})

-- Notice changes other programs make to open notebooks (LazyVim runs
-- :checktime on focus, but a BufReadCmd buffer is not tracked by Vim itself).
vim.api.nvim_create_autocmd({ "FocusGained", "BufEnter", "CursorHold", "FileChangedShellPost" }, {
  group = group,
  callback = function(ev)
    if package.loaded["uraynus.notebook"] and require("uraynus.notebook").bufs[ev.buf] then
      require("uraynus.notebook").check_disk(ev.buf)
    end
  end,
})

-- Output wraps to the window width: redraw when it changes.
vim.api.nvim_create_autocmd({ "VimResized", "WinResized" }, {
  group = group,
  callback = function()
    if not package.loaded["uraynus.notebook"] then
      return
    end
    local nb = require("uraynus.notebook")
    local wins = vim.v.event and vim.v.event.windows or vim.api.nvim_list_wins()
    for _, win in ipairs(wins) do
      if vim.api.nvim_win_is_valid(win) then
        local buf = vim.api.nvim_win_get_buf(win)
        if nb.bufs[buf] then
          nb.schedule_render(buf, 50)
        end
      end
    end
  end,
})

vim.api.nvim_create_autocmd("VimLeavePre", {
  group = group,
  callback = function()
    if package.loaded["uraynus.rpc"] then
      require("uraynus.rpc").stop(1500)
    end
  end,
})

vim.api.nvim_create_user_command("Uraynus", function(opts)
  ensure_setup()
  require("uraynus").command(opts)
end, {
  nargs = "*",
  desc = "Jupyter notebooks (lazy-uraynus)",
  complete = function(arg, line)
    if line:match("^%s*Uraynus%s+%S+%s") then
      return vim.fn.getcompletion(arg, "file")
    end
    local subs = vim.tbl_keys(require("uraynus").commands)
    table.sort(subs)
    return vim.tbl_filter(function(s)
      return s:find(arg, 1, true) == 1
    end, subs)
  end,
})
