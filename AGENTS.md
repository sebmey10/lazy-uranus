# Working on lazy-uraynus with AI agents

This file is the contract for any AI coding agent (Claude Code, Codex, …) working in
this repository. Its purpose is to keep the **expensive, large model's context window
small** by pushing reading-heavy work onto **small, cheap agents**.

## The rule

| Role | Model size | Does | Never does |
|------|-----------|------|------------|
| **Orchestrator** | large (e.g. Opus) | plans, decides architecture, writes and edits code, reviews diffs, integrates results | reads long docs, crawls the codebase, scrolls through logs or test output |
| **Workers** | small (e.g. Haiku) | research, reading, searching, summarising, running tests and reporting | make design decisions, edit code |

The orchestrator **delegates any task whose main cost is reading** and only reads the
worker's short report. A good delegation returns *the answer*, not the material:
`src/main.rs:412 handles execute_reply; aborted cells get state "aborted"` — not the file.

### Delegate to a small agent when…

- researching an external spec or API (Jupyter messaging protocol, nbformat, Neovim
  extmark API, a crate's docs, snacks.nvim internals);
- finding where something lives in the code, or how something is used across files;
- reading logs, kernel stderr, CI output, or long test results;
- comparing behaviour with Jupyter / JupyterLab;
- any "go look and tell me" question.

### Keep it in the large model when…

- deciding *what* to build and *how* (plans, trade-offs, protocol changes);
- writing or changing code, tests and docs;
- reviewing a worker's findings before acting on them (workers can be wrong);
- the answer is already in context — don't re-delegate what you already know.

### How to delegate well

1. Ask a **specific question** with the expected **output format and length**
   ("≤ 15 lines, file:line references, no code dumps").
2. Give the worker the **paths or URLs** it needs; say what to ignore.
3. Run independent workers **in parallel**.
4. Treat reports as leads: verify the one or two facts you act on.

## Agents in this repo (Claude Code)

Defined in `.claude/agents/`, all on a small model:

- **`researcher`** — external docs/specs/web research → concise, cited findings.
- **`code-scout`** — searches and reads this codebase → file:line map and summary.
- **`test-runner`** — builds and runs the test suites → pass/fail summary with only the
  relevant failure excerpts.

Other agent tools: mirror the same split (small model for the three roles above, large
model for planning and implementation).

## Session protocol (work that survives across sessions)

Agents forget everything between sessions; the repository must not. Every session:

1. **Start** — read `docs/STATUS.md` (printed automatically by the SessionStart hook in
   `.claude/settings.json`), the top entry of `docs/SESSION_LOG.md`, and the unchecked
   items of `docs/ROADMAP.md`. In Claude Code, `/resume` does this.
2. **Work** — one roadmap item at a time; commit when it is tested. Record any
   non-obvious choice in `docs/DECISIONS.md` as you make it, and keep
   `docs/PROTOCOL.md` in step with any RPC change.
3. **Stop** — before the session ends (or the context fills up): tick the roadmap,
   add a session-log entry, rewrite STATUS.md, commit and push. In Claude Code,
   `/handoff` does this. Never leave finished work only in the conversation.

| File | Holds | Size |
|---|---|---|
| `docs/STATUS.md` | where things stand, what is next | ≤ 40 lines |
| `docs/ROADMAP.md` | the checklist of everything planned and done | grows |
| `docs/SESSION_LOG.md` | one short entry per session, newest first | grows |
| `docs/DECISIONS.md` | why things are the way they are | grows |
| `docs/PROTOCOL.md` | engine ↔ Neovim RPC spec | kept exact |

## Project map (so nobody has to crawl it)

- `src/main.rs` — engine entry: reads requests, writes answers and events. `handlers.rs` (the requests), `state.rs` (open notebooks), `start.rs` (kernels come and go), `run.rs` (the queue), `events.rs` (messages from kernels), `outputs.rs` (outputs as the notebook stores them), `widgets.rs` (ipywidgets as text), `explore.rs` + `explore.py` (variables and tables).
- `src/kernel/` — `mod.rs` (a running kernel), `local.rs` (ZeroMQ), `remote.rs` (Jupyter server), `wire.rs` (wire protocol + HMAC), `process.rs` (process groups), `spec.rs` (which kernel), `pyenv.rs` (finding environments), `env.rs` (preparing one, GPUs), `picks.rs` (kernels chosen by hand).
- `src/notebook.rs` — lossless `.ipynb` model and the percent-format buffer conversion; `notebook/json.rs` (the file's own JSON layout), `disk.rs` (safe writes), `legacy.rs` (nbformat 2/3).
- `src/recovery.rs`, `lua/uraynus/recovery.lua` — crash recovery, files that can't be opened as notebooks.
- `src/pictures.rs` — pictures of text cells (files, attachments, web), pictures for the terminal.
- `src/render/` — outputs → styled virtual lines. `mod.rs` picks the best form of an output; `screen.rs` (cursor movement, `\r`), `text.rs` (ANSI, folding), `traceback.rs`, `table.rs`, `html.rs`, `markdown.rs`, `latex.rs`, `chart.rs` (plotly/vega pages), `image.rs` (cache, recolouring), `cells.rs` (block characters), `sixel.rs`.
- `tests/notebooks/` — every kind of output, to look at after a change to the renderer.
- `lua/uraynus/` — Neovim side: `notebook.lua` (buffer, disk reload), `cells.lua` (layout, ids), `view.lua` + `box.lua` + `column.lua` (drawing), `output.lua` (output lines), `actions.lua` (commands and their keys), `edit.lua` (changing cells), `sections.lua` (headings, folds), `float.lua` (output windows), `variables.lua` + `viewer.lua` (variables panel, tables), `vtext.lua` (width and cuts of virtual text), `kernel.lua`, `remote.lua`, `input.lua` (`input()`), `notify.lua` (long runs), `clipboard.lua` (pictures), `markdown.lua` + `inline.lua` (rendered text cells), `prose.lua` (typing in them), `images.lua` + `sixel.lua` + `terminal.lua` (pictures), `toolbar.lua` (winbar buttons, lualine), `mouse.lua`, `lsp.lua` + `ipython.lua` (language servers, format on save), `complete.lua` (completion and hover from the kernel), `rpc.lua`, `install.lua`, `keys.lua`, `ui.lua` (highlights), `health.lua`, `config.lua`.
- `lua/uranus/init.lua` — the old name, for old configs.
- `plugin/uraynus.lua` — autocmds (`BufReadCmd`/`BufWriteCmd *.ipynb`) and `:Uraynus`.
- `lazy.lua`, `build.lua` — lazy.nvim spec and install hook.
- `tests/*.lua` — headless Neovim tests, most against a real ipykernel; `tests/lib/child.lua` drives a second Neovim with keys and clicks. `tests/docs.lua` compares README, help and PROTOCOL.md with the code. `tests/engine/` — the engine alone, in Python.

## Checks before you push

```sh
cargo fmt --check && cargo clippy --release -- -D warnings && cargo test --release
cargo build --release
tests/run.sh                                            # everything else, ~3 minutes
nvim --headless -u NONE -c "luafile tests/e2e.lua"      # one suite
python tests/engine/run.py lifecycle.test_interrupt     # some engine tests
LU_RUNS=50 tests/run.sh tests/roundtrip.lua             # random work, for longer
```

They need Python with the packages that `.github/workflows/ci.yml` installs; parts whose
tools are missing say so and are skipped. CI runs all of it on Linux, macOS and Windows.
Hand these runs to the `test-runner` agent and read only its summary.
