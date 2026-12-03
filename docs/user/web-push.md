# Web push

The web-push plugin carries an MC's alerts to your phones. The MC itself decides
that a thread needs you — an agent finished, failed, or is waiting on an approval
or a question — and this plugin delivers that alert to every phone registered for
push, encrypted for that phone, through the UnifiedPush distributor you picked on
it. No HAL-C2-hosted service carries an alert, and the distributor cannot read
what it carries.

Turning alerts on and off, the lock-screen activity card, muting a thread and
quiet hours are all set on the phone: see
[Phone notifications](mobile-notifications.md). The phone registers those choices
with its MC, and this plugin honours them as it delivers — a muted thread stays
quiet wherever it moves, and an alert that comes due in quiet hours is held and
sent when they end.

## Turn it on

Put the `web-push` folder in the MC's `plugins` directory (it ships with HAL-C2),
then turn **Web push** on in **Settings → Plugins** for that machine and accept
what it asks for: reading the phones registered for push so it can deliver to
them. Phones that registered before you turned it on start receiving alerts as
soon as it runs — a registration belongs to the MC, not to the plugin. Turn the
plugin off and alerts go nowhere outside the connected apps; their own in-app
and system notifications are unaffected.

## Send alerts through a flow

The plugin ships an **Alerts to phones** flow: the MC's **Agent alert** trigger
into its **Push to phones** node. It starts off. Turn it on to route alerts
through the flow — add a step beside the phones, for instance — and edit it like
any flow. An alert that reaches the phones both directly and through the flow is
sent to each phone once.
