# Sources:
#   https://github.com/pingdotgg/t3code/pull/39378
#   https://github.com/pingdotgg/t3code/pull/19712 (covered: Cursor's automatic review in auto)
#   https://github.com/pingdotgg/t3code/pull/19635
#   https://github.com/pingdotgg/t3code/pull/23698
#   https://github.com/pingdotgg/t3code/pull/2829 (Codex interaction mode after resume, Grok permission mode)
#   docs/user/permission-modes.md
#   apps/server-ex/lib/hal_c2/claude/thread_runtime.ex (runtime mode map, approval decisions, plan capture)
#   apps/server-ex/lib/hal_c2/codex/thread_runtime.ex (approval policy and sandbox map, a session allowance is accepted once, collaborationMode)
#   apps/server-ex/lib/hal_c2/acp.ex (grok and cursor launch flags per mode, opencode ignores the mode)
#   apps/server-ex/lib/hal_c2/acp/thread_runtime.ex (full-access auto-grant, allow/reject option choice, cancellation)
#   apps/server-ex/lib/hal_c2/orchestration/delegation.ex (child runtime/interaction mode escalation refused)
#   apps/server-ex/lib/hal_c2/settings.ex (defaultRuntimeMode is project-scoped)
#   apps/server/src/orchestration-v2/Adapters/CodexAdapterV2.ts (auto -> auto_review), apps/server/src/orchestration-v2/Adapters/ClaudeAdapterV2.ts
#   apps/web/src/components/chat/runtimeModeConfig.ts, apps/web/src/components/settings/ProjectDefaultsSettings.tsx (New threads -> Permissions)
#   apps/server/src/provider/acp/AntigravityAcpSupport.ts (Antigravity approval mode per runtime mode)
#   apps/tui/src/controls.ts (runtime mode and plan/build toggles)
#   packages/contracts/src/orchestration.ts (RuntimeMode, ProviderApprovalDecision, InteractionMode)

