-- A notebook buffer: reading and writing the .ipynb through the engine, and the state kept
-- for it. What the cells are is in cells.lua, how they look in view.lua, what one can do
-- with them in actions.lua.
local api = vim.api
local config = require("uraynus.config")
local cells = require("uraynus.cells")
local recovery = require("uraynus.recovery")
local rpc = require("uraynus.rpc")
local ui = require("uraynus.ui")
local view = require("uraynus.view")

local M = {}

---@class uraynus.CellState what is known about a cell besides its text
---@field state? "queued"|"running"|"done"|"error"|"aborted"|"idle"
---@field count? integer
---@field rendered? {lines: table, images: table, files: table, truncated: integer, error?: table}
---@field next? table the output to show soon in place of `rendered`
---@field started? number
---@field elapsed? number seconds
---@field ran? string source the output belongs to
---@field runs? string source it was told to run last: `ran`, once it is its turn
---@field folded? boolean output hidden
---@field earlier? boolean the kernel that made the output is gone
---@field stopping? boolean the interrupt is on its way
---@field asking? boolean waits for an answer to input()
---@field follow? true|string keep the output in view as it grows: the cell was run by itself
---  (string: where the window was scrolled to for that)

---@class uraynus.Buf
---@field nb string absolute path: the notebook's name for the engine
---@field comment string comment leader of the notebook's language
---@field cells table<string, uraynus.CellState> by cell id; kept for deleted cells, undo brings them back
---@field kernel {state: string, display_name?: string, python?: string, gpu?: string}
---@field path string the file as it was last read or written
---@field disk? string stamp of the file when it was last read or written
---@field detached? boolean the engine that knew this notebook is gone
---@field folds? table<string, string> what Jupyter had folded, until a window shows it
---@field layout uraynus.Cell[] see cells.lua, like everything below
---@field ids table<integer, string> extmark → cell id

---@type table<integer, uraynus.Buf>
M.bufs = {}

M.layout = cells.layout
M.cell_at = cells.cell_at

function M.run(...)
  return require("uraynus.actions").run(...)
end

function M.is_busy(st)
  return require("uraynus.kernel").is_busy(st)
end

--- The notebook with this path.
---@return integer? buf, uraynus.Buf?
function M.by_path(path)
  for buf, st in pairs(M.bufs) do
    if st.nb == path then
      return buf, st
    end
  end
end

--- The notebook in the current window.
---@return integer? buf, uraynus.Buf?
function M.current()
  local buf = api.nvim_get_current_buf()
  local st = M.bufs[buf]
  if not st then
    ui.notify("This is not a notebook", "WARN")
    return nil
  end
  return buf, st
end

-- ───────────────────────────── the engine ─────────────────────────────

local function is_lost(err)
  for _, text in ipairs({ "notebook is not open", "engine exited", "engine is not running" }) do
    if err and err:find(text, 1, true) then
      return true
    end
  end
  return false
end

local function file_of(buf)
  return vim.fn.fnamemodify(api.nvim_buf_get_name(buf), ":p")
end

--- The same file always as the same path. The folder may be reached through a symlink (or a
--- short name like `RUNNER~1`): autocommands name the real one, a buffer keeps what was typed.
local function full_path(path)
  local dir = vim.fs.dirname(path)
  local as_is = { expand_env = false } -- a folder can be called `$x`
  return vim.fs.normalize(vim.fs.joinpath(vim.uv.fs_realpath(dir) or dir, vim.fs.basename(path)), as_is)
end

--- Is this the path of the buffer's own file?
local function is_own(buf, path)
  return full_path(path) == full_path(file_of(buf))
end

--- The path by which the engine knows this file, if it is the one it has read.
local function known_path(buf, path)
  local known = M.bufs[buf].path
  return full_path(path) == full_path(known) and known or path
end

local function text_and_ids(buf)
  return { lines = api.nvim_buf_get_lines(buf, 0, -1, false), markers = cells.markers(buf) }
end

--- A cell as `open` describes it.
---@return uraynus.CellState
local function state_of(c)
  local busy = c.state == "running" or c.state == "queued"
  return { count = c.count, rendered = c.rendered, state = busy and c.state or c.count and "done" or nil }
end

