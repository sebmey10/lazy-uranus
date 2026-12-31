# Engine ↔ Neovim protocol

The Rust engine (`bin/uraynus`) is started by `lua/uraynus/rpc.lua` with `vim.system` and
talks **JSON lines** on stdin/stdout: one JSON object per line, UTF-8, no framing.
Closing stdin (or SIGTERM/SIGHUP) makes the engine shut every kernel down and exit within
about a second. When it is killed instead, its kernels die with it (see "Processes").

## Requests (Neovim → engine)

```json
{"id": 7, "method": "execute", "params": {"nb": "/abs/path.ipynb", "cells": ["c1"]}}
```

Replies are `{"id": 7, "result": …}` or `{"id": 7, "error": "message"}`.
`nb` is always the notebook's absolute path (its id). Everything is answered at once, in
order, except `inspect`, `complete` and `connect`, which wait for somebody else.

| method | params | result |
|---|---|---|
| `hello` | – | `{version}` (Cargo version; Lua warns when it differs from the plugin) |
| `configure` | `max_lines?`, `width?`, `page?: {bg, fg} \| false`, `blocks?: {cols?, rows?, dots?} \| false`, `image_dir?`, `auto_kernel?` (see below) | `true` |
| `open` | `path`, `reload?`, `lines?`, `markers?` | `{nb, lines, markers, cells, filetype, comment, kernel, kernel_state, python…}` (buffer text in percent format) |
| `sync` | `nb`, `lines`, `markers` | `{markers}`: buffer → notebook model; cell ids follow the extmark `markers` |
| `save` | `nb`, `lines`, `markers`, `path?` | `{markers}`: sync, then atomic Jupyter-style write |
| `execute` | `nb`, `cells: [id]` | `true`; progress arrives as `cell` events |
| `interrupt` | `nb` | `true`; see "Running cells" |
| `kernels` | `cwd` | `[{name, display_name, language, source, needs_ipykernel}]`, best first |
| `start` / `restart` | `nb` | `true`; progress as `kernel` events |
| `set_kernel` | `nb`, `name` | `true`; remembered for this notebook on this machine |
| `connect` | `nb`, `url`, `name?` | see "Remote kernels" |
| `shutdown` / `close` | `nb` | `true`; `close` also forgets the notebook |
| `clear` | `nb`, `cells?` | `{cells: [id]}` |
| `input_reply` | `nb`, `value` | `true` (answer to `input()`; ignored when nothing asks any more) |
| `inspect` | `nb`, `code`, `cursor_pos` | `{found, text}` |
| `complete` | `nb`, `code`, `cursor_pos` | the kernel's `complete_reply` content |
| `output_text` | `nb`, `cell` | `{text, images, files}`: full output for `<leader>jo`. Text over 4 MB loses its middle; a line in it names the file that has all of it |
| `sixel` | `path`, `width`, `height` (pixels), `bg?` (`"#rrggbb"`) | `{data}`: the picture file as sixel, ready to write to the terminal |
| `export` | `nb`, `path` | `true`: write a percent-format script |

### `configure`

What isn't given stays as it was; it applies to what is rendered from then on.
- `max_lines`: about how many screen rows of text an output may take (0 = no limit).
- `width`: screen columns there are for outputs. Tables are fitted to it, and wrapped lines
  counted with it. Default 100.
- `page`: the editor's `Normal` colours (`"#rrggbb"`). Charts on white paper are shown with
  see-through paper and black ink in `fg`, both as pictures and as blocks. `false` = as they
  come.
- `blocks`: draw pictures with block characters, at most `cols`×`rows` cells (100×28).
  `dots`: `"quadrant"` (2×2 per cell, any terminal), `"sextant"` (2×3, default) or
  `"octant"` (2×4: foot ≥ 1.20, Ghostty). `false` = the editor shows the files in `images`.

### `open`

- Without `reload`, a notebook that is open already is returned as it is.
- With `reload`, it is read from disk again. What runs goes on: the running cell keeps the
  output it has so far, waiting cells still run unless they are gone from the file.
- With `lines` and `markers`, the file is read and the editor's buffer applied on top,
  keeping the ids in `markers`, also of cells that were never saved. This is how a buffer
  is given to a new engine after the old one was killed. Outputs are those of the file.
