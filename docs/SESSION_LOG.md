# Session log

Newest first. One entry per working session: what changed, what was verified, what is
left. Keep entries short; details belong in commits, decisions in DECISIONS.md.

## 2026-12-09 (zero setup)
- Kernels need no setup: ipykernel is installed into a bare project venv, uv projects
  without a venv are synced, and with no Python kernel at all the engine creates its
  own env (ipykernel, numpy, pandas, matplotlib). Progress shows as `preparing`.
- GPU detected (nvidia-smi / Apple silicon), shown in the status line and health;
  TF/JAX grow GPU memory as needed, `UV_TORCH_BACKEND=auto` for torch installs.
- Kernel process groups are killed on close and restart, so children don't linger.
- Fixed: rendering a notebook hidden behind another buffer crashed (no window width).
- New suite `tests/auto_env.lua` (uv + network, fake nvidia-smi) covers all of it; the
  other three suites still pass. Not tried on a real GPU, macOS or Windows.

## 2026-12-09 (outlined boxes)
- Code cells drawn as rounded outlines with a left ▶ column (whole column clickable,
  ■ while running), outputs aligned with the code, per the maintainer's sketch.
- Verified with SGR mouse clicks on top / column / bottom edge in LazyVim; typing at
  column 0 stays right of the strip. Tests updated (0.10+ outline, 0.9 panel).

## 2026-12-09 (insert buttons)
- `+ Code  + Markdown` bar under the selected cell, clickable; new cells open in insert
  mode, markdown cells start with the comment leader, empty markdown cells show a hint.
- Clicks on output (virtual) lines no longer leak to the next real line (could have run
  the next cell); detection compares screen rows, see `toolbar.lua` `virtual_hit`.

## 2026-12-09 (later)
- Style follows Google Colab: shaded code boxes, `[n]` + ▶ in the box, selected cell
  brighter, outputs under the box, markdown unframed and no longer italic (nocombine).
- Verified with color captures of LazyVim; features suite checks the boxes.

## 2026-12-09
- Added: winbar toolbar and ▶/■ cell buttons (mouse + `<CR>`), lualine kernel status,
  plots as truecolor half-blocks, plotly/vega HTML pages, rendered markdown cells and
  `text/markdown` outputs, LSP diagnostics filter for IPython syntax, LazyVim
  autoformat, reload on external change, BufWritePost for linters, engine version
  warning, output throttling.
- Fixed: last outputs of fast cells lost (execute_reply racing iopub; cells now finish
  on reply + idle), LSP not attaching in LazyVim (`buftype=acwrite`, missing
  BufReadPre/Post), orphan kernels after quitting, italic after bold not rendered,
  toolbar cut off on narrow windows, other plugins' autocmd errors aborting the open.
- Verified: in a LazyVim starter on Neovim 0.11 (basedpyright + ruff, lualine, clicks
  via SGR mouse events) and the headless suites on 0.9.5 / 0.11.5.
- Left: see ROADMAP unchecked items.

## 2026-12 (first session)
- Initial engine (wire protocol, kernels, nbformat, rendering) and Lua plugin, CI,
  release workflow, agent docs.
