-- The engine process of this Neovim, and what can befall it.
local M = {}

local is_win = vim.fn.has("win32") == 1

function M.pid()
  local _, proc = debug.getupvalue(require("uraynus.rpc").running, 1)
  return proc and proc.pid
end

local function suspend_or_resume(pid, call)
  local ffi = require("ffi")
  pcall(ffi.cdef, [[
    void *OpenProcess(uint32_t access, int inherit, uint32_t pid);
    int CloseHandle(void *handle);
    long NtSuspendProcess(void *handle);
    long NtResumeProcess(void *handle);
  ]])
  local SUSPEND_RESUME = 0x0800
  local handle = ffi.C.OpenProcess(SUSPEND_RESUME, 0, pid)
  assert(ffi.load("ntdll")[call](handle) == 0)
  ffi.C.CloseHandle(handle)
end

--- It hangs, until `thaw`.
function M.freeze(pid)
  if is_win then
    return suspend_or_resume(pid, "NtSuspendProcess")
  end
  vim.uv.kill(pid, "sigstop")
end

function M.thaw(pid)
  if is_win then
    return suspend_or_resume(pid, "NtResumeProcess")
  end
  vim.uv.kill(pid, "sigcont")
end

function M.kill(pid)
  vim.uv.kill(pid, "sigkill")
end

--- Where it keeps copies of unsaved notebooks. Only Linux lets one choose.
function M.recovery_folder(state_home)
  local base = is_win and vim.env.LOCALAPPDATA or vim.fn.has("mac") == 1 and vim.env.HOME .. "/Library/Application Support" or state_home
  return vim.fs.normalize(base) .. "/lazy-uraynus/recovery"
end

return M
