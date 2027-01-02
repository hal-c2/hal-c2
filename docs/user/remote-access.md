# Remote access

Connect a phone, the terminal app, or another desktop app to HAL-C2 running on a different
machine. That machine must stay running and reachable while you work.

Commands marked `mix` run in a source checkout, in `apps/server-ex`, as `mise exec -- mix <task>`.
The MC file you [install](./install.md#command-line) has `pair`, `cluster` and `threads`
commands of its own, shown below.

## Pair over a LAN or private network

Use direct pairing when the other device can reach the host's network address.

An MC listens on its own loopback address only, so no other device reaches it until you
tell it which address to listen on. Start the MC with `HAL_C2_MC_HOST` set to the host's LAN or
tailnet address (`<private-ip>` below); `HAL_C2_MC_PORT` changes the port.

Then create a pairing link. In the desktop app, open **Settings › Connections**, choose
which machine the device pairs with, give the device a label, and choose **Create pairing
link**. From the command line, run, with the address a device can reach:

```bash
mix hal_c2.pair http://<private-ip>:<port>
hal-c2-service pair http://<private-ip>:<port>   # the installed MC file
```

Over SSH, `hal-c2-service pair` waits up to two minutes for an MC that is still starting, or
that the desktop app stopped to install an update, and then prints that MC's link.

In a terminal the command prints the link and a QR code of it. A script that captures its
output, as in `link=$(hal-c2-service pair)`, gets the link alone.

Scan the QR code on your phone or paste the pairing URL into the receiving app's
pairing field. A loopback address such as `127.0.0.1` reaches only the device opening
the link, so Settings shows no QR code for one.

An address typed without `https://` or `http://` is tried over HTTPS first, and over plain HTTP
only when nothing there speaks HTTPS. When the machine's certificate is not trusted on your
device, pairing stops without using the link. Write the address with `http://` to pair without
encryption.

An MC listening on every interface (`HAL_C2_MC_HOST=0.0.0.0`) puts this machine's network
address in a link made in Settings, passing over bridges for local containers and VMs.

When your machines are [clustered](#cluster-your-machines), **Settings ›
Connections** asks which machine the link is for. A phone reaches the whole
cluster through the machine it paired with, and loses it when that machine
sleeps, so pair it with one that stays on rather than the laptop you are sitting
at. **Create over Tailscale** publishes the chosen machine on your tailnet and
makes the link for that address. A phone's own camera can read the code too: it
opens a page on that machine that hands the link to the HAL-C2 app.

A phone can pair with several machines that are not clustered. Pairing a phone
that is already paired adds the new machine beside the first, and the phone
lists their threads together. Remove one under **Settings › Pairing**.

Pairing authorizes that device for future connections. Use a fresh one-time link
for each new device; you do not need the original token to reconnect. Links
created in Settings can only be copied from the client that created them while
its Connections page stays open. If you leave or reload that page, create
another link to share.

### Pair the desktop with a machine outside your cluster

To reach a machine you cannot or would rather not cluster with, paste a pairing link
from it under **Settings › Connections › Paired environments** in the desktop app and
choose **Pair**. That machine's projects and threads join the sidebar beside this
machine's, on a connection of their own, so a refused or offline machine does not
disconnect the others. Its credential goes into the system's keychain or keyring;
when that storage is unavailable, pairing fails and says so, and nothing is saved.
The same list shows each machine's state, with **Retry** for one that cannot
connect and **Remove** to forget it.

### Pair the terminal client and switch between machines

The terminal client starts on this machine's MC. To add another, open **Environments** from
the command palette or from Settings, then choose **Pair with a pairing link** and paste
the link, or **Pair with a host and code**. A host typed without `https://` or `http://` is
tried over HTTPS first. To start on another machine instead, pass its link when you launch
it: `mise run tui -- --url <pairing-link>`.

Choose an environment in the list to switch to it. The terminal client is connected to one
environment at a time, and stays on the current one when the other cannot be reached.
Text you had not sent waits in the environment you wrote it in until you close the client.
**Remove** forgets a machine's saved session; to use it again, pair with a new link.

To reach a machine you already paired at a new address, choose **Add an address for** that
machine in the list and paste a link from it. A link pasted anywhere else is refused when it
names a machine you already have at another address.

Once connected, the terminal client also learns the machine's other addresses. When you leave
the network you paired on, it connects again if one of the addresses it may use answers, and it
moves back to a nearer one when that answers. It uses a plain HTTP address on the local network
only if you paired over plain HTTP there; a machine paired over HTTPS, loopback or your tailnet
is not signed in to that way.

Plain HTTP on a local network cannot prove which machine answered. The terminal client asks for
the machine's id first, but someone on that network who takes over the address can copy the id
and receive your sign-in. On a network you do not trust, pair over HTTPS or your tailnet.

When the connection drops, the terminal client tries again by itself, waiting longer each
time, up to 30 seconds. Press `Ctrl+X` and then `c`, or pick **Retry now** from the command
palette, to try at once.

## Cluster your machines

Machines that run HAL-C2 can join one cluster. A client connected to any of them then
shows every machine's projects and threads in one sidebar, and threads can move between
them.

On a machine already in the cluster (or the first one), open **Settings › Cluster** in
the desktop app and make an invite. On the machine that joins, open the same page and
paste the link. In the terminal client the command palette has **Invite a machine to this
cluster** and **Join another machine's cluster…**. The link works once, for five minutes,
and the joining machine has to reach the address in it: a LAN or tailnet address, not a
loopback one. The invite's secret stays on the joining machine, which authenticates the
inviter before sending its encrypted description. Older MCs that use bearer admission cannot
join an MC with this protocol; update the joining machine first. From a command line:

```bash
hal-c2-service cluster invite        # prints the command to run on the machine that joins
hal-c2-service cluster join 'LINK'   # on that machine; keep the quotes, the link has an & in it
```

Machines of a cluster connect whatever HAL-C2 versions they run, but keep them on one
version: features that span machines, such as moving a thread, can fail between
versions. The Cluster page shows the version of each machine that runs another one, and
**Send this version to the other machines** (in the terminal client, the command palette
entry of that name) has each of them update to the version of the machine you are on,
which hands them its release. Removing a machine from the
Cluster page stops every member from admitting it, and its projects and threads leave
the sidebar.

Switching a machine off on the Cluster page hides it and its threads on every member but
keeps it listed, so switching it back on reconnects it without a new invite. In the terminal
client, choose the machine under **Machines of this cluster** on the Environments page, or
**Switch** it **off** or **on** from the command palette. A machine
that has not answered for five minutes is marked offline and tried only every few
minutes; the thread notice about it offers **Reconnect** to try at once, and after 20
seconds unavailable, **Disconnect** to switch it off. The machine the app runs on
cannot be disconnected from there.

### If a machine of the cluster is compromised

Remove it on the Cluster page of any other member, or with `hal-c2-service cluster
remove NAME` (its label or id). Every member then refuses its key, and no machine can use that key to pass as another
member. Removing it is not enough on its own: while it was a member it could run code on
every other member, so treat their keys and credentials as exposed too.

On each remaining machine:

1. Revoke its client sessions and unused pairing links under **Settings › Connections**,
   and pair your devices again.
2. Replace the provider keys and other secrets it holds, at each provider.
3. Give it a new cluster key: stop HAL-C2, delete `mc.pem` and `mc.key` from the
   `cluster` folder in its data directory (`~/.local/share/hal-c2/elixir/cluster` on
   Linux), and start it again. It makes a new key on start.

The other members still expect each machine's old key, so a machine with a new key no
longer connects to them. Join the cluster again: on one machine, remove the others, then
join each of them to it with a new invite.

### Settings that follow you

Settings about how you work are the same on every machine of a cluster: change one on any
machine and the others take it, including machines that were asleep, once they are back.
These are the default runtime and worktree modes, starting worktrees from origin, worktree
submodules and cleanup, how responses stream, sidebar settling, what happens to
usage-limited threads, the writing style and merge method for pull requests, price
overrides, and your keybindings. If two machines change the same setting while apart, the
later change wins.

Everything else stays on its machine: providers and their keys, usage limit sources,
projects, devices, storage, background activity, the environment icon, the theme, model
choices and plugin settings.

### Move a thread to another machine

Choose **Move to another machine** in a thread's menu or the command palette, then the
machine. The thread keeps its conversation, attachments and checkpoints, and continues in
that machine's checkout of the same repository; a thread working in a worktree gets a
worktree there. Changes in git submodules only come along when they are pushed and the
thread's branch has the new submodule commit. A note in the thread names the submodules that
had other changes at its last checkpoint, the end of its last turn, but not what you changed
in one after that. HAL-C2 asks which project to use when several fit, and tells you what
stays behind when none is the same repository.

A thread whose agent is working is stopped first, if you agree, and so are the tasks it
delegated. A thread that waits for a task it delegated moves once the task has ended and the
thread has its result: stop the task or wait for it. While it moves it says
where it is going and takes no messages. A move that is cut off leaves the thread where it
was; if the other machine had already started taking it, the thread stays read-only until
that machine is reachable again and says whether it has it. Once moved, the agent continues its own session
when the provider can carry it, and otherwise gets the conversation handed over as after a
[provider switch](./portable-handoffs.md). Running terminals stay on the machine the thread
left and are closed. Notifications from before the move open the thread where it lives now,
and so do links to it in the desktop app.

To copy a thread between machines that are not in one cluster, see
[Copying a thread to another machine](./thread-migration.md#copying-a-thread-to-another-machine).

### Let an agent read a thread on another machine

An agent can read the threads of every machine in its cluster, so you can mention or link one
in your message. The other machine has to be reachable while the agent reads it; if it isn't,
the agent is told which machine that is. It can only read there: to have an agent message or
change a thread, ask one on the thread's own machine.

### Dev servers on another machine

A thread on another machine runs its dev servers there. When you open one of its browser
tabs in your own browser from the desktop app, or a `localhost` link in its replies, the
machine you are connected to forwards that port, so the page opens on this machine's
`localhost`, on the same port when it is free here. Only a port one of the thread's browser
tabs has open is forwarded. The forward closes with the thread's last tab at that port, or
when the other machine stops answering.

This needs the desktop app connected to the machine it runs on, which reaches the rest of the
cluster for it. Connected straight to another machine, a `localhost` link opens as it is, on
your own machine.

### Open another machine's files here

When your client is connected to the HAL-C2 on the machine in front of you, opening a
file of a thread on another machine of the cluster (in an editor, in the file manager,
or from a path in a terminal) opens it with this machine's apps. HAL-C2 shows each other
machine as a folder, named after it, under
`~/.local/state/hal-c2/elixir/machines`, holding that machine's projects and worktrees at
their own paths. Saving there saves on the other machine, and nothing is started there.

This needs FUSE 3 on Linux (the `fuse3` package). macOS and Windows do not have it yet.
A machine that is offline keeps its folder, but what is read through it fails until the
machine is back. Only your user can open the folder. A client paired with a HAL-C2 on
another computer, or reaching one through an SSH port forward, still can't open its
files here.

### Balance new threads across machines

Load balancing is off by default. Once the cluster has two or more machines, turn it on
in **Settings › Connections › Load balancing** in the desktop app, or in the terminal client
by pressing `b` in its settings.
Each machine starts at **Normal**. Choose **Prefer** to favor it when it has CPU and
memory available, **Less often** to reduce its share, or **Manual only** to exclude
it from automatic selection. These are preferences, not fixed traffic percentages.
They are saved on the machine your client is connected to, so every client connected to
it balances the same way, and turning load balancing off keeps them.

When you send a new thread's first message, HAL-C2 starts it on the machine with the most
free CPU and memory among those that have a checkout of the project's repository and the
chosen provider signed in. A machine that is offline, nearly out of CPU or memory, or slow
to answer is passed over, and the thread starts where you picked when no other machine has
more room. Choosing a branch or worktree for the draft keeps it on that machine. Existing
threads stay where they are; [move one](#move-a-thread-to-another-machine) yourself.
Mobile keeps its manual environment selection.

### Tailscale HTTPS

Join both devices to the same tailnet. In the desktop app, choose **Create over
Tailscale** next to **Create pairing link** in **Settings › Connections**. From the command
line:

```bash
mix hal_c2.pair --tailscale
hal-c2-service pair --tailscale   # the installed MC file
```

The pairing link uses an address such as `https://machine.tailnet.ts.net/`. You get it once
your MC has answered at that address, so the MC must be running and the tailnet must have
[HTTPS certificates](https://login.tailscale.com/admin/dns) turned on. The first time can take
up to half a minute, while Tailscale fetches the machine's certificate; if it takes longer,
no link is made and you can try again a minute later.

On a machine where Tailscale runs with userspace networking, as in many containers, your MC
cannot open its own Tailscale address. You then get the link without that check, and opening
it the first time can take as long.

Some Tailscale installs, such as the macOS app, only publish an MC that listens on
loopback. When yours refuses the MC's address, start the MC with `HAL_C2_MC_HOST=127.0.0.1`,
or with `0.0.0.0` when devices on your network connect to it directly too.

The mapping created for it persists across restarts, and publishing a page
[over Tailscale](sites.md#who-can-open-the-link) creates the same one. Remove its
default-port mapping with:

```bash
tailscale serve --https=443 off
```

When something else held port 443, the mapping is on the MC's own port instead:
`tailscale serve --https=<port> off`, with the port shown in the link.

If that port is already in use, choose another with
`--tailscale-serve-port` (`pair --tailscale --tailscale-serve-port 8443`).

## Manage or revoke access

On the host, **Settings › Connections** lets authorized administrators create
pairing links and revoke client sessions. Revoking an unused link prevents new
pairings; revoke a device's session to remove its existing access. From the
command line:

```bash
mix hal_c2.auth session list
mix hal_c2.auth session revoke <session-id>
```

A session with an open connection stays listed after its access credential
expires.

Treat pairing URLs and authorization codes as passwords. Do not include them in
screenshots, logs, or bug reports.

For version warnings, follow [Updating HAL-C2](./updating.md).
