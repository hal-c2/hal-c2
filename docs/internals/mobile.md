# Mobile client

`apps/mobile` is the client for phones, tablets and laptops on Android. How to build and run it
is in its [README](../../apps/mobile/README.md). This page records why it is shaped the way it
is.

## The desktop's shell with a phone root

It is not a second client. The phone runs the desktop's Rust shell, its controllers and its MC
client as they are, over the same bricks, and adds one QML module,
[`HalC2.Mobile`](../../packages/qml/HalC2/Mobile), with a root of its own and the few controllers
only a phone has (pairing, the scanner, push). That is what `@shared` in `features/` means: a
behaviour fixed in a brick or a controller is fixed on both.

So a brick must not learn about phones. Where this client needs a brick to behave differently,
the brick gets a property that defaults to what the desktop does (`ShellWindow.firstRunGate`,
`Sidebar.touchRows`), and the root sets it. The same holds for controllers (the drafts' landing
on a draft, the terminals' single screen), which the phone's `mobileLayout` sets from the layout
in use.

## One root, two layouts

The root, `MobileShell.qml`, shows the pairing screen until there is an environment (and again
when a paired device asks to pair with another), and otherwise one of two layouts of the same
bricks. Where the window has room it is the desktop's own,
[`DefaultLayout`](../../packages/qml/HalC2/Bricks/DefaultLayout.qml), so a tablet or a laptop gets
the desktop client and not a stretched phone. Below that it is the phone layout: one screen at a
time, a back bar, and menus as a sheet.

Room is the window's size, never the device's kind: a window is resized freely on a laptop, split
on a tablet, and changes when a foldable opens. The desktop's layout needs 736 by 480
density-independent pixels. 736 is its thread list beside its thread (256 and 480); under that
width the list is cut off, on the desktop as well, so Android's medium width class (from 600) is
too early. 480 is Android's compact height class, which keeps a phone on its side in the phone
layout. The height is taken with the on-screen keyboard down, or typing on a short tablet would
swap the layout under the user. A turned phone hears its width before its height, so `roomy` is a
delayed binding; otherwise the layout flips for the moment the window is square and rebuilds the
screen under the user.

Both layouts read the same `route` and the same controllers, and a brick hands what it holds to
its controller when it goes (`Composer` flushes its text), so the window changes layout mid-thread
without losing its place. What the phone layout turns off of the desktop's window follows the
layout in use rather than being set once: the first-run wizard, popup menus at the pointer,
landing on a draft, and the terminal drawer. Plugin pages are the desktop's `ShellTabs` and
`PluginPages` in both: in the phone layout the tabs head every screen but settings, and a page
covers the screens rather than replacing them, so going back to Threads finds the thread or list
where it was. The wizard has no phone form, so in the phone layout a device paired with an MC that has no projects says where projects are added; the home screen's
Add project takes a folder path on the environment's machine (`project.add` with `onEnvironment`,
which the MC checks) but there is no folder browser or clone form. Two things do not follow the
layout:

- `Sidebar.touchRows` is on in both. A tablet's list is under a finger too, and a row so marked
  still lets a mouse arrange it by dragging.
- The connection notice is the root's in both, above the layout and inside the system's insets,
  which the window's own notice knows nothing of.

The environment, the way to pair with another in its place and the way to forget it are a
settings section, `PairingSettings`, listed only where `pairing` is published. Settings open only
once the MC has answered, so the root offers the same way out beside the connection notice while
the connection is down: an environment that never comes back can still be forgotten.

## No host, so the phone pairs itself

The desktop launches its own MC. A phone runs neither an MC nor a launcher, so
[`pairing`](../../apps/mobile/src/pairing.rs) does the attach: it spends a pairing link's
token on a session, keeps that session in the app's private storage (`pairing.json`), and opens
the shell's connection with it. The exchange itself is the desktop's `connection.pair`.

