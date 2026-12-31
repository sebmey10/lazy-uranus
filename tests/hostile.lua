-- A notebook from the internet must not run anything by being opened, nor talk to the
-- terminal: nvim --headless -u NONE -c "luafile tests/hostile.lua". No kernel needed.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

local ran = vim.fn.tempname()
local CODE = ("%%{system('touch %s')}"):format(ran) -- what 'statusline' would run
local ESCAPE = "\27]0;title\7" .. "\194\15531m" -- ESC, BEL and CSI as one character

---@param cells table[]
local function write(cells, metadata)
  local path = vim.fn.tempname() .. ".ipynb"
  for i, cell in ipairs(cells) do
    cell.id, cell.metadata = "c" .. i, cell.metadata or vim.empty_dict()
  end
  vim.fn.writefile({ vim.json.encode({ nbformat = 4, nbformat_minor = 5, metadata = metadata, cells = cells }) }, path)
  return path
end

local function open(c, path)
  c.lua("vim.v.errmsg = '' vim.cmd.edit(...)", path)
  c.settle()
  return c.lua("return vim.v.errmsg")
end

-- ───────────── code and codes for the terminal ─────────────
do
  local c = child.new({ setup = "vim.o.termguicolors = true" })
  local evil = ESCAPE .. CODE
  local path = write({
    {
      cell_type = "markdown",
      source = table.concat({
        "# Title " .. evil,
        "[a](http://a/" .. ESCAPE .. ") <a href='http://b/" .. ESCAPE .. "'>b</a> http://c/" .. ESCAPE .. " [d]",
        "![p](nothing" .. ESCAPE .. ".png) ![](\\\\server\\share\\x.png)",
        "[d]: http://d/" .. ESCAPE,
      }, "\n"),
    },
    {
      cell_type = "code",
      source = "x",
      execution_count = 1,
      metadata = { title = "t " .. evil },
      outputs = {
        { output_type = "stream", name = "stdout", text = evil },
        { output_type = "display_data", metadata = vim.empty_dict(), data = { ["text/html"] = "<b>" .. evil .. "</b>" } },
        {
          output_type = "display_data",
          metadata = vim.empty_dict(),
          data = { ["application/vnd.plotly.v1+json"] = { layout = { title = evil } } },
        },
        { output_type = "error", ename = "E" .. evil, evalue = evil, traceback = vim.empty_dict() },
      },
    },
  }, { kernelspec = { name = "python3", display_name = evil }, language_info = { name = "python" } })
  check(open(c, path) == "", "it opens without an error")
  local bad = c.lua([[
    local bad = {}
    for name, ns in pairs(vim.api.nvim_get_namespaces()) do
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
        local url = m[4].url
        if url and (url:find("%c") or url:find("\194[\128-\159]")) then
          bad[#bad + 1] = url
        end
      end
    end
    return bad
  ]])
  check(#bad == 0, "addresses of links hold no codes for the terminal: " .. vim.inspect(bad))
  c.lua([[
    vim.o.laststatus = 2
    vim.o.statusline = "%{%v:lua.require'uraynus'.status()%}"
    vim.o.tabline, vim.o.showtabline = vim.o.statusline, 2
  ]])
  c.keys("zMzR<C-w>v")
  c.keys("\\jo")
  c.settle()
  check(vim.uv.fs_stat(ran) == nil, "the kernel's name in the toolbar and a statusline is not run")
  check(c.errors() == "", "nothing failed: " .. c.errors())
  local said = c.lua([[
    local text = ...
    return require("uraynus.notify").sequence({ TERM = "foot" }, "a" .. text, text)
  ]], ESCAPE)
  local inside = said:match("^\27%]777;notify;(.*)\27\\$")
  check(inside and not inside:find("%c") and not inside:find("\194\155"), "a desktop message is only text")
  c.stop()
end

-- ───────────── odd metadata, and text that is slow to read ─────────────
do
  local c = child.new()
  for what, metadata in pairs({
    ["names that are no text"] = { kernelspec = { name = {}, display_name = { a = 1 } }, language_info = { name = 5 } },
    ["a language that is no file type"] = { kernelspec = { name = "../../x", display_name = "x\ny" }, language_info = { name = "a|b\nc" } },
    ["a list for a kernel"] = { kernelspec = { 1 }, language_info = { 2 } },
  }) do
    local err = open(c, write({ { cell_type = "code", source = "x", outputs = {}, execution_count = vim.NIL } }, metadata))
    check(err == "" and c.lua("return nb.bufs[buf] ~= nil"), "opens: " .. what .. " " .. err)
  end
  for what, text in pairs({
    stars = ("*"):rep(20000),
    words = ("*a "):rep(8000),
    brackets = ("["):rep(20000),
    ["nested links"] = ("["):rep(3000) .. "a" .. ("](b)"):rep(3000),
    ticks = ("` *a "):rep(4000),
    dollars = ("$a "):rep(8000),
    tags = ("<b>"):rep(5000),
    ["open tags"] = ("<a "):rep(8000),
    pipes = ("|"):rep(5000) .. "\n" .. ("|-"):rep(2500),
    quotes = (">"):rep(3000),
  }) do
    local start = vim.uv.hrtime()
    local err = open(c, write({ { cell_type = "markdown", source = text } }, vim.empty_dict()))
    local seconds = (vim.uv.hrtime() - start) / 1e9
    check(err == "" and seconds < 3, ("%s: %.1fs %s"):format(what, seconds, err:sub(1, 300)))
  end
  c.stop()
end

finish()
