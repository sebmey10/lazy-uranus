# Engine ↔ Neovim protocol

The Rust engine (`bin/uranus`) is started by `lua/uranus/rpc.lua` with `jobstart` and
talks **JSON lines** on stdin/stdout: one JSON object per line, UTF-8, no framing.
Closing stdin (or SIGTERM/SIGHUP) makes the engine shut every kernel down and exit.

## Requests (Neovim → engine)

```json
{"id": 7, "method": "execute", "params": {"nb": "/abs/path.ipynb", "cells": ["c1"]}}
```

Replies are `{"id": 7, "result": …}` or `{"id": 7, "error": "message"}`.
`nb` is always the notebook's absolute path (its id).

| method | params | result |
|---|---|---|
| `hello` | – | `{version}` (Cargo version; Lua warns when it differs from the plugin) |
| `configure` | `max_lines?`, `image_dir?`, `blocks?: {cols, rows} \| false` | `true` |
| `open` | `path`, `reload?`, `kernel?` | `{nb, lines, markers, cells, filetype, comment, kernel…}` (buffer text in percent format) |
| `sync` | `nb`, `lines`, `markers` | `{markers}`: buffer → notebook model; cell ids follow the extmark `markers` |
| `save` | `nb`, `lines`, `markers`, `path?` | `{markers}`: sync, then atomic Jupyter-style write |
| `execute` | `nb`, `cells: [id]` | `true`; progress arrives as `cell` events |
| `kernels` | `nb?`, `refresh?` | `[kernelspec]` (kernelspecs + project venvs/conda) |
| `start` / `restart` / `set_kernel` | `nb`, `name?` | `true`; progress as `kernel` events |
| `interrupt` | `nb` | `true` (SIGINT, or `JPY_INTERRUPT_EVENT` on Windows) |
| `shutdown` / `close` | `nb` | `true` |
| `clear` | `nb`, `cells?` | `true` |
| `input_reply` | `nb`, `value` | `true` (answer to `input()`) |
| `inspect` / `complete` | `nb`, `code`, `cursor` | kernel reply content |
| `output_text` | `nb`, `cell` | `{text, images, files}`: full output for `<leader>jo` |
| `export` | `nb`, `path` | `true`: write a percent-format script |

## Events (engine → Neovim)

```json
{"event": "cell", "params": {…}}
```

| event | params |
|---|---|
| `cell` | `nb`, `cell`, `state` (`queued` `running` `done` `error` `aborted` `idle`), `count`, `rendered: {lines, images, files, truncated}` |
| `kernel` | `nb`, `state` (`starting` `idle` `busy` `dead` `missing`), `name`, `display_name`, `message?` |
| `input_request` | `nb`, `cell`, `prompt`, `password` |
| `log` | `level`, `message` |

`rendered.lines` is a list of virtual lines; each line is a list of `[text, hl_group]`
chunks. Dynamic groups: `UranusAnsi_rrggbb` (truecolor ANSI) and
`UranusPx_rrggbb_rrggbb` (image half-blocks: fg = top pixel, bg = bottom pixel); the Lua
side defines them on first use (`ui.ensure_hl`).

## Timing rules

- `running` updates for a cell are coalesced: at most one every 30 ms.
- A cell is finished only when **both** its `execute_reply` (shell) and its iopub
  `status: idle` have arrived; the two sockets are not ordered, and outputs can arrive
  after the reply. A kernel that never sends `idle` is finished when its next request
  turns busy.
