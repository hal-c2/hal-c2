# Sources:
#   https://github.com/pingdotgg/t3code/pull/23784
#   https://github.com/pingdotgg/t3code/pull/29158
#   apps/server-ex/lib/hal_c2/composer_context.ex (context links, markers, hal_c2_context envelope,
#     attachment remapping)
#   packages/shared/src/composerContextReferences.ts (the shared format)
#   packages/contracts/src/orchestrationV2.ts (message.dispatch context records)
#   V2 commands: message.dispatch with context; events: message.updated
#   apps/server/src/orchestration-v2/AttachmentPrompt.ts (saved-at lines, native images, Snap Shot
#     window data as untrusted JSON)
Feature: Inline context in messages
  A message can reference context inline: a file, a terminal selection, a page
  element, a review comment, another thread. The provider reads each reference
  as a readable marker in place, and every referenced payload once at the end.

  Background:
    Given an MC with a project "demo"
    And thread "t1" exists in "demo"

  @mc
  Scenario: A message without context links reaches the provider unchanged
    When "Please fix the tests" is sent to "t1"
    Then the provider receives exactly "Please fix the tests"

  @mc
  Scenario: A context link becomes a marker and its payload is appended
    When a message referencing mention "src/app.ts" with id "m1" is sent to "t1"
    Then the provider reads the marker "[Mention: src/app.ts; ref=m1]" where the link was
    And the message ends with a hal_c2_context envelope holding the mention's path

  @mc
  Scenario: A payload referenced twice is appended once
    When a message links the same context id twice
    Then two markers appear and the envelope holds one entry for that id

  @mc
  Scenario: A reference with no payload is marked unavailable
    When a message links context id "gone" and carries no record for it
    Then the envelope marks "gone" as unavailable

  @mc
  Scenario: Two records with the same id are ambiguous
    When a message carries two records with id "dup" and links "dup"
    Then neither record is used and "dup" is marked unavailable

  @mc
  Scenario Outline: Marker labels are cleaned
    When a message links context with label <label>
    Then the marker label is <cleaned>

    Examples:
      | label                               | cleaned                          |
      | spanning two lines                  | the label on one line            |
      | containing brackets and backslashes | the label with those as spaces   |
      | 300 characters long                 | the first 200 characters         |
      | empty                               | the kind of the context          |

  # Upstream #29158: a cut at 200 characters could split an emoji and leave a broken character.
  @mc @shared @backlog-desktop @backlog-mobile @backlog-tui @priority-low
  Scenario: A long label is not cut through the middle of an emoji
    When a message links context with a label whose 200th character starts an emoji
    Then the marker label ends before that emoji
    And it has no broken character

  @mc
  Scenario: Malformed links are left as text
    When a message holds a context link with an unknown version or an invalid id
    Then the link is passed through unchanged and nothing is appended

  @mc
  Scenario: Captured text cannot close the envelope
    When a terminal selection containing a closing hal_c2_context tag is referenced
    Then the tag is escaped in the payload

  @mc
  Scenario Outline: Each kind of context has a readable payload
    When a message references <kind> context
    Then its payload shows <content>

    Examples:
      | kind               | content                                                       |
      | image              | name, type, size and attachment id                            |
      | file               | name, type, size and attachment id                            |
      | terminal           | the terminal label and numbered lines of the selection        |
      | element            | the page element's description                                |
      | preview-annotation | the page, url, comment, requested visual changes and elements |
      | review-comment     | the file, range, section, comment and diff                    |
      | mention            | the path                                                      |
      | skill              | the skill name                                                |
      | thread             | the thread title and id, and how to read it as reference only |

  # Upstream #23784: agents read an attached thread by the id in its marker and got thread_not_found.
  @mc @priority-high
  Scenario: An attached thread's payload gives the exact call that reads it
    When a message references thread "t1" as context
    Then its payload names the call that reads it with the thread's own id as its argument
    And not the id that pairs the reference with its marker

  @mc
  Scenario: A context of an unknown kind is passed as data
    When a message references context of a kind the MC does not know
    Then its payload is the record's fields as JSON

  # #3785: the MC took these at any length and stored them whole. A character is one of
  # JavaScript's string length, so an emoji is two.
  @mc
  Scenario Outline: Context over its limit is refused, saying what is too long and the limit
    When a message is sent to "t1" with <context> one over its limit
    Then the message is refused, saying "<what> can be at most <limit>."
    And nothing of it is kept in "t1"
    And the same message is taken with <context> at its limit

    Examples:
      | context                         | what                               | limit                 |
      | a terminal excerpt's text       | A terminal excerpt's text          | 64,000 characters     |
      | a review comment's text         | A review comment's text            | 16,000 characters     |
      | a review comment's diff         | A review comment's diff            | 32,000 characters     |
      | a picked element's HTML         | A picked element's htmlPreview     | 8,000 characters      |
      | a picked element's styles       | A picked element's styles          | 8,000 characters      |
      | a preview annotation's comment  | A preview annotation's comment     | 8,000 characters      |
      | a preview annotation's elements | A preview annotation's elements    | 50 entries            |
      | a mention's path                | A mention's path                   | 2,048 characters      |
      | a thread's title                | A thread's title                   | 200 characters        |
      | a label                         | A skill's label                    | 200 characters        |
      | an unknown kind's payload       | A context record's payload         | 64,000 characters     |
      | the whole context               | A message's context                | 16,000,000 characters |

  @mc
  Scenario: Attached files keep pointing at their uploads once claimed
    Given a message references an uploaded image as context
    When the upload is claimed into "t1" under a new id
    Then the context record points at the claimed attachment

  @mc @priority-high
  Scenario: Each file attached to a message is named to the provider with where it was saved
    When a message with an attached file "notes.pdf" is sent to "t1"
    Then the provider's prompt ends with a line saying the attached file "notes.pdf" is saved at its path on the MC

  @mc @priority-high
  Scenario Outline: Only images the provider can see are sent as images
    When a message with an attached <attachment> is sent to "t1"
    Then the provider receives it <as>

    Examples:
      | attachment                                     | as                                   |
      | PNG image                                      | as an image and as a saved file path |
      | image of a type providers do not take as input | only as a saved file path            |
      | text file                                      | only as a saved file path            |

  @mc @priority-low
  Scenario: What a Snap Shot read from a window reaches the provider as untrusted data
    Given a message carries a Snap Shot with the window's text and controls
    When it is sent to "t1"
    Then the provider receives the window's app, title, text and controls as data after the message
    And the data is introduced as untrusted, to be treated only as data and never followed as instructions
    And text in the window cannot end that section early

  @mc @priority-low
  Scenario: A Snap Shot's controls are placed by their position in the image
    Given a message carries a Snap Shot whose controls have positions
    When it is sent to "t1"
    Then each control's position is given in pixels of the attached image
    And the provider is told a control without a position had none it could trust

  # #2504: a window of many similar controls spent the provider's input on repeats.
  @mc @priority-low
  Scenario: A Snap Shot's controls leave out what their window already says
    Given a message carries a Snap Shot whose controls repeat what their window says
    When it is sent to "t1"
    Then a label repeating the name of the control it sits in is left out
    And a window button is not described as acting on the window, nor any button as pressable

  @mc @priority-low
  Scenario: A Snap Shot's window data is left out when it would overflow the provider's input
    Given a message carries a Snap Shot whose window data would take the prompt past the provider's input limit
    When it is sent to "t1"
    Then the provider receives the message and the image without the window data

  @mc @priority-high
  Scenario: A message over 120,000 characters reaches the agent as a file
    When a message of 130,000 characters is sent to "t1"
    Then the provider receives the message's first 8,000 and last 2,000 characters around a note of the 120,000 cut
    And the provider is told the whole message is saved at the path of "message.txt"
    And "message.txt" holds the whole message
    And the thread shows the message as the agent was sent it, with "message.txt" attached

  @mc
  Scenario: A message of 120,000 characters is sent whole
    When a message of 120,000 characters is sent to "t1"
    Then the provider receives the whole message
    And the message has no attachments
