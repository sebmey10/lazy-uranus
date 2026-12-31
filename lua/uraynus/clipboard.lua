-- Pictures to the system's clipboard. Neovim's own registers only hold text.
local ui = require("uraynus.ui")

local M = {}

---@param image {mime: string}
local function extension_of(image)
  local name = image.mime:match("^image/(%w+)") -- also of "image/svg+xml"
  return name == "jpeg" and "jpg" or name
end

--- The command that puts a picture on the clipboard here, or nil.
---@param image {path: string, mime: string}
---@return string[]? command, string? file it reads from stdin
local function command_for(image)
  local function has(program)
    return vim.fn.executable(program) == 1
  end
  local path = image.path
  if vim.fn.has("mac") == 1 and image.mime == "image/png" then
    return { "osascript", "-e", ('set the clipboard to (read (POSIX file "%s") as «class PNGf»)'):format(path) }
  elseif vim.env.WAYLAND_DISPLAY and has("wl-copy") then
    return { "wl-copy", "--type", image.mime }, path
  elseif vim.env.DISPLAY and has("xclip") then
    return { "xclip", "-selection", "clipboard", "-t", image.mime, "-i", path }
  end
  local powershell = has("powershell.exe") and "powershell.exe"
  if powershell and image.mime ~= "image/svg+xml" then
    if vim.fn.has("wsl") == 1 then
      path = vim.trim(vim.fn.system({ "wslpath", "-w", path }))
    end
    local script = "Add-Type -AssemblyName System.Windows.Forms, System.Drawing; "
      .. "[Windows.Forms.Clipboard]::SetImage([Drawing.Image]::FromFile('%s'))"
    return { powershell, "-NoProfile", "-STA", "-Command", script:format((path:gsub("'", "''"))) }
  end
end

---@param path string
function M.save(image, path)
  if vim.fn.fnamemodify(path, ":e") == "" then
    path = path .. "." .. extension_of(image)
  end
  path = vim.fn.fnamemodify(path, ":p")
  local function write()
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local ok, err = vim.uv.fs_copyfile(image.path, path)
    ui.notify(ok and "Saved " .. vim.fn.fnamemodify(path, ":~:.") or tostring(err), ok and "INFO" or "ERROR")
  end
  if vim.uv.fs_stat(path) then
    return ui.menu(vim.fn.fnamemodify(path, ":~:.") .. " exists", {
      { "Replace it", write },
      { "Keep it", function() end },
    })
  end
  write()
end

--- To the clipboard; where that can't be done, to a file next to the notebook.
---@param name string path to propose, without extension
function M.copy(image, name)
  local function ask_path()
    vim.ui.input({
      prompt = "No clipboard for pictures here. Save as",
      default = vim.fn.fnamemodify(name .. "." .. extension_of(image), ":~:."),
      completion = "file",
    }, function(path)
      if path and path ~= "" then
        M.save(image, path)
      end
    end)
  end
  local command, stdin = command_for(image)
  if not command then
    return ask_path()
  end
  local data
  if stdin then
    local file = assert(io.open(stdin, "rb"))
    data = file:read("*a")
    file:close()
  end
  -- xclip and wl-copy stay behind to hand the picture out: don't wait for their output.
  -- PowerShell without a console says that it went well and copies nothing.
  local detach = vim.fn.has("win32") == 0
  vim.system(command, { stdin = data, stdout = false, stderr = false, detach = detach }, function(done)
    vim.schedule(function()
      if done.code ~= 0 then
        return ask_path()
      end
      ui.notify(("Copied the picture (%d×%d)"):format(image.width, image.height))
    end)
  end)
end

return M
