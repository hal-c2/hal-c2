# Sources:
#   https://github.com/pingdotgg/t3code/pull/29663
#   https://github.com/pingdotgg/t3code/pull/38943
#   https://github.com/pingdotgg/t3code/pull/32404
#   https://github.com/pingdotgg/t3code/pull/37495
#   https://github.com/pingdotgg/t3code/pull/37498
#   https://github.com/pingdotgg/t3code/pull/37292
#   https://github.com/pingdotgg/t3code/pull/37183
#   https://github.com/pingdotgg/t3code/pull/38414
#   https://github.com/pingdotgg/t3code/pull/28308
#   https://github.com/pingdotgg/t3code/pull/36574
#   https://github.com/pingdotgg/t3code/pull/36436
#   https://github.com/pingdotgg/t3code/pull/36363
#   https://github.com/pingdotgg/t3code/pull/36325
#   https://github.com/pingdotgg/t3code/pull/36285
#   https://github.com/pingdotgg/t3code/pull/31314
#   https://github.com/pingdotgg/t3code/pull/28780
#   https://github.com/pingdotgg/t3code/pull/28047
#   https://github.com/pingdotgg/t3code/pull/14870
#   https://github.com/pingdotgg/t3code/pull/34307
#   https://github.com/pingdotgg/t3code/pull/26172
#   https://github.com/pingdotgg/t3code/pull/27909
#   https://github.com/pingdotgg/t3code/pull/27384
#   https://github.com/pingdotgg/t3code/pull/25659
#   https://github.com/pingdotgg/t3code/pull/23940
#   https://github.com/pingdotgg/t3code/pull/27016
#   https://github.com/pingdotgg/t3code/pull/17138
#   https://github.com/pingdotgg/t3code/pull/18466
#   https://github.com/pingdotgg/t3code/pull/24063
#   https://github.com/pingdotgg/t3code/pull/19186
#   https://github.com/pingdotgg/t3code/pull/18843
#   https://github.com/pingdotgg/t3code/pull/18786
#   https://github.com/pingdotgg/t3code/pull/22011
#   https://github.com/pingdotgg/t3code/pull/18841
#   https://github.com/pingdotgg/t3code/pull/17435
#   https://github.com/pingdotgg/t3code/pull/14332
#   https://github.com/pingdotgg/t3code/pull/21763
#   https://github.com/pingdotgg/t3code/pull/21510
#   https://github.com/pingdotgg/t3code/pull/20350
#   https://github.com/pingdotgg/t3code/pull/19450
#   https://github.com/pingdotgg/t3code/pull/17614
#   https://github.com/pingdotgg/t3code/pull/14677
#   https://github.com/pingdotgg/t3code/pull/19651
#   https://github.com/pingdotgg/t3code/pull/13217
#   https://github.com/pingdotgg/t3code/pull/13409
#   https://github.com/pingdotgg/t3code/pull/13553
#   docs/user/composer.md (prompt recall, prompt stash)
#   docs/internals/composer-editors.md
#   packages/qml/HalC2/Bricks/ComposerVimKeys.qml
#   packages/qml/HalC2/Bricks/Composer.qml (editor actions, text insertion, paste keys)
#   packages/qml/HalC2/Bricks/TextEditMenu.qml (the draft's right-click menu)
#   apps/desktop-qt/tests/tst_TextEditMenu.qml
#   apps/desktop-qt/src/native/ComposerController.cpp (stash)
#   apps/desktop-qt/tests/tst_ComposerExtensions.qml
#   apps/desktop-qt/tests/tst_ComposerActions.qml
#   apps/tui/src/promptEditor.ts
#   apps/tui/src/components/ChatView.tsx (external editor, prompt height)
#   apps/web/src/composerPromptHistory.ts
#   apps/web/src/components/chat/ComposerStashMenu.tsx
#   apps/web/src/components/chat/ChatComposer.tsx (stash toasts)
#   packages/shared/src/keybindings.ts (composer.stash)
#   packages/contracts/src/settings.ts (composerRichTextEnabled, fontFamilyComposer)
#   apps/web/src/keybindings.ts, apps/web/src/hooks/useSidebarToggleKeybinding.ts (isRichTextBoldShortcut)
#   apps/web/src/components/chat/composerPromptHistory.ts (what is recalled, when Up and Down recall)
#   apps/web/src/promptStashStore.ts, apps/web/src/components/chat/ComposerStashBadge.tsx (what a stash keeps)
#   apps/web/src/components/ComposerPromptEditorTiptap.tsx (Enter, lists, wrapping a selection, keys around references)
#   apps/web/src/composer-list-continuation.ts, apps/web/src/composer-rich-text.ts, apps/web/src/composer-rich-text-doc.ts
#   apps/web/src/components/composerSelection.ts, apps/web/src/components/composerInlineChip.ts
#   apps/web/src/composerPlaceholder.ts, apps/web/src/components/chat/ChatComposer.tsx (what an empty composer asks for)
#   https://github.com/pingdotgg/t3code/pull/10154
#   https://github.com/pingdotgg/t3code/pull/14674
#   https://github.com/pingdotgg/t3code/pull/21503
#   https://github.com/pingdotgg/t3code/pull/27899
#   https://github.com/pingdotgg/t3code/pull/23446
#   https://github.com/pingdotgg/t3code/pull/27457
#   https://github.com/pingdotgg/t3code/pull/30421
#   https://github.com/pingdotgg/t3code/pull/22997
#   https://github.com/pingdotgg/t3code/pull/29445
#   https://github.com/pingdotgg/t3code/pull/27280
#   https://github.com/pingdotgg/t3code/pull/34493
#   https://github.com/pingdotgg/t3code/pull/34802
#   https://github.com/pingdotgg/t3code/pull/35454
#   https://github.com/pingdotgg/t3code/pull/35603

