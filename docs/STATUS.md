# Status

> Read this first in every session. Keep it under ~40 lines: it is printed at session
> start. Update it before you stop (see "Session protocol" in AGENTS.md).

**Last updated:** 2026-12-09
**Branch:** `fix/editing-and-looks`

## State
Feature-complete for everyday notebook work in LazyVim: open/create/save `.ipynb`,
run cells with ▶ buttons, toolbar and keys, plots inline (snacks images or colored
blocks), rendered markdown cells, LSP without IPython false positives, autoformat on
save, reload on external change. Kernels need no setup: the project venv gets
ipykernel, uv projects are synced, else an own env is created (`src/kernel/env.rs`).
GPU detected and shown; kernel process groups die on close. Selected cells have
Run above / Run below / Delete; new cells are typed inside their box; markdown renders
inline HTML and tables. Verified in LazyVim on Neovim 0.12.6.

## Next up
See unchecked items in `docs/ROADMAP.md`. Highest value:
1. Inline images inside markdown cells (`![](x.png)`, `attachment:`).
2. Verify treesitter highlighting (Python parser installed) and snacks bigfile with notebook buffers.
3. Tag `v0.1.0` so `install.lua` can download prebuilt engines.

## Known gaps
- Diagnostics virtual text can overflow a box's right edge.
- e2e "kernelspec recorded" assumes the kernel found is named `python3`.
- Zero-setup not yet tried on a real GPU, macOS or Windows; poetry/pixi envs not found.
- ipywidgets are not supported (no comm channel handling).
- Interactive charts open in the browser, not in the terminal.

## How to verify
`cargo fmt --check && cargo clippy --release -- -D warnings && cargo test --release && cargo build --release`,
then the three headless suites in `tests/` (see AGENTS.md).
