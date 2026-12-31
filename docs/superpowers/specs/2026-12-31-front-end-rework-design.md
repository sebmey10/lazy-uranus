# Front end rework: the box is not text

**Why:** the `┃ ▶ ┃` column was inline virtual text in the code line itself. On an empty
line Neovim puts the cursor in front of it, outside the box; indent guides, wrapped lines
and mouse columns all needed workarounds. Every keystroke also redrew the whole notebook.

## Principles
1. **The left column lives in `'statuscolumn'`** (window-local, only in notebook windows).
   The user's own status column (LazyVim / snacks) is kept in front of it. The cursor can't
   enter it, wrapped and virtual lines get it for free, columns in the text are real columns.
   Markdown cells get blank space of the same width, so prose and code line up.
2. **Visible things are drawn when they are visible.** A decoration provider draws edges,
   labels and markdown styling as ephemeral marks, per window, for lines on screen. So two
   windows of different width both look right, and typing costs the same in a 10-line and a
   10 000-line notebook.
3. **Outputs are the only persistent virtual lines**, one extmark per cell, replaced only
   when that cell's output, fold state, width or box state changed.
4. **The cell layout is parsed once per change** (cached by `changedtick`).
5. Neovim 0.11 or newer (what LazyVim itself needs). The 0.9/0.10 fallbacks go away.

## Modules (`lua/uraynus/`)
| file | holds |
|---|---|
| `notebook.lua` | buffer lifecycle: read, write, reload, detach; the per-buffer state; thin public API used by keys/commands |
| `cells.lua` | layout, ids on extmarks, `cell_at`, sync with the engine |
| `box.lua` | what is on a box: lines, the button, labels, buttons on the edges |
| `view.lua` | decoration provider, virtual lines, redraw scheduling |
| `column.lua` | the status column |
| `output.lua` | rendered output → virtual lines (wrap, fold), per-cell cache |
| `images.lua` | snacks.nvim image placements |
| `actions.lua` | run, insert, delete, split, merge, move, kinds, text objects |
| `kernel.lua` | engine events, kernel menu, restart/interrupt, status |
| `mouse.lua` | what a click hits |
| `markdown.lua`, `toolbar.lua`, `ui.lua`, `lsp.lua`, `rpc.lua`, `keys.lua`, … | as before |

`require("uraynus.notebook").bufs[buf]` stays the state table.

## Not changed
Percent format in the buffer, engine as a separate process, outputs outside the box, heavy
border and ▶ on the selected cell only.
