# Session log

Newest first. One entry per working session: what changed, what was verified, what is
left. Keep entries short; details belong in commits, decisions in DECISIONS.md.

## 2026-12-31 (0.2.0)
- Three rounds of work by several agents: new front end, engine lifecycle, lossless saves,
  renderer, install, completion, pictures, text cells, variables and tables, sections, remote
  kernels; then a review, real terminals, long sessions, random work, macOS and Windows.
  Decisions 28-77.
- Verified: `tests/run.sh` on Neovim 0.11.2, 0.13 and nightly on Linux, and in CI on macOS and
  Windows too; about 100 runs of `tests/roundtrip.lua`; a fresh LazyVim install and an update
  from 0.1.0; by hand in kitty, foot, Ghostty and tmux on Linux.
- Not tried: a real GPU, macOS and Windows by hand, Windows Terminal.
- Slower than a plain .py: `dd`, `u` and Enter in large notebooks (500 cells: about 50 ms
  against 36; 3000 cells: Enter about 465 against 353, in LazyVim).
- Left: see the roadmap.

## 2026-12-14 (rename to lazy-uraynus)
- Renamed everything from lazy-uranus / uranus to lazy-uraynus / uraynus (decision 27).
  Pure rename, no behaviour change. Built on top of `fix/editing-and-looks`.
- Verified on GitHub CI only (no Neovim in the cloud workspace).

## 2026-12-13 (quieter look, after comparing with Colab)
- Fixed: DataFrame headers misaligned by `Out[n]:`; Pyright not finding the kernel's
  packages; tracebacks that hid the user's own line; washed-out block plots.
- New look (decision 22), "edited since run", foldable outputs, outline, kernel menu.
- e2e, kernel_ops and auto_env exited 0 even when a check failed, so CI could not see
  it. They now exit non-zero.
- Verified: 24 Rust tests and all four Lua suites pass; looked at in the maintainer's
  LazyVim through tmux, with real mouse clicks. Not looked at in foot or ghostty itself.
- Left: sixel for foot, collapsible sections, variables panel, table viewer.

## 2026-12-09 (editing fixes from real use)
- New/empty cells: the box now takes in an empty cell's blank line and a trailing blank
  line holding the cursor (`o` at the end of a cell), so typing never lands below the
  box / outputs / insert bar. A click inside an empty box at the end of the buffer adds
  a line and starts insert mode. Toolbar `+ Cell` enters insert mode too.
- Selected cell gets clickable `Run above · Run below · Delete` on its top edge
  (markdown: on the hidden marker row); `nb.cell_action`.
- Cursor line drawn by the plugin inside the box (`cursorlineopt=number` in notebook
  windows); the button column has its own tint, it matched CursorLine on transparent
  themes. Indent guides (snacks / mini.indentscope) off in notebook buffers: they drew
  over the box's left edge.
- Markdown: inline HTML (`<h1>`…`<h6>`, `<b>`, `<a>`, `<img>`, `<br>`, comments,
  entities) and GFM pipe tables rendered; headings bold on a tinted band, rules under
  H1/H2; the cursor's line shows raw text. Heavy box borders (`border = "rounded"` for
  the old look).
- Engine no longer reports "kernel died" for kernels it stopped while Neovim quits.
- Verified in the maintainer's LazyVim (Neovim 0.12.6, tmux + SGR mouse clicks) on the
  llm-course notebooks. features + kernel_ops pass; e2e passes except "kernelspec
  recorded", which assumes the found kernel is named `python3`.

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
