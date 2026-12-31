local M = {}

---@class uraynus.Config
M.defaults = {
  -- Path to the `uraynus` engine binary. nil = auto (downloaded or built by :Lazy build)
  binary = nil,
  -- Set up the default keymaps in notebook buffers (see README)
  keys = true,
  -- Leader prefix for notebook keymaps
  prefix = "<leader>j",
  -- Long outputs are folded to this many lines (0 = never). <leader>jo shows everything.
  max_output_lines = 40,
  -- Real pictures in kitty and Ghostty (also inside tmux) and in foot, block characters
  -- elsewhere. "sixel" = try it in another terminal that has it (WezTerm, Windows Terminal
  -- 1.22+); "blocks" = always block characters; false = no pictures, <leader>jo opens them.
  images = true,
  -- The largest they get, in rows and columns
  image_max_height = 24,
  image_max_width = 100,
  -- Load the pictures of text cells from the web, when they come on screen
  remote_images = true,
  -- Terminals without image support draw plots with block characters
  image_blocks = true,
  -- How fine those are: "quadrant" (any terminal), "sextant" or "octant" (foot 1.20+,
  -- Ghostty). nil = the finest this terminal is known to draw
  image_dots = nil,
  -- Show plots on white paper in the colorscheme's colours (never changes the notebook)
  recolor_plots = true,
  -- "+ Code  + Text" buttons on the selected cell's bottom edge
  insert_buttons = true,
  -- "Run above / Run below / Delete" buttons on the selected cell's top edge
  cell_actions = true,
  -- Box outline: "auto" (thick lines on the selected cell, thin on the others),
  -- "heavy" (thick everywhere) or "rounded" (thin everywhere)
  border = "auto",
  -- Format on save. nil = follow LazyVim's autoformat setting (<leader>uf),
  -- true = always (conform / LSP), false = never.
  format_on_save = nil,
  -- Hide the comment leader of markdown cells so they read like prose
  conceal_markdown = true,
  -- Wrap long lines at a word in notebook windows: text cells are prose, a line each
  -- paragraph. false = leave 'wrap' as it is
  wrap = true,
  -- Fold by sections, cells and code (za, zc, zM, …). false = leave 'foldmethod' as it is
  folds = true,
  -- Tell when a run of more than this many seconds is over and you are looking at something
  -- else. false = never
  notify_after = 10,
  -- Offer to download / build the engine automatically when it's missing
  auto_install = true,
  -- Zero-setup kernels: when a Python notebook has no usable kernel, install
  -- ipykernel into the project's venv (running `uv sync` first for a uv project with
  -- no venv yet), or create lazy-uraynus' own environment (ipykernel, numpy, pandas,
  -- matplotlib) when there is no Python kernel at all. false = never install anything.
  auto_kernel = true,
  -- Shut the kernel down when the notebook buffer is deleted
  shutdown_on_close = true,
  -- Clickable toolbar in the window bar: Run all, + Code, + Text, Outline, kernel menu
  toolbar = true,
  -- Click ▶ / ■ and the other buttons (needs 'mouse', on in LazyVim)
  mouse = true,
  -- Kernel status in lualine (LazyVim's statusline). Only shown when the toolbar is off:
  -- the toolbar already has it
  statusline = true,
  -- Wrap long output lines to the window width (false = clip like a terminal)
  wrap_output = true,
}

---@type uraynus.Config
M.options = vim.deepcopy(M.defaults)

-- options whose default is nil
local optional = { "binary", "image_dots", "format_on_save" }

function M.setup(opts)
  for name in pairs(opts or {}) do
    if M.defaults[name] == nil and not vim.list_contains(optional, name) then
      require("uraynus.ui").notify(("There is no option `%s` (:help uraynus-options)"):format(name), "WARN")
    end
  end
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return M.options
end

return setmetatable(M, {
  __index = function(_, k)
    return M.options[k]
  end,
})
