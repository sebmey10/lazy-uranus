-- Run by lazy.nvim on install / update: fetch the prebuilt engine or build it with cargo.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
require("uraynus.install").build_sync()
