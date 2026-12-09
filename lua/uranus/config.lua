local M = {}

---@class uranus.Config
M.defaults = {
  -- Path to the `uranus` engine binary. nil = auto (downloaded or built by :Lazy build)
  binary = nil,
  -- Set up the default keymaps in notebook buffers (see README)
  keys = true,
  -- Leader prefix for notebook keymaps
  prefix = "<leader>j",
  -- Long outputs are folded to this many lines (0 = never). <leader>jo shows everything.
  max_output_lines = 40,
  -- Show plots / images inline with snacks.nvim when the terminal supports it
  -- (kitty, ghostty, wezterm). Otherwise <leader>jo opens them in your viewer.
  images = true,
  image_max_height = 20,
  image_max_width = 80,
  -- Gutter drawn in front of output lines
  output_border = "│ ",
  -- Run your formatter (conform / LazyVim autoformat) when saving notebooks
  format_on_save = false,
  -- Hide the comment leader of markdown cells so they read like prose
  conceal_markdown = true,
  -- Offer to download / build the engine automatically when it's missing
  auto_install = true,
  -- Shut the kernel down when the notebook buffer is deleted
  shutdown_on_close = true,
}

---@type uranus.Config
M.options = vim.deepcopy(M.defaults)

function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return M.options
end

return setmetatable(M, {
  __index = function(_, k)
    return M.options[k]
  end,
})
