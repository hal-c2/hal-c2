# Sources:
#   https://github.com/pingdotgg/t3code/pull/39224
#   https://github.com/pingdotgg/t3code/pull/33078
#   https://github.com/pingdotgg/t3code/pull/38565
#   https://github.com/pingdotgg/t3code/pull/37893
#   https://github.com/pingdotgg/t3code/pull/38651
#   https://github.com/pingdotgg/t3code/pull/38649
#   https://github.com/pingdotgg/t3code/pull/37954
#   https://github.com/pingdotgg/t3code/pull/35305
#   https://github.com/pingdotgg/t3code/pull/33131
#   https://github.com/pingdotgg/t3code/pull/31313
#   https://github.com/pingdotgg/t3code/pull/33161
#   https://github.com/pingdotgg/t3code/pull/33162
#   https://github.com/pingdotgg/t3code/pull/33163
#   https://github.com/pingdotgg/t3code/pull/33164
#   https://github.com/pingdotgg/t3code/pull/33165
#   https://github.com/pingdotgg/t3code/pull/33166
#   https://github.com/pingdotgg/t3code/pull/24148
#   https://github.com/pingdotgg/t3code/pull/32325
#   https://github.com/pingdotgg/t3code/pull/24788
#   https://github.com/pingdotgg/t3code/pull/24718
#   https://github.com/pingdotgg/t3code/pull/13608
#   https://github.com/pingdotgg/t3code/pull/21682
#   https://github.com/pingdotgg/t3code/pull/14705
#   https://github.com/pingdotgg/t3code/pull/18461
#   https://github.com/pingdotgg/t3code/pull/14642
#   https://github.com/pingdotgg/t3code/pull/19722
#   https://github.com/pingdotgg/t3code/pull/22857
#   https://github.com/pingdotgg/t3code/pull/25869
#   apps/web/src/components/settings/SettingsPanels.tsx (GeneralSettingsPanel, LegacyFeaturesSection, AboutVersionTitle, update track)
#   apps/web/src/components/settings/ScopedSwitch.tsx
#   apps/web/src/components/ui/draft-input.tsx, apps/web/src/hooks/useCommitOnBlur.ts (typed text settings)
#   apps/desktop-qt/src/native/ProjectController.cpp (addProjectBaseDirectory: where Add project browses from)
#   apps/web/src/components/settings/SettingInheritance.tsx (reset buttons)
#   apps/web/src/components/ChatView.tsx, ChatView.logic.ts, apps/web/src/rightPanelStore.ts (when proactive panels open and what holds them back)
#   packages/contracts/src/settings.ts (sidebarProjectGroupingMode, autoResumeLimitedThreads, snoozeLimitedThreads, sidebarAutoSettleOnMerge, sidebarAutoSettleAfterDays, sidebarShowSettledPluginThreads, pullRequestWakesEnabled, timestampFormat, responseStreamingMode, diffIgnoreWhitespace, diffFilesCollapsed, diffLayout, proactivePanelsEnabled, sendShortcut, followUpBehavior, continueThreadsAfterServerUpdate, newWorktreesStartFromOrigin, addProjectBaseDirectory, confirmThreadUnpin, confirmThreadArchive, confirmThreadDelete, confirmQuit, textGenerationModelSelection)
#   apps/server-ex/lib/hal_c2/settings.ex
#   apps/server-ex/lib/hal_c2/orchestration/settlement.ex (sidebarAutoSettleOnMerge, sidebarAutoSettleAfterDays)
#   apps/server-ex/lib/hal_c2/orchestration/recovery.ex (continueThreadsAfterServerUpdate)
#   apps/server-ex/lib/hal_c2/orchestration/turn_writer.ex (responseStreamingMode)
#   apps/server-ex/lib/hal_c2/mcp/tools/projects.ex (newWorktreesStartFromOrigin)
#   apps/server-ex/lib/hal_c2/environment.ex (threadRestartContinuation capability)
#   apps/server-ex/lib/hal_c2/text_generation.ex (textGenerationModelSelection)
#   apps/mobile/src/features/settings/SettingsThreadsRouteScreen.tsx (usage limits, auto-settle, defaults differ)
#   apps/mobile/src/features/settings/SettingsFollowUpRouteScreen.tsx
#   apps/mobile/src/features/settings/SettingsProjectGroupingRouteScreen.tsx
#   apps/mobile/src/features/settings/autoSettleSettingsSync.ts
#   Cross-domain: the General row enableProviderUpdateChecks is specified in settings/updates.feature.
#   Cross-domain: the General row sidebarShowSettledPluginThreads ("Show plugin threads in Settled") is specified in threads/sidebar-list.feature.
#   https://github.com/pingdotgg/t3code/pull/22459

