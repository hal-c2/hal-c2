# Sources:
#   https://github.com/pingdotgg/t3code/pull/36584
#   https://github.com/pingdotgg/t3code/pull/32666
#   https://github.com/pingdotgg/t3code/pull/22161
#   https://github.com/pingdotgg/t3code/pull/24928
#   https://github.com/pingdotgg/t3code/pull/18063
#   https://github.com/pingdotgg/t3code/pull/20284
#   https://github.com/pingdotgg/t3code/pull/20051
#   https://github.com/pingdotgg/t3code/pull/21398
#   https://github.com/pingdotgg/t3code/pull/30546
#   https://github.com/pingdotgg/t3code/pull/24983
#   apps/mobile/src/features/terminal/ (sessions, status, text size, accessory keys, context)
#   apps/mobile/modules/hal-c2-terminal
#   apps/mobile/src/features/threads/ThreadGitControls.tsx (terminal menu: scripts, sessions, new terminal)
#   apps/mobile/src/features/threads/ThreadRouteScreen.tsx (terminal needs a workspace folder)
#   https://github.com/pingdotgg/t3code/pull/25828
# Terminal sessions are specified in features/terminal/. This file covers using a terminal
# with a touch keyboard on a small screen.
#   https://github.com/pingdotgg/t3code/pull/36023
#   https://github.com/pingdotgg/t3code/pull/36115

