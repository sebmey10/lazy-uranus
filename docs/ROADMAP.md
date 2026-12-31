# Roadmap

Tick items as they land (`[x]`), add new ones where they belong. Keep it honest:
an item is done when it is tested.

## Core
- [x] Open / create / save `.ipynb` losslessly (Jupyter-style JSON)
- [x] Kernel discovery: kernelspecs, project `.venv`/`venv`, `$VIRTUAL_ENV`, conda
- [x] Zero setup: ipykernel installed into the project venv, `uv sync` for uv projects, own env as last resort
- [x] GPU detection (NVIDIA, Apple silicon) in the status line; frameworks grow GPU memory as needed
- [x] Kill the kernel's whole process group on close / restart (no leftover workers)
- [ ] Poetry / pixi projects (find their env without a `.venv` in the project)
- [ ] AMD GPUs (rocm-smi) in the GPU label
- [x] Run cell / run all / above / below / run and advance, queueing
- [x] Interrupt, restart, restart & run all, change kernel
- [x] `input()` prompts (stdin channel), password prompts
- [x] Inspect (`K`-style) and completion from the kernel
- [x] Export to percent script
- [x] No orphan kernels on quit or crash
- [x] Reload when the file changes on disk (unmodified buffer), warn otherwise

## Display
- [x] Text, ANSI colors, `\r` progress bars, tracebacks
- [x] Long output truncated (head + tail), full output in a float (`<leader>jo`)
- [x] Output wraps to the window, re-wraps on resize
- [x] Real pictures inline: kitty protocol (kitty, Ghostty, tmux), sixel (foot)
- [x] Images as colored half-blocks on other truecolor terminals
- [x] SVG / HTML / plotly / vega(-lite) → opened in the browser
- [x] `text/markdown` outputs styled
- [x] Markdown cells rendered: headings, bold, italic, code, links, lists, tasks, quotes, rules, fences, math
- [x] Pictures in text cells: files, `attachment:`, `data:`, web addresses, `<img width>`
- [x] Maths in text cells as Unicode, stacked when on its own lines
- [ ] HTML tables in text cells (`<table>`): shown as text
- [ ] Sixel in WezTerm and Windows Terminal: turn it on. Tried in a WezTerm of December 2026 (scrolling, menus, splits): works. Not in its 2024 release, nor in Windows Terminal
- [ ] ipywidgets (would need a comm implementation; show a notice for now)

- [x] Google Colab look: boxed code cells, highlighted selected cell, output under the box
- [x] Outlined rounded boxes with a narrow left column that is the run button (sketch)
- [x] Run above / Run below / Delete buttons on the selected cell
- [x] Inline HTML, entities and pipe tables in markdown cells; stronger headings
- [ ] Diagnostics virtual text can run past a box's right edge (eol text wins over the edge)
- [x] Foldable outputs (▾, `<leader>jz`)
- [x] Quieter look: thick border and ▶ on the selected cell only, short toolbar, kernel menu
- [x] "edited since run" on cells whose outputs are out of date
- [x] Short errors: message and own lines first, failing line marked in the cell
- [x] Block plots in quadrants, charts recoloured for dark themes
- [x] Outline of the markdown headings (`<leader>jO`)
- [x] Sixel pictures for foot
- [x] Collapsible sections (fold everything under a heading)
- [x] Run a line or a selection, the result next to it
- [x] Output window: colours, follows, jumps from a traceback
- [x] Several cells at once, counts, `.`
- [x] A message when a long run ends out of sight
- [x] Kernels on a Jupyter server (`:Uraynus connect`)
- [ ] Export to HTML / PDF through nbconvert
- [x] Variables panel
- [x] Table viewer for DataFrames, arrays and tensors (sort, filter, all rows)

## Controls
- [x] Winbar toolbar: ▶ Run, ⏭ Run all, ■ Stop, ↻ Restart, ⟲ Restart & run all, + Cell, ⌫ Clear, kernel picker
- [x] ▶ / ■ button on every cell, mouse click and `<CR>` on the prompt line
- [x] Toolbar shrinks to icons on narrow windows
- [x] VS Code-style `+ Code  + Markdown` bar under the selected cell (click, then type)
- [x] Kernel status in lualine
- [x] which-key group, `j` cell textobject (mini.ai)

## LazyVim
- [x] LSP (basedpyright/pyright, ruff) attaches; IPython-syntax false positives filtered
- [x] Pyright / basedpyright use the kernel's Python, so its packages resolve
- [x] Autoformat on save follows LazyVim (`vim.g.autoformat`, `<leader>uf`)
- [x] Errors from other plugins' autocmds don't break opening a notebook
- [x] persistence.nvim / `:mksession` restore reopens notebooks attached
- [ ] Verify treesitter highlighting with the Python parser installed (buffer filetype is `python`, which LazyVim's treesitter hook keys on; the test environment had no parser)
- [x] Verify snacks bigfile behaviour on very large notebooks

## Release
- [x] CI: fmt, clippy, unit tests, headless Lua suites on stable + nightly (plus `auto_env` with uv)
- [x] Release workflow: prebuilt binaries for Linux/macOS/Windows
- [ ] First tagged release `v0.1.0` (needs the maintainer to push the tag)
