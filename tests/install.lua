-- Getting the engine: which file is used, download + checksum, cargo fallback, messages.
-- Works on a copy of the plugin, with a tiny web server in place of GitHub and a fake cargo.
-- Needs the engine built once (`cargo build --release`) and curl.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local uv = vim.uv
local is_win = vim.fn.has("win32") == 1
local exe = is_win and "uraynus.exe" or "uraynus"

local failures = 0
local function check(cond, msg)
  print((cond and "ok   " or "FAIL ") .. msg)
  if not cond then
    failures = failures + 1
  end
end

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end
local function write(path, text, seconds_old)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
  uv.fs_chmod(path, 493)
  if seconds_old then
    uv.fs_utime(path, os.time() - seconds_old, os.time() - seconds_old)
  end
end

-- 1. The release workflow builds exactly what the plugin asks for.
vim.opt.rtp:prepend(root)
local real = dofile(root .. "/lua/uraynus/install.lua")
local built = {}
for name in read(root .. "/.github/workflows/release.yml"):gmatch("asset: (uraynus%-[%w_.-]+)") do
  table.insert(built, name)
end
local wanted = {}
for _, t in ipairs(real.targets) do
  table.insert(wanted, "uraynus-" .. t .. (t:find("windows") and ".exe" or ""))
end
table.sort(built)
table.sort(wanted)
check(vim.deep_equal(built, wanted), "release.yml builds: " .. table.concat(built, " "))
check(real.asset({ sysname = "Darwin", machine = "arm64" }) == "uraynus-macos-aarch64", "asset name on a Mac")
check(real.asset({ sysname = "Windows_NT", machine = "x86_64" }) == "uraynus-windows-x86_64.exe", "asset name on Windows")
check(real.asset({ sysname = "FreeBSD", machine = "amd64" }) == nil, "no asset where none is built")

-- A copy of the plugin without an engine.
local copy = vim.fs.normalize(vim.fn.tempname())
write(copy .. "/Cargo.toml", read(root .. "/Cargo.toml"))
write(copy .. "/lua/uraynus/install.lua", read(root .. "/lua/uraynus/install.lua"))
local version = real.version()
local engine = read(root .. "/target/release/" .. exe)

write(copy .. "/engine", engine)
local sha = vim.fn.system(is_win and { "certutil", "-hashfile", copy .. "/engine", "SHA256" } or { vim.fn.executable("sha256sum") == 1 and "sha256sum" or "shasum", vim.fn.executable("sha256sum") == 1 and "-b" or "-a256", copy .. "/engine" })
sha = sha:match(("%x"):rep(64))

local function fresh()
  return dofile(copy .. "/lua/uraynus/install.lua")
end

