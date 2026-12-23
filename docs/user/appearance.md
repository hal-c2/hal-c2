# Appearance and themes

On desktop, open **Settings › Appearance** to choose a theme and follow the system
appearance or stay in light or dark mode. Each theme is shown as small pictures of the app, one
for each appearance it has. Select a theme's name to use it for both. To use different themes for
light and dark mode, select the light picture of one and the dark picture of another. Appearance
preferences are saved separately on each device.

On desktop, use **Change theme** in the command palette to select a theme without leaving chat.
Press **Cmd+Option+A** on macOS or **Ctrl+Alt+A** on Windows/Linux to open the theme picker directly.
**Change appearance** there chooses System, Light, or Dark independently of
the theme. **Cmd+Option+Shift+A** on macOS or **Ctrl+Alt+Shift+A** on Windows/Linux cycles through
those modes. Customize these shortcuts under **Settings › Keybindings**.

On mobile, open **Settings › Appearance**. Mobile has its own themes and text,
code, and terminal preferences. It does not follow environment themes or defaults.

On Android 12 or newer, choose the **Material You** theme in Appearance to use colors from
your wallpaper. Selecting another theme replaces those colors. Like other themes, Material You
can be selected separately for light and dark appearances.
Android uses **Material You Layout** by default unless you have turned it off in Appearance.
It changes shapes, spacing, and controls independently
of the selected theme.

## Layout

On desktop, **Settings › Appearance › Layout** shows the layouts HAL-C2 comes with, each with a
small picture of where things go. **Try** shows one at once and saves nothing: select **Keep** to
stay with it, or **Back to what I had**. **Change layout** in the command palette offers the same
choices.

A layout may have no settings button. **Cmd+Option+Shift+B** on macOS or **Ctrl+Alt+Shift+B** on
Windows/Linux goes back to the layout you had from anywhere, and quitting without keeping a layout
does too. If a layout does not load, HAL-C2 returns to the one you had and says why.

Layouts change where things are, not their colors: your theme stays as it is.

If you have written your own shell file, it is listed as **Your layout**. HAL-C2 never changes the
file, and you can go back to it at any time.

## Composer context

Git-backed projects show branch and worktree controls below the composer while you create a thread.
The controls retreat as the composer docks after you send the first message.

Turn on **Composer context** to keep those controls visible after the thread starts. This preference
applies to the desktop client.

## Motion

The main sidebar, right panel, and terminal drawer open and close immediately by default. Move the
**Panel animations** slider above 0 ms to add motion, up to 400 ms, unless reduced motion is enabled
in your operating system. Moving between threads always snaps to the selected thread's panel state
without replaying its transitions.

## Custom themes

Making your own themes — creating, editing, importing, exporting and removing
them — is the [Theme editor plugin](theme-editor.md)'s, on by default. Your
themes stay listed here and drawn whether it runs or not.

## Environment themes

Environment themes come from the desktop app's main local environment, or the server the terminal
client is connected to. Additional connections do not use them.

Select a published theme in **Settings › Appearance** to follow its palette as the server updates
it. With the Theme editor on, **Duplicate** makes an independent copy you can edit. A saved custom theme with the same ID
takes precedence. If the server stops publishing the selected theme, HAL-C2 falls back to its
standard theme.

In the terminal client, **Change theme** lists the themes the connected environment publishes after
the built-in ones. The terminal client remembers your choice.

Run this on the server to set a default and switch a connected terminal client to it:

```bash
hal-c2-service theme set nightfall
```

A terminal client that is offline applies it when it reconnects. It applies the setting once;
choosing another theme afterward sticks until the next `hal-c2-service theme set`. Run the command
again to reapply it, even if the name is unchanged. The terminal client follows the server it is
connected to, not other machines in the cluster, and only for a theme that server publishes: a
default naming a built-in theme changes nothing there.

To publish a theme file and set it as the default in one step, pass the file instead of an ID:

```bash
hal-c2-service theme set ./nightfall.json
hal-c2-service theme set ~/Downloads/draft.json --id nightfall
```

The file's name is the ID unless `--id` names another; publishing an ID again replaces its file. An
argument is read as a file when it contains a `/`, starts with `~` or ends in `.json`. A file the
server would not publish is refused, and nothing changes. If the command is interrupted partway, the
theme can be left published without becoming the default; run it again.

`hal-c2-service theme clear` removes the default without changing anyone's current theme.
`hal-c2-service theme show` lists the default and published themes.

### Publish a theme

Save a theme exported from HAL-C2 into the `themes` directory of HAL-C2's
[config directory](./install.md#where-hal-c2-keeps-its-files) on the server, `~/.config/hal-c2/themes/`
by default. The filename supplies the theme ID: `nightfall.json`
can be selected with `hal-c2-service theme set nightfall`. Keep the filename stable when updating its colors.
Do not use `system`, `light`, `dark`, or a built-in theme's ID.

For an integration that generates a palette, this shorter format also works:

```json
{
  "name": "Nightfall",
  "appearance": "dark",
  "canvas": "#1a1b26",
  "accent": "#7aa2f7",
  "colors": {
    "terminalSelection": "#292e42",
    "error": "#f7768e"
  }
}
```

Set `appearance` to `light` or `dark` and supply hex colors for `canvas` and `accent`. HAL-C2
generates the rest. The optional `colors` overrides use the names in the theme editor's advanced
view.

Write updates to a temporary file and rename it into place so clients never read a partial theme.
Invalid files are not published. The server publishes up to 32 files of at most 32 KB each, and at
most 192 KB of themes in all.
