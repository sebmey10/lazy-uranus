# Status

> Read this first in every session. Keep it under ~40 lines: it is printed at session
> start. Update it before you stop (see "Session protocol" in AGENTS.md).

**Last updated:** 2026-12-31
**Version:** 0.2.0 (not tagged yet) on `claude/polish-and-harden`

## State
Everything on the ticked part of `docs/ROADMAP.md` works and has tests. 0.2.0 is a rewrite of the
front end (decision 49) and of most of the engine: lossless saves, crash recovery, real
pictures, variables and tables, sections, kernels on a Jupyter server.

## Next up
1. Merge, rename the repository on GitHub to `lazy-uraynus` (README and help name it so), push
   the tag `v0.2.0`.
2. The open items of the roadmap.

## Known gaps
- Windows, macOS and real GPUs have only been tested by CI, or not at all.
- Neovim's private `nvim__redraw`, `nvim__ns_set` and `nvim__inspect_cell` are used; without them
  things are slower, and there is no sixel.
- `tests/complete.lua` and `tests/pictures.lua` have short time limits and can fail on a machine
  that is very busy.

## How to verify
See "Checks before you push" in AGENTS.md.
