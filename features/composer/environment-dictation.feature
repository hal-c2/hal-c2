# Sources:
#   https://github.com/pingdotgg/t3code/pull/39157
#   https://github.com/pingdotgg/t3code/pull/38224
#   https://github.com/pingdotgg/t3code/pull/39552
#   https://github.com/pingdotgg/t3code/pull/33336
#   https://github.com/pingdotgg/t3code/pull/34380
#   https://github.com/pingdotgg/t3code/pull/32648
#   https://github.com/pingdotgg/t3code/pull/32376
#   https://github.com/pingdotgg/t3code/pull/35761
#   https://github.com/pingdotgg/t3code/pull/32960
#   https://github.com/pingdotgg/t3code/pull/31780
#   https://github.com/pingdotgg/t3code/pull/36912
#   https://github.com/pingdotgg/t3code/pull/30625
#   https://github.com/pingdotgg/t3code/pull/30623
#   https://github.com/pingdotgg/t3code/pull/30624
#   https://github.com/pingdotgg/t3code/pull/31059
#   https://github.com/pingdotgg/t3code/pull/32045
#   https://github.com/pingdotgg/t3code/pull/32197
#   https://github.com/pingdotgg/t3code/pull/32035
#   https://github.com/pingdotgg/t3code/pull/34096
#   mobile/voice-input.feature (dictating on the phone itself, and to a cloud provider)
#   https://github.com/pingdotgg/t3code/pull/31956
#   https://github.com/pingdotgg/t3code/pull/33140
# #30625 builds on #14882 by UtkarshUsername (native inference and model discovery).
# Dictation is the dictation plugin's (@plugin-dictation): an environment
# transcribes through a speech backend plugin (features/plugins/speech-backends.feature);
# the core works with no backend running and offers no dictation then.
#   https://github.com/pingdotgg/t3code/pull/35467
#   https://github.com/pingdotgg/t3code/pull/35489
#   https://github.com/pingdotgg/t3code/pull/32682
#   https://github.com/pingdotgg/t3code/pull/33624

