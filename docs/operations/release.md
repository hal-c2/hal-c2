# Releases

> For maintainers. Using HAL-C2? See [docs/user](../user/).

HAL-C2 ships the MC, the Qt desktop, the desktop on Ljós (`apps/desktop`) and the TUI.

## Building one locally

```sh
mise run release:mc            # release/hal-c2-mc-<version>-<platform>: the single-file MC, and its .tar.gz upgrade bundle
mise run release:linux         # the same, plus release/hal-c2-ljos-<version>-linux-<arch>/, laid out as it is installed
mise run release:macos         # the same, plus release/hal-c2-ljos-<version>-darwin-<arch>/, holding HAL-C2 Ljós.app
mise run release:desktop  # the same task the two above run, for either platform
mise run release:package       # the desktop as published: an AppImage (Linux) or a zip of the .app (macOS)
mise run release:smoke         # the built MC and packaged desktop, run and checked (what CI runs)
```

A local macOS build is signed ad hoc, not with a Developer ID: it runs on the Mac that built it, and
Gatekeeper refuses it on a Mac that downloaded it. A published one is Developer ID signed and
notarized by the release workflow (below).

The Ljós desktop's QML is compiled into `hal-c2-ljos`. It is built with `HAL_C2_RELEASE` set, which
gives its window the app id `hal-c2-ljos`, so it does not take desktop-qt's `hal-c2` entry, and
makes the MC's sidecars run on the bundled Node from `share/hal-c2` beside its `bin/`
(`Resources/hal-c2` in the macOS bundle). Which MC it starts — its desktop host is in process — is
not the build flag's doing: the launcher (`resolve_launch` in
`apps/desktop/shell/src/mc_launcher.rs`) picks, in every build, `HAL_C2_MC_RELEASE` when set,
else the bundled MC under that same `share/hal-c2`, else the checkout's `apps/server-ex` run from
source, so diagnose a missing bundle or an unexpected source launch against that order. On Linux CEF's runtime sits beside the binary, stripped of its debug info. The macOS
bundle carries CEF's framework from where the build downloaded it (`CEF_PATH`, which mise.toml sets), and is signed whole after staging ([README](../../apps/desktop/README.md#browser-pages)). The build ends with `hal-c2-ljos --check`,
which fails when a QML file of the checkout is missing from the binary.

A local build is versioned `<package version>-local.<commit time>.g<commit>` unless
`HAL_C2_MC_VERSION` names one, so machines that build the same commit run the same version. A
checkout with uncommitted changes under `apps/server-ex`, `packages` or `native` gets
`-local.<UTC timestamp>` instead, since a single-file MC only unpacks a version it has not
installed before. Machines cluster whatever versions they run.

## Installing it for your user

```sh
mise run release:install               # all of the below this machine builds, the MC release built once
mise run release:install:mc            # the MC, as the background service
mise run release:install:desktop  # ~/.local/bin/hal-c2-ljos with hal-c2-ljos.desktop (Linux), ~/Applications/HAL-C2 Ljós.app (macOS)
```

Each builds only what it installs. The MC becomes the systemd user unit `hal-c2.service`, or on
macOS the launch agent `io.github.halc2.service`
([Running HAL-C2 in the background](../user/background-service.md)),
unpacked into `~/.local/share/hal-c2/elixir/release`. It listens on 3790, and for cluster
members on 4380, and keeps its files in the `hal-c2` profile, so the dev MC (3780 and 4370,
`hal-c2-dev`) can stay up beside it. The Ljós desktop on Linux is a directory,
`~/.local/lib/hal-c2-ljos`, which `~/.local/bin/hal-c2-ljos` links to. Both desktops carry an MC
but use the service's when it runs, because that MC already runs on the same files; on one home
they are one app to a later launch, so a folder opened while either runs goes to that window.

