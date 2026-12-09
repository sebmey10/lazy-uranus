# Status

> Read this first in every session. Keep it under ~40 lines: it is printed at session
> start. Update it before you stop (see "Session protocol" in AGENTS.md).

**Last updated:** 2026-12-09
**Branch:** `claude/lazy-uranus-jupyter-plugin-n8tk0s`

## State
Feature-complete for everyday notebook work in LazyVim: open/create/save `.ipynb`,
run cells with ▶ buttons, toolbar and keys, kernels from venvs/conda, plots inline
(snacks images or colored blocks), rendered markdown cells, LSP without IPython false
positives, autoformat on save, reload on external change. All suites pass on Neovim
0.9.5 and 0.11.5.

## Next up
See unchecked items in `docs/ROADMAP.md`. Highest value:
1. Inline images inside markdown cells (`![](x.png)`, `attachment:`).
2. Verify treesitter highlighting (Python parser installed) and snacks bigfile with notebook buffers.
3. Tag `v0.1.0` so `install.lua` can download prebuilt engines.

## Known gaps
- ipywidgets are not supported (no comm channel handling).
- Interactive charts open in the browser, not in the terminal.

## How to verify
`cargo fmt --check && cargo clippy --release -- -D warnings && cargo test --release && cargo build --release`,
then the three headless suites in `tests/` (see AGENTS.md).
