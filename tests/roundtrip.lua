-- Random editing, running, undoing and saving: what is on disk after a save is what is on
-- the screen, output by output.
-- nvim --headless -u NONE -c "luafile tests/roundtrip.lua"   (LU_SEED=<n> does only that run)
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
local child = require("child")
local check, finish = child.report()

local function any(t)
  return t[math.random(#t)]
end

local edits = {
  "dd", "p", "P", "yyp", "u", "u", "u", "<C-r>", "<C-r>", "o# %%<Esc>", "Oprint('new')<Esc>", "ccy = 1<Esc>", "J", "3dd", "5dd", "x",
  ":silent! m+3<CR>", ":silent! m-6<CR>", ":t.<CR>", "Vjjd", "Vjp", "dG", "ggVG=", ":g/^$/d<CR>", "o# %% [markdown]<CR># text<Esc>",
  "i# %% <Esc>", ":%s/print/print/e<CR>", ":%!cat<CR>", ":undo 0<CR>", ":earlier 3<CR>", ":later 5<CR>", "dap", "ddkP",
}
local calls = {
  "actions.insert('below')", "actions.insert('above', 'markdown')", "actions.delete()", "actions.split()", "actions.merge_below()",
  "actions.move(1)", "actions.move(-1)", "actions.toggle_text()", "actions.clear(false)", "kernel.interrupt()", "nb.sync(buf)",
  "actions.run('cell')", "actions.run('cell')", "actions.run('cell')", "actions.run('all')", "actions.run('above')",
  "kernel.restart(false)", "KILL",
}
if vim.fn.executable("pgrep") == 0 then
  table.remove(calls)
end

--- The engine dies; what it had no copy of yet would be a fair loss, so give it the time.
local function kill_engine(c)
  local pid = vim.fn.system({ "pgrep", "-P", c.lua("return vim.fn.getpid()"), "uraynus" })
  if tonumber(pid) then
    vim.wait(2600)
    vim.uv.kill(tonumber(pid), "sigkill")
    vim.wait(100)
  end
end

--- Every cell as the user sees it.
local function on_screen(c)
  return c.lua([[
    local out = {}
    for i, x in ipairs(cells.layout(buf)) do
      local cs = x.kind == "code" and nb.bufs[buf].cells[x.id] or {} -- a text cell shows no output
      local lines = {}
      for _, line in ipairs(cs.rendered and cs.rendered.lines or {}) do
        lines[#lines + 1] = vim.iter(line):map(function(chunk) return chunk[1] end):join("")
      end
      local text = x.kind == "code" and x.text or ("\n" .. x.text):gsub("\n# ?", "\n"):sub(2)
      text = text:gsub("\\+%%%%", "%%%%") -- `# \%%` is an escaped marker
      out[i] = { id = x.id, kind = x.kind, text = text, count = cs.count, output = table.concat(lines, "\n") }
    end
    return out
  ]])
end

local function on_disk(path)
  local function join(s)
    return type(s) == "table" and table.concat(s) or s or ""
  end
  local out = {}
  for i, x in ipairs(vim.json.decode(table.concat(vim.fn.readfile(path), "\n"), { luanil = { object = true } }).cells) do
    local output = vim.iter(x.outputs or {}):map(function(o)
      return o.output_type == "error" and "Error" or join(o.text or o.data["text/plain"])
    end)
    out[i] = { id = x.id, kind = x.cell_type, text = join(x.source):gsub("\\+%%%%", "%%%%"), count = x.execution_count, output = output:join("\n") }
  end
  return out
end

local function tidy(cells)
  for _, x in ipairs(cells) do
    x.text = x.text:gsub("%s+$", "")
    x.output = x.output:gsub("%s*\n%s*", "\n"):gsub("%s+$", "")
    if x.output:find("Error") or x.output:lower():find("interrupt") then
      x.output = "error" -- its layout is the renderer's business
    end
  end
  return cells
end

local function run(c, path)
  local last = {}
  for step = 1, 150 do
    c.lua("vim.fn.cursor(math.random(vim.fn.line('$')), 1)")
    local edit = math.random() < 0.6 and any(edits) or any(calls)
    if vim.list_contains(edits, edit) then
      c.api("input", edit)
      c.api("eval", "1")
      c.api("eval", "1")
    elseif edit == "KILL" then
      kill_engine(c)
    else
      c.lua("local actions, kernel = require('uraynus.actions'), require('uraynus.kernel') " .. edit)
    end
    table.insert(last, edit)
    if math.random() < 0.15 then
      local where = ("step %d, after %s"):format(step, table.concat(vim.list_slice(last, #last - 12), " "))
      vim.wait(60)
      local quiet = vim.wait(20000, function()
        return not c.lua("local st = nb.bufs[buf] return nb.is_busy(st) or st.kernel.state == 'starting'")
      end, 20)
      if not quiet then
        return where .. ": a cell is still waiting"
      end
      c.lua("vim.cmd.write()")
      c.settle()
      if c.lua("return announced_loss") then
        return -- the engine died with the only copy of an output, and the user knows
      end
      local screen, disk = tidy(on_screen(c)), tidy(on_disk(path))
      for i = 1, math.max(#screen, #disk) do
        if #screen > 0 and not vim.deep_equal(screen[i], disk[i]) then
          return ("%s: cell %d: %s"):format(where, i, vim.inspect({ screen = screen[i], disk = disk[i] }))
        end
      end
    end
    if c.lua("return vim.fn.line('$')") < 6 then
      c.lua("vim.cmd('edit!')")
    end
  end
end

local first = os.time()
for seed = tonumber(vim.env.LU_SEED) or first, tonumber(vim.env.LU_SEED) or first + 3 do
  math.randomseed(seed)
  local c = child.new({ columns = 90, lines = 40, setup = "vim.notify = function(m) announced_loss = announced_loss or m:find('before it had a copy') end" })
  local list = {}
  for i = 1, 8 do
    list[i] = i % 4 == 0 and { ("text %d\n\nmore"):format(i), "markdown" }
      or { ("print('cell %d')\nx = %d\n\nx"):format(i, i), "code", i % 2 == 0 and "old " .. i .. "\n" or nil }
  end
  c.open(list)
  c.lua("vim.fn.setreg('\"', 'first\\n') math.randomseed(...)", seed)
  local problem = run(c, c.path)
  check(not problem, ("random work, seed %d: %s"):format(seed, problem or "the file has what is on the screen"))
  check(c.errors() == "", "no errors " .. c.errors())
  c.stop()
end
finish()
