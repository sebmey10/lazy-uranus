-- :checkhealth uraynus. Every problem comes with its fix.
local M = {}

local ok, info, warn, err = vim.health.ok, vim.health.info, vim.health.warn, vim.health.error

local function output(cmd, cwd)
  local ran, res = pcall(function()
    return vim.system(cmd, { text = true, cwd = cwd }):wait(10000)
  end)
  return ran and res.code == 0 and vim.trim(res.stdout) or nil
end

--- An open notebook, to answer for its folder and kernel rather than for Neovim's.
local function open_notebook()
  return select(2, next(require("uraynus.notebook").bufs))
end

local function check_neovim()
  vim.health.start("Neovim")
  local version = tostring(vim.version())
  if vim.fn.has("nvim-0.11.2") == 1 then
    ok("Neovim " .. version)
  else
    err("Neovim " .. version .. " is too old", { "Update to Neovim 0.11.2 or newer" })
  end
  if pcall(vim.treesitter.language.inspect, "python") then
    ok("Treesitter knows Python (colours, and formatting skips cells with a syntax error)")
  else
    warn("no Treesitter parser for Python: code has plain colours", { "Run :TSInstall python (nvim-treesitter)" })
  end
end

---@return string? bin
local function check_engine()
  vim.health.start("Engine")
  local install = require("uraynus.install")
  local want, bin = install.version(), install.bin()
  if not bin then
    err("no engine for v" .. want, { "Run :Uraynus build. It downloads the engine, or builds it when Rust is installed." })
    return nil
  end
  local have = install.engine_version(bin)
  if have == want then
    ok(("v%s, %s"):format(have, bin))
  elseif have then
    warn(("v%s does not match the plugin (v%s): %s"):format(have, want, bin), { "Run :Uraynus build" })
  else
    err("the engine does not run: " .. bin, { "Run :Uraynus build", "If `binary` is set in the options, check that path" })
    return nil
  end
  return bin
end

local function check_kernel(bin)
  vim.health.start("Python kernel")
  local st = open_notebook()
  local dir = st and vim.fs.dirname(st.nb) or vim.fn.getcwd()
  local kernel = st and st.kernel or {}
  if kernel.display_name then
    ok(("%s uses %s%s"):format(
      vim.fs.basename(st.nb),
      kernel.display_name,
      type(kernel.python) == "string" and " (" .. kernel.python .. ")" or ""
    ))
  end

  local venv = vim.fs.find({ ".venv/pyvenv.cfg", "venv/pyvenv.cfg", ".env/pyvenv.cfg", "env/pyvenv.cfg" }, { upward = true, path = dir })[1]
  if vim.env.VIRTUAL_ENV then
    info("$VIRTUAL_ENV is set and comes first: " .. vim.env.VIRTUAL_ENV)
  elseif venv then
    info("project environment: " .. vim.fs.dirname(venv))
  else
    info("no project environment (.venv) in or above " .. dir)
  end

  local list = output({ bin, "--kernels" }, dir) or ""
  local automatic = require("uraynus.config").auto_kernel
  if list ~= "" then
    info("found from there:\n" .. list)
  elseif not automatic then
    err("no Jupyter kernel found, and `auto_kernel` is off", { "Run :Uraynus install-kernel", "Or remove `auto_kernel = false` from the options" })
  end
  if automatic then
    local has_uv, python = vim.fn.executable("uv") == 1, vim.fn.exepath("python3") ~= "" or vim.fn.exepath("python") ~= ""
    if has_uv or python then
      ok("a missing kernel is set up on the first run, with " .. (has_uv and "uv" or "pip"))
    elseif list == "" then
      err("no kernel, and no uv or Python to set one up with", { "Install uv: https://docs.astral.sh/uv/ (it brings Python along)" })
    end
  end

  local gpu = output({ bin, "--gpu" })
  if gpu and gpu ~= "none" then
    ok("GPU: " .. gpu)
  else
    info("no GPU found (`nvidia-smi`, Apple silicon): cells run on the CPU")
  end
end

local function check_display()
  vim.health.start("Display")
  if vim.o.termguicolors then
    ok("true colour")
  else
    warn("'termguicolors' is off: plots and colours look wrong", { "Add `vim.opt.termguicolors = true` to your options" })
  end
  local terminal = require("uraynus.terminal")
  local name = terminal.name == "" and "this terminal" or terminal.name
  local protocol = require("uraynus.images").protocol()
  if protocol then
    ok(("plots show as real pictures (%s, by the %s protocol)"):format(name, protocol))
  else
    info(("plots are drawn with coloured blocks: %s has no pictures that Neovim can use"):format(name))
    info('real pictures: kitty, Ghostty, foot (Neovim 0.12+). WezTerm and Windows Terminal: try `images = "sixel"`')
  end
end

local function check_folders(bin)
  vim.health.start("Folders")
  local folders = { "engine\t" .. require("uraynus.install").root() }
  vim.list_extend(folders, vim.split(bin and output({ bin, "--folders" }) or "", "\n", { trimempty = true }))
  for _, folder in ipairs(folders) do
    local what, dir = folder:match("^(.-)\t(.+)$")
    local there = dir -- or the folder it will be made in
    while not vim.uv.fs_stat(there) and there ~= vim.fs.dirname(there) do
      there = vim.fs.dirname(there)
    end
    if vim.uv.fs_access(there, "W") then
      ok(("%s: %s"):format(what, dir))
    else
      err(("%s: no permission to write in %s"):format(what, there), { "Give your user write access to it" })
    end
  end
end

local function check_other_plugins()
  vim.health.start("Other notebook plugins")
  local clean = true
  for _, cmd in ipairs(vim.api.nvim_get_autocmds({ event = { "BufReadCmd", "BufWriteCmd" }, pattern = "*.ipynb" })) do
    if cmd.group_name ~= "uraynus" then
      clean = false
      err(("another plugin also handles %s for *.ipynb (%s)"):format(cmd.event, cmd.group_name or cmd.desc or "no name"), { "Keep only one of them: jupytext.nvim does this, for example" })
    end
  end
  for name, file in pairs({
    ["molten-nvim"] = "rplugin/python3/molten",
    ["jupynium.nvim"] = "lua/jupynium",
    ["NotebookNavigator.nvim"] = "lua/notebook-navigator",
  }) do
    if vim.api.nvim_get_runtime_file(file, false)[1] then
      clean = false
      warn(name .. " is installed: it runs cells in a kernel of its own", { "Use only one of the two in a notebook" })
    end
  end
  if clean then
    ok("none in the way")
  end
end

function M.check()
  check_neovim()
  local bin = check_engine()
  if bin then
    check_kernel(bin)
  end
  check_display()
  check_folders(bin)
  check_other_plugins()
end

return M
