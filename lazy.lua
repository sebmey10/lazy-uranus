-- lazy.nvim spec bundled with the plugin: `{ "sebmey10/lazy-uranus" }` is all you need.
return {
  {
    "sebmey10/lazy-uranus",
    main = "uranus",
    lazy = false, -- tiny startup cost: only registers the *.ipynb autocmds
    opts = {},
    keys = {
      { "<leader>jN", function() require("uranus").new() end, desc = "New notebook" },
    },
  },
  -- kernel status in LazyVim's statusline
  {
    "nvim-lualine/lualine.nvim",
    optional = true,
    opts = function(_, opts)
      if type(opts.sections) ~= "table" or type(opts.sections.lualine_x) ~= "table" then
        return
      end
      table.insert(opts.sections.lualine_x, 1, {
        function()
          return require("uranus").status()
        end,
        cond = function()
          return package.loaded["uranus.notebook"] ~= nil and require("uranus").is_notebook()
        end,
      })
    end,
  },
  -- `<leader>j` group in which-key
  {
    "folke/which-key.nvim",
    optional = true,
    opts = { spec = { { "<leader>j", group = "jupyter", icon = { icon = "󰠮", color = "orange" } } } },
  },
}
