if vim.g.loaded_uranus then
  return
end
vim.g.loaded_uranus = true

local group = vim.api.nvim_create_augroup("uranus", { clear = true })

local function ensure_setup()
  local u = require("uranus")
  if not u._setup_done then
    u.setup()
  end
end

vim.api.nvim_create_autocmd("BufReadCmd", {
  group = group,
  pattern = "*.ipynb",
  callback = function(ev)
    ensure_setup()
    require("uranus.notebook").read(ev.buf, ev.match)
  end,
})

vim.api.nvim_create_autocmd("BufWriteCmd", {
  group = group,
  pattern = "*.ipynb",
  callback = function(ev)
    ensure_setup()
    local nb = require("uranus.notebook")
    if nb.bufs[ev.buf] then
      nb.write(ev.buf, ev.match)
    else
      -- not opened through uranus (e.g. showing raw JSON after an error): plain write
      local lines = vim.api.nvim_buf_get_lines(ev.buf, 0, -1, false)
      vim.fn.writefile(lines, ev.match)
      vim.bo[ev.buf].modified = false
    end
  end,
})

vim.api.nvim_create_autocmd("ColorScheme", {
  group = group,
  callback = function()
    require("uranus.ui").setup_highlights()
  end,
})

vim.api.nvim_create_autocmd("VimLeavePre", {
  group = group,
  callback = function()
    if package.loaded["uranus.rpc"] then
      require("uranus.rpc").stop(1500)
    end
  end,
})

vim.api.nvim_create_user_command("Uranus", function(opts)
  ensure_setup()
  require("uranus").command(opts)
end, {
  nargs = "*",
  desc = "Jupyter notebooks (lazy-uranus)",
  complete = function(arg, line)
    if line:match("^%s*Uranus%s+%S+%s") then
      return vim.fn.getcompletion(arg, "file")
    end
    local subs = vim.tbl_keys(require("uranus").commands)
    table.sort(subs)
    return vim.tbl_filter(function(s)
      return s:find(arg, 1, true) == 1
    end, subs)
  end,
})
