# 🪐 lazy-uraynus

**Jupyter notebooks in LazyVim. Open any `.ipynb`, run cells, see outputs inline, save. It just works.**

The notebook engine is written in Rust: it speaks the Jupyter protocol directly over
ZeroMQ, without needing a Jupyter server or a Python bridge. Neovim stays fast while kernels stream output.

```
  1  Markdown ──────────────────────────────────────────────────────────────
  2 # Sales analysis
  3 Load the data and look at it.
  4
  5  In [1]: ✓ 14ms ────────────────────────────────────────────────────────
  6 import time
  7 for i in range(3):
  8     print(f'step {i}')
  9 {'total': 42, 'items': [1, 2, 3]}
    │ step 0
    │ step 1
    │ step 2
    │ {'total': 42, 'items': [1, 2, 3]}
 10
 11  In [2]: ✗ 23ms ────────────────────────────────────────────────────────
 12 undefined_name + 1
    │ NameError: name 'undefined_name' is not defined
    │ line 1  undefined_name + 1
    │ <leader>jo shows the full traceback
```

## Features

- **Open any notebook**: yours, a colleague's, one from GitHub. Outputs, metadata,
  attachments and unknown fields are preserved, and files are written exactly the way
  Jupyter writes them, so git diffs stay clean.
- **Looks like Google Colab**: each code cell sits in its own outlined box
  (`╭───┬─ 3  1.2s ──╮`) with a narrow column on its left that is one big run button
  (■ to stop while it runs); click anywhere in that column. The selected cell has a thick,
  coloured outline and shows its ▶; outputs and plots appear right
  under the box, and markdown cells read as plain, rendered prose. Prefer the classic
  Jupyter look? Set `boxed_cells = false`.
- **Add cells like in VS Code**: a `+ Code  + Text` bar sits under the selected cell;
  click a button and start typing in the new cell. (`<leader>jb` / `<leader>jB` do the
  same from the keyboard.)
- **Cell buttons**: the selected cell shows `Run above`, `Run below` and `Delete` on its
  top edge (`<leader>ju`, `<leader>je`, `<leader>jd` from the keyboard).
- **Press play**: click a cell's left column or press `<CR>` on its top edge to run it.
  The window bar has Run all, + Code, + Text and Outline, plus Stop while something runs.
  Click the kernel name on the right to restart, clear all outputs or change the kernel.
  The bar shrinks to icons in narrow windows.
- **Know what's out of date**: a cell edited after it ran says `edited since run`, until
  you run it again or undo the edit.
- **Short errors**: the message first, then the lines you wrote, with library frames
  counted instead of listed. The line that failed is marked in the cell, and `<leader>jo`
  shows the full traceback.
- **Fold and find**: click the ▾ next to an output (or `<leader>jz`) to fold it, and use
  the outline (`<leader>jO`) to jump to a heading.
- **Run like Jupyter**: `Shift-Enter` runs a cell and moves on. You also get run all,
  run above or below, interrupt, restart, and restart & run all, with execution counts,
  timing, and skipped cells after an error.
- **Full output support**: streaming stdout/stderr, `\r` progress bars (tqdm), coloured
  tracebacks, results, `display()` / `update_display`, `clear_output`,
  `input()` / `getpass()`, `?obj` help, rich HTML (opens in the browser), and styled
  `Markdown()` outputs.
- **Graphs**: matplotlib, seaborn, plotnine, PIL and any PNG/JPEG/GIF output show
  **inline**: as real images through snacks.nvim on kitty, ghostty or wezterm, and as
  truecolor block graphics on every other terminal (charts are recoloured to match a
  dark theme; the saved image stays as it is). Interactive plotly, altair/vega and
  HTML outputs are saved as standalone pages that `<leader>jo` opens in your browser.
- **Real editing**: the buffer uses your kernel's language (`python`, `julia`, `r`, …),
  so LSP, Treesitter, completion, snippets and formatting all work. IPython syntax
  (`%magic`, `!cmd`, `obj?`, top-level `await`, a bare expression at the end of a cell)
  doesn't produce false LSP errors, Pyright / basedpyright look for packages in the
  kernel's environment, and LazyVim's autoformat runs on save.