@priority-low @plugin-dictation
Feature: Dictating to an environment
  An environment can transcribe speech on its own machine. A device sends it audio only after the
  user chose that environment on that device; pairing, a microphone permission or a saved model
  never does.

  # Upstream #30625: an environment gets its own transcription engine, run by a bounded, cancellable
  # worker; only clients allowed to operate the environment may use it.
  @backlog @mc
  Scenario: An environment transcribes a recording for a client that may operate it
    Given the environment "Build box" has a transcription model installed
    When a client that may operate "Build box" sends it a finished recording
    Then "Build box" returns the transcript
    And a client that may only read "Build box" is refused

  # Upstream #30625: streaming audio is transcribed as it arrives.
  @backlog @mc
  Scenario: An environment transcribes audio while it is still being recorded
    Given the environment "Build box" has a streaming transcription model installed
    When a client streams a recording to "Build box"
    Then "Build box" returns the text as it is recognised
    And cancelling the stream stops the transcription and keeps nothing of it

  # Upstream #34380: a machine too slow to transcribe during the recording had no way to do it afterwards.
  @backlog @desktop
  Scenario: Transcribing while the user speaks can be turned off
    Given the chosen transcription model can transcribe while the user speaks
    Then doing so is on until the user turns it off in the voice settings
    When the user turns it off and dictates
    Then the recording is transcribed with the same model only once the user stops
    And with a model that cannot transcribe while the user speaks the setting cannot be changed, and says why

  # Upstream #30625: models are pinned by digest; changing models needs settings-write access.
  @backlog @mc
  Scenario: Installing a transcription model checks it and needs settings access
    When a client that may change the settings of "Build box" installs a transcription model
    Then "Build box" downloads it and checks it against its pinned digest
    And a download that does not match is discarded
    And a client that may not change the settings of "Build box" cannot install or switch models

  # Upstream #30625: one speech operation runs at a time; a model download takes the slot.
  @backlog @mc
  Scenario: A recording sent while the environment is busy transcribing says so
    Given "Build box" is downloading a transcription model
    When a client sends "Build box" a recording
    Then the client is told "Build box" is busy

  # Upstream #30625: an automatic GPU choice that fails retries once on the same machine's CPU.
  @backlog @mc
  Scenario: A failed GPU transcription is retried once on the same machine
    Given "Build box" picked its GPU for transcription by itself
    When the GPU fails while transcribing a recording
    Then the recording is transcribed again on the CPU of "Build box"
    And the recording is never sent to another environment

  # Upstream #30625: cleaning up a transcript takes text, never audio.
  @backlog @mc
  Scenario: Cleaning up a transcript sends the environment only its text
    When a client asks "Build box" to clean up a transcript
    Then only the transcript's text is sent

  # Upstream #30623: Settings → Voice starts off on a new device; only naming an environment
  # authorises audio from it.
  @backlog @desktop @priority-high
  Scenario: The desktop sends no audio until the user picks an environment for it
    Given the desktop is paired with "Build box" and has not chosen where to transcribe
    When the user chooses "Build box" under Voice in the settings
    Then dictation in the composer sends its recording to "Build box"

  # Upstream #32197: on a fresh desktop the composer hid its microphone and the dictation shortcut
  # did nothing.
  @backlog @desktop @priority-high
  Scenario Outline: Dictating before choosing where to transcribe opens the choice
    Given the desktop has not chosen where to transcribe
    When the user <starts>
    Then the choice of where to transcribe opens
    And no recording is started and no audio is sent

    Examples:
      | starts                                 |
      | presses the composer's microphone      |
      | uses the dictation keyboard shortcut   |

  # Upstream #32197: choosing Off is an answer, and the editors never leave a draft to suggest setup.
  @backlog @desktop
  Scenario: A desktop that turned dictation off is not asked to set it up
    Given the user chose Off under Voice in the settings
    When the user presses the composer's microphone
    Then the user is not asked where to transcribe
    And dictating into a review comment never leaves the comment to suggest setup

  # Upstream #32648: macOS does not report a letter let go while Command is held, so a held
  # dictation shortcut kept recording after the user let go.
  @backlog @desktop @priority-high
  Scenario Outline: Letting go of <key> ends a recording held with the dictation shortcut
    Given the dictation shortcut is mod+shift+d and records while it is held
    And the user is holding it
    When the user lets go of <key>
    Then the recording stops and is transcribed
    And letting go of a key that is not part of the shortcut does not stop it

    Examples:
      | key   |
      | d     |
      | shift |
      | mod   |

  # Upstream #32376: after PipeWire or PulseAudio restarted, voice input found no microphone until
  # the whole app was restarted.
  @backlog @desktop
  Scenario Outline: The microphone works again after Linux's sound service restarts
    Given the desktop is open on Linux and its microphone has worked
    And the sound service restarted
    When the user <records>
    Then the microphone records without restarting the app
    But a microphone the user denied still says it was denied

    Examples:
      | records                                |
      | dictates in the composer               |
      | tests the microphone in Settings       |

  # Upstream #32035: first-run setup offered an English-only model to someone dictating in German.
  @backlog @desktop
  Scenario Outline: First-run setup recommends a model for the dictation language
    Given the desktop dictates to "Build box", which has no transcription model
    And the Voice language is <language>
    When the user sets up dictation
    Then <offer>

    Examples:
      | language                                     | offer                                                         |
      | German                                       | a model that transcribes German is recommended                |
      | Auto-detect, with the system set to German   | a model that transcribes German is recommended                |
      | a language no listed model transcribes       | the user is sent to Voice settings and nothing is downloaded  |

  # Upstream #32035: a model that names German "de-DE" refused "de".
  @backlog @mc
  Scenario: An environment transcribes in the language spelling its model expects
    Given "Build box" has a model that lists German as "de-DE"
    When a client dictates to "Build box" in German
    Then the recording is transcribed in German

  # Upstream #30623: going offline never picks another host.
  @backlog @desktop @mobile @priority-high
  Scenario: Dictation does not move to another environment when the chosen one is gone
    Given this device dictates to "Build box"
    And "Mac mini" can transcribe too
    When "Build box" disconnects
    Then dictation on this device is unavailable and says "Build box" cannot be reached
    And no recording is sent to "Mac mini"

  # Upstream #30623: revoking or changing the choice discards what is pending, even if the same
  # environment is chosen again.
  # Upstream #31059: the phone discards it the same way.
  @backlog @desktop @mobile
  Scenario Outline: <Change> the dictation environment drops what was waiting to go
    Given this device dictates to "Build box"
    And a recording is waiting to be retried
    When the user <changes> under Voice in the settings
    Then the waiting recording is discarded and never sent

    Examples:
      | Change      | changes                                               |
      | Turning off | turns dictation to an environment off                 |
      | Changing    | chooses "Mac mini"                                    |
      | Re-choosing | switches to the phone, then chooses "Build box" again |

  # Upstream #30623: cleanup is its own choice, off by default, and names where the text goes.
  @backlog @desktop @mobile
  Scenario: Cleaning up dictated text is a separate choice that names its recipient
    Given this device dictates to "Build box"
    Then cleaning up dictated text is off
    When the user turns cleanup on
    Then the settings say the transcript's text goes to "Build box"
    And a transcript the environment cannot clean up is kept as it was said

  # Upstream #30623: the inline comment and review editors use the same choice as the composer.
  @backlog @desktop
  Scenario Outline: Dictating into <editor> goes where the composer's dictation goes
    Given this device dictates to "Build box"
    When the user dictates into <editor>
    Then the recording is sent to "Build box"

    Examples:
      | editor               |
      | an inline comment    |
      | a review comment     |
      | a preview annotation |

  # Upstream #30624: the annotation editor lives inside someone else's page; the page itself
  # never gets the microphone or the connection to the environment.
  @backlog @desktop
  Scenario: A page being annotated never reaches the microphone
    Given the user is annotating a page in the preview
    Then the annotation editor offers dictation only when this device has chosen an environment
    And the page cannot start a recording or read what is transcribed

  # Upstream #31059: the phone keeps "This device" as the default; the confirmation names the host.
  @backlog @mobile @priority-high
  Scenario: The phone dictates to an environment only after the user confirms it
    Given the phone cannot transcribe on the device
    And the phone is paired with "Build box"
    When the user chooses "Build box" under Voice in the settings
    Then the user is asked to confirm that recordings go to "Build box"
    When the user confirms
    Then each finished recording is sent to "Build box" over its connection
    And another phone paired with "Build box" still transcribes where it chose

  # Upstream #31059: picking an environment did not check it had a model, so the first recording failed.
  @backlog @mobile
  Scenario: An environment with no transcription model says so before it is chosen
    Given "Build box" has no transcription model installed
    When the user opens Voice in the settings
    Then the row for "Build box" says it has no model installed

  # Upstream #31059: the chosen environment's model opens its full catalog.
  @backlog @mobile
  Scenario: The phone downloads or switches the chosen environment's model
    Given this phone dictates to "Build box"
    When the user opens the transcription model of "Build box"
    Then the user can search its models by accuracy, speed, languages and size
    And download one, following its progress or cancelling it
    And make an installed one the model "Build box" uses

  # Upstream #39157: cancelling a download could still switch dictation to the cancelled model.
  @backlog @mc @desktop @mobile
  Scenario: Cancelling a model's download keeps the model in use
    Given "Build box" transcribes with the installed model "Parakeet"
    And the user is downloading the model "Voxtral" on "Build box"
    When the user cancels the download
    Then "Build box" still transcribes with "Parakeet"
    And "Voxtral" can be downloaded again

  # Upstream #32045: finding the smallest, fastest or most accurate model meant reading the list.
  @backlog @desktop
  Scenario Outline: The desktop sorts an environment's transcription models by <order>
    Given this desktop dictates to "Build box"
    When the user sorts the models of "Build box" by <order>
    Then <first> is listed first
    And models with no benchmark are listed last
    And the model "Build box" uses does not change

    Examples:
      | order                         | first                                    |
      | download size                 | the smallest model                       |
      | speed                         | the fastest model                        |
      | accuracy in German            | the model with the lowest German errors  |

  # Upstream #33336: the same five models were recommended whatever language the user spoke and wherever
  # the environment transcribed.
  @backlog @desktop
  Scenario: Transcription models are recommended for the user's languages
    Given "Build box" transcribes on its CPU
    When the user looks at the transcription models of "Build box" for English and German
    Then up to three are suggested: a Recommended one, a Faster one and a More accurate one
    And each has been measured in both English and German
    And their speeds are compared as on a CPU
    And first-run setup suggests the same Recommended model
    But with all languages shown nothing is recommended

  # Upstream #32045: "Downloaded only" combines with search and the language filter, and keeps the
  # transcript of a model test.
  @backlog @desktop @priority-low
  Scenario: Showing only downloaded models keeps the model test's transcript
    Given the user tested a model and its transcript is shown
    When the user shows only downloaded models that match "nemo"
    Then only downloaded models whose name matches "nemo" are listed
    And the test's transcript is still shown

  # Upstream #31059
  @backlog @mobile
  Scenario: A phone that may not change an environment's settings sees its models read only
    Given this phone dictates to "Build box" but may not change its settings
    When the user opens the transcription model of "Build box"
    Then the models are listed without a way to download or switch them

  # Upstream #31956: the reference speed was always the GPU one, even on an environment that transcribes on its CPU.
  @backlog @mc @desktop
  Scenario Outline: A model's reference speed matches where the environment transcribes
    Given "Build box" transcribes on its <hardware>
    When the user looks at the transcription models of "Build box"
    Then each model shows its reference speed on a <hardware>
    And a model with no result for a <hardware> says it is not benchmarked

    Examples:
      | hardware |
      | CPU      |
      | GPU      |
  # Upstream #34096: every app with local speech-to-text downloaded its own copy of the same
  # models; a copy already on the machine that matches the catalog is linked instead.
  @backlog @mc
  Scenario: Installing a transcription model reuses a matching copy already on the machine
    Given another app already downloaded the same model file on the environment's machine
    When the user installs that transcription model on the environment
    Then the environment uses that copy instead of downloading it again
    And a file whose size and checksum do not match the catalog is never used

  # Upstream #34096
  @backlog @mc @desktop
  Scenario: The user points the environment at model files already on disk
    Given a folder on the environment's machine holds downloaded transcription models
    When the user gives that folder in the voice settings
    Then every catalog model found in it is installed without a download
  # Upstream #33140: desktop microphone selection is an ordered preference list seeded from the old
  # single-microphone setting; unplugged devices fall through and newly seen ones append below
  # System default.
  @backlog @desktop
  Scenario: Dictation uses the first connected microphone in the user's ordered list
    Given the user ordered "Desk Mic" above "Built-in Mic" in Voice settings
    When "Desk Mic" is unplugged and the user dictates
    Then recording falls through to "Built-in Mic" instead of failing
    And a newly plugged-in microphone is added below System default without changing the active microphone

  # Upstream #39552: an older, slower look at the devices put an unplugged microphone back in the
  # list.
  @backlog @desktop @priority-low
  Scenario: The microphones offered are the ones connected now
    Given the user is choosing a microphone in the voice setup
    When "Desk Mic" is unplugged and "USB Mic" plugged in while the list is still being read
    Then the list offers "USB Mic" and not "Desk Mic", whichever reading ends last

  # Upstream #33140: the cleanup instruction editor appears only when Custom is chosen and starts
  # from the built-in cleanup prompt.
  @backlog @desktop
  Scenario: Custom transcript cleanup starts from the built-in prompt
    When the user chooses custom cleanup instructions in Voice settings
    Then the cleanup instruction editor appears prefilled with the built-in prompt
    And switching back to a preset hides the editor
  # Upstream #35467: pressing Enter to confirm an IME candidate in the voice dictionary term or
  # alias field submitted the unfinished reading instead of letting the IME finish.
  @backlog @desktop
  Scenario: Voice dictionary term and alias inputs ignore Enter while an IME is composing
    Given the user is entering a term or alias in the voice dictionary using an IME
    When the user presses Enter to confirm an IME candidate
    Then the unfinished reading is not saved and the input stays open with the draft
    When the user then presses Enter outside IME composition
    Then the term or alias is saved normally

  # Upstream #35489: checking whether a speech post-processing model's provider instance existed
  # hit Object.prototype keys like "constructor", "toString", or "valueOf" and failed with 500
  # instead of falling back after that instance was removed.
  @backlog @mc
  Scenario: Voice cleanup falls back when its removed provider instance was named like an Object key
    Given voice post-processing still points at a removed provider instance named "constructor", "toString" or "valueOf"
    When a dictated transcript is sent for voice post-processing
    Then the removed instance is not treated as enabled
    And voice cleanup falls back to the default text-generation provider and returns the cleaned text

  # Upstream #32682: editing the draft (such as citing assistant text, dropping a file, or pasting)
  # while dictating discarded the transcript, and pressing Escape in another dictation editor
  # (such as the citation comment box or preview annotation box) cancelled the composer's recording.
  @backlog @desktop
  Scenario: Dictation keeps the transcript across draft changes and ignores Escape in another editor
    Given voice dictation is recording in the composer draft
    When the user inserts a citation or edits the draft while still speaking
    And presses Escape inside a separate citation comment box or preview annotation editor
    Then the composer recording is not cancelled
    And when dictation finishes, the transcript is inserted without discarding the draft edits or splitting emoji surrogate pairs

  # Upstream #38224: after a recording with no speech the composer had no caret.
  @backlog @desktop
  Scenario Outline: The keyboard is back where it was when dictation ends
    Given the caret was in the middle of the draft when the user started dictating
    And <since then>
    When dictation ends saying no speech was heard
    Then <typing>

    Examples:
      | since then                          | typing                                   |
      | the user touched nothing else       | typing goes on at the caret in the draft |
      | the user moved to the thread search | typing stays in the thread search        |

  # Upstream #35761: switching threads while dictating cancelled the recording; it now goes on and its words land in the thread it began in.
  @desktop @backlog
  Scenario: Dictation goes on into its own thread while the user looks at another
    Given the user is dictating into the draft of "Alpha"
    When the user opens "Beta"
    Then the recording goes on, and the window says "Alpha" is being dictated to and for how long
    When the user finishes the recording from there
    Then the transcript is added to the draft of "Alpha"
    And the draft of "Beta" is unchanged

  # Upstream #35761: a recording out of sight can be finished, cancelled or returned to, from the keyboard too.
  @desktop @backlog
  Scenario Outline: A recording whose thread is out of sight is still in the user's hands
    Given the user is dictating into the draft of "Alpha" and has <gone elsewhere>
    Then the user can go back to "Alpha", finish the recording or cancel it, with the pointer or the keyboard
    And going back to "Alpha" does not restart the recording or its elapsed time

    Examples:
      | gone elsewhere     |
      | opened "Beta"      |
      | opened Settings    |
      | opened Usage       |

  # Upstream #35761: answers to a question live only in the composer, so dictating one still ends with it.
  @desktop @backlog @priority-low
  Scenario: Leaving a question being answered by voice cancels the recording
    Given the user is dictating an answer to the agent's question in "Alpha"
    When the user opens "Beta"
    Then the recording is cancelled and nothing is added to either draft

  # Upstream #32960: a long live transcript stayed on its first lines while new words landed out of sight.
  @backlog @desktop
  Scenario: The live transcript keeps the newest words in view
    Given the user is dictating and the live transcript no longer fits in the space it has
    When the user says more
    Then the newest words of the transcript are in view
    When the user scrolls back to reread and says more
    Then the transcript stays where the user scrolled it

  # Upstream #31780: dictionary spellings apply next to Chinese and Japanese text.
  @backlog @mc @shared
  Scenario: Dictionary spellings apply inside Chinese and Japanese sentences
    Given the voice dictionary spells "React" with the alias "瑞安特"
    When the user dictates "我用瑞安特写前端" and "reactを使う"
    Then the transcripts read "我用React写前端" and "Reactを使う"

  # Upstream #36912: voice cleanup pinned to an ACP provider uses the text model.
  @backlog @mc @plugin-acp-registry @priority-low
  Scenario: Voice cleanup uses the text model when the selected agent cannot generate text
    Given voice cleanup names an ACP registry agent without text generation
    When the user asks to clean up a transcript
    Then the configured text generation model cleans it up

  # Upstream #33624: when the MC stopped or closed the speech worker pipe mid-dictation,
  # native backends could still invoke audio callbacks against destroyed state and segfault.
  @backlog @mc @priority-low
  Scenario: The speech worker exits cleanly when the MC disconnects during dictation
    Given environment dictation is active on a speech worker
    When the MC closes its control pipe while audio is still streaming
    Then the speech worker stops cleanly without crashing or dumping core
