# Status

> Read this first in every session. Keep it under ~40 lines: it is printed at session
> start. Update it before you stop (see "Session protocol" in AGENTS.md).

**Last updated:** 2026-12-14
**Branch:** `claude/rename-lazy-uraynus` (on top of `fix/editing-and-looks`)

## State
Feature-complete for everyday notebook work in LazyVim: open/create/save `.ipynb`, run
cells, plots inline, rendered markdown cells, LSP without false positives, autoformat on
save, reload on external change, zero-setup kernels, GPU shown.
The look was redone after a comparison with Colab (decision 22): controls are quiet, the
selected cell has the thick border and the ▶, outputs sit outside the box. Cells say
"edited since run", outputs fold, errors are short, an outline lists the headings.

## Next up
See unchecked items in `docs/ROADMAP.md`. Highest value:
1. Sixel images for foot (the maintainer's terminal). Prototype first: Neovim doesn't
   track sixels when scrolling. Until then foot gets quadrant blocks, where a plot's
   text is unreadable.
2. Collapsible sections, variables panel, table viewer (approved, not started).
3. Inline images inside markdown cells (`![](x.png)`, `attachment:`).
4. Tag `v0.1.0` so `install.lua` can download prebuilt engines.

## Known gaps
- A wrapped line that fills its row covers the right edge there: Neovim has no margin for it.
- e2e "kernelspec recorded" assumes the kernel found is named `python3`.
- Zero-setup not yet tried on a real GPU, macOS or Windows; poetry/pixi envs not found.
- ipywidgets are not supported (no comm channel handling).
- Interactive charts open in the browser, not in the terminal.

## How to verify
`cargo fmt --check && cargo clippy --release -- -D warnings && cargo test --release && cargo build --release`,
then the headless suites in `tests/` (see AGENTS.md).