- **Rendered markdown cells**: headings, **bold**, *italic*,
  `code`, links, bullet and task lists, quotes, rules, tables, fenced code, math and
  inline HTML (`<h1>`, `<b>`, `<a>`, `<img>`, `<br>`, entities, …) are shown rendered;
  the raw markdown comes back on the line you're editing.
- **Cell operations**: insert above or below, delete, split, merge, move, change type
  (code / markdown), `]j` / `[j` motions and `ij` / `aj` text objects.
- **Kernels just work, no setup**: there is no kernel to pick. The plugin uses your
  project's `.venv` / `venv` / `$VIRTUAL_ENV` / conda env, and gets it ready the first
  time you run a cell: a venv without `ipykernel` gets it installed, a uv project with no
  venv yet gets `uv sync`, and with no Python kernel anywhere it creates its own
  environment (ipykernel, numpy, pandas, matplotlib). Other installed Jupyter kernels
  (Julia, R, …) are found too. See [How the kernel is chosen](#how-the-kernel-is-chosen).
- **GPU aware**: an NVIDIA GPU (or Apple silicon) is detected and shown in the status
  line. TensorFlow and JAX take GPU memory as they need it instead of grabbing it all,
  and `!uv pip install torch` in a cell picks the build that matches your GPU.
- **New notebooks**: use `<leader>jN` or `:Uraynus new`.
- **Plays well with others**: if the file changes on disk (git checkout, Jupyter in a
  browser) the notebook reloads, or warns you if you have unsaved edits. Sessions
  (persistence.nvim) restore notebooks.
- **Uses only what it needs**: nothing starts until you run a cell. Kernels stop when
  you close the notebook or quit Neovim, even if Neovim crashes, and anything a kernel
  started (DataLoader workers, subprocesses) goes with it, so GPU memory is freed.

## Requirements

- Neovim **0.10+** (LazyVim)
- For Python: nothing. [uv](https://docs.astral.sh/uv/) or Python 3 on your PATH is
  enough, and the kernel is set up for you on first run (uv can even download Python).
  Other languages need their Jupyter kernel installed (IJulia, IRkernel, …).
- Optional: [snacks.nvim](https://github.com/folke/snacks.nvim) (already in LazyVim) and
  a terminal with the kitty graphics protocol, for inline plots.

## Install (LazyVim / lazy.nvim)

Create `~/.config/nvim/lua/plugins/uraynus.lua`:

```lua
return {
  { "sebmey10/lazy-uraynus" },
}
```

That's all. On install, lazy.nvim downloads the prebuilt engine for your platform, or
builds it with `cargo` if no binary is available. The plugin also adds the kernel status to
lualine and a `<leader>j` group to which-key.

Then open a notebook: `nvim analysis.ipynb`.

> Run `:checkhealth uraynus` if anything looks off.

## How the kernel is chosen

For a Python notebook, the first run picks, in this order:

1. **Your project's environment**: `$VIRTUAL_ENV`, or a `.venv` / `venv` next to the
   notebook or in a folder above it, or the active conda env. If it doesn't have
   `ipykernel` yet, it's installed into it (`uv pip install`, or `pip` without uv).
2. **A uv project with no venv yet** (`pyproject.toml` + `uv.lock`): `uv sync` creates
   the venv, then step 1.
3. **Any installed Python kernel** (kernelspecs, or a `python3` on PATH with ipykernel).
4. **Its own environment** in `~/.local/share/lazy-uraynus/python`, created once with
   ipykernel, numpy, pandas and matplotlib.

These one-time steps show a notification, and the cell runs as soon as they finish.
A kernel you pick yourself with `<leader>jk` is always used as is. Set
`auto_kernel = false` if the plugin should never install anything.

## Keymaps

These are buffer-local in notebooks, under `<leader>j` by default, and mirror Jupyter's command mode.

| Key | Action |
|-----|--------|
| `Shift-Enter` | Run cell and go to the next one (creates one at the end) |
| `Ctrl-Enter` | Run cell |
| `Enter` on a cell's `▶ In [ ]` line, or a click on ▶ | Run that cell (■ stops it) |
| `<leader>jr` / `jn` | Run cell / run and advance |
| `<leader>jR` | Run all |
| `<leader>ju` / `je` | Run all above / run cell and everything below |
| `<leader>ji` | Interrupt kernel |
| `<leader>j0` / `jX` | Restart kernel / restart and run all |
| `<leader>jk` | Select kernel |
| `<leader>ja` / `jb` / `jB` | Insert cell above / below / markdown below |
| `<leader>jd` | Delete cell |
| `<leader>jy` / `jm` / `jt` | To code / to markdown / toggle |
| `<leader>js` / `jM` | Split cell at cursor / merge with next |
| `<leader>jK` / `jJ` | Move cell up / down |
| `<leader>jo` | Full output, or open image / HTML output |
| `<leader>jz` | Fold or unfold the output |
| `<leader>jc` / `jC` | Clear cell output / all outputs |
| `<leader>jh` | Inspect object under cursor (docs, like Shift-Tab) |
| `<leader>jE` | Export as script (`.py`, `.jl`, …) |
| `<leader>jO` | Outline: go to a heading |
| `<leader>jN` | New notebook (works anywhere) |
| `]j` / `[j` | Next / previous cell |
| `ij` / `aj` | Inner cell / a cell (text objects: `vij`, `yaj`, `daj`, …) |

> `Shift-Enter` and `Ctrl-Enter` need a terminal that can tell them apart from `Enter`
> (kitty, ghostty, wezterm, foot, iTerm2 with CSI u). `<leader>jn` always works.

## Commands

`:Uraynus <sub>` supports tab completion: `new [path]`, `run`, `run-all`, `run-above`,
`run-below`, `interrupt`, `restart`, `restart-run-all`, `kernel`, `clear`, `output`,
`inspect`, `export [path]`, `install-kernel`, `build`, `health`.

## How a notebook looks in the buffer

Cells use the standard *percent* format (the same as Jupytext and VS Code), so the buffer
is valid source code for your LSP:

```python
# %% [markdown]
# # A heading
# Some *markdown* text.

# %%
import numpy as np
np.arange(3)
```

You can type a `# %%` line to start a new cell, `# %% [markdown]` for markdown. Saving
writes a normal `.ipynb` with outputs.

## Configuration

Defaults are shown below. Pass any of them in `opts`:

```lua
{
  "sebmey10/lazy-uraynus",
  opts = {
    keys = true,               -- default keymaps in notebook buffers
    prefix = "<leader>j",
    max_output_lines = 40,     -- longer outputs are folded (<leader>jo shows all)
    images = true,             -- inline images with snacks.nvim when supported
    image_max_height = 20,
    image_max_width = 80,
    image_blocks = true,       -- other terminals: draw plots with colored blocks
    boxed_cells = true,        -- Colab-style boxes (false: classic Jupyter "In [n]:" rules)
    insert_buttons = true,     -- "+ Code  + Text" bar under the selected cell
    cell_actions = true,       -- Run above / Run below / Delete on the selected cell
    border = "auto",           -- box outline: "auto" (selected cell thick), "heavy" or "rounded"
    output_border = " ",       -- gutter before output lines ("│ " suits boxed_cells = false)
    wrap_output = true,        -- wrap long output lines to the window
    format_on_save = nil,      -- nil: follow LazyVim autoformat; true: always; false: never
    toolbar = true,            -- Run all, + Code, + Text, Outline, kernel menu in the window bar
    mouse = true,              -- click a cell's ▶ to run it
    statusline = true,         -- kernel status in lualine when the toolbar is off
    conceal_markdown = true,   -- hide the "# " of markdown cells
    auto_install = true,       -- fetch/build the engine if missing
    auto_kernel = true,        -- set up a Python kernel by itself (see "How the kernel is chosen")
    shutdown_on_close = true,  -- stop the kernel when the buffer is deleted
    binary = nil,              -- custom path to the `uraynus` engine
  },
}
```

Every highlight group is `default`-linked, so you can restyle with `UraynusOutput`, `UraynusError`,
`UraynusStderr`, `UraynusPromptIn`, `UraynusPromptRunning`, `UraynusPromptDone`,
`UraynusPromptError`, `UraynusRule`, `UraynusBorder`, `UraynusMarkdown`, `UraynusMdH1`…`UraynusMdH6`,
`UraynusMdBold`, `UraynusMdItalic`, `UraynusMdCode`, `UraynusMdLink`, `UraynusMdQuote`,
`UraynusCellBorder`, `UraynusCellBorderActive` (box outlines), `UraynusStrip`, `UraynusStripRun`,
`UraynusStripStop` (the button column), `UraynusCursorLine`, `UraynusCellAction`,
`UraynusCellActionDelete`, `UraynusMdH1Bg`…`UraynusMdH3Bg`, `UraynusMdTable`, `UraynusCell`, `UraynusCellActive` (Neovim 0.9 panels), `UraynusButton`, `UraynusButtonRun`, `UraynusButtonStop`, `UraynusToolbar`.

Statusline component: `require("uraynus").status()`.

## Architecture

```
Neovim (Lua)                          uraynus (Rust, tokio)                 kernels
────────────                          ────────────────────                 ───────
BufReadCmd *.ipynb ── open ────────▶  nbformat load (lossless)
buffer + extmarks  ◀─ lines/cells ──  percent-format conversion
<S-CR> ── sync + execute ──────────▶  queue → execute_request  ──ZeroMQ──▶ ipykernel / IJulia / IRkernel
virt_lines         ◀─ cell events ──  iopub → outputs → render  ◀─────────  stream, display_data, error…
BufWriteCmd ── save ───────────────▶  atomic write, Jupyter-identical JSON
```

- `src/kernel/`: Jupyter wire protocol 5.3 (HMAC-SHA256 signing), kernelspec and venv
  discovery, launch, interrupt (SIGINT, or the Win32 interrupt event on Windows), and shutdown.
- `src/notebook.rs`: the `.ipynb` model and the buffer ↔ notebook conversion. Cell ids
  follow extmarks, so outputs stay with their cell when you move or edit it.
- `src/render.rs`: converts outputs into highlighted virtual lines (ANSI colours, `\r`
  overwrite, truncation, image extraction).
- `lua/uraynus/`: buffer handling, rendering, actions, install, and health.

## Troubleshooting

- **"No Jupyter kernel found"**: with `auto_kernel = false`, install `ipykernel` in your
  project venv or run `:Uraynus install-kernel`. If the automatic setup failed, the error
  says which command failed and why (often no network). `:checkhealth uraynus` and
  `uraynus --kernels` show what was found.
- **Wrong Python / packages missing**: a `.venv` next to (or above) the notebook is
  used automatically; create one there (`uv venv`, `uv sync`) and restart the kernel,
  or pick one with `<leader>jk`.
- **GPU not shown**: the plugin asks `nvidia-smi`; if that isn't on your PATH, the GPU
  still works, it just isn't shown. `uraynus --gpu` prints what was detected.
- **Plots look blocky**: that's the fallback for terminals without the kitty graphics
  protocol. Use kitty, ghostty or wezterm for real images, or `<leader>jo` to open the
  plot in your viewer. Block graphics need `termguicolors` (on in LazyVim).
- **plotly shows a placeholder**: interactive charts open in the browser with
  `<leader>jo`. For an inline static picture, use `fig.show("png")` or set
  `plotly.io.renderers.default = "png"` (needs `kaleido`).
- **Engine missing / outdated**: run `:Lazy build lazy-uraynus` (or `:Uraynus build`).
- **ipywidgets** render as their text fallback. Interactive widgets need a browser.

## Development

```sh
cargo test --release && cargo build --release
nvim --headless -u NONE -c "luafile tests/e2e.lua"        # needs: pip install ipykernel
nvim --headless -u NONE -c "luafile tests/kernel_ops.lua" # needs: pip install matplotlib
nvim --headless -u NONE -c "luafile tests/features.lua"
nvim --headless -u NONE -c "luafile tests/auto_env.lua"   # needs: uv and network
```

To publish prebuilt engines, push a tag that matches the version in `Cargo.toml`
(`git tag v0.1.0 && git push --tags`). The release workflow then builds Linux, macOS and
Windows binaries, and the plugin downloads them on install.

For AI-assisted development, follow [AGENTS.md](AGENTS.md): small agents do the research and reading,
and the large model plans and implements. Work carries over between sessions through
[`docs/STATUS.md`](docs/STATUS.md), [`docs/ROADMAP.md`](docs/ROADMAP.md),
[`docs/SESSION_LOG.md`](docs/SESSION_LOG.md), [`docs/DECISIONS.md`](docs/DECISIONS.md) and
[`docs/PROTOCOL.md`](docs/PROTOCOL.md); in Claude Code, `/resume` and `/handoff` read and
update them.

## License

MIT
