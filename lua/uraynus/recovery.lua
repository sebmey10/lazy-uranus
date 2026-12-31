-- Nothing typed is lost: unsaved text goes to the engine, which keeps a copy on disk for
-- when Neovim crashes (swap files know nothing about outputs, so notebooks have none).
-- Also what happens with a file that can't be opened as a notebook.
local rpc = require("uraynus.rpc")

local M = {}

local api = vim.api
local uv = vim.uv

local PAUSE = 1000 -- ms without typing before the text is sent
local MAX_WAIT = 5000 -- ms of typing without a pause

---@class uraynus.Recovery
---@field text fun(): {nb: string, lines: string[], markers: table}
---@field timer uv.uv_timer_t
---@field since? integer time of the first change that wasn't sent
---@field told? boolean the user knows that another Neovim has the notebook open
---@field sent? boolean the engine may have text that is neither saved nor given up

---@type table<integer, uraynus.Recovery>
local watched = {}

local function notify(msg, level)
  vim.notify("lazy-uraynus: " .. msg, level or vim.log.levels.WARN)
end

local function send(buf)
  local w = watched[buf]
  if not w or not w.since or not api.nvim_buf_is_loaded(buf) then
    return
  end
  w.since = nil
  -- an unmodified buffer needs no copy, unless undo just made an older one wrong
  if (vim.bo[buf].modified or w.sent) and rpc.running() then
    w.sent = vim.bo[buf].modified
    rpc.request("snapshot", w.text())
  end
end

--- The buffer goes away: by the user's wish, unless a signal made Neovim quit (the
--- terminal was closed, the machine shuts down). Its text can't be read any more then,
--- but the engine has what was sent up to a second ago.
function M.let_go(buf)
  local w = watched[buf]
  if not w then
    return
  end
  if vim.v.dying == 0 and rpc.running() then
    rpc.request("drop_changes", { nb = w.text().nb })
  end
  w.timer:stop()
  w.timer:close()
  watched[buf] = nil
end

--- Neovim quits. Call this before the engine is stopped.
function M.leave()
  for buf in pairs(watched) do
    M.let_go(buf)
  end
end

--- Watch a notebook buffer. Call it after every read of the buffer.
---@param buf integer
---@param text fun(): {nb: string, lines: string[], markers: table} the buffer as `sync` takes it
function M.attach(buf, text)
  local old = watched[buf]
  if old then
    old.timer:stop()
  end
  local w = { text = text, timer = old and old.timer or assert(uv.new_timer()), told = old and old.told }
  watched[buf] = w

  api.nvim_buf_attach(buf, false, {
    on_lines = function()
      if watched[buf] ~= w then
        return true
      end
      local now = uv.now()
      w.since = w.since or now
      local wait = math.max(0, math.min(PAUSE, w.since + MAX_WAIT - now))
      w.timer:start(wait, 0, vim.schedule_wrap(function()
        send(buf)
      end))
    end,
  })

  api.nvim_create_autocmd("BufUnload", {
    group = api.nvim_create_augroup("uraynus.recovery." .. buf, {}),
    buffer = buf,
    callback = function()
      M.let_go(buf)
    end,
    once = true,
  })
end

--- When the user is in the buffer and Neovim is ready for a question. A session opens several
--- notebooks at once: each asks in its turn.
local function when_entered(buf, fn)
  vim.schedule(function()
    if not api.nvim_buf_is_valid(buf) then
      return
    elseif api.nvim_get_current_buf() == buf then
      fn()
    else
      api.nvim_create_autocmd("BufEnter", {
        buffer = buf,
        once = true,
        callback = function()
          when_entered(buf, fn) -- perhaps only passing through (:wall, :bufdo)
        end,
      })
    end
  end)
end

