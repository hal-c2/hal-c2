# Web push

Carries the MC's alerts to the phones registered for push. The MC decides that a
thread needs you — an agent finished, failed, or is waiting on an approval or a
question — and hands the alert out; this plugin is the notification channel that
delivers it to each registered phone, WebPush-encrypted (RFC 8291) for that
phone, through the UnifiedPush distributor its owner picked (ntfy, NextPush, one
you run). No HAL-C2-hosted service carries an alert.

A phone registers with the MC it is paired with, as before; this plugin reads the
registrations through the host (the `push:deliver` permission) and honours what
each phone registered with: its muted threads, its quiet hours (alerts held until
they end, kept across restarts in the plugin's own data, approvals and questions
through if it allows), and whether it follows the live activity card. An endpoint
that answers 404 or 410 loses its registration.

The plugin also ships a **notify node** (`web-push.notify`) and an **Alerts to
phones** flow (`trigger.alert` → notify). Turn the flow on to route alerts through
it — filter, add a step, fan out to another channel beside the phones. An alert
that arrives both as a channel notification and through the flow is sent to each
phone once.

Other channels worth having (ntfy as a direct topic, a Slack DM, email) are
plugins of the same kind on the same alert; they are tracked as issues rather
than built here. What the phone does with an alert is in
[docs/user/mobile-notifications.md](../../docs/user/mobile-notifications.md); this
plugin is documented for users in [docs/user/web-push.md](../../docs/user/web-push.md),
and its behaviour is ledgered in `features/plugins/web-push.feature`.
