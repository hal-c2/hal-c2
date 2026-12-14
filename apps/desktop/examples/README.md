# Shell examples

Each folder is a complete rice: a `shell.qml` layout (`shell.ljos` in Ljós's
own API, as `folders` is) composed from the
`HalC2.Bricks` module and a `theme.json` in the theme file format (plus the
shell-only `window`, `radius` and `fonts` keys). Copy one into your config dir
and the app reloads on save:

```sh
cp examples/glass/*.* ~/.config/hal-c2/shell/
```

| Example     | Idea                                                                                                                                                                                                                                                                                                                                                                                                   |
| ----------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `minimal`   | The smallest complete shell and the one to start from: the default layout with a title bar of its own across the top (on macOS drawn under the system's, beside the traffic lights), on the stock dark palette (`theme.json` here is the default theme, so it is the one to copy when a rice should start from stock colours).                                                                         |
| `dashboard` | Rosé light theme, an icon rail that also carries settings, a brand pill with traffic lights and the wordmark, and a Dashboard button that pulls a widget drawer over the centre: today, the month, the open workspace, thread meters, and the agent, with a cat at play.                                                                                                                               |
| `folders`   | The built-in shell filled in rather than laid out anew: a folder explorer in `DefaultShell`'s `navigationPanel`, headed by the folder it browses, which is also the window's title. It keeps your own palette, so it has no `theme.json`.                                                                                                                                                              |
| `glass`     | The shape of a Mac app on any desktop: a translucent sidebar under the title bar, one band of chrome, an opaque content column, light and dark following the system. See below.                                                                                                                                                                                                                        |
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

## Glass

The sidebar is the glass, edge to edge under the title bar; the header shares
that band on the content side, so the window has one row of chrome. Glass is
confined to that navigation layer, with opaque conversation, code, and
terminal content, following Apple's
[Liquid Glass guidance](https://developer.apple.com/documentation/technologyoverviews/liquid-glass).
What shows through it is the window system's: `window.liquidGlass`, with
`transparent` and `blur`, asks for Liquid Glass on macOS 26, the vibrancy
material before it, and the compositor's blur on KDE and Windows. Where
nothing blurs, the sidebar keeps most of its own colour so it stays legible.

On macOS the shell draws under the title bar (`Qt.ExpandedClientAreaHint`),
whose traffic lights sit in the band; elsewhere the platform keeps its title
bar above the window and the band is the shell's toolbar. The toolbar buttons
are Ljós's macOS controls, which it has on every platform.
`window.followSystemAppearance` picks `variants.light` or `variants.dark` as
the system's appearance changes. In a window too narrow for the list beside
the thread, the sidebar and the inspector slide in over the content.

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
