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

--- A name that isn't taken: Untitled.ipynb, Untitled1.ipynb, …
local function untitled(dir)
  local n, path = 0, vim.fs.joinpath(dir, "Untitled.ipynb")
  while vim.uv.fs_stat(path) do
    n = n + 1
    path = vim.fs.joinpath(dir, ("Untitled%d.ipynb"):format(n))
  end
  return path
end

--- Create a new notebook and open it, ready to type. One that exists is opened.
---@param path? string a file, or the folder it goes in
function M.new(path)
  if not path or path == "" then
    local propose = vim.fn.fnamemodify(untitled(vim.fn.getcwd()), ":t")
    vim.ui.input({ prompt = "New notebook: ", default = propose, completion = "file" }, function(name)
      if name and name ~= "" then
        M.new(name)
      end
    end)
    return
  end
  path = vim.fn.fnamemodify(path, ":p")
  if vim.fn.isdirectory(path) == 1 or path:find("[/\\]$") then
    path = untitled(path)
  elseif not path:find("%.ipynb$") then
    path = path .. ".ipynb"
  end
  local exists = vim.uv.fs_stat(path)
  local ok, err = pcall(vim.cmd.edit, vim.fn.fnameescape(path))
  if not ok then
    -- E37: the buffer here has changes and 'hidden' is off
    return require("uraynus.ui").notify(tostring(err):gsub("^.-(E%d+:)", "%1"), "ERROR")
  end
  if not exists and M.is_notebook() then
    vim.cmd.write()
    vim.api.nvim_win_set_cursor(0, { 2, 0 }) -- the first line of the first cell
    vim.cmd.startinsert()
  end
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
  local name, arg = opts.args:match("^(%S+)%s*(.-)%s*$")
  local fn = M.subcommands()[name or "new"]
  if not fn then
    require("uraynus.ui").notify(("There is no :Uraynus %s"):format(name), "ERROR")
    return
  end
  if opts.range > 0 then -- from visual mode: do it with the selection
    vim.cmd("normal! gv")
  end
  require("uraynus.keys").guard(fn, arg ~= "" and arg or nil)
end

return M
