# Theme editor

The Theme editor is a bundled MC plugin (see [Plugins](plugins.md)) for making
your own themes. It ships with every MC and is on, because editing themes used
to be part of HAL-C2 itself; turn it off in **Settings → Plugins** if you never
make themes. It runs no code on the MC and asks for nothing there: themes live
on each device, as they always have.

Picking a theme is not the plugin's. With it off or not installed, your own
themes are still listed in **Settings → Appearance** and drawn as before, next
to the themes that ship with HAL-C2 and [the ones an environment
publishes](appearance.md#environment-themes). Only creating and changing them
goes.

The editor is drawn from the plugin's files, which the app fetches from the
MC. If they could not be fetched, the editor is not offered even though the
plugin runs: **Settings → Plugins** says which part did not load, and
**Restart** there fetches it again.

## Make a theme

In **Settings → Appearance**, choose **New theme**, or duplicate any theme to
start from it. Two colours are enough: set the background and the accent and
the rest of the palette is grown from them. **Show advanced colors** edits
every colour by family, and the filter finds one by name. **Pick from the
app** lets you click a part of the app to see which colour it uses and how
many places use it. Saving applies the theme.

The editor also opens from the command palette (**Toggle theme editor**) or
its shortcut (**Cmd+Option+Shift+T** on macOS, **Ctrl+Alt+Shift+T** elsewhere;
change it under **Settings → Keybindings**). Unsaved changes stay in the
editor when you press outside it or open a thread; Escape, Cancel and Save
are the ways out that let them go.

## Import, export and remove

**Import theme** takes HAL-C2 theme files or VS Code themes, as files or
pasted JSON. A theme that is already installed asks whether to update it or
keep both. Export writes a theme as a JSON file to share, or to
[publish from an environment](appearance.md#publish-a-theme). Removing a
theme asks first; a choice that named it goes back to the standard look.
