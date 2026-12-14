-- Clickable controls: a winbar toolbar (Run all, + Code, + Text, Outline, kernel menu)
-- and ▶ / ■ buttons on every cell's prompt line. Also wires the statusline component.
local M = {}

local api = vim.api

-- Vimscript click handler (works for winbar/statusline `%@...@` regions on every version).
vim.cmd([[
function! UraynusClick(minwid, clicks, button, mods) abort
  call v:lua.require'uraynus.toolbar'.click(a:minwid, a:clicks, a:button, a:mods)
endfunction
]])

local function notebook(fn, ...)
  local args = { ... }
  return function()
    require("uraynus.notebook")[fn](unpack(args))
  end
end

local function add_cell(kind)
  return function()
    require("uraynus.notebook").insert_cell("below", kind)
    vim.cmd("startinsert!")
  end
end

-- Only what a reader reaches for all the time. Running one cell is the ▶ on the cell;
-- restarting, clearing and changing the kernel are in the kernel menu on the right.
M.actions = {
  { id = 1, icon = "▶", label = "Run all", hl = "UraynusButtonRun", fn = notebook("run", "all") },
  { id = 2, icon = "+", label = "Code", hl = "UraynusButton", fn = add_cell() },
  { id = 3, icon = "¶", label = "Text", hl = "UraynusButton", fn = add_cell("markdown") },
  { id = 4, icon = "≡", label = "Outline", hl = "UraynusButton", fn = notebook("goto_heading") },
  { id = 5, icon = "■", label = "Stop", hl = "UraynusButtonStop", busy = true, fn = notebook("interrupt") },
  { id = 8, icon = "", label = "kernel", hl = "UraynusButtonKernel", fn = notebook("kernel_menu") },
}

local function esc(s)
  return (tostring(s):gsub("%%", "%%%%"))
end

--- Winbar contents for the window being drawn.
function M.render()
  local win = vim.g.statusline_winid or api.nvim_get_current_win()
  local buf = api.nvim_win_get_buf(win)
  local nb = require("uraynus.notebook")
  if not nb.bufs[buf] then
    return ""
  end
  local st = nb.bufs[buf]
  local busy = nb.is_busy(st)
  local k = st.kernel or {}
  local state = k.state or "off"
  local dot_hl = ({ idle = "UraynusPromptDone", dead = "UraynusPromptError", missing = "UraynusPromptError", off = "UraynusFaint" })[state]
    or "UraynusPromptRunning"
  local name = k.display_name
  name = name ~= vim.NIL and name or "no kernel"
  local gpu = k.gpu and k.gpu ~= vim.NIL and "  GPU" or ""
  local state_text = state == "off" and "not started" or state
  local width = api.nvim_win_get_width(win)
  -- Pick the richest layout that fits: labels, then icons only, then a short status.
  local function build(labels, short)
    local parts, used = {}, 0
    for _, a in ipairs(M.actions) do
      if a.id ~= 8 and (busy or not a.busy) then
        local text = labels and (" %s %s "):format(a.icon, a.label) or (" %s "):format(a.icon)
        used = used + vim.fn.strdisplaywidth(text) + 1
        table.insert(parts, ("%%#%s#%%%d@UraynusClick@%s%%X"):format(a.hl, a.id, esc(text)))
      end
    end
    local left = short and " " or (" %s%s  "):format(name, gpu)
    local right = (" %s ▾ "):format(state_text)
    used = used + vim.fn.strdisplaywidth(left .. "●" .. right)
    local bar = table.concat(parts, "%#UraynusToolbar# ")
      .. "%#UraynusToolbar#%="
      .. ("%%8@UraynusClick@%%#UraynusButton#%s%%#%s#●%%#UraynusButton#%s%%X"):format(esc(left), dot_hl, esc(right))
    return bar, used
  end
  for _, v in ipairs({ { true, false }, { false, false }, { false, true } }) do
    local bar, used = build(v[1], v[2])
    if used <= width then
      return bar
    end
  end
  return (build(false, true))
end

function M.click(minwid)
  for _, a in ipairs(M.actions) do
    if a.id == minwid then
      -- the clicked window becomes current, so actions apply to its notebook
      local pos = vim.fn.getmousepos()
      if pos.winid and pos.winid ~= 0 and api.nvim_win_is_valid(pos.winid) then
        api.nvim_set_current_win(pos.winid)
      end
      vim.schedule(a.fn)
      return
    end
  end
end

function M.attach_window(win)
  local cfg = require("uraynus.config")
  if not cfg.toolbar or not api.nvim_win_is_valid(win) then
    return
  end
  if vim.wo[win].winbar == "" or vim.wo[win].winbar:find("uraynus", 1, true) then
    vim.wo[win].winbar = "%{%v:lua.require'uraynus.toolbar'.render()%}"
  end
end

function M.detach_window(win)
  if api.nvim_win_is_valid(win) and vim.wo[win].winbar:find("uraynus", 1, true) then
    vim.wo[win].winbar = ""
  end
end

