-- Every way to write a buffer: the file on disk must be the notebook the user sees.
-- nvim --headless -u NONE -c "luafile tests/writing.lua"
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

--- The first cell's source and output in a file, or what is wrong with it.
local function on_disk(path)
  local f = io.open(path, "rb")
  if not f then
    return "no file"
  end
  local text = f:read("*a")
  f:close()
  local ok, nb = pcall(vim.json.decode, text)
  if not ok or not nb.cells then
    return "text: " .. text:sub(1, 40)
  end
  local c = nb.cells[1]
  local source = type(c.source) == "table" and table.concat(c.source) or c.source
  return source .. " → " .. (c.outputs[1] and vim.trim(vim.iter({ c.outputs[1].text }):flatten():join("")) or "nothing")
end

local function open()
  local c = child.new({ setup = "vim.notify = function(m) _G.said = m end" })
  c.open({ { "a = 1", "code", "out" }, { "b = 2" } })
  function c.type(text)
    c.lua("vim.api.nvim_buf_set_lines(0, 1, 2, false, { ... })", text)
  end
  function c.ex(command)
    c.keys(":" .. command .. "<CR>")
  end
  return c
end

local c = open()
c.type("a = 2")
c.ex("1,2w! " .. c.path)
check(on_disk(c.path) == "a = 1 → out", "a part of a notebook doesn't replace it: " .. on_disk(c.path))
c.ex("w >> " .. c.path)
check(on_disk(c.path) == "a = 1 → out", "nor is text added to it")

c.ex("noautocmd w")
check(on_disk(c.path):find("^text") ~= nil, ":noautocmd w goes past the plugin")
c.ex("doautocmd CursorHold")
check(on_disk(c.path) == "a = 2 → out", "which is put right soon after: " .. on_disk(c.path))
check(c.lua("return vim.bo.filetype .. tostring(vim.bo.modified)") == "pythonfalse", "without disturbing the buffer")

local copy = c.path:gsub("%.ipynb$", "2.ipynb")
c.ex("saveas " .. copy)
c.type("a = 3")
c.ex("w")
check(on_disk(copy) == "a = 3 → out" and on_disk(c.path) == "a = 2 → out", ":saveas b.ipynb")

local script = c.path:gsub("%.ipynb$", ".py")
c.ex("saveas " .. script)
c.settle()
local function text(path)
  return table.concat(vim.fn.readfile(path), "|")
end
check(text(script) == "# %%|a = 3||# %%|b = 2", ":saveas a.py writes a script")
check(vim.uv.fs_realpath(c.lua("return nb.bufs[buf] == nil and vim.api.nvim_buf_get_name(0)")) == vim.uv.fs_realpath(script), "and the buffer is one")
c.keys("jcca = 4<Esc>")
c.ex("doautocmd CursorHold")
c.ex("w")
check(text(script) == "# %%|a = 4||# %%|b = 2" and on_disk(copy) == "a = 3 → out", "from then on")
check(c.lua("return vim.fn.maparg('<leader>jr', 'n')") == "", "without a notebook's keys")

c.ex("e fugitive:///repo/.git//0/a.ipynb")
check(c.lua("return nb.bufs[buf] == nil and vim.fn.line('$')") == 1, "a.ipynb inside a URL is left to other plugins")
c.ex("enew")
c.lua("vim.api.nvim_buf_set_lines(0, 0, -1, false, { '{', '}', 'x' })")
c.ex("w " .. copy .. ".ipynb")
check(text(copy .. ".ipynb") == "{|}|x", "a buffer that is no notebook can be written as one")
check(c.errors() == "", "no errors " .. c.errors())
c.stop()

-- a folder reached through a link: Neovim names files in it now by one path, now by the other
c = open()
local link = vim.fn.tempname()
vim.uv.fs_symlink(vim.fs.dirname(c.path), link, { junction = true })
c.ex("e " .. link .. "/" .. vim.fs.basename(c.path))
c.lua("vim.cmd.cd((...))", link)
c.ex("e linked.ipynb")
for _ = 1, 2 do
  c.type("b = 1")
  c.ex("w")
  check(on_disk(link .. "/linked.ipynb"):find("^b = 1") and not c.lua("return vim.bo.modified"), "saved through a link")
