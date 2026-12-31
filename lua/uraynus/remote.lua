-- Kernels on a Jupyter server: `:Uraynus connect`. The token goes to the engine and nowhere
-- else: not into a file, a register or a history.
local input = require("uraynus.input")
local notebook = require("uraynus.notebook")
local ui = require("uraynus.ui")

local M = {}

local last ---@type string? address used before in this session, without the token

local function without_query(url)
  return (url:gsub("[?#].*$", ""))
end

--- Ask for the address. Not vim.ui.input: snacks.nvim writes its history to a file.
local function ask_address()
  local ok, url = pcall(vim.fn.input, {
    prompt = "Jupyter server: ",
    default = last or "http://",
    cancelreturn = "",
  })
  if ok and url ~= "" then
    vim.fn.histdel("input", "\\V" .. vim.fn.escape(url, "\\"))
  end
  vim.cmd.redraw()
  url = ok and vim.trim(url) or ""
  return url ~= "" and url ~= "http://" and url or nil
end

local function label(kernel)
  local what = kernel.running and "running · " .. kernel.running or "start a new one"
  return ("%s · %s"):format(kernel.display_name, what)
end

---@param url? string as the server's log or the browser shows it
function M.connect(url)
  local buf = notebook.current()
  if not buf then
    return
  end
  if url and vim.fn.histget("cmd", -1):find(url, 1, true) then
    vim.fn.histdel("cmd", -1) -- it may hold the token
  end
  url = url or ask_address()
  if not url then
    return
  end
  if not notebook.sync(buf) then
    return
  end
  ui.notify("Connecting to " .. without_query(url))

  local function list(address, asked)
    notebook.send(buf, "connect", { url = address }, function(res)
      last = without_query(address)
      vim.ui.select(res.kernels, { prompt = "Kernel on " .. res.host, format_item = label }, function(kernel)
        if kernel and notebook.bufs[buf] then
          notebook.send(buf, "connect", { url = address, name = kernel.name })
        end
      end)
    end, function(err)
      if asked or not err:find("valid token", 1, true) then
        return ui.notify(err, "ERROR")
      end
      local token = input.ask_secret("Token for " .. without_query(url) .. ": ")
      if token and token ~= "" then
        list(without_query(address) .. "?token=" .. vim.uri_encode(token, "rfc2396"), true)
      end
    end)
  end
  list(url, url:find("[?&]token=") ~= nil)
end

--- Back to a kernel on this machine. The one on the server goes on.
function M.disconnect()
  local buf, st = notebook.current()
  if not buf then
    return
  end
  if not st.kernel.remote then
    return ui.notify("This notebook is not connected to a server")
  end
  local host = st.kernel.remote
  notebook.send(buf, "disconnect", nil, function()
    st.kernel = { state = "off" }
    vim.cmd.redrawstatus()
    ui.notify(("Left %s. Its kernel goes on; the next cell runs here."):format(host))
  end)
end

return M