-- A web server that answers from this table.
local files, hits = {}, 0
local server = uv.new_tcp()
server:bind("127.0.0.1", 0)
server:listen(16, function()
  local client = uv.new_tcp()
  server:accept(client)
  local request = ""
  client:read_start(function(_, data)
    request = request .. (data or "")
    local path = request:match("^GET (%S+) .-\r\n\r\n")
    if path then
      hits = hits + 1
      local body = files[path:match("[^/]+$")]
      local head = body and "HTTP/1.1 200 OK" or "HTTP/1.1 404 Not Found"
      body = body or ""
      client:write(("%s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"):format(head, #body, body), function()
        client:close()
      end)
      client:read_stop()
    end
  end)
end)
local port = server:getsockname().port

--- Install into the copy. PATH holds only curl, git and what `tools` adds.
local tools = copy .. "/tools"
vim.fn.mkdir(tools, "p")
local original_path = vim.env.PATH
local function install(url)
  local m = fresh()
  m.release_url = function(v)
    return url or ("http://127.0.0.1:%d/v%s/"):format(port, v)
  end
  local said, res = {}, nil
  m.install(function(text, done)
    table.insert(said, text .. (done and (" %.2f"):format(done) or ""))
  end, function(ok, message)
    res = { ok = ok, message = message or "" }
  end)
  vim.wait(60000, function()
    return res ~= nil
  end, 5)
  return res, m, said
end
if not is_win then
  for _, name in ipairs({ "curl", "git", "sh", "sleep", "cp", "mkdir", "cat", "sha256sum", "shasum" }) do
    if vim.fn.exepath(name) ~= "" then
      uv.fs_symlink(vim.fn.exepath(name), tools .. "/" .. name)
    end
  end
  vim.env.PATH = tools
  vim.env.CARGO_HOME = copy .. "/no-cargo"
end

local asset = real.asset()
if asset then
  -- 2. Nothing published, no Rust: one message that says what to do.
  if not is_win then
    local res, m = install()
    check(not res.ok and m.bin() == nil, "no engine without a release or Rust")
    check(res.message:find("no prebuilt engine is published for v" .. version, 1, true) ~= nil, "says there is no release")
    check(res.message:find("Install Rust from https://rustup.rs, then run :Uraynus build", 1, true) ~= nil, "says how to fix it")
    res = install("http://127.0.0.1:1/")
    check(res.message:find("Check your connection, then", 1, true) ~= nil, "offline: says to check the connection")

    -- 3. A download that isn't what was published is thrown away.
    files[asset] = engine:sub(1, 1000)
    files[asset .. ".sha256"] = sha .. "  " .. asset .. "\n"
    res, m = install()
    check(res.message:find("wrong checksum", 1, true) ~= nil and m.bin() == nil, "damaged download is refused")
    check(#vim.fn.readdir(copy .. "/bin") == 0, "and leaves nothing behind")
  end

  -- 4. A good one is used, also when two notebooks ask at the same time.
  files[asset] = engine
  files[asset .. ".sha256"] = sha .. "  " .. asset .. "\n"
  local m = fresh()
  m.release_url = function(v)
    return ("http://127.0.0.1:%d/v%s/"):format(port, v)
  end
  hits = 0
  local answers = 0
  for _ = 1, 2 do
    m.install(function() end, function(ok)
      answers = answers + (ok and 1 or 0)
    end)
  end
  vim.wait(30000, function()
    return answers == 2
  end, 5)
  check(answers == 2 and hits == 2, "two callers, one download (" .. hits .. " requests)")
  local bin = m.bin()
  check(bin == copy .. "/bin/" .. exe and m.engine_version(bin) == version, "downloaded engine is used")

  -- 5. Replacing an engine that is running.
  local job = vim.system({ bin }, { stdin = true })
  vim.wait(300)
  local res, m2 = install()
  check(res.ok and m2.bin() == bin, "reinstall while the engine runs")
  job:write(nil)
  check(job:wait(5000).code == 0, "the running one was not disturbed")
end

if not is_win then
  -- 6. Choosing between engines. Scripts stand in for engines of other versions.
  local function fake(v)
    return "#!/bin/sh\necho 'uraynus " .. v .. "'\n"
  end
  local bin, target = copy .. "/bin/uraynus", copy .. "/target/release/uraynus"
  write(bin, fake(version), 100)
  write(target, fake(version), 0)
  check(fresh().bin() == target, "a newer build wins over an older download")
  write(target, fake(version), 200)
  check(fresh().bin() == bin, "a newer download wins over an older build")
  write(bin, fake("0.0.1"), 0)
  check(fresh().bin() == target, "an engine of another version is not used")
  write(target, "not a program", 0)
  check(fresh().bin() == nil, "nor is a broken file")

  -- 7. Building: percentages, a repaired build, and advice for the usual failures.
  files = {}
  write(tools .. "/cargo", "#!/bin/sh\necho '  Building [=> ] 3/4: x' >&2\nsleep 0.2\nmkdir -p target/release\ncp " .. tools .. "/built target/release/uraynus\n")
  write(tools .. "/built", fake(version))
  local ticks = 0
  local timer = uv.new_timer()
  timer:start(0, 10, function()
    ticks = ticks + 1
  end)
  local res, m, said = install()
  timer:stop()
  check(res.ok and m.bin() == target, "cargo build is used")
  check(table.concat(said, "|"):find("about a minute%) 0.75") ~= nil, "progress: " .. table.concat(said, "|"))
  check(ticks > 10, "Neovim keeps running meanwhile (" .. ticks .. " ticks)")

  -- A notebook opened meanwhile shows the progress, can't be written, and is read at the end.
  vim.fn.delete(copy .. "/target", "rf")
  vim.fn.delete(copy .. "/bin", "rf")
  local note = copy .. "/note.txt"
  vim.fn.writefile({ "the notebook" }, note)
  vim.cmd.edit(note)
  local waiting = fresh()
  waiting.release_url = function()
    return ("http://127.0.0.1:%d/"):format(port)
  end
  waiting.read_when_ready(vim.api.nvim_get_current_buf())
  local function shown()
    return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  end
  check(vim.wait(5000, function()
    return shown():find("about a minute) 75%", 1, true) ~= nil
  end, 5), "the notebook's buffer shows the progress")
  check(not pcall(vim.cmd.write), "and can't overwrite the notebook")
  check(vim.wait(5000, function()
    return shown() == "the notebook"
  end, 5) and vim.bo.modifiable and vim.bo.buftype == "", "then it is read")
  check(vim.v.errmsg == "" or not vim.v.errmsg:find("E5560"), "no errors on the way")

  vim.fn.delete(copy .. "/target", "rf")
  vim.fn.delete(copy .. "/bin", "rf")
  write(bin, fake("0.0.1"))
  local function failing(text)
    write(tools .. "/cargo", "#!/bin/sh\ncat >&2 <<'X'\n" .. text .. "\nX\nexit 101\n")
    return (install())
  end
  res = failing("feature `edition2024` is required")
  check(res.message:find("Rust is too old.\nUpdate it with `rustup update`", 1, true) ~= nil, "old Rust: " .. res.message:match("Build.*"))
  res = failing("error: linker `cc` not found")
  check(res.message:find("C compiler is missing", 1, true) ~= nil, "no C compiler: " .. res.message:match("Build.*"))
  res, m = install()
  check(res.ok == false and m.bin() == bin, "after a failure the engine from before the update is used")
  res = failing("error[E0001]: something odd\nmore")
  check(res.message:find("something odd.\nSee .-uraynus%-build.log") ~= nil, "other errors: " .. res.message:match("Build.*"))

  -- 8. The repository is the one it was cloned from.
  vim.env.PATH = original_path
  vim.system({ "git", "init", "-q", copy }):wait()
  for remote, name in pairs({
    ["https://github.com/someone/lazy-uranus.git"] = "someone/lazy-uranus",
    ["git@github.com:someone/lazy-uraynus"] = "someone/lazy-uraynus",
    ["https://example.com/mirror.git"] = "sebmey10/lazy-uraynus",
  }) do
    vim.system({ "git", "-C", copy, "remote", "remove", "origin" }):wait()
    vim.system({ "git", "-C", copy, "remote", "add", "origin", remote }):wait()
    local url
    coroutine.wrap(function()
      url = fresh().release_url("1.2.3")
    end)()
    vim.wait(5000, function()
      return url ~= nil
    end, 5)
    check(url == "https://github.com/" .. name .. "/releases/download/v1.2.3/", "release of " .. remote .. ": " .. tostring(url))
  end
end

server:close()
vim.fn.delete(copy, "rf")
print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
vim.cmd(failures == 0 and "qa!" or "cq!")
