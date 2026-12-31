-- Read by lazy.nvim, so that `{ "sebmey10/lazy-uraynus" }` is all you need.
-- `optional`: only for the name it was installed under (the repository was renamed once).
local specs = {
  -- `<leader>j` group in which-key
  {
    "folke/which-key.nvim",
    optional = true,
    opts = { spec = { { "<leader>j", group = "jupyter", icon = { icon = "󰠮", color = "orange" } } } },
  },
}
for _, repo in ipairs({ "sebmey10/lazy-uraynus", "sebmey10/lazy-uranus" }) do
  table.insert(specs, {
    repo,
    optional = true,
    main = "uraynus",
    lazy = false, -- costs nothing at startup: it only registers the *.ipynb autocmds
    opts = {},
    keys = {
      { "<leader>jN", function() require("uraynus").new() end, desc = "New notebook" },
    },
  })
end
return specs
