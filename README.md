# 🪐 lazy-uranus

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
    │ Out[1]: {'total': 42, 'items': [1, 2, 3]}
 10
 11  In [2]: ✗ 23ms ────────────────────────────────────────────────────────
 12 undefined_name + 1
    │ ---------------------------------------------------------------------------
    │ NameError                                 Traceback (most recent call last)
    │ Cell In[2], line 1
    │ ----> 1 undefined_name + 1
    │
    │ NameError: name 'undefined_name' is not defined
```

## Features

- **Open any notebook**: yours, a colleague's, one from GitHub. Outputs, metadata,
  attachments and unknown fields are preserved, and files are written exactly the way
  Jupyter writes them, so git diffs stay clean.
- **Run like Jupyter**: `Shift-Enter` runs a cell and moves on. You also get run all,
  run above or below, interrupt, restart, and restart & run all, with `In [n]` prompts, `*` while
  queued or running, ✓/✗ with timing, and skipped cells after an error.
- **Full output support**: streaming stdout/stderr, `\r` progress bars (tqdm), coloured
  tracebacks, `Out[n]` results, `display()` / `update_display`, `clear_output`,
  `input()` / `getpass()`, `?obj` help, rich HTML (opens in the browser), and
  **plots and images inline** (via snacks.nvim on kitty, ghostty or wezterm, and in your image viewer
  elsewhere).
- **Real editing**: the buffer uses your kernel's language (`python`, `julia`, `r`, …),
  so LSP, Treesitter, completion, snippets and formatting all work. Markdown cells read
  like prose.
- **Cell operations**: insert above or below, delete, split, merge, move, change type
  (code / markdown), `]j` / `[j` motions and `ij` / `aj` text objects.
- **Kernels just work**: the plugin finds your project's `.venv` / `venv` / `$VIRTUAL_ENV` /
  conda env automatically, plus every installed Jupyter kernel (Python, Julia, R, …).
- **New notebooks**: use `<leader>jN` or `:Uranus new`.
- **Cleans up after itself**: kernels stop when you close the notebook or quit Neovim,
  even if Neovim crashes.

## Requirements

- Neovim **0.10+** (LazyVim)
- A Jupyter kernel. For Python, `ipykernel` in your project or on your PATH:
  `uv add --dev ipykernel` or `pip install ipykernel`, or simply run `:Uranus install-kernel`.
- Optional: [snacks.nvim](https://github.com/folke/snacks.nvim) (already in LazyVim) and
  a terminal with the kitty graphics protocol, for inline plots.

## Install (LazyVim / lazy.nvim)

Create `~/.config/nvim/lua/plugins/uranus.lua`:

```lua
return {
  { "sebmey10/lazy-uranus" },
}
```

That's all. On install, lazy.nvim downloads the prebuilt engine for your platform, or
builds it with `cargo` if no binary is available. The plugin also adds the kernel status to
lualine and a `<leader>j` group to which-key.

Then open a notebook: `nvim analysis.ipynb`.

> Run `:checkhealth uranus` if anything looks off.

## Keymaps

These are buffer-local in notebooks, under `<leader>j` by default, and mirror Jupyter's command mode.

| Key | Action |
|-----|--------|
| `Shift-Enter` | Run cell and go to the next one (creates one at the end) |
| `Ctrl-Enter` | Run cell |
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
| `<leader>jc` / `jC` | Clear cell output / all outputs |
| `<leader>jh` | Inspect object under cursor (docs, like Shift-Tab) |
| `<leader>jE` | Export as script (`.py`, `.jl`, …) |
| `<leader>jN` | New notebook (works anywhere) |
| `]j` / `[j` | Next / previous cell |
| `ij` / `aj` | Inner cell / a cell (text objects: `vij`, `yaj`, `daj`, …) |

> `Shift-Enter` and `Ctrl-Enter` need a terminal that can tell them apart from `Enter`
> (kitty, ghostty, wezterm, foot, iTerm2 with CSI u). `<leader>jn` always works.

## Commands

`:Uranus <sub>` supports tab completion: `new [path]`, `run`, `run-all`, `run-above`,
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
  "sebmey10/lazy-uranus",
  opts = {
    keys = true,               -- default keymaps in notebook buffers
    prefix = "<leader>j",
    max_output_lines = 40,     -- longer outputs are folded (<leader>jo shows all)
    images = true,             -- inline images with snacks.nvim when supported
    image_max_height = 20,
    image_max_width = 80,
    output_border = "│ ",
    format_on_save = false,    -- run LazyVim autoformat on notebook save
    conceal_markdown = true,   -- hide the "# " of markdown cells
    auto_install = true,       -- fetch/build the engine if missing
    shutdown_on_close = true,  -- stop the kernel when the buffer is deleted
    binary = nil,              -- custom path to the `uranus` engine
  },
}
```

Every highlight group is `default`-linked, so you can restyle with `UranusOutput`, `UranusError`,
`UranusStderr`, `UranusPromptIn`, `UranusPromptRunning`, `UranusPromptDone`,
`UranusPromptError`, `UranusRule`, `UranusBorder`, `UranusMarkdown`, `UranusMdHeading`.

Statusline component: `require("uranus").status()`.

## Architecture

```
Neovim (Lua)                          uranus (Rust, tokio)                 kernels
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
- `lua/uranus/`: buffer handling, rendering, actions, install, and health.

## Troubleshooting

- **"No Jupyter kernel found"**: install `ipykernel` in your project venv or run
  `:Uranus install-kernel`. Then check `:checkhealth uranus` or run `uranus --kernels`.
- **Wrong Python / packages missing**: use `<leader>jk` to pick the kernel. A `.venv`
  next to (or above) the notebook is preferred automatically.
- **Plots don't show inline**: your terminal needs the kitty graphics protocol (kitty,
  ghostty, wezterm). Otherwise use `<leader>jo` to open the plot in your viewer.
- **Engine missing / outdated**: run `:Lazy build lazy-uranus` (or `:Uranus build`).
- **ipywidgets** render as their text fallback. Interactive widgets need a browser.

## Development

```sh
cargo test --release && cargo build --release
nvim --headless -u NONE -c "luafile tests/e2e.lua"        # needs: pip install ipykernel
nvim --headless -u NONE -c "luafile tests/kernel_ops.lua" # needs: pip install matplotlib
```

To publish prebuilt engines, push a tag that matches the version in `Cargo.toml`
(`git tag v0.1.0 && git push --tags`). The release workflow then builds Linux, macOS and
Windows binaries, and the plugin downloads them on install.

For AI-assisted development, follow [AGENTS.md](AGENTS.md): small agents do the research and reading,
and the large model plans and implements.

## License

MIT
