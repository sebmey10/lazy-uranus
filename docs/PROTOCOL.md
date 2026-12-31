# Engine ↔ Neovim protocol

The Rust engine (`bin/uraynus`) is started by `lua/uraynus/rpc.lua` with `jobstart` and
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
| `configure` | `max_lines?`, `width?`, `page?: {bg, fg} \| false`, `blocks?: {cols?, rows?, dots?} \| false`, `image_dir?`, `auto_kernel?` (see below) | `true` |
| `open` | `path`, `reload?`, `kernel?` | `{nb, lines, markers, cells, filetype, comment, kernel, python…}` (buffer text in percent format) |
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
| `sixel` | `path`, `width`, `height` (pixels), `bg?` (`"#rrggbb"`) | `{data}`: the picture file as sixel, ready to write to the terminal |
| `export` | `nb`, `path` | `true`: write a percent-format script |

`configure`: what isn't given stays as it was; it applies to what is rendered from then on.
- `max_lines`: about how many screen rows of text an output may take (0 = no limit).
- `width`: screen columns there are for outputs. Tables are fitted to it, and wrapped lines
  counted with it. Default 100.
- `page`: the editor's `Normal` colours (`"#rrggbb"`). Charts on white paper are shown with
  see-through paper and black ink in `fg`, both as pictures and as blocks. `false` = as they
  come.
- `blocks`: draw pictures with block characters, at most `cols`×`rows` cells (100×28).
  `dots`: `"quadrant"` (2×2 per cell, any terminal), `"sextant"` (2×3, default) or
  `"octant"` (2×4: foot ≥ 1.20, Ghostty). `false` = the editor shows the files in `images`.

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
chunks. Some groups are described by their name and defined on first use
(`ui.resolve_hl`):
- `UraynusSgr_<fg>_<bg>_<attributes>`: coloured text. A colour is `rrggbb`, `none`, or the
  name of a group without `Uraynus` whose text colour is meant (`AnsiRed`, `Output`,
  `Stderr`). Attributes are letters: `b`old, `d`im, `i`talic, `u`nderline, `r`everse,
  `s`trikethrough.
- `UraynusPx_<fg>_<bg>`: picture cells (`none` = the editor's own background). Such lines
  must not be wrapped. Define a group per colour (`Fg_x`, `Bg_y`) and use both, not one per
  pair: the engine sends less than 8000 different colours, Neovim has room for 20 000 groups.

`rendered.images` is a list of `{path, mime, line, width, height}`: the file to show (already
recoloured for `page`), the index of its placeholder in `lines`, its size in pixels.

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
