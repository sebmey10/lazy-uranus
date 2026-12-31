-- Hours of work in a few seconds: random editing, running, undoing, saving, crashes and other
-- programs writing the file, with everything the plugin has open at once. After every save
-- the file is what is on the screen, no output is under the wrong cell, undo gives back the
-- very text, and nothing is left behind at the end.
-- nvim --headless -u NONE -c "luafile tests/roundtrip.lua"
--   LU_SEED=<n>  start with that seed       LU_RUNS=<n>  how many (default 2)
--   LU_STEPS=<n> steps per run (120)        LU_LAZYVIM=1 with the configuration in $NVIM_APPNAME
--   LU_SERVER=<url> also go to and fro between a Jupyter server and here
--   LU_ONLY=<pattern> only operations whose name has it (and plain edits)
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()
local LAZY = vim.env.LU_LAZYVIM ~= nil
local J = LAZY and " j" or "\\j"

local function any(t)
  return t[math.random(#t)]
end

-- ───────────── what the child runs to look after itself ─────────────
local setup = [==[
  _G.S = { said = {}, texts = {}, excused = {} }
  local nb, cells = require("uraynus.notebook"), require("uraynus.cells")
  if package.loaded.noice then
    require("noice").disable() -- it draws messages for a terminal, and wants vim.notify for itself
  end
  vim.ui.input = function(opts, cb) -- in the command line, also where a plugin has a window for it
    local ok, answer = pcall(vim.fn.input, { prompt = opts.prompt, default = opts.default, cancelreturn = "\1" })
    cb(ok and answer ~= "\1" and answer or nil)
  end
  vim.notify = function(m, level)
    if type(level) == "string" then level = vim.log.levels[level] end
    S.said[#S.said + 1] = { tostring(m), level or 2 }
  end
  vim.ui.select = function(items, opts, cb) -- any choice will do
    S.said[#S.said + 1] = { "select: " .. tostring(opts.prompt), 1 }
    vim.schedule(function() cb(items[math.random(#items)]) end)
  end

  if vim.env.LU_LOG then -- the events too
    require("uraynus.kernel")
    local rpc = require("uraynus.rpc")
    for name, fn in pairs(rpc.handlers) do
      rpc.handlers[name] = function(p)
        local brief = vim.tbl_extend("force", {}, p or {})
        brief.rendered = brief.rendered and #brief.rendered.lines
        vim.fn.writefile({ ("   %d %s %s"):format(vim.uv.now(), name, vim.inspect(brief, { newline = "", indent = "" })) }, vim.env.LU_LOG, "a")
        return fn(p)
      end
    end
    local request = rpc.request
    rpc.request = function(method, p, cb)
      if not vim.list_contains({ "configure", "snapshot", "maths" }, method) then
        vim.fn.writefile({ ("   %d → %s %s"):format(vim.uv.now(), method, vim.inspect(p.cells or p.what or p.path or "")) }, vim.env.LU_LOG, "a")
      end
      return request(method, p, cb)
    end
  end

  local function output(cs)
    local lines = {}
    for _, line in ipairs(cs.rendered and cs.rendered.lines or {}) do
      lines[#lines + 1] = vim.iter(line):map(function(chunk) return chunk[1] end):join("")
    end
    return table.concat(lines, "\n")
  end

  local function said(cs) -- without what a thread printed under it
    return (("\n" .. output(cs)):gsub("%s*\n%s*", "\n"):gsub("\nlate", ""):gsub("^%s+", ""):gsub("%s+$", ""))
  end

  --- What such a cell prints, or nil when that isn't clear.
  local function expected(text)
    local vars, out = {}, {}
    for _, line in ipairs(vim.split(text, "\n")) do
      local said, name = line:match("^print%(['\"]([%w ]*)['\"]%)$"), line:match("^print%((%w)%)$")
      local var, value = line:match("^(%w) = (%d+)$")
      if said then out[#out + 1] = said
      elseif name and vars[name] then out[#out + 1] = vars[name]
      elseif var then vars[var] = value
      elseif line:find("%S") then return nil end
    end
    return table.concat(out, "\n")
  end

  function S.wrong(buf)
    local st = nb.bufs[buf]
    for i, c in ipairs(cells.layout(buf)) do
      local cs = c.id and c.kind == "code" and st.cells[c.id]
      if cs and cs.rendered and cs.count and cs.ran == c.text and cs.state == "done" and not S.excused[c.id] and not cs.cleared then
        local want = expected(c.text)
        if want and said(cs) ~= want then
          return ("cell %d (%s) says %q but its code is %q"):format(i, c.id, output(cs), c.text)
        end
      end
    end
  end

  local read = nb.read
  nb.read = function(buf, ...)
    local st = nb.bufs[buf]
    read(buf, ...)
    st = nb.bufs[buf]
    S.texts = #vim.fn.undotree(buf).entries > 0 and S.texts or {}
    for _, c in ipairs(st and cells.layout(buf) or {}) do -- saved after an edit: that is not ours to judge
      local cs = c.id and st.cells[c.id]
      S.excused[c.id or c] = cs and expected(c.text) ~= nil and said(cs) ~= expected(c.text) or nil
    end
  end
  local call = nb.call
  nb.call = function(buf, method, ...)
    for _, cs in pairs(method == "clear" and nb.bufs[buf].cells or {}) do
      cs.cleared = cs.state == "running" or cs.state == "queued" -- what it had printed by then is gone
    end
    return call(buf, method, ...)
  end
  vim.api.nvim_create_autocmd("BufUnload", { callback = function() S.texts = {} end })
  vim.api.nvim_create_autocmd("User", { pattern = "UraynusCellDone", callback = function(ev) S.excused[ev.data.id] = nil end })

  --- Remember the text, to compare when undo comes back to it.
  function S.note(buf)
    if #vim.fn.undotree(buf).entries == 0 then
      S.texts = {} -- and the numbers don't start again
      return
    end
    S.texts[vim.fn.undotree(buf).seq_cur] = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end

  function S.on_screen(buf)
    local st, out = nb.bufs[buf], {}
    for i, x in ipairs(cells.layout(buf)) do
      local cs = x.kind == "code" and st.cells[x.id] or {} -- a text cell shows no output
      local text = x.kind == "code" and x.text or ("\n" .. x.text):gsub("\n# ?", "\n"):sub(2)
      text = text:gsub("\\+%%%%", "%%%%") -- `# \%%` is an escaped marker
      out[i] = { id = x.id, kind = x.kind, text = text, count = cs.count, output = output(cs) }
    end
    return out
  end

  --- The other programs' part: a notebook with one cell changed or added.
  function S.home(buf)
    vim.api.nvim_input("") -- wakes a pending operator
    if vim.api.nvim_get_current_buf() ~= buf then
      local win = vim.fn.bufwinid(buf)
      if win > 0 then vim.api.nvim_set_current_win(win) else vim.api.nvim_set_current_buf(buf) end
    end
  end
]==]

-- ───────────── what can happen ─────────────
local edits = {
  "dd", "p", "P", "yyp", "u", "u", "u", "<C-r>", "<C-r>", "o# %%<Esc>", "Oprint('new')<Esc>", "ccy = 1<Esc>", "J", "3dd", "5dd", "x",
  ":silent! m+3<CR>", ":silent! m-6<CR>", ":t.<CR>", "Vjjd", "Vjp", "dG", "ggVG=", ":g/^$/d<CR>", "o# %% [markdown]<CR># text<Esc>",
  "i# %% <Esc>", ":%s/print/print/e<CR>", ":%!cat<CR>", ":undo 0<CR>", ":earlier 3<CR>", ":later 5<CR>", "dap", "ddkP",
  "g-", "g-", "g+", ":earlier 2s<CR>", "gqap", "gwap", "Vjgq", ":%normal A <CR>", "ggdG", "vjjy", "A  # note<Esc>", "gUU", ">>", "<<",
  "o# - one<CR>two<CR><CR><Esc>", "o- item<CR><Esc>", "oprint('typed')<CR>x = 5<Esc>", "yapP", ":%s/cell/zell/e<CR>", "qqdd]jpq@q",
  "ix<Esc>u", ":sort<CR>", "vip:sort<CR>", "R# %% <Esc>", "~", ".", ".",
}
local keys = {
  "a", "b", "B", "d", "2d", "3d", "p", "P", "2p", "D", "2D", "y", "m", "t", "3t", "s", "M", "3M", "K", "J", "2K", "2J", "c", "C", "z", "l", "l",
  "r", "r", "2r", "n", "u", "e",
}
local M = {} ---@type table<string, fun(c: table, s: table): string?> name → does it, and says what it did

function M.edit(c)
  local e = any(edits)
  c.api("input", e)
  return e
end
function M.edit2(c)
  return M.edit(c)
end
function M.edit3(c)
  return M.edit(c)
end

local function press(count_and_key)
  local count, key = count_and_key:match("^(%d*)(.+)$")
  return count .. J .. key
end
function M.key(c)
  local k = press(any(keys))
  c.api("input", k)
  return k
end
function M.key2(c)
  return M.key(c)
end
function M.selection(c)
  local k = any({ "V", "Vj", "V5j", "V9k", "v3jl", "<C-v>2j", "VG", "vgg" }) .. press(any({ "d", "D", "m", "y", "t", "M", "K", "J", "r", "l" }))
  c.api("input", k)
  return k
end
function M.again(c)
  c.api("input", "." .. (math.random() < 0.3 and "." or ""))
end
function M.folds(c)
  local k = any({ "zc", "zo", "za", "zM", "zR", "zMzo" }) .. any({ "", "dd", "dd", "ddp", "yyp", ":m0<CR>", press("d"), press("r"), press("J"), press("t"), "u", "ddu" })
  c.api("input", k)
  return k
end
function M.heading(c)
  local k = ("o# %%%% [markdown]<CR># %s H%d<CR><CR># %%%%<CR>print('h')<Esc>"):format(("#"):rep(math.random(3)), math.random(9))
  c.api("input", k)
  return "heading"
end
function M.run_all(c)
  local k = press(any({ "R", "R", "X", "U", "0", "i", "i" }))
  c.api("input", k)
  return k
end
function M.output(c)
  c.api("input", press("o") .. any({ "q", "<Esc>", "yyq", "Gq" }) .. "<Esc>")
end
function M.windows(c)
  local k = any({ ":split<CR>", ":vsplit<CR>", ":only<CR>", ":only<CR>", "<C-w>w", ":close<CR>", ":tab split<CR>", ":tabonly<CR>", ":enew<CR>", ":vert resize 30<CR>", "<C-w>=" })
  c.api("input", k)
  return k
end
function M.variables(c)
  c.lua("require('uraynus.variables').open()")
  if math.random() < 0.3 then
    c.api("input", any({ "<CR>", "j<CR>", "jd", "q", "T" }) .. "<Esc>")
  end
end
function M.insert_run(c)
  c.api("input", "A<CR>" .. any({ "print('ins')", "pri", "# x", "x = 3" }) .. any({ "<C-CR>", "<S-CR>" }) .. "<Esc>")
end
function M.quick(c) -- without waiting for anything
  c.api("input", press("r") .. "dd" .. press("n") .. "u" .. press("J") .. press("i") .. "p")
end
function M.save(c)
  c.lua("vim.cmd('silent! write')")
end
function M.reload(c)
  c.lua("vim.cmd('silent! edit!')")
end
function M.async_read(c, s)
  c.lua("nb.sync(...)", s.buf)
end
function M.input(c, s)
  c.api("input", "o# %%<CR>print('got', input('name? '))<Esc>" .. press("r"))
  local asked = vim.wait(4000, function()
    return c.api("get_mode").mode:find("^[cr]") ~= nil or #c.lua("return S.said") > 200 or not c.lua("return nb.is_busy(nb.bufs[...] or {cells={},kernel={}})", s.buf)
  end, 20)
  local how = asked and c.api("get_mode").mode == "c" and any({ "bob<CR>", "<Esc>", "<C-c>", "<CR>" }) or press("i")
  c.api("input", how)
  return "input() → " .. how
end
function M.kernel_dies(c)
  c.api("input", "o# %%<CR>import os; os._exit(1)<Esc>" .. press("r"))
end
function M.sleeps(c)
  c.api("input", "o# %%<CR>import time; time.sleep(0.5); print('slept')<Esc>" .. press("r"))
end
function M.thread(c, s)
  s.thread = true
  c.api("input", "o# %%<CR>import threading, time; threading.Thread(target=lambda: [time.sleep(0.2), print('late')]).start()<Esc>" .. press("r"))
end
function M.engine_dies(c, s)
  local pid = c.engine()
  if pid then
    s.killed = true
    vim.wait(3100) -- what it had no copy of yet would be a fair loss
    vim.uv.kill(pid, "sigkill")
    if math.random() < 0.7 then
      vim.wait(100)
    end
  end
end

--- An answer of the child: nil comes as vim.NIL.
local function told(answer)
  return answer ~= vim.NIL and answer or nil
end

local function read_json(path)
  return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
end
--- Another program writes the file. The user then picks a side.
function M.other_program(c, s)
  local json = read_json(s.path)
  local what = any({ "add", "drop", "change", "touch" })
  if what == "add" then
    table.insert(json.cells, math.random(#json.cells + 1), {
      id = "x" .. math.random(1e6), cell_type = "code", metadata = vim.empty_dict(), execution_count = 7,
      source = { "print('other')" }, outputs = { { output_type = "stream", name = "stdout", text = { "other\n" } } },
    })
  elseif what == "drop" then
    table.remove(json.cells, math.random(#json.cells))
  elseif what == "change" and #json.cells > 0 then
    local cell = any(json.cells)
    cell.source, cell.outputs, cell.execution_count = { "z = 1" }, cell.cell_type == "code" and {} or nil, cell.cell_type == "code" and vim.NIL or nil
  end
  vim.fn.writefile({ vim.json.encode(json) }, s.path .. "~")
  assert(vim.uv.fs_rename(s.path .. "~", s.path))
  local modified = c.lua("return vim.bo[...].modified", s.buf)
  local how = modified and any({ "write!", "edit!" }) or "doautocmd FocusGained"
  c.lua("vim.cmd('silent! ' .. ...)", how)
  s.may_fail = true
  return what .. " + " .. how
end
function M.saveas(c, s)
  local path = vim.fs.dirname(s.path) .. "/" .. math.random(1e6) .. ".ipynb"
  if math.random() < 0.5 then
    c.lua("vim.cmd('silent saveas! ' .. ...)", path)
    vim.fn.delete(s.path)
    s.path = path
    return "saveas"
  end
  c.lua("vim.cmd('silent write')") -- moved by a file explorer
  if vim.uv.fs_rename(s.path, path) then
    c.lua([[
      local old, path = ...
      vim.cmd.edit(path)
      vim.api.nvim_buf_delete(old, { force = true })
    ]], s.buf, path)
    s.path, s.buf = path, c.lua("return buf")
    c.lua("S.buf = buf S.texts = {}")
  end
  return "moved"
end
function M.undo_check(c, s)
  local problem = told(c.lua([[
    local buf = ...
    S.home(buf)
    local all = vim.tbl_keys(S.texts)
    if #all == 0 or #vim.fn.undotree(buf).entries == 0 then return end
    local seq = all[math.random(#all)]
    local ok, err = pcall(vim.cmd, "silent undo " .. seq)
    if not ok then return not err:find("E830") and seq .. ": " .. err or nil end -- the text before the first change is 0
    local now = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    if now ~= S.texts[seq] then return ("undo %d gave\n%s\n── instead of ──\n%s"):format(seq, now, S.texts[seq]) end
  ]], s.buf))
  s.problem = problem and "undo: " .. problem
end
function M.colors(c)
  c.lua("vim.cmd.colorscheme(...)", any({ "default", "habamax", "quiet" }))
end
-- Not with Treesitter's folds: they remember the lines of an unloaded buffer (E315 in Neovim)
M.bunload = not LAZY and function(c, s)
  c.lua("vim.cmd('silent write') vim.cmd('enew') vim.cmd('bunload! ' .. ...) vim.cmd('buffer ' .. ...)", s.buf)
end or nil
if vim.env.LU_SERVER then
  function M.server(c)
    if math.random() < 0.6 then
      c.lua("require('uraynus.remote').connect(...)", vim.env.LU_SERVER)
      vim.wait(500)
      return "connect"
    end
    c.lua("require('uraynus.remote').disconnect()")
    return "disconnect"
  end
end

local often = { edit = 9, edit2 = 9, edit3 = 9, key = 9, key2 = 9, selection = 6, folds = 5, again = 3, undo_check = 4, save = 3, quick = 2, insert_run = 3 }
local names = {}
for name in pairs(M) do
  if not vim.env.LU_ONLY or name:find("edit") or name:find(vim.env.LU_ONLY) then
    for _ = 1, often[name] or 1 do
      names[#names + 1] = name
    end
  end
end
table.sort(names)

-- ───────────── is it still right? ─────────────
local function on_disk(path)
  local function join(s)
    return type(s) == "table" and table.concat(s) or s or ""
  end
  local out, ids = {}, {}
  for i, x in ipairs(vim.json.decode(table.concat(vim.fn.readfile(path), "\n"), { luanil = { object = true } }).cells) do
    local output = vim.iter(x.outputs or {}):map(function(o)
      return o.output_type == "error" and "Error" or join(o.text or o.data["text/plain"])
    end)
    out[i] = { id = x.id, kind = x.cell_type, text = join(x.source):gsub("\\+%%%%", "%%%%"), count = x.execution_count, output = output:join("\n") }
    if ids[x.id] then
      out.twice = x.id
    end
    ids[x.id] = true
  end
  return out
end

local function tidy(cells)
  for _, x in ipairs(cells) do
    x.text = x.text:gsub("[%s]+$", "")
    x.output = x.output:gsub("%s*\n%s*", "\n"):gsub("%s+$", "")
    if x.output:find("Error") or x.output:lower():find("interrupt") or x.output:find("^stopped") or x.output:find("\nstopped") then
      x.output = "error" -- its layout is the renderer's business
    end
  end
  return cells
end

--- Errors and what must not be said.
local function complaints(c, s)
  local errors = c.errors():gsub("E444: [^\n]*\n?", ""):gsub("E211: [^\n]*\n?", ""):gsub("E490: [^\n]*\n?", "")
    :gsub("E315: [^\n]*\n?", "")
  -- :close with one window, a file that was moved, zo without a fold; Treesitter's folds of a
  -- buffer that was unloaded (in Neovim, also with any other Python file)
  if errors ~= "" then
    return errors
  end
  for _, said in ipairs(c.lua("local t = S.said S.said = {} return t")) do
    local text, level = said[1], said[2]
    s.lost = s.lost or text:find("before it had a copy") ~= nil
    local fine = text:find("engine stopped") or text:find("kernel died") or text:find("The kernel ") or text:find("changed on disk")
      or text:find("changed by another program") or text:find("was changed on disk")
    fine = fine or text:find("^pyright: %-32603") -- it trips over its own feet
    if level >= vim.log.levels.ERROR and not fine or text:find("didn't work") or text:find("stack traceback") then
      return text
    end
  end
end

--- Is every window drawn as it would be from scratch? How far the text is scrolled is not the
--- question.
local function same_picture(c)
  c.lua([[
    vim.o.ruler = false
    vim.cmd("echo ''")
    require("uraynus.variables").close()
    S.at = {}
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        vim.api.nvim_win_close(win, true)
      else
        S.at[win] = vim.api.nvim_win_call(win, vim.fn.winsaveview)
      end
    end
  ]])
  local function windows()
    return c.lua([[
      vim.cmd.redraw()
      local out = {}
      for i, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local at, rows = vim.fn.getwininfo(win)[1], {}
        for r = 1, at.height do
          local t = {}
          for k = 1, at.width do t[k] = vim.fn.screenstring(at.winrow + r - 1, at.wincol + k - 1) end
          rows[r] = table.concat(t):gsub("%s+$", ""):gsub("%d+%.?%d* ?m?s", "")
          if vim.fn.has("nvim-0.13") == 0 then
            rows[r] = rows[r]:gsub("^ *%d+%f[%D]", "") -- it numbers the first line wrong below virtual lines
          end
        end
        out[i] = rows
      end
      return out
    ]])
  end
  local before = windows()
  c.lua("view.reset_all()")
  c.settle()
  c.lua("for win, at in pairs(S.at) do vim.api.nvim_win_call(win, function() vim.fn.winrestview(at) end) end")
  for i, rows in ipairs(windows()) do
    local same = #rows < 20
    for shift = -14, 14 do
      local differs = false
      for r = 3 + math.max(0, -shift), #rows - 2 - math.max(0, shift) do
        differs = differs or before[i][r] ~= rows[r + shift]
      end
      same = same or not differs
    end
    if not same then
      local function text(t) return table.concat(t, "\n") .. "\n" end
      return "drawn from scratch it looks different:\n" .. vim.diff(text(before[i]), text(rows), { ctxlen = 2 })
    end
  end
end

local function quiet(c, s)
  return vim.wait(20000, function()
    if c.api("get_mode").mode == "c" then -- a cell with input() ran again
      c.api("input", "x<CR>")
    end
    return not c.lua("local st = nb.bufs[...] return st and (nb.is_busy(st) or st.kernel.state == 'starting')", s.buf)
  end, 20)
end

--- Back in the notebook's window, in normal mode.
local function home(c, s)
  for _ = 1, 9 do
    local mode = c.api("get_mode")
    if mode.mode == "n" and not mode.blocking then
      break
    end
    c.api("input", "<Esc>")
    vim.wait(20)
  end
  c.lua("S.home(...)", s.buf)
end

local function verify(c, s)
  if not quiet(c, s) then
    return "a cell is still waiting: " .. c.lua([[
      local st, waiting = nb.bufs[...], {}
      for _, x in ipairs(cells.layout(...)) do
        local cs = st.cells[x.id or ""] or {}
        if cs.state == "running" or cs.state == "queued" then
          waiting[#waiting + 1] = { x.text, cs.state, asking = cs.asking }
        end
      end
      return vim.inspect({ st.kernel, waiting, vim.fn.mode(1), vim.api.nvim_get_current_buf(), ... })
    ]], s.buf)
  end
  c.lua("vim.cmd(...)", s.may_fail and "silent write!" or "silent write")
  s.may_fail = false
  if s.thread then -- it may still have something to say
    vim.wait(1000)
    c.lua("vim.cmd('silent write')")
    s.thread = nil
  end
  c.settle()
  local problem = complaints(c, s)
  if problem then
    return problem
  elseif s.lost then
    return "", true -- the engine died with the only copy of an output, and the user knows
  end
  problem = told(c.lua("return S.wrong(...)", s.buf))
  if problem then
    return problem
  end
  local screen, disk = tidy(c.lua("return S.on_screen(...)", s.buf)), tidy(on_disk(s.path))
  if disk.twice then
    return "two cells have the id " .. disk.twice
  end
  for i = 1, math.max(#screen, #disk) do
    if #screen > 0 and not vim.deep_equal(screen[i], disk[i]) then
      return ("cell %d: %s"):format(i, vim.inspect({ screen = screen[i], disk = disk[i] }))
    end
  end
  return not LAZY and same_picture(c) or nil -- language servers have their say at any moment
end

local function run(c, s, steps)
  local last = {}
  local function where(step, what)
    return ("step %d, after %s:\n%s"):format(step, table.concat(vim.list_slice(last, #last - 14), "  ·  "), what)
  end
  for step = 1, steps do
    home(c, s)
    c.lua("vim.fn.cursor(math.random(vim.fn.line('$')), 1)")
    local name = any(names)
    if vim.env.LU_LOG then
      vim.fn.writefile({ step .. " " .. name }, vim.env.LU_LOG, "a")
    end
    local start = vim.uv.hrtime()
    local ok, did = pcall(M[name], c, s)
    if not ok then
      return where(step, name .. ": " .. tostring(did))
    end
    table.insert(last, did or name)
    if vim.env.LU_LOG then
      vim.fn.writefile({ step .. " " .. last[#last] }, vim.env.LU_LOG, "a")
    end
    if math.random() < 0.8 then
      c.api("eval", "1")
      local mode = c.api("get_mode")
      if not mode.blocking and mode.mode ~= "c" then
        c.lua("S.note(...)", s.buf)
      end
    end
    local took = (vim.uv.hrtime() - start) / 1e6
    if took > (vim.env.LU_SLOW and tonumber(vim.env.LU_SLOW) or 3000) and not vim.list_contains({ "input", "engine_dies", "server" }, name) then
      return where(step, ("it took %d ms"):format(took))
    end
    if s.problem then
      return where(step, s.problem)
    end
    if math.random() < 0.15 then
      vim.wait(60)
      home(c, s)
      local problem, over = verify(c, s)
      if over then
        return
      elseif problem then
        return where(step, problem)
      end
    end
    if c.lua("return vim.api.nvim_buf_line_count(...)", s.buf) < 6 then
      home(c, s)
      c.lua("vim.fn.writefile({ ... }, vim.api.nvim_buf_get_name(buf)) vim.cmd('silent edit!')", s.original)
    end
  end
end

--- What is left of a run once its Neovim is gone.
local function leftovers(tag, dir, path)
  local out = {}
  vim.wait(vim.fn.has("linux") == 1 and 4000 or 0, function()
    out = vim.fn.systemlist("grep -lsa 'LU_TAG=" .. tag .. "' /proc/[0-9]*/environ")
    out = vim.tbl_filter(function(p)
      return not vim.fn.readfile(p:gsub("environ", "stat"))[1]:find(") Z") -- waits for its parent
    end, out)
    return #out == 0
  end, 100)
  for i, p in ipairs(out) do
    out[i] = "process " .. table.concat(vim.fn.readfile(p:gsub("environ", "cmdline"), "b"), " "):gsub("\n", " ")
  end
  vim.list_extend(out, vim.fn.glob(dir .. "/state/lazy-uraynus/recovery/*", false, true))
  for _, f in ipairs(vim.fn.glob(dir .. "/work/{*,.[^.]*}", false, true)) do
    if f ~= path then
      out[#out + 1] = f
    end
  end
  return out
end

local first = tonumber(vim.env.LU_SEED) or os.time()
for seed = first, first + (tonumber(vim.env.LU_RUNS) or 2) - 1 do
  math.randomseed(seed)
  local dir = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(dir .. "/work", "p")
  local tag = ("%d-%d"):format(vim.fn.getpid(), seed)
  local c = child.new({
    columns = 90, lines = 40, setup = setup, own_config = LAZY,
    env = { XDG_STATE_HOME = dir .. "/state", LU_TAG = tag, PYTHONUNBUFFERED = "" },
  })
  c.pid = c.lua("return vim.fn.getpid()")
  local list = {}
  for i = 1, 9 do
    local n = math.random(99)
    list[i] = i % 4 == 0 and { ("%s part %d\n\nmore"):format(("#"):rep(i / 4), i), "markdown" }
      or { ("print('cell %d')\nx = %d\n\nprint(x)"):format(i, n), "code", i % 2 == 0 and ("cell %d\n%d\n"):format(i, n) or nil }
  end
  c.open(list, dir .. "/work/a.ipynb")
  local s = { path = c.path, buf = c.lua("return buf"), original = table.concat(vim.fn.readfile(c.path), "\n") }
  c.lua("vim.fn.setreg('\"', 'first\\n') math.randomseed(...)", seed)
  if seed % 3 == 0 then
    c.lua("vim.fn.timer_start(1000, function() if vim.fn.mode() == 'n' then vim.cmd('silent! wall') end end, { ['repeat'] = -1 })")
  end
  local ran, problem = pcall(run, c, s, tonumber(vim.env.LU_STEPS) or 120)
  problem = (not ran or problem and problem ~= "") and problem or nil
  check(not problem, ("seed %d: %s"):format(seed, problem or "the file has what is on the screen"))
  if ran then
    home(c, s)
    pcall(c.api, "command", any({ "qa!", "silent! wqa", "cq" })) -- it is gone before it can answer
    pcall(c.api, "command", "qa!") -- :wqa stays while a cell runs
  end
  c.stop()
  local left = leftovers(tag, dir, s.path)
  if s.killed then -- it couldn't take away what it kept for just that
    left = vim.tbl_filter(function(f) return not f:find("/recovery/") end, left)
  end
  check(#left == 0, "nothing is left behind " .. table.concat(left, "\n"))
  vim.fn.delete(dir, "rf")
end
finish()