--- Hand an open buffer to an engine that doesn't know it (the last one crashed). Unsaved
--- edits, cell ids and the outputs on screen stay.
---@return boolean ok, string? err
function M.reattach(buf)
  local st = M.bufs[buf]
  local params = vim.tbl_extend("error", { path = known_path(buf, file_of(buf)), recover = true }, text_and_ids(buf))
  local res, err = rpc.request_sync("open", params)
  local lost = 0
  if res then
    -- what is on screen stays, also when the engine's copy was a moment older
    local known, live = {}, {}
    for _, c in ipairs(cells.layout(buf)) do
      live[c.id or c] = true
    end
    for _, c in ipairs(res.cells) do
      known[c.cell] = c
      if not live[c.cell] then
        st.cells[c.cell] = state_of(c)
      end
    end
    for id, cs in pairs(st.cells) do
      local copy = known[id] or {}
      if live[id] and cs.rendered and not (cs.count == copy.count and vim.deep_equal(cs.rendered, copy.rendered)) then
        lost = lost + 1
      elseif not live[id] and not known[id] then
        st.cells[id] = nil -- undo brings the cell back, but not its output
      end
    end
    st.nb, params.nb = res.nb, res.nb
    res, err = rpc.request_sync("sync", params)
  end
  if not res then
    return false, err
  end
  st.detached = nil
  cells.set_markers(buf, res.markers)
  if lost > 0 then
    ui.notify(("The notebook engine stopped before it had a copy of %d output(s) on screen. Run those cells again before you save."):format(lost), "WARN")
  end
  return true
end

--- Ask the engine something about a notebook and wait for the answer.
---@return any result, string? err
function M.call(buf, method, params)
  local st = M.bufs[buf]
  for attempt = 1, 2 do
    if st.detached then
      local ok, err = M.reattach(buf)
      if not ok then
        return nil, err
      end
    end
    -- another engine may have another name for it
    params = vim.tbl_extend("force", params or {}, { nb = st.nb })
    local res, err = rpc.request_sync(method, params)
    if attempt == 2 or not is_lost(err) then
      return res, err
    end
    st.detached = true
  end
end

--- The same without waiting. `done` gets the result; errors are shown, or given to `failed`.
---@param done? fun(result: any)
---@param failed? fun(err: string)
function M.send(buf, method, params, done, failed)
  local st = M.bufs[buf]
  local again = not st.detached
  if st.detached then
    local ok, err = M.reattach(buf)
    if not ok then
      return ui.notify(tostring(err), "ERROR")
    end
  end
  params = vim.tbl_extend("force", params or {}, { nb = st.nb })
  rpc.request(method, params, function(err, res)
    vim.schedule(function()
      if again and is_lost(err) and M.bufs[buf] == st then
        st.detached = true -- the engine died just before
        M.send(buf, method, params, done, failed)
      elseif err and failed then
        failed(err)
      elseif err then
        ui.notify(err, "ERROR")
      elseif done then
        done(res)
      end
    end)
  end)
end

--- Text above the first `# %%` is a cell too: give it a line of its own, for its top edge and
--- to keep its id on. Blank lines there are nothing.
local function complete_first(buf)
  local first = cells.layout(buf)[1]
  if first and not first.row then
    api.nvim_buf_set_lines(buf, 0, 0, false, { M.bufs[buf].comment .. " %%" })
  elseif first and first.start > 0 then
    api.nvim_buf_set_lines(buf, 0, first.start, false, {})
  end
end

--- Tell the engine the buffer's text, so that it knows every cell. New cells get an id.
---@param method? "sync"|"save"
---@param opts? {path: string, force: boolean, rename: boolean} for "save", see docs/PROTOCOL.md
---@return table? result, string? err
function M.sync(buf, method, opts)
  complete_first(buf)
  local params = vim.tbl_extend("error", text_and_ids(buf), opts or {})
  local res, err = M.call(buf, method or "sync", params)
  if res then
    cells.set_markers(buf, res.markers)
  end
  return res, err
end

-- ───────────────────────────── reading ─────────────────────────────

--- Run other plugins' autocommands without letting their errors break us.
local function fire(event, buf)
  local ok, err = pcall(api.nvim_exec_autocmds, event, { buffer = buf, modeline = false })
  if not ok then
    ui.notify(("A %s autocommand failed: %s"):format(event, err), "WARN")
  end
end

