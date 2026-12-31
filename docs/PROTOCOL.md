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
`nb` is the notebook's id: the absolute path it was opened with. It stays the same after
`:saveas`, so always use the `nb` that `open` returned. Everything is answered at once, in
order, except `inspect`, `complete`, `connect` and `explore`, which wait for somebody else,
and `picture` and `for_terminal`, which take a moment.

| method | params | result |
|---|---|---|
| `hello` | – | `{version}` (Cargo version; Lua warns when it differs from the plugin) |
| `open` | `path`, `reload?`, `recover?`, `lines?`, `markers?` | `{nb, lines, markers, cells, filetype, comment, kernel, kernel_state, python, notice, recovery, in_use…}` (buffer text in percent format) |
| `configure` | `max_lines?`, `width?`, `page?: {bg, fg} \| false`, `blocks?: {cols?, rows?, dots?} \| false`, `auto_kernel?` (see below) | the outputs that look different now: a list of `cell` events |
| `sync` | `nb`, `lines`, `markers` | `{markers}`: buffer → notebook model; cell ids follow the extmark `markers` |
| `save` | `nb`, `lines`, `markers`, `path?`, `force?`, `rename?` | `{markers}`: sync, then write. An error, and nothing written, when the file was changed by another program, is read-only, or is another existing file, unless `force` (`:w!`). `rename`: the notebook lives at `path` from now on (`:saveas`) |
| `snapshot` | `nb`, `lines`, `markers` | `true`: the buffer's text for the recovery copy; the notebook itself is untouched |
| `discard_recovery` / `drop_changes` | `nb` | `true`: forget the changes found on open / the unsaved ones made since |
| `execute` | `nb`, `cells: [id]` | `true`; progress arrives as `cell` events |
| `execute_code` | `nb`, `code` | `true`: run code that isn't a cell (a selection). Its `cell` events carry the id `selection`; nothing of it is saved, the execution count stays, and a failure stops no waiting cell |
| `interrupt` | `nb` | `true`; see "Running cells" |
| `kernels` | `cwd` | `[{name, display_name, language, source, needs_ipykernel, path}]`, best first; `path` is the environment or interpreter |
| `restart` | `nb` | `true`; progress as `kernel` events |
| `set_kernel` | `nb`, `name` | `true`; remembered for this notebook on this machine |
| `connect` | `nb`, `url`, `name?` | see "Remote kernels" |
| `shutdown` / `disconnect` / `close` | `nb` | `true`. `disconnect` leaves a remote kernel running and goes back to local ones; `close` does too, and forgets the notebook |
| `changed_on_disk` | `nb` | does the file hold something else than when it was last read or written? |
| `moved` | `nb`, `path` | `true`: the file has another name now, the kernel stays |
| `clear` | `nb`, `cells?` | `{cells: [id]}` |
| `input_reply` | `nb`, `value` | `true` (answer to `input()`; ignored when nothing asks any more) |
| `inspect` | `nb`, `code`, `cursor_pos` | `{found, text}` |
| `complete` | `nb`, `code`, `cursor_pos` | the kernel's `complete_reply` content |
| `output_text` | `nb`, `cell` | `{lines, images, files}` like `rendered`: full output for `<leader>jo`, with whole tracebacks and original images. Text over 4 MB loses its middle; a line in it names the file that has all of it |
| `explore` | `nb`, `what`, `args?`, `cell?` | see "Variables and tables" |
| `picture` | `nb`, `cell?`, `source`, `width?`, `remote?` | a picture of a text cell, as `{images: [one], lines}` like `rendered`. `source`: a path, `attachment:…`, `data:…` or a web address (kept in the cache for a week; an error when `remote` is false). `width` in pixels, from `<img width>` |
| `for_terminal` | `path`, `width`, `height` (pixels), and `canvas: [w, h]` or `strip`, `bg?`, `from?`, `to?` | the picture file scaled to that size. `canvas`: `{png}`, base64, at the top left of a see-through picture of that size. `strip`: `{strips}`, a sixel picture for every `strip` pixels of height; `from`/`to`: only these columns of pixels |
| `maths` | `sources: [LaTeX]` | for each a list of lines: one, or several for maths on its own (`$$…$$`, `\\[…\\]`, `\begin{…}`) |
| `export` | `nb`, `path`, `force?` | `true`: write a percent-format script; an error when the file exists, unless `force` |

### `configure`

What isn't given stays as it was.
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
  is given to a new engine after the old one was killed. Outputs are those of the file, or
  with `recover` those of the recovery copy, which is newer.
