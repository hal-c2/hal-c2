# The phone's Android side

`src/io/github/halc2/mobile/` is the Qt phone's Java, carried
unchanged: `Push.java` renders the push inbox's effects as system
notifications and asks the UnifiedPush distributor for an
endpoint, `PushReceiver.java` and `DismissReceiver.java` are its
broadcast receivers. They call the Rust inbox through the JNI
entries `PushReceiver.receive`, `PushReceiver.endpoint` and
`DismissReceiver.dismiss`, whose Rust halves are
`apps/mobile-ljos/src/push_receiver.rs`.

The package `mise run mobile-ljos:android` builds is Ljós's
template (`ljos android`) with the app's library, id, label and
permissions, and nothing of this directory yet. What waits for
Ljós to take an app's own Java, manifest entries and resources
(hal-c2/ljos-ui#967):

- these sources, the receivers in the manifest, and the JNI shims
  that bind them (written with the slot), and with them the
  UnifiedPush flow;
- the `hal-c2://pair` link filter, which opens a pairing link
  from outside the app on the pairing screen;
- the launcher icons (the template's are Ljós's);
- a release-signed package and `release:mobile`, with the signing
  decision in hal-c2/hal-c2#1632.

The manifest already asks for `POST_NOTIFICATIONS` (API 33+,
`[package.metadata.ljos.android]` in `Cargo.toml`); asking the
user is the Android PushSystem's `request_permission`, which
`Notifications` already goes through — no other place asks.
