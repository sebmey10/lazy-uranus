# Roadmap

What is planned, and what is there. An item is ticked when it is tested.

## Open
- [ ] First tagged release `v0.2.0` (the maintainer pushes the tag). Until then the engine is
      built from source on every machine. With it: the licences of the bundled crates
      (`cargo about`) next to the binaries
- [ ] Try on Windows and macOS with a real kernel: CI runs the suites, nobody has looked at it
- [ ] Try zero setup and the GPU label with a real GPU (NVIDIA, AMD, Apple)
- [ ] Export to HTML / PDF through nbconvert
- [ ] Widgets one can use (sliders, buttons): they are shown as text
- [ ] HTML tables in text cells (`<table>`): shown as text
- [ ] Sixel in WezTerm and Windows Terminal: turn it on. It works in a WezTerm of December 2026
      (scrolling, menus, splits); its 2024 release and Windows Terminal haven't been tried

## Files
- [x] Open, create and save `.ipynb` without changing what wasn't edited; nbformat 2 and 3
- [x] Reload when the file changes on disk, warn when there are unsaved changes
- [x] Recovery copies with outputs after a crash; a second Neovim is noticed
- [x] Sessions, `:saveas`, `:file`, moved files
- [x] Export as a script

## Kernels
- [x] Discovery: kernelspecs, venvs, conda, Poetry, Pipenv, pixi, pyenv
- [x] Zero setup: ipykernel into the project's venv, `uv sync` for uv projects, an environment
      of our own as the last resort
- [x] NVIDIA, AMD and Apple GPUs in the kernel's name; frameworks take GPU memory as they need it
- [x] Run cells, sections, a line, a selection; all, above, below; queue, interrupt, restart
- [x] `input()` and password prompts
- [x] No processes left behind on quit, restart or crash
- [x] Kernels on a Jupyter server (`:Uraynus connect`)
- [x] A message when a long run ends out of sight

## Output
- [x] Text with colours, progress bars, warnings, short tracebacks, long output cut in the middle
- [x] DataFrames and HTML as tables, Markdown, maths, JSON, widgets as text
- [x] Pictures: kitty protocol (kitty, Ghostty, tmux), sixel (foot), block characters elsewhere;
      charts on white paper in the colours of the theme
- [x] plotly, altair and other JavaScript in the browser
- [x] Window with all of the output, which follows and jumps from a traceback
- [x] "edited since run", folded output, copy the output or its picture

## Cells
- [x] Boxes with a run column, buttons, toolbar, mouse
- [x] Insert, delete, paste, move, split, merge, convert; counts, selections, `.`
- [x] Text cells: headings, lists, tables, code, maths, pictures, HTML tags
- [x] Sections as folds, outline

## Around it
- [x] Language servers and formatters see Python; completion and hover from the kernel
- [x] Variables panel; table viewer for DataFrames, arrays and tensors
- [x] LazyVim: autoformat, which-key, mini.ai, lualine, sessions, Treesitter colours, big files
- [x] CI on Linux, macOS and Windows; release workflow with checksums
