# Sources:
#   apps/tui/src/host/statusLog.ts, statusLog.test.ts (the pinned error, dismissal, the history)
#   apps/tui/src/host/statusState.ts (the row: an error beside the message that followed it)
#   apps/tui/qml/HalC2/Tui/StatusLine.qml (click to dismiss, a replacing plugin yields)
#   hal-c2/hal-c2#86 (an error replaced by the next status message was never read)
#   Shared domain: navigation/toasts.feature owns how the desktop reports the same failures;
#   plugins/ui-plugins.feature owns the "statusbar" slot's modes.

Feature: Errors stay on the terminal client's status line
  The status line holds one message, and the desktop's toasts have no counterpart in a
  terminal. An error would be gone before it was read, so it stays until the user dismisses it
  (clicking it, or the palette's "Dismiss the status error") or a newer error takes its place.
  Messages that follow it show beside it. "Show status history" lists the recent errors. A hint
  about what the user just typed or asked for ("Commit needs a message.", "Open a thread to edit
  its files.") is a warning, not an error: the client declined it before trying anything, and it
  does not stay once the next message arrives. An error is something that was attempted and
  failed, or a state the user cannot fix by typing something else.

  Background:
    Given the terminal client is open on a thread whose workspace is a git repository

  @tui
  Scenario: An error stays on the status line when a later message arrives
    Given the terminal is 160 columns wide
    And pulling will fail with "offline"
    When the user pulls the branch
    Then the status line shows "Pull failed: Error: offline"
    When pulling will succeed
    And the user pulls the branch
    Then the status line shows "Pull failed: Error: offline" before "Pulled."

  @tui
  Scenario: A hint about the user's input does not stay on the line
    Given the terminal is 160 columns wide
    And the user submits an empty commit message
    And the status line shows "Commit needs a message."
    And pulling will succeed
    When the user pulls the branch
    Then the status line shows "Pulled."
    And the status line no longer shows "Commit needs a message."

  @tui
  Scenario: A newer error takes the place of the one on the line
    Given the terminal is 160 columns wide
    And pulling will fail with "offline"
    And the user pulls the branch
    When pulling will fail with "timed out"
    And the user pulls the branch
    Then the status line shows "Pull failed: Error: timed out"
    And the status line no longer shows "Pull failed: Error: offline"

  @tui
  Scenario: The palette dismisses the error
    Given the terminal is 160 columns wide
    And pulling will fail with "offline"
    And the user pulls the branch
    When the user runs the palette command "Dismiss the status error"
    Then the status line no longer shows "Pull failed"
    And the palette does not offer "Dismiss the status error"

  @tui
  Scenario: The dismiss hint promises the palette key only where it opens the palette
    Given the terminal is 160 columns wide
    And pulling will fail with "offline"
    And the user pulls the branch
    Then the key hint row promises "click error or ^K to dismiss"
    When the source-control panel has focus
    Then the key hint row promises "click error to dismiss"

  @tui
  Scenario: Rebinding the palette in the client changes the key hints at once
    Given the terminal is 160 columns wide
    When the user rebinds the palette to "ctrl+j"
    Then the key hint row promises "^J commands"
    When pulling will fail with "offline"
    And the user pulls the branch
    Then the key hint row promises "click error or ^J to dismiss"

  @tui
  Scenario: Clicking the error dismisses it
    Given the terminal is 160 columns wide
    And pulling will fail with "offline"
    And the user pulls the branch
    When the user clicks "Pull failed: Error: offline" on the status line
    Then the status line no longer shows "Pull failed"

  @tui
  Scenario: Clicking a later message beside the error leaves the error on the line
    Given the terminal is 160 columns wide
    And pulling will fail with "offline"
    And the user pulls the branch
    And pulling will succeed
    And the user pulls the branch
    When the user clicks "Pulled." on the status line
    Then the status line shows "Pull failed: Error: offline" before "Pulled."

  @tui
  Scenario: Clicking the pinned error beside a later message dismisses only the error
    Given the terminal is 160 columns wide
    And pulling will fail with "offline"
    And the user pulls the branch
    And pulling will succeed
    And the user pulls the branch
    When the user clicks "Pull failed: Error: offline" on the status line
    Then the status line shows "Pulled."
    And the status line no longer shows "Pull failed"

  @tui
  Scenario: A message after a dismissed error shows on its own
    Given the terminal is 160 columns wide
    And pulling will fail with "offline"
    And the user pulls the branch
    And the user clicks "Pull failed: Error: offline" on the status line
    When pulling will succeed
    And the user pulls the branch
    Then the status line shows "Pulled."
    And the status line no longer shows "Pull failed"

  @tui
  Scenario: The status history is offered once there is an error to list
    Given the terminal is 160 columns wide
    Then the palette does not offer "Show status history"

  @tui
  Scenario: The status history lists the recent errors, newest first
    Given the terminal is 160 columns wide
    And pulling will fail with "offline"
    And the user pulls the branch
    And pulling will fail with "timed out"
    And the user pulls the branch
    When the user runs the palette command "Show status history"
    Then the picker "Status history" lists "Pull failed: Error: timed out" then "Pull failed: Error: offline"

  @tui
  Scenario: Opening the status history dismisses the pinned error
    Given the terminal is 160 columns wide
    And pulling will fail with "offline"
    And the user pulls the branch
    When the user runs the palette command "Show status history"
    And the user presses Escape
    Then the status line no longer shows "Pull failed"

  @tui
  Scenario: A plugin that replaces the status message gives way to an error
    Given the plugin "clock" replaces the "statusbar" content
    And pulling will fail with "offline"
    When the user pulls the branch
    Then the status line shows "Pull failed: Error: offline" before "[clock]"

  @tui
  Scenario: The plugin has the line again once the error is dismissed
    Given the plugin "clock" replaces the "statusbar" content
    And pulling will fail with "offline"
    And the user pulls the branch
    When the user clicks "Pull failed: Error: offline" on the status line
    Then the status line shows "[clock]"
    And the status line no longer shows "Pull failed"

  # The status line and the picker cut a long error to their width, so choosing an entry gives the whole text.
  @tui
  Scenario: Choosing an error in the status history copies it
    Given the terminal is 160 columns wide
    And pulling will fail with "offline"
    And the user pulls the branch
    And the user runs the palette command "Show status history"
    When the user chooses "Pull failed: Error: offline" in the picker
    Then "Pull failed: Error: offline" is on the clipboard
    And the status line shows "Error copied to clipboard."

  @tui
  Scenario: A terminal without a clipboard says so when an error is chosen from the history
    Given the terminal is 160 columns wide
    And the user's terminal does not support OSC 52
    And pulling will fail with "offline"
    And the user pulls the branch
    And the user runs the palette command "Show status history"
    When the user chooses "Pull failed: Error: offline" in the picker
    Then the status line shows "Clipboard unavailable here."

  # The list cuts each error to one row; the highlighted one is shown whole under it.
  @tui
  Scenario Outline: A long error is read in full from the status history
    Given the terminal is <columns> columns wide and 24 rows tall
    And the MC refused to rewind the thread with:
      """
      The files were not restored: your current files could not be saved first, so the rewind could not have been undone. Nothing was changed. Rewind the conversation without restoring files instead. To restore them too, fix this and try again: error: 'vendor/lib/' does not have a commit checked out
      fatal: adding files failed
      """
    When the user runs the palette command "Show status history"
    Then the picker shows the whole error, each of its lines starting a row

    Examples:
      | columns |
      | 80      |
      | 40      |

  @tui
  Scenario: An error longer than the screen scrolls in the status history
    Given the terminal is 40 columns wide and 24 rows tall
    And pulling will fail with 40 lines of output
    And the user pulls the branch
    When the user runs the palette command "Show status history"
    Then the picker shows line 1 of the output but not line 40
    When the user pages down to the end of the error
    Then the picker shows line 40 of the output but not line 1
    And every line of the output was on screen on the way
    When the user presses "PageUp"
    Then the picker no longer shows line 40 of the output
    When the user turns the wheel down over the picker
    Then the picker shows line 40 of the output but not line 1

  @tui
  Scenario: Escape sequences in an error do not reach the terminal
    Given the terminal is 80 columns wide and 24 rows tall
    And pulling will fail with coloured output
    And the user pulls the branch
    Then the screen reads "Pull failed" with no control characters
    When the user runs the palette command "Show status history"
    Then the screen reads "remote refused" with no control characters