local function stamp(path)
  local stat = vim.uv.fs_stat(path)
  return stat and ("%d.%d:%d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size)
end

--- Put the text and outputs of an opened notebook in its buffer.
---@param old? uraynus.Buf what was known before it was loaded again
local function fill(buf, res, old)
  local st = M.bufs[buf]
  local lines = res.lines
  if #lines == 0 or lines[#lines]:find("^%s*" .. vim.pesc(st.comment) .. "%s*%%%%") then
    lines[#lines + 1] = "" -- an empty last cell needs a line to type on
  end
  local undolevels = vim.bo[buf].undolevels
  vim.bo[buf].undolevels = -1
  vim.bo[buf].modifiable = true
  local marks = vim.fn.getmarklist(buf) -- and the last cursor position: they are about the text to come
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  for _, m in ipairs(marks) do
    vim.fn.setpos(m.mark, m.pos)
  end
  vim.bo[buf].undolevels = undolevels
  vim.bo[buf].modified = false
  for _, c in ipairs(res.cells) do
    st.cells[c.cell] = state_of(c)
    st.cells[c.cell].earlier = st.kernel.state == "off" -- made by a kernel that is gone
    st.cells[c.cell].folded = res.folds[c.cell] == "output"
  end
  cells.reset(buf, res.markers)
  for _, c in ipairs(cells.layout(buf)) do
    local cs = st.cells[c.id]
    if cs and cs.count then
      cs.ran = c.text -- saved outputs are taken to match the saved code
    end
  end
  for id, before in pairs(old and old.cells or {}) do
    local cs = st.cells[id]
    if cs and (cs.state == "running" or cs.state == "queued") then
      cs.runs, cs.ran, cs.started = before.runs, before.ran, before.started -- the code and the clock it runs with
    end
  end
end

--- The file of an open notebook got another name (a file explorer, `git mv`), and this is
--- it: the kernel goes on with it.
---@return uraynus.Buf? moved
local function follow_move(path)
  local now = stamp(path)
  for _, st in pairs(M.bufs) do
    if now and st.disk == now and not st.detached and not vim.uv.fs_stat(st.path) then
      rpc.request_sync("moved", { nb = st.nb, path = path })
      -- a buffer with the old name that stays open is another notebook from now on
      st.nb, st.detached = st.nb .. " (moved away)", true
      return st
    end
  end
end

--- Load a notebook into a buffer (`:edit`, `:edit!`, changed on disk).
---@param recover? boolean the unsaved changes a crash left behind, not the file
function M.read(buf, path, recover)
  path = vim.fn.fnamemodify(path, ":p")
  if not rpc.start() then
    return require("uraynus.install").read_when_ready(buf)
  end
  require("uraynus.prose").set_options(buf, "code")
  -- LazyVim loads nvim-lspconfig on BufReadPre; a BufReadCmd suppresses it
  fire("BufReadPre", buf)
  local moved = follow_move(path)
  local params = { path = path, reload = true, recover = recover }
  local res, err = rpc.request_sync("open", params, 30000)
  if is_lost(err) then -- it died a moment ago: that says nothing about the file
    res, err = rpc.request_sync("open", params, 30000)
  end
  if not res then
    M.detach(buf)
    return recovery.open_raw(buf, path, err)
  end
  local old = M.bufs[buf]
  M.bufs[buf] = {
    nb = res.nb,
    comment = res.comment,
    cells = {},
    kernel = { state = res.kernel_state or "off", display_name = res.kernel, python = res.python },
    path = path,
    disk = stamp(path),
    attached = old and old.attached,
    folds = res.folds,
  }
  cells.init(M.bufs[buf]) -- language servers ask for the cells while the text is put in
  fill(buf, res, old or moved)
  if old and old.nb ~= res.nb and not M.by_path(old.nb) then
    rpc.request("close", { nb = old.nb }) -- `:file other.ipynb | edit`
  end
  vim.bo[buf].swapfile = false
  if vim.bo[buf].bufhidden == "" then
    vim.bo[buf].bufhidden = "hide" -- cells go on while another file is shown, also with 'nohidden'
  end
  vim.b[buf].uraynus = true
  vim.b[buf].uraynus_ft = res.filetype -- for filetype detection (plugin/uraynus.lua)
  M.attach(buf)
  require("uraynus.lsp").use_python(buf, res.python)
  -- Filetype detection, LazyVim's "LazyFile" plugins (LSP, gitsigns, …) and the last cursor
  -- position all hang off BufReadPost, which a BufReadCmd suppresses too.
  fire("BufReadPost", buf)
  if not old and api.nvim_buf_is_valid(buf) then
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
      if api.nvim_win_get_cursor(win)[1] == 1 then
        api.nvim_win_set_cursor(win, { 2, 0 }) -- in the cell, not on its edge
      end
    end
  end
  if api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype ~= res.filetype then
    vim.bo[buf].filetype = res.filetype
  end
  require("uraynus.prose").set_options(buf)
  vim.bo[buf].readonly = vim.uv.fs_stat(path) ~= nil and not vim.uv.fs_access(path, "W")
  vim.bo[buf].modified = recover or require("uraynus.kernel").is_waiting(M.bufs[buf])
  recovery.attach(buf, function()
    return vim.tbl_extend("error", { nb = M.bufs[buf].nb }, text_and_ids(buf))
  end)
  recovery.opened(buf, res, function()
    M.read(buf, path, true)
  end)
end

--- Does the file hold the buffer's text?
local function holds_text(buf, path)
  local f = io.open(path, "rb")
  local text = f and f:read("*a")
  if f then
    f:close()
  end
  text = text and text:gsub("\r\n", "\n")
  return text == table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n") .. "\n"
end

--- A write that went past us left the buffer's text in the file: `:noautocmd write`, or
--- `autocmd InsertLeave * write` without `++nested`. Put the notebook back.
---@return boolean mended
function M.mend(buf)
  local st = M.bufs[buf]
  local path = api.nvim_buf_get_name(buf)
  return st.disk ~= nil and stamp(path) ~= st.disk and holds_text(buf, path) and M.save(buf, path, true)
end

--- Load the notebook again when another program changed the file (git checkout, Jupyter in
--- a browser, …).
function M.check_disk(buf)
  local st = M.bufs[buf]
  local path = api.nvim_buf_get_name(buf)
  local now = stamp(path)
  if not st.disk or not now or now == st.disk or M.mend(buf) then
    return
  end
  st.disk = now
  if not st.detached and M.call(buf, "changed_on_disk") == false then
    return -- only its date is new: nothing to load, and undo stays
  end
  local name = vim.fn.fnamemodify(path, ":~:.")
  if vim.bo[buf].modified then
    ui.notify(name .. " changed on disk, and you have unsaved edits (:e! loads it, :w! keeps yours)", "WARN")
    return
  end
  local cursor = api.nvim_get_current_buf() == buf and vim.fn.winsaveview()
  M.read(buf, path)
  if cursor then
    vim.fn.winrestview(cursor)
  end
  ui.notify(name .. " changed on disk and was loaded again")
end

-- ───────────────────────────── writing ─────────────────────────────

--- Format the code first. That doesn't change what it does: outputs stay up to date.
local function format(buf)
  local st = M.bufs[buf]
  local fresh, waiting = {}, {}
  for _, c in ipairs(cells.layout(buf)) do
    local cs = c.id and st.cells[c.id] or {}
    fresh[c.id or c] = cs.ran and not cells.is_stale(c, cs)
    waiting[c.id or c] = cs.runs == c.text
  end
  require("uraynus.lsp").format_on_save(buf)
  cells.settle(buf)
  for _, c in ipairs(cells.layout(buf)) do
    if c.id and fresh[c.id] then
      st.cells[c.id].ran = c.text
    end
    if c.id and waiting[c.id] then
      st.cells[c.id].runs = c.text
    end
  end
end

---@return boolean ok
function M.save(buf, path, force)
  local own = is_own(buf, path)
  local st = M.bufs[buf]
  if own and st.detached and not force and stamp(path) and stamp(path) ~= st.disk then
    -- a new engine would take the file as it finds it for the one that was loaded
    ui.notify("Not saved: the file was changed on disk by another program (:w! writes yours over it, :e! loads the other one)", "ERROR")
    return false
  end
  path = known_path(buf, path)
  local res, err = M.sync(buf, "save", { path = path, force = force, rename = own })
  if not res then
    ui.notify("Could not save the notebook: " .. tostring(err), "ERROR")
    return false
  end
  if own then
    -- what a cell is going to print isn't saved yet; and so :wq doesn't end a long run
    vim.bo[buf].modified = require("uraynus.kernel").is_waiting(st)
    M.bufs[buf].disk, M.bufs[buf].path = stamp(path), path
  end
  return true
end

function M.write(buf, path)
  path = vim.fn.fnamemodify(path, ":p")
  format(buf)
  if not M.save(buf, path, vim.v.cmdbang == 1) then
    return
  end
  view.sync(buf)
  fire("BufWritePost", buf) -- for linters, gitsigns, …: a BufWriteCmd skips it
  local running = vim.bo[buf].modified and " (a cell is still running: :q! would stop it)" or ""
  local name = vim.fn.fnamemodify(path, ":~:.")
  if api.nvim_strwidth(name .. running) + #'"" written' > vim.v.echospace then
    name = vim.fs.basename(path) -- a longer message would have to be confirmed with Enter
  end
  api.nvim_echo({ { ('"%s" written%s'):format(name, running) } }, false, {})
end

-- ───────────────────────────── the buffer ─────────────────────────────

--- Follow a buffer: its text, the cursor, the mode. Loading it again keeps all this.
function M.attach(buf)
  local st = M.bufs[buf]
  if not st.attached then
    st.attached = true
    -- snacks.nvim's smooth scrolling has the cursor lag behind: <S-CR> twice, quickly, would
    -- run a cell on the way instead of the next one
    vim.b[buf].snacks_scroll = false
    api.nvim_buf_attach(buf, false, {
      on_lines = function(_, _, tick, first, last, new_last)
        if not M.bufs[buf] then
          return true
        end
        cells.changed(buf, tick, first, last, new_last)
        view.schedule(buf)
      end,
      on_changedtick = function(_, _, tick)
        if M.bufs[buf] then
          cells.touched(buf, tick)
        end
      end,
      on_detach = function()
        if M.bufs[buf] then
          M.bufs[buf].attached = false
        end
      end,
    })
    local group = api.nvim_create_augroup("uraynus.buf." .. buf, {})
    local function on(events, callback)
      api.nvim_create_autocmd(events, { group = group, buffer = buf, callback = callback })
    end
    -- these run before Neovim draws, so what is drawn is never a step behind
    on({ "TextChanged", "TextChangedI", "TextChangedP" }, function()
      view.sync(buf)
    end)
    on({ "TextChanged", "InsertLeave" }, function()
      local tree = vim.fn.undotree()
      if vim.bo[buf].modifiable and tree.seq_cur == tree.seq_last then
        pcall(vim.cmd.undojoin)
        complete_first(buf)
      end
      require("uraynus.sections").sync(buf)
    end)
    -- when autosaves happen
    on({ "InsertLeave", "TextChanged", "BufLeave", "FocusLost" }, function()
      vim.schedule(function()
        if M.bufs[buf] and api.nvim_buf_is_loaded(buf) then
          M.mend(buf)
        end
      end)
    end)
    on({ "CursorMoved", "CursorMovedI" }, function()
      view.cursor_moved(api.nvim_get_current_win())
    end)
    on("ModeChanged", function()
      view.mode_changed(api.nvim_get_current_win(), vim.v.event.new_mode:find("^[iR]") ~= nil)
    end)
    on("BufFilePost", function()
      if not api.nvim_buf_get_name(buf):lower():find("%.ipynb$") then
        recovery.let_go(buf)
        M.detach(buf)
        vim.schedule(function()
          M.open_script(buf)
        end)
      end
    end)
    on({ "BufDelete", "BufWipeout" }, function()
      M.detach(buf)
    end)
    require("uraynus.keys").setup(buf)
    require("uraynus.prose").setup(buf)
  end
  view.reset(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    view.attach(win)
  end
end

--- `:saveas a.py` made the buffer a script. Open it as one, without a notebook's keys,
--- options and language server tricks.
function M.open_script(buf)
  local path = api.nvim_buf_is_valid(buf) and api.nvim_buf_get_name(buf) or ""
  if not vim.uv.fs_stat(path) or vim.bo[buf].modified then
    return
  end
  local windows = vim.fn.win_findbuf(buf)
  api.nvim_buf_set_name(buf, path .. "#")
  local script = vim.fn.bufadd(path)
  vim.bo[script].buflisted = true
  for _, win in ipairs(windows) do
    local cursor = api.nvim_win_get_cursor(win)
    api.nvim_win_set_buf(win, script)
    api.nvim_win_set_cursor(win, cursor)
  end
  api.nvim_buf_delete(buf, { force = true })
end

--- The buffer is no notebook any more.
function M.detach(buf)
  local st = M.bufs[buf]
  if not st then
    return
  end
  for _, win in ipairs(vim.tbl_keys(view.views)) do
    if view.views[win].buf == buf then
      view.detach(win)
    end
  end
  M.bufs[buf] = nil
  vim.b[buf].uraynus, vim.b[buf].uraynus_ft = nil, nil
  api.nvim_create_augroup("uraynus.buf." .. buf, {})
  if config.shutdown_on_close and rpc.running() and not st.detached and not M.by_path(st.nb) then
    rpc.request("close", { nb = st.nb })
  end
end

return M