end
c.ex("e " .. link .. "/" .. vim.fs.basename(c.path))
c.type("a = 5")
c.ex("w")
check(on_disk(c.path) == "a = 5 → out" and not c.lua("return vim.bo.modified"), "also a file that was there")
check(c.lua("return _G.said") == vim.NIL, "without a word: " .. tostring(c.lua("return _G.said")))
c.stop()

-- a language server asks for the cells while a changed file is loaded again
c = open()
c.lua("vim.api.nvim_buf_attach(buf, false, { on_lines = function() cells.layout(buf) end })")
vim.fn.writefile({ (text(c.path):gsub("a = 1", "theirs = 1\\n2")) }, c.path)
c.ex("doautocmd FocusGained")
check(c.lua("return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '|')") == "# %%|theirs = 1|2||# %%|b = 2", "a file that changed on disk is loaded")
check(c.lua("return cells.layout(buf)[2].start") == 4, "and the cells are known")
c.type("mine = 1")
c.ex("w")
check(on_disk(c.path):find("^mine = 1\n2 → out") ~= nil, "it can be edited and saved: " .. on_disk(c.path))
check(c.errors() == "", "no errors " .. c.errors())
c.stop()

-- only the date is new: nothing is loaded, and undo stays
c = open()
c.type("mine = 1")
c.ex("w")
vim.uv.fs_utime(c.path, os.time() + 5, os.time() + 5)
c.ex("doautocmd FocusGained")
c.keys("u")
check(c.lua("return vim.fn.getline(2)") == "a = 1", "a touched file keeps the undo history")
c.keys("<C-r>")
-- changed for real, while there is no engine that knows
vim.uv.kill(c.engine(), "sigkill")
vim.wait(5000, function() return c.lua("return nb.bufs[buf].detached == true") end)
vim.fn.writefile({ (text(c.path):gsub("mine = 1", "theirs = 1")) }, c.path)
c.ex("w")
check(on_disk(c.path):find("^theirs = 1") ~= nil, "after a crash of the engine, too, :w doesn't write over the changes of others")
c.ex("w!")
check(on_disk(c.path):find("^mine = 1") ~= nil, ":w! does")
c.stop()

-- a save that fails keeps the buffer, whatever command it came from
for _, command in ipairs({ "wq", "x", "wqa", "xa", "wa | qa" }) do
  c = open()
  c.type("mine = 1")
  vim.fn.writefile({ (text(c.path):gsub("a = 1", "theirs = 1")) }, c.path)
  c.api("input", ":" .. command .. "<CR>")
  vim.wait(200)
  local alive, modified = pcall(c.api, "eval", "&modified")
  check(alive and modified == 1, (":%s after the file changed on disk"):format(command))
  check(on_disk(c.path) == "theirs = 1 → out", "the other change is still there")
  c.stop()
end

-- cells that go on while the notebook isn't shown
c = open()
c.type("print(1, flush=True); import time; time.sleep(1); print(2)")
c.lua("vim.o.hidden = false")
c.lua("require('uraynus.actions').run('cell')")
local function shown(text)
  return c.lua("local cs = nb.bufs[1].cells.cell1 return cs.rendered and vim.inspect(cs.rendered.lines)"):find(text, 1, true) ~= nil
end
vim.wait(20000, function()
  return shown('"1"') and c.lua("return nb.bufs[buf].cells.cell1.state") == "running"
end, 20)
c.ex("w")
check(on_disk(c.path):find("→ 1$") ~= nil, "a save while a cell runs has its output so far: " .. on_disk(c.path))
c.ex("e " .. c.path .. ".md")
vim.wait(20000, function()
  return shown('"2"')
end, 20)
check(c.lua("return vim.bo[1].modified"), "later output is an unsaved change")
c.ex("wa")
check(on_disk(c.path):find("→ 1\n2$") ~= nil, "output that comes while another file is shown is saved: " .. on_disk(c.path))
c.stop()
finish()
