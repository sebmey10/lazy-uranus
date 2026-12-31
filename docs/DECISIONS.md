# Decisions

Short records of choices that are not obvious from the code. Add new ones at the end:
date, decision, why, what it rules out.

1. **2026-12 — Rust engine as a separate process, JSON lines over stdio.** Kernels,
   ZeroMQ, HMAC, output rendering and nbformat all live in Rust so Neovim never blocks.
   stdio JSON is trivial to debug (`echo '{"id":1,"method":"hello"}' | bin/uraynus`).
2. **Pure-Rust `zeromq` crate, no libzmq.** Single static binary, prebuilt per platform,
   nothing to install besides the kernel itself.
3. **Percent format (`# %%`) in the buffer.** Notebooks become an ordinary Python buffer,
   so LSP (basedpyright/pyright, ruff), treesitter, formatters, motions and LazyVim's
   whole Python setup work unchanged. Markdown cells are commented lines.
4. **Cell ids ride on extmarks** (`invalidate` on 0.10+), so moving or editing cells keeps
   their ids and outputs; saves are lossless (unknown metadata kept, Jupyter key order
   and 1-space indent).
5. **Outputs are virtual lines**, never buffer text: undo, LSP and formatting never see
   them. Images use snacks.nvim (kitty protocol) when available, else colored
   half-blocks rendered by the engine. (Pictures: superseded by 38 and 54.)
6. **`buftype` stays normal** (no `acwrite`): Neovim 0.11's `vim.lsp.enable` only
   attaches to `buftype == ""` buffers. BufReadPre/BufReadPost/BufWritePost are fired by
   hand because BufReadCmd/BufWriteCmd suppress them, and LazyVim hangs LSP loading on
   them.
7. **IPython syntax diagnostics are filtered** (`lua/uraynus/lsp.lua`) rather than
   rewriting the buffer for the LSP: simpler, and real errors are never hidden.
8. **Cells finish on reply + idle** (see PROTOCOL.md): earlier versions lost the last
   outputs of fast cells.
9. **Kernels run in their own process group**, killed as a group on exit, with
   `JPY_PARENT_PID` set: no orphan kernels when Neovim is killed.
10. **Interactive charts (plotly, vega) are written as standalone HTML** and opened in the
    browser with `<leader>jo`; a terminal cannot run their JavaScript.
11. **Google Colab is the style guide** (2026-12, asked by the maintainer): code cells
    are shaded boxes (`line_hl_group` on the prompt row through the last code line, plus
    a padding virtual line), outputs sit below the box, markdown has no frame, the cell
    under the cursor is brighter. Box colours are blended from `Normal` so every
    colorscheme gets them. `boxed_cells = false` keeps the classic Jupyter rules.
    The look is that of 22, 49 and 50 now; `boxed_cells` is gone.
12. **Insert buttons live only under the selected cell**, not between every pair of
    cells: a terminal has no hover, and a bar after every cell would double the
    clutter. Clicks on virtual lines are resolved by comparing `getmousepos()` screen
    rows with `screenpos()` of the owning line (Neovim reports the next real line).
    Superseded by 49.
