# lazy-uraynus

Jupyter notebooks in LazyVim. Open an `.ipynb`, run cells, see the output under them, save.

```lua
-- ~/.config/nvim/lua/plugins/uraynus.lua
return {
  { "sebmey10/lazy-uraynus" },
}
```

Restart Neovim and open a notebook: `nvim analysis.ipynb`. There is nothing to configure and
no kernel to pick.

![A notebook in LazyVim: code cells in boxes, output and a plot below them](docs/screenshot.png)

- The buffer is ordinary Python, so completion, diagnostics, go to definition, rename,
  formatting, snippets and motions work as in a `.py` file.
- Code cells sit in boxes; click the left column or press `Shift-Enter` to run one. Output,
  tables and plots appear below, text cells are shown rendered.
- The kernel is your project's environment. If it can't run notebooks yet, that is set up on
  the first run.
- Files are saved the way Jupyter saves them, so git diffs stay small. Plain `.py` files are
  left alone.

## What you need

- Neovim 0.11.2 or newer, as LazyVim does.
- For Python: [uv](https://docs.astral.sh/uv/) or Python 3. For other languages, their
  Jupyter kernel (IJulia, IRkernel, …).
- For plots as real pictures: kitty, Ghostty (also inside tmux) or foot (with Neovim 0.12+).
  Other terminals draw them with coloured block characters.
- Text cells wrap best with Neovim 0.13.

The plugin has an engine written in Rust. lazy.nvim downloads it for Linux, macOS and
Windows when you install or update, and checks its checksum. Where there is no download for
your version or machine it is built from source, which needs [Rust](https://rustup.rs) 1.89
or newer and takes a minute or two.

### Without LazyVim

The same line works in any lazy.nvim setup. With Neovim's own `vim.pack` (0.12+):

```lua
vim.pack.add({ "https://github.com/sebmey10/lazy-uraynus" })
```

The engine is then fetched when you open the first notebook. Add
nvim-treesitter for colours and a completion plugin of your choice; neither needs
settings for this plugin.

## Keys

In a notebook. `<leader>j` can be changed with `prefix`.

| Key | |
|---|---|
| `Shift-Enter` | Run the cell and go to the next |
| `Ctrl-Enter` | Run the cell |
| `Enter` on a cell's top edge | Run the cell |
| `<leader>jr` `jn` | Run / run and go to the next |
| `<leader>jR` `ju` `je` | Run all / all above / this one and all below |
| `<leader>jl` | Run just this line, or the selection; the result is shown next to it |
| `<leader>ji` `j0` | Interrupt / restart |
| `<leader>jX` `jU` | Restart and run all / down to this cell |
| `<leader>jk` | Choose another kernel |
| `]j` `[j` | Next / previous cell |
| `]J` `[J` | Next / previous cell that failed |
| `<leader>jg` | Go to the running cell; `12<leader>jg` to cell 12 |
| `<leader>jO` | Outline |
| `ij` `aj` | Text object: a cell's code / the whole cell (`vij`, `yaj`, `daj`) |
| `<leader>ja` `jb` `jB` | New cell above / below / text cell below |
| `<leader>jd` | Delete the cell (it goes to the register) |
| `<leader>jp` `jP` | Paste below / above, as a cell |
| `<leader>jD` | Duplicate the cell |
| `<leader>jK` `jJ` | Move up / down |
| `<leader>js` `jM` | Split at the cursor / merge with the next |
| `<leader>jy` `jm` `jt` | Make it code / text / switch |
| `<leader>jo` | Full output; opens pictures, interactive charts, and DataFrames as a table |
| `<leader>jv` | Variables: what the kernel knows |
| `<leader>jT` | The variable under the cursor as a table |
| `<leader>jY` `jI` | Copy the output / the picture in it |
| `<leader>jz` | Fold the output |
| `<leader>jc` `jC` | Clear the output / all outputs |
| `K` `<leader>jh` | Type, shape and value of a variable, and its documentation |
| `<leader>jE` | Export as a script |
| `<leader>jN` | New notebook (works anywhere) |

**Several cells at once**: select lines in them and press the key (`Vjjj<leader>jd`), or give a
count (`3<leader>jr`, `2<leader>jJ`). `.` repeats the last change of a cell, and `u` takes it
back in one step, outputs included.

**Folding** is Vim's own. `za` on a heading folds its section, in a cell the cell or a function
in it; `zM` leaves the headings, `zR` opens everything. A folded section is one line: `dd`
deletes it, `<leader>jr` runs it, `<leader>jJ` moves it.

**In the full output** (`<leader>jo`), text can be searched and yanked. `Enter` on a line of a
traceback goes to that line, in the notebook or in a file. It follows a cell that runs.

`Shift-Enter` and `Ctrl-Enter` need a terminal that can tell them from `Enter`: kitty,
Ghostty, WezTerm and foot can. Elsewhere use `<leader>jn` and `<leader>jr`.

The same actions are commands: `:Uraynus run-all`, `:Uraynus restart`, … (press Tab).

## The buffer

Cells are separated by `# %%` lines, the format VS Code and Jupytext use. Type such a line to
start a cell.

```python
# %% [markdown]
# # A heading
# Some *text*.

# %%
import numpy as np
np.arange(3)
```

**Diagnostics** know about notebooks. `%magic`, `!shell`, `name?`, `%%bash` cells, `await`
outside a function and an expression at the end of a cell are not errors, and
`%time x = f()` defines `x`. Pyright and basedpyright look for packages where the kernel does.

**Completion** adds what only the running kernel knows: the columns in `df["`, dictionary
keys, attributes set at run time, magics. It comes through LSP, so blink.cmp, nvim-cmp and
Neovim's own completion have it. While a cell runs it stays quiet.

**Formatting** follows LazyVim's autoformat (`<leader>uf` turns it off) and uses the
formatter you have for Python: ruff, black, isort, anything in conform.nvim. It works inside
each cell. Text cells, magics and cells with a syntax error are left as they are.

## Variables and tables

`<leader>jv` lists what your cells made: the shape, dtype and device of tensors, rows and columns
of DataFrames, parameters of networks, values, sizes, and the GPU memory in use. It follows along
while you run cells. `<CR>` opens a variable, `K` tells everything about it, `d` deletes it.

DataFrames (pandas and polars), arrays and tensors open as a table that fills the screen. Only
what is on screen is loaded, so a hundred million rows are fine. `s` sorts, `f` filters
(`> 5`, `age > 30 and ok`, or just a word), `y` copies a cell, `[` and `]` go through the slices
of a tensor, `g?` lists the rest. `:Uraynus table model.wte.weight` takes any expression.

Looking never changes anything: your data, `In` / `Out` and the notebook stay as they are.

## Kernels

For a Python notebook the first run takes, in this order:

1. `$VIRTUAL_ENV`, or a `.venv` / `venv` next to the notebook or above it, or the active conda
   environment. A venv without `ipykernel` gets it installed.
2. A uv project without a venv: `uv sync` creates it.
3. Any Jupyter kernel for Python on the machine.
4. An environment of the plugin's own, with numpy, pandas and matplotlib.

Pick another one with `<leader>jk`. With `auto_kernel = false` nothing is ever installed.

**A kernel on another machine**: `:Uraynus connect` asks for the address of a Jupyter server, as
its log prints it, and then for the kernel: a new one or one that runs. That kernel goes on when
you close the notebook; connect again and your variables are there. `:Uraynus disconnect` goes
back to a local one. The token is never written anywhere.

When a run of more than 10 seconds ends and you are looking at something else, a message tells
you, also from the desktop in kitty, Ghostty, foot, WezTerm and iTerm2 (`notify_after`).

An NVIDIA GPU or Apple silicon is shown next to the kernel. TensorFlow and JAX take GPU
memory as they need it, and `!uv pip install torch` picks the build for your GPU. Closing the
notebook stops the kernel and everything it started, which frees the memory.

## Options

These are the defaults. You only need the ones you change.

```lua
{
  "sebmey10/lazy-uraynus",
  opts = {
    keys = true,               -- the keys above
    prefix = "<leader>j",
    max_output_lines = 40,     -- longer output is cut, <leader>jo shows all (0: never cut)
    wrap_output = true,
    images = true,             -- real pictures where the terminal can; "sixel", "blocks", false
    image_blocks = true,       -- coloured blocks where it can't
    image_dots = nil,          -- how fine: "quadrant", "sextant", "octant"; nil: what fits
    image_max_height = 24,     -- in lines
    image_max_width = 100,     -- in columns
    recolor_plots = true,      -- plots on white paper take your theme's colours, on screen only
    remote_images = true,      -- load pictures of text cells from the web
    border = "auto",           -- thick on the selected cell; "heavy" or "rounded" for all
    insert_buttons = true,     -- "+ Code  + Text" on the selected cell's bottom edge
    cell_actions = true,       -- "Run above  Run below  Delete" on its top edge
    toolbar = true,            -- the bar at the top of the window
    statusline = true,         -- kernel in lualine when the toolbar is off
    mouse = true,
    conceal_markdown = true,   -- hide the `# ` in front of text
    wrap = true,               -- wrap long lines at a word; false: your own 'wrap'
    format_on_save = nil,      -- nil: like LazyVim; true: always; false: never
    folds = true,              -- za on headings and cells; false: your own 'foldmethod'
    notify_after = 10,         -- tell when a run this long (seconds) ends; false: never
    auto_install = true,       -- get the engine when it is missing
    auto_kernel = true,        -- set up a Python kernel when there is none
    shutdown_on_close = true,  -- stop the kernel with the buffer
    binary = nil,              -- path of your own engine
  },
}
```

Colours come from your theme. The highlight groups start with `Uraynus` (`:hi Uraynus<Tab>`).

## When something is wrong

`:checkhealth uraynus` checks the engine, the kernel, the terminal and other plugins, and says
what to do about each problem.

- **The engine could not be fetched.** The notebook's window says why and what to do. Then run
  `:Uraynus build`.
- **A package is missing.** Look at the kernel's name at the top right: is it your project's
  environment? Create one with `uv venv` next to the notebook, then `<leader>j0`.
- **No columns after `df["`.** Run the cell that makes `df` first.
- **Plots are blocky.** The terminal has no pictures the plugin can use: `:checkhealth uraynus`
  says what it found. In WezTerm and Windows Terminal 1.22+ try `images = "sixel"`.
  `<leader>jo` opens the plot in your image viewer.
- **Another notebook plugin is installed.** jupytext.nvim also opens `.ipynb` files. Keep one.

## Limits

- Interactive widgets (ipywidgets) are shown as text. plotly and altair charts open in the
  browser with `<leader>jo`.
- Kernels on this machine end with Neovim. Outputs are in the file, variables are gone; the
  number of such a cell is dimmed.
- Completion and hover ask the kernel, which answers only between cells.

## Development

```sh
cargo build --release && cargo test --release
nvim --headless -u NONE -c "luafile tests/e2e.lua" -c cq   # and the other files in tests/
```

The suites need `pip install ipykernel ipywidgets tqdm matplotlib pandas`; `tests/lsp.lua` also uses `ruff` and
`basedpyright`, `tests/auto_env.lua` needs uv and network.

To release, raise the version in `Cargo.toml` and push a tag with that number (`v0.2.0`). The
workflow builds the engines and publishes them with checksums. An engine always belongs to one
version, so any change in `src/` needs a new one; CI checks that.

[docs/PROTOCOL.md](docs/PROTOCOL.md) describes the messages between Neovim and the engine,
[docs/DECISIONS.md](docs/DECISIONS.md) why things are the way they are, and
[AGENTS.md](AGENTS.md) how to work on this with AI agents.

MIT licence.