Several environments are the desktop's model, not a second one. The first environment the phone
pairs with is the shell's own connection. Every other one is handed to the desktop's saved
environments, which keep it in the catalog, give it a connection of its own, and fold its `shell`
shape into the shell's lists, as the desktop does for machines paired beside its own MC. So each
environment costs one connection and the desktop's traffic, no more. `pairing` still spends the
link itself, because a link from outside the app must never be spent unasked (below), and then
decides where the session goes: the shell's own again when it is the same environment, beside it
when it is another.

The shell's connection carries everything that names no environment, so the phone always has one
while it has any environment. Forgetting the shell's own environment puts the first one paired
beside it in its place: its session moves to `pairing.json`, it leaves the catalog, and the
remaining ones connect again, because opening another origin empties the shell's rows, theirs
included.

### Three ways to a pairing link, and who is trusted

A pairing link reaches the pairing screen in three ways, and all three end in the same
`pairing.pair`:

- **Typed or pasted.** The user wrote it, so it is read leniently (`read_link` in
  [`mc/src/pairing.rs`](../../apps/desktop/mc/src/pairing.rs)): an address without a scheme
  is tried over HTTPS and then HTTP.
- **Scanned in the app** ([`scanner`](../../apps/mobile/src/scanner.rs)). The user opened the
  camera on the pairing screen and pointed it at a code, so a pairing code is paired with at once.
- **A link that opens the app.** A phone's own camera app opens the QR code's `https` address in a
  browser, where the MC's `/pair` page offers `hal-c2://pair?pairingUrl=<the link>`, the one address
  the manifest answers to.

The third is the one nobody vouches for. Any web page, message or printed code can hold a
`hal-c2://pair` link, and following it takes one tap in another app. If it paired, that tap would
sign the device into a stranger's environment, whose threads would sit in the user's list beside
their own and take what they type. So a link from outside is only ever shown: it fills the pairing
screen's field, the address it leads to is said in words (`pairing.offered`), a paired device is
told it would add an environment beside the one it has, and nothing is sent anywhere until the
user presses Pair. A link that is not a pairing link changes nothing and says so.

What was scanned or handed over is read by `read_invitation`, which is stricter than `read_link`
because nobody chose the text: the scheme must be written and be `http` or `https`, the address may
carry no user name (`https://your-mac@elsewhere/…`), the app's own link holds exactly one
`pairingUrl`, decoded once, that is not itself an app link, and the address shown has its host in
ASCII. The address said is taken from the same parse the exchange then uses. Anything new that
accepts a link from outside the user's hands goes through it.

The activity must be `singleTask`: with `singleTop`, an app that starts the link without asking for
a new task gets a second activity inside its own task. The link filter waits for Ljós to take an
app's own manifest entries (hal-c2/ljos-ui#967); `apps/mobile/android/AndroidManifest.qt.xml`
is the Qt package's manifest, kept as the list of entries to carry over.

## A development build must be told its home

On a phone the app's files are its private storage. The same binary built for a desktop, to work
on the layout, would resolve the HAL-C2 home the installed desktop app uses and write its window
state, drafts and session there. It refuses to start without `--home-dir` instead; `mise run
mobile` passes the checkout's `.hal-c2/mobile`.

## The terminal under a finger

The phone layout shows a thread's terminals one at a time on a screen of their own
(`TerminalScreen.qml`), not the desktop's drawer. A finger is the screen's to read: the engine's
item takes a drag for a selection, so the screen turns a drag into wheel events and a long press
into the mouse events of a word selection (`TerminalEvents`). Typed keys pass through
[`mobileTerminal`](../../apps/mobile/src/mobile_terminal.rs), which applies the key row's held
modifier. A foldable that really crosses into the desktop layout rebuilds the terminal, in the
drawer.

A user's own shell (`<config>/shell.qml`) loads on Android too. App Store guideline 2.5.2 forbids an
app running code it did not ship, so an iOS build has to compile that path out rather than leave it
unreachable.