Feature: Editing the draft
  The user edits the draft with the keys they are used to, in an outside
  editor, or by recalling and stashing earlier prompts.

  Background:
    Given a project with an open thread

  @desktop
  Scenario: Escape enters normal mode when Vim keys are on
    Given Vim keys are on
    And the user has typed "hello world"
    When the user presses Escape
    Then typed letters move the cursor instead of inserting text

  @desktop
  Scenario Outline: Normal mode keys edit and move like Vim
    Given Vim keys are on and the editor is in normal mode
    And the draft reads "hello world" with the cursor at the start
    When the user presses <keys>
    Then <outcome>

    Examples:
      | keys | outcome                                  |
      | w    | the cursor moves to "world"              |
      | $    | the cursor moves to the end of the line  |
      | x    | the draft reads "ello world"             |
      | A    | the user inserts at the end of the line  |

  @desktop
  Scenario: Enter in normal mode does not send
    Given Vim keys are on and the editor is in normal mode
    When the user presses Enter
    Then nothing has been sent

  @desktop
  Scenario: Switching threads returns Vim keys to insert mode
    Given Vim keys are on and the editor is in normal mode
    When the user switches to another thread
    Then typed letters insert text

  @desktop
  Scenario: Vim keys can be turned on from settings
    When the user turns on Vim keys in settings
    Then the composer edits with Vim keys

  @desktop
  Scenario: Inserted text replaces the selection without sending
    Given the draft reads "hello world" with "world" selected
    When text "there" is inserted into the composer
    Then the draft reads "hello there"
    And nothing has been sent

  @desktop
  Scenario: Text meant for another thread is not inserted
    Given the user is writing in thread B
    When text meant for thread A arrives late
    Then thread B's draft is unchanged

  @desktop
  Scenario Outline: Copied text is pasted where the draft is selected
    Given the draft reads "fix the old totals" with "old" selected
    And the user copied "cart"
    When the user presses <keys> in the composer
    Then the draft reads "fix the cart totals"

    Examples:
      | keys         |
      | mod+v        |
      | shift+insert |

  # Upstream #13553: paste and typing go to the composer after the user clicks away, unless a
  # menu on the page is actually open.
  @desktop @backlog @priority-high
  Scenario: Pasting after clicking the thread's timeline puts the text in the composer
    Given the user clicked the timeline and no menu is open
    When the user pastes text
    Then the text lands in the composer and the composer has focus

  @desktop @backlog
  Scenario: An open menu keeps a paste from moving into the composer
    Given the user has a menu open on the thread
    When the user pastes text
    Then the text does not move into the composer

  # The usual text menu, with the composer's paste. Touch devices have their
  # own edit menu, so the menu is for the mouse and the keyboard.
  @desktop
  Scenario Outline: The draft's right-click menu cuts, copies and pastes
    Given the draft reads "fix the old totals" with "old" selected
    And the user copied "cart"
    When the user chooses "<item>" from the draft's right-click menu
    Then the draft reads "<draft>"
    And the clipboard holds "<clipboard>"

    Examples:
      | item  | draft               | clipboard |
      | Cut   | fix the  totals     | old       |
      | Copy  | fix the old totals  | old       |
      | Paste | fix the cart totals | cart      |

  @desktop
  Scenario: Select All in the draft's right-click menu selects the whole draft
    Given the draft reads "fix the old totals" with "old" selected
    When the user chooses "Select All" from the draft's right-click menu
    Then "fix the old totals" is selected in the composer

  @desktop
  Scenario: The Menu key opens the draft's right-click menu
    Given the draft reads "fix the old totals" with "old" selected
    When the user presses Menu in the composer
    Then the draft's right-click menu is open

  @tui
  Scenario: The draft can be written in the user's own editor
    Given the user's editor is set in VISUAL or EDITOR
    And the draft reads "start"
    When the user opens the draft in their editor and saves "start\nmore"
    Then the draft reads the saved text without trailing blank lines

  @tui
  Scenario: An image path written in the outside editor becomes an attachment
    When the user saves a line naming "./bug.png" from their editor
    Then "bug.png" is attached
    And that line is not part of the prompt text

  @desktop @mobile @backlog-mobile @priority-high
  Scenario: Earlier prompts are recalled in an empty composer
    Given the user sent "first" and then "second" in this thread
    And the composer is empty
    When the user recalls the previous prompt twice
    Then the draft reads "first"
    When the user moves forward again
    Then the draft reads "second"

  # Upstream #21510: prompt recall skips messages sent by automations, agents and the app.
  @desktop @mobile @backlog-mobile
  Scenario: Recalling earlier prompts skips messages the user did not type
    Given the user sent "first" in this thread
    And a scheduled task then sent "Run the nightly check"
    And the user then sent "second"
    And the composer is empty
    When the user recalls the previous prompt twice
    Then the draft reads "first"

  @desktop
  Scenario: Stashing a prompt clears the composer and it can be restored
    Given the draft reads "half-finished idea"
    When the user stashes the prompt
    Then the composer is empty
    When the user restores the stashed prompt
    Then the draft reads "half-finished idea"

  @desktop
  Scenario: Stashing an empty draft brings back the only stashed prompt
    Given the draft reads "half-finished idea"
    When the user stashes the prompt
    And the user stashes the prompt again
    Then the draft reads "half-finished idea"
    And nothing is stashed

  @desktop
  Scenario: A restored prompt joins what the draft already holds
    Given the user stashed "first idea"
    And the user has typed "second thought"
    When the user restores the stashed prompt
    Then the draft reads "second thought" and then "first idea"

  @desktop
  Scenario: A stashed prompt can be deleted
    Given the user stashed "first idea"
    When the user deletes the stashed prompt
    Then nothing is stashed
    And the composer is empty

  @desktop
  Scenario: The stash keeps the 20 newest prompts
    Given the user stashed 20 prompts
    When the user stashes "one more"
    Then the user sees a "warning" toast "Oldest stashed prompt discarded" saying "The stash holds 20 prompts; the oldest was removed to make room."
    And 20 prompts are stashed, "one more" first

  @desktop
  Scenario: A prompt cannot be stashed while its files are uploading
    Given the draft carries a file that is still uploading
    When the user stashes the prompt
    Then the user is asked to wait for file uploads before stashing
    And the draft is unchanged

  @desktop
  Scenario: Turning rich text off keeps the draft as plain Markdown
    Given rich text editing is on and the draft shows "bold" in bold
    When the user turns rich text editing off
    Then the draft reads "**bold**"

  @backlog @desktop
  Scenario Outline: The bold shortcut formats the selection when rich text is on
    Given rich text editing is on
    And the user is on <platform>
    And the draft selects "word"
    When the user presses <chord>
    Then "word" is bold

    Examples:
      | platform | chord  |
      | macOS    | Cmd+B  |
      | Linux    | Ctrl+B |

  # Upstream #24063: the composer is focused most of the time, so the bold shortcut bolds only
  # a selection; with just a caret it toggles the sidebar.
  @backlog @desktop
  Scenario: The bold shortcut does not toggle the sidebar while text is selected
    Given rich text editing is on
    And the composer has "word" selected
    When the user presses the bold shortcut
    Then "word" is bold
    And the sidebar stays as it was

  # Upstream #24063, #29445: with the default binding, Mod+B at a caret toggles the sidebar;
  # once the sidebar toggle is moved off Mod+B, Mod+B at a caret toggles bold for the next text.
  @backlog @desktop
  Scenario: The bold shortcut with only a caret toggles the sidebar instead of bolding
    Given rich text editing is on
    And the composer has focus with nothing selected
    When the user presses the bold shortcut
    Then the sidebar toggles
    And nothing in the draft turns bold

  # Upstream #29445: remapping sidebar toggle off Mod+B lets Mod+B toggle bold at a caret.
  @backlog @desktop
  Scenario: The bold shortcut with only a caret toggles bold once the sidebar toggle is moved
    Given rich text editing is on
    And the sidebar toggle shortcut is moved off Mod+B
    And the composer has focus with nothing selected
    When the user presses Mod+B and types "urgent"
    Then the draft contains "**urgent**"

  # Upstream #13409: the layout's letter decides the shortcut, so a Cyrillic or Greek layout bolds too.
  @backlog @desktop @priority-low
  Scenario: The bold shortcut formats the selection on a non-Latin keyboard layout
    Given rich text editing is on
    And the keyboard types a non-Latin letter on the bold key
    And the composer has "word" selected
    When the user presses the bold shortcut
    Then "word" is bold
    And the sidebar stays as it was

  @backlog @desktop
  Scenario: The sidebar shortcut still works from a plain-text composer
    Given rich text editing is off
    And the composer has focus
    When the user presses the sidebar shortcut
    Then the sidebar toggles

  @backlog @desktop
  Scenario Outline: A composer that already holds something recalls nothing
    Given the user sent "first" in this thread
    And <state>
    When the user presses Up on the first line of the composer
    Then the draft is not replaced by "first"

    Examples:
      | state                                        |
      | the user has typed "new idea"                |
      | the draft carries an image and no text       |
      | the draft carries a file and no text         |
      | the draft carries a terminal excerpt         |
      | the draft carries a preview annotation       |
      | the draft carries a comment on a file        |
      | an approval is waiting for an answer         |
      | a question from the agent is waiting         |

  @desktop
  Scenario: Editing a recalled prompt makes it an ordinary draft
    Given the user sent "first" and then "second" in this thread
    And the user recalled "second"
    When the user changes the draft to "second, revised"
    And the user presses Up on the first line of the composer
    Then the draft reads "second, revised"

  @desktop
  Scenario: Moving forward past the newest prompt empties the composer
    Given the user sent "first" and then "second" in this thread
    And the user recalled "second"
    When the user moves forward again
    Then the composer is empty

  @desktop
  Scenario: Up at the oldest prompt moves the caret instead
    Given the user sent "first" in this thread
    And the user recalled "first"
    When the user presses Up again
    Then the draft reads "first"
    And the caret moves to the start of the draft

  @desktop
  Scenario: Down in a draft the user typed recalls nothing
    Given the user sent "first" in this thread
    And the user has typed "new idea"
    When the user presses Down on the last line of the composer
    Then the draft reads "new idea"

  @desktop
  Scenario: The prompt wraps at the composer's width after the composer is resized
    Given the user typed a prompt into the composer
    When the composer gets narrower
    Then the prompt wraps at the composer's width
    When the composer gets wider
    Then the prompt wraps at the composer's width

  @desktop
  Scenario: Up and Down only recall from the first and last line as shown
    Given the user recalled a prompt long enough to wrap onto three lines
    And the caret is on the last line
    When the user presses Up
    Then the caret moves up one line
    And the draft still reads that prompt

  @desktop
  Scenario Outline: A modifier held with Up or Down recalls nothing
    Given the user sent "first" in this thread
    And the composer is empty
    When the user presses <keys>
    Then the composer is empty

    Examples:
      | keys     |
      | Shift+Up |
      | Alt+Up   |
      | Ctrl+Up  |
      | Cmd+Up   |

  @desktop @priority-high
  Scenario: Each thread recalls only its own prompts
    Given the user sent "about tax" in thread A and "about search" in thread B
    And the user recalled "about tax" in thread A
    When the user opens thread B and recalls the previous prompt
    Then the draft reads "about search"

  @desktop
  Scenario: The same prompt sent twice in a row is recalled once
    Given the user sent "first", then "again" and then "again" in this thread
    When the user recalls the previous prompt twice
    Then the draft reads "first"

  @desktop
  Scenario Outline: A recalled prompt is the words the user typed and nothing else
    Given the user sent "fix the build" with <extra>
    When the user recalls the previous prompt
    Then the draft reads "fix the build"

    Examples:
      | extra                                |
      | Ultrathink turned on                 |
      | a comment on a file                  |
      | a terminal excerpt added at the end  |
      | a preview annotation                 |

  @desktop
  Scenario Outline: Messages the user did not type are not recalled
    Given the user sent "first" and then <message>
    When the user recalls the previous prompt
    Then the draft reads "first"

    Examples:
      | message                                   |
      | an image with no text                     |
      | the request to implement a proposed plan  |
      | a scheduled task's message an older MC marked by its id |

  @desktop @priority-high
  Scenario Outline: Enter does not send while it is doing something else
    Given the draft reads "konnichiwa"
    When the user presses Enter <while>
    Then nothing has been sent

    Examples:
      | while                                              |
      | to accept a word from their input method           |
      | and holds it so the key repeats                    |

    @backlog
    Examples: Rich text's task checkboxes
      | while                                              |
      | with the keyboard focus on a task's checkbox       |

  # Upstream #21763: a narrow or zoomed window disabled the composer's send keys.
  @desktop @priority-high
  Scenario: Enter sends in a narrow window
    Given the window is narrowed to the width of a phone
    And the draft reads "fix the tax line"
    When the user presses Enter
    Then "fix the tax line" is sent

  # Upstream #21763: with an on-screen keyboard open, Return is for new lines; a hardware
  # keyboard sends with Enter.
  @backlog @mobile @priority-high
  Scenario Outline: Return on the phone follows the keyboard in use
    Given the send shortcut setting is "Enter"
    And the draft reads "fix the tax line"
    When the user presses Return on <keyboard>
    Then <outcome>

    Examples:
      | keyboard                 | outcome                                  |
      | the on-screen keyboard   | a new line starts and nothing is sent    |
      | an attached keyboard     | "fix the tax line" is sent               |

  @desktop @priority-high
  Scenario Outline: Enter in a list starts the next item
    Given the draft's last line reads "<line>" with the caret at its end
    When the user adds a new line
    Then the new line starts with "<next>"

    Examples:
      | line             | next   |
      | - milk           | -      |
      | * milk           | *      |
      | 1. milk          | 2.     |
      | 12. milk         | 13.    |
      | 3) milk          | 4)     |
      | - [x] milk       | - [ ]  |

  @desktop
  Scenario: A nested list item keeps its indentation on the next line
    Given the draft's last line is a bullet indented by two spaces
    When the user adds a new line
    Then the new line is a bullet indented by two spaces

  @desktop
  Scenario: Enter on an empty list item leaves the list
    Given the draft's last line is a bullet with nothing after it
    When the user adds a new line
    Then that line is no longer a bullet
    And no new bullet is started

  # Upstream #38414: a line written below a list was sent as part of the list's last item.
  @backlog @desktop @mobile
  Scenario Outline: A paragraph written after a <list> list is sent after the list
    Given the draft has a <list> list ending in the item "ship it"
    When the user leaves the list, writes "Thanks" below it and sends the message
    Then the sent message shows "Thanks" as a paragraph of its own after the list
    And "ship it" is still the list's last item

    Examples:
      | list     |
      | numbered |
      | bulleted |
      | task     |

  @desktop
  Scenario: Enter in the middle of a list item splits it in two
    Given the draft reads "- milk and eggs" with the caret before "and"
    When the user adds a new line
    Then the draft reads "- milk" and then "- and eggs" on the next line

  # Upstream #14332: an item inserted into a numbered list left duplicate numbers after it.
  @backlog @desktop @priority-low
  Scenario: A new item in a numbered list renumbers the items after it
    Given the draft reads "1. milk", "2. eggs" and "3. bread" on three lines
    When the user adds a new line after "1. milk"
    Then the draft numbers its items 1, 2, 3 and 4
    And the caret is in the new item "2."

  @desktop
  Scenario: A reference in a list item is never split
    Given a list item holds a file reference
    When the user adds a new line with the caret inside the reference label
    Then the file reference is whole on one of the two lines
    And the draft reads "- read [cart.ts](src/cart.ts)" and then "- first" on the next line

  @desktop
  Scenario: A new line in a list item drops the spaces after the caret
    Given the draft reads "- milk and eggs" with the caret before " and eggs"
    When the user adds a new line
    Then the draft reads "- milk" and then "- and eggs" on the next line

  @desktop
  Scenario: Tab indents the list item the caret is in
    Given the draft's last line reads "- milk"
    And no suggestion list is open
    When the user presses Tab
    Then that line is indented by two spaces

  # Upstream #27384: Backspace on a task nested under a bullet nested it again and let it out,
  # forever, and the stored draft kept the old indent.
  @backlog @desktop
  Scenario Outline: Backspace leaves a nested item of the other list kind
    Given rich text editing is on
    And the draft has <parent> with <child> nested under it
    When the user presses Backspace on an empty <child> below it
    Then the empty item is gone and the caret is at the end of the item above
    And the stored draft matches what the composer shows

    Examples:
      | parent              | child           |
      | the bullet "parent" | a task "todo"   |
      | the task "parent"   | a bullet "todo" |
  # Upstream #17138: Tab on a numbered item nests it under the item above, numbered as a child.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Tab on a numbered item nests it under the item above
    Given the draft reads "1. first" and then "2. nested" on the next line
    And the caret is in "2. nested"
    When the user presses Tab
    Then "nested" becomes the first item of a numbered list under "first"
    And it lines up with the text of "first", not its number
    And the caret is still in "nested"

  # Upstream #17138: a nested item continues the numbering of the nested items before it.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Tab continues the numbering of the nested items already there
    Given "first" already has a nested item "1. one"
    And the next line reads "2. two" at the outer level
    When the user presses Tab on "2. two"
    Then "two" is numbered 2 under "first"

  # Upstream #27016: Shift+Tab moved focus to the Build/Plan toggle and left a nested item nested.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Shift+Tab moves a nested list item back out one level
    Given the draft reads "1. first", then "2. second" nested under it as "1. second"
    And the caret is at the end of "second"
    When the user presses Shift+Tab
    Then "second" is item 2 of the outer list again
    And the caret stays at the end of "second"
    And Shift+Tab on a top-level line still switches between Build and Plan

  # Upstream #17138: Shift+Enter on an empty nested item lifts it one level and renumbers the parent list.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A new line on an empty nested item moves it out one level
    Given the caret is on an empty item nested under "1. first"
    And "2. second" follows at the outer level
    When the user adds a new line
    Then the empty item becomes item 2 of the outer list
    And "second" is renumbered 3

  # Upstream #17138: a further Shift+Enter on the lifted empty item leaves the list.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A new line on an empty outer item after lifting leaves the list
    Given the caret is on an empty item that was just moved out to the outer list
    When the user adds a new line
    Then that line is no longer a list item


  @backlog @desktop
  Scenario Outline: Markdown typed with rich text on is shown styled
    Given rich text editing is on
    When the user types "<typed>"
    Then the draft shows <shown>
    And the message is sent as "<typed>"

    Examples:
      | typed         | shown                          |
      | **bold**      | "bold" in bold                 |
      | *lean*        | "lean" in italics              |
      | ~~gone~~      | "gone" struck through          |
      | `code`        | "code" as code                 |
      | - [ ] milk    | "milk" as an unchecked task    |
      | - [x] milk    | "milk" as a checked task       |

  # Upstream #30421: styled Markdown showed its delimiters as decoration, so selecting
  # and deleting "**" deleted letters instead.
  @backlog @desktop
  Scenario Outline: The Markdown under the caret can be edited as written
    Given rich text editing is on
    And the draft shows "bold" in bold from "**bold**"
    When the user moves the caret into "bold"
    Then the draft shows "**bold**" as it was written
    When the user <edits>
    Then once the caret leaves, the draft shows <shown>

    Examples:
      | edits                                 | shown               |
      | deletes both "**"                     | "bold" plain        |
      | changes both "**" to "*"              | "bold" in italics   |
      | types " text" before the closing "**" | "bold text" in bold |

  # Upstream #17435: filling a typed pair of backticks left them literal; moving past the closing
  # backtick now makes the text code.
  @backlog @desktop
  Scenario: Text typed between a pair of backticks becomes code
    Given rich text editing is on
    And the user typed "``" and moved back between the backticks
    When the user types "hello world" and moves past the closing backtick
    Then the draft shows "hello world" as code
    And text typed after it is plain

  # Upstream #23940: typing the closing backtick first and the opening one last left both literal.
  @backlog @desktop
  Scenario: A backtick typed before a line's text makes the pair after it code
    Given rich text editing is on
    And the draft reads "hello`"
    When the user moves to the start of the draft and types "`"
    Then the draft shows "hello" as code
    And the caret is at the start of the code
    And undoing it gives back "hello`"

  # Upstream #27457: on a layout where the backtick is a dead key, a typed pair of backticks stayed
  # literal, and a later backtick paired with the literal one and formatted the wrong words.
  @backlog @desktop
  Scenario: Backticks typed with a dead key make code like any others
    Given rich text editing is on
    And the keyboard layout types the backtick as a dead key
    When the user types "testing `test` and `test`"
    Then the draft shows both "test" words as code
    And "and" is plain

  # Upstream #25659: a closing "*" matched an opening one inside earlier inline code, and the
  # line was italicised with the delimiter pulled out of the code.
  @desktop
  Scenario Outline: An emphasis delimiter inside inline code is not matched
    Given rich text editing is on
    When the user types "<typed>"
    Then nothing in the draft is <style> and both code spans keep their text

    Examples:
      | typed           | style          |
      | `*foo` `bar*`   | in italics     |
      | `**foo` `bar**` | bold           |
      | `~~foo` `bar~~` | struck through |

  # Upstream #25659
  @desktop @priority-low
  Scenario: Emphasis typed around inline code still formats
    Given rich text editing is on
    When the user types "*`code` bar*"
    Then "code" is code and "code bar" is in italics

  # Upstream #14677: blocks, not only words, are styled, and the draft keeps every delimiter.
  @backlog @desktop
  Scenario Outline: A Markdown block typed with rich text on is shown as that block
    Given rich text editing is on
    When the user starts a line of the draft with "<typed>"
    Then the draft shows <shown>
    And the message is sent with the line exactly as typed

    Examples:
      | typed     | shown                                           |
      | ```ts     | a code block highlighted as TypeScript          |
      | 1. step   | a numbered list                                 |
      | > quoted  | a quote                                         |
      | ---       | a horizontal rule                               |
      | ## Plan   | a heading                                       |

  @backlog @desktop
  Scenario: A "#" followed by a number still offers pull requests, not a heading
    Given rich text editing is on
    When the user types "#1234"
    Then pull request 1234 is offered
    And no heading is made

  @backlog @desktop
  Scenario: Typing in a code block keeps the user in it until they leave it
    Given rich text editing is on and the caret is in a code block
    When the user presses Enter
    Then a new line is started in the code block, indented like the one above
    And nothing is sent
    When the user presses Enter on two blank lines in a row
    Then the caret leaves the code block
    And the send shortcut still sends from inside a code block

  @backlog @desktop
  Scenario: A code block's language can be chosen from its header
    Given rich text editing is on and the draft holds a code block
    When the user picks "Rust" from the code block's language list
    Then the block is highlighted as Rust
    And it is sent with "rust" after its opening fence

  # Upstream #27899: Assembly joined the code block language list.
  @backlog @desktop @priority-low
  Scenario: Assembly can be picked as a code block's language
    Given rich text editing is on and the draft holds a code block
    When the user picks "Assembly" from the code block's language list
    Then the block is highlighted as Assembly

  # Upstream #23446: a fence tagged "Text", "TEXT", "plaintext" or "txt" showed its raw spelling
  # instead of selecting "Plain text".
  @backlog @desktop @priority-low
  Scenario Outline: Plain text fences of any spelling are plain text
    Given rich text editing is on
    When the user pastes a code block fenced as "<tag>"
    Then the code block's language reads "Plain text"
    And the language list offers "Plain text" once, checked

    Examples:
      | tag       |
      | Text      |
      | TEXT      |
      | plaintext |
      | txt       |

  @desktop
  Scenario Outline: Markers that do not make a style are left as typed
    Given rich text editing is on
    When the user types "<typed>"
    Then the draft reads "<typed>" with nothing styled

    Examples:
      | typed            |
      | 2 * 3 * 4        |
      | snake_case_name  |
      | \*not bold\*     |
      | **never closed   |

  @desktop
  Scenario: Markers inside code are part of the code
    Given rich text editing is on
    When the user types "`**kwargs`"
    Then the draft shows "**kwargs" as code, not in bold

  @backlog @desktop
  Scenario: The markers of styled text show while the caret is on it
    Given rich text editing is on and the draft shows "bold" in bold
    When the user moves the caret into "bold"
    Then the draft shows "**bold**"
    When the user moves the caret out of it
    Then the draft shows "bold" in bold

  @backlog @desktop
  Scenario: Up and Down at the draft's edges leave the caret outside styled markers
    Given rich text editing is on and the draft starts and ends with "bold" in bold
    When the user presses Up on the first line or Down on the last line
    Then the caret stops outside the bold markers
    And text the user types lands outside the bold text

  # Upstream #22011: macOS Command-arrow stops outside styled markers at line and draft edges
  @backlog @desktop
  Scenario: Command-arrow on macOS leaves the caret outside styled markers
    Given the user is on macOS
    And rich text editing is on and the draft ends with "bold" in bold
    When the user presses Command-Right or Command-Down
    Then the caret stops outside the bold markers
    And Shift with the same keys extends the selection to that edge

  @backlog @desktop
  Scenario: A task in the draft is ticked with the keyboard or the pointer
    Given rich text editing is on and the draft holds an unchecked task "milk"
    When the user ticks the task
    Then the message is sent as "- [x] milk"

  @desktop
  Scenario Outline: Typing an opening mark over a selection wraps it
    Given the draft reads "hello world" with "world" selected
    When the user types <mark>
    Then the draft reads hello <wrapped>
    And "world" is still selected

    Examples:
      | mark | wrapped   |
      | (    | (world)   |
      | [    | [world]   |
      | {    | {world}   |
      | "    | "world"   |
      | '    | 'world'   |
      | `    | `world`   |
      | <    | <world>   |
      | *    | *world*   |
      | _    | _world_   |

  # Upstream #20350: text the input method is still composing is not a selection, so a
  # Compose or dead-key sequence leaves only the composed letter.
  @desktop
  Scenario: Composing an accented letter adds no quotes
    Given the draft reads "sch"
    When the user types Compose, then ", then o
    Then the draft reads "schö"

  @desktop
  Scenario Outline: Typing an opening mark over a reference or styled text replaces it
    Given the draft's selection covers <selection>
    When the user types (
    Then the selection is replaced by "("

    Examples:
      | selection          |
      | a file reference   |
      | text shown in bold |

  @backlog @desktop @priority-low
  Scenario Outline: An arrow key steps over a reference in one press
    Given the caret is just <side> a file reference in the draft
    When the user presses <key>
    Then the caret is on the other side of the reference

    Examples:
      | side   | key   |
      | after  | Left  |
      | before | Right |

  @backlog @desktop @priority-low
  Scenario Outline: Home and End on macOS go to the edges of the line as shown
    Given the user is on macOS
    And the draft holds one long paragraph wrapped onto three lines, with the caret in the second
    When the user presses <key>
    Then the caret is at the <edge> of the second line as shown

    Examples:
      | key  | edge  |
      | Home | start |
      | End  | end   |

  @backlog @desktop
  Scenario: A stashed prompt takes its images, files and references with it
    Given the draft reads "look at this" and carries an image, an uploaded file and a terminal excerpt
    When the user stashes the prompt
    Then the composer holds no text, image, file or excerpt
    When the user restores the stashed prompt
    Then the draft reads "look at this" and carries the image, the file and the terminal excerpt again

  # Upstream #18843: stashed prompts keep their thread-context references and restoring resolves them.
  @backlog @desktop
  Scenario: A stashed prompt keeps the threads it refers to
    Given the draft refers to the thread "Checkout redesign"
    When the user stashes the prompt and restores it later
    Then the draft refers to "Checkout redesign" again
    And sending it gives the agent that thread's context

  @backlog @desktop
  Scenario: A prompt stashed in one thread is restored in another and keeps that thread's model
    Given the user stashed "half-finished idea" in a thread on Codex
    When the user opens a thread on Claude and restores the stashed prompt
    Then the draft reads "half-finished idea"
    And the thread still runs on Claude

  @desktop @priority-high
  Scenario: Stashed prompts are still there after a restart
    Given the user stashed "half-finished idea" with an image
    When the app is restarted
    Then the stash lists "half-finished idea" with its image

  @backlog @desktop
  Scenario: A stashed prompt with files is restored only where its files were uploaded
    Given the user stashed a prompt with the file "trace.log" in a thread on the environment "laptop"
    When the user restores it in a thread on the environment "server"
    Then the user sees an "error" toast "Stashed files belong to another environment" saying "Restore this prompt in the environment that received its files."
    And the prompt is still stashed

  @backlog @desktop
  Scenario Outline: A restored prompt says which attachments did not come back
    Given the user stashed a prompt with "big.png" and <problem>
    When the user restores the stashed prompt
    Then the user sees a "warning" toast "Some attachments were not restored" saying "<reason>"
    And the prompt's text is restored

    Examples:
      | problem                                              | reason                                                                                     |
      | the image was too large for the stash to keep        | big.png exceeded the stash size limit when this prompt was saved.                          |
      | the image could not be read when it was stashed      | big.png could not be read when this prompt was saved.                                      |
      | the draft already carries 100 attachments            | big.png could not be restored: the composer is at its 100-attachment limit.                |

  @backlog @desktop
  Scenario: A stashed file kept longer than a day has to be attached again
    Given the user stashed a prompt with the file "trace.log" more than 24 hours ago
    When the user restores the stashed prompt
    Then "trace.log" comes back as a file that must be attached again
    And the user sees a "warning" toast "Some attachments were not restored" saying "trace.log: stashed files are kept for 24 hours and this upload expired. Attach the file again."

  @backlog @desktop
  Scenario: A prompt whose file must be attached again cannot be stashed
    Given the draft carries a file whose upload a restart interrupted
    When the user stashes the prompt
    Then the user sees an "error" toast "Attach dropped files again or remove them before stashing"
    And the draft is unchanged

  @backlog @desktop
  Scenario: A prompt is not stashed while a pasted reference is still arriving
    Given the user pasted a reference whose file is still being fetched
    When the user stashes the prompt
    Then the user sees an "info" toast "Still bringing a pasted attachment into this message." saying "Stash again once its chip resolves."
    And the draft is unchanged

  @desktop
  Scenario: Stashing an empty draft opens the stash when several prompts are stashed
    Given the user stashed "first idea" and "second idea"
    And the composer is empty
    When the user stashes the prompt
    Then the stash lists "second idea" and then "first idea"
    And the composer is still empty

  @backlog @desktop
  Scenario Outline: The stash is left alone while the composer is doing something else
    Given the draft reads "half-finished idea"
    And <state>
    When the user presses the stash shortcut
    Then <outcome>

    Examples:
      | state                                       | outcome                                              |
      | an approval is waiting for an answer        | nothing is stashed and the draft is unchanged        |
      | a new thread still needs its project chosen | nothing is stashed and the draft is unchanged        |
      | the command palette is open                 | nothing is stashed and the draft is unchanged        |
      | the thread is being rolled back             | nothing is stashed and the draft is unchanged        |
      | a question from the agent is waiting        | the stash opens or closes and the answer is not stashed |

  @backlog @desktop @priority-low
  Scenario: Holding the stash shortcut stashes the prompt once
    Given the draft reads "half-finished idea" and nothing is stashed
    When the user holds the stash shortcut so the key repeats
    Then one prompt is stashed
    And it is not restored again by the repeats

  @backlog @desktop
  Scenario: The composer shows how many prompts are stashed
    Given the user stashed 3 prompts
    When the user looks at the composer
    Then the composer shows that 3 prompts are stashed
    And choosing that count opens the stash
    But no count is shown when nothing is stashed or while an approval is waiting

  @desktop
  Scenario Outline: A stashed prompt is listed by what it holds
    Given the user stashed <prompt>
    When the user opens the stash
    Then the prompt is listed as "<listed>"
    And the prompt says how long ago it was stashed

    Examples:
      | prompt                                    | listed                              |
      | "fix the build"                           | fix the build                       |
      | a prompt of 200 characters                | its first 90 characters and "…"     |
      | two images and no text                    | (2 images)                          |
      | one image and no text                     | (1 image)                           |
      | one file and no text                      | (1 file)                            |
      | one image, one file and no text           | (2 attachments)                     |

  # Upstream #32404: a stashed prompt cut in the middle of an emoji ended in a broken character.
  @desktop @backlog @priority-low
  Scenario: A stashed prompt's listing is cut before an emoji, not through it
    Given the user stashed a prompt with an emoji across its 90th character
    When the user opens the stash
    Then the listing ends with the last whole character before the emoji and "…"

  # Upstream #37498: a stashed prompt that mentioned a thread was listed with the mention's raw link, cutting off the rest.
  @backlog @desktop @priority-low
  Scenario: A stashed prompt names the threads and machines it mentions
    Given the user stashed "Pick up where", a mention of the thread "Release notes" and "stopped"
    When the user opens the stash
    Then the prompt is listed as "Pick up where Release notes stopped"

  @backlog @desktop @priority-low
  Scenario: The stash is worked from the keyboard
    Given the user stashed "first idea" and "second idea" and the stash is open
    When the user presses Up on the first prompt
    Then the last prompt is highlighted
    When the user presses Enter
    Then that prompt is restored into the draft
    When the user opens the stash again and presses Escape
    Then the stash closes and nothing is restored

  @backlog @desktop @priority-low
  Scenario: A stashed prompt is deleted from the keyboard
    Given the user stashed "first idea" and "second idea" and the stash is open
    When the user presses Ctrl+Backspace on "second idea"
    Then only "first idea" is stashed
    When the user deletes "first idea" as well
    Then the stash closes

  # Upstream #18841: stash shortcuts only act in the composer and the stash drawer
  @backlog @desktop @priority-low
  Scenario: Stash keys do nothing while the user works in another dialog or field
    Given the user has stashed "first idea"
    And the user is typing in a dialog outside the composer
    When the user presses a stash key
    Then nothing is stashed or restored
    And the dialog keeps the keypress

  @desktop
  Scenario: An empty stash says how to fill it
    Given nothing is stashed
    When the user opens the stash
    Then the stash says "Nothing stashed yet. Press Ctrl+S with a prompt in the composer to stash it."

  @backlog @desktop @priority-low
  Scenario: The stash closes when the user goes back to writing
    Given the stash is open
    When the user types in the composer
    Then the stash closes
    And the same happens when a suggestion list opens

  @backlog @desktop @priority-low
  Scenario: A stashed prompt whose images are still being kept says so
    Given the user stashed a prompt with two large images a moment ago
    When the user opens the stash
    Then the prompt says it is saving 2 images
    And a prompt that lost an image says "1 image dropped"

  @backlog @desktop @priority-low
  Scenario: Images still being kept are not lost when their prompt is restored at once
    Given the user stashed a prompt with two large images
    When the user restores it before the images are kept
    Then the user sees a "warning" toast "Stashed images did not attach"
    And the user is told to attach the 2 images again if they are still needed

  @desktop @priority-high
  Scenario: A prompt that cannot be kept in the stash stays in the composer
    Given the draft reads "half-finished idea"
    When the user stashes the prompt and the stash cannot be written
    Then the user sees an "error" toast "Could not stash this prompt"
    And the draft still reads "half-finished idea"

  # Browser tab only: the stash lived in the page's storage, which a browser may block or fill.
  @dropped @desktop
  Scenario Outline: A stash the browser cannot keep warns that it may not last
    When <event> and the browser's storage refuses the change
    Then the user sees a "warning" toast "<title>"

    Examples:
      | event                                   | title                                     |
      | the user stashes a prompt               | Stashed prompt will not survive a reload  |
      | the user stashes a prompt with images   | Stashed images were not saved             |
      | the user restores a stashed prompt      | Restored prompt may reappear in the stash |
      | the user deletes a stashed prompt       | Stash entry may come back                 |

  # Browser tab only: the shortcut is taken from the browser so its own save dialog never opens.
  @dropped @desktop
  Scenario: The stash shortcut never opens the browser's save dialog
    Given the composer is empty and nothing is stashed
    When the user presses the stash shortcut
    Then the browser does not offer to save the page

  @backlog @desktop @priority-low
  Scenario Outline: An empty composer says what it is waiting for
    Given the composer is empty
    And <state>
    Then the composer reads "<hint>"

    # Upstream #21503: an approval no longer locks the composer; its hint says a message
    # declines the approval and redirects the agent.
    Examples:
      | state                                              | hint                                                                 |
      | nothing is waiting on the user                     | Ask anything, @tag files/folders, $use skills, or / for commands     |
      | an approval is waiting for an answer               | Send a message to decline and redirect the agent                     |
      | a question with only fixed choices is waiting      | Choose an option above                                               |
      | a question that takes a typed answer is waiting    | Type your own answer, or leave this blank to use the selected option |
      | a proposed plan is waiting to be implemented       | Add feedback to refine the plan, or leave this blank to implement it |
      | a new thread still needs its project chosen        | Choose a project above to start a thread                             |
      | no provider can be used                            | Enable a provider in Settings to send a message                      |
      | the environment is disconnected                    | Ask for changes, send follow-ups, or attach images                   |

  @backlog @desktop @priority-low
  Scenario: A draft that holds only a reference shows no hint
    Given the draft carries a terminal excerpt and no text
    Then the composer shows the excerpt and no hint about what to type

  @backlog @desktop
  Scenario Outline: The composer takes no typing while something else must be settled first
    Given <state>
    When the user types "hello"
    Then the draft does not change

    Examples:
      | state                                              |
      | the environment is still connecting                |
      | an approval is waiting for an answer               |
      | a new thread still needs its project chosen        |
      | a question with only fixed choices is waiting      |
      | the user's answer to a question is being submitted |

  @desktop @priority-high
  Scenario: Turning rich text on or off keeps the draft
    Given the draft reads "fix **this** and - [ ] that" with a file reference
    When the user turns rich text editing on and then off again
    Then the draft reads the same text with the same file reference

  @backlog @desktop @priority-low
  Scenario: A ticked task is written the same way however the user typed it
    Given rich text editing is on
    When the user types "- [X] milk"
    Then the message is sent as "- [x] milk"

  @backlog @desktop @priority-low
  Scenario: Moving the caret from elsewhere in the app brings it into view
    Given the draft is long enough to scroll and is scrolled to its start
    When a reference is added at the end of the draft
    Then the draft scrolls so the caret and the new reference can be seen

  @backlog @desktop @priority-low
  Scenario: Cancelling the comment on a quote just made takes the quote out again
    Given the user cited the assistant's paragraph about caching and has not yet saved a comment
    When the user cancels the comment
    Then the draft no longer quotes that paragraph
    But cancelling an edit of an older quote keeps the quote and its comment

  # Upstream #19450: a comment written under a quote is sent as its own paragraph.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A comment under a quote is sent apart from the quote
    Given the composer holds a quote from the agent's reply
    When the user types a comment on the line under it and sends the message
    Then the quote and the comment arrive as separate paragraphs

  # Upstream #29663: a rule typed right under a line was sent so that Markdown read the line as a heading.
  @desktop @backlog
  Scenario: A horizontal rule typed under a line is sent as a rule
    Given rich text editing is on
    When the user types "Please review the changes", then "---" on the next line, then "Then run the tests" and sends the message
    Then the sent message shows the first line as text, a rule, and the last line
    And the agent receives an empty line before "---"
    And a draft reopened with such a rule has the caret where the user left it

  @backlog @shared
  Scenario: Composer suggestions are usable with a screen reader
    Given a screen reader is running
    When the user opens a suggestion menu for files, skills, commands or pull requests
    Then the highlighted suggestion is announced while focus stays in the editor
    And loading and empty results are announced
    And closing the menu leaves nothing dangling for the reader

  @shared @backlog-mobile @priority-high
  Scenario: One undo undoes one action
    Given the user typed, pasted, then typed more
    When the user undoes once
    Then only the last action is undone

  # Upstream #18466: undo after a thread switch put a deleted chip from the other draft back.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: Undo does not reach into another thread's draft
    Given the user deleted a file chip from the draft of "Alpha"
    When the user switches to "Beta" and undoes
    Then nothing from the draft of "Alpha" is put into the draft of "Beta"
    But undoing in "Alpha" before switching brings the chip back whole

  # Upstream #17614: an input method composing before a skill mention keeps its text.
  @backlog @shared @priority-low
  Scenario: Typing with an input method before a skill mention keeps the composition
    Given the composer holds a skill mention
    When the user types pinyin directly before it with a Chinese input method
    Then the letters stay a composition until the user picks a candidate
    And the picked characters are inserted before the mention

  @backlog @shared @priority-low
  Scenario: Typing before or after bold at a line's edge can be plain
    Given rich text editing is on and a line starts with bold text
    When the user moves the caret to the start of the line
    Then the caret can be placed to type plain text in front of the bold
    And the arrow keys step between typing plain and typing bold before moving on

  # Upstream #19186: typed underscores stay literal; only asterisks italicise.
  @desktop
  Scenario: Typed underscores stay as they are
    Given rich text editing is on
    When the user types "rename _old_name_ to new_name"
    Then the draft reads "rename _old_name_ to new_name"
    And nothing in it is italic

  # Upstream #37495: a reopened draft turned the underscores of non-Latin names into emphasis and sent the wrong names.
  @backlog @desktop @priority-high
  Scenario Outline: A name with an underscore survives reopening the draft
    Given rich text editing is on
    And the draft reads "<text>"
    When the app is restarted and the user types "!" at the end of the draft
    Then the draft reads "<text>!"
    And nothing in it is italic

    Examples:
      | text                            |
      | переименуй файл_один и файл_два |
      | 重命名 文件_一 和 文件_二       |
      | rename file_one and file_two    |

  # Upstream #18786: a bare marker without a space was taken for an empty list item and deleted.
  @shared @backlog-mobile @priority-low
  Scenario: Enter after a number with no space keeps it
    Given the draft's last line is "2."
    When the user starts a new line
    Then the line "2." is kept and a new line starts below it

  # Upstream #28047: a Labs option, off by default, shows the next prompt Claude or Codex predicts.
  @backlog @mc @desktop @plugin-claude @plugin-codex @priority-low
  Scenario: The empty composer suggests the next prompt after a Claude or Codex turn
    Given "Suggest next prompt" is on in Labs
    When a Claude or Codex turn the user started completes
    Then the empty composer shows the predicted next message as a hint, with Tab to take it
    And Tab puts it in the draft to edit or send, and Escape dismisses it
    And no suggestion shows while a question or approval waits, or for an agent's delegated thread

  # Upstream #37292: Codex imitated the notice of a finished delegated task, with an invented result, as the next prompt.
  @backlog @mc @plugin-codex @priority-low
  Scenario: A suggestion that imitates a delegated task's notice is not offered
    Given "Suggest next prompt" is on in Labs
    And a Codex turn was started by the notice that a delegated task finished
    When Codex predicts a next message that begins "Delegated task"
    Then no suggestion is offered
  # Upstream #22997: completing a list marker inside existing text kept a paragraph on screen
  # while the draft saved a list.
  @backlog @desktop
  Scenario: Completing a list marker in existing text turns the line into a list
    Given rich text editing is on
    And the draft's line reads "-item"
    When the user types a space after "-"
    Then the line is shown as a bulleted list item "item"
  # Upstream #14870: typing a backtick over a selection put in literal markers.
  @backlog @desktop
  Scenario Outline: Typing a marker over selected text formats it
    Given rich text editing is on
    And the user selected "total" in the draft
    When the user types "<marker>"
    Then "total" is shown as <style>

    Examples:
      | marker | style   |
      | `      | code    |
      | *      | italics |
      | _      | italics |
  # Upstream #34307: indenting a code block whose first line was blank dropped the leading blank line from selection.
  @backlog @desktop @priority-low
  Scenario: Indenting a selected code block keeps a leading blank line selected
    Given a composer code block starts with a blank first line followed by code
    When the user selects the whole code block and presses Tab twice
    Then the leading blank line stays included in the selection across both indents

  # Upstream #26172: Linux middle-click paste ignored gtk-enable-primary-paste across composer, terminal and preview.
  @backlog @desktop
  Scenario: Middle-click paste on GNOME follows gtk-enable-primary-paste
    Given the user runs HAL-C2 on GNOME with "gtk-enable-primary-paste" turned off
    When the user middle-clicks in the composer, terminal or a preview page after selecting text
    Then the primary selection is not pasted

  # Upstream #38943: GNOME's setting is off by default on other desktops too, where no app follows it.
  @backlog @desktop
  Scenario Outline: GNOME's middle-click paste setting counts only on GNOME
    Given the user's Linux desktop is <desktop> and "gtk-enable-primary-paste" is off
    When the user selects text and middle-clicks in the composer
    Then <outcome>

    Examples:
      | desktop        | outcome                     |
      | GNOME          | nothing is pasted           |
      | Ubuntu's GNOME | nothing is pasted           |
      | XFCE           | the selected text is pasted |
      | KDE Plasma     | the selected text is pasted |

  # Upstream #27909: the composer suppressed arrow ligatures that sent messages displayed.
  @backlog @desktop @priority-low
  Scenario: The composer renders arrow ligatures consistently with sent messages
    Given the interface font supports arrow ligatures such as "->" and "=>"
    When the user types "->" or "=>" in the composer
    Then the composer renders them with the same ligatures used in sent messages
  # Upstream #27280: pasting text with Windows CRLF or bare CR line endings collapsed blank lines
  # and landed the caret before the pasted text.
  @shared @backlog-mobile @priority-high
  Scenario Outline: Pasting text with <ending> line endings keeps blank lines and puts the caret at the end
    Given the composer is empty
    When the user pastes text containing "<ending>" line endings and a blank line between two paragraphs
    Then the draft keeps the blank line between the two paragraphs
    And typing next appends after the pasted text

    Examples:
      | ending |
      | CRLF   |
      | CR     |

  # Upstream #34493: composer formatting ran before app keybindings on Mod+B, Mod+I and Mod+E;
  # an app keybinding wins when it handles the chord, and lets formatting run when it declines.
  @backlog @desktop
  Scenario: An app keybinding on a formatting chord runs instead of formatting the selection
    Given a user keybinding binds Mod+I to an app action
    And the user has selected "hello" in the composer
    When the user presses Mod+I
    Then the app action runs and "hello" is not italicised
    But if the app keybinding declines the chord, "hello" is italicised as usual

  # Upstream #34802: pressing Backspace right after a list shortcut deleted the list marker instead
  # of undoing the list back to what the user typed.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario Outline: Backspace right after a list shortcut keeps the typed marker
    Given the user types "<typed>" on a new line in the composer so it becomes a list
    When the user presses Backspace immediately
    Then the line is plain text reading "<typed>"

    Examples:
      | typed |
      | -     |
      | *     |
      | +     |
      | 1.    |
  # Upstream #35454: when vertical space above the composer was short (e.g. with a bottom
  # terminal open), Prompt Stash kept its full height and overlapped the composer editor.
  @backlog @desktop
  Scenario: Prompt Stash shrinks and scrolls above the composer when vertical space is short
    Given the user has 20 stashed prompts and little vertical space above the composer
    When the user opens Prompt Stash
    Then the stash panel fits inside the space above the composer without covering the editor
    And the user can scroll through every stashed entry and restore the last one

  # Upstream #36574: a stale tab no longer erases finalized stashed images.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: A stale window cannot erase a finished stash image
    Given another window saw a stashed prompt before its image finished saving
    When that window saves a stash change after the image is ready
    Then restoring the prompt after a restart still brings back its image

  # Upstream #36574: a stale tab no longer erases finalized stashed images.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: A failed stash image save remains recoverable in the original window
    Given the final save of a stashed image failed
    When another window writes the pending stash entry
    Then the original window can still restore the image

  # Upstream #28308: stashing waits for pasted images to finish compressing.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Stashing waits for a pasted image to finish compressing
    Given a draft has text and a pasted image still being compressed
    When the user tries to stash it
    Then the draft stays intact and the user is asked to stash again after compression

  # Upstream #36285: a new line after closed formatting starts plain.
  @shared @backlog-mobile @priority-high
  Scenario: A new line after closed formatting starts plain
    Given the user just closed inline code or bold text
    When the user presses Shift+Return and types more text
    Then the new line is plain and the previous formatting remains

  # Upstream #36325: dismissing composer suggestions leaves a touch keyboard hidden.
  @backlog @desktop @mobile @priority-low
  Scenario: Dismissing composer suggestions leaves a touch keyboard hidden
    Given a tablet user has composer suggestions open with the keyboard hidden
    When the user dismisses the suggestions
    Then the keyboard stays hidden

  # Upstream #36363: pasted links and paths keep literal underscores.
  @shared @backlog-mobile @priority-high
  Scenario: Pasted links and paths keep literal underscores
    Given the user pastes a URL and path containing paired underscores
    When the user reopens the draft
    Then both strings retain every underscore as literal text

  # Upstream #36436: a middle click outside the composer leaves the Linux draft alone.
  @backlog @desktop @priority-high
  Scenario: A middle click outside the composer leaves the Linux draft alone
    Given the composer has focus and Linux has selected text
    When the user middle-clicks empty space in the conversation
    Then the draft receives no pasted text

  # Upstream #35603: gitignore fenced code blocks in the rich-text composer were not highlighted as ini the way chat messages highlight them.
  @backlog @desktop @priority-low
  Scenario: A gitignore code fence in the rich-text composer highlights as ini
    Given the user writes a fenced code block tagged "gitignore" in the rich-text composer
    Then the composer highlights it using the "ini" grammar, matching chat messages

  # Upstream #31314: pressing Up arrow in an empty composer stripped thread and machine mentions
  # from recalled prompts instead of restoring their reference records.
  @backlog @desktop
  Scenario: Up-arrow prompt recall keeps thread and machine mentions
    Given the user sent a prompt containing a thread mention and a machine mention
    When the user presses Up arrow in an empty composer to recall that prompt
    Then the recalled prompt restores both the thread mention and the machine mention as live references
    And stepping to a recalled prompt without mentions clears those attached references

  # Upstream #37183: going back to edit a sent message dropped its thread and machine mentions.
  @backlog @desktop
  Scenario: Going back to edit a sent message keeps its thread and machine mentions
    Given the user sent "Review" with a mention of the thread "Release notes" and of the machine "studio"
    When the user chooses to edit from that message and the thread is rewound
    Then the composer holds "Review" with both mentions as live references
    And references that were already in the draft are kept once each

  # Upstream #28780: stashing a prompt that mentioned a machine dropped the environment context
  # on restore and left an empty draft behind; restoring a stash with a machine while answering
  # an agent question is refused so the entry is kept.
  @backlog @desktop
  Scenario: A stashed prompt keeps its machine mentions
    Given the draft mentions the environment "build-box"
    When the user stashes the prompt
    Then the source draft is cleared
    When the user restores the stashed prompt in another thread
    Then the "build-box" environment mention is restored and sent with the message

  @backlog @desktop @priority-low
  Scenario: Restoring a stashed prompt with a machine mention is refused while answering a question
    Given the user stashed a prompt that mentions the environment "build-box"
    And the agent is waiting for an answer to a question
    When the user tries to restore the stashed prompt
    Then restoring is refused with an explanation and the stashed entry is kept
