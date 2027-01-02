# Sources:
#   https://github.com/pingdotgg/t3code/pull/38323
#   https://github.com/pingdotgg/t3code/pull/37054
#   https://github.com/pingdotgg/t3code/pull/38096
#   https://github.com/pingdotgg/t3code/pull/37579
#   https://github.com/pingdotgg/t3code/pull/37827
#   https://github.com/pingdotgg/t3code/pull/37768
#   https://github.com/pingdotgg/t3code/pull/37165
#   https://github.com/pingdotgg/t3code/pull/37243
#   https://github.com/pingdotgg/t3code/pull/37179
#   https://github.com/pingdotgg/t3code/pull/35306
#   https://github.com/pingdotgg/t3code/pull/25445
#   https://github.com/pingdotgg/t3code/pull/36435
#   https://github.com/pingdotgg/t3code/pull/31593
#   https://github.com/pingdotgg/t3code/pull/31541
#   https://github.com/pingdotgg/t3code/pull/23166
#   https://github.com/pingdotgg/t3code/pull/30583
#   https://github.com/pingdotgg/t3code/pull/29834
#   https://github.com/pingdotgg/t3code/pull/33341
#   https://github.com/pingdotgg/t3code/pull/34181
#   https://github.com/pingdotgg/t3code/pull/32702
#   https://github.com/pingdotgg/t3code/pull/34479
#   https://github.com/pingdotgg/t3code/pull/27837
#   https://github.com/pingdotgg/t3code/pull/27741
#   https://github.com/pingdotgg/t3code/pull/18322
#   https://github.com/pingdotgg/t3code/pull/19465
#   https://github.com/pingdotgg/t3code/pull/24022
#   https://github.com/pingdotgg/t3code/pull/14834
#   https://github.com/pingdotgg/t3code/pull/18310
#   https://github.com/pingdotgg/t3code/pull/18845
#   https://github.com/pingdotgg/t3code/pull/17821
#   https://github.com/pingdotgg/t3code/pull/8415
#   https://github.com/pingdotgg/t3code/pull/20024
#   https://github.com/pingdotgg/t3code/pull/21519
#   https://github.com/pingdotgg/t3code/pull/19671
#   https://github.com/pingdotgg/t3code/pull/14360
#   https://github.com/pingdotgg/t3code/pull/16619
#   https://github.com/pingdotgg/t3code/pull/19107
#   https://github.com/pingdotgg/t3code/pull/16828
#   https://github.com/pingdotgg/t3code/pull/19350
#   https://github.com/pingdotgg/t3code/pull/19357
#   https://github.com/pingdotgg/t3code/pull/15210
#   https://github.com/pingdotgg/t3code/pull/20102
#   docs/user/composer.md (slash commands, skills, context references, pull requests, threads, citing)
#   https://github.com/pingdotgg/t3code/pull/13450 (focus returns to the draft after a quote's comment)
#   https://github.com/pingdotgg/t3code/pull/22922
#   docs/internals/composer-context-references.md
#   apps/server-ex/lib/hal_c2/composer_context.ex (provider envelope, attachment remapping, quoted replies)
#   packages/qml/HalC2/Bricks/Composer.qml (@file, $skill and /command suggestions)
#   https://github.com/hal-c2/hal-c2/issues/1348 (the $ menu showed none of a folder's skills)
#   apps/desktop-qt/src/native/ComposerController.cpp (terminal excerpts as context records on send, quoted replies)
#   packages/qml/HalC2/Bricks/Markdown.qml (Cite on a selection of a reply)
#   packages/shared/src/assistantCitations.ts (citation links, the provider's view)
#   packages/shared/src/composerPullRequestMatches.ts (pull request suggestion order and scope)
#   packages/shared/src/composerInlineTokens.ts (scoped package names stay text)
#   apps/desktop-qt/tests/tst_ComposerKeyboard.qml (suggestion keys)
#   apps/web/src/composer-logic.ts (trigger kinds, built-in slash commands)
#   apps/web/src/components/chat/composerSlashCommandSearch.ts
#   apps/web/src/components/chat/ComposerCommandMenu.tsx
#   apps/web/src/components/chat/ChatComposer.tsx (menu empty states, reference paste failures)
#   apps/web/src/components/ChatView.tsx (/plan, /default, /feedback)
#   packages/contracts/src/settings.ts (showSkillsInSlashMenu)
#   apps/web/src/components/files/FilePreviewPanel.tsx, apps/web/src/reviewCommentContext.ts (file line comments)
#   apps/web/src/components/files/fileTreeDragMention.ts, apps/web/src/components/chat/composerMentionDrag.ts
#   apps/web/src/components/preview/PreviewView.tsx, packages/contracts/src/ipc.ts (preview annotations)
#   apps/web/src/components/contextPresentationRegistry.ts (element and annotation details)
#   apps/web/src/components/ChatView.tsx (/usage-limits panel lifetime, /feedback dispatch)
#   packages/client-runtime/src/state/threadFeedback.ts, apps/web/src/components/chat/ComposerFeedback.tsx
#   packages/client-runtime/src/composerThreadItems.ts (thread suggestions after @)
#   packages/client-runtime/src/providerSkills.ts (skill and slash command menus, per-folder skills, display names)
#   apps/web/src/providerSkillSearch.ts (which skills are offered, their order, where each comes from)
#   apps/web/src/components/chat/composerMenuHighlight.ts (the highlighted suggestion while results arrive)
#   apps/web/src/composer-editor-mentions.ts (text that only looks like a reference)
#   apps/web/src/components/composerInlineTokenPaste.ts, apps/web/src/components/chat/composerContextUndo.ts
#   apps/mobile/src/features/threads/ThreadFeed.tsx (Copy message carries the message's context references)
#   apps/web/src/components/composerContextPresentation.tsx, apps/web/src/components/contextChipParts.tsx,
#   apps/web/src/components/ThreadContextChip.tsx (what a reference shows and opens)
#   apps/web/src/composerDraftStore.ts (where context added from another panel lands in the draft)
#   https://github.com/pingdotgg/t3code/pull/28209
#   https://github.com/pingdotgg/t3code/pull/26201
#   https://github.com/pingdotgg/t3code/pull/26269
#   https://github.com/pingdotgg/t3code/pull/25066
#   https://github.com/pingdotgg/t3code/pull/21537
#   https://github.com/pingdotgg/t3code/pull/23447
#   https://github.com/pingdotgg/t3code/pull/29013
#   https://github.com/pingdotgg/t3code/pull/30345
#   https://github.com/pingdotgg/t3code/pull/31207
#   https://github.com/pingdotgg/t3code/pull/28667
#   https://github.com/pingdotgg/t3code/pull/30714
#   https://github.com/pingdotgg/t3code/pull/32471
#   https://github.com/pingdotgg/t3code/pull/33990
#   https://github.com/pingdotgg/t3code/pull/33440
#   https://github.com/pingdotgg/t3code/pull/28084
#   https://github.com/pingdotgg/t3code/pull/26311
#   https://github.com/pingdotgg/t3code/pull/22148
#   https://github.com/pingdotgg/t3code/pull/33124
#   https://github.com/pingdotgg/t3code/pull/28352
#   https://github.com/pingdotgg/t3code/pull/35137
#   https://github.com/pingdotgg/t3code/pull/36104
#   https://github.com/pingdotgg/t3code/pull/27851
#   https://github.com/pingdotgg/t3code/pull/27414
#   https://github.com/pingdotgg/t3code/pull/35701

