# Sources:
#   apps/server-ex/lib/hal_c2/plugins/kinds.ex (HalC2.Plugins.SpeechBackend)
#   apps/server-ex/lib/hal_c2/plugins.ex (speech_backends/0, transcribe/2)
#   apps/server-ex/lib/hal_c2/rpc.ex (speech.backends, speech.transcribe)
#   packages/contracts/src/plugin.ts (SPEECH_METHODS, SpeechBackendEntry)
#   packages/qml/HalC2/Bricks/Composer.qml (the composer.actions slot data: insertText)
#   features/composer/environment-dictation.feature (an environment transcribes only for a client that chose it)
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features plugins/speech-backends.feature
# against the parrot fixture (a speech backend that answers "run the tests").

Feature: Speech backends
  The composer asks an environment for "a speech backend": any plugin can
  provide one, the environment lists the ones running, and a finished
  recording goes to the one backend the user chose on that device — never
  to another. With no speech backend running the core works as it does
  without dictation: the list is empty and there is nothing to send audio to.

  Background:
    Given an MC with a plugins directory

  @mc
  Scenario: An environment with no speech backend lists none and refuses a recording
    When a client asks the environment for its speech backends
    Then no speech backend is listed
    When a client sends a recording to the backend "parrot"
    Then the client is told the backend is not running

  @mc
  Scenario: A running speech backend is listed with the languages it names
    Given the speech backend "parrot" is running
    When a client asks the environment for its speech backends
    Then "parrot" is listed with the languages "en" and "de"

  @mc
  Scenario: A recording sent to the chosen backend returns its transcript
    Given the speech backend "parrot" is running
    When a client sends a recording to the backend "parrot"
    Then the client gets the transcript "run the tests"

  @mc
  Scenario: A recording is never sent to a backend the user did not name
    Given the speech backend "parrot" is running
    When a client sends a recording to the backend "other"
    Then the client is told the backend is not running
    And "parrot" never saw the recording

  @mc
  Scenario: A backend that cannot transcribe answers why, and nothing falls back
    Given the speech backend "parrot" is running
    When a client sends a recording in the language "xx" to the backend "parrot"
    Then the client is told why: "Parrot cannot transcribe xx."

  @mc
  Scenario: Turning the backend off takes it out of the list
    Given the speech backend "parrot" is running
    When the user disables "parrot"
    And a client asks the environment for its speech backends
    Then no speech backend is listed

  # A contribution beside the composer gets `insertText` in its slot data and
  # nothing else of the draft: it can put dictated words where the cursor is,
  # and can neither read the draft nor send it. The QML runners do not run
  # this file yet.
  @backlog @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: A plugin beside the composer can put text in the draft and cannot send it
    Given a plugin contributes a control beside the composer
    When the control puts "run the tests" in the draft
    Then the draft reads "run the tests"
    And nothing is sent to the agent
