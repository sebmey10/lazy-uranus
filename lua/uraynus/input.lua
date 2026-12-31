-- Questions from the kernel: `input()` and `getpass()`.
--
-- They are asked when the user is at the notebook and isn't typing: a prompt that opens by
-- itself would swallow half a word meant for another window. Until then the cell says that
-- it waits.
local api = vim.api
local cells = require("uraynus.cells")
local notebook = require("uraynus.notebook")
local rpc = require("uraynus.rpc")
local ui = require("uraynus.ui")
local view = require("uraynus.view")

local M = {}

---@class uraynus.Question
---@field nb string
---@field cell string
---@field prompt string
---@field password boolean
---@field open? boolean on the screen
---@field prompt_win? {close?: fun(self)} with snacks.nvim

local questions = {} ---@type table<integer, uraynus.Question> by notebook buffer: a kernel waits for one at a time
local group = api.nvim_create_augroup("uraynus.input", {})

local function mark(buf, id, asking)
  local st = notebook.bufs[buf]
  local cs = st and st.cells[id]
  if cs then
    cs.asking = asking
    view.touch(buf, cells.by_id(buf, id))
  end
end

--- <Esc> stops the cell. An empty answer would let `while not input(): …` ask for ever.
local function answer(buf, q, value)
  if questions[buf] ~= q then
    return -- the cell was stopped meanwhile
  end
  questions[buf] = nil
  mark(buf, q.cell, nil)
  if value then
    rpc.request("input_reply", { nb = q.nb, value = value })
  else
    rpc.request("interrupt", { nb = q.nb })
  end
end

--- Like input(), but what is typed doesn't show.
---@return string? nil after <Esc> or <C-c>
local function ask_secret(prompt)
  local last
  local ns = vim.on_key(function(_, typed)
    last = typed ~= "" and typed or last
  end)
  local ok, value = pcall(vim.fn.inputsecret, prompt)
  vim.on_key(nil, ns)
  if ok and not (value == "" and (last == "\27" or last == "\3")) then
    return value
  end
end
M.ask_secret = ask_secret

local function ask(buf, q)
  q.open = true
  local name = q.prompt ~= "" and q.prompt or q.password and "Password: " or "input()"
  if q.password then
    return answer(buf, q, ask_secret(name))
  end
  q.prompt_win = vim.ui.input({ prompt = name }, function(value)
    answer(buf, q, value)
  end)
end

local function try()
  local buf = api.nvim_get_current_buf()
  local q = questions[buf]
  if q and not q.open and api.nvim_get_mode().mode == "n" then
    ask(buf, q)
  end
end

api.nvim_create_autocmd({ "BufEnter", "WinEnter", "ModeChanged" }, { group = group, callback = vim.schedule_wrap(try) })

---@param p table an `input_request` event
function M.request(p)
  local buf = notebook.by_path(p.nb)
  if not buf then
    return
  end
  local q = { nb = p.nb, cell = p.cell, prompt = p.prompt or "", password = p.password }
  questions[buf] = q
  mark(buf, q.cell, true)
  vim.schedule(function()
    try()
    if questions[buf] == q and not q.open then
      local name = vim.fn.fnamemodify(api.nvim_buf_get_name(buf), ":t")
      ui.notify(("%s asks: %s"):format(name, q.prompt ~= "" and vim.trim(q.prompt) or "something"))
    end
  end)
end

--- Nobody waits for the answer any more: the cell is over.
function M.cancel(buf)
  local q = questions[buf]
  questions[buf] = nil
  if q then
    mark(buf, q.cell, nil)
    if type(q.prompt_win) == "table" and q.prompt_win.close then
      q.prompt_win:close()
    end
  end
end

return M
