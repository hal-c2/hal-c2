# mobile-ljos

The phone app on [Ljós](https://github.com/hal-c2/ljos-ui): mobile-qt's
`HalC2.Mobile` (`MobileShell.qml`, in `apps/mobile-qt/qml`) over
desktop-ljos's Rust shell, controllers and MC client
(`apps/desktop-ljos/shell`, `apps/desktop-ljos/mc`), as mobile-qt is
the shared Qt shell with another root. It runs on Android (below), and as
a window on Linux (and macOS where it costs nothing) to develop and test
the phone's QML. Why the phone is shaped as it is:
`docs/internals/mobile-qt.md`.

- `src/main.rs` is the thin binary (`hal-c2-mobile-ljos`): it registers
  desktop-ljos's `HalC2.Shell`, starts its controllers with the phone's
  beside them, and loads `qml/Main.qml` (the phone's root) instead of the
  desktop's.
- `src/` is what is the phone's alone, each naming the mobile-qt C++ it
  ports or stands in for: `pairing.rs` (Pairing, ported: the pairing
  screen's exchange, `pairing.json`, environments beside the first),
  `scanner.rs` with `scan_camera.rs` and `qr_reader.rs` (Scanner,
  ScanCamera and QrReader, ported; the device's camera frames wait
  for a Ljós frame source),
  `mobile_terminal.rs` (MobileTerminal's key row, text size, menu
  and line picking), `layout.rs` (MobileApp's `layout.desktop`),
  `resume.rs` (Resume's decision and its Application wiring),
  `push_crypto.rs` and `push_inbox.rs` (PushCrypto's RFC 8291
  decryption and PushInbox's showing rules, ported; the Android
  receivers that call them wait for hal-c2/ljos-ui#967),
  `notifications.rs` over `push_system.rs`'s seam (Notifications,
  ported; a host build's system supports no push),
  and `maintenance.rs` (Maintenance, ported).
- `qml/` is the entry. The C++ types the phone's screens name are
  the shell's native types now (#1624): `TerminalEvents`
  (`apps/desktop-ljos/shell/src/terminal/events.rs`) and
  `TurnAgents` (`apps/desktop-ljos/shell/src/thread_view/turn_agents.rs`),
  so no QML stubs remain in `HalC2.Shell`.

The crate is its own cargo workspace beside desktop-ljos's (a member
outside that root cannot inherit from it), so its Ljós pin is spelled out
in `Cargo.toml` and follows desktop-ljos's when it moves. The phone's QML
is read where it lives (`apps/mobile-qt/qml`), so both clients show the
same files; the bricks are the shared ones in packages/qml.

As desktop-ljos, the app runs the QML its `build.rs` compiled into it
(its pack: the bricks, `qml/` and mobile-qt's `HalC2.Mobile`), with the
user's `<config>/qml` and `<config>/shell.qml` laid over it; `qml/Main.qml`
is a ShellLoader of `shell.qml`, else the built-in `MobileShell`. A build
with `--features dev-qml` compiles the checkout's directories at
start-up instead and does not follow saves. The bricks' fonts, icons and
models beside their QML are desktop-ljos's assets list's, as before; the
phone's QML directories carry no such files. Nothing looks for the QML
on disk, on a phone either.

## Run, check and render

Ljós needs rustc 1.98; `mise.toml` here pins it, as desktop-ljos's does.

```sh
mise run mobile-ljos            # the window; pairs with the running MC the first time
mise run mobile-ljos:check      # compile every phone QML file; fails when one does not
mise run mobile-ljos:render     # .hal-c2/mobile-ljos.png without a window
mise run mobile-ljos:render -- --size 412x915 --home-dir <dir>
```

The phone pairs itself, as mobile-qt does: no host and no MC of its own.
`mise run mobile-ljos` spends a pairing link from the running MC
(`mise run mc:pair`) the first time, as entering it in the app does, and
opens the remembered environment after that; `--url LINK` pairs with
another, and a `hal-c2://pair?...` argument is shown on the pairing
screen, never spent. Its files go to the worktree's
`.hal-c2/mobile-ljos`; the binary does not start on a desktop host
without `--home-dir`, whose default home there is the installed desktop
app's. `HAL_C2_MOBILE_SIZE=360x640` (or `--size`) opens the development
window at another size than the root's 412x915; from 736x480 up it is the
desktop's layout.

A scripted run is `--action NAME[=JSON]` and `--key CHORD` steps with
`--screenshot PNG`, as desktop-ljos's.

## Android

`src/android.rs` is what the Android activity starts (`android_main`):
the same start-up as the window (`src/start.rs`), over the app's own
files directory as its home. `ljos android` (Ljós's command line) builds
the library with cargo-ndk and packs it into Ljós's Android template, as
`io.github.halc2.mobile`, labelled HAL-C2.

```sh
mise run mobile-ljos:android                        # build; install and start on the one device attached
mise run mobile-ljos:android -- --abi x86_64        # an emulator's ABI only
mise run mobile-ljos:android -- --mcp inspect       # with Ljós's inspector; then ljos android connect
```

It needs the Android SDK with an NDK (`ANDROID_HOME`), rustup's
`aarch64-linux-android` and `x86_64-linux-android` targets, cargo-ndk,
JDK 21 (`JAVA_HOME`) and Gradle (`GRADLE` or on `PATH`); the task says
which is missing. With no device or emulator attached, or more than one
and no `ANDROID_SERIAL`, it builds the package and stops. It runs Ljós's
command line at the crate's pin (`mise run desktop-ljos:cli`), or the one
`LJOS` names.

The phone pairs by a pairing link entered in the app, as on a desktop;
an emulator reaches an MC on this machine at `10.0.2.2`, or through
`adb reverse tcp:<port> tcp:<port>` at `127.0.0.1`. Browser tabs open in
the system browser: there is no CEF on Android. The terminal is the
desktop's, libghostty-vt built for Android.

What waits for Ljós's template slot for an app's own Java, manifest
entries and resources (hal-c2/ljos-ui#967): the push receivers
(`android/README.md`), the `hal-c2://pair` link filter, the launcher
icons, and a release-signed package (with #1632's signing decision).

## Tests

```sh
cd apps/mobile-ljos && mise exec -- cargo test -p hal_c2_mobile
mise run features:mobile-ljos -- mobile/pairing-and-environments.feature
```

The unit and property tests cover the phone's own state machines (the
pairing's phases, the terminal's key row and chosen lines, the resume
decision). The features harness (`tests/features/`, in desktop-ljos's
shape: `main.rs`, a World that is a phone with touch steps, and a
RATCHET) runs `@mobile` scenarios headlessly; what it passes is what the
RATCHET holds, and the rest reports the steps it waits for — pairing
with a real environment's rows wants the fake pairable MC mobile-qt has,
which is its next piece.
