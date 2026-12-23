# desktop

The desktop client: the desktop shell (DefaultShell → ShellWindow → DefaultLayout) on
[Ljós](https://github.com/hal-c2/ljos-ui), a Rust QML runtime. It reuses `packages/qml/HalC2/Bricks`
as they are and puts a Rust `HalC2.Shell` under them. It is the port of the retired Qt desktop
(`apps/desktop-qt`); the phone, `apps/mobile`, runs this shell with a phone root.

- `shell/` is the app (`hal-c2-ljos`): the native `Shell`, `Theme` and `Runtime` singletons, the
  controllers behind `Shell.state` (desktop-qt's NativeController and NativeShell), and the seam to the MC.
- `mc/` is the MC client, desktop-qt's McClient in Rust.
- `qml/` is the entry (`Main.ljos`) and the QML half of `HalC2.Shell`: stubs for what is not ported yet, each
  naming the C++ class it stands in for, holding only what the bricks read.

`shell/build.rs` compiles both QML trees into the shell's pack, against `HalC2.Shell`'s native types, as one
import path whose base URL is the bricks' root (so a brick's `Qt.resolvedUrl` finds its icons), with their sources
(`with_sources`) so the user's files can be compiled over them while the app runs. The app starts from the pack
and compiles no QML. A build with the `dev-qml` feature (`cargo run -p hal_c2_shell --features dev-qml`) compiles
the directories when it starts instead: `--qml-dir DIR` or `HAL_C2_QML_DIR` names them, `--check` checks them,
and a file that does not compile fails only where it is made, as in Qt.

The build also compiles them ahead of time: `shell/build.rs` lowers their bindings and handlers to Rust
(`ljos::build::compile_dirs_with_types_to_rust`) against `shell/ljostypes.json`, the shell's native types as
`shell/tests/shell_tree.rs` writes them (`LJOS_TYPES=write cargo test -p hal_c2_shell --test shell_tree` after a
change to a native type). A file runs that code while it is the file it was made from, and dynamically once it is
edited, so reloads work as before; what the generator refuses runs dynamically too. Two costs: a brick that does
not compile fails the build, not only `--check`, and an edited brick rebuilds the shell. The build script's stderr
(`target/*/build/hal_c2_shell-*/stderr`) lists what each file compiled and why the rest did not.

## Run, check and render

Ljós needs rustc 1.98; `mise.toml` here pins it.

```sh
mise run desktop                                   # the window; --mc-origin URL --mc-token TOKEN
mise run desktop:check                             # compile the QML; fails when a file does not
mise run desktop:render                            # .hal-c2/desktop.png without a window
mise run desktop:audit                             # Ljós's design audit at each place in audit/places
mise run desktop:audit --shell apps/desktop/examples/glass --load   # at one place, here an example layout
mise run desktop:render -- --action settings.open --action 'theme.mode {"mode":"dark"}'
```

On macOS `mise run desktop` runs the build from `target/release/HAL-C2.app` (`shell/macos/Info.plist`), as
the Dock and the app switcher name an app by its bundle.

As the Qt desktop did, the window runs the desktop host, which finds or starts the MC on this machine — here in
process (`shell/src/mc_launcher.rs`, behind `shell/src/desktop_host.rs`), with no Node host; `--url LINK` has it
pair with that MC instead. A bare `mise run desktop` therefore needs no MC running first: it uses the one
already on the hal-c2-dev files (`mise run mc`'s) or starts the checkout's from source (`--node`/`HAL_C2_NODE_BIN`
only name the Node the MC runs its JavaScript sidecars on). `--mc-origin URL --mc-token TOKEN` (also
`HAL_C2_MC_ORIGIN`/`HAL_C2_MC_TOKEN`) or `--pair LINK` connect without a host. `hal-c2-ljos FOLDER` opens the folder, in the window already running on this home when there is
one. `--home-dir DIR` keeps the client cache under `DIR` instead of the XDG directories. A render waits for the MC's first snapshot, or shows
what the cache kept; `--action` dispatches shell actions first to show a given place (`usage.open` by default).
`--load` renders the shell busy, under an MC of its own with a day's threads, in a scratch home unless given one:
`mise run desktop:render -- --load --action 'thread.open={"key":"env-audit:t0"}'`. `--load=new` is a
computer with no project yet, where the first-run wizard shows. `--config-dir DIR` renders the
layout in `DIR` (`--config-dir examples/minimal`), and fails when it does not load.

`qml/Main.ljos` is Ljós's `ShellLoader`: it shows the config dir's `shell.qml`, or the built-in shell when
there is none or it does not load, with the error in its overlay: `HalC2/Bricks/GlassShell.qml` on macOS and
`HalC2/Bricks/DefaultShell.qml` elsewhere. The folders of `examples/` are built into the app too, as layouts
to choose in Settings › Appearance: the choice is the device preference `shellLayout`, a name, and the user's
file is never written (`shell/src/controllers/shell_layouts.rs`). A `shell.ljos` (Ljós's API) is given to the
loader before a `shell.qml`, and the loaders, plugins and pack take `.ljos` files beside `.qml` ones. Keep only
one of the two: Ljós does not yet run the `shell.ljos` while a `shell.qml` is beside it (hal-c2/ljos-ui#1651). The app
lays the config dir's files over its pack (`App::user_qml`, `qml/` beside `shell.qml` on the import path) and
applies each save as it runs, with the window's state kept: a save that does not load leaves the shell shown
and says why, and removing `shell.qml` gives the window back to the built-in shell. A change to the checkout's
QML needs a rebuild; a `dev-qml` build reads the user's files once, when it starts.

A scripted run is `--action NAME[=JSON]` and `--key CHORD` steps, replayed in the order given 1.5 s apart once
the MC's first snapshot is in, and `--screenshot PNG` (no window; exit 0, or 2 when there is no picture) taken
1.5 s after the last: `hal-c2-ljos --action settings.open --key Ctrl+K --screenshot out.png`. A chord reaches the
shell's keymap, not the focused control.

`check` compiles every file. The native item types the bricks use are `LocalFolderModel`, `ComposerHighlighter`,
`DeviceScreen` (its `DeviceStream`'s newest picture) and `Terminal` (`import Ghostty`, libghostty-vt through
Ljós Hof's `hof_vt`). Building the terminal needs Zig (`mise.toml` pins it) and fetches Ghostty's source once.

## Browser pages

The browser tabs (`BrowserPanel`'s `WebEngineView`) are Chromium pages drawn off-screen through CEF, Ljós's
`ljos_webengine`. The `cef` crate fetches CEF's distribution (about 335 MB, 1.5 GB unpacked) when a build first
needs it, into `CEF_PATH` (mise.toml sets it to `cef` in the user's cache directory unless it is set already), once
for every checkout, and copies it beside the binaries (`libcef.so` and its resources, found through an `$ORIGIN`
rpath) on every build. `strip --strip-debug` on `libcef.so` there takes it to under 500 MB; CI keeps it that way by
CEF's version, and the Linux release strips its copies. CEF starts its other processes from `ljos-webengine-helper`,
built beside `hal-c2-ljos`. On macOS CEF loads from an application bundle that Ljós's `ljos-webengine-bundle` makes:
the release makes one (`mise run release:desktop`), and until a dev run does the same a browser tab there says
it cannot load.

## Inspect

Built with the `mcp` feature, the window serves Ljós's MCP inspector (the scene, clicks, timings and how the
window is painted) when `LJOS_MCP` names its capabilities; the token file goes to `target/ljos` below the
working directory (or `LJOS_MCP_DIR`):

```sh
LJOS_MCP=inspect,input cargo run -p hal_c2_shell --features mcp
```

`mise run desktop:inspect` opens the shell that way (its token in `apps/desktop/target/ljos`), `mise run
desktop:observe` opens Ljós's observer on it (processes, mailboxes, objects, traces, a picture of the object
picked), and `mise run desktop:attach` serves its inspector on stdio for an MCP client. The last two run
Ljós's own `ljos` command, built at the pinned rev by `mise run desktop:cli`.

A UI thread stuck in a turn answers no inspector tool. `desktop:inspect` builds with symbols (the `inspect`
profile, in `target/inspect`) and lets your own processes attach, so `eu-stack -p <pid> -1` shows where it is.

## Tests

```sh
cd apps/desktop && mise exec -- cargo test -p hal_c2_shell
```

They build the app headlessly through `ljos::App`, compile QML written in the test, and drive time with a
virtual clock.

The feature and hub tests read the bricks from the checkout's `packages/qml` when they run, so a saved test
program passes whenever the tree has the QML fix. For a red run, copy `packages/qml` to a scratch directory,
revert the QML hunk there and run with `HAL_C2_BRICKS_DIR=<that copy>` (the phone's `roots()` honours it too).

## Ljós

The shell is an application of the `ljos` facade alone (`App`, `#[derive(QmlObject)]`, `ljos::item`,
`ljos::keys`, `ljos::system`, `ljos::window`, `ljos::dev`, `ljos::render`), and its tests of `ljos::testing`.
