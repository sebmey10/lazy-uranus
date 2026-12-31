-- Zero-setup kernels: ipykernel installed into a bare project venv, `uv sync` for a uv
-- project, lazy-uraynus' own environment when there is no Python kernel at all, GPU
-- awareness, and the kernel's whole process group going away on close.
-- Needs `uv` and network access (it installs ipykernel from PyPI).
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)

local uv_bin = vim.fn.exepath("uv")
if uv_bin == "" then
  print("SKIP auto_env: uv not installed")
  print("ALL PASSED")
  vim.cmd("qa!")
  return
end

-- A clean world: our own data dir, and a PATH with only uv, a fake nvidia-smi and the
-- system tools, so no Python kernel is found by accident.
local is_win = vim.fn.has("win32") == 1
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp .. "/bin", "p")
tmp = vim.fs.normalize(vim.uv.fs_realpath(tmp))
local bin = tmp .. "/bin"
if is_win then
  vim.uv.fs_copyfile(uv_bin, bin .. "/uv.exe")
  vim.env.PATH = bin .. ";" .. vim.env.SystemRoot .. "\\System32"
else
  vim.uv.fs_symlink(uv_bin, bin .. "/uv")
  vim.fn.writefile({ "#!/bin/sh", "echo 'NVIDIA GeForce RTX 4070, 12282'" }, bin .. "/nvidia-smi")
  vim.fn.setfperm(bin .. "/nvidia-smi", "rwxr-xr-x")
  vim.env.PATH = bin .. ":/usr/bin:/bin"
end
vim.env.XDG_DATA_HOME = tmp .. "/data"
vim.env.VIRTUAL_ENV = nil
vim.env.CONDA_PREFIX = nil
vim.env.JUPYTER_PATH = nil
vim.env.TF_FORCE_GPU_ALLOW_GROWTH = nil

vim.cmd("runtime plugin/uraynus.lua")
require("uraynus").setup({})
local nb = require("uraynus.notebook")

local failures = 0
local function check(cond, msg)
  print((cond and "ok   " or "FAIL ") .. msg)
  if not cond then
    failures = failures + 1
  end
end

local function sh(cmd, cwd)
  local r = vim.system(cmd, { cwd = cwd, text = true }):wait()
  assert(r.code == 0, table.concat(cmd, " ") .. ": " .. (r.stderr or ""))
end

--- Open `dir/name.ipynb`, run one cell, return its output text.
local function run_in(dir, name, code)
  vim.cmd.edit(dir .. "/" .. name .. ".ipynb")
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# %%", code })
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  nb.run("cell")
  local function cell()
    return nb.bufs[buf].cells[nb.layout(buf)[1].id] or {}
  end
  -- first runs install packages: give them time
  local done = vim.wait(300000, function()
    local s = cell().state
    return s == "done" or s == "error"
  end, 100)
  return done and (vim.inspect(cell().rendered):gsub("\\\\", "/")) or "", buf
end

-- 1. A project venv without ipykernel: it gets ipykernel and is used.
local proj = tmp .. "/proj"
vim.fn.mkdir(proj, "p")
sh({ "uv", "venv", "-q", ".venv" }, proj)
local out, buf = run_in(proj, "a", "import sys, os; print(sys.prefix); print(os.environ.get('TF_FORCE_GPU_ALLOW_GROWTH'))")
check(out:find(proj .. "/.venv", 1, true) ~= nil, "bare project venv got ipykernel and runs the kernel")
check(out:find("true", 1, true) ~= nil, "kernel env lets GPU memory grow as needed")
if not is_win then -- where a script can't stand in for a program
  check((require("uraynus.kernel").status(buf)):find("GPU", 1, true) ~= nil, "status shows the GPU")
end

-- 2. Closing the notebook stops the kernel and everything it started.
out = run_in(proj, "b", "import subprocess, sys; print('pid', subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(300)']).pid)")
local pid = tonumber(out:match("pid (%d+)"))
check(pid ~= nil, "child process started from a cell")
vim.cmd("bwipeout!")
local function alive(p)
  local status = io.open("/proc/" .. p .. "/status")
  if not status then
    return vim.uv.kill(p, 0) == 0
  end
  local s = status:read("*a")
  status:close()
  return not s:find("State:%s+Z")
end
check(pid and vim.wait(10000, function() return not alive(pid) end, 100), "kernel's child is gone after close")

-- 3. A uv project with no venv yet: `uv sync` creates it, then ipykernel.
local uvp = tmp .. "/uvproj"
vim.fn.mkdir(uvp .. "/notebooks", "p")
vim.fn.writefile({ "[project]", 'name = "demo"', 'version = "0.1.0"', 'requires-python = ">=3.9"', "dependencies = []" }, uvp .. "/pyproject.toml")
sh({ "uv", "lock", "-q" }, uvp)
out = run_in(uvp .. "/notebooks", "c", "import sys; print(sys.prefix)")
check(out:find(uvp .. "/.venv", 1, true) ~= nil, "uv project synced and its venv runs the kernel")

-- 4. No Python kernel anywhere: lazy-uraynus' own environment, ready for data work.
local kernels = vim.fn.systemlist({ require("uraynus.install").bin(), "--kernels" })
local has_python = false
for _, l in ipairs(kernels) do
  has_python = has_python or l:find("python") ~= nil
end
if has_python then
  print("SKIP managed env: this machine already has a Python kernel")
else
  local plain = tmp .. "/plain"
  vim.fn.mkdir(plain, "p")
  out = run_in(plain, "d", "import sys, numpy, matplotlib.pyplot as plt; print(sys.prefix); plt.plot([1, 3, 2]); plt.show()")
  check(out:find("/lazy-uraynus/python", 1, true) ~= nil, "own environment created and used (numpy available)")
  check(out:find(".png", 1, true) ~= nil, "matplotlib plot shows inline with no setup")
end

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
vim.cmd(failures == 0 and "qa!" or "cq!")
