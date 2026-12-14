-- Default keymaps for notebook buffers (Jupyter muscle memory under <leader>j).
local M = {}

---@return table[] {lhs, rhs, desc, mode?}
function M.mappings()
  local nb = function(fn, ...)
    local args = { ... }
    return function()
      require("uraynus.notebook")[fn](unpack(args))
    end
  end
  return {
    -- run
    { "<S-CR>", nb("run_and_advance"), "Run cell and advance", { "n", "i" } },
    { "<C-CR>", nb("run", "cell"), "Run cell", { "n", "i" } },
    { "r", nb("run", "cell"), "Run cell" },
    { "n", nb("run_and_advance"), "Run cell and advance" },
    { "R", nb("run", "all"), "Run all cells" },
    { "u", nb("run", "above"), "Run all above" },
    { "e", nb("run", "below"), "Run cell and everything below" },
    -- kernel
    { "i", nb("interrupt"), "Interrupt kernel" },
    { "0", nb("restart", false), "Restart kernel" },
    { "X", nb("restart", true), "Restart kernel and run all" },
    { "k", nb("select_kernel"), "Select kernel" },
    -- cells (like Jupyter's command mode: a, b, dd, y, m, ...)
    { "a", nb("insert_cell", "above"), "Insert cell above" },
    { "b", nb("insert_cell", "below"), "Insert cell below" },
    { "B", nb("insert_cell", "below", "markdown"), "Insert markdown cell below" },
    { "d", nb("delete_cell"), "Delete cell" },
    { "y", nb("set_kind", "code"), "Cell to code" },
    { "m", nb("set_kind", "markdown"), "Cell to markdown" },
    { "t", nb("toggle_markdown"), "Toggle code / markdown" },
    { "s", nb("split_cell"), "Split cell at cursor" },
    { "M", nb("merge_below"), "Merge with cell below" },
    { "K", nb("move_cell", -1), "Move cell up" },
    { "J", nb("move_cell", 1), "Move cell down" },
    -- outputs
    { "o", nb("open_output"), "Open full output / image / HTML" },
    { "z", nb("toggle_output"), "Fold / unfold output" },
    { "c", nb("clear", false), "Clear cell output" },
    { "C", nb("clear", true), "Clear all outputs" },
    { "h", nb("inspect"), "Inspect object under cursor (docs)" },
    { "E", nb("export"), "Export as script" },
    { "O", nb("goto_heading"), "Outline (go to a heading)" },
  }
end

function M.setup(buf)
  local cfg = require("uraynus.config")
  if not cfg.keys then
    return
  end
  local prefix = cfg.prefix or "<leader>j"
  for _, m in ipairs(M.mappings()) do
    local lhs = m[1]:sub(1, 1) == "<" and m[1] or (prefix .. m[1])
    vim.keymap.set(m[4] or "n", lhs, m[2], { buffer = buf, desc = m[3], silent = true })
  end
  local nb = require("uraynus.notebook")
  vim.keymap.set({ "n", "x", "o" }, "]j", function() nb.goto_cell(1) end, { buffer = buf, desc = "Next cell" })
  vim.keymap.set({ "n", "x", "o" }, "[j", function() nb.goto_cell(-1) end, { buffer = buf, desc = "Previous cell" })
  -- cell text objects: through mini.ai when present (LazyVim), plain mappings otherwise
  if package.loaded["mini.ai"] or pcall(require, "mini.ai") then
    local cfg_b = vim.b[buf].miniai_config or {}
    cfg_b.custom_textobjects = cfg_b.custom_textobjects or {}
    cfg_b.custom_textobjects.j = function(ai_type)
      return nb.cell_region(buf, ai_type == "a")
    end
    vim.b[buf].miniai_config = cfg_b
  else
    vim.keymap.set({ "x", "o" }, "ij", function() nb.select_cell(false) end, { buffer = buf, desc = "inner cell" })
    vim.keymap.set({ "x", "o" }, "aj", function() nb.select_cell(true) end, { buffer = buf, desc = "a cell" })
  end
  -- <CR> on a cell's prompt line runs it (like clicking ▶)
  vim.keymap.set("n", "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(0)[1] - 1
    for _, c in ipairs(nb.layout(buf)) do
      if c.row == row and c.kind == "code" then
        vim.schedule(function() nb.run("cell") end)
        return ""
      end
    end
    return "<CR>"
  end, { buffer = buf, expr = true, desc = "Run cell (on prompt line)" })
  if cfg.mouse then
    vim.keymap.set({ "n", "i" }, "<LeftMouse>", function()
      require("uraynus.toolbar").mouse(buf)
    end, { buffer = buf, desc = "Click ▶ to run a cell" })
  end
  local ok, wk = pcall(require, "which-key")
  if ok and wk.add then
    wk.add({ { prefix, group = "jupyter", icon = { icon = "󰠮", color = "orange" }, buffer = buf } })
  end
end

return M
