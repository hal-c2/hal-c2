# Sources:
#   https://github.com/pingdotgg/t3code/pull/39138
#   https://github.com/pingdotgg/t3code/pull/38225
#   https://github.com/pingdotgg/t3code/pull/27157
#   https://github.com/pingdotgg/t3code/pull/20841
#   https://github.com/pingdotgg/t3code/pull/18565
#   https://github.com/pingdotgg/t3code/pull/17962
#   https://github.com/pingdotgg/t3code/pull/18187
#   apps/web/src/components/ConfirmDialogHost.tsx (the question and detail, Cancel and Confirm, closing)
#   apps/web/src/confirmDialog.ts (one at a time, declined when the host goes away)
#   apps/web/src/components/ui/alert-dialog.tsx (a confirmation is not dismissed by a click outside it)
#   apps/web/src/components/ui/dialog.tsx, sheet.tsx (close button, Escape, click outside)
#   apps/web/src/components/ui/menu.tsx, select.tsx, combobox.tsx, popover.tsx (@base-ui/react: Escape,
#     outside press, arrow keys that wrap, type-ahead, focus back on the trigger)
#   Shared domain: navigation/windows.feature owns the context menus the shell draws itself;
#   navigation/command-palette.feature owns the palette's own keys.
#   https://github.com/pingdotgg/t3code/pull/32643
#   https://github.com/pingdotgg/t3code/pull/36250
#   https://github.com/pingdotgg/t3code/pull/24889

