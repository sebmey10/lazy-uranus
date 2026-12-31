-- Finding, downloading and building the `uraynus` engine.
--
-- An engine lives in `bin/` (downloaded) or `target/release/` (built here). Only one that
-- runs on this machine and has the plugin's own version is used; of two, the newer file.
-- When there is none: download the prebuilt one, else build it with cargo.
local M = {}

local uv = vim.uv
local is_win = vim.fn.has("win32") == 1
local exe = is_win and "uraynus.exe" or "uraynus"

--- Machines with a prebuilt engine. Kept equal to .github/workflows/release.yml by
--- tests/install.lua.
M.targets = {
  "linux-x86_64",
  "linux-aarch64",
  "macos-x86_64",
  "macos-aarch64",
  "windows-x86_64",
}

function M.root()
  return vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))
end

--- The plugin's version (Cargo.toml), which the engine must have too.
function M.version()
  local f = assert(io.open(M.root() .. "/Cargo.toml", "r"))
  local text = f:read("*a")
  f:close()
  return text:match('\nversion%s*=%s*"([^"]+)"')
end

-- ─────────────────────────── finding ───────────────────────────

local checked = {} ---@type table<string, string|false> path + stamp → version

--- Version of an engine file, or nil when it doesn't run here (cut short, wrong
--- platform, folder mounted noexec, ...).
---@return string?
function M.engine_version(path)
  local stat = uv.fs_stat(path)
  if not stat then
    return nil
  end
  local key = ("%s:%d.%d:%d"):format(path, stat.mtime.sec, stat.mtime.nsec, stat.size)
  if checked[key] == nil then
    local ok, res = pcall(function()
      return vim.system({ path, "--version" }, { text = true }):wait(5000)
    end)
    checked[key] = ok and res.code == 0 and res.stdout:match("^uraynus (%S+)") or false
  end
  return checked[key] or nil
end

local function candidates()
  local root = M.root()
  local found = {}
  for _, p in ipairs({ root .. "/bin/" .. exe, root .. "/target/release/" .. exe }) do
    local stat = uv.fs_stat(p)
    if stat then
      table.insert(found, { path = p, time = stat.mtime.sec + stat.mtime.nsec / 1e9 })
    end
  end
  table.sort(found, function(a, b)
    return a.time > b.time
  end)
  local on_path = vim.fn.exepath("uraynus")
  if on_path ~= "" then
    table.insert(found, { path = on_path })
  end
  return found
end

--- Set after an install failed: an engine of another version is better than none.
local accept_any_version = false

--- Path of the engine to run, or nil when it has to be installed first.
---@return string?
function M.bin()
  local custom = require("uraynus.config").binary
  if custom then
    custom = vim.fn.expand(custom)
    return uv.fs_stat(custom) and custom or nil
  end
  local want, other = M.version(), nil
  for _, c in ipairs(candidates()) do
    local version = M.engine_version(c.path)
    if version == want then
      return c.path
    end
    other = other or (version and c.path)
  end
  return accept_any_version and other or nil
end

-- ─────────────────────────── installing ───────────────────────────
-- These run in a coroutine, so Neovim stays responsive while a command works.

local function resume(co, ...)
  local ok, err = coroutine.resume(co, ...)
  if not ok then
    error(debug.traceback(co, err), 0)
  end
end

--- Run a command without blocking. A command that can't start counts as a failed one.
---@return vim.SystemCompleted
local function run(cmd, opts)
  local co = coroutine.running()
  local ok, err = pcall(vim.system, cmd, opts or {}, vim.schedule_wrap(function(res)
    resume(co, res)
  end))
  if not ok then
    return { code = -1, signal = 0, stdout = "", stderr = tostring(err) }
  end
  return coroutine.yield()
end

--- `owner/name` on GitHub, from the clone itself: the repository was renamed once, and
--- people install forks.
local function repo()
  local res = run({ "git", "-C", M.root(), "remote", "get-url", "origin" }, { text = true })
  local name = res.code == 0 and res.stdout:match("github%.com[:/]+([%w_.-]+/[%w_.-]+)")
  return (name or "sebmey10/lazy-uraynus"):gsub("%.git$", "")
end

