-- Pictures: what the terminal is sent, by the kitty protocol and by sixel, and that it is in
-- step with the screen. No kernel and no such terminal needed.
--   nvim --headless -u NONE -c "luafile tests/pictures.lua"
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

-- 180×190 pixels: 20 columns and 10 rows of 9×19
local PNG = "iVBORw0KGgoAAAANSUhEUgAAALQAAAC+AQMAAACmmLcXAAAABlBMVEUAAADIKChSM3hnAAAAKklEQVR42u3IMQEAAAQAMPQvKwEF/J7tXE5cuuLmvffee++99957739/AblLA2zlpe7pAAAAAElFTkSuQmCC"

--- A notebook with a plot between two prints, in a Neovim that notes what it sends.
local function open(protocol, size)
  local c = child.new(vim.tbl_extend("force", { lines = 24, setup = ([[
    require("uraynus").setup({ images = %s })
    _G.sent = {}
    require("uraynus.terminal").send = function(data)
      table.insert(_G.sent, data)
      if data:find("\27[c", 1, true) then -- "are you there?"
        vim.defer_fn(function()
          vim.api.nvim_exec_autocmds("TermResponse", { data = { sequence = "\27[?62;4;22c" } })
        end, _G.distance or 0)
      end
    end
  ]]):format(vim.inspect(protocol)) }, size or {}))
  local function out(text)
    return { output_type = "stream", name = "stdout", text = text }
  end
  local plot = { output_type = "display_data", metadata = vim.empty_dict(), data = { ["image/png"] = PNG } }
  local function cell(id, source, outputs)
    return { id = id, cell_type = "code", metadata = vim.empty_dict(), source = source, execution_count = 1, outputs = outputs }
  end
  local json = {
    cells = { cell("a", "1", { out("before\n"), plot, out("after\n") }), cell("b", "2", {}) },
    metadata = { kernelspec = { name = "python3", display_name = "Python 3", language = "python" } },
    nbformat = 4,
    nbformat_minor = 5,
  }
  local path = vim.fn.tempname() .. ".ipynb"
  vim.fn.writefile({ vim.json.encode(json) }, path)
  c.lua("vim.cmd.edit(vim.fn.fnameescape(...))", path)
  vim.wait(400)
  c.settle()
  --- What was sent since the last time, as one string.
  function c.sent()
    c.settle()
    return c.lua("local s = table.concat(_G.sent) _G.sent = {} return s")
  end
  return c
end

--- The rows (1-based) that sixels were painted in, and those only wiped.
local function painted(data)
  local paint, wiped = {}, {}
  for row, next_byte in data:gmatch("\27%[(%d+);%d+H\27%[0;[%d;]+m\27%[%d+X()") do
    table.insert(data:sub(next_byte, next_byte + 1) == "\27P" and paint or wiped, tonumber(row))
  end
  return paint, wiped
end

-- ───────────── kitty ─────────────
do
  local c = open("kitty")
  local data = c.sent()
  local id = data:match("a=t,f=100,t=d,i=(%d+)")
  check(id ~= nil and data:find("a=p,U=1,i=" .. id .. ",c=20,r=10", 1, true) ~= nil, "the picture is sent once, for 20x10 characters")
  local _, count = data:gsub("a=t,", "")
  check(count == 1, "and only once")
  local top, col = c.find("before")
  local bottom = c.find("after")
  check(bottom - top == 11, "the text around it is where it belongs")
  local first = c.lua("return { vim.fn.screenstring(...), vim.api.nvim__inspect_cell(1, select(1, ...) - 1, select(2, ...) - 1)[2].foreground }", top + 1, col)
  check(first[1] == vim.fn.nr2char(0x10EEEE) .. "\u{305}\u{305}" and first[2] == tonumber(id), "its characters carry its number")
  c.keys("<C-e><C-e><C-y>:vsplit<CR>")
  c.keys(":only<CR>")
  c.keys("gg")
  c.sent()
  c.keys("<C-e><C-e>")
  check(c.sent() == "", "scrolling sends nothing")
  -- the same cell shows another picture: the old one stays until the terminal has the new one
  local now = c.lua([[
    local st = nb.bufs[buf]
    local shown = st.cells.a.rendered.images[1]
    vim.fn.writefile(vim.fn.readfile(shown.path, "b"), shown.path .. "2.png", "b")
    _G.new = vim.tbl_extend("force", shown, { path = shown.path .. "2.png" })
    st.cells.a.rendered.images = { _G.new }
    -- and all of this before anything else happens
    view.touch(buf, nb.layout(buf)[1])
    view.sync(buf)
    vim.cmd.redraw()
    return vim.api.nvim__inspect_cell(1, ...)[2].foreground
  ]], c.find("before"), col - 1)
  check(now == tonumber(id), "the old picture stays at first")
  vim.wait(300)
  data = c.sent()
  local new = data:match("a=t,f=100,t=d,i=(%d+)")
  check(new and new ~= id and c.lua("return vim.api.nvim__inspect_cell(1, ...)[2].foreground", c.find("before"), col - 1) == tonumber(new), "then the new one is there")
  c.lua("require('uraynus.images').leave()")
  data = c.sent()
  check(data:find("a=d,d=I,i=" .. id, 1, true) and data:find("a=d,d=I,i=" .. new, 1, true), "nothing is left in the terminal")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- ───────────── sixel ─────────────
