# Sources:
#   https://github.com/pingdotgg/t3code/pull/38395
#   https://github.com/pingdotgg/t3code/pull/37682
#   https://github.com/pingdotgg/t3code/pull/37681
#   https://github.com/pingdotgg/t3code/pull/37267
#   https://github.com/pingdotgg/t3code/pull/37158
#   https://github.com/pingdotgg/t3code/pull/37143
#   https://github.com/pingdotgg/t3code/pull/37301
#   https://github.com/pingdotgg/t3code/pull/37280
#   https://github.com/pingdotgg/t3code/pull/37109
#   https://github.com/pingdotgg/t3code/pull/38553
#   https://github.com/pingdotgg/t3code/pull/38443
#   https://github.com/pingdotgg/t3code/pull/29143
#   https://github.com/pingdotgg/t3code/pull/33774
#   https://github.com/pingdotgg/t3code/pull/30853
#   https://github.com/pingdotgg/t3code/pull/36999
#   https://github.com/pingdotgg/t3code/pull/36778
#   https://github.com/pingdotgg/t3code/pull/28708
#   https://github.com/pingdotgg/t3code/pull/24482
#   https://github.com/pingdotgg/t3code/pull/25532
#   https://github.com/pingdotgg/t3code/pull/33126
#   https://github.com/pingdotgg/t3code/pull/29761
#   https://github.com/pingdotgg/t3code/pull/29717
#   https://github.com/pingdotgg/t3code/pull/26739
#   https://github.com/pingdotgg/t3code/pull/25573
#   https://github.com/pingdotgg/t3code/pull/21352
#   https://github.com/pingdotgg/t3code/pull/23096
#   https://github.com/pingdotgg/t3code/pull/24363
#   https://github.com/pingdotgg/t3code/pull/20803
#   https://github.com/pingdotgg/t3code/pull/21473
#   https://github.com/pingdotgg/t3code/pull/15719
#   https://github.com/pingdotgg/t3code/pull/17964
#   https://github.com/pingdotgg/t3code/pull/20910
#   https://github.com/pingdotgg/t3code/pull/19590
#   https://github.com/pingdotgg/t3code/pull/18846
#   https://github.com/pingdotgg/t3code/pull/19281
#   https://github.com/pingdotgg/t3code/pull/15856
#   https://github.com/pingdotgg/t3code/pull/15841
#   https://github.com/pingdotgg/t3code/pull/17492
#   https://github.com/pingdotgg/t3code/pull/17879
#   https://github.com/pingdotgg/t3code/pull/15807
#   https://github.com/pingdotgg/t3code/pull/25176
#   https://github.com/pingdotgg/t3code/pull/25376
#   https://github.com/pingdotgg/t3code/pull/25681
#   https://github.com/pingdotgg/t3code/pull/20812
#   https://github.com/pingdotgg/t3code/pull/21390
#   apps/mobile/src/features/threads/ (composer send modes, queued messages, command popover)
#   apps/mobile/src/features/threads/ThreadQueueControl.tsx (queued messages: editing, held queue, empty)
#   apps/mobile/src/features/threads/use-composer-command-menu.ts, ComposerCommandPopover.tsx (triggers, skills, empty and loading texts)
#   apps/mobile/src/features/threads/ComposerFeedback.tsx (feedback notice)
#   apps/mobile/src/features/threads/ThreadSettingsSheet.tsx, ThreadSettingsRows.shared.tsx (model sheet)
#   apps/mobile/src/features/threads/use-thread-settings-sheet-presentation.ts (keyboard around the settings sheet)
#   apps/mobile/src/features/threads/NewTaskDraftScreen.tsx (start blocks: model, /usage-limits)
#   apps/mobile/src/features/settings/SettingsKeyboardRouteScreen.tsx (Return key behaviour)
#   apps/mobile/src/state/composer-attachment-uploads.ts (upload progress, retry)
#   apps/mobile/src/state/attachments.ts
#   apps/mobile/src/lib/composerImages.ts (photo and file pickers, clipboard paste, photo conversion)
#   apps/mobile/src/lib/composerFiles.test.ts (file size judged by the copied bytes, empty files, no partial copies, picker failures)
#   apps/mobile/src/components/ProviderIcon.tsx, OverlayPortal.tsx, AndroidAnchoredMenu.tsx (provider icons, menus that keep the keyboard open)
#   https://github.com/pingdotgg/t3code/pull/30139
#   https://github.com/pingdotgg/t3code/pull/26452
#   https://github.com/pingdotgg/t3code/pull/27489
#   https://github.com/pingdotgg/t3code/pull/25847
#   https://github.com/pingdotgg/t3code/pull/31317
#   https://github.com/pingdotgg/t3code/pull/31182
#   https://github.com/pingdotgg/t3code/pull/28983
#   https://github.com/pingdotgg/t3code/pull/27682
#   https://github.com/pingdotgg/t3code/pull/30308
#   apps/mobile/src/lib/attachmentUpload.ts (pending upload reuse, expiry, release, missing local copy)
#   apps/mobile/src/lib/composerAttachmentUploadQueue.ts (only a failed upload blocks sending)
#   apps/mobile/src/state/edit-pending-thread-message.ts
#   apps/mobile/src/state/use-model-option-memory.ts (options remembered per model)
#   apps/mobile/src/state/use-thread-composer-state.ts, queued-run-edit.ts (send limits and alerts, queued edit failures, /feedback)
#   apps/mobile/src/state/use-selected-thread-requests.ts (an answer waits for its uploads)
#   apps/mobile/src/lib/modelOptions.ts (model not set up, providers left out, new task model order)
#   apps/mobile/src/lib/composerContext.ts, composerContextClipboard.ts (context sending, pasting between drafts)
#   apps/mobile/src/lib/composerAttachmentUploadQueue.ts, attachmentUpload.ts (upload limits, legacy hosts)
#   apps/mobile/src/components/ComposerEditor.tsx, ComposerContextSheet.tsx, ComposerContextAttachment.tsx (reference taps)
#   apps/mobile/src/native/HalC2ComposerEditor
#   apps/mobile/modules/hal-c2-composer-editor
#   apps/mobile/modules/hal-c2-markdown-text (context clipboard config: a sent message's references copy back as references)
#   apps/mobile/src/features/files/ (attachment screen, remove from draft)
#   packages/qml/HalC2/Mobile/ThreadScreen.qml (the shared Composer brick on a phone: stop, model and effort, drafts)
#   packages/qml/HalC2/Bricks/TurnRequests.qml (the queue the shared Composer stacks)
#   https://github.com/pingdotgg/t3code/pull/21687
#   https://github.com/pingdotgg/t3code/pull/33611
#   https://github.com/pingdotgg/t3code/pull/35576
#   https://github.com/pingdotgg/t3code/pull/33929
#   https://github.com/pingdotgg/t3code/pull/29959
# Drafting, sending, queueing and steering are specified in features/composer/. This file
# covers the phone twist: the on-screen keyboard, touch attachments and small-screen sheets.
#   https://github.com/pingdotgg/t3code/pull/35062
#   https://github.com/pingdotgg/t3code/pull/35092
#   https://github.com/pingdotgg/t3code/pull/35845