--- Folder of the prebuilt engines for a version.
function M.release_url(version)
  return ("https://github.com/%s/releases/download/v%s/"):format(repo(), version)
end

--- Release file for this machine, e.g. `uraynus-linux-x86_64`, or nil when none is built.
---@param sys? {sysname: string, machine: string}
---@return string? name, string target
function M.asset(sys)
  sys = sys or uv.os_uname()
  local os, arch = sys.sysname:lower(), sys.machine:lower()
  os = os == "darwin" and "macos" or (os:find("windows") or os:find("mingw")) and "windows" or os
  arch = ({ amd64 = "x86_64", x64 = "x86_64", arm64 = "aarch64" })[arch] or arch
  local target = os .. "-" .. arch
  if target == "windows-aarch64" then
    target = "windows-x86_64" -- Windows on Arm runs it through emulation
  end
  if not vim.tbl_contains(M.targets, target) then
    return nil, target
  end
  return ("uraynus-%s%s"):format(target, os == "windows" and ".exe" or ""), target
end

--- Move a file that a running Neovim still uses out of the way: Windows can't overwrite a
--- running program, but it can rename it. The leftover goes at the next install.
---@return fun() put_back for when nothing new came in its place
local function set_aside(path)
  local fd, _, code = uv.fs_open(path, "r+", 0)
  if fd then
    uv.fs_close(fd)
  elseif code ~= "ENOENT" then
    local old = ("%s.%d.old"):format(path, uv.hrtime())
    uv.fs_rename(path, old)
    return function()
      if not uv.fs_stat(path) then
        uv.fs_rename(old, path)
      end
    end
  end
  return function() end
end

local function remove_leftovers()
  local root = M.root()
  for _, dir in ipairs({ root .. "/bin", root .. "/target/release", root .. "/target/release/deps" }) do
    for name in vim.fs.dir(dir) do
      if name:match("^uraynus.*%.old$") or name:match("^uraynus.*%.part$") then
        uv.fs_unlink(dir .. "/" .. name) -- fails, harmlessly, while it is still in use
      end
    end
  end
end

local function curl(args)
  local cmd = { "curl", "-fsSL", "--retry", "2", "--connect-timeout", "15", "--speed-limit", "1000", "--speed-time", "30" }
  local res = run(vim.list_extend(cmd, args))
  if res.code == 0 then
    return res.stdout
  end
  if res.stderr:find("error: 404", 1, true) then
    return nil, "not published"
  end
  return nil, vim.trim(res.stderr):match("curl: %(%d+%) ([^\n]+)") or vim.trim(res.stderr)
end

