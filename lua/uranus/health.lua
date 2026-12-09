local M = {}

local h = vim.health or require("health")
local start = h.start or h.report_start
local ok = h.ok or h.report_ok
local warn = h.warn or h.report_warn
local err = h.error or h.report_error
local info = h.info or h.report_info

function M.check()
  start("lazy-uranus")
  if vim.fn.has("nvim-0.10") == 1 then
    ok("Neovim " .. tostring(vim.version()))
  else
    warn("Neovim 0.10+ is recommended (cell tracking is more robust)")
  end

  local install = require("uranus.install")
  local bin = install.bin()
  if not bin then
    err("engine binary not found", { "Run :Lazy build lazy-uranus (or :Uranus build)" })
  else
    local out = vim.fn.system({ bin, "--version" })
    local want = install.version()
    local have = out:match("uranus%s+(%S+)")
    if have and want and have ~= want then
      warn(("engine %s is older than the plugin (%s)"):format(have, want), { "Run :Lazy build lazy-uranus" })
    else
      ok(("engine %s (%s)"):format(have or "?", bin))
    end
    local kernels = vim.fn.systemlist({ bin, "--kernels" })
    kernels = vim.tbl_filter(function(l)
      return l:match("%S")
    end, kernels)
    if #kernels == 0 then
      err("no Jupyter kernels found", {
        "Install ipykernel in your project: `uv add --dev ipykernel` or `pip install ipykernel`",
        "or run :Uranus install-kernel",
      })
    else
      ok(("%d kernel(s) found"):format(#kernels))
      for _, k in ipairs(kernels) do
        info(k)
      end
    end
  end

  local has_snacks, snacks = pcall(require, "snacks")
  if has_snacks and snacks.image then
    local sup = pcall(snacks.image.supports_terminal) and snacks.image.supports_terminal()
    if sup then
      ok("inline images: snacks.nvim + supported terminal")
    else
      info("inline images: terminal has no kitty graphics support; <leader>jo opens plots in your viewer")
    end
  else
    info("inline images need snacks.nvim (bundled with LazyVim)")
  end
end

return M
