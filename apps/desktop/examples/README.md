# Shell examples

Each folder is a complete rice: a `shell.qml` layout (`shell.ljos` in Ljós's
own API, as `folders` is) composed from the
`HalC2.Bricks` module and a `theme.json` in the theme file format (plus the
shell-only `window`, `radius` and `fonts` keys).

The app ships their layouts: Settings › Appearance › Layout, or **Change layout**
in the command palette, tries and keeps one with your own theme. To change one,
copy it into your config dir and the app reloads on save:

```sh
cp examples/glass/*.* ~/.config/hal-c2/shell/
```

| Example     | Idea                                                                                                                                                                                                                                                                                                                                                                                                   |
| ----------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `minimal`   | The smallest complete shell and the one to start from: the default layout with a title bar of its own across the top (on macOS drawn under the system's, beside the traffic lights), on the stock dark palette (`theme.json` here is the default theme, so it is the one to copy when a rice should start from stock colours).                                                                         |
| `dashboard` | Rosé light theme, an icon rail that also carries settings, a brand pill with traffic lights and the wordmark, and a Dashboard button that pulls a widget drawer over the centre: today, the month, the open workspace, thread meters, and the agent, with a cat at play.                                                                                                                               |
| `folders`   | The built-in shell filled in rather than laid out anew: a folder explorer in `DefaultShell`'s `navigationPanel`, headed by the folder it browses, which is also the window's title. It keeps your own palette, so it has no `theme.json`.                                                                                                                                                              |
| `glass`     | The shape of a Mac app on macOS 26, and the built-in shell of the macOS build: the sidebar is the window's glass, the toolbar is glass buttons with no bar behind them, the content stays opaque. It runs on any desktop. See below.                                                                                                                                                                   |
| `terminal`  | Status line with the wordmark, a prompt in the thread's checkout (project, branch, changes), counts and the model; mono type, sharp corners. Made for a tiling desktop such as Omarchy, with flags at the top of `shell.qml` for a clock, window buttons and a chip of the palette's sixteen colours. Its `theme.json` is Tokyo Night as `vp run theme:qt` writes it from a terminal in those colours. |

Pick up your own terminal's colours (it asks the terminal for its palette and
writes `theme.json` into the shell directory, `~/.config/hal-c2/shell` by default):

```sh
vp run theme:qt
vp run theme:qt ~/.config/hal-c2/shell
```

## What changed

A copied shell does not follow the example it came from. Re-copy one when a
change here is one you want:

- `minimal`: its title bar moved from the bottom to the top, and on macOS
  the window reaches under the system's title bar, which it draws under.
- `folders`: the strip under the header is gone. The explorer is headed by
  the folder it browses, the window is titled with its path, and with no
  folder open the explorer says how to choose one.

## Mac (Liquid Glass)

`glass` is the `GlassShell` brick, the shell the macOS build starts with
when you have no shell of your own. Copy
`packages/qml/HalC2/Bricks/GlassShell.qml` instead of the two-line
`shell.qml` when you want to change its layout. Save the copy as
`shell.qml` in the config directory; a `shell.ljos` there (the `folders`
example is one) is loaded first, so move it out for the copy to take over.

The sidebar is the window's glass, with a hairline at its trailing edge.
`window.transparent` makes the window see-through, and `window.liquidGlass`
and `blur` choose what shows through it: Liquid Glass on macOS 26, the
vibrancy material before it, and the compositor's blur on KDE and Windows.
The example's `theme.json` asks for all three; with `transparent: false` the
window and the docked sidebar are solid. Where nothing blurs, the sidebar
keeps most of its own colour so it stays legible.

The example's `theme.json` also sets `window.frameless: false`, so on macOS
the system's title bar stays above the toolbar. Remove it, or set it to
`true`, for the extended frame the built-in shell uses: the sidebar runs
edge to edge under the title bar and the traffic lights share the toolbar's
line.

The toolbar has no bar: its items are glass buttons in two groups, the
sidebar toggle, back and forward after the traffic lights, and the inspector
and Stop (while a turn runs) at the trailing end, and what scrolls under it
fades out. The conversation, composer, code, terminal and docked inspector
are opaque, following Apple's
[Liquid Glass guidance](https://developer.apple.com/documentation/technologyoverviews/liquid-glass).

`GlassShell` takes the same `toolbar` and `navigationPanel` as
`DefaultShell`, so a shell such as `folders` can fill in either one: the
toolbar sits under the band, and the panel sits beside the thread list, or
under it in a narrow window. A plugin's status bar contribution sits in the
band, before the trailing group.

With Reduce Transparency on, the window loses its backdrop and the sidebar
fills with its own colour; Increase Contrast draws the separators and
buttons with borders; Reduce Motion stops the slides. Before macOS 26, and
on Linux and Windows, the toolbar buttons are flat. In a window too narrow
for the list beside the thread, the sidebar and the inspector slide in over
the content as glass sheets.

On macOS, with the extended frame, the shell draws under the title bar
(`Qt.ExpandedClientAreaHint`), whose traffic lights sit in the band; with
`window.frameless: false`, as in the example, the title bar stays above the
band. Elsewhere the platform keeps its title
bar above the window and the band is the shell's toolbar. The toolbar buttons
are Ljós's macOS controls, which it has on every platform.
`window.followSystemAppearance` picks `variants.light` or `variants.dark` as
the system's appearance changes, and its theme takes the accent you pick in
System Settings.

What you can reach from the shell: `ShellWindow` as the root (window
colour, opacity and frame from the theme, `sidebarCollapsed`, `route`,
`settingsActive` and `settingsSection`, the error overlay and the window
commands built in), the bricks (`TitleBar`, `Sidebar`, `SettingsNav`,
`SettingsHost`, `CentreHost`, `Workspace`, `GitActions`, `Composer`,
`RightPanel`, `TerminalDrawer`, `ShellTabs`, `PluginPages`, `Notifications`), the themed controls (`ShellCard`, `ShellButton`,
`ShellComboBox`, `ShellTextField`, `ShellMenu`, `ShellMenuItem`, `ShellIcon`,
`WindowControls`), and the `HalC2.Shell` singletons: `Shell.state.<key>` for
everything the shell publishes, `Shell.dispatch(action, payload)` to act,
`Theme.palette.color(role, fallback)` / `Theme.radius` / `Theme.fontUi` /
`Theme.fontMono`, and `Runtime.reload()`. The centre of the window is a
`CentreHost` showing `route.kind`, with the tabs moved to the centre beside
the thread, and, while `settingsActive`, a
`SettingsHost` showing `settingsSection` in its place with the composer
hidden, as the examples do. MC plugins can add pages: a `ShellTabs` strip
lists them after Threads (its `pages` is empty while there are none, so show
it only when there are), and a `PluginPages` shows the selected one while
`route.tab` is not `"threads"`, in place of the thread, composer and right panel.

A broken shell never locks you out: the built-in shell takes over with
the error shown in an overlay.
