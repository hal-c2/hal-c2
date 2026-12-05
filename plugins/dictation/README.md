# Dictation

Voice input for the composer, as a bundled MC plugin. It does two things,
each with a program you name — the plugin ships no speech model of its own:

- **This machine as a speech backend.** A device that chose this environment
  under Voice sends a finished recording (`speech.transcribe`); the plugin
  runs your **Transcription program on this machine** with the recording's
  file as its last argument and answers with what it prints. Any program
  with that shape works — a `whisper.cpp` or Parakeet wrapper, say:
  one audio file in, the transcript (and nothing else) on stdout, exit 0.
  `{language}` in its arguments is replaced by the recording's language
  where that is a language tag (such as `en` or `de-DE`); anything else is
  dropped and the plugin's own Language setting stands instead.
  The recording exists only for the run and is deleted with it.
- **A microphone in the composer.** The **Recording helper on each device**
  is run by the desktop's and phone's `LocalTranscriber` when the user
  presses the microphone beside the composer. The helper records from that
  device's microphone itself and speaks its line protocol: JSON status
  lines on stdout (`{"type":"status","phase":"recording"}` …), `stop` on
  stdin when the user finishes, then the transcript as
  `{"type":"transcript","text":"…"}`. See
  `apps/desktop-ljos/shell/src/local_transcriber/machine.rs` for the lines.
  The transcript is put in the draft at the cursor; dictation never sends.

Dictation is off until you turn the plugin on, as it always was a choice on
each device: turning it on never records anything. With the plugin off or
absent the composer has no microphone. How to use it is in
[docs/user/dictation.md](../../docs/user/dictation.md); what it does,
scenario by scenario, is in
[features/plugins/dictation.feature](../../features/plugins/dictation.feature),
and the generic backend it stands on in
[features/plugins/speech-backends.feature](../../features/plugins/speech-backends.feature).

It is an ordinary MC plugin package: copy the folder into an MC's `plugins`
folder to install it there, where it takes the bundled one's place.
