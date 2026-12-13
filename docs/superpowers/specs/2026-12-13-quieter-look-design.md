# Quieter look, louder results

Approved by the maintainer on 2026-12-13, after comparing the plugin with Google Colab.

**Why:** controls were drawn louder than results. Everything below follows from that.

## Goals
1. Fixes: DataFrame headers line up; errors lead with the message and the user's own
   lines; Pyright uses the kernel's Python; plots are readable without kitty graphics.
2. Look: outputs stay **outside** the box (maintainer's call). Heavy border on the selected
   cell only, thin on the rest. ▶ on the selected cell only, the whole column stays
   clickable. One accent colour for selection, red only for failure. Short toolbar.
3. Functions: "edited since run", collapsible outputs, outline of the markdown headings.

## Later
Sixel images for foot (prototype first: Neovim doesn't track them when scrolling),
collapsible sections, variables panel, table viewer.

## Non-goals
AI features, sharing, forms, ipywidgets. Never change what is saved in the notebook:
plot recolouring is display only.

## Approaches considered
- Output inside the box, as Colab does: rejected by the maintainer.
- Dark plots through matplotlib's rcParams: rejected, dark images would be saved into the
  notebook and look wrong on GitHub or Colab. The engine recolours the preview instead.
- `border = "auto"` (chosen) next to `"heavy"` and `"rounded"`, which keep working.
