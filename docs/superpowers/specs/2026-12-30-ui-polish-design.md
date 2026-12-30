# UI polish pass

Approved in conversation on 2026-12-30.

## Intent

Melody's look is sound: one palette, shared radii, a real dark theme. What
makes it feel unfinished is small inconsistency between screens, and phone
screens that spend about a third of their height before the first song. This
pass fixes those on desktop and mobile without changing the look.

**Non-goals:** new features, new colors or accents, playback behavior.
**Anti-goal:** losing an action. Everything that moves stays reachable at every
window size.

## Approaches

- **One polish pass over both layouts (chosen).** Keeps the identity and fixes
  the inconsistencies everywhere at once.
- **New visual direction.** More noticeable, but replaces a look nobody
  objected to.
- **Rethink one or two screens.** Deeper there, but leaves the inconsistencies
  between screens, which are the problem.

## Design

**Navigation.** On mobile, back (or the lyrics chevron) is always top left. On
desktop, Downloads, Statistics, and Settings are sidebar pages and lose their
close button; Esc still closes them. Queue and Lyrics keep theirs, since they
open over or beside the page.

**Mobile tabs.** The page title (the greeting, on Home) takes the place of
"Melody" in the top bar, beside Downloads, Statistics, and Settings. It shrinks
rather than cutting off. In an open playlist the bar shows back and "Playlists".
Page menus move next to the controls they belong with. Play, Shuffle, and New
playlist (now "New") become compact and share a row with the page's count.

**Desktop song lists.** Column headings line up with their columns, on every
platform's control sizes. Library and playlist lists at least 900 wide show an
Album column, blank for a track without one.

**Player.** Stop moves to the end of the playing track's menu, enabled only
while something is loaded. That menu is now shown at every window width. The
volume slider uses the seek bar's accent.

**Playlist page (desktop).** The color wash reaches the page's edges and fades
out at the bottom of the header.

**Small text.** Captions and hints use the theme's `bodySmall`. All-caps labels,
monospace paths, the seek bar's clock, and the startup screens keep their own
styles.

## Constraints

- `ui/desktop/` and `ui/mobile/` never import each other.
- Text scaling, 320-wide phones, landscape, and narrow desktop windows still fit.
- The lists stay lazy and equally tall (`prototypeItem`).