Feature: Using a terminal on a phone
  The phone can open the thread's terminals, type with an accessory row for the keys a
  touch keyboard lacks, and send what is on screen to the agent.

  Background:
    Given the phone is paired with "My MacBook"
    And the user is in the thread "Fix checkout"

  @mobile
  Scenario: Opening the terminal attaches to the thread's session
    When the user opens the terminal
    Then the user sees that the terminal is opening
    And the thread's terminal session is shown

  @mobile
  Scenario: Opening the terminal shows a shell that is already running
    Given the thread's shell "term-2" is running and "term-1" is not
    When the user opens the terminal without choosing one
    Then "term-2" is shown

  @mobile
  Scenario: Opening the terminal prefers the first shell when several are running
    Given the thread has "term-1" and "term-2" running
    When the user opens the terminal without choosing one
    Then "term-1" is shown

  @mobile
  Scenario: A terminal opens in the folder the thread works in
    Given the thread works in its own worktree
    When the user opens a terminal that has not been started
    Then its shell starts in the thread's worktree

  @mobile
  Scenario: A terminal remembers the size it had
    Given the user has opened "term-1" on the phone before
    When the user opens "term-1" again
    Then it opens at the size it last had
    And it does not briefly show another size

  @mobile
  Scenario: A terminal of an environment that is not connected waits for it
    Given the environment "My MacBook" is not connected
    When the user opens the terminal
    Then the user is told the terminal will load when the environment is ready
    And the user is offered to reconnect it

  @mobile
  Scenario Outline: The terminal shows the state of its session
    Given the terminal session is <state>
    Then the terminal is labelled "<label>"

    Examples:
      | state                    | label        |
      | running a task           | Task running |
      | waiting for input        | Ready        |
      | starting                 | Starting     |
      | finished                 | Exited       |
      | failed to start          | Error        |
      | not started yet          | Not started  |

  @mobile
  Scenario: The user opens another terminal
    Given the terminal "term-1" is open
    When the user opens a new terminal
    Then "term-2" is shown
    And both terminals are listed

  @mobile
  Scenario: The user switches between terminals
    Given "term-1" and "term-2" are open
    When the user switches to "term-1"
    Then "term-1" is shown

  @mobile
  Scenario: Exiting a terminal returns to the previous live session
    Given "term-1" and "term-2" are open and the user is in "term-2"
    When the shell in "term-2" exits
    Then "term-1" is shown

  @mobile
  Scenario: Exiting the last terminal returns to the thread
    Given only "term-1" is open
    When the shell in "term-1" exits
    Then the thread is shown

  @mobile
  Scenario: Back from a terminal opened over the thread's files returns to the files
    Given the user has the thread's files open
    When the user opens the terminal
    And the user steps back from the terminal
    Then the thread's files are shown

  @mobile
  Scenario: A shell that ends under the user's open terminal screen is left on return
    Given the user is in "term-1" and has opened another screen over it
    And the shell in "term-1" exits
    When the user returns to the terminal
    Then the terminal is left for the previous live session or the thread
    And the ended shell is not shown

  @mobile
  Scenario: A shell that came back before the user returned is kept
    Given the user is in "term-1" and has opened another screen over it
    And the shell in "term-1" exits
    And "term-1" starts again before the user returns
    When the user returns to the terminal
    Then "term-1" is still shown

  @mobile
  Scenario: Exiting a terminal falls back to the nearest live one below it
    Given "term-1", "term-3" and "term-4" are running and the user is in "term-3"
    When the shell in "term-3" exits
    Then "term-1" is shown

  @mobile
  Scenario: Exiting the first terminal falls back to the nearest live one above it
    Given "term-1" and "term-3" are running and the user is in "term-1"
    When the shell in "term-1" exits
    Then "term-3" is shown

  @mobile
  Scenario: A terminal that ended while away starts again on attach
    Given "term-1" ended while no terminal screen of the phone had it open
    When the user opens the terminal
    Then "term-1" starts a new shell

  @mobile
  Scenario Outline: The accessory row types keys a touch keyboard lacks
    Given the user is typing in the terminal
    When the user presses "<key>" on the accessory row
    Then the terminal receives <input>

    Examples:
      | key    | input                  |
      | esc    | Escape                 |
      | tab    | Tab                    |
      | ctrl   | a Control chord        |
      | alt    | an Alt chord           |
      | up     | the Up arrow           |
      | ~      | a tilde                |
      | \|     | a pipe                 |
      | paste  | the clipboard contents |

  # Upstream #21398: the arrow keys started off the screen, after six other keys, which made
  # prompts such as Claude Code's trust prompt hard to answer.
  @backlog @mobile @priority-low
  Scenario: The arrow keys lead the accessory row
    Given the user is typing in the terminal on a phone
    When the user opens the accessory row
    Then the up, down, left and right arrows are the first keys shown

  @mobile
  Scenario: Touching the terminal brings up the keyboard
    Given the terminal is shown and the keyboard is hidden
    When the user touches the terminal
    Then the keyboard is shown

  # Upstream #20051: focusing the Android terminal offered password managers' logins.
  @backlog @mobile @priority-low
  Scenario: Typing in the terminal does not offer saved passwords
    Given the user is on an Android phone with a password manager
    When the user touches the terminal to type
    Then the keyboard opens without offering saved logins to fill

  # Upstream #30546: the iOS terminal offered only the English keyboard and sent each keystroke at
  # once, so Pinyin, Kana and Hangul could not compose.
  @backlog @mobile
  Scenario Outline: The terminal takes <language> typed with an input method
    Given the phone has the <keyboard> keyboard
    When the user types "<keys>" in the terminal with it and picks "<word>"
    Then the terminal receives "<word>" once
    And none of "<keys>" is sent before the word is picked

    Examples:
      | language | keyboard | keys  | word |
      | Chinese  | Pinyin   | nihao | 你好   |
      | Japanese | Kana     | にほん   | 日本   |
      | Korean   | Hangul   | ㅎㅏㄴ   | 한    |

  # Upstream #24983: keyboards that delete through the input method (FUTO, AOSP) swallowed the
  # first Backspace presses, because the terminal's input field had already been cleared.
  @backlog @mobile
  Scenario: Backspace deletes in the terminal on the first press with any Android keyboard
    Given the user typed "ls -la" in the terminal with a keyboard that deletes through the input method
    When the user presses Backspace once
    Then the terminal receives one delete

  @mobile
  Scenario: Dragging a finger over the terminal scrolls its history
    Given the terminal has more output than fits on screen
    When the user drags a finger down the terminal
    Then older output is shown
    And the terminal scrolls one row for each row's height the finger moved

  @mobile
  Scenario: A quick flick keeps the terminal scrolling until a touch stops it
    Given the terminal has more output than fits on screen
    When the user flicks the terminal
    Then the terminal keeps scrolling for a moment
    When the user touches the terminal while it is scrolling
    Then it stops

  # Upstream #32666: an Android hardware keyboard's arrows, Tab, Shift+Tab and Escape sent nothing to the terminal.
  @mobile
  Scenario Outline: A keyboard attached to a tablet types control keys into the terminal
    Given a hardware keyboard is attached to a tablet
    When the user presses "<keys>" in the terminal
    Then the terminal receives <input>

    Examples:
      | keys       | input                         |
      | Escape     | Escape                        |
      | Up         | the Up arrow                  |
      | Left       | the Left arrow                |
      | Tab        | Tab                           |
      | Shift-Tab  | back-tab                      |
      | Ctrl-C     | Control-C                     |
      | Ctrl-Z     | Control-Z                     |
      | Backspace  | the delete key                |
      | Enter      | Return                        |

  # Upstream #18063: Backspace works when Android sends it without a key code.
  @backlog @mobile @priority-low
  Scenario: Backspace deletes in the terminal on keyboards that send no key code
    Given an Android keyboard that sends Backspace without a key code
    When the user presses Backspace in the terminal
    Then the character before the cursor is deleted

  # Upstream #24928: on Android a hardware Enter sent the command and then moved focus off the
  # terminal; the keypad's Enter did nothing.
  @backlog @mobile
  Scenario Outline: A hardware Enter keeps the terminal focused
    Given a hardware keyboard is attached to an Android phone
    When the user presses <key> in the terminal
    Then the terminal receives one Return
    And the next keys the user types still go to the terminal

    Examples:
      | key              |
      | Enter            |
      | the keypad Enter |

  @mobile
  Scenario: The shell is told the size that fits when the phone changes shape
    Given the terminal is shown
    When the phone is turned or the keyboard opens
    Then the shell is told how many columns and rows now fit
    And the shell is not told again while the size is unchanged

  @backlog @mobile @priority-low
  Scenario: Prompt symbols are drawn without an installed symbol font
    When the shell prints a prompt with powerline separators and file-type icons
    Then the terminal draws those symbols
    And the text keeps its own font and cell size

  @mobile
  Scenario: The user clears the terminal screen
    Given the terminal shows earlier output
    When the user clears the terminal
    Then the terminal screen is empty

  @mobile
  Scenario Outline: The accessory row offers the modifier keys of the computer the shell runs on
    Given the thread's environment runs on <system>
    When the user opens the accessory row
    Then it offers the modifier keys <modifiers>

    Examples:
      | system  | modifiers    |
      | macOS   | cmd and ctrl |
      | Linux   | ctrl and alt |
      | Windows | ctrl and alt |

  @mobile
  Scenario: A modifier key applies to the next key only
    Given the user has pressed "ctrl" on the accessory row
    When the user types "c"
    Then the terminal receives a Control-C
    And "ctrl" is no longer waiting for a key

  # Upstream #22161: Ctrl with an arrow sent a plain arrow, and Alt sent an extra escape.
  @mobile
  Scenario Outline: A modifier key applies to the arrow keys too
    Given the thread's environment runs on <system>
    And the user has pressed "<modifier>" on the accessory row
    When the user presses "<arrow>" on the accessory row
    Then the terminal receives <input>
    And "<modifier>" is no longer waiting for a key

    Examples:
      | system | modifier | arrow | input                       |
      | Linux  | ctrl     | up    | the Up arrow with Control   |
      | Linux  | alt      | left  | the Left arrow with Meta    |
      | macOS  | cmd      | up    | the Up arrow with Meta      |

  # The row has no Option key on a Mac; T3 Code's phone app did the same.
  @mobile
  Scenario: On a Mac, cmd with a key other than v sends the key with Meta
    Given the thread's environment runs on macOS
    And the user has pressed "cmd" on the accessory row
    When the user types "b"
    Then the terminal receives "b" with Meta
    And "cmd" is no longer waiting for a key

  @mobile
  Scenario: Pressing a modifier key again lets it go
    Given the user has pressed "ctrl" on the accessory row
    When the user presses "ctrl" again
    Then "ctrl" is no longer waiting for a key
    And typing "c" sends a plain "c"

  @mobile
  Scenario: A modifier key that is waiting is let go when the terminal is cleared
    Given the user has pressed "ctrl" on the accessory row
    When the user clears the terminal
    Then "ctrl" is no longer waiting for a key

  @mobile
  Scenario Outline: The paste chord pastes the phone's clipboard
    Given the thread's environment runs on <system>
    And the user has pressed "<modifier>" on the accessory row
    When the user types "v"
    Then the phone's clipboard is pasted into the terminal
    And "<modifier>" is no longer waiting for a key

    Examples:
      | system  | modifier |
      | macOS   | cmd      |
      | Linux   | ctrl     |
      | Windows | ctrl     |

  @mobile
  Scenario: Pasting turns line breaks into Enter
    Given the phone's clipboard holds two lines of text
    When the user presses "paste" on the accessory row
    Then the terminal receives the two lines separated by Enter
    And the paste is not wrapped in any markers

  @mobile
  Scenario: Pasting keeps tabs and removes the control characters that could run commands
    Given the phone's clipboard holds text with tabs and with a hidden control character
    When the user presses "paste" on the accessory row
    Then the terminal receives the tabs as they were
    And each hidden control character reaches the terminal as a space

  @mobile
  Scenario: A very long paste is sent in pieces
    Given the phone's clipboard holds more than 65,000 characters
    When the user presses "paste" on the accessory row
    Then the terminal receives all of it in several writes
    And no emoji or other character is cut in two

  @mobile
  Scenario: Two quick pastes arrive one after the other
    Given the phone's clipboard holds a long text
    When the user presses "paste" twice in a row
    Then the terminal receives the first paste in full before the second begins

  # The phone's clipboard is read at once (QClipboard answers synchronously), so
  # no paste can be waiting when a shell restarts.
  @dropped @mobile
  Scenario: A paste is dropped when the terminal restarts before it is read
    Given the user pressed "paste" and the clipboard is still being read
    When the terminal's shell restarts
    Then nothing is typed into the new shell

  @mobile
  Scenario: A clipboard that cannot be read types nothing
    Given the phone cannot read its clipboard
    When the user presses "paste" on the accessory row
    Then nothing is typed into the terminal
    And the terminal stays usable

  @mobile
  Scenario: Keys are not sent to a shell that is not running
    Given the terminal's shell has ended
    When the user presses a key on the accessory row
    Then nothing is sent to the terminal

  @mobile
  Scenario: The accessory row goes with the keyboard and the keyboard can be brought back
    Given the keyboard and the accessory row are showing
    When the user hides the keyboard
    Then the accessory row is hidden too
    And the terminal offers a way to show the keyboard again
    When the user shows the keyboard
    Then the keyboard and the accessory row are back

  @mobile
  Scenario Outline: The user changes the terminal text size within limits
    Given the terminal text size is <start> points
    When the user <change> the text size
    Then the terminal text size is <end> points

    Examples:
      | start | change    | end  |
      | 10.5  | increases | 11   |
      | 10.5  | decreases | 10   |
      | 14    | increases | 14   |
      | 6     | decreases | 6    |

  @mobile
  Scenario: The user runs a project script from the terminal
    Given "shop" has the script "test"
    When the user runs "test" from the terminal
    Then "test" runs in a terminal session

  @mobile
  Scenario: The terminal menu of a thread lists its scripts and its terminals
    Given "shop" has the scripts "test" and "lint"
    And the thread has a terminal that is running and one that has ended
    When the user opens the terminal menu of the thread
    Then "test" and "lint" are listed with the commands they run
    And the running terminal is listed with its state and the folder it is in
    And the user is offered to open a new terminal

  @mobile
  Scenario: A project without scripts says so in the terminal menu
    Given "shop" has no saved scripts
    When the user opens the terminal menu of the thread
    Then the menu says the project has no saved scripts yet
    And no script can be chosen
    And the user is still offered to open a new terminal

  @mobile @backlog-mobile
  Scenario: Terminals that have ended are not listed in the terminal menu
    Given the thread has "term-1" running and "term-2" ended
    And the user is in "term-1"
    When the user opens the terminal menu
    Then only "term-1" is listed

  @mobile
  Scenario: The terminal being viewed is always listed
    Given the user is in "term-2" and its shell has ended
    When the user opens the terminal menu
    Then "term-2" is listed with its state

  @mobile
  Scenario: Terminals are listed in number order
    Given the thread has "term-2", "term-10" and "term-3" running
    When the user opens the terminal menu
    Then they are listed as "term-2", "term-3" and "term-10"

  @mobile
  Scenario: The terminal menu says which folder a new terminal starts in
    Given the thread works in the folder "shop"
    When the user opens the terminal menu
    Then the offer to open a new terminal says it starts in "shop"

  @mobile
  Scenario: A script that runs when a worktree is created is marked as setup
    Given "shop" has the script "bootstrap" that runs when a worktree is created
    When the user opens the terminal menu of the thread
    Then the script is listed as "bootstrap (setup)"

  @mobile
  Scenario: A script runs in the first terminal when no shell is running
    Given the thread has no shell running
    When the user runs "test" from the terminal menu
    Then "test" runs in "term-1"

  @mobile
  Scenario: A script run while the only terminal is closing gets a terminal of its own
    Given the thread has "term-1" running
    And the user is in "term-1"
    And the MC is slow to close a terminal
    When the user closes the terminal from the terminal menu
    And the user runs "test" from the terminal menu
    And the MC closes "term-1"
    Then "test" runs in "term-2"
    And "term-2" is still open

  @mobile
  Scenario: A script runs in a new terminal when a shell is already running
    Given the thread has "term-1" running
    When the user runs "test" from the terminal menu
    Then "test" runs in "term-2"
    And "term-1" is left as it was

  @mobile
  Scenario: A script's command is typed once
    Given "test" is starting in a new terminal
    When the terminal attaches and its output arrives
    Then the command is typed into the shell once
    And it is not typed again when the terminal is shown again

  @mobile
  Scenario: The terminal is not offered for a thread with no workspace
    Given the thread has no workspace folder
    Then the thread offers no terminal

  @mobile
  Scenario: The user sends visible terminal output to the agent
    Given the terminal shows a failing test
    When the user adds the visible lines as context
    And the user attaches the selected output
    Then the draft carries those lines

  # Upstream #20284: the terminal output sheet scrolls to its end and keeps its button on screen.
  @backlog @mobile
  Scenario: Long terminal output can be read to its end and attached
    Given the terminal holds more output than fits on the phone
    When the user adds the visible lines as context
    Then the output can be scrolled to its last line
    And the user can attach the selected output from wherever the output is scrolled

  @mobile
  Scenario: Too much terminal context is refused
    Given the draft already carries the most context items it can
    When the user adds the visible lines as context
    Then the user is told there are too many context items

  @mobile
  Scenario: A terminal with nothing on screen has nothing to add
    Given the terminal shows nothing
    When the user adds the visible lines as context
    Then the user is told there is no visible output to attach
    And no list of lines is shown

  @mobile
  Scenario: The user picks which of the visible lines to add
    Given the terminal shows six lines
    When the user adds the visible lines as context
    And the user taps the second line and then the fourth
    And the user attaches the selected output
    Then the draft carries lines 2 to 4
    And the excerpt names the terminal and those lines

  @mobile
  Scenario: All visible lines are selected until the user narrows them
    Given the terminal shows six lines
    When the user adds the visible lines as context
    Then all six lines are selected

  @mobile
  Scenario: Too many selected lines cannot be attached
    Given the terminal shows more lines than a context item can carry
    When the user adds the visible lines as context
    Then the user is told to select fewer lines
    And the selection cannot be attached

  @mobile
  Scenario: Cancelling the list of lines adds nothing
    Given the user is choosing which visible lines to add
    When the user cancels
    Then the draft carries no terminal lines
    And the terminal is still shown

  @mobile
  Scenario: The user selects terminal text with a long press and copies it
    Given the terminal shows output with "3 tests failed"
    When the user long presses a word in the output
    And the user copies the selection
    Then the selected text is on the clipboard

  @mobile
  Scenario: Dragging a selection handle extends the selection by whole words
    Given the user has selected a word in the terminal
    When the user drags a selection handle across the output
    Then the selection covers whole words from its start to the handle

  @mobile
  Scenario: Select All in the selection menu selects the whole terminal screen
    Given the user has selected a word in the terminal
    When the user chooses "Select All"
    Then the whole terminal screen is selected

  @mobile
  Scenario: Closing the selection menu clears the selection
    Given the user has selected text in the terminal
    When the user closes the selection menu
    Then nothing is selected in the terminal

  @mobile
  Scenario: New terminal output clears the selection
    Given the user has selected text in the terminal
    When the terminal receives new output
    Then nothing is selected in the terminal

  @backlog @mobile
  Scenario: The terminal of a thread that is gone says so
    Given "Fix checkout" was deleted on another device
    When the user opens its terminal
    Then the user is told the thread is unavailable

  @backlog @mobile @priority-low
  Scenario: A phone that cannot draw the terminal still shows its output as text
    Given the phone cannot draw the terminal itself
    When the user opens the terminal
    Then the user is told the terminal is shown as plain text
    And the shell's output is shown and can be selected
    And the user can still type into it

  # Upstream #25828: output such as a sign-in address could not be selected or copied.
  @backlog @mobile
  Scenario: A long press on the terminal offers Paste and Select Text
    Given the terminal shows a sign-in address wrapped over two lines
    When the user long-presses the terminal
    Then the user is offered "Paste" and "Select Text"
    When the user chooses "Select Text"
    Then the visible output opens as text the user can select and copy
    And the wrapped address is one link

  # Upstream #25828: the toolbar's Paste scrolled off screen.
  @backlog @mobile @priority-low
  Scenario: The paste button stays on screen beside the keyboard toggle
    When the user scrolls the accessory row to its end
    Then the paste button is still shown beside the button that hides the keyboard

  # Upstream #25828: many title changes or bells in a session froze the app.
  @backlog @mobile @priority-high
  Scenario: A shell that rings the bell many times does not freeze the app
    Given the shell has changed its title or rung the bell more than 64 times
    When the shell prints more output and the user closes the terminal
    Then the output is shown and the terminal closes without the app freezing

  # Upstream #36584: launch terminal commands after the measured resize.
  @backlog @mobile
  Scenario: A launch command waits for the current terminal size
    When the phone opens a terminal with a command that depends on its width
    Then the command waits for the latest resize on that attachment to succeed
    And an earlier or failed resize cannot start it

  # Upstream #36023: changing terminal font size on Android did not send updated cell pixel
  # dimensions when rows and columns stayed the same, leaving graphics-aware programs out of sync.
  @backlog @mobile @priority-low
  Scenario: Changing terminal text size on Android updates pixel dimensions even when grid size stays fixed
    Given an open terminal on Android
    When the user changes the terminal text size and the row and column counts stay unchanged
    Then the terminal reports the updated cell pixel dimensions to the running program

  # Upstream #36115: changing iOS terminal font size, appearance, or theme tore down and replayed
  # retained output, causing flicker and duplicate prompt lines.
  @backlog @mobile @priority-low
  Scenario: Changing iOS terminal font size, appearance, or theme updates in place without replaying output
    Given an open terminal on iOS with prior scrollback output
    When the user changes the terminal font size, light or dark appearance, or color theme
    Then the terminal updates its styling in place without replaying retained output
