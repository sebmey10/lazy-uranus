if vim.g.loaded_uraynus then
  return
end
vim.g.loaded_uraynus = true

local group = vim.api.nvim_create_augroup("uraynus", { clear = true })

-- Notebook buffers take the kernel language's filetype (python, julia, r, ...).
-- Other .ipynb buffers (e.g. raw JSON after an error) stay json. The priority is for
-- snacks.nvim: it calls a notebook with a few plots in the file a "bigfile", and switches off
-- completion, folds and more.
vim.filetype.add({
  pattern = {
    [".*%.ipynb"] = {
      function(_, buf)
        return buf and vim.b[buf].uraynus_ft
      end,
      { priority = 100 },
    },
  },
})

local function ensure_setup()
  local u = require("uraynus")
  if not u._setup_done then
    u.setup()
  end
end

--- `fugitive://…/a.ipynb` and the like belong to the plugin that made them.
local function is_url(name)
  return name:find("^%a[%w+.-]+://") ~= nil
end

vim.api.nvim_create_autocmd("BufReadCmd", {
  group = group,
  pattern = "*.ipynb",
  callback = function(ev)
    if not is_url(ev.match) then
      ensure_setup()
      require("uraynus.notebook").read(ev.buf, ev.match)
    end
  end,
})

vim.api.nvim_create_autocmd("BufWriteCmd", {
  group = group,
  pattern = "*.ipynb",
  nested = true, -- an autosave can come while a formatter works, and must end up here as well
  callback = function(ev)
    if is_url(ev.match) then
      return
    end
    ensure_setup()
    local nb = require("uraynus.notebook")
    if nb.bufs[ev.buf] then
      nb.write(ev.buf, ev.match)
    else
      require("uraynus.recovery").write_raw(ev.buf, ev.match)
    end
  end,
})

-- `:'<,'>w a.ipynb`, `:w >> a.ipynb`: the buffer's text is not what belongs in the file.
vim.api.nvim_create_autocmd({ "FileWriteCmd", "FileAppendCmd" }, {
  group = group,
  pattern = "*.ipynb",
  callback = function(ev)
    if vim.b[ev.buf].uraynus then
      return require("uraynus.ui").notify("Not written: a notebook is only saved as a whole (:w)", "ERROR")
    end
    local to = ev.event == "FileAppendCmd" and ">> " or ""
    vim.cmd(("noautocmd '[,']write! %s%s"):format(to, vim.fn.fnameescape(ev.match)))
  end,
})

-- A window starts or stops showing a notebook.
vim.api.nvim_create_autocmd({ "BufWinEnter", "WinEnter" }, {
  group = group,
  callback = function(ev)
    local view = package.loaded["uraynus.view"]
    local win = vim.api.nvim_get_current_win()
    if view and (vim.b[ev.buf].uraynus or view.views[win]) then
      view.attach(win)
    end
  end,
})

vim.api.nvim_create_autocmd("WinResized", {
  group = group,
  callback = function()
    if package.loaded["uraynus.view"] then
      for _, win in ipairs(vim.v.event.windows) do
        require("uraynus.view").resized(win)
      end
    end
  end,
})

vim.api.nvim_create_autocmd("WinClosed", {
  group = group,
  callback = function(ev)
    if package.loaded["uraynus.view"] then
      require("uraynus.view").detach(tonumber(ev.match))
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
    if package.loaded["uraynus.view"] then
      require("uraynus.view").reset_all()
    end
  end,
})

-- gitsigns compares the buffer with the JSON in git: every line would be "changed", and
-- staging a hunk would write the buffer's text into the .ipynb in the index.
vim.api.nvim_create_autocmd("User", {
  group = group,
  pattern = "GitSignsUpdate",
  callback = function(ev)
    local buf = ev.data and ev.data.buffer
    if buf and vim.b[buf].uraynus then
      vim.schedule(function()
        require("gitsigns").detach(buf)
      end)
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

vim.api.nvim_create_autocmd("VimLeavePre", {
  group = group,
  callback = function()
    if package.loaded["uraynus.rpc"] then
      require("uraynus.recovery").leave() -- before the engine goes
      require("uraynus.images").leave()
      require("uraynus.rpc").stop(1500)
    end
  end,
})

vim.api.nvim_create_user_command("Uraynus", function(opts)
  ensure_setup()
  require("uraynus").command(opts)
end, {
  nargs = "*",
  range = true,
  desc = "Jupyter notebooks (lazy-uraynus)",
  complete = function(arg, line)
    if line:match("^%s*Uraynus%s+%S+%s") then
      return vim.fn.getcompletion(arg, "file")
    end
    local subs = vim.tbl_keys(require("uraynus").subcommands())
    table.sort(subs)
    return vim.tbl_filter(function(s)
      return s:find(arg, 1, true) == 1
    end, subs)
  end,
})