@mc
Feature: Permission modes
  A thread's permission mode decides when the agent must ask before acting. HAL-C2 has
  four modes and each provider maps them onto its own permission system. Approvals and
  plan mode work the same way from the user's side whichever provider runs the turn.

  Background:
    Given a connected environment with the project "shop"

  Scenario: New threads start in full access
    Given no default permission mode is set
    When the user starts a new thread
    Then the thread is in full access

  Scenario: A project can have its own default permission mode
    Given the environment default is full access
    And the project "shop" defaults to supervised
    When the user starts a new thread in "shop"
    Then the thread is supervised

  # auto was acceptEdits on the MC; the Node server passes Claude's own auto mode.
  @plugin-claude
  Scenario Outline: Each mode reaches Claude as its own permission mode
    Given a Claude thread in <mode>
    When the user sends a message
    Then Claude runs with the "<claude>" permission mode

    Examples:
      | mode              | claude            |
      | supervised        | default           |
      | auto-accept edits | acceptEdits       |
      | auto              | auto              |
      | full access       | bypassPermissions |

  Scenario Outline: Each mode reaches Codex as an approval policy and a sandbox
    Given a Codex thread in <mode>
    When the user sends a message
    Then Codex runs with the "<policy>" approval policy and the "<sandbox>" sandbox

    Examples:
      | mode              | policy     | sandbox          |
      | supervised        | untrusted  | readOnly         |
      | auto-accept edits | on-request | workspaceWrite   |
      | auto              | on-request | workspaceWrite   |
      | full access       | never      | dangerFullAccess |

  # Upstream #2829: Grok permission mode
  Scenario Outline: Each mode reaches Grok as a launch flag
    Given a Grok thread in <mode>
    When the user sends a message
    Then Grok starts with <flags>

    Examples:
      | mode              | flags                           |
      | supervised        | the default permission mode     |
      | auto-accept edits | the acceptEdits permission mode |
      | auto              | the auto permission mode        |
      | full access       | every action approved           |

  Scenario: Cursor is told the thread's mode when it starts
    Given a Cursor thread in auto-accept edits
    When the user sends a message
    Then Cursor starts in auto-accept edits

  @priority-low
  Scenario Outline: Each mode reaches Antigravity as its own approval mode
    Given an Antigravity thread in <mode>
    When the user sends a message
    Then Antigravity runs in its <approval mode> mode

    Examples:
      | mode              | approval mode |
      | supervised        | default       |
      | auto              | default       |
      | auto-accept edits | auto_edit     |
      | full access       | yolo          |

  # Upstream #39378: Antigravity has an Auto mode of its own, which is offered to some accounts
  # only.
  # The passing scenarios beside this one say auto is always Antigravity's default mode.
  @backlog @plugin-antigravity
  Scenario Outline: Auto runs Antigravity's own Auto mode where the account has it
    Given an Antigravity thread in auto
    And Antigravity <offers> an Auto mode of its own for the account
    When the user sends a message
    Then Antigravity runs in its <approval mode> mode

    Examples:
      | offers         | approval mode |
      | offers         | auto          |
      | does not offer | default       |

  @plugin-claude
  Scenario: Claude still asks before a command in auto-accept edits
    Given a Claude thread in auto-accept edits
    When Claude asks to run a command
    Then the user is asked to approve the command
    And the command is not approved as if the thread had full access

  Scenario: An ACP agent in full access is granted every request at once
    Given an OpenCode thread in full access
    When OpenCode asks to run a command
    Then the request is allowed without asking the user

  Scenario: An ACP agent outside full access asks the user
    Given an OpenCode thread in supervised
    When OpenCode asks to run a command
    Then the user is asked to approve the command

  Scenario: Allowing an ACP command once does not allow it again
    Given a supervised thread runs on an ACP agent such as OpenCode or Cursor
    When the user allows a command once
    Then the command runs
    When the agent asks to run the same command again
    Then the user is asked again

  # Codex is told to accept once whichever way the user allows a command: HAL-C2 remembers
  # the session's allowance itself, since Codex would keep it in every access mode.
  Scenario Outline: The user's approval decision reaches the provider
    Given a <provider> thread waiting on a command approval
    When the user chooses "<decision>"
    Then the provider receives <received>

    Examples:
      | provider | decision                  | received                      |
      | Codex    | Allow once                | accept                        |
      | Codex    | Always allow this session | accept                        |
      | Codex    | Decline                   | decline                       |
      | Claude   | Always allow this session | allow                         |
      | Claude   | Decline                   | a denial saying "The user declined." |
      | Grok     | Always allow this session | its allow-always option       |
      | Grok     | Decline                   | its reject-once option        |

  Scenario: Interrupting a turn cancels its open approvals
    Given a Codex thread waiting on a command approval
    When the user interrupts the turn
    Then the approval is closed as cancelled
    And the running turn is interrupted

  @plugin-claude
  Scenario: Dismissing a Claude question tells Claude it was dismissed
    Given Claude asked the user a question
    When the user dismisses the question
    Then Claude is told "The user dismissed the question."

  @plugin-claude
  Scenario: Plan mode captures Claude's plan and stops
    Given a Claude thread in plan mode
    When Claude proposes a plan
    Then the plan is shown to the user
    And Claude stops to wait for the user's feedback

  # Upstream #2829: Codex interaction mode after resume
  Scenario: Codex always receives the thread's interaction mode explicitly
    Given a resumed Codex thread that last ran in plan mode
    When the user sends a message in default mode
    Then Codex runs in default mode

  Scenario: A delegated child cannot have more permission than its parent
    Given a supervised thread
    When the agent delegates a task in full access
    Then the delegation is refused with "Child runtime mode full-access is broader than parent mode approval-required."

  Scenario: A delegated child of a plan-mode thread stays in plan mode
    Given a thread in plan mode
    When the agent delegates a task in default mode
    Then the delegation is refused because the child mode is broader than plan

  Scenario: A delegated child inherits its parent's modes by default
    Given an auto-accept edits thread in plan mode
    When the agent delegates a task without naming modes
    Then the child thread runs in auto-accept edits and plan mode

  # Upstream #19712: Cursor threads in Auto use Cursor's Auto-review
  # Upstream #23698: Antigravity in Auto approved every request instead of asking.
  Scenario Outline: Auto uses the provider's automatic review where it has one
    Given a <provider> thread in auto
    When the agent runs a routine action
    Then <outcome>

    Examples:
      | provider    | outcome                                         |
      | Codex       | the provider's automatic reviewer approves it   |
      | Claude      | the provider's automatic reviewer approves it   |
      | OpenCode    | the user is asked, as in supervised             |
      | Antigravity | the user is asked, as in supervised             |
      | Cursor      | the provider's automatic reviewer approves it   |

  Scenario: Grok remembers an always-allowed command for the session
    Given the user chose "Always allow this session" for a Grok command
    When Grok runs the same command again
    Then it is allowed without asking
    And a different command still asks

  Scenario: A Grok session grant stays in its session
    Given the user chose "Always allow this session" for a Grok command
    When a thread in another project asks Grok to run the same command
    Then the user is asked to approve it

  # Upstream #19635: "Always allow this session" stops Codex asking for every command
  @plugin-codex @priority-high
  Scenario: Codex stops asking for a kind of request the user always allowed this session
    Given a supervised Codex thread
    When the user chooses "Always allow this session" for a command
    Then later commands in that Codex session run without asking
    But a file change still asks until the user always allows file changes too

  # Upstream #19635: "Always allow this session" stops Codex asking for every command
  @plugin-codex @priority-high
  Scenario: A Codex session allowance ends with the mode it was given in
    Given the user always allowed commands in a supervised Codex thread
    When a turn runs in another access mode and the thread returns to supervised
    Then the next command asks again
    And changing the access mode away and back between turns ends the allowance
    And an approval answered after the mode changed does not bring the allowance back
    And the allowance is forgotten when the thread's Codex session is released

  # Codex does not ask again about a command or file it was told to accept for the session,
  # whatever access mode its later turns run in. So HAL-C2 never tells it that for these.
  @plugin-codex @priority-high
  Scenario Outline: Codex itself does not remember what the user allowed in another mode
    Given a supervised Codex thread
    When the user always allows Codex to <act>
    Then Codex may <act> again without asking
    But once the access mode was changed away and back, Codex asks to <act> again

    Examples:
      | act             |
      | run one command |
      | change one file |

  Scenario: Antigravity can still ask in full access
    Given an Antigravity thread in full access
    When Antigravity sends its own approval request
    Then the user is asked to approve it

  # Upstream #39378: what Antigravity still asks in its Auto mode is the user's to answer.
  @backlog @plugin-antigravity
  Scenario: A request Antigravity makes in its own Auto mode comes to the user
    Given an Antigravity thread in auto, running in Antigravity's own Auto mode
    When Antigravity asks to run a command it will not approve by itself
    Then the user is asked to approve it
    And it is not approved for them

  # Upstream #39378: a mode picked among the model's options could run a supervised thread without
  # asking.
  @backlog @plugin-antigravity @priority-high
  Scenario: An Antigravity mode chosen with the model cannot loosen the thread's mode
    Given an Antigravity thread in supervised
    When the model's options are set to Antigravity's "yolo" mode and the user sends a message
    Then Antigravity runs in a mode that still asks before it runs a command

  Scenario: Pi does not offer auto
    Given a Pi thread
    When the user opens the permission mode choices
    Then auto is not offered

  # Codex takes the mode with each turn. A provider that can change a running turn's
  # access takes it at once instead: Claude does (below), as does Muse Code
  # (providers/muse.feature).
  @tui
  Scenario: Changing the mode mid-thread applies from the next turn
    Given a supervised thread with a running turn
    When the user switches the thread to full access
    Then the running turn keeps supervised
    And the next turn runs in full access

  # Claude Code changes a running session's permission mode (`set_permission_mode`), so a
  # turn waiting on an approval does not keep asking until it ends.
  @plugin-claude
  Scenario: Switching a running Claude turn to full access stops it asking
    Given a Claude thread waiting on a command approval
    When the user switches the thread to full access
    Then Claude's running session switches to the "bypassPermissions" permission mode
    And Claude's waiting command is approved without the user

  # Claude still asks some approvals while it bypasses permissions: its ask rules, its
  # hooks, the safety checks it never bypasses, and an organisation's ask ceiling. Full
  # access leaves those to the user, and so any kind of ask it does not know (#1536):
  # HAL-C2 does not pin the Claude CLI.
  @plugin-claude
  Scenario Outline: Switching a running Claude turn to full access leaves an approval Claude asks in every mode waiting
    Given a supervised Claude turn asks to run a command because of <cause>
    When the user switches the thread to full access
    Then Claude's running session switches to the "bypassPermissions" permission mode
    And Claude's approval still waits on the user

    Examples:
      | cause                                        |
      | an ask rule in the user's Claude permissions |
      | a hook in the user's Claude settings         |
      | a safety check Claude never bypasses         |
      | the organisation's ask ceiling for the tool  |
      | an ask rule Claude reports by another reason |
      | a tool that needs the user                   |
      | a sandbox override under the read block      |
      | a compound command under the read block      |
      | a kind of ask a newer Claude Code added      |
      | a reason code a newer Claude Code added      |
      | a safety check inside a compound command     |

  # Every other approval was Claude's mode asking, which Full access answers.
  @plugin-claude
  Scenario Outline: Switching a running Claude turn to full access approves what only its mode asked
    Given a supervised Claude turn asks to run a command because of <cause>
    When the user switches the thread to full access
    Then Claude's asked command is approved without the user

    Examples:
      | cause                                  |
      | a compound command                     |
      | a path outside the working directories |
      | a shell operator Claude asks about     |
      | the permission mode itself             |
      | the auto-mode classifier               |

  # Claude can ask just before it reads the switch; that ask was for its old mode.
  @plugin-claude
  Scenario: A command Claude asks to run as it takes a switch to full access is approved
    Given a supervised Claude thread with a running turn
    When Claude asks to run a command just before it takes a switch to full access
    Then Claude's asked command is approved without the user

  # Settings that turn bypassing off limit a switch as they limit a turn started in Full
  # access (providers/claude.feature): Claude runs as they allow, and nothing is approved.
  @plugin-claude
  Scenario: Switching a running Claude turn to full access its settings forbid keeps it asking
    Given the project's or the managed Claude settings restrict bypassing permissions
    And a Claude thread waiting on a command approval
    When the user switches the thread to full access
    Then Claude's running session switches to the "auto" permission mode
    And Claude's approval still waits on the user
    And the thread says Claude's settings limited Full access

  @plugin-claude
  Scenario: Switching a running Claude turn to supervised makes it ask again
    Given a full access Claude thread with a running turn
    When the user switches the thread to supervised
    Then Claude's running session switches to the "default" permission mode

  @tui
  Scenario: Switching back to a stricter mode applies from the next turn
    Given a full access thread
    When the user switches the thread to supervised
    Then the next turn asks before commands and file changes

  # The thread takes it at once, not with the next message: a turn waiting on
  # approvals blocks the composer, and the provider may apply it to that turn.
  @desktop @mobile @backlog-mobile @priority-high
  Scenario: The permission mode can be changed from the desktop and mobile composers
    Given a supervised thread
    When the user switches the thread to auto-accept edits on desktop or mobile
    Then the thread is in auto-accept edits at once
    And the next turn runs in auto-accept edits
