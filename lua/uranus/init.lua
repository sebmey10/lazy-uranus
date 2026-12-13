-- lazy-uranus: Jupyter notebooks in Neovim / LazyVim, powered by a Rust engine.
local M = {}

M._setup_done = false

---@param opts? uranus.Config
function M.setup(opts)
  require("uranus.config").setup(opts)
  require("uranus.ui").setup_highlights()
  require("uranus.lsp").setup()
  require("uranus.toolbar").setup_statusline()
  M._setup_done = true
end

--- Create a new notebook and open it.
---@param path? string
function M.new(path)
  local function open(p)
    if not p or p == "" then
      return
    end
    if not p:match("%.ipynb$") then
      p = p .. ".ipynb"
    end
    if vim.loop.fs_stat(p) then
      vim.cmd.edit(vim.fn.fnameescape(p))
      return
    end
    vim.cmd.edit(vim.fn.fnameescape(p))
    vim.cmd.write()
    local buf = vim.api.nvim_get_current_buf()
    if vim.b[buf].uranus then
      vim.api.nvim_win_set_cursor(0, { math.min(2, vim.api.nvim_buf_line_count(buf)), 0 })
    end
  end
  if path then
    return open(path)
  end
  local n, name = 0, "Untitled.ipynb"
  while vim.loop.fs_stat(name) do
    n = n + 1
    name = ("Untitled%d.ipynb"):format(n)
  end
  vim.ui.input({ prompt = "New notebook: ", default = name, completion = "file" }, open)
end

--- Statusline component (used by the lualine integration in lazy.lua).
function M.status()
  return require("uranus.notebook").status()
end

function M.is_notebook(buf)
  return require("uranus.notebook").bufs[buf or vim.api.nvim_get_current_buf()] ~= nil
end

M.commands = {
  new = function(args)
    M.new(args[1])
  end,
  run = function()
    require("uranus.notebook").run("cell")
  end,
  ["run-all"] = function()
    require("uranus.notebook").run("all")
  end,
  ["run-above"] = function()
    require("uranus.notebook").run("above")
  end,
  ["run-below"] = function()
    require("uranus.notebook").run("below")
  end,
  interrupt = function()
    require("uranus.notebook").interrupt()
  end,
  restart = function()
    require("uranus.notebook").restart(false)
  end,
  ["restart-run-all"] = function()
    require("uranus.notebook").restart(true)
  end,
  kernel = function()
    require("uranus.notebook").select_kernel()
  end,
  clear = function()
    require("uranus.notebook").clear(true)
  end,
  outline = function()
    require("uranus.notebook").goto_heading()
  end,
  ["fold-output"] = function()
    require("uranus.notebook").toggle_output()
  end,
  output = function()
    require("uranus.notebook").open_output()
  end,
  inspect = function()
    require("uranus.notebook").inspect()
  end,
  export = function(args)
    require("uranus.notebook").export(args[1])
  end,
  ["install-kernel"] = function()
    require("uranus.install").install_kernel()
  end,
  ["build"] = function()
    require("uranus.rpc").stop()
    require("uranus.install").build()
  end,
  health = function()
    vim.cmd("checkhealth uranus")
  end,
}

function M.command(opts)
  local args = opts.fargs
  local sub = table.remove(args, 1) or "new"
  local fn = M.commands[sub]
  if not fn then
    vim.notify("lazy-uranus: unknown command '" .. sub .. "'", vim.log.levels.ERROR)
    return
  end
  fn(args)
end

return M
