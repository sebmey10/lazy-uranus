# Status

> Read this first in every session. Keep it under ~40 lines: it is printed at session
> start. Update it before you stop (see "Session protocol" in AGENTS.md).

**Last updated:** 2026-12-31
**Version:** 0.2.0 (not tagged yet) on `claude/polish-and-harden`

## State
Everything on the ticked part of `docs/ROADMAP.md` works and has tests. 0.2.0 is a rewrite of the
front end (decision 49) and of most of the engine: lossless saves, crash recovery, real
pictures, variables and tables, sections, kernels on a Jupyter server.

How it was tested: see the first entry of `docs/SESSION_LOG.md`.

## Next up
1. Merge pull request #2, rename the repository on GitHub to `lazy-uraynus` (README and help name it so), push
   the tag `v0.2.0`.
2. The open items of the roadmap.

## Known gaps
- Real GPUs have not been tried; Windows and macOS only by the tests in CI.
- A wrapped line that fills its row covers the right edge there: Neovim has no margin for it.
- Before Neovim 0.13, a title wider than the window leaves blank rows with a gap in the edge.
- Interactive charts open in the browser, not in the terminal.
- Neovim's private `nvim__redraw`, `nvim__ns_set` and `nvim__inspect_cell` are used; without them
  things are slower, and there is no sixel.

## How to verify
See "Checks before you push" in AGENTS.md.