--- The saved and the unsaved text side by side in a tab; `done` runs when it is closed.
local function show_diff(buf, found, done)
  local saved = api.nvim_buf_get_lines(buf, 0, -1, false)
  local syntax = vim.bo[buf].filetype
  vim.cmd.tabnew()
  for i, side in ipairs({ { " saved", saved }, { " unsaved   q closes this", found.lines } }) do
    if i == 2 then
      vim.cmd("rightbelow vsplit")
    end
    local b = api.nvim_create_buf(false, true)
    api.nvim_win_set_buf(0, b)
    api.nvim_buf_set_lines(b, 0, -1, false, side[2])
    vim.bo[b].bufhidden = "wipe"
    vim.bo[b].modifiable = false
    vim.bo[b].syntax = syntax
    vim.wo.winbar = side[1]
    vim.keymap.set("n", "q", "<cmd>tabclose<cr>", { buffer = b, nowait = true })
    vim.cmd.diffthis()
  end
  local tab = api.nvim_get_current_tabpage()
  local closed
  closed = api.nvim_create_autocmd("TabClosed", {
    callback = vim.schedule_wrap(function() -- before Neovim 0.12 the tab still exists here
      if closed and not api.nvim_tabpage_is_valid(tab) then
        api.nvim_del_autocmd(closed)
        closed = nil
        done()
      end
    end),
  })
end

local function name_of(buf)
  return vim.fn.fnamemodify(api.nvim_buf_get_name(buf), ":t")
end

local function ask(buf, nb, found, restore)
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  local prompt = ("Unsaved changes to %s from %s were found%s"):format(
    name_of(buf),
    os.date("%d %b, %H:%M", found.time),
    found.saved_since and " (the file was saved after that)" or ""
  )
  vim.ui.select({ "Restore", "Show diff", "Discard" }, { prompt = prompt }, function(choice)
    if choice == "Restore" then
      restore()
    elseif choice == "Show diff" then
      show_diff(buf, found, function()
        ask(buf, nb, found, restore)
      end)
    elseif choice == "Discard" then
      rpc.request("discard_recovery", { nb = nb })
    else
      notify("the unsaved changes are kept; you will be asked again next time", vim.log.levels.INFO)
    end
  end)
end

--- Tell the user what the engine found while opening a notebook.
---@param buf integer
---@param res table result of `open`
---@param restore fun() reads the buffer again with `open { recover = true }`, as modified
function M.opened(buf, res, restore)
  local name = name_of(buf)
  if res.notice then
    notify(name .. ": " .. res.notice, vim.log.levels.INFO)
  end
  if res.in_use and not watched[buf].told then
    watched[buf].told = true -- not again each time the other one saves
    notify(
      ("%s is also open in another Neovim%s. Saving warns you if the other one saved first."):format(
        name,
        res.in_use > 0 and (" (pid %d)"):format(res.in_use) or ""
      )
    )
  end
  if res.recovery then
    when_entered(buf, function()
      ask(buf, res.nb, res.recovery, restore)
    end)
  end
end

--- Show a file that can't be opened as a notebook as the plain text it is. It can be
--- repaired and written; `:e` then tries again. A file that can't even be read gives a
--- buffer that can't be written, so an empty one never replaces it.
function M.open_raw(buf, path, err)
  vim.b[buf].uraynus_ft = nil
  api.nvim_buf_call(buf, function()
    local undo = vim.bo.undolevels
    vim.bo.undolevels = -1
    vim.bo.modifiable = true
    vim.bo.readonly = false
    api.nvim_buf_set_lines(buf, 0, -1, false, {})
    local ok = pcall(vim.cmd, "silent keepalt noautocmd 0read ++edit " .. vim.fn.fnameescape(path))
    if ok then
      vim.cmd("silent keepjumps $delete _ | silent keepjumps normal! gg")
    else
      vim.bo.modifiable = false
      vim.bo.readonly = true
    end
    vim.b.uraynus_unread = not ok
    vim.bo.undolevels = undo
    vim.bo.modified = false
    vim.bo.filetype = "json"
  end)
  -- last, and on its own: an error message inside an autocommand can end the autocommand
  vim.schedule(function()
    notify(("cannot open %s: %s"):format(vim.fn.fnamemodify(path, ":t"), err), vim.log.levels.ERROR)
  end)
end

--- Write such a buffer, or any other that holds no notebook, the way Vim writes a text file.
function M.write_raw(buf, path)
  if vim.b[buf].uraynus_unread then
    return notify("not written: this buffer doesn't hold the notebook", vim.log.levels.ERROR)
  end
  api.nvim_buf_call(buf, function()
    vim.cmd("noautocmd write! " .. vim.fn.fnameescape(path))
  end)
end

return M