13. **Outlined boxes with a button column** (2026-12, from the maintainer's sketch): top
    edge is an overlay on the `# %%` row, the `│ ▶ │` column is inline virtual text at
    col 0 of every code row (`right_gravity = false`, so typing stays to its right), the
    right edge is `virt_text_win_col`, the bottom edge is the first virtual line under
    the cell. Inline virtual text needs Neovim 0.10; 0.9 falls back to shaded panels.
    Clicks in the column (5 cells) on any box row, real or virtual, run the cell.
    Superseded by 49 and 50: the left side is in 'statuscolumn' now.
14. **Zero-setup Python kernels** (2026-12, asked by the maintainer: "no setup, it should
    know better than I do"). The engine prepares an environment before the first kernel
    start: ipykernel into a bare project venv, `uv sync` for a uv project without a venv,
    else its own env in the data dir (ipykernel, numpy, pandas, matplotlib). ipykernel
    goes *into* the project venv (not an overlay env) so `import mypkg` and `%pip` behave
    as in Jupyter; `uv sync` may remove it later, and it is then reinstalled in a second.
    Only `uv.lock` projects are synced (syncing a pip project would write a new lock
    file). Conda envs are used but never installed into. A kernel picked by hand is never
    touched. `auto_kernel = false` turns all of it off.
15. **GPU awareness is detection plus three env vars**, not a framework wrapper:
    `nvidia-smi` (5 s timeout) or Apple silicon for the status line;
    `TF_FORCE_GPU_ALLOW_GROWTH`, `XLA_PYTHON_CLIENT_PREALLOCATE=false` and
    `UV_TORCH_BACKEND=auto` for kernels unless the user set them. Nothing is injected
    into the user's namespace.
16. **A kernel's whole process group is killed on close, restart and death**, not just
    the kernel process: DataLoader workers or servers started from a cell would
    otherwise keep RAM and GPU memory after the notebook is gone.
17. **Kernel discovery is cached per notebook directory**, so two notebooks in two
    projects get their own environments.
18. **The box grows to hold the line being typed** (2026-12, from real use: new cells
    "couldn't be typed into"). `layout()` extends a cell's `anchor` to an empty cell's
    blank line and to a trailing blank line under the cursor; the engine still strips
    trailing blanks on sync, so nothing changes in the saved notebook. Superseded by 49.
19. **The plugin draws the cursor line in notebook windows** (`cursorlineopt=number`,
    an `hl_eol` extmark on the cursor row). The native CursorLine paints the whole
    screen line, inline virtual text included, so it ran through the ▶ column.
    No longer needed since the column isn't text (49).
20. **Markdown HTML and tables are drawn as replacement lines**: the line's text is
    concealed and an inline virtual text with the rendered chunks takes its place
    (multi-group chunks, 0.10+). The cursor's line is left raw, so editing shows the
    source as before. Headings can't be bigger in a terminal; they get weight instead
    (bold, tinted band for H1–H3, rule under H1/H2). Superseded by 59 and 60, except for
    headings: weight and colour, and a rule under H1.
21. **Heavy box borders by default** (asked for thicker lines); `border = "rounded"`
    keeps the earlier thin look.
    Superseded by 22: thick borders now mark the selected cell.
22. **Controls are quieter than results** (2026-12, maintainer approved after a comparison
    with Colab; design in `docs/superpowers/specs/2026-12-13-quieter-look-design.md`).
    Thick border and ▶ only on the selected cell, the whole column stays clickable.
    Outputs stay **outside** the box: the maintainer's call, unlike Colab.
23. **No `Out[n]:` label.** Put in front of the first line it pushed DataFrame headers off
    their columns, and the box above already shows the count.
24. **Charts are recoloured at display time, never through rcParams**: a dark image would
    be saved into the notebook. Only images that are mostly white are touched, so photos
    and heat maps keep their colours.
25. **"Edited since run" compares source text**, kept in Lua when a cell runs. Outputs
    loaded from disk are assumed to match the saved code, and format-on-save doesn't
    count as an edit.
26. **Tracebacks are shortened only when understood** (IPython frames with a notebook
    line); anything else is shown as it came. `<leader>jo` always has the full text.
27. **Renamed to lazy-uraynus** (2026-12-14, maintainer's request). Repo, Lua module
    (`require("uraynus")`), command (`:Uraynus`), engine binary (`uraynus`), highlight
    groups (`Uraynus*`) and help file all follow. The managed Python env moves to
    `<data dir>/lazy-uraynus`, so it is rebuilt once on first use.
28. **A save changes only what was edited** (2026-12-31). The engine keeps each cell as it
    stood in the file and the file's own JSON layout (indent, key order, escapes, line
    endings), so opening and saving gives the same bytes, also for Colab and hand-made
    files. No ids are added below nbformat 4.5. serde_json's `preserve_order` and
    `arbitrary_precision` make that possible.
29. **Backslash as the marker escape**: `# %%` inside a cell shows as `# \%%`. It stays a
    comment for Python and LSP, needs no state, and nests. A marker needs a blank, `[` or
    the end of the line after `%%`, so commenting out `%%time` doesn't split a cell.
30. **Removed cells are kept for the session** (up to 64 MB) and come back by id or by
    identical text. A pasted *copy* has no outputs: it hasn't run.
31. **Writes are a renamed temporary file, except where that would do harm** (hard links,
    another owner, read-only folder): then in place, put back on failure. Missing folders
    are created, as LazyVim does for every other file.
32. **Recovery copies instead of swap files**: a swap file holds the text but no outputs,
    and a signal closes Neovim before the plugin can hand over the last text, so it is
    sent while typing. The lock is an OS file lock: it can't outlive a crash.
33. **DataFrames are drawn from their HTML, not their text** (2026-12): the text form is
    wrapped at 80 columns with `\` line ends, the HTML has the real cells. Tables have one
    thin rule, numbers right, text left; what doesn't fit is left out of the middle, columns
    after long text has been shortened. Objects whose HTML is only decoration (scikit-learn,
    rich) keep their text form.
34. **Stream text is stored as the terminal would show it** (`render/screen.rs`). When the
    cursor isn't at the end, the codes that put it back stay as a suffix, so the next chunk
    needs only the last lines. Replaces the `\r`-only collapse, which mixed up coloured and
    nested bars.
35. **Only the first and last ~140 lines of a long stream are looked at** on every render;
    display outputs are rendered once and remembered. A cell that prints 20 MB costs about
    5 ms per update.
36. **Charts are recoloured by un-mixing white paper into transparency**, for real pictures
    and for blocks alike (extends 24). Rectangles full of ink are pictures (imshow, heat
    maps, digits) and keep their colours: inverting data would be a lie.
37. **Stopping a cell is not an error**: `KeyboardInterrupt` becomes one quiet line. Warnings
    lead with their message instead of a path; other stderr text is quiet, since most of it
    is progress bars and logging.
38. **Sextants (2×3) are the default blocks**: foot, Ghostty, kitty, WezTerm and Alacritty
    (≥ 0.13.2) draw them without a font. Octants (2×4) look better but need foot ≥ 1.20 or
    Ghostty. SVG is drawn by `resvg` (3 MB more in the binary) so that it shows everywhere.
39. **Whatever writes the buffer, the file stays a notebook** (2026-12-31). Ranges and `>>`
    are refused; `:noautocmd write` goes past every plugin, so the text it leaves in the file
    is recognised and replaced; a file that only has the text (`# %%` first) opens as a
    notebook. `:saveas a.py` makes the buffer that script. `x://…/a.ipynb` is not ours.
40. **Every output that arrives makes the buffer modified**, not only a finished cell: it is
    what `:q` and a reload from disk go by. Since 47 already the start of a run does.
41. **An interrupt is followed by a harmless question to the kernel**: ipykernel sees a
    signal during `await` only when its event loop wakes up.
42. **'formatoptions' loses `r` and `o` while the cursor is on a code cell's `# %%` line**:
    that line is a comment, and code typed after it would be commented out.
43. **What a selection says is shown in a small window, not in the cell** (2026-12-31). VS Code
    has an extra pane for it, molten replaces the output. Here the cell's output and number are
    those of the whole cell, always. The engine runs it as a cell of its own (`selection`) with
    `store_history: false`, so the counts of real cells have no holes.
44. **Editing commands work on "the cells meant"** (`edit.targets`): a selection, a closed fold,
    or a count. They are plain changes of lines run through `operatorfunc`, which gives `.`,
    one undo step and registers for nothing.
45. **Sections are ordinary folds** from a `foldexpr` that adds headings and cells on top of
    Treesitter's levels, so every fold key and `:mksession` work. Collapsing is not written to
    the file: looking at a notebook must not change it.
46. **`<Esc>` at an `input()` prompt interrupts the cell.** An empty answer would keep
    `while not input(…)` asking for ever. The prompt waits until the user is in the notebook in
    normal mode, else it would swallow what is typed for another window.
47. **A notebook has unsaved changes from the moment a cell runs**, not when it ends: its old
    output is gone by then, and `:q` must not end a training run without a word.
48. **No smooth scrolling in notebooks** (`vim.b.snacks_scroll = false`). LazyVim's animation
    moves the cursor through the lines on the way for up to 0.3 s, and a key pressed meanwhile is
    about the cell it happens to be in: `<S-CR>` twice ran the wrong one.
49. **A box is made of the cell's own lines** (2026-12-31). The top edge is drawn on the
    `# %%` line, the bottom edge on the blank line in front of the next cell, and one virtual
    line keeps the boxes apart. So the cursor is always in or on a box, moving it never moves
    anything on the screen, and it costs no more rows than before. Typing on that blank line
    makes it part of the box. "+ Code  + Text" sit on the bottom edge, under "Run above / Run
    below / Delete": a bar that comes and goes between cells is what made the text jump.
    Supersedes 12 and 18.
50. **No line between the left column and the code** (changes 13): an empty compartment on
    every cell was the loudest thing on the screen. The column is still there, as wide, and
    still runs the cell where one clicks.
51. **Colours are picked by contrast**, not by a fixed mix: small text at least 4.5:1, lines
    and headings 3:1, thin borders about 2:1, in every colorscheme. Yellow is "running" (label,
    ■, Stop, busy), red only "failed". Edited, skipped, stopped and queued are words in grey.
52. **An error is told once**: the box says that and how long, an arrow where, the output
    what. With the output folded, the message moves next to the arrow.
53. **A running cell keeps the rows of its last output** until it is done, so running it again
    doesn't make everything below jump up and down.
54. **Pictures are characters to Neovim** (2026-12-31), drawn without snacks.nvim: its image
    module placed them itself, late, and with a size of its own. With the kitty protocol a
    picture is the protocol's Unicode placeholders; with sixel it is blanks, each row in a
    colour (`sp`, which blanks don't show) that says what belongs there, and `sixel.lua`
    paints what the screen says after each redraw. Scrolling, folds, splits, floats and undo
    need no code. Pictures are sent when they come on screen, at the size they are shown, and
    dropped again after 150 MB.
55. **Sixels are sent with `nvim_ui_send` at the end of a redraw**, inside Neovim's own
    synchronized update, so there is no flicker (hence Neovim 0.12+). All paint is wiped off
    before text moves: foot moves sixels *outside* of a scroll region too. Default only in
    foot, where it was tried at length; xterm keeps 16 pictures and is out.
56. **The terminal is asked for its name** (XTVERSION), not guessed from the environment: that
    is inherited by terminals started from another one, and missing over ssh.
57. **A cleared output stays for up to 0.4 s**, in case the next one follows: `clear_output()`
    loops and running a cell again don't make the text below jump. A new plot replaces the
    old one only when the terminal has it.
58. **A picture is as many pixels as in the notebook**, twice and more on screens with tiny
    pixels. The engine scales it: terminals scale down badly.
59. **Text cells keep the buffer's text on screen** where they can (signs hidden, colours),
    so search, spell checking and selecting work; only tables, maths on its own, `<br>` and
    fences are virtual text. Extends 20. The marks are stored, not drawn on the fly: 'wrap'
    knows about hidden text since Neovim 0.13, but not when it's hidden while drawing.
60. **Tables in text cells look like those of outputs** (33): one thin rule, no box. A row is a
    line, so nothing jumps when the cursor enters it.
61. **The comment sign of text cells is never shown and the cursor can't enter it.** Lists go
    on after Enter and pasted lines get the sign by looking at what changed, not with
    mappings: those belong to completion and pairs plugins.
62. **On Windows a kernel is interrupted by a real Ctrl-C** (2026-12-31), not by Jupyter's
    event: that one is only noticed when Python code runs again, so `time.sleep` and
    `!command` went on. Every kernel has an invisible console of its own; the engine starts
    itself (`uraynus --ctrl-c <pid>`) to press the keys there, because a process can be in
    one console only. The event is still there for programs without a console.
63. **`.cargo/config.toml` links the C runtime into the Windows engine**: otherwise it only
    starts where the Visual C++ Redistributable is installed.
64. **On Windows a file that another program has open is written in place** after a quarter of
    a second (extends 31): it can't be replaced, and most programs only read it.
65. **Neovim has two names for a file behind a link** (`/var` is one on every Mac): commands
    give the real path, buffers keep what was typed. Compare files with `full_path`
    (notebook.lua), and talk to the engine with the name it was opened by.
66. **A notebook is somebody else's file** (2026-12-31). What it says is shown, never run: names
    are escaped where Neovim would read `%{…}`, addresses of links lose their control characters
    (Neovim passes them to the terminal as they are), nesting and sizes have limits, because an
    output that takes the engine down takes every kernel along. `tests/hostile.lua` has the
    examples. Pictures of text cells are loaded from the web when they come on screen, as in
    Jupyter (`remote_images`), but never from a Windows share, which would be told the user's
    name and password hash. Interactive charts run their JavaScript in the browser, only when
    asked for.
67. **The filetype of a notebook has priority over everybody else's**: snacks.nvim calls a file
    above 1.5 MB a "bigfile" and switches off completion, folds and more. The plots in it are
    what is big, not the text.
68. **`require("uranus")` still works**, with a message that it has another name. The command
    `:Uranus` and the option `boxed_cells` are gone; options nobody knows are named at setup.
69. **Typing can't take away what isn't shown** (2026-12-31): `<BS>` behind the hidden comment
    sign joins with the line above, an emptied line gets the sign back, and `<BS>` at the start
    of a cell doesn't eat its `# %%` line. Whatever changes lines under the one who types ends
    with `<C-g>u`: Vim's undo history breaks otherwise (E438).
70. **In a closed fold the cursor waits in the first line** and goes back when it opens. Neovim
    draws it too high when virtual lines come before the fold.
71. **Pictures are sent no faster than the terminal takes them** (2026-12-31). A screen of plots is
    100 KB, and over ssh what is typed waits behind all of it: 8 to 20 s at 1 Mbit/s. After a
    picture the terminal is asked for its attributes (`CSI c`, which every terminal answers);
    until the answer comes nothing more is sent, and then only what is wanted by that time.
    When answers take long, foot's pictures come back once the screen has been still for 150 ms.
72. **A cleared screen is recognised by looking**: at the start of a redraw Neovim's own grid is
    blank then. The guess before ("many lines were drawn") painted every plot again for each
    letter typed next to it.
73. **In tmux the terminal can change at any time** (detach, attach). Nobody tells, so every two
    seconds it is checked that the tmux client is still the same process; that starts nothing.
74. **What a change costs depends on the cell, not on the notebook**: language servers' text,
    folds and the look of text cells are kept per cell and line. Folds are only worked out as a
    whole when cells or headings come or go. In a large notebook a letter costs about 1 ms of
    ours; Treesitter and language servers take as long as in any large Python file.
75. **While a cell runs the notebook stays modified, also after `:w`** (2026-12-31, extends 47).
    So `:wq`, `:wqa`, `ZZ` and LazyVim's "save and quit" save, and then stay and say why,
    instead of ending a training run without a word. `:q!` ends it.
76. **`breakpoint()` stops.** ipykernel loads debugpy, whose hook does nothing without a
    debugger attached. A silent question after the start puts Python's own hook back; pdb then
    asks with `input()`, and what it says is shown while one types.
77. **A write that went past us is put right at once** (2026-12-31, extends 39). `autocmd
    InsertLeave * write` without `++nested` runs no other autocommand, so Neovim itself puts the
    buffer's text in the .ipynb, and the outputs are gone from it. Nothing can stop that write;
    on the events autosaves use we look whether the file holds the buffer's text, and save again.
