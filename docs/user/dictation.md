# Dictation

Dictation is a plugin that ships with HAL-C2. Turn it on in **Settings →
Plugins** — it is off until you do, and turning it on never records
anything. With it off, the composer has no microphone.

Dictation only ever edits your draft: the words land where your cursor was,
for you to review and send yourself, and recording starts only when you
press the microphone.

## Speak instead of typing

In **Settings → Plugins → Dictation**, name a **Recording helper on each
device**: a program on the device that records from its microphone and
transcribes what it heard (for example a whisper.cpp or Parakeet recorder
speaking the helper protocol in the plugin's README). The composer then
shows a microphone beside it. Press it to record, press it again to finish,
or **Cancel** to discard the recording and keep your draft. Recordings can
be up to five minutes long. With no helper named, no microphone is offered.

On supported iPhones with iOS 26 or later, transcription can run on the
phone itself. The first use may download Apple's speech model and needs a
network connection; later transcription works offline for that language.
Canceling, leaving the screen, or an audio interruption discards the
recording and preserves your existing draft. While recording, the screen
stays awake; it can sleep normally once recording stops. HAL-C2 deletes the
temporary audio after transcription or cancellation; only the message text
is sent when you submit.

## One of your machines transcribes

A machine can also transcribe recordings other devices send it. Name a
**Transcription program on this machine** — it is run with a recording's
file and must print the transcript and nothing else — and the machine lists
itself as a speech backend. A device sends recordings to a machine only
after you choose that machine for that device; pairing, a microphone
permission or a saved model never sends audio by themselves, and a
recording is never quietly sent somewhere else when the chosen machine is
gone or fails. Any plugin can provide a speech backend this way; Dictation
is the one that ships with HAL-C2.