The TUI and the phone app have no install yet ([#1631](https://github.com/hal-c2/hal-c2/issues/1631),
[#1632](https://github.com/hal-c2/hal-c2/issues/1632)).

The installed MC's cluster is managed through
`~/.local/share/hal-c2/elixir/release/bin/hal-c2-service cluster` (`invite`, `join 'LINK'`,
`remove MEMBER`), as `mise run mc:cluster` does for the dev MC.

Once the service runs, `mise run mc:reload --release` builds this checkout and moves the service to
it, in place when the change allows and through a restart when it does not.

### In a container

`mise run mc:container` builds this checkout's MC into an image (`apps/server-ex/rel/Containerfile`,
on Ubuntu 24.04 like the published bundles, so it can still update itself) and runs it as the
container `hal-c2-mc` under Podman, or Docker with `--engine docker`. It publishes on
`127.0.0.1:3790` (`--host`, `--port`) and keeps everything on the `hal-c2-mc` volume: the MC's
files, and a home for provider CLIs and their logins, which the image does not carry. Install a
provider with `podman exec -it hal-c2-mc npm install -g <package>` (or its own installer) and log in
the same way; SSH keys for git remotes go in the container's `~/.ssh`. The container sees only
directories named with `--workspace <dir>`, mounted at the same path, so projects outside them must
be cloned into the MC; it runs without SELinux separation, so they need no relabelling. It runs as
you, under an account the image gives your uid, and rootless Podman keeps mounted files yours; under
Podman it comes back after a reboot only with `systemctl --user enable podman-restart.service`.

Running the task again rebuilds and replaces the container, keeping the volume. `pair` prints a link
for the published address (on `--host 0.0.0.0`, name the address another machine reaches: `mise run
mc:container pair http://<address>:3790`), and other commands such as `cluster` run the MC's own
command inside it (`mise run mc:container pair -- --ttl 1h`). `doctor` stops the MC, checks its
store from a container of its own and starts it again. Importing threads finds nothing, since the
container has no T3 Code or older HAL-C2 install to read. `status`, `logs`, `restart` and
`uninstall` manage the container; uninstall leaves the volume, which `podman volume rm hal-c2-mc`
deletes. Cluster traffic is not published, so a containerised MC does not cluster yet.

## Publishing a release

One release for everything: `.github/workflows/release.yml`, driven by a `v<version>` tag — there
is no version input. It builds the enabled rows of `.github/release-platforms.json`
(`linux-x64`, `linux-arm64`, `darwin-arm64`), smoke-tests each (the single-file MC on a scratch
home, upgraded from the previous release's when there is one; `hal-c2-ljos --check` from the
packaged desktop), signs every asset with minisign and attests its provenance, and stops at one
draft release `v<version>`: each platform's `hal-c2-mc-<version>-<platform>.tar.gz` and
single-file MC (each with `.sha256` and `.minisig`), the Linux
`hal-c2-ljos-<version>-linux-<arch>.AppImage` and the macOS
`hal-c2-ljos-<version>-macos-arm64.zip` (Developer ID signed, notarized, stapled). MCs and
desktops update from that release and verify the signature, not only the checksum. A weekly run
(and a dispatch, which takes no inputs) builds and smokes every platform row, disabled ones
included, and uploads nothing. When the weekly run fails it opens an issue labelled
`release-check`, or comments on the open one, with each failed job and up to 20 lines of its log,
ending at the first error, or GitHub's reason when the job never got a runner; open the linked job
when that is missing or doesn't explain it. The next weekly run that passes closes the issue. Clear
it before cutting a release: the tag's build would fail the same way. A failed tag run or dispatch
files nothing.

To cut one:

1. Land a version-bump PR: `apps/server-ex/VERSION` to the new `X.Y.Z` (or `X.Y.Z-rc.N`), and the
   matching `## <version>` section in `CHANGELOG.md` — it becomes the release notes.
2. Make sure the exact commit to tag passed `ci.yml`'s main check, the desktop's jobs included. A
   push to main runs only `MC check`; the rest waits for the main check, which runs every three
   hours on main's head and calls `desktop.yml` when the desktop changed since `verified`, so
   preflight requires a scheduled or dispatched `ci.yml` run on that SHA, every one of them green,
   and every `Desktop / …` job. With the commit still main's head, start one with
   `gh workflow run ci.yml --ref main` rather than wait: a dispatch runs everything. If a required check
   ever has to be forced, run `MIX_ENV=proof mise exec -- mix proof --only "test:test the model
   covers the code"` by hand first and say so in the PR.
3. Tag the commit on `main` and push: `git tag -s -a vX.Y.Z -m "HAL-C2 vX.Y.Z"` then
   `git push origin vX.Y.Z` (`-rc.N` versions become GitHub prereleases).
4. Approve the `release` environment when the signing jobs ask.
5. Check the draft it leaves (assets, notes, signatures), then publish it by hand. A bad draft is
   deleted and the next version cut; the workflow never overwrites an existing release or asset.
   On a Mac, open the draft's `hal-c2-ljos-<version>-macos-arm64.zip` app and check what the
   signing job cannot: a browser tab loads a page that runs JavaScript (CEF's helpers under the
   hardened runtime), and the bundled MC starts (`beam.smp` and Node, signed with
   `apps/desktop/shell/macos/entitlements.plist`). The job checks the seal, Gatekeeper and
   `hal-c2-ljos --check` on the signed app; a JIT entitlement missing shows only at run time.

### One-time maintainer setup

The workflow assumes these; until they exist its preflight or signing jobs fail closed.

- **The minisign key.** `minisign -G` (with a password) once, somewhere safe. Commit the public
  key over `release/minisign.pub` (the placeholder there fails preflight, and built MCs and
  desktops refuse updates while it stands). The secret key file's contents go to the `release`
  environment as `RELEASE_MINISIGN_KEY`, its password as `RELEASE_MINISIGN_PASSWORD`. Nothing else
  ever holds them; nobody signs by hand.
- **The `release` environment** (Settings → Environments) with required reviewers — the people
  allowed to let a tag at the keys — holding the minisign secrets above and the Apple ones below.
- **A tag ruleset for `v*`**: creation restricted to release maintainers, no updates, no
  deletions.
- **Immutable releases** turned on (Settings → General → Releases).
- **Apple secrets**, in the same environment: `APPLE_CERTIFICATE` (the Developer ID Application
  `.p12`, base64), `APPLE_CERTIFICATE_PASSWORD`, `APPLE_SIGNING_IDENTITY` (the identity's name,
  e.g. `Developer ID Application: … (TEAMID)`), `APPLE_ID`, `APPLE_APP_PASSWORD` (an app-specific
  password for notarytool).
- **The repository variable `HAL_C2_APPLE_TEAM_ID`** (Settings → Secrets and variables → Actions →
  Variables): the Developer ID Team ID. The macOS build compiles it in, and the desktop's updater
  refuses any update not signed by that team, so a macOS release build without it never updates
  itself; a tag fails without it, and the signing job checks the certificate's team matches.
- **Windows signing** is undecided (Authenticode/EV vs a signing service); decide it with the
  Windows rows below. Until then unsigned Windows builds would face SmartScreen, one more reason
  they stay disabled.

### Windows

`windows-x64` and `windows-arm64` sit in `.github/release-platforms.json` with `"enabled": false`:
the weekly run builds and smokes them so the gaps stay visible in the run (a failure there is
allowed, and files no issue), and a tag never waits on them. `windows-arm64` stops at installing
the tools: Erlang/OTP publishes no arm64 build for Windows. Enabling one is flipping its row to
`true` once the MC bundle and desktop build and pass `mise run release:smoke` there — tracked in
[#1243](https://github.com/hal-c2/hal-c2/issues/1243),
[#1484](https://github.com/hal-c2/hal-c2/issues/1484) and
[#1079](https://github.com/hal-c2/hal-c2/issues/1079) — plus the Windows signing decision above and
a `"desktop"` packaging kind for its row.

## Pinned runtimes

A release build stages only the Node `mise.toml` pins and the CEF archive `Cargo.lock`'s `cef` crate
downloads, byte for byte against the reviewed digests in
`apps/desktop/scripts/runtime-digests.json`; anything else fails the build. What needs no build to
check is refused before a desktop build starts: the running Node, that the digests are for the
versions `mise.toml` and `Cargo.lock` pin, and that this platform has one. The CEF archive itself is
checked once it is downloaded. `mise run release:runtimes` makes the early check alone, in seconds,
so run it after a bump; `mise run release:mc` alone does not make it.
The release tasks put the pinned Node first on `PATH` themselves (`mise-tasks/_lib/pinned-node.sh`),
since `mise run` leaves a Node that comes before mise's shims, such as Vite+'s, in front.

When bumping Node in `mise.toml` or the `cef` crate, download the new official archives (Node from
nodejs.org, CEF from the CEF builds index), verify them against Node's `SHASUMS256.txt` or the
index's sha1, and record the new sha256 values in that file — for Node, `binNodeSha256` is the
sha256 of `bin/node` inside the verified tarball.
