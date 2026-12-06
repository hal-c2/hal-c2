# Shared QML

The neutral home of the QML every client shares, so no client reads another
client's tree. This directory is a QML import root: point an engine's import
path at it and the module URIs are the directories under it.

- `HalC2/Bricks/` — the bricks (`import HalC2.Bricks`): the pure-QML chrome
  the desktop and phone shells compose, with a hand-written `qmldir` so the
  same directory works compiled in and as a disk import path.
- `HalC2/Mobile/` — the phone's root (`import HalC2.Mobile`, `MobileShell.qml`),
  which mobile-ljos compiles over the desktop's `HalC2.Shell`.
- `themes.json` — the built-in theme palettes the shells resolve a theme
  from. Regenerated from `packages/shared` by
  `node packages/qml/scripts/gen-themes.mjs`; the icon paths in
  `HalC2/Bricks/js/lucide.js` by `packages/qml/scripts/gen-icons.mjs`.

Readers: desktop-ljos and mobile-ljos compile this tree into their packs. A user's `shell.qml` imports the same
`HalC2.Bricks` URI wherever the tree lives in a checkout.
