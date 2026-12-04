# Snap Shot

Captures the window you are working in with a global shortcut and attaches it
to the draft you are writing, or starts a draft in the current project. The
attachment carries the app name and window title and, where the desktop gives
it, the window's text and controls.

This package is bundled with every MC (it is in the MC's bundled list): there
is nothing to install, and it can be turned off but not removed. Capture
itself is done by the desktop app on the machine you are sitting at — it is
HAL-C2's native handler for this plugin's contributed global shortcut
(`contributes.globalShortcuts`, action `capture`) and its attach-to-draft
(`contributes.attachToDraft`). This package holds the switch, the shortcut
and the cues as plugin settings, its settings page (setup, the shortcut
recorder, the cues) and a small MC part that checks those settings and
publishes them for clients. The capture helpers under `native/`
(gnome-snap-shot, hyprland-snap-shot, kde-snap-shot) stay with the desktop
app that installs and runs them; they are part of its native handler, not
of this package.

Snap Shot was a core feature kept on by the `snapShot*` client settings. Its
manifest's migration takes them over: a user who had it on gets this plugin
on with exactly the two permissions the feature already exercised
(`globalShortcuts`, `drafts:attach`), and the old keys leave the settings
document. With the plugin listed but off, nothing is held and nothing
captures; captures already attached to drafts stay ordinary attachments.
An MC that predates this package lists no snapshot plugin: there the
desktop keeps Snap Shot in its own `snapShot*` settings and captures from
those, as before. Once it connects to an MC that lists the plugin, never
turned on, it moves those settings into the plugin and clears them. A
setting already saved on the plugin is kept, and capture saved off on the
plugin is not turned on.

User guide: [docs/user/snapshot.md](../../docs/user/snapshot.md). Behaviour:
[features/plugins/snapshot.feature](../../features/plugins/snapshot.feature),
[features/source-control/snap-shot.feature](../../features/source-control/snap-shot.feature).