- `folds` says what Jupyter had folded, by cell id: `"section"` (all below a heading),
  `"source"` or `"output"`.
- `cells` holds the cells that have something to show, as in `cell` events; `state` is
  `idle`, `running` or `queued`. With `lines`, also those of the file that aren't in the
  buffer: undo can bring them back. `selection` is one of them while it runs or waits.
- `python` is the interpreter that running a cell would use, or null.

## Events (engine → Neovim)

```json
{"event": "cell", "params": {…}}
```

| event | params |
|---|---|
| `cell` | `nb`, `cell`, `state` (`queued` `running` `done` `error` `aborted`, or `idle`: it doesn't run after all), and unless only the state changed: `count`, `rendered: {lines, images, files, truncated, error}` |
| `kernel` | `nb`, `state` (`preparing` `starting` `idle` `busy` `dead` `missing` `off`), `name`, `display_name`, `gpu?`, `python?`, `remote` (the server's host, or false), `message?` |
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
recoloured for `page`), the index of its placeholder in `lines`, the size in pixels it is meant
to be shown at (half of the file's for a "retina" plot).

`rendered.error` is null or `{count, line, code, message}`: the 1-based line that failed in the
cell with that execution count, and what it says.

A finished cell can get more `cell` events: from a thread it left running, or from
`display(…).update()` in another cell. They carry its final state again.

`preparing` comes before `starting` when a Python environment is being set up
(`kernel/env.rs`); its `message` says what is happening. A failed setup, a kernel that
doesn't start and one that dies all end in `dead`, with a `message` that explains it.
`gpu` is a label such as `NVIDIA GeForce RTX 4070 (12 GB)`, or null.

The binary also answers `uraynus --kernels` (what discovery finds from the current
directory), `uraynus --gpu` (the detected GPU, or `none`)
and `uraynus --folders` (what it writes where, separated by a tab).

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
(`start_new_session=True`) is left alone. An interrupt is a signal to the group, and on
Windows a Ctrl-C in the kernel's own invisible console.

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
`restart`. `set_kernel` goes back to a local kernel.

- The token is kept in memory only. It is not in the notebook, in events or in errors.
- `close` and quitting Neovim **leave the kernel running**; `connect` finds it again.
  `shutdown` and `restart` end one that was started from here. One that was only joined is
  never shut down; `restart` restarts it in place.
- A lost connection is picked up again for 30 minutes. The server keeps the output
  meanwhile.

## Variables and tables

`explore {nb, what, args}` asks a Python kernel about the user's variables. The answers come
from `src/explore.py`, which runs in the kernel as the value of an expression in a silent, empty
execution (`user_expressions`): nothing is added to the user's names, `In` / `Out` or output. It
stays there as a module under a name of its own.

| what | args | result |
|---|---|---|
| `variables` | – | `{variables: [{name, type, info, size, table}], total, memory}`, the one changed last first. `memory`: `{device, tensors, kernel?, used?, total?}` per GPU this kernel uses, in bytes |
| `details` | `name` | `{about: [words], size, text}` |
| `delete` | `name` | null |
| `tables_of` | `count`, `code` | `[{title, target}]`: what of a cell's output can be a table |
| `table` | `target: {name: expression} \| {out: n}`, `rows: [from, to]`, `cols: [from, to]`, `small?`, `sort?: {col, descending}`, `filter?: {col, text}`, `index?: [0, ":", ":"]`, `reload?` | `{type, shape, index, array, filtered, all_rows, rows, cols, first, left, labels, columns: [{name, dtype, right, cells, nulls}]}`: text ready to show. With at most `small` cells, all of it |
| `table_stats` / `table_cell` / `table_row` | `col` / `row`, `col` / `row` | about the table of the last `table`: `[[word, value]]` / `{copy, text}` / tab-separated text |
| `close` | – | forget that table |
| `stop` | – | interrupt a question that takes long. Never touches a cell |

- While a cell runs or waits, everything but `close` and `stop` is refused ("The kernel is
  busy."): a question is never in the way of a cell.
- With `cell`, the question is refused unless the running kernel ran that cell.
- There is no time limit; a big table can take seconds to sort.

## Buffer text

A marker is a line of optional blanks, the comment leader, optional blanks and `%%`,
followed by the end of the line, a blank or `[`: `# %%`, `#%% [markdown]`, `# %% title`.
`# %%time` (a commented-out magic) is not one.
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
the copy, if there is one, instead of the file. `in_use` is the pid of another Neovim's
engine that has the notebook open (0 if unknown). `notice` is a sentence for the user, such
as "this notebook is in the old format 3 …".
