# Sandboxes for code reviews (OpenShell)

HAL-C2 runs the agent of every code review inside a sandbox, so that the code under
review cannot reach your files, your credentials or the rest of your machine. Only
with **Review trusted pull requests on this machine** on do reviews of trusted pull
requests run outside one, and only where everyone behind the commit can write to the
repository. Unless you pick [another sandbox](code-review.md#reviews-in-a-sandbox) under
**Review sandbox**, the sandboxes come from
[NVIDIA OpenShell](https://github.com/NVIDIA/OpenShell).
This page sets up its gateway: the MC installs it at a version HAL-C2 has checked,
runs it as a service of your own user, and talks to it only over mutual TLS.

> **A review in OpenShell needs the gateway.** On an MC without it, a review fails and
> says to install it; it never runs in another sandbox or on your machine instead.
> [Code review](code-review.md#reviews-in-a-sandbox) covers what a sandboxed review
> can reach and how it ends.

## What your machine needs

| Machine                                                                    | Container runtime                             |
| -------------------------------------------------------------------------- | --------------------------------------------- |
| Linux on x86_64 or aarch64, glibc 2.28+, Linux 6.2+, with Landlock enabled | Podman 5 or later, rootless, as your own user |
| macOS on Apple Silicon                                                     | Docker Desktop 28 or later                    |

Intel Macs are not supported, and neither is an MC running under Rosetta. On Linux,
installing OpenShell starts Podman's socket through your systemd user unit
`podman.socket` when Podman is installed but its socket is not running, and says so.
Once the install succeeds it sets the socket to start at login; an install that
fails stops the socket it started. Uninstalling stops it and turns that off again,
but only when the install was what turned it on. HAL-C2 never installs Podman or
Docker itself: without them, the install says what to install. To use a Podman socket
somewhere else, name it in `HAL_C2_OPENSHELL_DOCKER_SOCKET`, and start it yourself before
installing: the install never starts a socket named there. `DOCKER_HOST` is not read.

The runtime must be able to hold each sandbox to its CPU, memory and process limits:
cgroup v2, with the `cpu`, `memory` and `pids` controllers delegated to your user. Most
current distributions do this already. Where they don't, `install` says what's missing
instead of running sandboxes with no limits.

Docker on Linux is refused. A Docker daemon that runs as root controls the machine
through its socket. The sandboxes of a rootless Docker daemon can't reach the gateway,
which listens on your machine's loopback only. Docker Desktop for Linux runs its daemon
as root in its VM.

## Set it up

**Settings › Review sandboxes**, on any client connected to the MC, installs the
gateway with **Install**, shows each step as it runs, and then offers **Check**,
**Rotate certificates** and **Uninstall**; with a gateway you run, **Stop using it**.
An install on a machine that already has one is an update or a repair. Only a
device paired with the rights to manage the MC's machine and use its terminal can
run them; on any other the buttons are off and say what the device lacks. Every
client connected to the MC sees an operation's progress and outcome, whichever
started it.

Or, on the machine that runs the MC:

| Task                                  | Command                              |
| ------------------------------------- | ------------------------------------ |
| Install, update or repair the gateway | `hal-c2-service openshell install`   |
| See what is installed and what to fix | `hal-c2-service openshell status`    |
| Run the gateway's checks again        | `hal-c2-service openshell check`     |
| Replace the gateway's certificates    | `hal-c2-service openshell rotate`    |
| Remove it                             | `hal-c2-service openshell uninstall` |

From a checkout, `mise exec -- mix hal_c2.openshell <command>` in `apps/server-ex`
does the same, and `mise run openshell` runs the gateway in the foreground instead
of as a service.

`install` checks the machine before it downloads anything, and after it starts the
gateway it checks that the gateway is the version HAL-C2 pinned, refuses
connections without TLS, gives the MC no operator rights, and keeps a sandbox from
reaching the gateway or the container runtime. If an update fails those checks, the
previous gateway, its certificates and its data are put back.

On Linux, `install` turns on lingering for your user (as `hal-c2-mc install` does),
so the gateway keeps running after you log out and starts at boot. If systemd cannot
say whether your user may linger (`linger-unavailable`), nothing is installed. On a
Mac, sandboxes reach the gateway through Docker Desktop's own network, so Desktop's
host networking setting does not need to be on.

An update, a rotation or an uninstall waits while this MC has sandboxes running.
Add `--drain` to delete them first; Settings asks whether to stop those reviews and
does the same on a yes. A yes stops only the reviews it asked about: if another
started in the meantime, Settings asks again. Only the sandboxes this MC created are touched.
If the gateway is running but cannot say which sandboxes it holds
(`sandboxes-unknown`), they wait too; `--force`, or a yes in Settings, goes ahead
anyway and ends any that run. If the gateway's service does not stop (`gateway-stop-failed`), or its files
cannot be backed up first (`backup-failed`), nothing is changed and the service
keeps running.

One OpenShell command runs at a time on an MC, from Settings or the command line.
Another `install`, `rotate`, `reuse`, `uninstall` or `check` started meanwhile stops
at once (`busy`) and changes nothing; run it again once the first finishes. `status`
always answers.

A gateway started with `mise run openshell` must be stopped before you update,
rotate or uninstall it (`gateway-running`). After a rotation, start it again to use
the new certificates.

### A machine without internet access

`install` downloads the gateway from OpenShell's GitHub release. Without access to
GitHub, download the archive for your machine elsewhere and pass it with
`--archive FILE`; it must match the checksum HAL-C2 pinned. The gateway also pulls
OpenShell's container images from `ghcr.io` and `nvcr.io` the first time a sandbox
starts.

### Use a gateway you already run

`hal-c2-service openshell reuse https://HOST:PORT --ca FILE --cert FILE --key FILE`
points the MC at an OpenShell gateway you run yourself, with that gateway's CA and
a client certificate it trusts. The address must use `https`, and the gateway must
pass the same checks as an installed one. `uninstall` then only makes the MC forget
it; the gateway and its sandboxes are left alone.

A reused gateway has no reaper of this home's (see below), so the MC runs no review
sandbox there until you run `install`.

### One gateway for each HAL-C2 environment

OpenShell 0.1.7 does not keep one client's sandboxes from another's, so two HAL-C2
environments must not share a gateway. `reuse` refuses a gateway that holds sandboxes
of another HAL-C2 environment (`shared-gateway`). If a gateway you reuse comes to hold
them later, `status` and `check` report `gateway-shared` and this MC makes no new
sandboxes there. The other environment's sandboxes are never touched. Give each
environment a gateway of its own with `install`, or run a second gateway for it.

## What to know

- Telemetry is off: the gateway sends no usage data and exports no traces or logs.
- A review sandbox reaches only this MC and the model's own requests on its API
  (sending messages, counting tokens, listing models), so the API key opens nothing
  else of your account there. It cannot download packages, so a review uses the
  tools its image already has.
- Claude in a sandbox needs an Anthropic API key. A Claude subscription sign-in does
  not work there.
- The API key reaches the sandbox only through a provider profile HAL-C2 adds to the
  gateway, `hal-c2-claude` or `hal-c2-codex`, which sends it to nothing but the
  model's API. If the gateway already has a profile by that id that differs, the
  review does not start: delete that profile from the gateway and HAL-C2 adds its own.
- A review's token budget counts what the review's agent reports, cached prompts
  and subagents included. Model calls made outside the agent's own session, by a
  program it starts, are not counted; the time limit bounds those. To cap what a
  review can spend, give its API key a spending limit at Anthropic or OpenAI.
- A review sandbox has 2 GiB for the checkout (`/sandbox`) and 512 MiB for `/tmp`,
  held in memory. It needs OpenShell's Podman or Docker driver, the ones that can
  bound it, and a gateway that leaves its disk unbounded gets no review.
- A review sandbox gets 2 CPUs and 4 GiB of memory. The review reads them back from
  inside the sandbox before its agent starts, and a sandbox the runtime started
  without them gets no review.
- A review sandbox is deleted once its time limit has passed, even while the MC is
  not running: `install` adds a timer beside the gateway's service that runs
  `hal-c2-service openshell reap` every minute. When the MC starts, it deletes the
  review sandboxes it left behind. Each HAL-C2 home on the machine has a timer of its
  own, which deletes only that home's sandboxes. If the timer's log shows
  `reaper-wrong-home`, run `install` again from that home. When the gateway would not
  delete a sandbox or its provider in time, the log names each one left behind, and
  the next run tries again. Without the timer the MC starts no review sandbox.
  The same timer keeps the gateway's log to 10 MB: past that it drops the oldest
  lines and keeps the newest 5 MB.

## When status reports a problem

`status` prints a code with each problem and what to do about it. **Settings ›
Review sandboxes**, on any client connected to the MC, shows the same answer, with
the Settings action that fixes it, so you can see whether reviews can run in a
sandbox there, and set it up, without a shell on its machine. In Settings, press
**Install** (or **Update**, or **Repair**, whichever it offers) wherever the table
says to run `install`.

Settings cannot set up the machine itself. A missing or wrong container runtime,
an old system, or a cgroup setup is fixed on the MC's machine: install Podman 5 or
later with its package manager (Docker Desktop 28 or later on a Mac), or update the
system, then press **Install** in Settings. On Linux it starts Podman's socket for
you through systemd's `podman.socket` unit. A socket you named in
`HAL_C2_OPENSHELL_DOCKER_SOCKET` it leaves alone: start that one yourself.

| Code                                                                                                                                          | What to do                                                                                                 |
| --------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| `not-installed`                                                                                                                               | Run `install`.                                                                                             |
| `update-available`, `version-mismatch`                                                                                                        | Run `install` to move to the version this MC pins.                                                         |
| `service-missing`, `service-outdated`                                                                                                         | Run `install` to rewrite the gateway's service.                                                            |
| `service-not-ours`                                                                                                                            | The service under this home's name runs another HAL-C2 home's gateway. Uninstall OpenShell there first.    |
| `home-moved`                                                                                                                                  | Installed when this home was at another path, whose service is still there. Remove it, run `install`.      |
| `service-stopped`, `gateway-unreachable`                                                                                                      | Read the gateway's log (`status` prints where), then run `install`.                                        |
| `gateway-shared`                                                                                                                              | Another HAL-C2 environment uses this gateway. Give each one its own.                                       |
| `intel-mac`, `unsupported-os`, `unsupported-arch`                                                                                             | This machine cannot run OpenShell.                                                                         |
| `glibc-too-old`, `kernel-too-old`, `landlock-missing`                                                                                         | Update the system, or enable Landlock in the kernel's `lsm=` boot parameter.                               |
| `podman-missing`, `podman-too-old`, `runtime-not-rootless`, `root-docker`, `rootless-docker`, `docker-desktop-linux`, `docker-socket-missing` | Set up rootless Podman 5.                                                                                  |
| `cgroup-v1`, `cgroup-controllers-missing`, `cgroup-unknown`                                                                                   | Run on cgroup v2 and delegate the `cpu`, `memory` and `pids` controllers to your user; `install` says how. |
| `docker-desktop-missing`, `docker-too-old`, `podman-on-mac`                                                                                   | Install and start Docker Desktop 28 or later.                                                              |
| `runtime-unreachable`                                                                                                                         | Start the container runtime.                                                                               |
