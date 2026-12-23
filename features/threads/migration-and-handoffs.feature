# Sources:
#   https://github.com/pingdotgg/t3code/pull/15072
#   docs/user/thread-migration.md
#   docs/user/portable-handoffs.md
#   docs/internals/context-handoffs.md
#   apps/web/src/components/LegacyThreadMigrationToast.tsx
#   apps/server-ex/lib/hal_c2/import/v2.ex
#   apps/server-ex/lib/hal_c2/import/previous_install.ex
#   apps/server-ex/lib/hal_c2/import/picker.ex
#   https://github.com/hal-c2/hal-c2/issues/392 (a way out for a thread whose import cannot be continued)
#   apps/server-ex/lib/hal_c2/orchestration/handoff.ex
# Moving a thread to another machine, where the handoff is the fallback: threads/moving-between-machines.feature.

Feature: Carrying threads and context across servers and agents
  Threads made on an older server come across once, with their conversation. When an
  agent has to pick up a conversation it did not see, it gets a trimmed account of it.

  @mc
  Scenario: Threads from the previous server carry over to the MC
    Given the previous server's event log holds the threads "Alpha" and "Beta"
    When the MC imports that log
    Then "Alpha" and "Beta" are listed with their messages, titles and projects
    And the previous server's log is left unchanged

  @mc
  Scenario: Importing keeps read state quiet
    Given the previous server recorded visits to "Alpha"
    When the MC imports that log
    Then "Alpha" keeps its read state without showing new activity

  @mc
  Scenario: The threads of an older install on the same machine are offered
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    When the user asks which threads that install holds
    Then "Beta" and "Alpha" are offered with their project, newest first
    And a thread that was settled there is offered after them, as settled
    And the thread "Alpha"'s subagent ran in is counted with it, not offered on its own

  @mc
  Scenario: A thread picked from an older install comes with everything it had
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    When the user imports "Alpha" from that install
    Then the user was shown how far the import was until it was done
    And "Alpha" is listed in a new project at the folder it worked in
    And "Alpha" has its messages, its subagent's thread, its attachment and its terminal scrollback
    And "Alpha" keeps its tie to the agent's session, with the turn it was running ended
    And "Beta" is not imported
    And the install is left unchanged

  @mc
  Scenario: Records whose times cannot be read come along, and are named
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And "Alpha" holds a message and its agent session in that install whose times cannot be read
    When the user imports "Alpha" from that install
    Then "Alpha" has its messages, its subagent's thread, its attachment and its terminal scrollback
    And "Alpha" keeps its tie to the agent's session, with the turn it was running ended
    And the user is told "Alpha" kept those two records without their times

  @mc
  Scenario: An unreadable record from before a thread was migrated is named once
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And "Alpha" holds a snooze and a pin from before it was migrated, the snooze unreadable
    When the user imports "Alpha" from that install
    Then "Alpha" is pinned as it was before
    And the user is told once that the snooze of "Alpha" was left out
    And nothing those records held is shown

  @mc
  Scenario: The user is told how many records an import left out
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And "Alpha" holds 30 records in that install that cannot be read, and its subagent's thread 5
    When the user imports "Alpha" from that install
    Then "Alpha" has its messages, its subagent's thread, its attachment and its terminal scrollback
    And the user is told "Alpha" lacks 35 records, the first 20 of them named
    And nothing those records held is shown

  @mc
  Scenario: Records left out before an import stopped are still told when it is continued
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And "Alpha" holds 3 records in that install that cannot be read, and its subagent's thread 2
    And the attachment of "Alpha" cannot be read
    And the user imported "Alpha" from that install
    And the user is told "Alpha" could not be imported
    And the attachment of "Alpha" can be read again
    When the user imports "Alpha" from that install
    Then the user is told "Alpha" lacks 5 records, 2 of them its subagent's
    And nothing those records held is shown

  @mc
  Scenario: A picked thread joins the project already at its folder
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And the project "shop" is at the folder that install worked in
    When the user imports "Alpha" from that install
    Then "Alpha" is listed in "shop"

  @mc
  Scenario: A thread that was already picked is not imported again
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And the user imported "Alpha" from that install
    When the user imports "Alpha" from that install
    Then the user is told "Alpha" is already here
    And that install offers "Alpha" as imported

  @mc
  Scenario: A thread whose files could not be brought can be imported again
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And the attachment of "Alpha" cannot be read
    And the user imported "Alpha" from that install
    And the user is told "Alpha" could not be imported
    And that install does not offer "Alpha" as imported
    And the attachment of "Alpha" can be read again
    When the user imports "Alpha" from that install
    Then "Alpha" is listed in a new project at the folder it worked in
    And "Alpha" has its messages, its subagent's thread, its attachment and its terminal scrollback
    And that install offers "Alpha" as imported

  # A newer MC's extra stage, say: finishing from the partial state and
  # clearing the mark would make truncated history permanent.
  @mc
  Scenario: A thread partway imported in a way this MC does not know is not continued
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And the attachment of "Alpha" cannot be read
    And the user imported "Alpha" from that install
    And the user is told "Alpha" could not be imported
    And the partway mark of "Alpha" is one this MC does not know
    When the user imports "Alpha" from that install
    Then the user is told "Alpha" was partly imported in a way this MC does not know
    And that install does not offer "Alpha" as imported
    And the partway mark of "Alpha" is left in place

  @mc
  Scenario: A thread whose import stopped partway through its history is imported whole
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And "Alpha" holds 2500 more messages in that install, the last of which cannot be read
    And the user imported "Alpha" from that install
    And the user is told "Alpha" could not be imported
    And that install does not offer "Alpha" as imported
    And the last message of "Alpha" in that install can be read again
    When the user imports "Alpha" from that install
    Then "Alpha" has all 2502 of its messages
    And that install offers "Alpha" as imported

  @mc
  Scenario: A thread changed here after its import stopped partway is not continued
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And "Alpha" holds 2500 more messages in that install, the last of which cannot be read
    And the user imported "Alpha" from that install
    And the last message of "Alpha" in that install can be read again
    And "Alpha" is renamed here
    When the user imports "Alpha" from that install
    Then the user is told "Alpha" changed here and cannot be continued
    And that install does not offer "Alpha" as imported

  @mc
  Scenario: A thread whose import stopped partway is imported whole after the MC restarts
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And "Alpha" holds 2500 more messages in that install, the last of which cannot be read
    And the user imported "Alpha" from that install
    And the user is told "Alpha" could not be imported
    When the MC restarts
    Then "Alpha" is not imported
    And that install does not offer "Alpha" as imported
    And the last message of "Alpha" in that install can be read again
    When the user imports "Alpha" from that install
    Then "Alpha" has all 2502 of its messages
    And that install offers "Alpha" as imported

  @mc
  Scenario: A thread whose files could not be brought stays out of sight across a restart
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And the attachment of "Alpha" cannot be read
    And the user imported "Alpha" from that install
    And the user is told "Alpha" could not be imported
    When the MC restarts
    Then "Alpha" is not imported
    And that install does not offer "Alpha" as imported
    And the attachment of "Alpha" can be read again
    When the user imports "Alpha" from that install
    Then "Alpha" has its messages, its subagent's thread, its attachment and its terminal scrollback
    And "Alpha" keeps its tie to the agent's session, with the turn it was running ended
    And that install offers "Alpha" as imported

  @mc
  Scenario: A thread whose install now holds less than was imported is not continued
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And "Alpha" holds 2500 more messages in that install, the last of which cannot be read
    And the user imported "Alpha" from that install
    And the more messages of "Alpha" are gone from that install
    When the user imports "Alpha" from that install
    Then the user is told "Alpha" cannot be continued, as its install now holds less
    And that install does not offer "Alpha" as imported

  @mc
  Scenario: A thread partly imported into a project deleted since is not continued
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And "Alpha" holds 2500 more messages in that install, the last of which cannot be read
    And the user imported "Alpha" from that install
    And the last message of "Alpha" in that install can be read again
    And the project "Alpha" was imported into is deleted here
    When the user imports "Alpha" from that install
    Then the user is told "Alpha" cannot be continued, as its project is gone
    And that install does not offer "Alpha" as imported

  @mc
  Scenario: A thread whose files were partway brought into a project deleted since is not continued
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And the attachment of "Alpha" cannot be read
    And the user imported "Alpha" from that install
    And the user is told "Alpha" could not be imported
    And the attachment of "Alpha" can be read again
    And the project "Alpha" was imported into is deleted here
    When the user imports "Alpha" from that install
    Then the user is told "Alpha" cannot be continued, as its project is gone
    And that install does not offer "Alpha" as imported

  @mc
  Scenario: A thread being imported is not imported a second time at once
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And an import of "Alpha" from that install is under way
    When the user imports "Alpha" from that install
    Then the user is told "Alpha" is being imported already
    And once the first import is done, "Alpha" has its messages, its subagent's thread, its attachment and its terminal scrollback

  @mc
  Scenario: A thread being imported is not imported again by its subagent thread's id
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And an import of "Alpha" from that install is under way
    When the user imports the thread "Alpha"'s subagent ran in from that install
    Then the user is told that thread is being imported already
    And once the first import is done, "Alpha" has its messages, its subagent's thread, its attachment and its terminal scrollback

  @backlog @mc
  Scenario: A thread that changed here after its import stopped can be imported afresh
    Given a T3 Code install on this machine holds the threads "Alpha" and "Beta"
    And "Alpha" holds 2500 more messages in that install, the last of which cannot be read
    And the user imported "Alpha" from that install
    And the last message of "Alpha" in that install can be read again
    And "Alpha" is renamed here
    And the user is told "Alpha" changed here and cannot be continued
    When the user removes the partly imported "Alpha" here
    And the user imports "Alpha" from that install
    Then "Alpha" has all 2502 of its messages
    And that install offers "Alpha" as imported

  @backlog @mc @priority-high
  Scenario: Threads from the first version are migrated once
    Given the first version's database holds the thread "Legacy work"
    When the environment starts for the first time on the new version
    Then "Legacy work" is listed
    And the first version's database is not changed
    And starting again does not migrate it a second time

  @mc
  Scenario Outline: What a migrated thread keeps
    Given the first version's thread "Legacy work" had <detail>
    When the thread is migrated
    Then "Legacy work" still has <detail>

    Examples:
      | detail                                      |
      | its title and project                       |
      | its agent and model                         |
      | its permission and interaction modes        |
      | its branch and worktree                     |
      | its archive, settle, snooze and pin state   |
      | its linked pull request                     |
      | its user and agent messages with timestamps |
      | its supported attachments                   |

  @mc
  Scenario Outline: What a migrated thread leaves behind
    Given the first version's thread "Legacy work" had <detail>
    When the thread is migrated
    Then "Legacy work" does not have <detail>

    Examples:
      | detail                |
      | a live agent session  |
      | checkpoints and diffs |
      | tool activity         |
      | pending approvals     |
      | plans                 |

  @mc
  Scenario: The first message after migration starts a fresh agent with the history
    Given "Legacy work" was migrated
    When the user sends its first message after the migration
    Then a new agent session starts
    And the agent receives a trimmed account of the earlier conversation

  @desktop @mobile @backlog-mobile
  Scenario: The user is told threads were migrated
    Given threads were migrated from the first version
    When the user opens the app
    Then the user is told the threads were brought over

  @desktop @mobile @backlog-mobile
  Scenario: The user is told about threads migrated while the app is open
    When threads are migrated from the first version while the app is open
    Then the user is told the threads were brought over

  @mc
  Scenario: A short conversation is handed over whole
    Given the thread "Alpha" has a short conversation on Codex
    When the user switches "Alpha" to Claude and sends a message
    Then Claude receives the whole conversation ahead of the message

  @mc
  Scenario: A long conversation keeps what matters most
    Given the thread "Alpha" has a conversation longer than the handoff budget
    When the user switches "Alpha" to Claude and sends a message
    Then Claude receives every request, the long ones cut in their middle, and the newest turn whole
    And the new message is never shortened

  @mc
  Scenario: History cut from a handoff can be looked up
    Given parts of the conversation were cut to fit the handoff
    When the agent needs the whole of a cut part
    Then the agent can read it through the thread-reading tool

  @backlog @mc
  Scenario: A handoff that cannot fit at all fails clearly
    Given even the references to earlier history do not fit the agent's context
    When the user sends a message after switching agents
    Then the user is told the conversation is too large to hand over

  @backlog @mc @priority-low
  Scenario Outline: The handoff budget follows its setting
    Given the handoff token cap is set to <cap>
    When a conversation is handed to another agent
    Then the handoff uses at most <used> tokens

    Examples:
      | cap    | used  |
      | unset  | 16000 |
      | 500    | 1024  |
      | 100000 | 64000 |

  @mc
  Scenario: Each command the agent ran is handed over with how it ended
    Given the thread "Alpha" has attachments and tool activity
    When the user switches "Alpha" to another agent
    Then the new agent receives each command with its exit code and output

  @mc
  Scenario: Reasoning and attachments are not handed over
    Given the thread "Alpha" has attachments and tool activity
    When the user switches "Alpha" to another agent
    Then the new agent receives only what was said and the commands that ran

  @mc
  Scenario: A transcript handoff stays well inside the agent's context
    Given the thread "Alpha" has more than 60,000 characters of history
    When the user switches "Alpha" to another agent and sends a message
    Then the agent receives at most 60,000 characters of history
    And every request it receives is whole or says where it is cut

  # Dropped: upstream's V2 desktop imported stashed prompts and drafts from the V1 Chromium
  # profile's local storage; HAL-C2 has no web client or Chromium profile to import from.
  @dropped @desktop
  Scenario: Drafts and layout come across from the previous app's browser profile
    Given the previous app kept drafts in a browser profile
    When the new app starts for the first time
    Then the drafts and layout are imported
