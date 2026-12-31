-- A second Neovim with a real main loop, driven with real keys and clicks: what is on its
-- screen and where its cursor is can be read back. (In a headless Neovim that runs a test
-- file itself, nothing is drawn between two keys.)
local M = {}

M.root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")

---@param size? {columns?: integer, lines?: integer, setup?: string, env?: table, own_config?: boolean}
---  own_config: with the user's configuration ($NVIM_APPNAME), which loads the plugin itself
function M.new(size)
  size = size or {}
  local c = {}
  local clean = { "-u", "NONE", "-n", "--cmd", "set rtp^=" .. M.root }
  local job = vim.fn.jobstart(
    vim.list_extend({ vim.v.progpath, "--embed", "--headless", "-i", "NONE" }, size.own_config and {} or clean),
    { rpc = true, env = size.env }
  )

  function c.api(name, ...)
    return vim.rpcrequest(job, "nvim_" .. name, ...)
  end

  --- Run Lua in the child. `nb`, `cells`, `view` and `buf` are there to use.
  function c.lua(code, ...)
    return c.api("exec_lua", [[
      local nb, cells, view = require("uraynus.notebook"), require("uraynus.cells"), require("uraynus.view")
      local buf = vim.api.nvim_get_current_buf()
    ]] .. code, { ... })
  end

  --- Type keys, and wait until they are dealt with.
  function c.keys(keys)
    c.api("input", keys)
    c.settle()
  end

  function c.settle()
    -- waiting for a key, it would never answer
    if not vim.wait(2000, function() return not c.api("get_mode").blocking end, 5) then
      error("Neovim waits for another key: " .. vim.inspect(c.api("get_mode")), 2)
    end
    for _ = 1, 3 do
      vim.wait(5)
      c.api("eval", "1")
    end
    c.lua("vim.cmd.redraw()")
  end

  ---@param screen_row integer 1-based, as in screenpos()
  function c.click(screen_row, screen_col, count)
    for _ = 1, count or 1 do
      c.api("input_mouse", "left", "press", "", 0, screen_row - 1, screen_col - 1)
      c.api("input_mouse", "left", "release", "", 0, screen_row - 1, screen_col - 1)
    end
    vim.wait(80) -- longer than 'mousetime': the next click is not part of this one
    c.settle()
  end

  --- The screen as text, one string per row.
  function c.screen()
    return c.lua([[
      vim.cmd.redraw()
      local rows = {}
      for r = 1, vim.o.lines do
        local t = {}
        for k = 1, vim.o.columns do t[k] = vim.fn.screenstring(r, k) end
        rows[r] = table.concat(t):gsub("%s+$", "")
      end
      return rows
    ]])
  end

  function c.show()
    print("\n" .. table.concat(c.screen(), "\n"))
  end

  --- Screen row (and byte column) of the first row that holds `text`.
  function c.find(text)
    for r, line in ipairs(c.screen()) do
      local s = line:find(text, 1, true)
      if s then
        return r, vim.api.nvim_strwidth(line:sub(1, s - 1)) + 1, line
      end
    end
  end

  ---@return integer row, integer col on the screen
  function c.cursor()
    c.settle()
    local at = c.lua("return { vim.fn.screenrow(), vim.fn.screencol() }")
    return at[1], at[2]
  end

  --- Open a notebook with these cells: {source}, {source, kind} or {source, kind, output}.
  function c.open(list, path)
    local json = { cells = {}, metadata = { language_info = { name = "python" }, kernelspec = { name = "python3", display_name = "Python 3", language = "python" } }, nbformat = 4, nbformat_minor = 5 }
    for i, item in ipairs(list) do
      local cell = { id = "cell" .. i, cell_type = item[2] or "code", metadata = vim.empty_dict(), source = item[1] }
      if cell.cell_type == "code" then
        cell.execution_count = item[3] and i or vim.NIL
        cell.outputs = item[3] and { { output_type = "stream", name = "stdout", text = item[3] } } or {}
      end
      json.cells[i] = cell
    end
    c.path = path or vim.fn.tempname() .. ".ipynb"
    vim.fn.writefile({ vim.json.encode(json) }, c.path)
    c.lua("vim.cmd.edit(vim.fn.fnameescape(...)) vim.cmd('1')", c.path) -- the cursor in line 1
    c.settle()
  end

  --- Process id of the child's engine, if one is running.
  function c.engine()
    local pid = c.lua("package.path = ... .. package.path return require('engine').pid()", M.root .. "/tests/lib/?.lua;")
    return pid ~= vim.NIL and pid or nil
  end

  --- What went wrong in the child so far ("" when nothing did).
  function c.errors()
    local out = {}
    for line in vim.gsplit(c.lua("return vim.fn.execute('messages')"), "\n") do
      if line:find("E%d+:") or line:find("[Ee]rror") or line:find("stack traceback") or line:find("%.lua:%d") then
        out[#out + 1] = line
      end
    end
    return table.concat(out, "\n")
  end

  function c.stop()
    vim.fn.jobstop(job)
    vim.fn.jobwait({ job }, 3000)
  end

  if size.own_config then
    c.lua("vim.o.columns, vim.o.lines = ... vim.api.nvim_exec_autocmds('UIEnter', {})", size.columns or 80, size.lines or 30)
    vim.wait(300) -- LazyVim loads the rest of itself then
    c.lua(size.setup or "")
    return c
  end
  c.lua(([[
    vim.o.columns, vim.o.lines = %d, %d
    vim.o.termguicolors, vim.o.number, vim.o.cursorline, vim.o.hidden = true, true, true, true
    vim.o.mousetime = 60
    vim.o.mouse, vim.o.showmode, vim.o.shortmess = "a", false, vim.o.shortmess .. "F"
    vim.cmd("runtime plugin/uraynus.lua")
    vim.cmd("syntax off")
    require("uraynus").setup({})
    %s
  ]]):format(size.columns or 80, size.lines or 30, size.setup or ""))
  return c
end

--- `check(condition, message)` and `finish()`, which quits with the result.
function M.report()
  local failures = 0
  local function check(ok, message)
    print((ok and "ok   " or "FAIL ") .. message)
    failures = failures + (ok and 0 or 1)
    return ok
  end
  local function finish()
    print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
    vim.cmd(failures == 0 and "qa!" or "cq!")
  end
  return check, finish
end

return M
