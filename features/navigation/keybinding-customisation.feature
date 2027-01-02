# Sources:
#   https://github.com/pingdotgg/t3code/pull/34588
#   https://github.com/pingdotgg/t3code/pull/37198
#   https://github.com/pingdotgg/t3code/pull/34081
#   https://github.com/pingdotgg/t3code/pull/29612
#   https://github.com/pingdotgg/t3code/pull/15825
#   https://github.com/pingdotgg/t3code/pull/21062
#   docs/user/keybindings.md (keybindings.json, rule shape, when keys, precedence)
#   packages/contracts/src/keybindings.ts (limits, forward-compatible decoding, KeybindingsConfigParseError)
#   packages/shared/src/keybindings.ts (when-expression evaluation)
#   apps/server/src/keybindings.ts (malformed or unwritable file, hand edits, concurrent changes)
#   apps/server-ex/lib/hal_c2/keybindings.ex (server.upsertKeybinding, server.removeKeybinding)
#   apps/desktop-qt/src/native/KeybindingController.cpp (the desktop merges config.keybindings over its defaults, as the MC changes them)
#   apps/desktop-qt/tests/native/features/KeybindingSteps.cpp (runs the @desktop scenarios against a fake MC)
#   apps/web/src/routes/__root.tsx (the "Keybindings updated" toast, KEYBINDINGS_SUCCESS_TOAST_COOLDOWN_MS)
#   apps/web/src/routes/__root.tsx (the "Invalid keybindings configuration" warning and its "Open keybindings.json")
#   https://github.com/pingdotgg/t3code/pull/29678
#   https://github.com/pingdotgg/t3code/pull/34799
#   https://github.com/pingdotgg/t3code/pull/23775