- `cells` holds the cells that have something to show, as in `cell` events; `state` is
  `idle`, `running` or `queued`.
- `python` is the interpreter that running a cell would use, or null.

## Events (engine → Neovim)

```json
{"event": "cell", "params": {…}}
```

| event | params |
|---|---|
| `cell` | `nb`, `cell`, `state` (`queued` `running` `done` `error` `aborted`), and unless only the state changed: `count`, `rendered: {lines, images, files, truncated, error}` |
| `kernel` | `nb`, `state` (`preparing` `starting` `idle` `busy` `dead` `missing` `off`), `name`, `display_name`, `gpu?`, `python?`, `message?` |
| `input_request` | `nb`, `cell`, `prompt`, `password` |
| `log` | `level` (`info` `warn` `error`), `message`: for the user to read |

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
cell with that execution count.

A finished cell can get more `cell` events: from a thread it left running, or from
`display(…).update()` in another cell. They carry its final state again.

`preparing` comes before `starting` when a Python environment is being set up
(`kernel/env.rs`); its `message` says what is happening. A failed setup, a kernel that
doesn't start and one that dies all end in `dead`, with a `message` that explains it.
`gpu` is a label such as `NVIDIA GeForce RTX 4070 (12 GB)`, or null.

The binary also answers `uraynus --kernels` (what discovery finds from the current
directory) and `uraynus --gpu` (the detected GPU, or `none`).

## Running cells

- The engine keeps the queue and gives the kernel **one cell at a time**, with the code the
  cell had when the user ran it. Running a waiting cell again only updates its code; a
  cell deleted while it waits doesn't run.
- A cell that fails aborts the waiting ones (`aborted`), unless it is tagged
  `raises-exception`.
- `interrupt` aborts the waiting cells at once and interrupts the running one, as soon as
  the kernel has begun with it. While a kernel starts or its environment is prepared, it
  ends that instead: the kernel is `off`. A cell that takes no notice for 5 seconds
  causes a `log` event; restarting the kernel always works.
- `restart`, `shutdown` and `set_kernel` abort everything first. A new kernel starts when
  the old one is gone (it may need the same GPU memory), which gets 2 seconds for its
  `atexit` handlers.
- When the kernel dies, the running cell ends as `error`, with an output that says why.
  The next `execute` starts a new one.
- A cell is finished only when **both** its `execute_reply` (shell) and its iopub
  `status: idle` have arrived; the two sockets are not ordered, and outputs can arrive
  after the reply. If one of them never comes, the cell is finished after 3 quiet seconds.
- Output updates are coalesced: at most one every 30 ms per cell, fewer when drawing takes
  long or the editor doesn't keep up.
- A stream keeps at most 64 MB: beyond that its middle is dropped.
- ipywidgets are shown as text that follows their state (`src/widgets.rs`); the notebook
  keeps the display Jupyter would save.

## Processes

Each kernel, and each command that prepares an environment, runs in its own process group
(job object on Windows), which is killed when the kernel ends. On Unix a small `sh`
waits for the engine's end of a pipe to close and then kills the group, so nothing
survives a killed engine either. A process that leaves the group on purpose
(`start_new_session=True`) is left alone.

The connection file is only readable by the user and is deleted once the kernel is up.

## Remote kernels

`connect {nb, url}` with the address of a Jupyter server, as its log prints it or the
browser shows it (`http://host:8888/?token=…`, also `…/user/me/lab`), answers what there is:

```json
{"host": "gpu-box", "kernels": [
  {"name": "8f3c…", "display_name": "Python 3", "language": "python", "running": "train.ipynb"},
  {"name": "python3", "display_name": "Python 3", "language": "python", "running": null}]}
```

`running` says who uses a kernel that runs already (or its state); null means "start a new
one". `connect {nb, url, name}` then uses that one: `true`, and `kernel` events as for
`start`. `set_kernel` goes back to a local kernel.

- The token is kept in memory only. It is not in the notebook, in events or in errors.
- `close` and quitting Neovim **leave the kernel running**; `connect` finds it again.
  `shutdown` and `restart` end one that was started from here. One that was only joined is
  never shut down; `restart` restarts it in place.
- A lost connection is picked up again for 30 minutes. The server keeps the output
  meanwhile.