Feature: Referencing files, skills, commands and context
  The user pulls things into a message by typing a trigger character or by
  bringing context from elsewhere in the app. References stay readable in the
  draft and arrive at the provider in a form it understands.

  Background:
    Given a project with an open thread

  @desktop @priority-high
  Scenario Outline: A trigger character offers matching suggestions
    Given the project has the files "src/components/Button.tsx", "src/config.ts" and "README.md"
    And the provider offers the skills "review" and "release-notes"
    When the user types "<typed>" into the composer
    Then the user is offered <suggestions>

    Examples:
      | typed     | suggestions                           |
      | @src/co   | files and folders matching "src/co"   |
      | $rev      | skills matching "rev"                 |
      | /mo       | commands matching "mo"                |

  @desktop @priority-high
  Scenario: Choosing a file suggestion puts the file into the draft
    Given the project has the file "README.md"
    And the user has typed "@read"
    When the user chooses "README.md" from the suggestions
    Then the draft references "README.md"

  @desktop @priority-high
  Scenario: Dismissing suggestions does not send the message
    Given the user is offered suggestions
    When the user dismisses them with Escape
    Then no suggestion is inserted
    And nothing has been sent

  @tui @priority-high
  Scenario: The terminal client offers file, skill and command suggestions
    When the user types "@src" in the prompt
    Then the user is offered files and folders matching "src"

  @desktop @priority-high
  Scenario Outline: Provider commands only apply at the start of a message
    Given the provider offers the command "compact"
    When the user types "<typed>" into the composer
    Then <outcome>

    Examples:
      | typed                 | outcome                                    |
      | /compact              | the provider command "compact" is offered  |
      | please /compact       | no provider command is offered             |
      | please /model         | the built-in model command is offered      |

  @desktop
  Scenario Outline: A slash typed after other text keeps its menu open while it heads for a name
    Given the provider offers the command "compact"
    And the provider offers the skill "review"
    When the user types "<typed>" into the composer
    Then no provider command is offered
    And a built-in command or skill is offered

    Examples:
      | typed                |
      | Please use /         |
      | Please use /mo       |
      | Please use /ski      |
      | Please use /skill    |
      | Please use /skill:re |

  # Upstream #19107: a slash typed after other text searches skills, so a skill can be chipped mid-sentence.
  @shared
  Scenario: A slash typed after other text searches skills
    Given the provider offers the skill "review"
    When the user types "Please use /rev" into the composer
    Then the skill "review" is offered
    When the user chooses it
    Then the draft reads "Please use " followed by the skill "review"

  # Differs from the web on purpose: its composer opens the menu for "/thread" too, matching
  # descriptions and fuzzily, so Enter takes /model or /plan there and the message is not sent.
  @shared
  Scenario Outline: A slash typed after other text that starts no name is sent as typed
    Given the Build and Plan toggle setting is on
    And the provider offers the skill "template"
    When the user types "<typed>" into the composer
    Then no slash command or skill suggestions are offered
    And pressing Enter sends the draft with "<typed>" as typed

    Examples:
      | typed               |
      | summarise /thread   |
      | fix /this           |
      | look in /tmp        |
      | that'll go great /s |

  @desktop @priority-high
  Scenario: A slash after leading spaces is still the start of the message
    Given the provider offers the command "compact"
    When the user types "  /compact" into the composer
    Then the provider command "compact" is offered

  # Upstream #19671: a path typed in the composer offers no slash suggestions.
  @shared
  Scenario: A path typed in the composer does not open the slash menu
    When the user types "run /tmp/build.sh" into the composer
    Then no slash command or skill suggestions are offered

  @desktop @priority-high
  Scenario Outline: Choosing a built-in command acts at once and leaves no text behind
    Given the Build and Plan toggle setting is on
    And the thread is <mode>
    When the user chooses the built-in command "<command>"
    Then <outcome>
    And "<command>" is removed from the draft

    Examples:
      | command  | mode     | outcome                                  |
      | /plan    | building | the thread switches to planning          |
      | /default | planning | the thread switches back to building     |
      | /model   | building | the user is asked to choose a model      |

  # Upstream #27837: "/Model" opened the model picker but "/Model opus" closed it.
  @backlog @desktop
  Scenario Outline: The model command with a search opens the model picker in any case
    When the user types "<typed>"
    Then the model picker is open, searching for "opus"

    Examples:
      | typed       |
      | /model opus |
      | /Model opus |
      | /MODEL opus |

  @backlog @desktop
  Scenario: Pull requests are found by number or by title
    Given the project's repository has pull request 42 "Fix login"
    When the user types "#login"
    Then pull request 42 "Fix login" is offered
    When the user chooses it
    Then the draft references pull request 42

  # Upstream #37827: "(#" and "[#" did not offer pull requests, and the bracket was lost when one was chosen.
  @backlog @shared
  Scenario Outline: Pull requests are offered right after an opening bracket
    Given the project's repository has pull request 42 "Fix login"
    When the user types "see <bracket>#42"
    Then pull request 42 is offered
    When the user chooses it
    Then the draft references pull request 42 with "<bracket>" kept in front of it
    And a closing bracket typed after it stays too

    Examples:
      | bracket |
      | (       |
      | [       |
      | {       |
      | 【      |

  # Legacy: packages/shared/src/composerPullRequestMatches.ts (filterComposerPullRequestMatches)
  @backlog @desktop
  Scenario: A pull request typed in full is offered first even among many matches
    Given the project's repository has many pull requests whose numbers contain "12"
    And pull request 12 is not the most recently updated of them
    When the user types "#12"
    Then pull request 12 is the first suggestion
    And the other matches follow, most recently updated first

  # Legacy: packages/shared/src/composerPullRequestMatches.ts (filterComposerPullRequestMatches)
  @backlog @desktop
  Scenario: Pull requests of another project's repository are not suggested
    Given another project in the environment has a pull request 42 in a different repository
    When the user types "#42" in a thread of this project
    Then only this project's repository pull requests are offered

  @backlog @desktop @mobile
  Scenario: A pull request linked to the thread is suggested whatever its repository
    Given the thread links pull request 4 of "owner/repo-b"
    And the project's repository "owner/repo-a" has its own pull request 4
    When the user types "#4"
    Then both are suggested, the linked one naming "owner/repo-b"
    And a linked pull request whose details have not loaded yet is not suggested

  # Upstream #26269: typing words after "#" left out the thread's linked pull requests unless the
  # search returned them. Linked ones matching the words (title, branch, repository or number)
  # come first and show at once; the search's results follow when they arrive.
  @backlog @desktop @mobile
  Scenario: Pull requests linked to the thread come first for a typed word
    Given the thread links the pull request "Fix doctor checks" on the branch "doctor-fix"
    And the repository has newer pull requests about "doctor" that are not linked
    When the user types "#doctor"
    Then "Fix doctor checks" is suggested before the search's results come back
    And it stays first once the other matches are listed below it

  # Legacy: packages/shared/src/composerInlineTokens.ts (SCOPED_PACKAGE_REFERENCE_REGEX)
  @backlog @desktop
  Scenario: An npm package name after an at sign stays text
    When the draft reads "install @acme/widgets first"
    Then "@acme/widgets" is not shown as a project file

  # Upstream #16619: a path pasted after "@" was read as markdown, so "__" pairs turned bold
  # and the agent got "@src/**test**.tsx".
  @backlog @desktop
  Scenario: A path pasted after an at sign is kept as typed
    Given the user has typed "@" in the draft
    When the user pastes "src/__test__.tsx and **this**"
    Then the draft sends "@src/__test__.tsx" unchanged
    And "this" is still bold

  # Upstream #8415: a pasted "@foo(bar)" became a file reference.
  @backlog @desktop @mobile @priority-low
  Scenario Outline: A pasted decorator call stays as text
    When the user pastes "<text>" into the draft
    Then the draft holds "<text>" as typed, with no file reference

    Examples:
      | text                   |
      | @foo(bar)              |
      | @app.route("/users")   |
      | @écrire(option)        |

  @backlog @desktop @priority-high
  Scenario: Another thread on the same MC can be referenced
    Given the environment has a thread "Auth refactor"
    When the user references the thread "Auth refactor"
    Then the draft references "Auth refactor"
    And the agent can read that thread's history

  # Upstream #26201: a thread on a machine the composer's environment can reach (upstream's linked
  # machines; for HAL-C2, another machine of the MC's cluster) is offered and attached like a local one.
  @backlog-desktop @backlog-mobile @shared @priority-high
  Scenario: The thread picker offers threads on the other machines of the cluster
    Given the machine "beast" is in the MC's cluster and has a thread "Deploy the API"
    When the user types "@Deploy" in a draft on this machine
    Then "Deploy the API" is offered as a thread on "beast"
    When the user picks it
    Then the draft references "Deploy the API" on "beast"
    And the message can be sent

  # Upstream #37243: older settled threads of a linked machine were missing from the picker though older local ones were found.
  @backlog @shared
  Scenario: An older settled thread on another machine of the cluster is found by its title
    Given the machine "beast" is in the MC's cluster and has the thread "Rotate the keys", settled so long ago that the thread list does not load it
    When the user types "@Rotate" in a draft on this machine
    Then "Rotate the keys" is offered as a thread on "beast"

  # Upstream #26201: a pasted or dropped reference to a cluster machine's thread stays a live reference.
  @backlog-desktop @backlog-mobile @shared
  Scenario: A reference to a thread on another machine of the cluster pastes as a live reference
    Given the user copied a reference to "Deploy the API" on the cluster machine "beast"
    When the user pastes it into a draft on this machine
    Then the draft references "Deploy the API" on "beast"
    And it is not marked as unreadable

  @backlog @desktop
  Scenario: A thread from another environment cannot be referenced
    Given a thread "Remote work" lives in a different environment
    When the user tries to reference it
    Then the user is told the agent can only read threads on its own server
    And the draft is unchanged

  # Upstream #18310: moving a draft to another environment kept references the agent there cannot
  # read; they are marked and the message waits until they are removed or the draft moves back.
  @backlog @desktop
  Scenario: A draft moved to another environment cannot send the threads it references
    Given the draft references "Auth refactor" on "laptop"
    When the user moves the draft to run on "desktop"
    Then the reference to "Auth refactor" is marked as unreadable on "desktop"
    And the message cannot be sent, and the draft is kept
    When the user moves the draft back to "laptop"
    Then the message can be sent
    And Auto balance only picks a machine that holds every referenced thread

  # Upstream #18322: a phone draft aimed at another machine still sent the thread it referenced.
  @backlog @mobile
  Scenario: A phone draft aimed at another machine does not send threads that machine cannot read
    Given the new task references "Auth refactor" on "laptop"
    When the user aims the task at "desktop"
    Then the task is not sent with the reference to "Auth refactor"
    And the user is told "Auth refactor" cannot be read on "desktop"

  # Upstream #18322: pasted references to another machine's threads used up the context limit.
  @backlog @mobile @priority-low
  Scenario: Threads pasted from another machine stay as text the user is told about
    Given the user copied a message referencing "Remote work" from another machine
    When the user pastes it into a draft on "laptop"
    Then "Remote work" stays in the text as an unavailable reference
    And it does not count toward the draft's context limit
    And the user is told "Remote work" could not be attached

  @backlog @desktop
  Scenario: A thread dropped from another environment is attached as its transcript
    Given a thread "Remote work" lives in a different environment
    When the user drops "Remote work" onto the composer
    Then the draft attaches a saved transcript of "Remote work" with its history and tool output
    And the message cannot be sent until the transcript has loaded
    And a transcript over the file limit is refused saying it is too large
    But a thread dropped from the same environment is referenced live

  # Upstream #20024: a thread dropped on the composer lands in the draft of the thread on
  # screen, not the one the composer first opened for.
  @backlog @desktop
  Scenario: A thread dropped after switching threads lands in the visible draft
    Given the user opened thread "Alpha" and then switched to thread "Beta"
    When the user drops the thread "Auth refactor" onto the composer
    Then the draft of "Beta" references "Auth refactor"
    And the draft of "Alpha" is unchanged

  @desktop
  Scenario: Part of an assistant response can be quoted with a comment
    Given the assistant replied with a paragraph about caching
    When the user cites that paragraph in the composer
    Then the draft carries the quoted paragraph
    And the user can add a comment to it

  # Upstream #35306: the phone could not quote an agent's reply, nor edit or follow a quote.
  @backlog @mobile
  Scenario: The user quotes part of a reply on the phone
    Given the user selected a sentence of the agent's reply on the phone
    When the user cites it
    Then the draft carries the sentence as a quote
    And from the quote the user can write or change its comment, copy it, remove it or go to the reply
    But a quote in a message already sent can only be read, copied and followed

  # Upstream #35306: a quote of a repeated sentence pointed at whichever copy came first.
  @backlog @mobile @priority-low
  Scenario: Quoting a sentence that appears twice asks which one is meant
    Given the agent's reply holds "Run the tests." in two places
    When the user selects one of them on the phone and cites it
    Then the user is asked which of the two it is, each shown in its surrounding text
    And going to the quote's source leads to the one chosen

  # Upstream #13450: the keyboard returns to the draft after a quote's comment is saved.
  @desktop @backlog
  Scenario: Saving a quote's comment returns the keyboard to the draft
    Given the user is writing the comment on a quote in the draft
    When the user saves the comment
    Then the caret is in the draft right after the quote

  # Upstream #37579: Tab and Enter after writing a quote's comment threw the comment and the quote away.
  @backlog @desktop
  Scenario: Tab from a quote's comment never lands on cancelling it
    Given the user wrote "agreed" as the comment on a new quote
    When the user presses Tab until saving is reached and presses Enter
    Then the quote is in the draft with the comment "agreed"
    And cancelling was not among the controls Tab went through, though Escape still cancels

  # Upstream #16828: cancelling left the space inserted with the quote, hiding the hint.
  @backlog @desktop
  Scenario Outline: Cancelling the comment on a new quote puts the draft back as it was
    Given the draft reads "<before>" with the caret at "|"
    When the user cites the assistant's words "brown fox"
    And the user cancels the quote's comment
    Then the draft reads "<after>"

    Examples:
      | before        | after       |
      | \|            |             |
      | Hello\|       | Hello       |
      | Hello\| world | Hello world |

  @backlog @desktop @priority-high
  Scenario: A quote's unsaved comment survives a question from the agent
    Given the user is writing the comment "check this" on a quote and has not saved it
    When the agent asks a question and the user answers it
    Then the quote in the draft keeps the comment "check this"
    And sending the draft includes the comment

  # Shift+Tab only does this directly after a quote; elsewhere it keeps switching build and plan.
  @desktop @backlog
  Scenario: Shift+Tab from just after a quote reaches the quote's comment control
    Given the caret is directly after a quote in the draft
    When the user presses Shift+Tab
    Then the quote's comment control has focus
    When the user presses Tab
    Then the caret is directly after the quote again

  @desktop
  Scenario: A quoted response is sent with its comment
    Given the draft quotes the assistant's paragraph about caching with the comment "Too slow?"
    When the user sends "Can we fix this?"
    Then the message starts with "Can we fix this?"
    And the message cites the paragraph with the comment "Too slow?"
    And the draft no longer quotes it

  # Upstream #29013: the place to return to kept the quote's source, so closing Settings or Usage
  # scrolled the thread back up to it.
  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: Leaving Settings after going to a quote's source keeps the thread where the user left it
    Given the user went to the source of a quote in a sent message
    And then scrolled to the end of the thread
    When the user opens Settings or Usage and closes it again
    Then the thread is still at its end and does not jump back to the quote's source

  @desktop
  Scenario: A stashed quote is listed by its text
    Given the draft quotes the assistant's paragraph about caching with the comment "Too slow?"
    When the user stashes the prompt
    Then the stash lists the prompt by the quoted paragraph and its comment

  @mc
  Scenario: The provider reads a quoted response as reference material
    Given a message quotes an earlier assistant response with the comment "Too slow?"
    When the message is sent to the provider
    Then the provider reads a numbered citation in place of the quote
    And the quoted text and the comment follow the message as citation data

  @desktop
  Scenario: A terminal excerpt is sent as a reference with its text
    Given the draft holds an excerpt from "Terminal 1" lines 3 to 5
    When the user sends "Why does this fail?"
    Then the message references the excerpt "Terminal 1 lines 3-5"
    And the message starts with "Why does this fail?"
    And the message carries the excerpt's text
    And the draft no longer holds it

  @desktop
  Scenario: A terminal excerpt can be sent on its own
    Given the user adds line 7 of "Terminal 2" to the chat
    When the user sends ""
    Then the message references the excerpt "Terminal 2 line 7"

  @desktop
  Scenario: A removed terminal excerpt is not sent
    Given the draft holds an excerpt from "Terminal 1" lines 3 to 5
    When the user removes that excerpt
    And the user sends "Never mind the output"
    Then the message starts with "Never mind the output"
    And the message carries no excerpt

  @desktop
  Scenario: A send the MC rejects gives its terminal excerpt back
    Given the MC refuses "message.dispatch" with "Provider unavailable"
    And the draft holds an excerpt from "Terminal 1" lines 3 to 5
    When the user sends "Why does this fail?"
    Then the user sees an "error" toast "Failed to send message" saying "Provider unavailable"
    And the composer shows that excerpt with its terminal and lines

  @backlog @desktop
  Scenario: Copied references survive being pasted into another draft
    Given a draft references the terminal excerpt "npm test output"
    When the user copies that text and pastes it into another thread's draft
    Then the other draft references "npm test output" as well

  # Upstream #21537: copied context whose text held an apostrophe pasted as a bare link.
  @backlog @desktop @mobile
  Scenario: Copied references with an apostrophe survive a paste through another app
    Given a draft references the terminal excerpt "error: can't find module"
    When the user copies that text and it reaches another draft only as rich text
    Then the other draft references "error: can't find module" as well

  @backlog @mobile @priority-low
  Scenario: Copying a sent message brings its references along
    Given the user sent "look at this" with a reference to "src/cart.ts"
    When the user copies that message from the thread
    And pastes it into another draft
    Then the other draft holds "look at this" and the reference to "src/cart.ts"

  @backlog @mobile @priority-low
  Scenario: Copying a sent message without references puts only its text on the clipboard
    Given the user sent "look at this" with no references
    When the user copies that message from the thread
    Then "look at this" is on the clipboard

  @backlog @desktop
  Scenario: A pasted reference whose source is unreachable is marked unresolved
    Given the user copied a reference from an environment that is now disconnected
    When the user pastes it into a draft
    Then the reference is marked unresolved
    And the user is told the environment it came from is not connected

  @mc
  Scenario: References reach the provider as labelled markers with their content appended
    Given a message "Look at README" references the file README.md
    When the message is sent to the provider
    Then the provider reads a marker naming the file README in place of the reference
    And the referenced content follows the message in a context envelope

  @mc
  Scenario: Referenced content cannot close the context envelope
    Given a terminal excerpt reference whose label contains "</hal_c2_context>"
    When the message is sent to the provider
    Then that text is escaped so the provider does not read it as the end of the context

  @backlog @desktop
  Scenario: A comment on lines of an open file goes into the draft
    Given the user is reading "src/cart.ts"
    When the user comments "Why is this rounded?" on lines 12 to 14
    Then the draft carries a file comment on "src/cart.ts" lines 12 to 14
    And sending the message gives the provider the comment with those lines of the file

  @backlog @desktop
  Scenario: A file comment follows its lines when the file is edited
    Given the draft carries a comment on line 12 of "src/cart.ts"
    When the user inserts two lines above line 12 in the file
    Then the draft's comment points at line 14 of "src/cart.ts"

  @backlog @desktop
  Scenario: Deleting a comment in the file removes it from the draft
    Given the draft carries a comment on line 12 of "src/cart.ts"
    When the user deletes that comment in the file
    Then the draft no longer carries the comment

  @backlog @desktop
  Scenario: Dragging a file from the file tree references it
    When the user drags "src/app.ts" from the file tree onto the composer
    Then the draft references the file "src/app.ts"
    And "src/app.ts" is not opened or left selected in the tree

  @backlog @desktop
  Scenario: Dragging a selection from the file tree references every selected entry
    Given "src/app.ts" and the folder "src/lib" are selected in the file tree
    When the user drags "src/app.ts" onto the composer
    Then the draft references "src/app.ts" and the folder "src/lib"

  # Upstream #38096: Windows gives Explorer the file too, where only macOS did.
  # Upstream #37768: file references in messages and the composer can be dragged into Finder on a Mac.
  @desktop @backlog @priority-low
  Scenario Outline: A file named in the conversation is dragged out into another app
    Given <place> names the file "report.pdf" of a project on this machine
    When the user drags it into the system's file manager or another app that takes files
    Then that app receives a copy of the file
    And the file stays in the project

    Examples:
      | place              |
      | an agent's reply   |
      | a sent message     |
      | the draft          |

  # Upstream #37768: only files on this machine can be dragged out.
  @desktop @backlog @priority-low
  Scenario: A file on another machine is not dragged out as a file
    Given an agent's reply names a file of a project on another machine
    When the user drags it out of the window
    Then no file is handed to the other app
    And clicking the file still opens it in HAL-C2

  @backlog @desktop
  Scenario Outline: A preview annotation is attached or sent
    Given the user annotated the page "Checkout" in the preview with "Make this button blue"
    When the user chooses to <submission> the annotation
    Then <result>

    Examples:
      | submission | result                                                                              |
      | attach     | the draft carries the annotation with the page, the comment and a picked-area image |
      | send       | a message carrying the annotation is sent right away                                |

  @backlog @desktop
  Scenario: An annotation whose screenshot fails is kept without it
    Given the user annotated a picked element in the preview
    When capturing the element's screenshot fails
    Then the draft carries the annotation without a screenshot
    And the user is told the element could not be captured

  # Upstream #14360: annotations made after a preview reload no longer replace earlier ones
  @backlog @desktop
  Scenario: Annotations made after the preview reloads are added beside the earlier ones
    Given the draft holds an annotation of the preview
    When the preview reloads and the user annotates it again
    Then the draft holds both annotations

  # Upstream #30345: an annotation comment cut at 47 characters could keep half an emoji in its chip,
  # the reference sent with the message, and a title seeded from it.
  @backlog @desktop @priority-low
  Scenario: A long annotation comment's chip is cut before an emoji, not through it
    Given the user annotated the preview with a comment of 60 characters with an emoji at the 47th
    When the annotation is attached to the draft
    Then its chip label is cut before the emoji and ends in "…"
    And the message sent with it names the annotation the same way

  # Upstream #24022: Annotate did nothing on a PDF open in the preview.
  @backlog @desktop
  Scenario: A PDF open in the preview can be annotated
    Given the preview shows the PDF "spec.pdf"
    When the user starts annotating
    Then the Region tool is picked
    And a region the user drags over the PDF is marked
    And Escape and the tool keys reach the annotation, not the PDF viewer
    And once annotating ends the PDF scrolls and takes clicks again

  @backlog @desktop
  Scenario: The user opens an annotation from the draft to read it in full
    Given the draft carries an annotation of the page "Checkout"
    When the user opens the annotation
    Then the user sees the page, the comment, the picked elements and the requested style changes

  @backlog @desktop @priority-low
  Scenario: /usage-limits closes once the agent spends quota again
    Given the user opened "/usage-limits" in a Codex thread
    When the agent resumes after the user answers its approval request
    Then the limits shown above the composer close

  @backlog @desktop @priority-low
  Scenario: /usage-limits closes when the user switches model
    Given the user opened "/usage-limits" in a Codex thread
    When the user switches the thread to Claude
    Then the limits shown above the composer close

  @backlog @desktop @priority-low
  Scenario: /usage-limits is left to providers without limits in HAL-C2
    Given a thread on a provider whose limits HAL-C2 does not know
    When the user sends "/usage-limits"
    Then "/usage-limits" is sent to the provider as a message

  @backlog @desktop @priority-low
  Scenario: /usage-limits with nothing to show says so and keeps the draft
    Given a Codex thread whose limits HAL-C2 has not been able to read
    When the user sends "/usage-limits"
    Then the user sees an "info" toast "Usage limits are unavailable for this provider"
    And nothing is sent to the provider and the draft still reads "/usage-limits"

  @backlog @desktop @tui @priority-low
  Scenario: /feedback in a Codex thread sends feedback to OpenAI
    Given a Codex thread that has run a turn
    When the user sends "/feedback The agent stopped early"
    Then the draft is cleared and the user sees that feedback is being sent to OpenAI
    And once it is sent the user sees the feedback thread id and can copy it

  @backlog @desktop @tui @priority-low
  Scenario: /feedback before the first Codex turn is refused
    Given a Codex thread with no messages yet
    When the user sends "/feedback"
    Then the user is told to send a message before submitting feedback

  @backlog @desktop @tui @priority-low
  Scenario: Feedback that fails to upload says why
    Given a Codex thread that has run a turn
    When the user sends "/feedback" and the upload fails
    Then the user is told the feedback could not be sent to OpenAI and why
    And the user can dismiss the notice

  @backlog @desktop @tui @priority-low
  Scenario Outline: /feedback is an ordinary message outside a plain Codex draft
    Given <situation>
    When the user sends "/feedback slow"
    Then "/feedback slow" is sent to the agent as a message

    Examples:
      | situation                                  |
      | a Claude thread                            |
      | a Codex draft that carries an image        |

  # Upstream #36435: a bare @ lists workspace files before a search term.
  @backlog-desktop @backlog-mobile @shared @priority-high
  Scenario: A bare @ lists workspace files before a search term
    Given the open project's workspace contains files
    When the user types "@" in the composer
    Then the user can choose a workspace file immediately

  @desktop @mobile
  Scenario: A bare @ opens the menu and says nothing matches
    Given a project with an open thread
    When the user types "@" into the composer
    Then the suggestion list says "No matching files or folders."

  @desktop @mobile
  Scenario: The @ menu says it cannot search while the environment is away, and answers when it returns
    Given a project with an open thread
    And the environment of the open thread is unreachable
    When the user types "@zzz" into the composer
    Then the suggestion list says "Can't search files right now."
    When the environment of the open thread is reachable again
    Then the suggestion list says "No matching files or folders."

  @desktop
  Scenario Outline: A suggestion list with nothing to offer says why
    When the user types "<typed>" and <situation>
    Then the suggestion list says "<message>"

    Examples:
      | typed | situation                                    | message                                             |
      | $zzz  | no skill matches                             | No skills found. Try / to browse provider commands. |
      | @zzz  | no file or folder matches                    | No matching files or folders.                       |
      | /zzz  | no command matches                           | No matching command.                                |

    # The desktop has no pull request suggestions yet.
    @backlog
    Examples: Pull requests
      | typed | situation                                    | message                                             |
      | #zzz  | no pull request matches                      | No pull request matches zzz.                        |
      | #     | the repository has no pull requests          | No pull requests found in this repository.          |
      | #     | the project has no repository on a code host | Pull requests are not available for this project.   |
      | #     | the code host cannot be read                 | Pull requests could not be read for this project.   |

  @desktop
  Scenario Outline: A suggestion list that is still looking says what it is looking for
    When the user types "<typed>" and the <items> have not come back yet
    Then the suggestion list says "<message>"

    Examples:
      | typed  | items         | message                       |
      | @cart  | files         | Searching workspace files...  |

    # The desktop's skills come with the provider, so there is no skill search to wait on,
    # and it has no pull request suggestions yet.
    @backlog
    Examples: Skills and pull requests
      | typed  | items         | message                       |
      | $rev   | skills        | Searching workspace skills... |
      | #login | pull requests | Finding pull request...       |

  # Upstream #28209: a project skill typed straight after opening a thread was "No matching
  # command." until the project's skills arrived, though it existed.
  @backlog @desktop @mobile
  Scenario: A project skill typed before the project's skills arrive is not reported missing
    Given the project "shop" has the skill "caveman"
    And the user has just opened a thread in "shop" and its skills are still being read
    When the user types "/caveman"
    Then the suggestion list says "Searching workspace skills..."
    And once the skills arrive "caveman" is offered
    And the list never says "No matching command." while they are being read

  @desktop
  Scenario: The suggestion list is walked with the arrow keys and wraps at its ends
    Given the user typed "@s" and three files are offered
    When the user presses Up on the first suggestion
    Then the last suggestion is highlighted
    When the user presses Down
    Then the first suggestion is highlighted

  # Upstream #37179: in a short window the last suggestion stayed cut off and the first could end up above the screen.
  @backlog @desktop
  Scenario: Every suggestion can be reached in a short window
    Given the user typed "@" and more files are suggested than fit above the composer
    When the window is made so short that only a few suggestions fit
    Then the whole suggestion list is inside the window
    And scrolling brings the first and the last suggestion fully into view
    And each of them can be chosen with a click

  @desktop @priority-high
  Scenario Outline: Enter or Tab takes the highlighted suggestion
    Given the user typed "@read" and "README.md" is highlighted
    When the user presses <key>
    Then the draft references "README.md"
    And nothing is sent

    Examples:
      | key   |
      | Enter |
      | Tab   |

  @backlog @desktop
  Scenario: The highlighted suggestion stays put while more results arrive
    Given the user typed "@cart" and moved the highlight to the second file
    When more files matching "cart" arrive
    Then the same file is still highlighted
    When the user types one more letter
    Then the first suggestion is highlighted

  # Upstream #18845: a suggestion from an older search replaced the newer text; it is now refused
  # until results for the current text arrive.
  @backlog-desktop @backlog-mobile @shared
  Scenario Outline: A suggestion left from an earlier search does not replace what the user typed since
    Given the user typed "@bin" and "bin.ts" is suggested
    And the user typed on to "@Migrations" before new results arrived
    When the user takes "bin.ts" with <input>
    Then the draft still reads "@Migrations"
    And the suggestions for "@Migrations" can be taken once they arrive

    Examples:
      | input |
      | Click |
      | Enter |
      | Tab   |

  @desktop
  Scenario: Suggestions are ordered by how closely their name matches
    Given the provider offers the commands "review", "review-pr" and "code-review" and the skill "pre-review"
    When the user types "/review" into the composer
    Then "review" is offered first, then "review-pr", then "code-review" and "pre-review"

  @desktop
  Scenario: Equally good matches list built-in commands, then provider commands, then skills
    Given the provider offers a command and a skill that both match "/mo" as well as "/model" does
    When the user types "/mo" into the composer
    Then "/model" is offered before the provider command, and the skill last

  @desktop
  Scenario: A skill offered among the slash commands is named as a skill
    Given skills are shown in the slash menu
    And the provider offers the skill "review"
    When the user types "/skill" into the composer
    Then the suggestion "/skill:review" is offered
    When the user chooses it
    Then the draft references the skill "review"

  @desktop
  Scenario: Each skill is offered once, and only if the user may run it
    Given the provider reports the skill "review" from two places and a skill "internal" the user may not run
    When the user types "$" into the composer
    Then the skill "review" is offered once
    And the skill "internal" is not offered

  # Legacy: packages/client-runtime/src/providerSkills.ts (getProviderSlashCommandsForSlashMenu)
  @desktop
  Scenario: A provider command named like a skill that is offered is not listed twice
    Given skills are shown in the slash menu
    And the provider offers the skill "review" and also a command "review"
    When the user types "/review" into the composer
    Then "review" is offered once, as the skill

  # Legacy: packages/client-runtime/src/providerSkills.ts (resolveProviderSkillsForCwd, resolveProviderSlashCommandsForCwd)
  @desktop @tui
  Scenario: A thread offers the skills and commands of the folder it works in
    Given the provider reports different skills for "/work/shop" and for "/work/blog"
    When the user types "$" in a thread working in "/work/blog"
    Then only the skills reported for "/work/blog" are offered

  # Upstream #19465: an older scan could publish over a newer forced scan.
  @backlog @mc @priority-low
  Scenario: A rescan of skills is not undone by an older scan finishing late
    Given a scan of the folder's skills is still running
    And the user adds the skill "deploy" and asks for a rescan
    When the older scan finishes after the rescan
    Then the skill "deploy" is still offered

  # Upstream #37165: skills a SessionStart hook linked into the folder were offered only in a later session.
  @backlog @mc @shared @plugin-claude
  Scenario: A skill that Claude's start hook adds is offered in the same session
    Given the folder has a Claude SessionStart hook that links the skill "deploy" into ".claude/skills"
    And "$dep" in the composer offers no skill yet
    When Claude starts for the thread and the hook has run
    Then "$dep" offers the skill "deploy" without a manual refresh
    And a start that changes no skill makes no client read the skills again

  # Legacy: packages/client-runtime/src/providerSkills.ts (formatProviderSkillDisplayName)
  # Dropped: upstream #27741 replaced it, a skill is shown by its own name as written (the scenario below).
  @dropped @desktop
  Scenario Outline: A skill without a display name is named from its id
    Given the provider offers the skill "<id>" with no display name
    When the user types "$" into the composer
    Then the skill is shown as "<shown>"

    Examples:
      | id            | shown         |
      | lint-fix      | Lint Fix      |
      | pdf_reader    | Pdf Reader    |
      | plugin:review | Plugin Review |

  # Upstream #27741: a skill without a display name was title-cased and split on ":", "_" and
  # "-", so "frontend-design:frontend-design" read "Frontend Design Frontend Design". It is now
  # shown as written, in the skill menu and the composer's and messages' chips.
  # Upstream #26311: the same fix for Claude plugin skills named "<plugin>:<skill>".
  @desktop
  Scenario Outline: A skill without a display name is shown by its own name
    Given the provider offers the skill "<id>" with no display name
    When the user types "$" into the composer
    Then the skill is shown as "<shown>"

    Examples:
      | id                              | shown                           |
      | lint-fix                        | lint-fix                        |
      | pdf_reader                      | pdf_reader                      |
      | frontend-design:frontend-design | frontend-design:frontend-design |

  @backlog @desktop
  Scenario Outline: A skill says where it comes from
    Given the provider offers a skill from <place>
    When the user types "$"
    Then the skill is marked "<mark>"

    Examples:
      | place                 | mark     |
      | an app                | App      |
      | the repository        | Repo     |
      | the project           | Project  |
      | the user's own skills | Personal |
      | the system            | System   |
      | anywhere else         | Provider |

  @desktop
  Scenario: A skill is found by its description as well as its name
    Given the provider offers the skill "lint-fix" described as "Tidy the changed files"
    When the user types "$tidy" into the composer
    Then the skill "lint-fix" is offered

  @desktop
  Scenario Outline: Any currency sign opens the skills
    Given the provider offers the skill "review"
    When the user types "<typed>" into the composer
    Then the skill "review" is offered

    Examples:
      | typed |
      | $rev  |
      | €rev  |
      | £rev  |

  # Upstream #21519: a price after a currency sign opened the skill menu, and Enter could
  # replace it with a skill whose description matched the digits.
  @desktop @mobile @tui
  Scenario Outline: Typing a price does not open the skill menu
    Given the provider offers a skill described as "Release 5 notes"
    When the user types "<typed>" into the composer
    Then no skill menu opens
    And pressing Enter sends the draft with "<typed>" as typed

    Examples:
      | typed            |
      | It costs $5      |
      | budget $9.99     |
      | about €20        |
      | raise $10k       |
      | £1,000 a month   |

  # Upstream #21519: a skill whose name starts with a digit is still found once a letter follows.
  @desktop @mobile @tui
  Scenario Outline: A bare currency sign or a skill name starting with a digit opens the skill menu
    Given the provider offers the skills "1password" and "2fa"
    When the user types "<typed>" into the composer
    Then the skill menu opens

    Examples:
      | typed       |
      | $           |
      | $1password  |
      | $2fa        |

  # Upstream #14834: $HOME and $PATH were drawn as skill chips.
  @backlog @desktop
  Scenario: A dollar word that is not an offered skill stays plain text
    Given the provider offers the skill "review" and no skill "HOME"
    When the user writes "echo $HOME and $review"
    Then "$review" becomes a skill reference
    And "$HOME" stays plain text the user can edit

  # Upstream #22922: route files such as TanStack's and Next.js's lost their chip.
  @backlog-desktop @backlog-mobile @shared
  Scenario Outline: A file mention whose name has a dollar sign or brackets stays a file reference
    Given the project has the file "<file>"
    When the user mentions "<file>" in the composer
    Then "<file>" is a file reference

    Examples:
      | file                       |
      | routes/posts.$postId.tsx   |
      | app/[id]/page.tsx          |

  # Upstream #25066: desktop chips were tinted pills whose colours fell to 1.7:1 on some themes;
  # the phone's chips had already lost their pill.
  @backlog @shared @priority-low
  Scenario: References in text read like links on every theme
    Given the user's theme is any built-in theme, light or dark
    When a message holds a file, skill and thread reference
    Then each reference is drawn as coloured text and icon without a pill, at the size of the text around it
    And each reference's colour has a contrast of at least 4.5:1 against the background

  @backlog @desktop
  Scenario: Threads on this environment are offered ahead of files
    Given the environment has another thread "Auth refactor" and the project has the file "auth.ts"
    When the user types "@auth"
    Then the thread "Auth refactor" is offered before "auth.ts"
    And the thread the user is writing in is not offered

  # Upstream #38323: side chats were left out of the mentions altogether.
  @backlog @desktop @mobile
  Scenario: Only the thread's own side chats are offered as mentions
    Given "Plan billing" has the side chats "Slow build", already used, and "Slow tests", with no message yet
    And another thread has the side chat "Slow login"
    When the user types "@slow" in the composer of "Plan billing"
    Then "Slow build" is offered
    And "Slow tests" and "Slow login" are not

  # Legacy: packages/client-runtime/src/composerThreadItems.ts (matchComposerThreadItems)
  @backlog @desktop
  Scenario: Thread suggestions need something typed, skip archived threads and stay few
    Given the environment has seven threads whose titles contain "auth", one of them archived
    When the user types "@" alone
    Then only files and folders are offered
    When the user types "@AUTH"
    Then at most five threads are offered, the most recently updated first
    And the archived thread is not offered

  @backlog @desktop
  Scenario: A pull request suggestion says whether it is open, merged or closed
    Given the project's repository has the merged pull request 41 "Add login"
    When the user types "#41"
    Then pull request 41 is offered as merged

  @backlog @desktop
  Scenario Outline: Text that only looks like a reference stays text
    When the draft reads "<text>"
    Then <outcome>

    Examples:
      | text                             | outcome                                 |
      | it costs $50 a month             | "$50" is not shown as a skill           |
      | about $5k per seat               | "$5k" is not shown as a skill           |
      | # Release notes                  | no pull requests are offered            |
      | see issue#12                     | no pull requests are offered            |
      | [docs](https://example.com/a.md) | the link is not shown as a project file |

  @backlog @desktop
  Scenario: A Markdown link to a project file becomes a file reference
    When the user pastes "[cart](src/cart.ts)" into the draft
    Then the draft references "src/cart.ts"

  @desktop
  Scenario: Closing the suggestions leaves the caret where the user was typing
    Given the user typed "fix @rea" and suggestions are offered
    When the user dismisses the suggestions
    Then the next letter the user types follows "@rea"

  @desktop
  Scenario: A provider command is put into the draft ready for its arguments
    Given the provider offers the command "review"
    When the user types "/rev" and chooses "review"
    Then the draft reads "/review " with the caret after the space
    And nothing is sent

  @backlog @desktop
  Scenario Outline: A pasted reference that cannot be brought along says why
    Given the user copied a message part that carries the file "trace.log"
    When the user pastes it into another draft and <problem>
    Then the user sees an "error" toast "Couldn't bring trace.log into this message" saying "<reason> Remove the chip or attach the file again."
    And the reference is marked unresolved

    Examples:
      | problem                                   | reason                                                                      |
      | the file is no longer kept by its MC      | The original attachment is no longer available.                             |
      | fetching the file from its MC fails       | Downloading it from the source failed.                                      |
      | the draft already carries 100 attachments | The draft rejected this attachment (duplicate or attachment limit reached). |

  @backlog @desktop
  Scenario: A message is not sent while a pasted reference is still arriving
    Given the user pasted a reference whose file is still being fetched
    When the user sends the message
    Then nothing is sent
    And the user sees an "info" toast "Still bringing a pasted attachment into this message." saying "Send again once its chip resolves."

  @backlog @desktop
  Scenario: A pasted file that arrives after the user moved on is not added to another draft
    Given the user pasted a reference whose file is still being fetched
    And the user opened another thread meanwhile
    When the file arrives
    Then the other thread's draft carries no new attachment

  # Upstream #23447: a pasted file whose chip was deleted while it downloaded came back once it arrived.
  @backlog @desktop
  Scenario: A pasted file whose chip was deleted while it arrived stays out of the draft
    Given the user pasted a reference whose file is still being fetched
    When the user deletes its chip
    And the file arrives
    Then the draft does not carry the file and its chip does not return
    But if the user undid the deletion before the file arrived, the file is attached

  @backlog @desktop
  Scenario: A copied preview annotation brings its screenshot along
    Given the draft carries a preview annotation with a screenshot
    When the user copies the annotation and pastes it into another thread's draft
    Then that draft carries the annotation with its screenshot

  # Upstream #17821: an image copied from an unsent draft pasted as nothing once the source
  # changed; the copy now keeps the image itself.
  @backlog @desktop
  Scenario Outline: An image copied from an unsent draft still pastes after its source changes
    Given the user copied a draft that holds an image
    And <change>
    When the user pastes into another thread's composer
    Then the image is attached there

    Examples:
      | change                                      |
      | the image was still uploading when copied   |
      | the image was removed from the source draft |

  # Upstream #17821: pasting the copy back into the draft it came from does not duplicate it.
  @backlog @desktop @priority-low
  Scenario: Pasting a copied image back into its own draft does not add it twice
    Given the user copied a draft that holds an image
    When the user pastes into the same draft
    Then the draft holds the image once

  @backlog @desktop
  Scenario: A thread reference pasted from another environment is left out
    Given the user copied text that references a thread in a different environment
    When the user pastes it into a draft
    Then the text is pasted without the thread reference

  @backlog @desktop
  Scenario: Pasting right after a reference keeps them apart
    Given the draft ends with a reference to "README.md"
    When the user pastes "and the tests"
    Then the draft reads the reference, a space, then "and the tests"

  @backlog @desktop
  Scenario: Undoing the removal of a reference brings back what it carried
    Given the draft carries a preview annotation with a screenshot
    When the user deletes the annotation from the draft and then undoes
    Then the draft carries the annotation with its screenshot again

  @backlog @desktop
  Scenario: A file reference opens the file it names
    Given the draft references "src/cart.ts"
    When the user clicks the reference
    Then "src/cart.ts" opens in the file viewer
    And resting on the reference shows the file's full path

  @backlog @desktop
  Scenario Outline: A skill reference says what the skill does
    Given the draft references the skill "review" which has <description>
    When the user rests on the reference
    Then the user reads "<shown>"
    And the user can open the skill's instructions

    Examples:
      | description                         | shown                                          |
      | the description "Review the change" | Review the change                              |
      | no description                      | No description is available for this skill.    |

  @backlog @desktop
  Scenario: A pull request reference shows its state and opens the pull request
    Given the draft references the merged pull request 41 "Add login"
    Then the reference is shown as merged
    When the user clicks the reference
    Then pull request 41 opens

  @backlog @desktop
  Scenario: Dragging a linked pull request onto the composer references it
    Given the thread's linked pull requests list pull request 41 "Add login"
    When the user drags pull request 41 from that list onto the composer
    Then the draft references pull request 41 as the "#" picker would

  @backlog @desktop
  Scenario: A linked pull request whose details have not loaded is dropped as its address
    Given the thread's linked pull requests list pull request 41 before its details have loaded
    When the user drags it onto the composer
    Then the draft gets the pull request's address as text

  @backlog @desktop
  Scenario: A thread reference follows the thread's title and opens it
    Given the draft references the thread "Auth refactor"
    When that thread is renamed "Auth rewrite"
    Then the reference reads "Auth rewrite"
    When the user clicks the reference
    Then the thread "Auth rewrite" opens

  @backlog @desktop
  Scenario: A reference to a thread that was deleted says so
    Given the draft references the thread "Auth refactor"
    When that thread is deleted
    Then the reference says "Thread no longer available"
    And clicking it opens nothing

  @backlog @desktop
  Scenario: A reference whose content is gone says how to recover
    Given the draft holds a reference whose content was not kept
    When the user rests on the reference
    Then the user reads "This context is no longer available. Remove it or attach it again."

  @backlog @desktop @priority-low
  Scenario: Copying the thread id from the feedback notice can fail
    Given the feedback notice shows the thread id
    When the user copies the id and the clipboard refuses
    Then the user sees an "error" toast "Could not copy thread ID"

  @backlog @desktop
  Scenario: Context added from another panel lands where the user was typing
    Given the draft reads "Look at  before merging" with the caret after "at "
    When the user adds a terminal excerpt from the terminal panel
    Then the excerpt's reference sits after "at " in the draft

  @backlog @desktop
  Scenario: Context added to a thread the user is not writing in goes at the end of its draft
    Given another thread's draft reads "Check this"
    When context is added to that thread while its composer is not open
    Then that thread's draft ends with the new reference after "Check this"

  # Upstream #31207: naming a model for an agent meant typing its exact id from memory.
  @backlog-desktop @backlog-mobile @shared
  Scenario: Typing @ and part of a model's name offers that model
    Given Claude is ready and offers "Opus 5.5"
    When the user types "@opus" in the composer
    Then the mention menu offers "Opus 5.5" from Claude
    When the user picks it
    Then the draft holds "model:claude/claude-opus-5-5" shown as a chip with Claude's icon

  # Upstream #31207: a word of at least two letters must start a word of the model or provider name.
  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: A one-letter mention offers no models
    When the user types "@a" in the composer
    Then the mention menu offers only files

  # Upstream #31207: the mention names a model in the text; it does not switch the thread.
  @backlog-desktop @backlog-mobile @shared
  Scenario: Mentioning a model does not change the model the thread runs on
    Given the thread runs on "gpt-5.5"
    When the user sends "review this with model:claude/claude-opus-5-5"
    Then the agent receives the message text with the model reference as written
    And the thread still runs on "gpt-5.5"

  # Upstream #31207: only a reference whose provider and model both resolve is drawn as a chip.
  @backlog-desktop @backlog-mobile @shared
  Scenario Outline: A model reference that does not resolve stays plain text
    When a message holds "<reference>"
    Then it is shown as plain text, not as a model chip

    Examples:
      | reference                       |
      | model:claude/claude-imaginary-9 |
      | model:nowhere/claude-opus-5-5   |

  # Upstream #31207: a title seeded from the message reads the model's name, not the raw reference.
  @backlog @mc @priority-low
  Scenario: A thread title taken from a message names a mentioned model readably
    When the user starts a thread with "ask model:claude/claude-opus-5-5 to review"
    Then the thread's first title reads "ask claude-opus-5-5 to review"

  # Upstream #28667: reopening a quote's comment put the caret before the saved text.
  @backlog @desktop @priority-low
  Scenario: Editing a quote's comment starts with the caret after the saved text
    Given the draft quotes the assistant's paragraph about caching with a long comment
    When the user opens the quote's comment to edit it
    Then the caret is after the last character of the comment
    And the end of the comment is in view

  # Upstream #30714: a path longer than the search limit sent a search the MC refused.
  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: A file path longer than 256 characters still gets suggestions
    Given the project has a file whose path is 270 characters long
    When the user types "@" and that whole path in the composer
    Then the file is offered as a suggestion
    And picking it inserts the whole path
  # Upstream #32471: once a worktree was removed its project's skills left the picker.
  @backlog-desktop @backlog-mobile @shared
  Scenario: A thread whose worktree was removed still offers its project's skills
    Given the thread's worktree was removed
    When the user types "$" in the composer
    Then the project's skills are offered

  # Upstream #33990: threads in the command palette can be dragged into the composer.
  @backlog @desktop
  Scenario: Dragging a thread from the command palette references it
    Given the command palette lists the thread "Fix login"
    When the user drags it onto the composer
    Then the draft references "Fix login"

  # Upstream #37054: dragging a search result did nothing unless the sidebar already held the thread.
  @backlog @desktop
  Scenario: A thread found by searching can be dragged in even when the sidebar does not list it
    Given the command palette finds the old thread "Fix login", which the sidebar has not loaded
    When the user drags it onto the composer
    Then the draft references "Fix login" by its title

  # Upstream #33440: saving and sending from an empty citation comment left the sent text in the
  # composer, so the next Enter sent it again.
  @backlog @desktop
  Scenario: Sending from an empty citation comment clears the composer
    Given the draft cites a paragraph and its comment box is open and empty
    When the user saves and sends from the comment box
    Then the message is sent and the composer is empty
  # Upstream #28084: quoting a reply whose ids were longer than 512 characters put the raw citation
  # link in the composer, with no comment field, and sent it as text.
  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: A reply with very long ids can still be quoted
    Given the agent's reply has an id over 512 characters long
    When the user quotes part of the reply
    Then the draft carries the quote with a comment field
    And the sent message carries it as a quote, not as link text
  # Upstream #22148: on a narrow window the unfocused one-line composer showed a draft's quotes,
  # context references and file mentions as their raw links.
  @backlog @desktop @priority-low
  Scenario: A draft's quotes and references stay chips while the composer is narrow and unfocused
    Given a one-line draft holds a quote, a context reference and a file mention
    When the window is narrowed and the composer loses the focus
    Then the draft still shows each of them as a chip
  # Upstream #34181: a quote in a sent message showed only its comment, behind a popover.
  @backlog-desktop @backlog-mobile @shared
  Scenario: A quote in a sent message shows what it quotes
    Given the user sent a message quoting a passage of the agent's reply with the comment "why?"
    When the user looks at the sent message
    Then the quote shows the quoted passage in its surrounding text, with "why?" under it
    And choosing the quote goes to the passage in the agent's reply
    And copying the message copies each quote once, with its comment

  # Upstream #32702: providers were sent raw quote links in place of the quoted text.
  @mc @priority-high
  Scenario Outline: The agent reads the text a message quotes
    Given the user sends a message quoting a passage of the agent's earlier reply
    When the message reaches the provider as <delivery>
    Then the provider reads the quoted passage and the user's comment, not a link to them

    Examples:
      | delivery   |
      | a new turn |
      | a steer    |
  # Upstream #34479: "@" file search returned no results for paths containing square brackets.
  @backlog-desktop @backlog-mobile @mc @shared
  Scenario: File search after @ matches paths containing square brackets
    Given the project contains "src/app/games/[id]/index.tsx"
    When the user types "@[id]" or "@games/[id]/index" in the composer
    Then "src/app/games/[id]/index.tsx" appears in the suggestions
  # Upstream #33124: replying to an assistant response from its hover actions pins a reply bar
  # above the composer, saves it with the draft, and sends the response as context.
  @backlog @desktop
  Scenario: Replying to an assistant response attaches it to the draft
    Given the thread has an earlier assistant reply "Split the parser into two passes."
    When the user chooses Reply on that assistant reply
    Then a "Replying to" bar appears above the composer showing that reply
    And clicking the bar jumps back to that reply in the timeline
    And the reply target stays attached to the draft across a reload
    When the user writes "Do pass one first" and sends it
    Then the agent receives the referenced assistant reply with the message
  # Upstream #28352: stashing a prompt that ended in a skill or file reference chip lost the chip
  # when restored, while unfinished "@query" or "$skill" text must stay plain text.
  @backlog @shared @priority-low
  Scenario: Restoring a stashed prompt keeps trailing skill and file chips without turning unfinished queries into chips
    Given the user stashes a prompt ending in a resolved skill or file chip
    When the user restores that stashed prompt into the composer
    Then the trailing skill or file chip is restored as a chip
    And a stashed prompt ending in unfinished "@query" or "$skill" text restores as plain text
  # Upstream #35137: pull request suggestions sorted update timestamps as strings, so entries
  # with different UTC offsets (such as GitLab "+02:00" vs "Z") appeared out of order.
  @backlog-desktop @backlog-mobile @shared
  Scenario: Pull request suggestions sort by update instant across time-zone offsets
    Given the project's repository has pull request 10 updated at "2026-04-01T11:30:00+02:00"
    And pull request 11 updated at "2026-04-01T10:00:00Z"
    When the user types "#"
    Then pull request 11 is offered before pull request 10

  # Upstream #25445: manual compaction counts history beyond the loaded page.
  @backlog-desktop @backlog-mobile @shared @priority-high
  Scenario: Manual compaction counts earlier pages
    Given a thread has user messages only before the loaded page of history
    When the user asks which commands are available
    Then the user can compact the conversation

  # Upstream #31541: thread chips in the composer can no longer be dragged out as links.
  @backlog @desktop @priority-high
  Scenario: Dragging over a thread reference cannot duplicate it
    Given the draft mentions a thread
    When the user drags the reference across the draft
    Then no link drag starts and the thread title is not inserted as extra text

  # Upstream #31593: file mentions of __init__.py keep their name as the label.
  @shared @backlog-mobile @priority-high
  Scenario: Markdown punctuation stays literal in a file mention
    Given the draft mentions "pkg/__init__.py"
    When the user sends it
    Then the message shows one file reference labelled "__init__.py" without extra emphasized text

  # Upstream #36104: composer review suggestions keyed pull requests only by repo path and
  # number, so a pull request on a second Git host with the same path and number was dropped.
  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: Review suggestions keep pull requests from different Git hosts distinct
    Given two repositories on different Git hosts share the same owner, repository name, and pull request number
    When the user types "#" to search review suggestions in the composer
    Then both pull requests are offered as separate suggestions

  # Upstream #27851: typing a Windows-style path like /foo\bar opened the slash-command menu.
  @backlog @desktop
  Scenario: A slash path containing a backslash does not open the slash-command menu
    Given the user is typing in the composer
    When the user types "/foo\bar"
    Then the slash-command menu does not open

  # Upstream #27414: long descriptions in the / command and $ skill menus stayed truncated even when highlighted.
  @backlog @desktop @priority-low
  Scenario: Highlighting a truncated command or skill suggestion reveals its full description
    Given the user opens the "/" command menu or "$" skill picker and an item has a long description
    When the user hovers or arrow-keys onto that suggestion
    Then a tooltip displays the complete description without shifting menu rows or stealing editor focus

  # Upstream #35701: truncating a long reply context label sliced UTF-16 code units and could
  # split an emoji surrogate pair in half.
  @backlog @desktop @mobile
  Scenario: Shortening a reply context label stops before splitting an emoji
    Given the user replies to a long message whose cutoff boundary falls inside an emoji
    When the composer displays the shortened reply context label
    Then the label truncates cleanly before the emoji instead of emitting a broken surrogate half

  # Upstream #23166: when the composer held only an attached thread context chip and no text,
  # the Send button stayed disabled even though Enter could send it.
  @backlog @desktop
  Scenario: Send is enabled when the composer holds only a thread context reference
    Given the composer contains an attached thread context reference and no other text
    Then the Send button is enabled
    When the user clicks Send
    Then the turn is sent with that thread context reference

  # Upstream #30583: pasting the same thread URL twice left the second paste as raw text, and
  # pasting a different thread whose context ID collided resolved to the wrong thread.
  @backlog @desktop
  Scenario: Pasting thread links into the composer preserves thread identity across repeated and colliding pastes
    Given the composer already has an attached reference to thread "t1"
    When the user pastes a readable link to thread "t1" a second time
    Then the pasted link becomes a thread reference reusing "t1" rather than staying raw text
    When the user pastes a thread reference from another environment whose local context ID collides with "t1"
    Then the pasted reference resolves to its own environment and thread rather than overwriting "t1"

  # Upstream #29834: a preview annotation comment longer than the 8,000-character context limit
  # failed schema decoding and was silently dropped from the sent message.
  @backlog @desktop
  Scenario: A long preview annotation comment is truncated instead of dropped
    Given the user writes a preview annotation comment longer than 8,000 characters
    When the user attaches and sends the message
    Then the preview annotation is kept in the message with its picked elements and screenshot
    And its comment is truncated to 8,000 characters with a truncation marker

  # Upstream #33341: Claude skill discovery ignored CLAUDE_CODE_PLUGIN_DIRS (from the process
  # environment or Claude's settings.json env block), so inline plugin skills were missing from
  # mid-prompt slash menus and $skill mentions.
  @mc @plugin-claude
  Scenario: Skills from CLAUDE_CODE_PLUGIN_DIRS plugins appear in the composer
    Given Claude's environment or settings.json sets CLAUDE_CODE_PLUGIN_DIRS to a plugin folder with skills
    When the user opens the slash menu mid-prompt or types a "$" skill mention in a Claude thread
    Then the skills from that plugin folder are listed and can be invoked
