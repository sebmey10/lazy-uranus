-- lazy.nvim spec bundled with the plugin: `{ "sebmey10/lazy-uraynus" }` is all you need.
return {
  {
    "sebmey10/lazy-uraynus",
    main = "uraynus",
    lazy = false, -- tiny startup cost: only registers the *.ipynb autocmds
    opts = {},
    keys = {
      { "<leader>jN", function() require("uraynus").new() end, desc = "New notebook" },
    },
  },
  -- `<leader>j` group in which-key
  {
    "folke/which-key.nvim",
    optional = true,
    opts = { spec = { { "<leader>j", group = "jupyter", icon = { icon = "󰠮", color = "orange" } } } },
  },
}