Feature: General settings
  The General section holds the everyday behaviour of threads, the composer, diffs and
  confirmations. Rows that the MC honours apply to the environments chosen in the settings
  scope; the rest follow the user on this device. Each changed row can be reset to its default.

  Background:
    Given the user has opened the General settings

  Rule: Organization

    @desktop @mobile @backlog-mobile
    Scenario: Turning project grouping off shows each environment's projects separately
      Given project grouping combines matching repositories across environments
      When the user turns project grouping off
      Then the sidebar lists each environment's copy of a repository as its own project

    @desktop
    Scenario: Turning project grouping back on restores the grouping mode used before
      Given the user had grouped projects by repository and then turned grouping off
      When the user turns project grouping on again
      Then projects are grouped by repository again

    @desktop @mobile @backlog-mobile
    Scenario Outline: A thread stopped by a usage limit follows the limit settings
      Given "<setting>" is on for the environment
      When a thread stops because the provider's usage limit was reached
      Then the thread <result> at the reported reset time

      Examples:
        | setting                     | result                            |
        | Auto-resume limited threads | is scheduled to continue          |
        | Snooze limited threads      | is snoozed until it wakes         |

    # Upstream #24148: the phone showed the usage-limit switches without the desktop's help text.
    @backlog @mobile @priority-low
    Scenario: The phone explains the usage-limit settings as the desktop does
      When the user looks at "Auto-resume limited threads" and "Snooze limited threads" on the phone
      Then each says what it does, in the same words as on the desktop

    @desktop
    Scenario: A scheduled continuation can be cancelled from the thread
      Given "Auto-resume limited threads" is on
      And a limited thread is scheduled to continue at its reset time
      When the user cancels the scheduled continuation in that thread
      Then the thread does not continue on its own

    @mc
    Scenario: A thread whose pull requests all merged settles when merge settling is on
      Given "Auto-settle merged threads" is on
      And every pull request linked to a thread has merged after the user last wrote in it
      When the MC sweeps threads
      Then the thread is settled

    @mc
    Scenario: A thread with a merged pull request stays when merge settling is off
      Given "Auto-settle merged threads" is off
      And every pull request linked to a thread has merged
      When the MC sweeps threads
      Then the thread is not settled for the merge

    # The switch is in the shared General rows (desktop and phone) and the
    # TUI has its own page for it, which its runner proves; the desktop and
    # phone runners do not prove the toggle yet.
    # What it gates is in mc/orchestration/pull-request-wakes.feature.
    @desktop @mobile @tui @backlog-desktop @backlog-mobile
    Scenario: Pull request wakes can be turned off and on again
      Given "Pull request wakes" is on
      When the user turns "Pull request wakes" off
      Then the MC keeps pull request wakes off for the environment
      When the user turns "Pull request wakes" on
      Then the MC keeps pull request wakes on for the environment

    @mc
    Scenario: A thread idle longer than the chosen days settles
      Given "Auto-settle inactive threads" is on with 3 days
      And a thread has had no activity for 4 days
      When the MC sweeps threads
      Then the thread is settled

    @mc
    Scenario: Turning inactive settling off keeps idle threads
      Given "Auto-settle inactive threads" is off
      And a thread has had no activity for 30 days
      When the MC sweeps threads
      Then the thread is not settled

    @mc @priority-low
    Scenario: Inactive settling can keep threads that have a pull request
      Given "Auto-settle inactive threads" is on with 3 days
      And "Keep threads with a PR" is on
      And a thread with an open pull request has had no activity for 4 days
      When the MC sweeps threads
      Then the thread is not settled
      But it still settles when its pull requests merge and merge settling is on
      When the user turns "Keep threads with a PR" off
      Then the MC sweeps at once and the thread is settled

    @desktop @mobile @tui @backlog-mobile @priority-low
    Scenario: Keeping threads with a PR is offered only while inactive settling is on
      Given "Auto-settle inactive threads" is off
      Then "Keep threads with a PR" is not shown
      When the user turns inactive settling on
      Then "Keep threads with a PR" is shown and off
      And a project can override it

    @desktop @mobile @tui @backlog-mobile @priority-low
    Scenario: Turning inactive settling on starts from the default number of days
      Given "Auto-settle inactive threads" is off
      When the user turns it on
      Then the number of days before settling is shown with its default
      And the user can change the number of days

    # Upstream #32325: the default rose from 3 to 7 days, so work paused over a weekend stays active.
    @backlog @mc @desktop @mobile @priority-low
    Scenario: Inactive settling waits 7 days unless the user chose otherwise
      Given the user never set the number of days before settling
      When the user turns inactive settling on
      Then the number of days before settling is 7
      And a number of days the user chose before, or turning it off, is kept

    # Legacy: apps/web/src/components/settings/SettingsPanels.tsx (AutoSettleDaysInput), packages/contracts/src/settings.ts (1 to 90 days)
    @backlog @desktop @priority-low
    Scenario Outline: Only whole days from 1 to 90 are kept as the inactivity limit
      Given "Auto-settle inactive threads" is on with 3 days
      When the user types <entry> as the number of days
      Then the inactivity limit <result>
      When the user leaves the field
      Then the field shows <shown>

      Examples:
        | entry | result          | shown |
        | 0     | stays at 3 days | 3     |
        | 91    | stays at 3 days | 3     |
        | 3.5   | stays at 3 days | 3     |
        | empty | stays at 3 days | 3     |
        | 90    | becomes 90 days | 90    |
        | 1     | becomes 1 day   | 1     |

    @backlog @mobile @priority-low
    Scenario: Environments whose auto-settle settings differ can be brought in line
      Given "laptop" settles threads after 3 days and "server" after 7 days
      And the phone shows the settings of "laptop"
      When the user opens the thread behaviour settings on a phone
      Then the user is told the auto-settle defaults of "server" differ
      When the user applies the shown auto-settle defaults to all environments
      Then "server" settles threads after 3 days

    @desktop
    Scenario: Settling rows are hidden when a chosen environment cannot settle threads
      Given the settings scope includes an environment whose MC does not settle threads
      Then the auto-settle rows are not shown

  Rule: Behaviour

    @desktop
    Scenario Outline: The user chooses how times are written
      When the user sets the time format to "<format>"
      Then timestamps are shown <shown>

      Examples:
        | format         | shown                                   |
        | System default | the way the system clock is configured  |
        | 12-hour        | with AM and PM                          |
        | 24-hour        | on a 24-hour clock                      |

    # Upstream #22459: "System default" ignored a macOS region format or Linux LC_TIME that
    # differed from the display language.
    @backlog @desktop
    Scenario Outline: The system's own time format is followed
      Given the display language is English (US)
      And <setting> asks for a 24-hour clock
      When the user's time format is "System default"
      Then timestamps are shown on a 24-hour clock

      Examples:
        | setting                     |
        | the macOS region format     |
        | LC_TIME on Linux            |

    # Upstream #33078: message times on Android followed the language, not the phone's 24-hour setting.
    @backlog @mobile
    Scenario: Message times follow the Android phone's 24-hour setting
      Given the phone's language is English (US) and its clock is set to 24-hour time
      And the user's time format is "System default"
      When the user opens a thread with a message sent at 3:46 in the afternoon
      Then the message's time reads "15:46"
      When the user turns the phone's 24-hour setting off and returns to the app
      Then it reads "3:46 PM" without a restart

    @mc
    Scenario Outline: The MC streams replies as the chosen mode says
      Given the response streaming mode is "<mode>"
      When the agent writes a long reply
      Then the reply appears <appears>

      Examples:
        | mode      | appears                                                     |
        | paragraph | a finished paragraph or closed code block at a time          |
        | turn      | only when a boundary such as a tool call or the turn end comes |

    @desktop
    Scenario: Environments with different streaming modes read as mixed
      Given the settings scope covers two environments with different streaming modes
      Then the response streaming row reads "Mixed"
      And choosing a mode writes it to both environments

    @desktop
    Scenario Outline: Diff defaults apply when a diff opens
      When the user sets "<setting>" to "<value>"
      And the user opens a diff
      Then the diff opens <result>

      Examples:
        | setting                 | value       | result                              |
        | Hide whitespace changes | on          | without whitespace-only edits       |
        | Default diff file state | Collapsed   | with every file collapsed           |
        | Default diff file state | Expanded    | with every file expanded            |
        | Diff layout             | Split       | side by side                        |
        | Diff layout             | Stacked     | stacked                             |

    @desktop
    Scenario: Changing the layout from a diff also changes the setting
      Given the diff layout setting is "Stacked"
      When the user switches an open diff to side by side
      Then the diff layout setting reads "Split"

    @desktop
    Scenario: Proactive panels open the linked pull request first
      Given proactive panels are on
      When the user opens a thread with a linked pull request
      Then the pull request panel opens with the thread

    @desktop
    Scenario: Proactive panels open the working tree diff for large changes
      Given proactive panels are on
      When the user opens a thread whose working tree changed at least 3 files
      Then the working tree diff opens with the thread

    @desktop
    Scenario: With proactive panels off no panel opens on its own
      Given proactive panels are off
      When the user opens a thread with a linked pull request
      Then no side panel opens by itself

    @backlog @desktop @priority-low
    Scenario Outline: Proactive panels open the changes of a turn that just finished only when they are large
      Given proactive panels are on and the thread has no linked pull request
      When a turn the user watched finishes having changed <files> with <lines> changed lines
      Then the diff of the working tree <outcome>

      Examples:
        | files   | lines | outcome                 |
        | 3 files | 6     | opens beside the thread |
        | 1 file  | 50    | opens beside the thread |
        | 2 files | 49    | does not open           |
        | 0 files | 0     | does not open           |

    @backlog @desktop @priority-low
    Scenario: A panel the user chose during a turn is not replaced when the turn finishes
      Given proactive panels are on
      And the user opened the file explorer beside the thread while a turn was running
      When that turn finishes with large changes
      Then the file explorer stays open
      And a later turn that finishes with large changes may open the diff again

    @backlog @desktop @priority-low
    Scenario: A panel the user chose in one thread does not hold back another thread
      Given proactive panels are on
      And the user closed the side panel of the thread "Cart totals"
      When the user opens another thread with a linked pull request
      Then the pull request panel opens with that thread

    # Upstream #14705: a proactive diff the user closed reopened on returning to the thread.
    @backlog @desktop @priority-low
    Scenario: A proactive diff the user closed stays closed when the user comes back
      Given proactive panels are on
      And a turn finished with large changes and its diff opened by itself
      When the user closes the diff, opens another thread and comes back
      Then the diff stays closed, after a restart too
      And the next turn that finishes with large changes may open it again

    @backlog @desktop @priority-low
    Scenario: A thread with several pull requests opens their list
      Given proactive panels are on
      When the user opens a thread linked to pull requests 12 and 14
      Then the list of the thread's pull requests opens instead of one of them

    @backlog @desktop @priority-low
    Scenario: A linked pull request keeps a finished turn's changes from opening
      Given proactive panels are on and the thread has a linked pull request
      When a turn finishes with large changes
      Then the diff does not open over the pull request

    @backlog @desktop @priority-low
    Scenario Outline: Proactive panels stay closed where they would get in the way
      Given proactive panels are on
      And <situation>
      When <trigger>
      Then no side panel opens by itself

      Examples:
        | situation                                              | trigger                                             |
        | the window is so narrow the panel covers the thread    | the user opens a thread with a linked pull request  |
        | the window is so narrow the panel covers the thread    | a turn finishes with large changes                  |
        | the project folder is not a Git repository             | a turn finishes with large changes                  |

    @backlog @desktop @priority-low
    Scenario: An open pull request panel follows the thread's pull request even with proactive panels off
      Given proactive panels are off
      And the pull request panel shows the thread's linked pull request 12
      When the thread becomes linked to pull request 14 instead
      Then the panel shows pull request 14
      But a panel showing anything else is left as it is

    # Upstream #13608: returning to a thread switched to its pull request tab or reopened a hidden panel.
    @backlog @desktop @priority-low
    Scenario: Returning to a thread leaves the panel the user chose
      Given proactive panels are on
      And the user switched the side panel of a thread with a linked pull request to the file explorer
      When the user opens another thread and comes back
      Then the file explorer is still shown
      And a side panel the user hid stays hidden

    @desktop
    Scenario Outline: Composer preferences change how the composer behaves
      When the user turns "<setting>" <state>
      Then <result>

      Examples:
        | setting                     | state | result                                                            |
        | Show skills in slash menu   | on    | skills are listed in the slash command menu as well as after a dollar sign |
        | Show skills in slash menu   | off   | skills are only listed after a dollar sign                         |
        | Rich text composer          | on    | Markdown is shown formatted while typing                           |
        | Rich text composer          | off   | the composer shows plain text                                      |
        | Collapse composer on scroll | on    | the composer of an existing thread shrinks to one line while scrolling |
        | Collapse composer on scroll | off   | the composer keeps its size while scrolling                        |

    # Upstream #25869: the desktop composer no longer collapses on scroll, and the setting is gone.
    # This replaces the passing "Collapse composer on scroll" rows above once the desktop follows.
    @backlog @desktop @priority-low
    Scenario: Composer preferences have no collapse-on-scroll setting
      When the user opens the composer preferences
      Then there is no "Collapse composer on scroll" setting
      And scrolling a long conversation leaves the composer at its size

    @desktop
    Scenario Outline: The send shortcut decides what Enter does
      Given the send shortcut is "<shortcut>"
      When the user presses Enter in a <prompt> prompt
      Then the prompt <result>

      Examples:
        | shortcut                                | prompt      | result                 |
        | Enter                                   | single line | is sent                |
        | Enter                                   | multiline   | is sent                |
        | Modifier and Enter for multiline prompts | single line | is sent                |
        | Modifier and Enter for multiline prompts | multiline   | gets a new line        |
        | Modifier and Enter always               | single line | gets a new line        |

    # Upstream #22857: queued messages follow this setting (documented).
    @desktop @mobile @backlog-mobile @priority-high
    Scenario Outline: Follow-up behaviour decides what a message sent during a run does
      Given the follow-up behaviour is "<mode>"
      When the user sends a message while the agent is running
      Then the message <result>

      Examples:
        | mode  | result                              |
        | Queue | waits until the run ends            |
        | Steer | is sent into the current run        |

    # Upstream #24718: a message sent during a run used to queue unless the user chose otherwise.
    @backlog @desktop @mobile
    Scenario Outline: Follow-ups steer the running turn unless the user chose to queue them
      Given <saved>
      When the user sends a message while the agent is running
      Then the message <result>

      Examples:
        | saved                                           | result                        |
        | the user never chose a follow-up behaviour      | is sent into the current run  |
        | the user saved the follow-up behaviour "Queue"  | waits until the run ends      |

    @mc
    Scenario: A turn cut off by a restart continues when continuation is on
      Given "Continue threads after restarts" is on for the project
      And a turn was running when the MC stopped
      When the MC starts again
      Then the thread is asked to continue where it left off

    @mc
    Scenario: A turn cut off by a restart stays stopped when continuation is off
      Given "Continue threads after restarts" is off for the project
      And a turn was running when the MC stopped
      When the MC starts again
      Then the thread stays interrupted

    # Upstream #18461 turned it on by default once continuations were capped.
    @mc
    Scenario Outline: Continuing threads after restarts is on unless the user turned it off
      Given <settings>
      Then "Continue threads after restarts" is <state> for the project

      Examples:
        | settings                                                   | state |
        | the user never changed "Continue threads after restarts"   | on    |
        | the user turned it off for the environment                 | off   |
        | the project turned it off                                  | off   |
        | the environment's settings file cannot be read             | off   |

    @desktop
    Scenario: Restart continuation cannot be turned on for an environment that lacks it
      Given the settings scope includes an environment that cannot continue threads after restarts
      Then the continuation switch is disabled
      And it explains that every selected environment must support restart continuation

    # Upstream #21682: an opt-in beta row compacts idle Claude threads before the prompt cache expires.
    # Blocked on compacting idle Claude threads before their prompt cache expires (#1378).
    @backlog @blocked @mc @shared @plugin-claude
    Scenario: Compacting idle Claude threads is off until the user turns it on
      Given the user never changed "Compact idle Claude threads (beta)"
      Then "Compact idle Claude threads (beta)" is off
      When the user turns it on
      Then idle Claude threads are compacted before their prompt cache expires

  Rule: Projects and threads

    @mc
    Scenario: New worktrees start from origin by default
      Given "Start new worktrees from origin" is on
      When an agent creates a worktree for a thread without choosing a base
      Then the worktree starts from the latest matching branch on origin

    @mc
    Scenario: New worktrees start from the local branch when origin is off
      Given "Start new worktrees from origin" is off
      When an agent creates a worktree for a thread without choosing a base
      Then the worktree starts from the local branch

    @desktop
    Scenario: The add project browser opens in the chosen base directory
      Given the add project base directory is "~/code"
      When the user starts adding a project
      Then the folder browser opens in "~/code"

    @desktop
    Scenario: An empty base directory opens the add project browser at home
      Given the add project base directory is empty
      When the user starts adding a project
      Then the folder browser opens in the home folder

  # Legacy: apps/web/src/components/ui/draft-input.tsx, apps/web/src/hooks/useCommitOnBlur.ts
  # (the base directory, provider binary paths and names, the browser profile name)
  Rule: Typed text settings

    @backlog @desktop
    Scenario: A typed setting is saved when the user presses Enter or leaves the field
      Given the add project base directory is "~/code"
      When the user types "~/src" in the base directory field
      Then the setting is still "~/code"
      When the user presses Enter
      Then the setting is "~/src"

    @backlog @desktop
    Scenario: Leaving a typed setting saves it once
      When the user types "~/src" in the base directory field and clicks elsewhere
      Then the setting is saved as "~/src" once

    @backlog @desktop @priority-low
    Scenario: A typed setting that was not changed is not saved
      Given the add project base directory is "~/code"
      When the user clicks into the base directory field and leaves it again
      Then nothing is saved

    @backlog @desktop @priority-low
    Scenario: A setting changed elsewhere does not replace what the user is typing
      Given the user is typing "~/sr" in the base directory field
      When the setting is reset to its default from another window
      Then the field still shows "~/sr"

    @backlog @desktop @priority-low
    Scenario: Enter that confirms an input method composition does not save the field
      Given the user is composing text in the base directory field with an input method
      When the user presses Enter to confirm the composition
      Then the field stays open for editing
      And nothing is saved yet

  Rule: Confirmations

    @desktop
    Scenario Outline: A confirmation setting decides whether the user is asked first
      Given "<setting>" is <state>
      When the user <action> a thread
      Then <result>

      Examples:
        | setting                 | state | action    | result                                         |
        | Confirm thread unpinning | on    | unpins    | the user is asked before the thread is unpinned |
        | Confirm thread unpinning | off   | unpins    | the thread is unpinned straight away            |
        | Confirm thread archiving | on    | archives  | the archive action must be chosen a second time |
        | Confirm thread archiving | off   | archives  | the thread is archived straight away            |
        | Confirm thread deletion  | on    | deletes   | the user is asked before the history is deleted |
        | Confirm thread deletion  | off   | deletes   | the thread is deleted straight away             |

    # Upstream #35305: closing a terminal always asked first, with no way to turn that off.
    @backlog @desktop
    Scenario Outline: The terminal close confirmation can be turned off
      Given "Terminal close confirmation" is <state>
      When the user closes <what> from a tab, a button or the shortcut
      Then <result>

      Examples:
        | state               | what                | result                                    |
        | on, as it starts    | a running terminal  | the user is asked first                   |
        | on, as it starts    | several terminals   | the user is asked once for all of them    |
        | off                 | a running terminal  | the terminal closes straight away         |
        | off                 | several terminals   | they close straight away                  |

    @desktop
    Scenario Outline: The quit shortcut follows the chosen behaviour
      Given the quit shortcut behaviour is "<mode>"
      When the user presses the quit shortcut
      Then <result>

      Examples:
        | mode         | result                                                 |
        | direct       | the app quits at once                                  |
        | hold         | the app quits only after the shortcut is held          |
        | double-click | the app quits only after the shortcut is pressed twice |

    @desktop
    Scenario: Hold mode also quits on two quick presses
      Given the quit shortcut behaviour is "hold"
      When the user presses the quit shortcut twice quickly
      Then the app quits

  Rule: Text generation

    @mc
    Scenario: Generated text uses the chosen text generation model
      Given the text generation model is set to a model of an installed provider
      When the MC names a new thread
      Then the title is written by that model

    @desktop
    Scenario: A text generation model that cannot be saved is reported
      Given the settings scope covers an environment that does not offer the chosen model
      When the user chooses that text generation model
      Then the user is told "Text generation model not saved"
      And the previous model stays selected

    @desktop
    Scenario: Text generation is unavailable without a provider that can generate text
      Given no enabled provider in the scope can generate text
      Then the text generation model row explains why it cannot be chosen

    @backlog @desktop
    Scenario: A text generation model that is gone falls back to the provider's cheap writer
      Given the saved text generation model is no longer in Codex's model list
      When the user opens the text generation model setting
      Then it shows Codex's text generation default "gpt-6-luna"
      And not Codex's flagship chat model
      And the provider's default chat model is shown only when it has no text generation default

  Rule: About and legacy features

    @backlog @desktop
    Scenario: About shows the app version and checks for updates
      When the user checks for updates from About
      Then the row shows it is checking and then "Up to Date" or the update to download

    # Upstream #24788: sharing the exact version meant selecting the text by hand.
    @backlog @desktop @priority-low
    Scenario: The app version in About can be copied
      When the user activates the app version in About, with the pointer or the keyboard
      Then the exact version is copied and "Copied!" is shown
      And a copy that fails says so

    @backlog @desktop
    Scenario: A failed update check is reported
      Given the update server cannot be reached
      When the user checks for updates from About
      Then the user is told "Could not check for updates" with the reason

    @desktop
    Scenario: Legacy features are folded away until asked for
      Then the legacy features section is folded
      When the user unfolds it
      Then the legacy plan mode, context window indicator and per-project sidebar can be turned on

    @backlog @desktop @priority-low
    Scenario Outline: A legacy feature restores the retired behaviour
      When the user turns on the legacy "<feature>"
      Then <result>

      Examples:
        | feature                  | result                                                        |
        | plan mode                | Build and Plan modes, the plan commands and Shift+Tab return   |
        | context window indicator | the composer shows context use as a circular indicator         |
        | sidebar                  | the sidebar shows a thread tree per project                    |

    # Upstream #33131: plan mode, the context window indicator and the legacy sidebar left Labs for good.
    # Plan threads an agent starts still show their plan cards, and the user's next message builds.
    # Dropped: HAL-C2 keeps these opt-ins under the folded legacy features (the scenarios above).
    @dropped @desktop @mobile
    Scenario: Plan mode, the context window indicator and the per-project sidebar cannot be turned back on
      When the user unfolds the legacy features
      Then plan mode, the context window indicator and the per-project sidebar are not offered
      And every message the user sends runs in build mode
      And the thread details still show how much of the context window is used

  # Upstream #31313: switch the interface language live from Settings > General > Display (Spanish and Simplified Chinese).
  # Upstream #33161: adds Brazilian Portuguese translation.
  # Upstream #33162: adds French translation.
  # Upstream #33163: adds German translation.
  # Upstream #33164: adds Japanese translation.
  # Upstream #33165: adds Korean translation.
  # Upstream #33166: adds Russian translation.
  Rule: Language

    # Upstream #37893: adds Swedish.
    # Upstream #37954: settings headings and pages missing from the translations stayed in English.
    @backlog @desktop
    Scenario: Switching the interface language updates the UI live and persists
      Given the user opens Settings > General > Display
      Then Language offers System default, English, Español, 中文（简体）, Português (Brasil), Français, Deutsch, 日本語, 한국어, Русский and Svenska
      When the user chooses "Español"
      Then the interface switches to Spanish without reloading
      And the chosen language stays selected after reopening the app

    # Upstream #39224: most entries of the app's own menus stayed in English.
    @backlog @desktop
    Scenario: The app's menus follow the interface language
      Given the interface language is "中文（简体）"
      When the user opens the Edit menu or a text field's right-click menu
      Then Undo, Cut, Copy, Paste and Select All are shown in Chinese
      And the keys beside them are unchanged

    # Upstream #37893: choosing a language changed almost nothing; every screen is now translated.
    @backlog @shared
    Scenario Outline: Every screen is shown in the chosen language
      Given the user chose "Español" as the interface language
      When the user looks at <screen>
      Then every label, message, tooltip and screen reader name HAL-C2 writes there is in Spanish
      And counts and times are worded as Spanish words them
      But what the user, an agent or a provider wrote stays as it was written

      Examples:
        | screen                          |
        | a thread and its details        |
        | the new thread screen           |
        | the command palette             |
        | the keybindings in settings     |
        | the question asked before a thread is deleted |

    # Upstream #38565: an idle numbered terminal went back to its English name after switching threads.
    @backlog @desktop @mobile @priority-low
    Scenario: A numbered terminal is named in the interface language
      Given the interface language is 日本語 and a thread has an idle second terminal
      When the user switches to another thread and back
      Then the terminal is named "ターミナル 2"
      And while a program runs in it, it has the program's name as the program gives it

    # Upstream #38651: the phone labelled links to unavailable threads in English.
    # Upstream #38649: threads without a project were listed under an English name in every language.
    @backlog @desktop @mobile @priority-low
    Scenario Outline: Words HAL-C2 puts in a list or a message follow the chosen language
      Given the interface is in English and shows <text>
      When the user switches the interface to "日本語"
      Then the text reads in Japanese without reopening the app

      Examples:
        | text                                                       |
        | the "No project" heading in the thread list                |
        | a link reading "Thread no longer available" in a message   |

  Rule: Resetting rows

    @desktop
    Scenario: A changed row can be reset to its default
      Given the user turned project grouping off
      When the user resets project grouping
      Then project grouping is back to its default
      And the row no longer offers a reset

    @desktop
    Scenario: A row at its default offers no reset
      Given auto-settle on merge is at its default
      Then the row offers no reset
