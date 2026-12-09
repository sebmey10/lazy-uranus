-- Locating, downloading or building the `uranus` engine binary.
local M = {}

local uv = vim.uv or vim.loop
local is_win = vim.fn.has("win32") == 1
local exe = is_win and "uranus.exe" or "uranus"

M.repo = "sebmey10/lazy-uranus"

function M.root()
  local src = debug.getinfo(1, "S").source:sub(2)
  return vim.fn.fnamemodify(src, ":p:h:h:h")
end

function M.version()
  local f = io.open(M.root() .. "/Cargo.toml", "r")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  return text:match('\nversion%s*=%s*"([^"]+)"')
end

local function exists(p)
  return p and uv.fs_stat(p) ~= nil
end

--- Path of the engine, or nil.
function M.bin()
  local cfg = require("uranus.config")
  if cfg.binary then
    return exists(vim.fn.expand(cfg.binary)) and vim.fn.expand(cfg.binary) or nil
  end
  local root = M.root()
  for _, p in ipairs({ root .. "/bin/" .. exe, root .. "/target/release/" .. exe }) do
    if exists(p) then
      return p
    end
  end
  local onpath = vim.fn.exepath("uranus")
  return onpath ~= "" and onpath or nil
end

--- Release asset name for this machine, e.g. uranus-linux-x86_64
function M.asset()
  local u = uv.os_uname()
  local os = u.sysname:lower()
  local arch = u.machine:lower()
  if arch == "amd64" or arch == "x64" then
    arch = "x86_64"
  elseif arch == "arm64" then
    arch = "aarch64"
  end
  if os:find("darwin") then
    os = "macos"
  elseif os:find("windows") or is_win then
    os = "windows"
  elseif os:find("linux") then
    os = "linux"
  end
  return ("uranus-%s-%s%s"):format(os, arch, os == "windows" and ".exe" or "")
end

--- Shell steps to get a binary: try the prebuilt release, then cargo.
function M.steps()
  local root = M.root()
  local version = M.version() or "0.0.0"
  local steps = {}
  local url = ("https://github.com/%s/releases/download/v%s/%s"):format(M.repo, version, M.asset())
  local dest = root .. "/bin/" .. exe
  if vim.fn.executable("curl") == 1 then
    table.insert(steps, {
      name = "download prebuilt engine v" .. version,
      cmd = { "curl", "-fsSL", "--create-dirs", "-o", dest, url },
      after = function()
        if not is_win then
          uv.fs_chmod(dest, tonumber("755", 8))
        end
      end,
      cleanup = function()
        os.remove(dest)
      end,
    })
  end
  if vim.fn.executable("cargo") == 1 then
    table.insert(steps, {
      name = "build engine with cargo (first build takes ~1 min)",
      cmd = { "cargo", "build", "--release", "--manifest-path", root .. "/Cargo.toml" },
    })
  end
  return steps
end

local function verify(bin)
  if not bin then
    return false
  end
  local out = vim.fn.system({ bin, "--version" })
  return vim.v.shell_error == 0 and out:match("uranus") ~= nil
end

--- Blocking install, used by lazy.nvim's build.lua.
function M.build_sync()
  for _, step in ipairs(M.steps()) do
    print("lazy-uranus: " .. step.name)
    local out = vim.fn.system(step.cmd)
    if vim.v.shell_error == 0 then
      if step.after then
        step.after()
      end
      if verify(M.bin()) then
        print("lazy-uranus: engine ready → " .. M.bin())
        return true
      end
    end
    if step.cleanup then
      step.cleanup()
    end
    print(("lazy-uranus: %s failed\n%s"):format(step.name, out))
  end
  error("lazy-uranus: could not get the engine. Install Rust (https://rustup.rs) and run :Lazy build lazy-uranus")
end

--- Async install with notifications; calls cb(ok) when done.
function M.build(cb)
  local steps = M.steps()
  if #steps == 0 then
    vim.notify("lazy-uranus: need `curl` or `cargo` to install the engine", vim.log.levels.ERROR)
    return cb and cb(false)
  end
  local i = 0
  local function run_next()
    i = i + 1
    local step = steps[i]
    if not step then
      vim.notify("lazy-uranus: could not install the engine. Install Rust (https://rustup.rs) and run :Lazy build lazy-uranus", vim.log.levels.ERROR)
      return cb and cb(false)
    end
    vim.notify("lazy-uranus: " .. step.name .. " …", vim.log.levels.INFO)
    local errs = {}
    vim.fn.jobstart(step.cmd, {
      stderr_buffered = true,
      on_stderr = function(_, d)
        errs = d or {}
      end,
      on_exit = function(_, code)
        vim.schedule(function()
          if code == 0 then
            if step.after then
              step.after()
            end
            if verify(M.bin()) then
              vim.notify("lazy-uranus: engine ready", vim.log.levels.INFO)
              return cb and cb(true)
            end
          end
          if step.cleanup then
            step.cleanup()
          end
          if i < #steps then
            run_next()
          else
            vim.notify("lazy-uranus: " .. step.name .. " failed:\n" .. table.concat(errs, "\n"), vim.log.levels.ERROR)
            return cb and cb(false)
          end
        end)
      end,
    })
  end
  run_next()
end

--- Install ipykernel into the project's venv (or the python on PATH), in a terminal.
function M.install_kernel()
  local cwd = vim.fn.getcwd()
  local venv
  for _, name in ipairs({ ".venv", "venv" }) do
    local d = vim.fs.find(name, { upward = true, path = cwd, type = "directory" })[1]
    if d and exists(d .. "/pyvenv.cfg") then
      venv = d
      break
    end
  end
  venv = venv or vim.env.VIRTUAL_ENV
  local cmd
  if venv and vim.fn.executable("uv") == 1 then
    cmd = { "uv", "pip", "install", "--python", venv, "ipykernel" }
  elseif venv then
    local py = venv .. (is_win and "/Scripts/python.exe" or "/bin/python")
    cmd = { py, "-m", "pip", "install", "ipykernel" }
  else
    local py = vim.fn.exepath("python3") ~= "" and "python3" or "python"
    cmd = { py, "-m", "pip", "install", "--user", "ipykernel" }
  end
  vim.notify("lazy-uranus: " .. table.concat(cmd, " "), vim.log.levels.INFO)
  local ok, snacks = pcall(require, "snacks")
  if ok and snacks.terminal then
    snacks.terminal.open(cmd, { interactive = false, win = { position = "bottom", height = 0.3 } })
  else
    vim.cmd("botright 12split")
    vim.fn.termopen(cmd)
  end
end

return M
