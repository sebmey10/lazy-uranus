-- lazy-uraynus: Jupyter notebooks in Neovim / LazyVim, powered by a Rust engine.
local M = {}

M._setup_done = false

---@param opts? uraynus.Config
function M.setup(opts)
  require("uraynus.config").setup(opts)
  require("uraynus.ui").setup_highlights()
  require("uraynus.lsp").setup()
  require("uraynus.toolbar").setup_statusline()
  require("uraynus.terminal").setup(function()
    require("uraynus.images").reset()
    require("uraynus.rpc").configure()
    require("uraynus.view").reset_all()
  end)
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
    if vim.uv.fs_stat(p) then
      vim.cmd.edit(vim.fn.fnameescape(p))
      return
    end
    vim.cmd.edit(vim.fn.fnameescape(p))
    vim.cmd.write()
    if M.is_notebook() then
      vim.api.nvim_win_set_cursor(0, { 2, 0 }) -- the first line of the first cell
    end
  end
  if path then
    return open(path)
  end
  local n, name = 0, "Untitled.ipynb"
  while vim.uv.fs_stat(name) do
    n = n + 1
    name = ("Untitled%d.ipynb"):format(n)
  end
  vim.ui.input({ prompt = "New notebook: ", default = name, completion = "file" }, open)
end

--- Kernel status for a statusline.
function M.status()
  return require("uraynus.kernel").status()
end

function M.is_notebook(buf)
  return require("uraynus.notebook").bufs[buf or vim.api.nvim_get_current_buf()] ~= nil
end

--- `:Uraynus` subcommands that aren't about a cell or kernel (those are in actions.lua).
local commands = {
  new = function(path)
    M.new(path)
  end,
  ["install-kernel"] = function()
    require("uraynus.install").install_kernel()
  end,
  build = function()
    require("uraynus.rpc").stop()
    require("uraynus.install").build()
  end,
  health = function()
    vim.cmd("checkhealth uraynus")
  end,
}

--- All subcommands by name.
---@return table<string, fun(arg?: string)>
function M.subcommands()
  local all = vim.tbl_extend("force", {}, commands)
  for _, command in ipairs(require("uraynus.actions").commands) do
    if command.name then
      all[command.name] = command.fn
    end
  end
  return all
end

function M.command(opts)
  local name = opts.fargs[1] or "new"
  local fn = M.subcommands()[name]
  if not fn then
    require("uraynus.ui").notify(("There is no :Uraynus %s"):format(name), "ERROR")
    return
  end
  fn(opts.fargs[2])
end

return M
