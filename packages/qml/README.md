# Shared QML

The neutral home of the QML every client shares, so no client reads another
client's tree. This directory is a QML import root: point an engine's import
path at it and the module URIs are the directories under it.

- `HalC2/Bricks/` — the bricks (`import HalC2.Bricks`): the pure-QML chrome
  the desktop and phone shells compose, with a hand-written `qmldir` so the
  same directory works compiled in and as a disk import path.
- `HalC2/Mobile/` — the phone's root (`import HalC2.Mobile`, `MobileShell.qml`),
  which mobile compiles over the desktop's `HalC2.Shell`.
- `Ljos/Components/` — vendored `import Ljos.Components` UI primitives from
  `hal-c2/ljos-components@606facb1` with `avatar.ts` fixed for the type checker
  ([ljos-components#23](https://github.com/hal-c2/ljos-components/issues/23)) (`Card`, `Stat`, `Badge`, `Tabs`, `Table`,
  `Look`, etc.), compiled into the desktop and mobile packs and synced with
  `HalC2.Shell.Theme` through `Ljos.Design.Colors`.
- `themes.json` — the built-in theme palettes the shells resolve a theme
  from. Regenerated from `packages/shared` by
  `node packages/qml/scripts/gen-themes.mjs`; the icon paths in
  `HalC2/Bricks/js/lucide.js` by `packages/qml/scripts/gen-icons.mjs`.

Readers: apps/desktop and apps/mobile compile this tree into their packs. A user's `shell.qml` imports the same
`HalC2.Bricks` URI wherever the tree lives in a checkout.

## Tests

`mise run qml:test` runs every `tst_*.qml` of the bricks (`HalC2/Bricks/test`) and of the plugins
(`plugins/*/test`) with Ljós's runner, at the rev the desktop pins; CI runs the same task (the
"QML tests" job in `desktop.yml`). `mise run qml:test -- --filter Case::function` runs one case.
Set `LJOS` to use another `ljos` binary.

`mise run qml:kde-feedback` runs `native/kde-snap-shot`'s `tst_feedback.qml` under Qt 6's `qmltestrunner` with a stub of KWin's QML module; the Ljós runner cannot load it (its windows never swap a frame). It runs in the same CI job.
