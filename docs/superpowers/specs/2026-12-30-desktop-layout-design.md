# Adjustable desktop layout

Approved in conversation on 2026-12-30.

## Intent

The lyrics were stuck in a 420-pixel strip beside the page, or over the page at
the same text size with half the space empty. Let the listener give the lyrics,
queue, and sidebar the room they want, and remember it.

**Non-goals:** moving panels freely, hiding individual buttons, the phone
layout.

## Design

- **Resize.** Dragging the gap beside the lyrics or queue panel changes their
  shared width; a double click resets it. The page keeps at least 560 and the
  panel 340. The width is saved when the drag ends.
- **Expand.** Each panel has its own placement: automatic (beside the page from
  1400 wide, as before), side, or expanded. A window without room for both
  shows the panel over the page and hides the button.
- **Full window.** F11 or a button leaves only the lyrics and player bar. Esc
  goes back a step. It is never saved, so Melody never opens with everything
  hidden.
- **Lyrics text.** Seven sizes from 70% to 200%. A panel at least 600 wide
  starts larger and centers its lines.
- **Sidebar.** Collapses to icons in windows wide enough for its labels.
- **Reset layout** in Settings, under Appearance, restores all of it.