Feature: Menus, pickers and confirmations
  A menu, picker or popover closes when the user asks it to and gives focus back to what
  opened it. A confirmation is stricter: it is only answered with its own buttons or Escape,
  so a stray click never confirms or cancels a destructive action.

  Rule: Confirmations

    # The message is split at its first question: the question is the title and the rest of
    # the message is the detail. A message with no question is titled "Confirm action".
    @backlog @desktop
    Scenario: A confirmation shows its question as the title and the rest as the detail
      When the app asks "Delete this thread?" with the detail "Its history cannot be restored."
      Then the confirmation is titled "Delete this thread?"
      And it explains "Its history cannot be restored."
      And it offers Cancel and Confirm

    @backlog @desktop
    Scenario: A confirmation without a question is titled "Confirm action"
      When the app asks "Overwrite the saved layout"
      Then the confirmation is titled "Confirm action"
      And it explains "Overwrite the saved layout"

    @backlog @desktop
    Scenario: A confirmation with a very long detail keeps its buttons on screen
      When the app asks the user to confirm a tool call whose arguments run to thousands of lines
      Then the confirmation fits on screen with its title and buttons visible
      And the whole detail can be scrolled and selected within it

    @backlog @desktop
    Scenario Outline: A confirmation is declined with Cancel or Escape
      Given the app asked the user to confirm a destructive action
      When the user <declines>
      Then the action is not done
      And the confirmation closes

      Examples:
        | declines                  |
        | chooses Cancel            |
        | presses Escape            |

    @backlog @desktop
    Scenario: A click outside a confirmation does not answer it
      Given the app asked the user to confirm a destructive action
      When the user clicks outside the confirmation
      Then the confirmation stays open
      And the action is neither confirmed nor declined

    # Upstream #27157: app shortcuts opened the palette and pickers over an open confirmation and took focus from it.
    @backlog @desktop @priority-high
    Scenario Outline: App shortcuts wait while a confirmation is open
      Given the app asked the user to confirm a destructive action
      When the user presses the shortcut that <opens>
      Then nothing else opens
      And the confirmation keeps the keyboard until it is answered

      Examples:
        | opens                 |
        | the command palette   |
        | the file picker       |
        | the new-thread picker |

    @backlog @desktop
    Scenario: A destructive confirmation marks its Confirm as destructive
      When the app asks the user to confirm a destructive action
      Then Confirm is shown in the destructive style
      When the app asks the user to confirm an ordinary action
      Then Confirm is shown in the ordinary style

    @backlog @desktop
    Scenario: Confirmations asked together are answered one at a time in order
      Given the app asked "Archive Fix login?" and then "Delete Add tests?"
      Then only "Archive Fix login?" is shown
      When the user chooses Confirm
      Then "Archive Fix login?" is confirmed
      And "Delete Add tests?" is shown next, not yet answered

    @backlog @desktop
    Scenario: A confirmation still waiting when the window closes is declined
      Given the app asked the user to confirm a destructive action
      When the window closes before the user answers
      Then the action is declined and never done

    # Upstream #39138: on Android an alert shown over a confirmation left its action stuck until the screen was reopened.
    @backlog @mobile @priority-low
    Scenario: A confirmation an alert replaced counts as declined and can be asked again
      Given the phone asks the user to confirm removing the project "shop"
      When an alert about a sign-in takes the confirmation's place
      Then "shop" is not removed
      When the user dismisses the alert and chooses to remove "shop" again
      Then the confirmation is shown again

    # Upstream #18187: update and install confirmations focused Cancel under an emphasized
    # primary action, so Enter cancelled.
    @backlog @desktop @priority-low
    Scenario: Enter in an update confirmation runs the update
      When the user asks to update and the confirmation opens
      Then its primary action has focus
      And pressing Enter runs the update
      But a confirmation that deletes something still opens with Cancel focused

  @priority-low
  Rule: Menus and pickers

    @backlog @desktop
    Scenario Outline: A menu closes without choosing anything
      Given a menu is open
      When the user <closes it>
      Then the menu closes
      And no entry is chosen
      And focus returns to what opened the menu

      Examples:
        | closes it                 |
        | presses Escape            |
        | clicks outside the menu   |

    # Upstream #20841: tapping away from the model picker on a phone no longer presses what is under it
    # Upstream #18565: on iOS the tap that closed a menu also opened the pull request under it.
    @backlog @mobile
    Scenario: A tap that closes a menu does not press what is under it
      Given the pull request filter menu is open over the row of pull request 42
      When the user taps the row of pull request 42 outside the menu
      Then the menu closes
      And pull request 42 is not opened

    @backlog @desktop
    Scenario: The arrow keys move through a menu and wrap at its ends
      Given a menu with the entries "Rename", "Pin" and "Delete" is open
      When the user presses the down arrow past "Delete"
      Then "Rename" is highlighted
      When the user presses the up arrow
      Then "Delete" is highlighted

    @backlog @desktop
    Scenario: Typing the start of an entry's name highlights it
      Given a menu with the entries "Rename", "Pin" and "Delete" is open
      When the user types "pi"
      Then "Pin" is highlighted
      And pressing Enter chooses "Pin"

    @backlog @desktop
    Scenario Outline: A dialog that is not a confirmation closes without a choice
      Given a dialog is open
      When the user <closes it>
      Then the dialog closes

      Examples:
        | closes it                        |
        | presses Escape                   |
        | chooses its close button         |
        | clicks outside the dialog        |

    # Upstream #32643: a list long enough to reach the top of the window put its first item over
    # the title bar, where clicks dragged the window instead.
    @backlog @desktop @priority-low
    Scenario: A menu item over the title bar takes its click
      Given the window is short and the "Transcribe with" list opens up to the window's top edge
      When the user clicks "Off", which lies over the title bar
      Then "Off" is chosen and the list closes

    # Upstream #38225: the part of the dictation controls over the title bar moved the window instead.
    @backlog @desktop @priority-low
    Scenario: Dictation controls over the title bar take their clicks
      Given dictation failed in another thread and its controls float partly over the window's title bar
      When the user clicks the top edge of "Record again"
      Then recording starts again
      And the window does not move

    # Upstream #36250: clicking on the desktop window header drag strip outside an open popover
    # or menu did not dismiss the overlay.
    @backlog @desktop
    Scenario: Clicking over the desktop window header closes an open overlay
      Given a menu, popover or picker overlay is open in the desktop app
      When the user clicks outside the overlay on the window's top header strip
      Then the overlay closes

    # Upstream #24889: opening a message link's context menu from the keyboard (Menu key or
    # Shift+F10) left no menu item selected for screen readers and keyboard navigation.
    @backlog @desktop
    Scenario: Keyboard-opened context menus on message links select their first item
      Given focus is on a link inside a thread message
      When the user opens its context menu from the keyboard
      Then the first menu item is selected immediately for keyboard navigation and screen readers