Feature: Customising keybindings
  Custom rules live in keybindings.json in the HAL-C2 home. Each rule names a key, a command and
  an optional condition. The MC stores the rules; clients merge them over the defaults.

  Rule: The MC stores custom rules

    @mc
    Scenario: Adding a rule saves it
      Given the MC has no custom keybindings
      When a client adds the rule "mod+shift+t" for "terminal.new"
      Then the MC's keybindings include that rule
      And keybindings.json contains that rule

    @mc
    Scenario: Adding an identical rule replaces it instead of duplicating it
      Given the MC has the rule "mod+shift+t" for "terminal.new"
      When a client adds the rule "mod+shift+t" for "terminal.new" again
      Then the MC has exactly one such rule

    @mc
    Scenario: Rebinding replaces the rule it names
      Given the MC has the rule "mod+shift+t" for "terminal.new"
      When a client adds the rule "mod+alt+t" for "terminal.new" replacing the old rule
      Then the MC's keybindings include "mod+alt+t" for "terminal.new"
      And they no longer include "mod+shift+t" for "terminal.new"

    @mc
    Scenario: Removing a rule deletes it
      Given the MC has the rule "mod+shift+t" for "terminal.new"
      When a client removes that rule
      Then the MC's keybindings no longer include it

    @mc
    Scenario: Only the newest 256 rules are kept
      Given the MC has 256 custom rules
      When a client adds one more rule
      Then the MC keeps 256 rules
      And the oldest rule is gone

    @mc
    Scenario: Other clients learn about a change
      Given two clients are connected to the MC
      When one client adds a keybinding rule
      Then the other client receives the updated keybindings

    @mc
    Scenario: A write never leaves a half-written file
      When a client adds a keybinding rule
      Then keybindings.json is replaced in one step

    # Upstream #21062: on Windows a save retries for about two seconds while another program
    # holds the file, and gives up if someone else saved the file in the meantime.
    @mc @priority-low
    Scenario: On Windows a save waits out a program holding the file
      Given the MC runs on Windows
      And a virus scanner holds keybindings.json open for half a second
      When a client adds a keybinding rule
      Then the rule is saved once the scanner lets go
      But a save that finds keybindings.json changed by someone else meanwhile fails and keeps their change

    @mc
    Scenario: Entries that are not rules are skipped
      Given keybindings.json contains a rule and a bare string
      When the MC reads the keybindings
      Then only the rule is returned

    @mc
    Scenario: Editing keybindings.json by hand reaches connected clients
      Given a client is connected to the MC
      When the user saves a new rule into keybindings.json with a text editor
      Then the client receives the updated keybindings without the MC restarting

    @mc
    Scenario: A rule that cannot be read is reported by its position
      Given keybindings.json holds a valid rule and then an entry with no command
      When a client reads the MC's keybindings
      Then the valid rule is returned
      And the client is told the second entry is invalid

    @mc
    Scenario Outline: A keybindings file that is not a list is never overwritten by a change
      Given keybindings.json holds a document that is not a list of rules
      When a client <change>
      Then the MC refuses the change saying the file is malformed
      And keybindings.json is left exactly as it was

      Examples:
        | change                       |
        | adds a keybinding rule       |
        | removes a keybinding rule    |

    @mc
    Scenario: A keybinding change that cannot be written is reported and leaves the file alone
      Given keybindings.json cannot be written
      When a client adds a keybinding rule
      Then the client is told the keybindings could not be saved
      And keybindings.json still holds the earlier rules

    @mc
    Scenario: Rules added at the same moment are all kept
      Given two clients are connected to the MC
      When both add a different keybinding rule at the same moment
      Then keybindings.json holds both rules

    # Upstream #23775: touching or revalidating an unchanged keybindings.json (for example an
    # atime update) emitted a redundant keybindings change event.
    @mc
    Scenario: Revalidating an unchanged keybindings file emits no redundant update
      Given keybindings.json has already been loaded by connected clients
      When the MC revalidates keybindings.json and its resolved rules have not changed
      Then no redundant keybindings change event is broadcast to clients

    @mc
    Scenario: A client connecting halfway through a save is given the rules the others have
      Given keybindings.json has already been loaded by connected clients
      When the MC finds keybindings.json half written by an editor
      And a client reads the MC's keybindings
      Then it is given the rules the connected clients have, and told of nothing wrong
      When the editor finishes the save with one more rule
      Then every client is sent both rules, and nothing before them

    @mc
    Scenario: A keybindings file left unusable means no custom rules for any client until it is repaired
      Given keybindings.json has already been loaded by connected clients
      When the user leaves keybindings.json as something that is not a list of rules
      Then the connected clients are sent no custom rules
      And a client that connects now is given none either, and told the file is malformed
      When the user puts keybindings.json back as it was
      Then every client is sent the earlier rules again

  Rule: Clients merge custom rules with the defaults

    @desktop
    Scenario: Defaults are kept alongside custom rules
      Given keybindings.json only rebinds "chat.new"
      When the client starts
      Then every other command keeps its default shortcut

    @desktop
    Scenario: The last matching rule wins
      Given two rules bind mod+g, first to "composer.branch" and then to "diff.toggle"
      When the user presses mod+g
      Then "diff.toggle" runs

    @desktop
    Scenario: An invalid rule is ignored and the rest still apply
      Given keybindings.json has one valid rule and one with an unknown command
      When the client loads keybindings
      Then the valid rule applies
      And the unknown one is ignored

    @desktop
    Scenario: An unreadable file falls back to the defaults
      Given keybindings.json is not valid JSON
      When the client loads keybindings
      Then the default shortcuts apply
      And the user is told "Unable to parse keybindings config" with the file path

    @desktop
    Scenario: A project script can be bound
      Given the project has a script "test"
      And keybindings.json binds mod+alt+r to "script.test.run"
      When the user presses mod+alt+r
      Then the "test" script runs

    @desktop
    Scenario: A rule the MC pushes applies at once
      Given no custom keybindings
      When the MC adds the rule mod+alt+g for "diff.toggle"
      And the user presses mod+alt+g
      Then "diff.toggle" runs

    # Upstream #15825: with Local environment off, custom shortcuts were ignored.
    @backlog @desktop @priority-low
    Scenario: Custom shortcuts apply with the local environment off
      Given the local environment is off and "Build box" is connected with a custom rule
      When the user presses the rule's shortcut
      Then the rule's command runs
      And the shortcuts follow the environment the keybindings settings edit

    @desktop
    Scenario: A reload of the keybindings is confirmed
      Given no custom keybindings
      When the MC adds the rule mod+alt+g for "diff.toggle"
      Then the user sees a "success" toast "Keybindings updated" saying "Keybindings configuration reloaded successfully."

    @desktop
    Scenario: Reloads close together are confirmed once
      Given no custom keybindings
      When the MC adds the rule mod+alt+g for "diff.toggle"
      And the MC adds the rule mod+alt+h for "diff.toggle"
      Then the user sees the toast "Keybindings updated" once

    @backlog @desktop
    Scenario: A keybindings file the MC cannot use is announced with the reason
      Given the user saved keybindings.json with a rule the MC cannot read
      When the MC reloads the keybindings
      Then the user sees a "warning" toast "Invalid keybindings configuration" with the MC's reason
      And no "Keybindings updated" toast is shown for that reload

    @backlog @desktop
    Scenario: The invalid keybindings warning opens the file in the user's editor
      Given the user sees the warning "Invalid keybindings configuration"
      When the user chooses "Open keybindings.json" on it
      Then keybindings.json opens in the user's preferred editor

    @backlog @desktop
    Scenario: A keybindings file that cannot be opened from the warning says so
      Given the user sees the warning "Invalid keybindings configuration"
      And the environment cannot open files in an editor
      When the user chooses "Open keybindings.json" on it
      Then the user sees an "error" toast "Unable to open keybindings file" with the reason

    @desktop
    Scenario: Starting with custom keybindings is not announced
      Given keybindings.json binds mod+alt+g to "diff.toggle"
      When the client starts
      Then the user sees no toast

    @desktop
    Scenario: A rule the MC removes stops applying
      Given "diff.toggle" is bound to mod+alt+g
      When the MC removes every custom rule
      And the user presses mod+alt+g
      Then "diff.toggle" does not run

    @mc
    Scenario Outline: Rules beyond the limits are rejected
      When a client adds a rule whose <part> is <size>
      Then the rule is rejected

      Examples:
        | part            | size                                    |
        | key             | longer than 64 characters               |
        | condition       | longer than 256 characters              |
        | condition       | nested deeper than 64 levels            |
        | script id       | longer than 24 characters               |
        | script id       | starting with a dash                    |

    # Upstream #34799: a custom keybinding using Space was trimmed to empty over the wire,
    # causing clients to fall back to defaults.
    @mc @desktop @backlog-desktop
    Scenario: A custom keybinding using Space reaches clients without reverting to defaults
      Given the user binds a command to "Mod+Space" in keybindings.json
      When the MC sends the resolved keybindings to a client
      Then the client keeps the "Mod+Space" binding and does not revert to the default keybindings

  Rule: Conditions

    @desktop
    Scenario Outline: A condition limits where a rule applies
      Given "diff.toggle" is bound to mod+g when "<condition>"
      And <state>
      When the user presses mod+g
      Then "diff.toggle" <outcome>

      Examples:
        | condition                         | state                                         | outcome  |
        | terminalFocus                     | the composer has focus                        | does not run |
        | !terminalFocus                    | the composer has focus                        | runs     |
        | terminalOpen                      | the terminal is closed                        | does not run |
        | isDesktop                         | the user is in the desktop app                | runs     |
        | somethingUnknown                  | anything                                      | does not run |
        | terminalFocus                     | a terminal has focus                          | runs     |
        | previewOpen                       | the preview is closed                         | does not run |
        | composerFocus && turnRunning      | the composer has focus and no turn is running | does not run |
        | editableFocus                     | a text field has focus                        | runs     |
        | !(terminalOpen && previewOpen)    | both the terminal and preview are open        | does not run |
        | modelPickerOpen                   | the model picker is open                      | runs     |
        | composerFocus && composerDraft    | the composer has focus and a draft            | runs     |

      @backlog
      Examples: Not yet honoured by the native client
        | condition                         | state                                         | outcome  |
        | previewFocus                      | the preview has focus                         | runs     |
        | isWeb                             | the user is in a browser                      | runs     |
        | terminalFocus \|\| previewFocus   | the preview has focus                         | runs     |

    # Upstream #29678: the thread navigation shortcuts read previewFocus and previewOpen as always false.
    @backlog @desktop @priority-low
    Scenario Outline: A thread navigation shortcut honours the preview conditions
      Given "<command>" is bound to mod+shift+] when "<condition>"
      And <state>
      When the user presses mod+shift+]
      Then "<command>" <outcome>

      Examples:
        | command       | condition     | state                 | outcome      |
        | thread.next   | !previewFocus | the preview has focus | does not run |
        | thread.next   | previewOpen   | the preview is open   | runs         |
        | thread.jump.1 | !previewOpen  | the preview is open   | does not run |

    # Upstream #34081: thread shortcut contexts omitted rightPanelOpen, so custom keybindings
    # conditioned on rightPanelOpen or !rightPanelOpen always saw the panel as closed.
    @backlog @desktop @priority-low
    Scenario: Custom thread shortcuts honour the rightPanelOpen condition
      Given a custom shortcut binds a key to toggle the right panel when "!rightPanelOpen" and to open a new right-panel tab when "rightPanelOpen && !terminalFocus"
      When the user presses that key with the right panel closed and then again once the right panel is open
      Then the first press opens the right panel and the second press opens a new tab in it

    # Upstream #37198: Enter did not send while the right panel was open when Enter was also bound for when it is closed.
    @backlog @desktop
    Scenario: Enter sends while a shortcut bound to Enter does not apply
      Given Enter sends messages
      And "commandPalette.toggle" is bound to enter when "!rightPanelOpen"
      And the right panel is open and the composer holds "Review the change"
      When the user presses Enter in the composer
      Then "Review the change" is sent
      And the command palette stays closed

    # Upstream #29612: the sidebar.toggle shortcut handler omitted terminalFocus, previewFocus,
    # terminalOpen and previewOpen, so a custom binding like when "!terminalFocus" still intercepted
    # Ctrl+B inside a terminal.
    @backlog @desktop @priority-low
    Scenario Outline: The sidebar shortcut honours terminal and preview focus conditions
      Given "sidebar.toggle" is bound to ctrl+b when "<condition>"
      And <state>
      When the user presses ctrl+b
      Then "sidebar.toggle" <outcome>

      Examples:
        | condition       | state                     | outcome      |
        | !terminalFocus  | a terminal has focus      | does not run |
        | !terminalFocus  | the composer has focus    | runs         |
        | previewFocus    | the preview has focus     | runs         |
        | previewOpen     | the preview is closed     | does not run |

    # Upstream #34588: the default key for the sidebar kept tmux's own Ctrl+B from a focused terminal.
    @backlog @desktop
    Scenario Outline: The default sidebar key leaves Ctrl+B to a focused terminal
      Given the user has not changed the key for the sidebar and a terminal has focus
      When the user presses <key> on <platform>
      Then <outcome>

      Examples:
        | key    | platform | outcome                                         |
        | ctrl+b | Linux    | the shell receives Ctrl+B and the sidebar stays |
        | ctrl+b | Windows  | the shell receives Ctrl+B and the sidebar stays |
        | cmd+b  | macOS    | the sidebar is toggled                          |