if vim.api.nvim_ui_send then
  local c = open("sixel")
  local paint = painted(c.sent())
  local top = c.find("before")
  local rows = {}
  for i = 1, 10 do
    rows[i] = top + i
  end
  check(vim.deep_equal(paint, rows), "every row of the picture is painted once: " .. table.concat(paint, " "))
  c.keys("<C-e>")
  local wiped
  paint, wiped = painted(c.sent())
  check(#wiped == 10 and #paint == 10 and paint[1] == top, "scrolled: wiped first, painted in its new place")
  c.keys("Gihello")
  c.sent()
  c.keys(" again")
  check(c.sent() == "", "typing elsewhere paints nothing")

  c.keys("<Esc>")
  c.lua("vim.api.nvim_win_set_cursor(0, { nb.layout(buf)[1].first + 1, 0 }) vim.wo.relativenumber = true")
  c.sent()
  c.keys("ihello")
  check(c.sent() == "", "and so does typing in the cell that shows it")
  c.keys("<Esc>jk")
  c.lua("vim.api.nvim__redraw({ win = 0, valid = false })")
  check(c.sent() == "", "or drawing the window again")
  c.keys("u")
  c.lua("vim.wo.relativenumber = false")
  c.sent()

  -- a window on top: the rows it covers are painted around it
  c.lua([[
    _G.float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false,
      { relative = "editor", row = ..., col = 14, width = 5, height = 2, style = "minimal" })
  ]], top + 1)
  vim.wait(300)
  local covered = c.sent()
  local width = 0
  for n in covered:gmatch("X\27P0;1;0q\"1;1;(%d+);19") do
    width = math.max(width, tonumber(n))
  end
  check(#painted(covered) >= 4 and width > 0 and width < 180, "beside a window on top, in parts")
  c.lua("vim.api.nvim_win_close(_G.float, true)")
  paint = painted(c.sent())
  check(vim.deep_equal(paint, { top + 2, top + 3 }), "all of the row when that is closed")

  c.lua([[
    _G.zen = vim.api.nvim_open_win(buf, true, { relative = "editor", row = 1, col = 5, width = 70, height = 25, zindex = 40 })
    vim.cmd("normal! gg")
  ]])
  vim.wait(300)
  local zen = painted(c.sent())
  c.keys("<C-e>")
  local scrolled = painted(c.sent())
  check(#zen >= 8 and scrolled[1] == zen[1] - 1, "in a floating window (zen mode), which scrolls")
  c.lua("vim.api.nvim_win_close(_G.zen, true)")
  vim.wait(100)
  check(#painted(c.sent()) == 10, "and behind it when that closes")
  -- other colours for a window that isn't the current one: Neovim writes its blanks again
  c.lua([[
    vim.api.nvim_set_hl(0, "NormalNC", { fg = "#111111", bg = "#eeeeee" })
    _G.float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true,
      { relative = "editor", row = 0, col = 60, width = 5, height = 1, style = "minimal" })
  ]])
  check(#painted(c.sent()) == 10, "painted again when the window gets other colours")
  c.lua("vim.api.nvim_win_close(_G.float, true)")
  check(#painted(c.sent()) == 10, "and its own ones back")

  c.keys(":tabnew<CR>")
  paint, wiped = painted(c.sent())
  check(#paint == 0 and #wiped == 10, "nothing is left on another tab")
  c.keys(":tabclose<CR>")
  check(#painted(c.sent()) == 10, "painted again after that")
  c.keys(":mode<CR>")
  check(#painted(c.sent()) == 10, "and when the screen is cleared")
  c.lua("vim.api.nvim_exec_autocmds('VimSuspend', {})")
  check(c.sent():find("\27[0m\0277", 1, true) ~= nil, "<C-z> leaves no colours to the shell")
  c.lua("require('uraynus.actions').toggle_output(nb.layout(buf)[1])")
  paint, wiped = painted(c.sent())
  check(#paint == 0 and #wiped == 10, "a folded output takes its picture along")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- a terminal at the other end of a slow connection
if vim.api.nvim_ui_send then
  local c = open("sixel")
  c.lua("_G.distance = 800")
  c.keys("<C-e>")
  c.sent()
  c.keys("<C-e>")
  c.keys("<C-y>")
  local paint, wiped = painted(c.sent())
  check(#paint == 0 and #wiped == 10, "nothing is painted before it has answered")
  vim.wait(1800)
  paint = painted(c.sent())
  check(#paint == 10 and paint[1] == c.find("before") + 1, "all of it after that, where it is now")
  c.keys("<C-e>")
  check(#painted(c.sent()) == 0, "and from then on when the screen is still")
  vim.wait(1200)
  check(#painted(c.sent()) == 10, "it is")
  c.stop()
end

do -- the same with the kitty protocol: an animated plot
  local c = open("kitty")
  c.sent()
  c.lua("_G.distance = 1500")
  local function frame(n)
    c.lua([[
      local st, n = nb.bufs[buf], ...
      local shown = st.cells.a.rendered.images[1]
      _G.file = _G.file or shown.path
      local path = _G.file .. n .. ".png"
      vim.fn.writefile(vim.fn.readfile(_G.file, "b"), path, "b")
      st.cells.a.rendered.images = { vim.tbl_extend("force", shown, { path = path }) }
      view.touch(buf, nb.layout(buf)[1])
    ]], n)
    vim.wait(50)
  end
  for n = 1, 4 do
    frame(n)
  end
  local _, count = c.sent():gsub("a=t,", "")
  check(count == 1, "one picture is on its way at a time, not " .. count)
  vim.wait(3500)
  _, count = c.sent():gsub("a=t,", "")
  local path = c.lua([[
    local id = vim.api.nvim__inspect_cell(1, ...)[2].foreground
    local first = nb.layout(buf)[1]
    for _, v in pairs(view.views) do
      for _, picture in pairs(v.pictures[first]) do
        return picture.id == id and picture.path
      end
    end
  ]], c.find("before"), select(2, c.find("before")) - 1)
  check(count == 1 and path:find("4%.png$") ~= nil, "after it the newest one, those between are left out")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- tmux: detached, and attached again in a new terminal
if vim.fn.has("win32") == 0 then
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  -- answers as the real one does: the process of the terminal, and what that is
  vim.fn.writefile({ "#!/bin/sh", 'case "$*" in *display*) cat ' .. dir .. "/client;; esac" }, dir .. "/tmux")
  vim.fn.setfperm(dir .. "/tmux", "rwxr-xr-x")
  local function attach(name)
    local job = vim.fn.jobstart({ "sleep", "60" })
    vim.fn.writefile({ vim.fn.jobpid(job), name, "xterm-256color" }, dir .. "/client")
    return job
  end
  local job = attach("ghostty 1.4.0")
  local path = vim.env.PATH
  vim.env.PATH, vim.env.TMUX = dir .. ":" .. path, "/tmp/tmux,1,0"
  local c = open(true)
  vim.env.PATH, vim.env.TMUX = path, nil
  local function wait_for(text)
    local all = ""
    vim.wait(6000, function()
      all = all .. c.sent()
      return all:find(text, 1, true) ~= nil
    end, 100)
    return all
  end
  check(wait_for("a=t,"):find("a=t,", 1, true) ~= nil, "tmux: the picture is sent to the terminal around it")
  vim.fn.jobstop(job)
  vim.fn.writefile({ "", "", "" }, dir .. "/client")
  vim.wait(2500)
  job = attach("ghostty 1.4.0")
  check(wait_for("a=t,"):find("a=t,", 1, true) ~= nil, "and to the next one")
  vim.fn.jobstop(job)
  attach("foot(1.16.2)")
  vim.wait(6000, function()
    return c.lua("return require('uraynus.images').protocol() == nil")
  end, 100)
  c.settle()
  check(c.find("before") and not table.concat(c.screen()):find(vim.fn.nr2char(0x10EEEE), 1, true), "one that can't show it gets characters")
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end

-- a small window: only what is on screen, and smaller
if vim.api.nvim_ui_send then
  local c = open("sixel", { lines = 14 })
  c.keys(":set laststatus=0<CR>")
  c.keys("<C-l>")
  local rows = painted(c.sent())
  check(#rows > 0 and math.min(unpack(rows)) > 1 and math.max(unpack(rows)) < 14, "nothing outside of a small window")
  c.stop()
end

-- ───────────── block characters ─────────────
do
  local c = open("blocks")
  check(c.sent() == "", "nothing is sent for block characters")
  local top, bottom = c.find("before"), c.find("after")
  check(top and (not bottom or bottom - top > 5), "the picture is drawn with them")
  local colours = c.lua([[
    local resolve = require("uraynus.ui").resolve_hl
    local out = {}
    for i, rgb in ipairs({ "ff0000", "1f77b4", "808080", "000000", "ffffff" }) do
      out[i] = vim.api.nvim_get_hl(0, { name = resolve("UraynusPx_" .. rgb .. "_none")[1] }).ctermfg
    end
    return out
  ]])
  check(vim.deep_equal(colours, { 196, 31, 244, 16, 231 }), "in colour with 256 of them too: " .. table.concat(colours, " "))
  c.stop()
end

-- ───────────── which terminal is it ─────────────
do
  local c = child.new()
  local function answer(...)
    return c.lua([[
      local terminal = require("uraynus.terminal")
      vim.api.nvim_list_uis = function() return { {} } end
      terminal.send, terminal.protocol = function() end, nil
      terminal.setup(function() end)
      for _, sequence in ipairs({ ... }) do
        vim.api.nvim_exec_autocmds("TermResponse", { data = { sequence = sequence } })
      end
      return { terminal.name, terminal.protocol or "blocks", terminal.at_least(1, 20) }
    ]], ...)
  end
  for name, want in pairs({
    ["kitty(0.32.2)"] = { "kitty", "kitty", false },
    ["ghostty 1.2.0"] = { "ghostty", "kitty", false },
    ["foot(1.20.1)"] = { "foot", "sixel", true },
    ["WezTerm 20240203-110809-5046fc22"] = { "wezterm", "blocks", true },
    ["XTerm(390)"] = { "xterm", "blocks", true },
  }) do
    if want[2] == "sixel" and not vim.api.nvim_ui_send then
      want[2] = "blocks" -- Neovim 0.11 can't draw in step
    end
    local got = answer("\27P>|" .. name, "\27[?62;4;22c")
    if not check(vim.deep_equal(got, want), name .. " → " .. want[2]) then
      print(vim.inspect(got))
    end
  end
  check(answer("\27P>|foot(1.20.1)", "\27[?62;22c")[2] == "blocks", "no sixel when the terminal has it turned off")
  -- over ssh the answer to Neovim's own question comes after ours was asked
  local late = answer("\27[?62;4;22c", "\27P>|ghostty 1.4.0", "\27[?62;22c")
  check(late[1] == "ghostty" and late[2] == "kitty", "an answer to an earlier question isn't the last one")
  c.stop()
end

finish()
