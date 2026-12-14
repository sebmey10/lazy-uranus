local M = {}

local h = vim.health or require("health")
local start = h.start or h.report_start
local ok = h.ok or h.report_ok
local warn = h.warn or h.report_warn
local err = h.error or h.report_error
local info = h.info or h.report_info

function M.check()
  start("lazy-uraynus")
  if vim.fn.has("nvim-0.10") == 1 then
    ok("Neovim " .. tostring(vim.version()))
  else
    warn("Neovim 0.10+ is recommended (cell tracking is more robust)")
  end

  local install = require("uraynus.install")
  local bin = install.bin()
  if not bin then
    err("engine binary not found", { "Run :Lazy build lazy-uraynus (or :Uraynus build)" })
  else
    local out = vim.fn.system({ bin, "--version" })
    local want = install.version()
    local have = out:match("uraynus%s+(%S+)")
    if have and want and have ~= want then
      warn(("engine %s is older than the plugin (%s)"):format(have, want), { "Run :Lazy build lazy-uraynus" })
    else
      ok(("engine %s (%s)"):format(have or "?", bin))
    end
    local kernels = vim.fn.systemlist({ bin, "--kernels" })
    kernels = vim.tbl_filter(function(l)
      return l:match("%S")
    end, kernels)
    if #kernels == 0 then
      if require("uraynus.config").auto_kernel then
        info("no Jupyter kernel yet: one is set up automatically the first time you run a Python cell")
      else
        err("no Jupyter kernels found", {
          "Install ipykernel in your project: `uv add --dev ipykernel` or `pip install ipykernel`",
          "or run :Uraynus install-kernel (or set auto_kernel = true)",
        })
      end
    else
      ok(("%d kernel(s) found"):format(#kernels))
      for _, k in ipairs(kernels) do
        info(k)
      end
    end
  end

  if bin then
    local gpu = vim.trim(vim.fn.system({ bin, "--gpu" }))
    if gpu ~= "" and gpu ~= "none" then
      ok("GPU: " .. gpu .. " (kernels grow GPU memory as needed and free it when they stop)")
    else
      info("no GPU detected (nvidia-smi or Apple silicon): kernels run on the CPU")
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