--- SHA-256 of a file (vim.fn.sha256 can't read binary data before Neovim 0.12).
local function sha256(path)
  local cmd = is_win and { "certutil", "-hashfile", path, "SHA256" }
    or vim.fn.executable("sha256sum") == 1 and { "sha256sum", path }
    or { "shasum", "-a", "256", path }
  local res = run(cmd, { text = true })
  return res.code == 0 and res.stdout:match("%f[%x]" .. ("%x"):rep(64) .. "%f[%X]") or nil
end

--- Download the prebuilt engine and put it in place once its checksum is right.
---@return boolean ok, string? reason, string? fix
local function download(progress)
  local version = M.version()
  local asset, target = M.asset()
  if not asset then
    return false, "there is no prebuilt engine for " .. target
  elseif vim.fn.executable("curl") == 0 then
    return false, "`curl` is not installed"
  end
  progress("Downloading the notebook engine")
  local url = M.release_url(version) .. asset
  local sum, err = curl({ url .. ".sha256" })
  if err == "not published" then
    return false, ("no prebuilt engine is published for v%s"):format(version)
  elseif err then
    return false, err, "Check your connection"
  end
  local dest = M.root() .. "/bin/" .. exe
  local part = ("%s.%d.part"):format(dest, uv.os_getpid())
  vim.fn.mkdir(vim.fs.dirname(dest), "p")
  local _
  _, err = curl({ "-o", part, url })
  if err then
    uv.fs_unlink(part)
    return false, err, "Check your connection"
  end
  local have = sha256(part)
  if not have or have ~= sum:match("^%x+") then
    uv.fs_unlink(part)
    return false, "the downloaded file is damaged (wrong checksum)"
  end
  uv.fs_chmod(part, 493) -- 0755
  local put_back = is_win and set_aside(dest)
  local ok, rename_err = uv.fs_rename(part, dest)
  if not ok then
    uv.fs_unlink(part)
    if put_back then
      put_back()
    end
    return false, rename_err
  end
  if M.engine_version(dest) ~= version then
    uv.fs_unlink(dest)
    return false, "the downloaded engine does not run here (is the folder mounted noexec?)"
  end
  return true
end

--- cargo, also when rustup was installed after Neovim started and isn't on its PATH yet.
local function find_cargo()
  local home = (vim.env.CARGO_HOME or vim.fs.joinpath(uv.os_homedir(), ".cargo")) .. "/bin/cargo"
  local cargo = vim.fn.exepath("cargo")
  return cargo ~= "" and cargo or vim.fn.exepath(home) ~= "" and vim.fn.exepath(home) or nil
end

--- What to do about a failed cargo build, for the failures a user can fix.
local function cargo_advice(log)
  if log:find("edition2024") or log:find("in this position are unstable") or log:find("requires rustc") or log:find("is not supported by the following package") then
    return "this Rust is too old", "Update it with `rustup update` (or install it from https://rustup.rs)"
  elseif log:find("link.exe` not found", 1, true) then
    return "the C++ build tools are missing", "Install them with `winget install Microsoft.VisualStudio.2022.BuildTools` (C++ workload)"
  elseif log:find("linker `[^`]+` not found") then
    return "a C compiler is missing", vim.fn.has("mac") == 1 and "Run `xcode-select --install`" or "Install gcc (Debian/Ubuntu: `sudo apt install build-essential`)"
  elseif log:find("failed to download") or log:find("Could not resolve host", 1, true) or log:find("spurious network error", 1, true) then
    return "cargo could not reach crates.io", "Check your connection"
  end
end

---@return boolean ok, string? reason, string? fix
local function build(progress)
  local cargo = find_cargo()
  if not cargo then
    return false, "Rust is not installed", "Install Rust from https://rustup.rs"
  end
  local doing = "Building the notebook engine with cargo (about a minute)"
  progress(doing)
  local out = M.root() .. "/target/release/"
  local put_back = is_win and { set_aside(out .. exe), set_aside(out .. "deps/" .. exe) } or {}
  local log = {}
  local res = run({ cargo, "build", "--release", "--locked" }, {
    cwd = M.root(),
    env = { CARGO_TERM_PROGRESS_WHEN = "always", CARGO_TERM_PROGRESS_WIDTH = "80", CARGO_TERM_COLOR = "never" },
    stderr = function(_, data)
      if data then
        table.insert(log, data)
        local done, total = data:match("(%d+)/(%d+)")
        if done then
          vim.schedule_wrap(progress)(doing, tonumber(done) / tonumber(total))
        end
      end
    end,
  })
  if res.code == 0 and M.engine_version(out .. exe) == M.version() then
    return true
  end
  for _, restore in ipairs(put_back) do
    restore()
  end
  local text = table.concat(log) .. (res.stderr or "")
  local reason, fix = cargo_advice(text)
  if reason then
    return false, reason, fix
  end
  local file = vim.fs.joinpath(vim.fn.stdpath("log"), "uraynus-build.log")
  vim.fn.mkdir(vim.fs.dirname(file), "p")
  vim.fn.writefile(vim.split(text:gsub("[^\n]*\r", ""), "\n"), file)
  return false, text:match("\n?(error[^\n]*)") or ("cargo exited with code " .. res.code), "See " .. file
end

--- Was the engine ever built on this machine?
function M.built_here()
  return uv.fs_stat(M.root() .. "/target/release") ~= nil
end

---@return boolean ok, string? message what failed and what to do about it
local function get_engine(progress)
  remove_leftovers()
  local ok, no_build, no_download, build_fix, connection
  -- Whoever built the engine here before is working on it, or has no prebuilt one:
  -- cargo only recompiles what changed.
  local build_first = M.built_here() and find_cargo()
  if build_first then
    ok, no_build, build_fix = build(progress)
  end
  if not ok then
    ok, no_download, connection = download(progress)
  end
  if not ok and not build_first then
    ok, no_build, build_fix = build(progress)
  end
  if ok then
    return true
  end
  return false,
    ("Could not get the notebook engine.\nDownload: %s.\nBuild: %s.\n%s, then run :Uraynus build."):format(
      no_download,
      no_build,
      connection or build_fix
    )
end

local waiting ---@type fun(ok: boolean, message?: string)[]? callers of the install in progress

--- Get the engine for this version, without blocking. One install runs at a time; later
--- callers wait for its result.
---@param progress fun(text: string, done?: number) `done` is a fraction, when known
---@param cb fun(ok: boolean, message?: string)
function M.install(progress, cb)
  if waiting then
    table.insert(waiting, cb)
    return
  end
  waiting = { cb }
  resume(coroutine.create(function()
    local finished, ok, message = pcall(get_engine, progress)
    if not finished then
      ok, message = false, ok
    end
    accept_any_version = not ok
    local callers = waiting
    waiting = nil
    for _, done in ipairs(callers) do
      done(ok, message)
    end
  end))
end

local unread = {} ---@type table<integer, boolean> notebook buffers waiting for the engine

--- Tell how the install goes: in the notebooks that wait for it, else as a notification.
local function report(text, level)
  local shown = false
  for buf in pairs(unread) do
    if vim.api.nvim_buf_is_valid(buf) then
      local lines = { "" }
      for line in vim.gsplit(text, "\n") do
        table.insert(lines, "  " .. line)
      end
      vim.bo[buf].modifiable = true
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.bo[buf].modifiable, vim.bo[buf].modified = false, false
      shown = true
    end
  end
  if not shown then
    vim.notify(text, level or vim.log.levels.INFO, { title = "lazy-uraynus", id = "uraynus.install" })
  end
end

--- Read the notebooks that waited for the engine.
local function read_waiting()
  local bufs = unread
  unread = {}
  for buf in pairs(bufs) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.bo[buf].buftype, vim.bo[buf].modifiable = "", true
      vim.api.nvim_buf_call(buf, function()
        vim.cmd("silent edit!")
      end)
    end
  end
end

--- Get the engine and say how it goes (`:Uraynus build`).
function M.build()
  local percent
  M.install(function(text, done)
    -- a notification can only be updated in place by snacks.nvim: elsewhere, no percentages
    local now = done and math.floor(done * 20) * 5
    if not done then
      report(text .. "…")
    elseif now ~= percent and (next(unread) or package.loaded["snacks.notifier"]) then
      percent = now
      report(("%s %d%%"):format(text, now))
    end
  end, function(ok, message)
    if not ok and M.bin() then
      require("uraynus.ui").notify(message .. "\nUntil then the engine from before the update is used.", "WARN")
    elseif not ok then
      report(message, vim.log.levels.ERROR)
      return
    elseif not next(unread) then
      report("Notebook engine ready")
    end
    read_waiting()
  end)
end

--- Open a notebook as soon as there is an engine to read it with. Until then its buffer
--- shows what happens, and can't be written: that would replace the notebook.
function M.read_when_ready(buf)
  unread[buf] = true
  vim.bo[buf].buftype = "nowrite"
  if require("uraynus.config").auto_install then
    M.build()
  else
    report("The notebook engine is not installed.\nRun :Uraynus build to get it.")
  end
end

--- Install ipykernel into the project's venv (or the python on PATH), in a terminal.
--- Only needed with `auto_kernel = false`.
function M.install_kernel()
  local venv = vim.env.VIRTUAL_ENV
  for _, name in ipairs({ ".venv", "venv" }) do
    local cfg = vim.fs.find(name .. "/pyvenv.cfg", { upward = true, path = vim.fn.getcwd() })[1]
    venv = cfg and vim.fs.dirname(cfg) or venv
  end
  local python = venv and venv .. (is_win and "/Scripts/python.exe" or "/bin/python")
    or vim.fn.exepath("python3") ~= "" and "python3"
    or "python"
  local cmd = venv and vim.fn.executable("uv") == 1 and { "uv", "pip", "install", "--python", python, "ipykernel" }
    or { python, "-m", "pip", "install", "ipykernel" }
  vim.cmd("botright 12new")
  vim.fn.jobstart(cmd, { term = true })
end

return M