Feature: Writing to an agent from a phone
  The composer must stay usable with an on-screen keyboard, accept attachments from the
  phone's own sources, and never lose a draft when the app is interrupted.

  Background:
    Given the phone is paired with "My MacBook"
    And the user is in the thread "Fix checkout"

  @mobile @priority-high
  Scenario: The composer stays above the on-screen keyboard
    When the user starts typing a message
    Then the message being written stays visible above the keyboard
    And the latest messages stay visible above the composer

  # Upstream #20803: an input that keeps its focus through an app switch stays above the
  # keyboard Android brings back with it.
  @backlog @mobile
  Scenario Outline: Coming back to the app with the keyboard up keeps the input above it
    Given the user is writing in <input> with the keyboard up
    When the user switches to another app and back
    Then <input> is still shown above the keyboard

    Examples:
      | input                              |
      | the composer                       |
      | the answer to the agent's question |

  # Upstream #20803: the case the keyboard check guards, a send followed at once by leaving the app.
  @backlog @mobile
  Scenario: Leaving the app right after sending leaves the composer at rest
    Given the user sent a message and the keyboard is closing
    When the user leaves the app within a second and comes back
    Then the composer rests where it does with the keyboard closed

  @mobile
  Scenario: Dismissing the keyboard keeps the draft
    Given the user has typed "add a test"
    When the user dismisses the keyboard
    Then the draft still reads "add a test"

  @mobile
  Scenario: A draft survives the app being closed
    Given the user has typed "add a test"
    When the app is closed and reopened
    Then the draft in "Fix checkout" still reads "add a test"

  # Upstream #30139: on iOS, typing after in-app dictation showed in the composer but never reached
  # the draft, so sending stayed unavailable until the user left the thread.
  @mobile @priority-high
  Scenario: Typing after dictation reaches the draft
    Given the user dictated into the draft and dictation has finished
    When the user types " and the tests"
    Then the draft ends with " and the tests"
    And the message can be sent

  # Upstream #26452: on iOS, a correction the keyboard accepted on the send tap was sent uncorrected,
  # then filled the composer back up with the corrected draft.
  # Upstream #30308: a correction arriving after Send emptied the draft put the whole message back.
  @backlog @mobile @priority-high
  Scenario: Sending with a correction pending sends the corrected words and empties the composer
    Given the user typed "fix teh" and the keyboard offers to correct it to "the"
    When the user sends the message
    Then "fix the" is sent
    And the composer is empty afterwards

  # Upstream #27489: Android autofill could write a one-time code from a text message into the draft.
  @backlog @mobile @priority-low
  Scenario: The composer is not filled in by the phone's autofill
    Given the phone offers to fill in a verification code it received
    When the user writes in the composer
    Then autofill is not offered there
    And nothing the user did not type or paste reaches the draft

  # Upstream #25847: Android sometimes shows the keyboard without animating it, after split screen
  # or a return to the app, and the app then believed it was hidden.
  @backlog @mobile @priority-low
  Scenario Outline: A keyboard that appears without animating is still followed
    Given the user is writing in <input>
    When Android shows the keyboard without animating it, as after <cause>
    Then <input> is shown above the keyboard
    And the keys that go with the keyboard are offered

    Examples:
      | input        | cause                      |
      | the composer | entering split screen      |
      | a terminal   | coming back to the app     |

  @backlog @mobile @priority-low
  Scenario Outline: The Return key does what the user chose on a hardware keyboard
    Given the user set the Return key to "<setting>"
    When the user presses <keys> in the composer
    Then <outcome>

    Examples:
      | setting         | keys         | outcome                    |
      | Send message    | Return       | the message is sent        |
      | Send message    | Shift-Return | a new line is inserted     |
      | Insert new line | Return       | a new line is inserted     |
      | Insert new line | Cmd-Return   | the message is sent        |

  @mobile
  Scenario Outline: A message sent while the agent works can run later, steer or restart
    Given the agent is working on a turn
    When the user sends "also update docs" to <mode>
    Then <outcome>

    Examples:
      | mode                          | outcome                                         |
      | run after the current turn    | the message waits until the current turn ends   |
      | steer now                     | the agent receives the message during the turn  |

  # A long press on the send control offers it; the MC does the restart (features/mc/orchestration/queue-and-steering.feature).
  @mobile @priority-high
  Scenario: A message sent while the agent works can restart the turn
    Given the agent is working on a turn
    When the user sends "also update docs" to restart the turn
    Then the current turn stops and a new one starts

  @mobile
  Scenario Outline: The send control names what sending will do
    Given <situation>
    Then the send control reads "<label>"

    Examples:
      | situation                                                           | label                  |
      | the agent is idle and the message leaves at once                    | Send                   |
      | the agent is working and the follow-up setting is queue             | Queue                  |
      | the agent is working and the follow-up setting is steer             | Steer                  |
      | the user is editing a queued message                                | Update queued message  |

  @mobile @priority-high @backlog-mobile
  Scenario: The send control reads Queue when the message must wait for a connection
    Given the agent is idle but the message must wait for a connection
    Then the send control reads "Queue"

  @mobile @priority-high
  Scenario: An agent that cannot take a steer is only offered the queue
    Given the agent is working on a turn
    And the agent's provider cannot steer a running turn
    And the follow-up setting is steer
    Then the send control reads "Queue"
    And the user is not offered another way to send the follow-up

  @mobile
  Scenario: The user stops the agent from the composer
    Given the agent is working on a turn
    When the user stops the agent
    Then the turn ends

  # The phone hosts the shared Composer, so its queue stacks as the desktop's does
  # (features/composer/queue-and-steer.feature).
  @mobile
  Scenario: A delegated task's result waits under its title behind the queued messages
    Given the agent is working on a turn
    And the message "also update docs" is waiting for the current turn
    And the result of the delegated task "Tax tests" is waiting for the current turn
    Then the composer lists "also update docs" with "Tax tests finished" waiting behind it

  @mobile
  Scenario: The user edits a queued message before it runs
    Given the message "also update docs" is waiting for the current turn
    When the user edits it to "also update the changelog"
    Then "also update the changelog" runs after the current turn

  # Upstream #18846: typing during the save was lost when the edit closed.
  # Upstream #21390: the lock covers pasting, attaching, commands, dictation and sending too,
  # and voice input holds the same lock.
  @backlog @mobile
  Scenario: The composer takes no typing while an edited queued message saves
    Given the user is saving an edit to a queued message
    Then the composer takes no typing, paste, attachment, command, dictation or send until the save ends
    When the save fails
    Then the user can type in the composer again

  # Upstream #31317: switching from the edit draft back to the thread draft rebuilt the composer,
  # which dropped the keyboard; a clear landing in another draft must not touch the one in use.
  @backlog @mobile
  Scenario Outline: The keyboard stays up when the user <ends> a queued message edit
    Given the user is typing in the composer with the keyboard up
    And the user is editing the queued message "also update docs"
    When the user <ends> the edit
    Then the composer shows the thread's draft and keeps the keyboard and focus
    And what the user is typing is not undone by another draft being cleared

    Examples:
      | ends    |
      | saves   |
      | cancels |

  @mobile
  Scenario: The user cancels a queued message
    Given the message "also update docs" is waiting for the current turn
    When the user cancels it
    Then it does not run

  @backlog @mobile
  Scenario Outline: The user attaches from the phone's own sources
    When the user attaches <item> from <source>
    Then the draft shows the attachment
    And the attachment uploads to "My MacBook"

    Examples:
      | item         | source            |
      | a photo      | the photo library |
      | a video      | the photo library |
      | a PDF        | the files app     |

  # Upstream #21352: an image picked from the files app stayed a plain file, skipping the
  # photo picker's scaling.
  @backlog @mobile
  Scenario Outline: An image picked from the files app is attached as an image
    When the user attaches <file> from the files app
    Then it is attached as <kind>

    Examples:
      | file                    | kind                                         |
      | a 3 KB PNG              | an image the agent sees                      |
      | a 4 MB JPEG             | an image the agent sees                      |
      | a 12 MB PNG             | a file, still shown in the draft             |
      | a PNG the phone calls a generic file | an image the agent sees         |

  # Upstream #28983: on Android a file named with brackets failed with "Illegal character in path".
  @backlog @mobile
  Scenario Outline: A file whose name has <character> attaches under its own name
    When the user attaches "<file>" from the files app
    Then it is attached as "<file>"

    Examples:
      | character | file               |
      | brackets  | Report [draft].pdf |
      | a caret   | Notes ^2.txt       |

  # Upstream #25376: a pick or paste still running lands in the draft it was started for.
  @backlog @mobile
  Scenario Outline: An attachment still being added lands only in the draft it was started for
    Given the user is attaching "photo.jpg" to the draft of "Fix checkout"
    When <change> before "photo.jpg" is ready
    Then <result>

    Examples:
      | change                                                   | result                                                         |
      | the user opens another thread                            | "photo.jpg" is in the draft of "Fix checkout" only             |
      | the user clears the draft                                | "photo.jpg" is not added and its copy on the phone is removed  |
      | the user starts the new task the draft was for           | "photo.jpg" is not added to the started task                   |
      | the draft's machine is removed from the phone            | "photo.jpg" is not added and its copy on the phone is removed  |

  # New behaviour: the React Native app offers the photo library and files but no camera.
  @backlog @mobile @priority-high
  Scenario: The user takes a photo and attaches it
    When the user takes a photo from the composer
    Then the draft shows the photo
    And the photo uploads to "My MacBook"

  @backlog @mobile
  Scenario: Cancelling the camera leaves the draft unchanged
    When the user opens the camera from the composer but cancels
    Then the draft has no new attachment

  @backlog @mobile
  Scenario: Denied photo access explains how to recover
    Given the user has denied photo library access
    When the user tries to attach a photo
    Then the user is told photo access is needed
    And the user is offered to open the system settings

  @backlog @mobile
  Scenario Outline: A photo the providers cannot read is converted when it is attached
    When the user attaches <photo> from the photo library
    Then <result>

    Examples:
      | photo                           | result                                                              |
      | a HEIC photo named "photo.HEIC" | it is attached as a JPEG named "photo.jpg"                          |
      | a JPEG of 14 MB                 | it is attached as a JPEG scaled so its longest side is 2048 pixels  |
      | a PNG, GIF or WebP under 10 MB  | it is attached byte for byte, so transparency and animation survive |

  @backlog @mobile
  Scenario Outline: A photo that cannot be attached says why and the rest of the selection still attaches
    Given the user selects "<name>" and "other.jpg" from the photo library
    When "<name>" <problem>
    Then "other.jpg" is attached
    And the user is told "<message>"

    Examples:
      | name      | problem                            | message                                         |
      | scan.heic | cannot be read by the phone        | Failed to read 'scan.heic'.                     |
      | scan.heic | is still over 10 MB once converted | 'scan.heic' exceeds the 10 MB attachment limit. |
      | notes.bin | is not a photo or a video          | Unsupported file type for 'notes.bin'.          |

  @backlog @mobile
  Scenario: The photo library only offers photos where the environment takes no files
    Given the environment accepts images but no other files
    When the user opens the photo library from the composer
    Then only photos can be chosen

  @backlog @mobile
  Scenario Outline: A full draft does not open the photo library or the files app
    Given the draft already carries 100 attachments
    When the user chooses to attach from <source>
    Then <source> is not opened
    And the user is told "<message>"

    Examples:
      | source            | message                                           |
      | the photo library | You can attach up to 100 attachments per message. |
      | the files app     | You can attach up to 100 files per message.       |

  @backlog @mobile
  Scenario: Files chosen beyond the room left in the draft are not attached
    Given the draft already carries 98 attachments
    When the user chooses 5 files from the files app
    Then the first 2 files are attached
    And the user is told "You can attach up to 100 files per message."

  @backlog @mobile
  Scenario: A file the environment would refuse is refused when it is chosen
    Given "My MacBook" accepts files of at most 25 MB
    When the user chooses "disk.img" of 40 MB and "notes.txt" from the files app
    Then "notes.txt" is attached
    And the user is told "'disk.img' exceeds the 25 MB attachment limit."

  @backlog @mobile @priority-low
  Scenario: A file is never attached above 50 MB however much the environment would take
    Given "My MacBook" accepts files of at most 80 MB
    When the user chooses "archive.zip" of 51 MB from the files app
    Then the user is told "'archive.zip' exceeds the 50 MB attachment limit."
    And nothing is attached

  @backlog @mobile @priority-low
  Scenario: An empty file is said to be empty and not too large
    When the user chooses "empty.txt" with no content from the files app
    Then the user is told "'empty.txt' is empty or could not be read."
    And nothing is attached

  @backlog @mobile @priority-low
  Scenario: A file that grew after it was chosen is judged by its real size
    Given the files app reported "log.txt" as 1 KB
    And "log.txt" is 30 MB when the phone copies it
    And "My MacBook" accepts files of at most 25 MB
    When the user chooses "log.txt"
    Then the user is told "'log.txt' exceeds the 25 MB attachment limit."
    And nothing is attached
    And no partial copy of "log.txt" is left on the phone

  @backlog @mobile
  Scenario: A file that fails to copy leaves no partial copy behind
    Given the phone runs out of space while copying "report.pdf"
    When the user chooses "report.pdf" from the files app
    Then the user is told the file could not be attached
    And no partial copy of "report.pdf" is left on the phone

  @backlog @mobile @priority-low
  Scenario: A photo or video the phone cannot fetch says why and the picker lets go
    Given the user chose a video that is stored in the phone's cloud photo library
    When the phone cannot download it
    Then the user is told what the phone reported, such as "Could not download video from iCloud."
    And nothing is attached
    And an update that was waiting may restart the app once the user is back

  @backlog @mobile @priority-low
  Scenario: A picture chosen from the files app is treated as a picture
    When the user chooses "IMG_4997.PNG" from the files app
    Then the draft shows it as a picture and not as a document

  @backlog @mobile @priority-low
  Scenario: A file chosen without a name is still attached
    When the user chooses a file from the files app whose provider reports no name
    Then the file is attached named "file"

  @mobile @priority-high @backlog-mobile
  Scenario: Upload progress is shown until the attachment is ready
    When the user attaches a large video
    Then the attachment shows how much has uploaded
    And only a failed upload stops the message from being sent

  @mobile @priority-high
  Scenario: A failed upload can be retried
    Given an attachment failed to upload
    When the user retries the upload
    Then the attachment uploads to "My MacBook"

  @mobile @priority-high @backlog-mobile
  Scenario: A message sent while an attachment is still uploading goes out when the upload finishes
    Given the draft has a large video attached that is still uploading
    When the user sends the message
    Then the message is shown as waiting to send
    And the message is delivered to "My MacBook" once the upload finishes

  # Upstream #37682: the draft and the waiting message each uploaded the same attachment.
  # Upstream #37681: sending a message threw away the upload under way and started it again.
  @backlog @mobile
  Scenario: Sending a message carries on the upload already under way
    Given the draft has a large video attached that is half uploaded
    When the user sends the message
    Then the upload goes on from half and the video is uploaded only once
    And once a lost connection is back the message is tried again at once

  # Upstream #37681: a sent video went black and the conversation shifted when its message was delivered.
  @backlog @mobile @priority-low
  Scenario: A sent video stays in view while its message is delivered
    Given the message with the video "demo.mp4" is waiting to send and shows the video's picture
    When the message is delivered
    Then the picture of "demo.mp4" stays in view without turning black
    And the messages around it do not move

  @backlog @mobile
  Scenario: A message delivered again does not upload its attachments again
    Given "bug.png" was uploaded to "My MacBook" for a message that was not delivered
    When the app delivers the message again
    Then "bug.png" is not uploaded a second time

  @backlog @mobile
  Scenario: An upload the environment let expire is sent again from the phone
    Given "design.pdf" was uploaded to "My MacBook" for a message that was not delivered
    And "My MacBook" has since discarded the upload
    When the app delivers the message
    Then "design.pdf" is uploaded again from the phone's own copy
    And the message is delivered

  @backlog @mobile
  Scenario: An upload made to one environment is not reused for another
    Given "bug.png" was uploaded to "My MacBook" for a message that was not delivered
    When the user sends the message to a project on another environment
    Then "bug.png" is uploaded to that environment

  @mobile @priority-high @backlog-mobile
  Scenario: A waiting message the user deletes takes its uploads with it
    Given a message with "design.pdf" is waiting to send and its upload has started
    When the user deletes the waiting message
    Then the upload is stopped
    And "My MacBook" is asked to discard what had already arrived

  @backlog @mobile
  Scenario: An attachment whose copy on the phone is gone has to be attached again
    Given the draft has "bug.png" attached
    And the phone no longer has the app's own copy of "bug.png"
    When the user sends the message
    Then the message is not delivered
    And the user is told "'bug.png' is no longer available. Attach the image again."

  @backlog @mobile
  Scenario: Removing an attachment never deletes the user's original file
    Given the draft has "report.pdf" attached from the files app
    When the user removes "report.pdf" from the draft
    Then the phone's copy made for the draft is deleted
    And the original "report.pdf" in the files app is untouched

  @backlog @mobile
  Scenario: Uploads continue after the user leaves the thread
    Given an attachment is uploading
    When the user goes back to the home screen
    Then the upload still completes

  @mobile @priority-high
  Scenario: The user removes an attachment from the draft
    Given the draft has a photo attached
    When the user opens the photo and removes it from the draft
    Then the draft has no attachments

  @backlog @mobile
  Scenario: A pasted image larger than the limit is refused
    When the user pastes an image larger than 10 MB
    Then the image is not attached
    And the user is told the image is too large

  @backlog @mobile
  Scenario Outline: A paste the composer cannot take says why
    Given <clipboard>
    When the user pastes into the composer
    Then nothing is added to the draft
    And the user is told "<message>"

    Examples:
      | clipboard                                          | message                                                     |
      | the clipboard holds empty text                     | Clipboard is empty.                                         |
      | the clipboard holds neither text nor an image      | Clipboard does not contain pasteable text or image content. |
      | the clipboard holds an image the phone cannot read | Clipboard image is unavailable.                             |
      | a full draft and the clipboard holds an image      | You can attach up to 100 images per message.                |

  @backlog @mobile @priority-low
  Scenario: A copied picture with its caption pastes the picture only
    Given the clipboard holds a picture and its caption text
    When the user pastes into the composer
    Then the picture is attached
    And the caption is not added to the draft

  # Upstream #37143: pasting a GIF on iOS attached a still picture.
  @backlog @mobile @priority-low
  Scenario: A pasted GIF keeps its animation
    Given the user copied an animated GIF on the phone
    When the user pastes it into the composer
    Then the attached picture is the same GIF, and it plays in the draft
    And a still picture pasted with it is attached too, in the order they were copied

  @backlog @mobile
  Scenario: Long pasted text becomes an attachment
    When the user pastes a long log into the composer
    Then the log is attached as a text file instead of filling the composer

  # Upstream #37301: on iOS only the first of several copied texts was measured, so a long paste filled the composer.
  @backlog @mobile @priority-low
  Scenario: Several copied texts pasted together are measured as one
    Given the phone's clipboard holds two texts of 20,000 characters each
    When the user pastes into the composer
    Then both texts are attached as one text file instead of filling the composer

  # Upstream #24482: a paste from the Android keyboard's clipboard skipped the folding the paste menu does.
  @backlog @mobile @priority-low
  Scenario: A long paste from the keyboard's clipboard becomes an attachment too
    When the user pastes a long log from the keyboard's clipboard suggestion
    Then the log is attached as a text file instead of filling the composer

  # Upstream #25532: an image dragged from Photos onto the iOS message input was not attached.
  @backlog @mobile @priority-low
  Scenario: An image dropped on the composer is attached
    When the user drags a photo from another app onto the composer
    Then the photo is attached to the draft
    And the draft's text is kept

  # Upstream #33126: on Android a tap on a chip's right half moved the cursor instead of opening it.
  @backlog @mobile @priority-low
  Scenario: A tap anywhere on a composer chip opens it
    Given the draft holds a file chip
    When the user taps the right half of the chip
    Then the chip opens
    And a tap in the blank space below a chip that ends the draft does not open it

  @backlog @mobile
  Scenario: Pasted text too large for a message is refused
    When the user pastes text larger than a message can carry
    Then the user is told the pasted text is too large

  # The shortcut is Cmd-Shift-V on an iPad and Ctrl-Shift-V on an Android device.
  @backlog @mobile @priority-low
  Scenario: Paste as Text on a hardware keyboard keeps a long paste in the draft
    Given a hardware keyboard is attached
    And the clipboard holds a long log
    When the user presses the Paste as Text shortcut in the composer
    Then the log is inserted into the draft where it can be edited
    And nothing is attached
    And the user can undo the paste in one step

  @backlog @mobile @priority-low
  Scenario: Paste as Text still refuses a paste that would overfill the draft
    Given a hardware keyboard is attached
    And the draft is within a few characters of the longest a message can be
    When the user presses the Paste as Text shortcut with more text than fits
    Then the user is told the pasted text is too large
    And the draft and the selection are unchanged

  # Upstream #19590: only the clipboard's first item was pasted.
  @backlog @mobile @priority-low
  Scenario: Pasting a clipboard of several text items keeps them all
    Given the Android clipboard holds three text items
    When the user pastes into the composer
    Then all three are in the draft, one per line

  @backlog @mobile @priority-low
  Scenario: Paste as Text pastes copied references as their text
    Given the clipboard holds references copied from another draft
    When the user presses the Paste as Text shortcut in the composer
    Then the draft gets the text of the references
    And no reference or file is brought along

  @backlog @mobile @priority-low
  Scenario: Paste as Text does nothing in a composer that is read only
    Given the composer is read only
    When the user presses the Paste as Text shortcut
    Then the draft is unchanged
    And the user is not told anything

  @backlog @mobile
  Scenario: Backspace next to a reference removes the whole reference
    Given the draft references "src/cart.ts" in the middle of the text
    When the user puts the caret after the reference and presses Backspace
    Then the whole reference is removed at once
    And the rest of the text is unchanged

  @backlog @mobile
  Scenario: Delete in front of a reference removes the whole reference
    Given the draft references "src/cart.ts" in the middle of the text
    When the user puts the caret before the reference and presses Delete
    Then the whole reference is removed at once

  @backlog @mobile @priority-low
  Scenario: A long prompt hint stays on one line
    Given the composer is empty
    And the text size or the width of the composer leaves too little room for its hint
    Then the hint is cut short with an ellipsis on one line
    And the composer does not grow to two lines
    When the composer is widened
    Then the whole hint is shown again

  # Upstream #20812: focusing the phone's composer always turned it into a tall card. Upstream's
  # answer is a one-row composer; here it is a card whose prompt rests at two lines (#1261).
  @backlog @mobile @priority-high
  Scenario: The composer grows with the draft and shrinks back
    Given the user is typing a one-word reply in "Fix checkout"
    Then the draft sits above the composer's controls with room for two lines
    When the draft no longer fits on two lines
    Then the composer grows with it up to two fifths of the window's height, then scrolls
    When the user deletes back to a one-word reply
    Then the draft has room for two lines again

  # Upstream #27682: Android rounded a one-line draft's width down, so a draft a fraction wider
  # than the one-row slot switched the composer between one row and two over and over.
  @backlog @mobile @priority-low
  Scenario: A draft just too wide for one row stays on two without flickering
    Given the user is on an Android phone
    When the user types a draft a fraction wider than the composer's one row
    Then the composer shows the draft above its controls and stays that way

  # Upstream #20812
  @backlog @mobile @priority-low
  Scenario: The model picker shows the model's name only while the draft is empty
    Given the composer of "Fix checkout" is one row
    When the draft is empty
    Then the model picker names the model
    When the user types
    Then the model picker shows only the provider's icon

  # Upstream #20812: on an Android tablet's split view the soft keyboard leaves the thread the
  # room; a hardware keyboard changes nothing.
  @backlog @mobile @priority-low
  Scenario: The soft keyboard on a split view gives the thread the room
    Given the phone shows the sidebar beside "Fix checkout"
    When the user types in the composer with the on-screen keyboard
    Then the sidebar steps aside while the keyboard is open
    When the keyboard closes
    Then the sidebar is back

  # Upstream #20812: it used to take two taps, and flipped the user's sidebar preference.
  @backlog @mobile
  Scenario: The sidebar button while typing closes the keyboard and opens the sidebar
    Given the user hid the sidebar and is typing in "Fix checkout"
    When the user presses the sidebar button once
    Then the keyboard closes and the sidebar is shown

  # Upstream #25176: the phone's hint, "Ask the repo agent, or run a command…", never fit one row.
  @backlog @mobile @priority-low
  Scenario: An empty composer on the phone asks "Ask anything"
    Given nothing is waiting on the user
    When the composer of a thread or of a new-thread draft is empty
    Then its hint reads "Ask anything"

  # Upstream #17492: with FUTO or HeliBoard, or a saved draft reopened, the editor stopped
  # following the caret after three lines.
  @mobile @priority-high
  Scenario Outline: The composer keeps the caret in view as a prompt wraps past its height
    Given an Android phone using <keyboard>
    And <draft>
    When the user types until the prompt wraps past the lines the composer shows
    Then the line with the caret stays in view

    Examples:
      | keyboard  | draft                                          |
      | FUTO      | a new thread with no project                   |
      | HeliBoard | a new thread with no project                   |
      | Gboard    | a saved draft reopened from the thread list    |

  # Upstream #23096: tapping a long draft after closing the keyboard opened it at its first line.
  @backlog @mobile @priority-low
  Scenario: A long draft reopens where the user left it
    Given the user closed the keyboard with the caret near the end of a long draft on an iPhone
    When the user taps the composer again
    Then the composer opens to its full size with the caret where it was
    But in a draft short enough to fit one row the caret goes where the user taps

  # Upstream #25681: one caret was shared by every draft, so context landed at the end of the first.
  @backlog @mobile
  Scenario: Context added to a draft goes to that draft's caret
    Given the user left the caret in the middle of the draft of "Fix checkout"
    And the user then moved the caret in the draft of "Docs" on a tablet beside it
    When the user adds terminal output to the draft of "Fix checkout"
    Then the output is inserted at the caret of "Fix checkout", not at its end

  @backlog @mobile
  Scenario: Pictures dropped onto the composer are attached
    Given the user drags pictures from another app onto the composer on an iPad
    When the user drops them
    Then the pictures are attached to the draft
    And nothing is inserted into the text

  # Upstream #25573: on Android 11 and older an image dragged from Files focused the composer and attached nothing.
  @backlog @mobile
  Scenario: A picture dragged from another app in split screen on Android is attached
    Given the user has Files and HAL-C2 side by side on an Android phone or tablet
    When the user drags a picture from Files onto the composer and drops it
    Then the picture is attached to the draft once
    And the text already in the draft is kept

  # Upstream #25573: a drop of mixed or unreadable image clips is refused, and images dropped into the Android composer attach.
  @backlog @mobile @priority-low
  Scenario: A dropped clip holding something besides pictures, or a picture that cannot be read, is refused
    Given the user drags pictures and other files together from another app onto the composer
    When the user drops them
    Then nothing is attached and no address is inserted into the text

  # Upstream #25573: ordinary text dropped into the composer is inserted as text.
  @backlog @mobile @priority-low
  Scenario: Text dropped onto the composer is inserted as text
    When the user drags text from another app onto the composer and drops it
    Then the text is inserted where it was dropped

  @backlog @mobile @priority-low
  Scenario: Nothing is dropped onto a composer that is read only
    Given the composer is read only
    When the user drops a picture or text onto it
    Then the draft is unchanged

  @backlog @mobile
  Scenario Outline: Typing a trigger offers matching items to insert
    When the user types "<trigger>" in the composer
    Then the user is offered matching <items>

    Examples:
      | trigger | items         |
      | /       | commands      |
      | $       | skills        |
      | @       | files         |
      | #       | pull requests |

  # Upstream #15856: on Android the list showed four rows and swipes scrolled the chat behind it.
  @backlog @mobile @priority-low
  Scenario: The trigger list scrolls to every match with the keyboard open or closed
    Given typing "$" offers 12 skills
    When the user swipes up in the list
    Then the list scrolls to the later skills and the chat behind it does not move
    When the user closes the keyboard and swipes again
    Then the list still scrolls

  @backlog @mobile
  Scenario: The trigger list goes away when a question replaces the composer
    Given typing "$" offers skills
    When the agent asks a question and its card replaces the composer
    Then the list of skills is no longer shown

  # Upstream #24363: the question card always set aside a keyboard's height, leaving a narrow strip.
  @backlog @mobile @priority-low
  Scenario: A question card uses the room the keyboard leaves
    Given the agent asked a question with three options on a short screen
    When the keyboard is closed
    Then the card can grow to all the room below the header
    And it shrinks with the keyboard as the keyboard rises

  @backlog @mobile
  Scenario Outline: Provider commands are offered only at the start of a message
    When the user types "<typed>" in the composer
    Then <outcome>

    Examples:
      | typed           | outcome                                   |
      | /compact        | the provider command "compact" is offered |
      | please /compact | no provider command is offered            |
      | please /model   | the built-in model command is offered     |

  @backlog @mobile
  Scenario: Compacting is offered only once the thread has a conversation
    Given the thread has no messages yet
    When the user types "/compact" in the composer
    Then the provider command "compact" is not offered

  @backlog @mobile
  Scenario Outline: Commands that need an existing thread are not offered in a new task
    Given the user is writing a new task and no thread exists yet
    When the user types "/<command>" in the composer
    Then "/<command>" is not offered

    Examples:
      | command      |
      | usage-limits |
      | feedback     |

  @backlog @mobile
  Scenario: Plan and default commands are not offered for an agent without plan mode
    Given the selected agent has no separate plan mode
    When the user types "/p" in the composer
    Then "/plan" and "/default" are not offered
    And "/model" is still offered

  @mobile @priority-high @backlog-mobile
  Scenario: Another thread or a pull request is attached as context from the composer
    Given the environment has the thread "Auth refactor"
    When the user chooses "Auth refactor" after typing "@" in the composer
    Then the draft references "Auth refactor" and carries it as context

  @backlog @mobile
  Scenario: A thread an agent started can be referenced from the composer
    Given an agent started the thread "Review: auth" whose id holds characters a reference cannot
    When the user chooses "Review: auth" after typing "@" in the composer
    Then the draft references "Review: auth" and carries it as context
    And choosing it again reuses the same reference

  @backlog @mobile
  Scenario Outline: A draft that already carries the most context refuses more
    Given the draft already carries the most context items it can
    When the user chooses <item> as context
    Then the user is told there are too many context items
    And the draft is unchanged

    Examples:
      | item                  |
      | another thread        |
      | a pull request        |

  @backlog @mobile
  Scenario: A thread that is already attached can be referenced again at the limit
    Given the draft already carries the most context items it can
    And "Auth refactor" is one of them
    When the user chooses "Auth refactor" after typing "@" in the composer
    Then the draft references "Auth refactor" again
    And no new context item is added

  @backlog @mobile
  Scenario: Choosing the usage limits command opens the limits instead of sending
    Given the selected agent has limits that HAL-C2 can show
    When the user chooses "/usage-limits"
    Then the command is removed from the draft
    And the thread's usage limits are shown

  # Upstream #20910: the open keyboard pushed the panel's close button under the header.
  @backlog @mobile @priority-low
  Scenario: The usage limits panel can be closed while the keyboard is open
    Given the keyboard is open
    When the user opens the usage limits from the composer
    Then the user can close the usage limits without closing the keyboard first

  # Upstream #37109: choosing /model on the phone put the text in the draft instead of opening the model picker.
  @backlog @mobile
  Scenario Outline: Choosing a built-in command changes the thread instead of sending
    Given the Build and Plan toggle setting is on
    When the user chooses the built-in command "<command>" from the composer
    Then <outcome>
    And "<command>" is removed from the draft

    Examples:
      | command  | outcome                                  |
      | /plan    | the thread switches to planning          |
      | /default | the thread switches back to building     |
      | /model   | the user is asked to choose a model      |

  # Upstream #37280: the suggestion for /model went away once the command was typed in full.
  @backlog @mobile
  Scenario Outline: The model command typed in full is still offered
    When the user types "<typed>" on a line of its own in the phone's composer
    Then the command to switch the model is offered
    And choosing it asks the user for a model and removes "<typed>" from the draft

    Examples:
      | typed  |
      | /mod   |
      | /model |
      | /Model |

  @backlog @mobile
  Scenario: A skill offered among the slash commands is named as a skill
    Given the provider offers the skill "review"
    When the user types "/skill" in the composer
    Then "skill:review" is offered
    When the user chooses it
    Then the draft references the skill "review"

  @backlog @mobile
  Scenario: Each skill is offered once, and only if it is enabled and the user may run it
    Given the provider reports the skill "review" from two places
    And the provider reports a disabled skill "old-review" and a skill "internal" the user may not run
    When the user types "$" in the composer
    Then "review" is offered once
    And "old-review" and "internal" are not offered

  @backlog @mobile
  Scenario: A skill is found by its name, its display name or its description
    Given the provider offers the skill "lint-fix" described as "Tidy the changed files"
    When the user types "$tidy" in the composer
    Then "lint-fix" is offered
    When the user types "$lint" in the composer
    Then "lint-fix" is offered first

  @backlog @mobile @priority-low
  Scenario: Typing only the skill sign lists no more than twenty skills
    Given the provider offers 30 skills
    When the user types "$" in the composer
    Then 20 skills are offered
    When the user types "$a" in the composer
    Then every skill matching "a" is offered, best match first

  @backlog @mobile
  Scenario Outline: A suggestion list with nothing to offer says why
    When the user types "<typed>" in the composer and <situation>
    Then the suggestion list says "<message>"

    Examples:
      | typed | situation                                      | message                                         |
      | $zzz  | no skill matches                               | No skills found.                                |
      | @zzz  | no file or folder matches                      | No matching files or folders.                   |
      | /zzz  | no command matches                             | No matching commands.                           |
      | #zzz  | no pull request matches                        | No matching pull requests.                      |
      | #     | the project has no repository on a code host   | Pull requests are unavailable for this project. |

  @backlog @mobile
  Scenario Outline: A suggestion list that is still looking says so
    When the user types "<typed>" in the composer and the <items> have not come back yet
    Then the suggestion list says "<message>"

    Examples:
      | typed  | items         | message           |
      | @cart  | files         | Searching files…  |
      | #login | pull requests | Loading…          |

  @backlog @mobile
  Scenario: A suggestion list whose search failed shows the failure instead of items
    Given the environment cannot read pull requests for the project
    When the user types "#" in the composer
    Then the suggestion list shows why pull requests could not be read
    And no pull request is offered

  # Upstream #17964: the floating thread status sat over the suggestion list and caught its taps.
  @backlog @mobile @priority-low
  Scenario: The thread's status stays clear of the composer's suggestions
    Given the agent is working
    When the user types "/" in the composer
    Then the thread's status covers none of the suggestions
    And every suggestion can be chosen
    When the suggestion list closes
    Then the thread's status is shown where it was

  @backlog @mobile @priority-low
  Scenario: A Codex feedback notice can be dismissed unless it is still sending
    Given the user sent "/feedback The agent stopped early" in a Codex thread
    Then the feedback notice cannot be dismissed while the feedback is being sent
    When the feedback has been sent
    Then the user can copy the feedback thread id
    And the user can dismiss the notice

  @backlog @mobile
  Scenario Outline: The keyboard comes back after the settings sheet only if it was up
    Given the keyboard is <before> while the user writes in the composer
    When the user opens the thread's settings and closes them again
    Then the keyboard is <after>

    Examples:
      | before | after |
      | up     | up    |
      | down   | down  |

  @mobile
  Scenario: The user changes the model and reasoning level from the composer
    When the user picks the model "Opus" with high reasoning
    Then the next message is sent to "Opus" with high reasoning

  @mobile
  Scenario: The user picks the model's other options from the composer
    When the user picks the model "Opus" with the 1M context window and fast mode on
    Then the next message is sent to "Opus" with the 1M context window and fast mode on

  # Upstream #17879: a project can turn a provider off apart from its environment. The MC refuses
  # the message and the phone shows its reason (#1261).
  @backlog @mobile @priority-high
  Scenario: Sending with a model the project turned off keeps the message
    Given the thread's project turned off the provider of its selected model
    When the user sends "add a test"
    Then "add a test" is back in the composer
    And the reason above it says the provider is turned off for this project and to turn it on in the project's provider settings

  @mobile @priority-high @backlog-mobile
  Scenario: A message written with no connection is sent once the connection returns
    Given "My MacBook" is unreachable
    When the user sends "add a test"
    Then the message is shown as waiting to send
    When "My MacBook" becomes reachable
    Then the message is sent
  # Upstream #26739: a delivered message left the loaded history of a long thread and came back
  # at the bottom as waiting to send; the phone now knows by the thread's position in its history.
  @mobile @priority-high @backlog-mobile
  Scenario: A delivered message does not come back at the bottom of a long thread
    Given the user sent "add a test" from the phone in a thread longer than the history the phone loads
    And the MC has received it
    When the thread goes on until "add a test" is no longer in the loaded history
    Then "add a test" is not shown again at the bottom of the thread as waiting to send

  # Upstream #31182: a delivered message was dropped only on the next send, so a long thread
  # reopened from its start showed it again below the agent's latest reply.
  @mobile @priority-high @backlog-mobile
  Scenario: A delivered message does not come back when a long thread is reopened
    Given the user sent "add a test" from the phone in a thread with more than 10 of their messages
    And the thread has caught up to it
    When the user leaves the thread and opens it again
    Then "add a test" is shown once, in its place in the history
    And it is not shown below the agent's latest reply


  @mobile @priority-high
  Scenario: A usage limit is explained above the composer
    Given the provider has hit its usage limit for the thread
    Then the user is told when the limit resets
    And the user is offered to snooze the thread until the reset

  @backlog @mobile
  Scenario: The usage limits command says when the agent does not report limits
    Given the selected agent does not report usage limits
    When the user chooses "/usage-limits"
    Then the user is told usage limits are unavailable
    And the user is told this provider does not currently report limits

  @backlog @mobile
  Scenario: A queued message that is being edited cannot be edited or steered again
    Given the agent is working and "also update docs" is queued
    And the user is editing "also update docs" in the composer
    When the user opens the queued messages
    Then "also update docs" is marked as being edited
    And it cannot be edited or steered until the edit ends

  @backlog @mobile
  Scenario: Managing the queue closes once nothing is waiting
    Given the agent is working and "also update docs" is queued
    And the user has the queued messages open
    When the queued message starts running or is removed
    Then the queued messages close
    And the user is back in the thread

  # The shared Composer brick stacks the held queue (TurnRequests), so the phone has no queued-messages
  # screen of its own: "opens the queued messages" is the card under the thread's composer.
  @mobile
  Scenario: A queue held after a restart is resumed from the queued messages
    Given "also update docs" was queued when "My MacBook" restarted
    When the user opens the queued messages
    Then the user is told the queue is held
    When the user resumes the queue
    Then "also update docs" runs after the current turn

  # Upstream #21473: a queue holding only the agent's own wakes showed no way to resume on the phone.
  @mobile @priority-high
  Scenario: A queue held with only the agent's own wakes can be resumed on the phone
    Given the user stopped a turn while a delegated task result was queued in the thread
    And no message of the user's is queued
    Then the composer offers to resume the queue
    When the user resumes the queue
    Then the turn carrying the task result starts

  @backlog @mobile
  Scenario: An empty queue says nothing is waiting
    Given no message is queued in the thread
    When the user opens the queued messages
    Then the user is told no messages are waiting in this queue

  # The older phone app's sheet applied nothing until it was saved. Here each choice applies as it
  # is made, with nothing to save or cancel (#1261).
  @backlog @mobile @priority-high
  Scenario: A model picked in the model control applies at once
    Given the composer is using "Sonnet"
    When the user picks "Opus" in the model control
    Then the composer uses "Opus"
    And closing the model control keeps "Opus"

  # As the scenario above, for the model's own options (#1261).
  @backlog @mobile @priority-high
  Scenario: An option picked in the model control applies at once
    Given the composer is using "Opus"
    When the user picks high reasoning in the model control
    Then the composer uses "Opus" with high reasoning
    And closing the model control keeps high reasoning

  @backlog @mobile @priority-low
  Scenario: Models the provider has retired are hidden until asked for
    Given the provider lists a legacy model "Opus 3" that the thread is not using
    When the user opens the model sheet
    Then "Opus 3" is not listed
    When the user chooses to show legacy models
    Then "Opus 3" is listed with a legacy label

  @backlog @mobile @priority-low
  Scenario: A legacy model that is in use or a favourite is still listed
    Given "Opus 3" is a legacy model and the thread is using it
    When the user opens the model sheet
    Then "Opus 3" is listed

  @backlog @mobile
  Scenario Outline: The model sheet says why it has nothing to show
    Given <situation>
    When the user opens the model sheet
    Then the user is told "<message>"

    Examples:
      | situation                                    | message              |
      | the user has no favourite models             | No favorite models   |
      | the search matches no model                  | No matching models   |
      | no provider has an available model           | No available models  |

  @backlog @mobile @priority-low
  Scenario: Other providers' models are folded away until the user looks for them
    Given the user has models from several providers
    When the user opens the model sheet
    Then only the thread's provider is expanded
    When the user searches the models for "gpt"
    Then every provider with a matching model is expanded

  @backlog @mobile @priority-low
  Scenario: Pulling the model sheet down refreshes the models
    When the user pulls down on the model sheet
    Then the environment is asked for its models again

  @backlog @mobile @priority-low
  Scenario: A refresh that fails says so and keeps the models
    Given the environment cannot list its models
    When the user pulls down on the model sheet
    Then the user is told the models could not be refreshed
    And the models already shown stay

  @backlog @mobile
  Scenario: A model whose provider is no longer set up cannot be saved
    Given the thread's model belongs to a provider that is no longer available
    When the user saves the model sheet
    Then the model sheet is not saved
    And the user is told the model is unavailable and to select another

  @backlog @mobile @priority-low
  Scenario: A new task cannot start on an Antigravity model that is not set up
    Given the new task's model is an Antigravity model that "My MacBook" has not set up
    When the user starts the task
    Then the task is not started
    And the user is told the Antigravity model is unavailable and to set up Antigravity or choose another model

  @backlog @mobile
  Scenario: A new task whose model is not available points to the model settings
    Given the new task's model is no longer offered by "My MacBook"
    Then the composer says the model is unavailable
    When the user chooses that notice
    Then the model settings open

  @backlog @mobile
  Scenario: The usage limits command typed into a new task is not sent to the agent
    Given the user is writing a new task and the agent reports usage limits
    When the user starts the task with the message "/usage-limits"
    Then the task is not started
    And the user is told to send the command inside a thread or open the usage limits in settings

  @backlog @mobile
  Scenario: An answer with files still uploading is not sent and says how to carry on
    Given the answer to an agent's question has a file that has not finished uploading
    When the user sends the answer
    Then nothing is sent
    And the user is told to wait for uploads to finish or retry failed uploads

  @mobile @priority-high
  Scenario: A message with more attachments than one message can carry is not sent
    Given the draft has more than 100 attachments
    When the user sends the message
    Then nothing is sent
    And the user is told to remove attachments until there are at most 100

  @mobile @priority-high
  Scenario: A message whose context is too large is not sent
    Given the draft carries more referenced context than a message can hold
    When the user sends the message
    Then nothing is sent
    And the user is told the context is too much and why

  @backlog @mobile
  Scenario: A review comment cannot be added to a draft that holds too many context items
    Given the draft already holds the most context items a message can carry
    When the user adds a review comment to the draft
    Then the user is told to remove some context from the draft
    And the comment is not added

  @mobile @priority-high
  Scenario: A model that has not been set up cannot be sent to
    Given the thread uses an Antigravity model that "My MacBook" has not set up
    When the user sends "add a test"
    Then nothing is sent
    And the user is told to set Antigravity up on the desktop or choose another model

  @mobile @priority-high @backlog-mobile
  Scenario: Attaching files is refused by an environment that takes none
    Given "My MacBook" does not accept file attachments
    When the user attaches a file
    Then the file is not attached
    And the user is told the server does not support file attachments

  @backlog @mobile
  Scenario: A photo that cannot be added does not stop the others
    When the user picks three photos and one of them cannot be read
    Then the two readable photos are attached
    And the user is told that a photo or video could not be attached

  @backlog @mobile
  Scenario: Pasted text that cannot be attached says how to carry on
    When the user pastes text that cannot be attached
    Then the user is told to remove an attachment or paste less text and try again

  @mobile
  Scenario: A queued message cannot be saved empty
    Given the user is editing the queued message "also update docs"
    When the user clears the text and saves
    Then the user is told a queued message cannot be left empty
    And the message is not changed

  @backlog @mobile
  Scenario: A queued message edit with too many attachments is refused
    Given the user is editing a queued message that already has attachments
    When the user adds attachments that bring the total above 100
    And saves
    Then the user is told to remove attachments until there are at most 100
    And the message is not changed

  @backlog @mobile
  Scenario: A queued message edit the environment refuses stays in the composer
    Given the user is editing the queued message "also update docs"
    When the environment refuses the edit
    Then the user is told the message may already have started
    And the edit is still in the composer

  @mobile
  Scenario: A queued message that starts running while it is edited keeps the edit when the draft was empty
    Given the user is editing the queued message "also update docs" and has changed its text
    And the composer's own draft is empty
    When the message starts running on another device
    Then the edit mode ends
    And the edited text is in the composer
    And the user is told the message already started and the edit is back in the composer

  @backlog @mobile
  Scenario: A queued message that starts running while it is edited drops the edit when the draft had text
    Given the user is editing the queued message "also update docs"
    And the composer's own draft holds "also check lint"
    When the message starts running on another device
    Then the edit mode ends
    And the composer still reads "also check lint"
    And the user is told the message already started so the edit was discarded

  @mobile
  Scenario: A queued message edit does not come back after the app restarts
    Given the user is editing the queued message "also update docs" and has changed its text
    When the app restarts
    Then the composer is not in edit mode
    And the composer holds the draft the user had before the edit

  @backlog @mobile @priority-low
  Scenario: /feedback in a Codex thread sends feedback to OpenAI from the phone
    Given a Codex thread that has run a turn
    When the user sends "/feedback The agent stopped early"
    Then the draft is cleared and the user sees that feedback is being sent to OpenAI
    And once it is sent the user sees the feedback thread id

  @backlog @mobile @priority-low
  Scenario: /feedback before the first Codex turn is refused on the phone
    Given a Codex thread with no messages yet
    When the user sends "/feedback"
    Then the user is told to start a Codex thread by sending a message before submitting feedback
    And nothing is sent

  @backlog @mobile
  Scenario: Attachments upload a few at a time
    Given the draft has ten large attachments
    When the draft starts uploading them
    Then at most three of them upload at once
    And the rest wait and start as earlier ones finish

  # Upstream #29717: a draft key was split at its last colon, so drafts of threads whose ids hold
  # colons (subagents, forks, launched threads, queued-message edits) named no environment and
  # never started uploading.
  @backlog @mobile
  Scenario Outline: An attachment in the draft of <thread> uploads while the user writes
    Given the user is writing in the draft of <thread> on "My MacBook"
    When the user attaches "bug.png"
    Then "bug.png" starts uploading to "My MacBook" before the message is sent

    Examples:
      | thread                                 |
      | a delegated subagent's thread          |
      | a thread an agent forked               |
      | a thread an agent launched             |
      | a queued message the user is editing   |

  @backlog @mobile
  Scenario: Uploads interrupted by a lost connection start again when it returns
    Given an attachment is uploading to "My MacBook"
    When the connection to "My MacBook" is lost
    Then the upload stops and the attachment stays in the draft
    When the connection returns
    Then the attachment uploads again from the phone's own copy
    And the message is not blocked by the interruption

  @backlog @mobile
  Scenario: An upload that failed is tried again once the connection returns
    Given an attachment failed to upload to "My MacBook"
    When the connection to "My MacBook" is lost and then returns
    Then the attachment uploads again without the user retrying it

  # Upstream #38395: Send turned grey and only a screen reader was told why.
  @backlog @mobile
  Scenario Outline: The phone says which failed upload keeps a message from being sent
    Given the draft has "a.png" and <failed> attached and the upload of <failed> failed
    When the user looks at the <composer> composer
    Then it says to retry or remove the failed attachment
    And <failed> can be told apart from "a.png"
    When the user retries the upload and it succeeds
    Then the notice is gone and the message can be sent

    Examples:
      | failed       | composer |
      | "b.png"      | open     |
      | "b.png"      | resting  |
      | "design.pdf" | open     |

  # Upstream #38443: a document whose upload failed had no Retry on the phone, only a photo or video did.
  @backlog @mobile @priority-high
  Scenario: A document whose upload failed can be retried or removed from the draft
    Given the document "spec.pdf" in the phone's draft failed to upload
    Then the draft offers to retry "spec.pdf" and to remove it
    When the user retries it and the upload succeeds
    Then "spec.pdf" stays in the draft and the message can be sent
    But removing it instead also takes its reference out of the draft's text

  # Upstream #38553: retrying a failed document hid it until the upload was over.
  @backlog @mobile
  Scenario: A document being uploaded again shows its progress
    Given the document "spec.pdf" in the phone's draft failed to upload
    When the user retries "spec.pdf"
    Then it stays in view and shows how far the upload has got
    And the message can be sent once the upload is done

  @backlog @mobile
  Scenario: An environment that takes no image uploads is sent the images with the message
    Given "My MacBook" does not accept uploads ahead of sending
    And the draft has "bug.png" attached
    When the user sends the message
    Then "bug.png" travels inside the message itself
    And nothing is uploaded ahead of it

  @backlog @mobile
  Scenario: A host that cannot read message context is sent it as text
    Given "My MacBook" is too old to take referenced context with a message
    And the draft references "src/cart.ts"
    When the user sends the message
    Then the message carries the reference and its content as text
    And a message still waiting to send keeps its references until it is delivered

  @backlog @mobile
  Scenario: Tapping a file reference in the draft opens that file
    Given the draft references "src/cart.ts"
    When the user taps the reference
    Then "src/cart.ts" opens in the thread's files

  @backlog @mobile
  Scenario: Tapping a reference whose path is only a basename opens the full path
    Given the draft references "src/cart.ts", shown as "cart.ts"
    When the user taps the reference
    Then "src/cart.ts" opens, not a file named "cart.ts" elsewhere in the workspace

  @backlog @mobile
  Scenario: Tapping a document in the draft opens it in the file screen
    Given the draft has the document "notes.docx" attached
    When the user taps its reference
    Then "notes.docx" opens in the file screen
    And pictures, videos and PDFs keep opening in their own viewers

  @backlog @mobile @priority-low
  Scenario Outline: Tapping a reference shows what it carries
    Given the draft carries <reference>
    When the user taps the reference
    Then the user reads <shown>
    And the user can close it or remove the reference from the draft

    Examples:
      | reference                                  | shown                                                       |
      | a terminal excerpt of lines 10 to 24       | the excerpt's text, its terminal and "Lines 10–24"          |
      | a review comment on a diff                 | the comment with the lines it was made on                   |
      | a pull request                             | its number, state, title and branches                       |
      | a preview annotation                       | the page, comment, selection and requested changes          |
      | a page element                             | the element, its selector, source, markup and styles        |
      | a thread                                   | the thread's title                                          |
      | a skill                                    | the skill's name and description                            |

  @backlog @mobile @priority-low
  Scenario: A skill without a description says so
    Given the draft references a skill that has no description
    When the user taps the reference
    Then the user reads "No description is available for this skill."

  @backlog @mobile
  Scenario: A thread reference opens the thread
    Given the draft references the thread "Auth refactor"
    When the user taps the reference and chooses to open the thread
    Then the thread "Auth refactor" opens

  @backlog @mobile
  Scenario: A pull request reference opens the pull request in the browser
    Given the draft references the pull request 41 "Add login"
    When the user taps the reference and chooses to open the pull request
    Then pull request 41 opens in the phone's browser

  @backlog @mobile
  Scenario: A pull request that cannot be opened says to try again when connected
    Given the draft references the pull request 41 "Add login"
    When the user chooses to open the pull request and the phone cannot open it
    Then the user is told "Could not open pull request" and to try again when connected

  @backlog @mobile
  Scenario: A picture or PDF reference opens with its save and share choices
    Given the draft has "bug.png" attached
    When the user taps its reference
    Then "bug.png" opens in the image viewer
    And the viewer offers to save or share it

  @backlog @mobile
  Scenario: A reference whose content was not copied with it says how to recover
    Given the draft holds a reference that arrived without its content
    When the user taps the reference
    Then the user reads that the reference was copied without its content
    And the user is told to copy it again from the original message or remove it

  @backlog @mobile
  Scenario: A reference of a kind this version does not know is kept and sent
    Given the draft holds a reference of a kind this version of the app does not show
    When the user taps the reference
    Then the user is told this kind of context is not supported by this version
    And the reference is sent with the message exactly as it was

  @backlog @mobile @priority-low
  Scenario Outline: A referenced attachment says why it cannot be shown
    Given the draft references the attachment "bug.png"
    And <problem>
    When the user taps the reference
    Then the user reads "<message>"

    Examples:
      | problem                                                  | message                                         |
      | the phone's own copy of the attachment is gone           | The local file is unavailable. Attach it again. |
      | the attachment is only on "My MacBook", which is offline | Attachment unavailable. Reconnect and try again |

  @backlog @mobile @priority-low
  Scenario: A referenced attachment can be opened or shared from its reference
    Given the draft references the attachment "report.pdf"
    When the user taps the reference and chooses to open or share the attachment
    Then the attachment is fetched if the phone does not hold it
    And the phone's share sheet offers it

  @backlog @mobile @priority-low
  Scenario: An attachment that cannot be fetched for sharing says to reconnect
    Given the draft references the attachment "report.pdf", held only on "My MacBook"
    And "My MacBook" is not connected
    When the user chooses to open or share the attachment
    Then the user is told "Could not open attachment": "Reconnect to the environment and try again."

  @backlog @mobile
  Scenario: A reference can be removed from the draft where it is read
    Given the draft references "src/cart.ts" in the middle of the text
    When the user taps the reference and removes it from the draft
    Then the reference is gone and the rest of the text is unchanged

  @backlog @mobile @priority-low
  Scenario: A reference cannot be removed while the composer is read only
    Given the composer is read only
    When the user taps a reference
    Then the reference's details open
    And no way to remove it is offered

  @backlog @mobile @priority-low
  Scenario: References in a resting composer start writing instead of opening
    Given the composer is resting with a draft full of references
    When the user taps a reference
    Then the composer opens for writing
    And no reference's details open
    When the user taps the same reference in the open composer
    Then its details open

  @backlog @mobile @priority-low
  Scenario: Copying references from the draft and pasting them into another draft brings them along
    Given the draft references "src/cart.ts" and has "bug.png" attached
    When the user copies that part of the draft and pastes it into another thread's draft
    Then the other draft references "src/cart.ts" with the same text
    And the other draft has its own copy of "bug.png" attached

  @backlog @mobile @priority-low
  Scenario: Copying part of a sent message and pasting it into a draft brings its references along
    Given the user sent "Compare @src/cart.ts with the screenshot" with "src/cart.ts" referenced and "bug.png" attached
    When the user selects that sentence in the sent message and copies it
    And the user pastes it into a draft
    Then the draft holds "src/cart.ts" as a reference with its content
    And the draft has its own copy of "bug.png" attached

  @backlog @mobile
  Scenario: Only the references inside the selected part of a sent message are pasted
    Given the user sent "See @src/cart.ts and then @src/pay.ts" with both files referenced
    When the user selects only the words up to "@src/cart.ts" and copies them
    And the user pastes into a draft
    Then the draft references "src/cart.ts"
    And the draft does not reference "src/pay.ts"

  @backlog @mobile
  Scenario: Copying a preview annotation from a sent message brings its screenshot along
    Given the user sent a message that carries a preview annotation with its screenshot
    When the user selects the annotation in the sent message and copies it
    And the user pastes into a draft
    Then the draft holds the annotation with its screenshot

  @backlog @mobile @priority-low
  Scenario: The composer waits while pasted references bring their files
    Given the user pastes references that carry a file held on "My MacBook"
    When the file is being brought into the draft
    Then the user sees that context is being copied
    And the composer cannot be edited or sent until the copy ends

  @backlog @mobile @priority-low
  Scenario: Leaving the draft stops a paste that is still bringing files
    Given the user pastes references that carry a file held on "My MacBook"
    When the user opens another thread before the file arrives
    Then the file is not added to any draft
    And nothing the paste had already copied is left on the phone

  @backlog @mobile @priority-low
  Scenario: Pasting references whose files cannot be brought along keeps the references
    Given the user copied references that carry "trace.log" from an environment that is now offline
    When the user pastes them into a draft
    Then the text and references are pasted
    And the references without their files are marked unavailable
    And the user is told to reconnect to the source environment and copy them again

  @backlog @mobile @priority-low
  Scenario: A paste that brings more than the draft can hold is refused
    Given the draft already holds the most context items a message can carry
    When the user pastes references into it
    Then nothing is pasted
    And the user is told to remove some attachments or context items and paste again

  @backlog @mobile @priority-low
  Scenario: A copy of more references than the clipboard can carry says so
    Given the draft holds references whose content is too large to put on the clipboard together
    When the user copies all of them
    Then the user is told the selection is too large to copy and to select fewer items

  @backlog @mobile @priority-low
  Scenario: A picture that is still uploading can be copied into another draft
    Given the draft has "bug.png" attached and it is still uploading
    When the user copies its reference and pastes it into another draft
    Then the other draft has its own copy of "bug.png" from the phone's copy
    And it uploads from there

  @backlog @mobile @priority-low
  Scenario: Pasted references are given new identities
    Given the draft references "src/cart.ts"
    When the user copies the reference and pastes it into the same draft
    Then the draft holds two separate references to "src/cart.ts"
    And removing one leaves the other

  @backlog @mobile @priority-low
  Scenario: Undoing the removal of a reference brings back what it carried
    Given the draft references "src/cart.ts" and carries a preview annotation with its screenshot
    When the user deletes the annotation and then undoes
    Then the annotation is back with its screenshot
    And the references that were not removed are unchanged

  # Upstream #37158: text cut from the composer on iOS could not be brought back with Undo.
  @backlog @mobile
  Scenario: Cutting text from the phone's composer can be undone
    Given the draft reads "hello world" and references "README.md"
    When the user selects "world" with the reference and cuts it
    And the user undoes the cut
    Then the draft holds "world" and the reference to "README.md" again
    When the user redoes it
    Then they are gone again and the clipboard still holds what was cut

  @backlog @mobile @priority-low
  Scenario: A screenshot stays while its annotation remains
    Given the draft carries a preview annotation with its screenshot
    When the user deletes the screenshot's own reference but keeps the annotation
    Then the annotation keeps its screenshot

  @backlog @mobile @priority-low
  Scenario: Removing a reference removes what it carried
    Given the draft carries the reference "trace.log" with its attached file
    When the user deletes the reference from the draft text
    Then the reference's content is no longer sent with the message

  @backlog @mobile
  Scenario Outline: The phone leaves out models of providers that cannot be used
    Given a provider on "My MacBook" is <state>
    When the user opens the model sheet
    Then the provider's models are not listed

    Examples:
      | state                              |
      | turned off in settings             |
      | not installed                      |
      | signed out                         |

  @backlog @mobile
  Scenario: A model the user already uses stays listed after the provider's catalog drops it
    Given the thread uses "Sonnet 4" and the provider no longer lists it
    When the user opens the model sheet
    Then "Sonnet 4" is listed under the provider as the model in use

  @backlog @mobile
  Scenario Outline: A new task starts on the first of these that can be used
    Given <available> can be used on "My MacBook"
    When the user starts a new task
    Then the task's model is <chosen>

    Examples:
      | available                                                                   | chosen                         |
      | the draft's model, the project's default and the last model used            | the draft's model              |
      | the project's default and the last model used                               | the project's default          |
      | the last model used and the environment's default                           | the last model used            |
      | only the environment's default                                              | the environment's default      |
      | only a model that is not the environment's default                          | the first model that can be used |

  @backlog @mobile
  Scenario: A remembered model of a provider that was signed out is not used for a new task
    Given the last model used was from a provider that has since been signed out
    When the user starts a new task
    Then the task starts on a model of a provider that is signed in

  # Upstream #15719: the model sheet showed catalog defaults until Save; it now shows the remembered options as soon as the model is picked.
  @backlog @mobile @priority-low
  Scenario: The options chosen for a model come back when that model is chosen again
    Given the user chose "Opus 4" with high effort in "Fix checkout"
    When the user later chooses "Opus 4" in another thread or a new task
    Then "Opus 4" is chosen with high effort
    When the user closes and opens the app
    And the user chooses "Opus 4" in a new task
    Then "Opus 4" is still chosen with high effort

  @backlog @mobile @priority-low
  Scenario: Options remembered for one model are not applied to another model
    Given the user chose "Opus 4" with high effort
    When the user chooses "Sonnet 4" in a new task
    Then "Sonnet 4" starts with its own default options

  @backlog @mobile @priority-low
  Scenario: A retired model is never chosen on the user's behalf
    Given the project's default model is a legacy model
    When the user starts a new task
    Then the task does not start on the legacy model
    When the user chooses the legacy model in the model sheet
    Then the task starts on the legacy model

  @backlog @mobile @priority-low
  Scenario: An Antigravity model is kept when its catalog changes
    Given the thread uses an Antigravity model that "My MacBook" no longer lists
    When the user opens the thread
    Then the thread still shows the Antigravity model
    And the model is marked as unavailable
    And the model is not replaced by another model without the user choosing one

  @backlog @mobile @priority-low
  Scenario Outline: A provider is shown with its own icon
    Given a model or thread uses <provider>
    Then it is shown with the <provider> icon

    Examples:
      | provider     |
      | Codex        |
      | Claude       |
      | Cursor       |
      | Grok         |
      | OpenCode     |
      | Antigravity  |
      | Pi           |

  @backlog @mobile @priority-low
  Scenario: A provider icon follows the app's light or dark appearance
    Given a model uses Cursor
    When the app is dark
    Then the Cursor icon is drawn light
    When the app is light
    Then the Cursor icon is drawn dark

  @backlog @mobile @priority-low
  Scenario: An ACP agent shows the agent's own icon once it has loaded
    Given the ACP agent "Gemini CLI" has an icon in the official registry
    Then the agent is shown with a generic agent icon until its own icon has loaded
    When the icon has loaded
    Then the agent is shown with its own icon

  @backlog @mobile @priority-low
  Scenario: An ACP agent whose icon cannot be loaded keeps the generic icon
    Given the ACP agent "Gemini CLI" has an icon that cannot be loaded
    Then the agent is shown with the generic agent icon

  @backlog @mobile @priority-low
  Scenario: A menu opened from the composer keeps the keyboard open on Android
    Given the user is writing in the composer on an Android phone with the keyboard open
    When the user opens the model or mode menu above the composer
    Then the menu is shown
    And the keyboard stays open

  @mobile @priority-high
  Scenario: A message the MC rejects says why in the thread
    Given the MC refuses a sent message
    When the text returns to the composer
    Then the reason shows above that thread's composer
    And it is not shown on the add-environment screen

  # Upstream #19281: the composer came back empty and rejected typing after a question card.
  @backlog @mobile
  Scenario: The draft comes back after answering a question
    Given the draft holds "also check refunds"
    And the agent asks a question
    When the user answers it
    Then the composer shows "also check refunds"
    And the user can go on typing after it

  # Upstream #21687: Android's hardware keyboards have Ctrl where Apple's have Cmd, and the
  # on-screen keyboard's Return sent the message.
  @backlog @mobile @priority-low
  Scenario Outline: On Android, Ctrl-Return plays Cmd-Return's part and only a hardware Return sends
    Given the app runs on Android
    And the user set the Return key to "<setting>"
    When the user presses <keys> in the composer
    Then <outcome>

    Examples:
      | setting         | keys                            | outcome                |
      | Insert new line | Ctrl-Return                     | the message is sent    |
      | Send message    | Ctrl-Return                     | a new line is inserted |
      | Send message    | the hardware keyboard's Return  | the message is sent    |
      | Send message    | the on-screen keyboard's Return | a new line is inserted |

  # Upstream #33611: on Android the thread ended up short of its last reply after the keyboard
  # opened or the sidebar was toggled.
  @backlog @mobile @priority-low
  Scenario Outline: The thread stays at its end when <change> on Android
    Given the user is at the end of a long thread on Android
    When <change>
    Then the last reply and its footer are shown above the composer

    Examples:
      | change                        |
      | the on-screen keyboard opens  |
      | the on-screen keyboard closes |
      | the user toggles the sidebar  |
  # Upstream #29761: an existing Cursor thread without an explicit fastMode option could not turn Fast on from mobile.
  @backlog @mobile
  Scenario: Fast can be turned on from mobile for an existing Cursor thread
    Given an existing Cursor thread whose saved model selection does not specify Fast mode
    When the user opens its model options on mobile and turns Fast on
    Then Fast mode turns on and is sent with the next message
  # Upstream #35062: long thread titles in the mobile @ mention picker pushed the trailing "Thread"
  # badge off screen, and empty search results showed no empty-state text.
  @backlog @mobile @priority-low
  Scenario: Mobile @ mention picker keeps the Thread marker visible and reports no matches
    Given a thread has a very long title
    When the user opens the @ mention picker on mobile
    Then the title truncates so the trailing "Thread" marker stays visible
    When the user types a filter that matches no mentions
    Then the picker shows "No matching mentions."

  # Upstream #35092: drag-scrolling a long draft in the Android composer jumped the caret into the
  # scrolled viewport instead of keeping the caret where the user left it.
  @backlog @mobile @priority-low
  Scenario: Scrolling the Android composer keeps the caret at its original position
    Given the user has a multi-line draft in the Android composer with the caret near the top
    When the user drags to scroll through the draft
    Then the text scrolls without moving the caret into the scrolled viewport

  # Upstream #29143: drop duplicate attachments, as on web.
  @backlog @mobile @priority-high
  Scenario: Selecting the same attachment twice counts it once
    When the user adds photos or files with matching names, types and sizes in one selection or across selections
    Then only one copy is attached and counts towards the limit

  # Upstream #29143: drop duplicate attachments, as on web.
  @backlog @mobile @priority-high
  Scenario: A failed send restores every original attachment
    Given a phone draft already includes duplicate attachments
    When sending fails
    Then the restored draft keeps all attachments including duplicates

  # Upstream #37267: a sent picture opened as a grey box and changed size when it was delivered, moving the conversation.
  @backlog @mobile @priority-low
  Scenario: A sent picture keeps its look and size while it is delivered
    Given the draft on the phone holds a photo
    When the user sends the message
    Then the message shows the photo at its final size at once
    And nothing in the conversation moves when the MC has taken the message

  # Upstream #29143: drop duplicate attachments, as on web.
  @backlog @mobile @priority-high
  Scenario: Duplicate review and question attachments count once
    When the user attaches the same file twice to a review comment or a question answer
    Then only one copy counts towards the attachment limit

  # Upstream #33774: typing before a chip no longer leaves the iOS caret behind.
  @backlog @mobile @priority-high
  Scenario: Autocorrect before an attachment keeps typing in order
    Given the user is typing just before an attached image on iOS
    When the keyboard corrects "im" to "I’m" and the user types " ok"
    Then the text before the image reads "I’m ok"

  # Upstream #35845: pasting an image larger than the 10 MB attachment limit on mobile failed
  # or dropped the attachment silently instead of re-encoding it as JPEG.
  @backlog @mobile
  Scenario: Pasting an oversized image re-encodes and attaches it instead of dropping it
    Given the user copies an image larger than 10 MB on the phone
    When the user pastes the image into the mobile composer
    Then the app re-encodes the image as JPEG under the size limit
    And the image attaches with a visible preview

  # Upstream #35576: tapping Resume queue on mobile inserted a premature continuation turn on a usage-limited provider instead of resuming the queue directly.
  @backlog @mobile
  Scenario: Resuming a paused queue on mobile does not insert an extra continuation turn
    Given a thread on a usage-limited provider has a paused message queue
    When the user taps "Resume queue" in the mobile queue sheet
    Then the queue resumes directly without inserting an extra continuation turn

  # Upstream #33929: on Android three-button navigation, a tall pending-question card placed Submit answers behind the system navigation bar.
  @backlog @mobile
  Scenario: A tall pending-question card on Android stays clear of the navigation bar
    Given a thread on Android has a pending question with many options
    When the user scrolls to the bottom of the question card
    Then "Submit answers" sits above the system navigation bar and remains tappable

  # Upstream #29959: a collapsed one-line mobile composer showed a disabled send arrow instead of Stop while a turn was running.
  @backlog @shared
  Scenario: The collapsed narrow composer shows Stop while a turn is running
    Given a thread has an active turn running on a narrow viewport with the composer unfocused and collapsed
    Then the collapsed composer's primary button shows Stop instead of a disabled send button
    And activating Stop interrupts the running turn

  # Upstream #30853: on Android, an anchored menu opened while the on-screen keyboard was up
  # stayed floating mid-screen after the keyboard closed.
  @backlog @mobile @priority-low
  Scenario: Android menus opened over the keyboard close when the keyboard hides
    Given the user opens an anchored composer menu on Android while the on-screen keyboard is visible
    When the user dismisses the on-screen keyboard
    Then the anchored menu closes instead of staying stranded mid-screen

  # Upstream #36999: opening the model picker or tapping a provider on a touch screen focused the
  # search input and raised the on-screen keyboard every time.
  @backlog @mobile @priority-low
  Scenario: Choosing a provider in the model picker does not raise the phone keyboard
    Given the user opens the model picker on a touch device
    When the user taps a provider in the model picker
    Then the search box is not auto-focused and the on-screen keyboard does not pop up

  # Upstream #36778: switching a mobile draft's branch/worktree while the @path menu was open left
  # suggestions from the previous worktree clickable until the new query settled.
  @backlog @mobile
  Scenario: Switching worktrees clears stale @path suggestions immediately on mobile
    Given the user typed "@src" in a mobile draft and suggestions from the original worktree are shown
    When the user switches the draft to a different worktree in the branch picker
    Then the previous worktree's file suggestions disappear immediately instead of remaining selectable

  # Upstream #28708: the mobile composer showed "This connection cannot control this task" while
  # session permissions were still loading or after a transient network error on reconnect.
  @backlog @mobile
  Scenario: The mobile composer does not claim the connection cannot control a task while permissions load
    Given the mobile client is connecting to an environment the user is allowed to control
    When the session permissions lookup is still in flight or fails transiently on a network blip
    Then the composer does not show the "cannot control this task" read-only banner
