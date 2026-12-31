-- "It's done": a message when a run took a while and you are looking at something else.
local api = vim.api
local cells = require("uraynus.cells")

local M = {}

local focused = true
api.nvim_create_autocmd({ "FocusGained", "FocusLost" }, {
  group = api.nvim_create_augroup("uraynus.notify", {}),
  callback = function(ev)
    focused = ev.event == "FocusGained"
  end,
})

--- Is the end of this cell on the screen, in a terminal that has the focus?
local function is_watched(buf, id)
  if not focused then
    return false
  end
  local c = cells.by_id(buf, id)
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    if c and api.nvim_win_get_buf(win) == buf then
      local first, last = vim.fn.line("w0", win), vim.fn.line("w$", win)
      if first <= c.anchor + 1 and c.start + 1 <= last then
        return true
      end
    end
  end
  return false
end

--- The sequence that makes this terminal show a desktop notification, or a bell, which marks
--- the window in most others.
---@param env table<string, string>
function M.sequence(env, title, text)
  local function clean(s)
    return (s:gsub("[%c;]", " "):gsub("\194[\128-\159]", " ")) -- also the control codes above 127
  end
  title, text = clean(title), clean(text)
  local term, program = env.TERM or "", env.TERM_PROGRAM or ""
  if env.TMUX or env.STY or env.ZELLIJ then
    return "\a" -- they keep the others to themselves
  elseif term == "xterm-kitty" then
    return ("\27]99;i=uraynus:d=0;%s\27\\\27]99;i=uraynus:d=1:p=body;%s\27\\"):format(title, text)
  elseif vim.startswith(term, "foot") or term == "xterm-ghostty" or program == "ghostty" or program == "WezTerm" then
    return ("\27]777;notify;%s;%s\27\\"):format(title, text)
  elseif program == "iTerm.app" then
    return ("\27]9;%s: %s\27\\"):format(title, text)
  end
  return "\a"
end

local function tell_terminal(title, text)
  local sequence = M.sequence(vim.env, title, text)
  if api.nvim_ui_send then
    api.nvim_ui_send(sequence)
  elseif #api.nvim_list_uis() > 0 then
    pcall(api.nvim_chan_send, vim.v.stderr, sequence)
  end
end

---@class uraynus.Batch cells that ran one after the other
---@field started number
---@field done integer

local batches = {} ---@type table<integer, uraynus.Batch>

--- A cell began to run.
function M.started(buf)
  batches[buf] = batches[buf] or { started = vim.uv.hrtime(), done = 0 }
end

--- A cell is over. `more`: others wait for their turn.
---@param cs uraynus.CellState
function M.finished(buf, id, cs, more)
  local batch = batches[buf]
  if not batch then
    return
  end
  batch.done = batch.done + 1
  if more then
    return
  end
  batches[buf] = nil
  local after = require("uraynus.config").notify_after
  local took = (vim.uv.hrtime() - batch.started) / 1e9
  if not after or took < after or is_watched(buf, id) or cs.interrupted then
    return
  end
  local name = vim.fn.fnamemodify(api.nvim_buf_get_name(buf), ":t")
  local time = require("uraynus.box").seconds(took)
  local err = cs.state == "error" and cs.rendered and cs.rendered.error
  local what
  if cs.state == "error" then
    what = "Failed after " .. time .. (err and ": " .. err.message or "")
  elseif batch.done == 1 then
    what = "Done after " .. time
  else
    what = ("%d cells done after %s"):format(batch.done, time)
  end
  vim.notify(what, vim.log.levels[cs.state == "error" and "ERROR" or "INFO"], { title = name })
  if not focused then
    tell_terminal(name, what)
  end
end

--- The kernel went away with everything it ran.
function M.forget(buf)
  batches[buf] = nil
end

return M
