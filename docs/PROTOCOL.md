# Engine ↔ Neovim protocol

The Rust engine (`bin/uraynus`) is started by `lua/uraynus/rpc.lua` with `jobstart` and
talks **JSON lines** on stdin/stdout: one JSON object per line, UTF-8, no framing.
Closing stdin (or SIGTERM/SIGHUP) makes the engine shut every kernel down and exit.

## Requests (Neovim → engine)

```json
{"id": 7, "method": "execute", "params": {"nb": "/abs/path.ipynb", "cells": ["c1"]}}
```

Replies are `{"id": 7, "result": …}` or `{"id": 7, "error": "message"}`.
`nb` is the notebook's id: the absolute path it was opened with (it stays the same after
`:saveas`, so always use the `nb` that `open` returned).

| method | params | result |
|---|---|---|
| `hello` | – | `{version}` (Cargo version; Lua warns when it differs from the plugin) |
| `configure` | `max_lines?`, `image_dir?`, `blocks?: {cols, rows, bg?, fg?} \| false` (`"#rrggbb"`; given for dark themes), `auto_kernel?` | `true` |
| `open` | `path`, `reload?`, `recover?`, `lines?`, `markers?` | `{nb, lines, markers, cells, filetype, comment, kernel, python, notice, recovery, in_use…}` (buffer text in percent format; the last three: see Recovery) |
| `sync` | `nb`, `lines`, `markers` | `{markers}`: buffer → notebook model; cell ids follow the extmark `markers` |
| `save` | `nb`, `lines`, `markers`, `path?`, `force?`, `rename?` | `{markers}`: sync, then write. An error, and nothing written, when the file was changed by another program, is read-only, or is another existing file, unless `force` (`:w!`). `rename`: the notebook lives at `path` from now on (`:saveas`) |
| `snapshot` | `nb`, `lines`, `markers` | `true`: the buffer's text for the recovery copy; the notebook itself is untouched |
| `discard_recovery` / `drop_changes` | `nb` | `true`: forget the changes found on open / the unsaved ones made since |
| `execute` | `nb`, `cells: [id]` | `true`; progress arrives as `cell` events |
| `kernels` | `nb?`, `refresh?` | `[kernelspec]` (kernelspecs + project venvs/conda) |
| `start` / `restart` / `set_kernel` | `nb`, `name?` | `true`; progress as `kernel` events |
| `interrupt` | `nb` | `true` (SIGINT, or `JPY_INTERRUPT_EVENT` on Windows) |
| `shutdown` / `close` | `nb` | `true` |
| `clear` | `nb`, `cells?` | `true` |
| `input_reply` | `nb`, `value` | `true` (answer to `input()`) |
| `inspect` / `complete` | `nb`, `code`, `cursor` | kernel reply content |
| `output_text` | `nb`, `cell` | `{text, images, files}`: full output for `<leader>jo` |
| `export` | `nb`, `path`, `force?` | `true`: write a percent-format script; an error when the file exists, unless `force` |

## Events (engine → Neovim)

```json
{"event": "cell", "params": {…}}
```

| event | params |
|---|---|
| `cell` | `nb`, `cell`, `state` (`queued` `running` `done` `error` `aborted` `idle`), `count`, `rendered: {lines, images, files, truncated, error}` |
| `kernel` | `nb`, `state` (`preparing` `starting` `idle` `busy` `dead` `missing` `off`), `name`, `display_name`, `gpu?`, `python?`, `message?` |
| `input_request` | `nb`, `cell`, `prompt`, `password` |
| `log` | `level`, `message` |

`rendered.lines` is a list of virtual lines; each line is a list of `[text, hl_group]`
chunks. Dynamic groups: `UraynusAnsi_rrggbb` (truecolor ANSI) and
`UraynusPx_<fg>_<bg>` (image quadrant blocks; each colour is `rrggbb`, or `none` for the
editor's own background); the Lua side defines them on first use (`ui.ensure_hl`).

`rendered.error` is null or `{count, line, message}`: the 1-based line that failed in the
cell with that execution count. `python` is the interpreter the kernel runs on (in `open`:
the one it would start), or null.

`preparing` comes before `starting` when a Python environment is being set up
(`kernel/env.rs`); its `message` says what is happening. A failed setup arrives as a
`log` event with the failing command's output. `gpu` is a label such as
`NVIDIA GeForce RTX 4070 (12 GB)`, or null.

The binary also answers `uraynus --kernels` (what discovery finds from the current
directory) and `uraynus --gpu` (the detected GPU, or `none`).

## Timing rules

- `running` updates for a cell are coalesced: at most one every 30 ms.
- A cell is finished only when **both** its `execute_reply` (shell) and its iopub
  `status: idle` have arrived; the two sockets are not ordered, and outputs can arrive
  after the reply. A kernel that never sends `idle` is finished when its next request
  turns busy.

## Buffer text

A marker is a line of optional blanks, the comment leader, optional blanks and `%%`,
followed by the end of the line, a blank or `[`: `# %%`, `#%% [markdown]`, `# %% title`.
`# %%time` (a commented-out magic) is not one. Lua: `(line .. " "):match("^%s*#%s*%%%%[%s%[]")`.
A line *inside* a cell that looks like a marker has a backslash in the buffer, `# \%%`, and
one more if it already had some; the engine takes it off again. Text after the marker is the
cell's title, stored as `metadata.title` like jupytext does.

A marker in `sync` may carry the id of a cell that was removed earlier: the cell comes back
with its outputs. Without an id, a cell whose text is exactly that of a removed one is that
cell (cut and paste). A copy of a cell that is still there gets a new id and no outputs.

## Recovery

While a notebook has unsaved changes, the engine keeps a copy of it, outputs included, in
`<state dir>/lazy-uraynus/recovery/` (0600), at most every 2 s. Saving, `close` and
`drop_changes` remove it. If the engine's stdin closes without those (a crash), it stays.

`open` then returns `recovery: {path, time, saved_since, lines}` (seconds since 1970; was the
file saved after the copy; the copy's buffer text). `open` with `reload` and `recover` loads
the copy, if there is one, instead of the file. `lines` and `markers` are for an engine that
was restarted: the buffer the editor still has, whose cells keep their ids. `in_use` is the pid of another Neovim's engine that has the
notebook open (0 if unknown). `notice` is a sentence for the user, such as "old format".