--- Mouse click in a notebook: clicking the ▶ / ■ at the start of a prompt line runs /
--- interrupts that cell. Any other click behaves normally.
--- Screen rows (first, last) of buffer line `lnum` (1-based) in `win`, or nil.
local function line_rows(win, buf, lnum)
  local text = api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
  local first = vim.fn.screenpos(win, lnum, 1).row
  local last = vim.fn.screenpos(win, lnum, math.max(1, #text)).row
  if first == 0 then
    return nil
  end
  return first, math.max(first, last)
end

--- A click on a virtual line (outputs, the insert bar) is reported on the
--- next real line. Returns the 0-based index into the virtual lines below
--- buffer line `owner` (1-based), or nil when the click hit real text.
local function virtual_hit(pos, buf)
  local first, last = line_rows(pos.winid, buf, pos.line)
  if first and pos.screenrow >= first and pos.screenrow <= last then
    return nil
  end
  -- below the reported line: its own virtual lines (end of buffer)
  if last and pos.screenrow > last then
    return pos.line, pos.screenrow - last - 1
  end
  -- above it: the virtual lines of the line before
  local owner = pos.line - 1
  if owner < 1 then
    return nil
  end
  local _, plast = line_rows(pos.winid, buf, owner)
  if not plast then
    return nil
  end
  return owner, pos.screenrow - plast - 1
end

function M.mouse(buf)
  local pos = vim.fn.getmousepos()
  if pos.winid ~= 0 and api.nvim_win_is_valid(pos.winid) and api.nvim_win_get_buf(pos.winid) == buf and pos.line > 0 then
    local nb = require("uraynus.notebook")
    local st = nb.bufs[buf]
    local info = vim.fn.getwininfo(pos.winid)[1]
    local textcol = pos.wincol - (info and info.textoff or 0)
    local owner, idx = virtual_hit(pos, buf)
    local outline = nb._outline()
    local function press(c)
      api.nvim_set_current_win(pos.winid)
      api.nvim_win_set_cursor(pos.winid, { math.min(c.first, api.nvim_buf_line_count(buf) - 1) + 1, 0 })
      local cs = c.id and nb.bufs[buf].cells[c.id] or {}
      if cs.state == "running" or cs.state == "queued" then
        nb.interrupt()
      else
        nb.run("cell")
      end
    end
    -- Run above / Run below / Delete on the selected cell's top edge
    local acts = st and st.actions
    if not owner and acts and pos.line - 1 == acts.row then
      local col = textcol - 1
      for _, b in ipairs(acts.buttons) do
        if col >= b.s and col < b.e then
          api.nvim_set_current_win(pos.winid)
          return nb.cell_action(acts.row, b.action)
        end
      end
    end
    if owner and outline and textcol >= 1 and textcol <= 5 then
      -- the ▾ in front of an output folds it
      for _, c in ipairs(nb.layout(buf)) do
        local cs = c.id and st.cells[c.id]
        if c.kind == "code" and c.anchor + 1 == owner and idx == (st.box_heads or {})[c.id] and cs and cs.rendered and #cs.rendered.lines > 0 then
          api.nvim_set_current_win(pos.winid)
          return nb.toggle_output(c.id)
        end
      end
      -- the bottom edge (and the button row of an empty cell) belong to the button column
      for _, c in ipairs(nb.layout(buf)) do
        if c.kind == "code" and c.anchor + 1 == owner and idx < ((st.box_heads or {})[c.id or c.first] or 0) then
          return press(c)
        end
      end
    end
    if owner then
      -- "+ Code" / "+ Text" bar under the selected cell
      local bar = st and st.bar
      if bar and owner == bar.row + 1 and idx == bar.index then
        local col = textcol - 1
        for _, b in ipairs(bar.buttons) do
          if col >= b.s and col < b.e then
            api.nvim_set_current_win(pos.winid)
            api.nvim_win_set_cursor(pos.winid, { bar.row + 1, 0 })
            nb.insert_cell("below", b.kind)
            vim.cmd("startinsert!")
            return
          end
        end
      end
      -- inside the box of an empty cell with no line of its own (end of the buffer):
      -- make one and start typing there
      if outline then
        for _, c in ipairs(nb.layout(buf)) do
          if c.kind == "code" and c.row and c.anchor == c.row and c.anchor + 1 == owner and idx < ((st.box_heads or {})[c.id or c.first] or 0) then
            api.nvim_set_current_win(pos.winid)
            api.nvim_buf_set_lines(buf, c.row + 1, c.row + 1, false, { "" })
            api.nvim_win_set_cursor(pos.winid, { c.row + 2, 0 })
            vim.cmd("startinsert")
            return
          end
        end
      end
      return -- outputs are not text: nothing to place the cursor on
    end
    local row = pos.line - 1
    for _, c in ipairs(nb.layout(buf)) do
      if c.kind == "code" then
        -- outlined box: the whole left column, any row of the box; otherwise the ▶ of the prompt
        local hit = outline and (row >= (c.row or c.first) and row <= c.anchor and textcol >= 1 and textcol <= 5)
          or (not outline and c.row == row and textcol >= 1 and textcol <= 4)
        if hit then
          return press(c)
        end
      end
    end
  end
  api.nvim_feedkeys(vim.keycode("<LeftMouse>"), "n", false)
end

-- ── statusline: add the kernel status to lualine once it is loaded ──
local function add_lualine()
  local ok, lualine = pcall(require, "lualine")
  if not ok or not lualine.get_config then
    return
  end
  local cfg = lualine.get_config()
  local x = cfg.sections and cfg.sections.lualine_x
  if type(x) ~= "table" then
    return
  end
  for _, c in ipairs(x) do
    if type(c) == "table" and c.uraynus then
      return
    end
  end
  table.insert(x, 1, {
    function()
      return require("uraynus").status()
    end,
    cond = function()
      return require("uraynus").is_notebook() and not require("uraynus.config").toolbar
    end,
    uraynus = true,
  })
  lualine.setup(cfg)
end

function M.setup_statusline()
  if not require("uraynus.config").statusline then
    return
  end
  if package.loaded["lualine"] then
    vim.schedule(add_lualine)
  end
  api.nvim_create_autocmd("User", {
    group = api.nvim_create_augroup("uraynus.lualine", { clear = true }),
    pattern = "LazyLoad",
    callback = function(ev)
      if ev.data == "lualine.nvim" then
        vim.schedule(add_lualine)
        return true
      end
    end,
  })
end

return M
