# Theme editor

Making your own themes: create, edit, duplicate, import, export and remove
them in Settings → Appearance, pick a colour straight off the app, and toggle
the editor from the command palette or its shortcut. How to use it is in
[docs/user/theme-editor.md](../../docs/user/theme-editor.md); what it does,
scenario by scenario, is in
[features/navigation/theme-editor.feature](../../features/navigation/theme-editor.feature)
and [features/plugins/theme-editor.feature](../../features/plugins/theme-editor.feature).

It ships with every MC as a bundled plugin and is on by default, because the
editor was part of HAL-C2 for everyone. It is an ordinary plugin package all
the same: copy the folder into an MC's `plugins` folder and it takes the
bundled one's place.

## The package

- `plugin.json`: no permissions and no settings (it does nothing on the MC),
  `defaultEnabled`, and one contribution: the overlay part below.
- No `mc/`: the plugin has no MC part. Themes are each device's own, so there
  is also nothing to migrate on upgrade: a user's themes stay in their
  device's preferences, still listed and drawn with this plugin off.
- `ui/ThemeEditorOverlay.qml`: the editor, its colour picker, the import
  dialog and the export file dialog, in the shell's `window.overlays` slot
  (a slot whose parts fill the window). It talks to the device's own theme
  library (`Themes`), which stays in core with theme picking: without this
  plugin, Appearance offers picking only, and the palette and the shortcut
  have no editor to toggle.

## What it keeps

Nothing of its own. The themes it saves are the device's `customThemes`, the
draft is the theme controller's while the editor is open, and turning the
plugin off leaves every theme where it was.
