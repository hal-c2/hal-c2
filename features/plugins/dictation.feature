# Sources:
#   https://github.com/pingdotgg/t3code/pull/35700
#   https://github.com/pingdotgg/t3code/pull/34101
#   plugins/dictation/plugin.json (the settings, the composer.actions slot)
#   plugins/dictation/mc/dictation.ex (the speech backend: the transcription program, the recording's life)
#   plugins/dictation/ui/DictationButton.ljos (the composer's microphone and its LocalTranscriber helper)
#   apps/server-ex/priv/bundled-plugins.txt (dictation ships with every MC)
#   docs/user/dictation.md
#   features/mobile/voice-input.feature (dictating into the draft, on the phone itself)
#   features/composer/environment-dictation.feature (dictating to an environment)
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features plugins/dictation.feature
# against a fake transcription program (a script that prints a fixed
# transcript); no speech model is downloaded or run.

@plugin-dictation
Feature: Dictation
  Voice input is the dictation plugin: this machine transcribes recordings
  devices send it with a program the user names, and each device's composer
  gets a microphone that records with a helper on that device and puts the
  words in the draft. Dictation was always a choice on each device, so the
  plugin is off until it is turned on; with it off or absent, the composer
  has no microphone and the environment lists no speech backend of its own.

  Background:
    Given an MC with a plugins directory

  @mc
  Scenario: Dictation ships with the MC and starts off
    Given the MC ships the dictation package
    When the MC starts
    Then "dictation" is listed as bundled
    And "dictation" stays disabled

  @mc
  Scenario: A recording sent to this machine is transcribed by its program and not kept
    Given dictation is running with a fake transcription program
    When a client sends a recording to the backend "dictation"
    Then the client gets the transcript "run the tests"
    And no recording is kept in the dictation plugin's data

  @mc
  Scenario: With no transcription program this machine says it cannot transcribe
    Given dictation is running with no transcription program
    When a client sends a recording to the backend "dictation"
    Then the client is told why: "no transcription program"

  @mc
  Scenario: A transcription program that cannot run is refused as a setting
    Given dictation is running with a fake transcription program
    When the user sets the transcription program to "/nowhere/whisper"
    Then the save is refused saying it is not a program this machine can run

  @mc
  Scenario: Dictation names the language it was set to
    Given dictation is running with a fake transcription program
    And its language is "de"
    When a client asks the environment for its speech backends
    Then "dictation" is listed with the language "de"

  # The microphone is shared QML over the desktop's and phone's
  # LocalTranscriber; neither runner runs this file yet. The helper it
  # drives is proven by apps/desktop/shell/tests/local_transcriber.rs.
  @backlog @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: The composer offers a microphone only with the plugin on and a helper named
    Given dictation is on with a recording helper for devices
    When the user opens the composer
    Then the composer offers a microphone
    When the user turns dictation off
    Then the composer offers no microphone

  @backlog @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: Dictated words land in the draft and are never sent by dictation
    Given dictation is on with a recording helper for devices
    When the user dictates "run the tests"
    Then the draft reads "run the tests"
    And nothing is sent to the agent

  # The terminal client has no microphone and no LocalTranscriber; dictation
  # there waits on a recording path of its own.
  @backlog @tui
  Scenario: The terminal composer offers no dictation
    Given dictation is on with a recording helper for devices
    When the user opens the composer in the terminal client
    Then the composer offers no microphone

  # Upstream #34101: removing filler words joined paragraphs even when there were no fillers.
  @backlog @mc @plugin-dictation @priority-low
  Scenario: Removing filler words keeps paragraphs
    Given removing filler words is on
    When a transcript reads "First paragraph." and then "Second paragraph." after a blank line
    Then the text keeps the blank line between them

  # Upstream #35700: a C# dictionary term no longer rewrites standalone letters.
  @backlog @mc @priority-low
  Scenario: A dictionary entry for C# leaves a lone letter alone
    Given the speech dictionary contains "C#"
    When the user dictates "type c here"
    Then the standalone "c" stays "c"
