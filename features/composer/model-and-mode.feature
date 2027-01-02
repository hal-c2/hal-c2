# Sources:
#   https://github.com/pingdotgg/t3code/pull/37041
#   https://github.com/pingdotgg/t3code/pull/37593
#   https://github.com/pingdotgg/t3code/pull/37528
#   https://github.com/pingdotgg/t3code/pull/31590
#   https://github.com/pingdotgg/t3code/pull/37392
#   https://github.com/pingdotgg/t3code/pull/33090
#   https://github.com/pingdotgg/t3code/pull/38684
#   https://github.com/pingdotgg/t3code/pull/35658
#   https://github.com/pingdotgg/t3code/pull/36621
#   https://github.com/pingdotgg/t3code/pull/27859
#   https://github.com/pingdotgg/t3code/pull/25511
#   https://github.com/pingdotgg/t3code/pull/28044
#   https://github.com/pingdotgg/t3code/pull/28409
#   https://github.com/pingdotgg/t3code/pull/28076
#   https://github.com/pingdotgg/t3code/pull/28057
#   https://github.com/pingdotgg/t3code/pull/20886
#   https://github.com/pingdotgg/t3code/pull/22242
#   https://github.com/pingdotgg/t3code/pull/19900
#   https://github.com/pingdotgg/t3code/pull/24205
#   https://github.com/pingdotgg/t3code/pull/11933
#   https://github.com/pingdotgg/t3code/pull/14961
#   https://github.com/pingdotgg/t3code/pull/19928
#   https://github.com/pingdotgg/t3code/pull/18494
#   https://github.com/pingdotgg/t3code/pull/16069
#   https://github.com/pingdotgg/t3code/pull/13590
#   https://github.com/pingdotgg/t3code/pull/13555
#   https://github.com/pingdotgg/t3code/pull/25609
#   https://github.com/pingdotgg/t3code/pull/21404
#   https://github.com/pingdotgg/t3code/pull/21406
#   https://github.com/pingdotgg/t3code/pull/23957
#   https://github.com/pingdotgg/t3code/pull/25869
#   https://github.com/pingdotgg/t3code/pull/27114
#   docs/user/composer.md (custom models, remembered model defaults)
#   docs/user/permission-modes.md
#   packages/qml/HalC2/Bricks/Composer.qml (model, effort, permissions, Build and Plan, context strip)
#   apps/web/src/components/BranchToolbar.logic.ts (Run on: every connected machine's projects)
#   apps/desktop-qt/src/native/WorkspaceController.cpp (machine choice, Auto balance, workspace label)
#   apps/desktop-qt/tests/native/features/ComposerMachineSteps.cpp
#   apps/tui/src/models.ts (flattened model list, unavailable providers skipped)
#   apps/tui/src/components/ChatView.tsx (plan toggle, access, model and effort shortcuts)
#   apps/server-ex/lib/hal_c2/orchestration.ex (thread.runtime-mode.set, thread.interaction-mode.set, thread.model-selection.set)
#   apps/server-ex/lib/hal_c2/load_balancing.ex (hal-c2.placeThread, asked at the first send)
#   apps/desktop/shell/src/controllers/composer/send.rs (place: one or several models' first send asks the MC)
#   apps/web/src/components/chat/TraitsPicker.tsx
#   apps/web/src/components/chat/ProviderModelPicker.tsx (trigger: provider icon and model name)
#   apps/web/src/components/chat/ModelPickerContent.tsx (search, favourites, disabled reasons, jump keys)
#   apps/web/src/components/chat/ModelPickerSidebar.tsx (provider rail, unavailable providers)
#   apps/web/src/components/chat/ModelListRow.tsx
#   apps/web/src/components/chat/modelPickerSearch.ts, apps/web/src/components/chat/modelPickerKeys.ts
#   apps/web/src/modelOrdering.ts (favourites first, user model order)
#   apps/web/src/composerDraftStore.ts (sticky model selection per provider)
#   apps/web/src/modelSelection.ts, apps/web/src/providerModels.ts, apps/web/src/components/chat/composerProviderState.tsx
#   (which model and options a composer resolves to, saved models a provider no longer lists)
#   packages/shared/src/keybindings.ts (modelPicker.toggle, modelPicker.previousProvider, modelPicker.nextProvider, modelPicker.jump.1-9, composer.effort, composer.mode, composer.host, composer.workspace, composer.branch, composer.previousWorktree)
#   packages/contracts/src/settings.ts (planModeEnabled, favorites, providerModelPreferences)
#   packages/shared/src/model.ts (applyClaudePromptEffortPrefix: Ultrathink and slash commands)
#   apps/web/src/components/BranchToolbarEnvironmentSelector.tsx, apps/web/src/components/ChatView.tsx (Run on, Auto balance labels)
#   apps/web/src/components/chat/useAutoBalanceUpdateBanner.tsx (one update notice for balanced machines)
#   apps/web/src/components/BranchToolbar.logic.ts (resolveEnvironmentOptionLabel, shouldShowEnvironmentIndicator)
#   Auto balance is desktop and terminal only; phones pick the machine by hand (settings/load-balancing.feature).
#   https://github.com/pingdotgg/t3code/pull/23448
#   https://github.com/pingdotgg/t3code/pull/23493
#   https://github.com/pingdotgg/t3code/pull/30275
#   https://github.com/pingdotgg/t3code/pull/29789
#   https://github.com/pingdotgg/t3code/pull/31739
#   https://github.com/pingdotgg/t3code/pull/28459
#   https://github.com/pingdotgg/t3code/pull/16546
#   https://github.com/pingdotgg/t3code/pull/23479
#   https://github.com/pingdotgg/t3code/pull/24619

Feature: Choosing the model, effort, permissions and workspace for a turn
  Before sending, the user decides which model runs the turn, how hard it
  thinks, what it may do without asking, and where it works. Changes apply to
  the next turn and are remembered for the thread.

  Background:
    Given a project with an open thread on Codex

  @desktop @tui
  Scenario: The user switches the model for the next turn
    When the user chooses the model "gpt-5-codex"
    Then the next turn runs on "gpt-5-codex"

  @desktop @tui
  Scenario: Models from unavailable providers cannot be chosen
    Given the Cursor provider is not installed
    When the user looks through the models
    Then Cursor's models cannot be chosen

  @desktop
  Scenario: Models are grouped by provider
    Given Claude and a second Codex instance "Codex Work" are enabled
    When the user looks through the models
    Then Codex, "Codex Work" and Claude each list only their own models
    And a provider that is turned off in settings is not listed

  # Upstream #25511: a second instance showed the default instance's draft model, whose slug its
  # own catalog lacks, so its effort control vanished and sending asked for a model it had disabled.
  # The TUI's picker chooses an instance and its model together, so it cannot switch only the instance.
  # So this is not for a terminal (#1343, #2532).
  @desktop @mobile @backlog-mobile
  Scenario: A second instance with no draft model of its own uses its own default
    Given the draft picked "Kimi K3.1 Pro" on the default OpenCode instance
    When the user switches the draft to a second OpenCode instance "Kimi" without picking a model
    Then the composer shows "Kimi"'s own default model with its effort choices
    And sending asks "Kimi" only for a model in its own catalog

  @desktop
  Scenario: The chosen model is shown with its provider
    When the user chooses the model "gpt-5-codex"
    Then the composer shows "gpt-5-codex" marked as a Codex model

  # Upstream #24205: the model button repeated what the provider icon says ("Claude Opus 5.5" beside
  # the Claude icon), and aggregator catalogs added a vendor ("NVIDIA: Nemotron 3 Super").
  # The TUI's model control reads the short name and its picker the full one, but it has no tooltips.
  # So this is not for a terminal (#1343, #2532).
  @desktop @mobile
  Scenario Outline: The model button shows the name the user would say
    When the user chooses the <provider> model "<full>"
    Then the model button reads "<short>"
    And the full name "<full>" is shown in its tooltip and in the model picker

    Examples:
      | provider | full                     | short            |
      | Claude   | Claude Opus 5.5          | Opus 5.5         |
      | Codex    | GPT-5.5                  | GPT-5.5          |
      | OpenCode | NVIDIA: Nemotron 3 Super | Nemotron 3 Super |

  # New models keep landing behind the same alias, so "Opus" alone does not say which version
  # runs. Claude Code names it (providers/claude.feature); the other providers' slugs name
  # their model already, or report nothing an alias resolves to.
  @shared
  Scenario: The model picker says which version an alias runs
    Given Claude offers "Opus" as an alias that runs "claude-opus-5-5"
    And Claude offers "Sonnet 4.6" by its own id
    When the user opens the model picker
    Then "Opus" is listed as running "claude-opus-5-5"
    And "Sonnet 4.6" is listed without another version

  # A bare version keeps its family prefix ("GPT-5.5" above): "5.5" alone would not say which
  # family it belongs to. Upstream #24205's own modelShortName test pins this; an earlier row
  # here said "5.5", which upstream never did.

  # Upstream #24205
  @shared @priority-low
  Scenario: A short name the model manifest gives wins over the worked-out one
    Given the model manifest names "Claude Opus 5.5" "Opus" for short
    When the user chooses "Claude Opus 5.5"
    Then the model button reads "Opus"

  @desktop
  Scenario Outline: Searching the models matches provider and model names
    Given Claude is enabled
    When the user searches the models for "<query>"
    Then "<found>" is listed
    And "<missing>" is not listed

    Examples:
      | query  | found       | missing     |
      | opus   | opus        | gpt-5-codex |
      | claude | sonnet      | gpt-5-codex |
      | codex  | gpt-5-codex | opus        |

  @desktop @priority-low
  Scenario: Search results keep the provider's newest-first order
    Given Claude lists "Opus 5.5", "Opus 5", "Opus 4.8" and "Opus 4.5" in that order
    When the user searches the models for "opus"
    Then the models are listed as "Opus 5.5", "Opus 5", "Opus 4.8" and "Opus 4.5"
    And a shorter name is not listed ahead of a newer model

  @desktop
  Scenario: A model that cannot be used says why and cannot be chosen
    Given the model "gpt-5.5" cannot be used because "Start a new thread to use this model."
    When the user looks through the models
    Then "gpt-5.5" shows "Start a new thread to use this model."
    And "gpt-5.5" cannot be chosen

  @desktop
  Scenario: Unavailable providers stay listed with the reason
    Given the Cursor provider is not installed
    When the user looks through the models
    Then Cursor is listed with the reason it is unavailable
    And Cursor's models cannot be chosen

  @desktop
  Scenario: The user chooses a model with the keyboard
    When the user opens the model picker
    And the user moves to the next model and confirms it
    Then the next turn runs on that model

  @desktop
  Scenario: The user moves between providers with the keyboard
    Given Claude is enabled
    When the user opens the model picker
    And the user moves to the next provider
    Then Claude's models are listed

  @desktop
  Scenario: The user jumps to a model by its number
    When the user opens the model picker
    And the user presses the shortcut for the second model
    Then the next turn runs on the second model listed

  # Upstream #31590: a model its provider reported twice left blank rows and gaps in the number shortcuts.
  @shared @backlog @priority-low
  Scenario: A model its provider reports twice is listed once
    Given a provider reports the models "alpha", "beta", "gamma", "gamma" and "delta"
    When the user opens the model picker
    Then "gamma" is listed once and no row is blank
    And the number shortcuts count the rows shown, without gaps

  @desktop
  Scenario: The model picker shortcut opens and closes the model picker
    When the user presses the model picker shortcut
    Then the model picker is open
    When the user presses the model picker shortcut again
    Then the model picker is closed

  @desktop @tui
  Scenario Outline: The user sets the reasoning effort for the next turn
    When the user sets the effort to <effort>
    Then the next turn runs with <effort> effort

    Examples:
      | effort |
      | low    |
      | medium |
      | high   |

  @mc @desktop @tui
  Scenario Outline: The user sets what the agent may do without asking
    When the user sets the permissions to <mode>
    Then the next turn runs in <mode>

    Examples:
      | mode                 |
      | Supervised           |
      | Auto-accept edits    |
      | Auto                 |
      | Full access          |

  @mc @tui
  Scenario: Planning and building can be toggled for the next turn
    Given the thread is building
    When the user toggles to planning
    Then the next turn plans instead of making changes
    When the user toggles back
    Then the next turn builds again

  # Upstream #21406: the phone hid Ultrathink and Ultracode.
  # Upstream #28044: replaced by "Ultrathink is typed, not picked"; the effort choices leave it out.
  @dropped @desktop @mobile
  Scenario: Ultrathink prefixes the prompt
    Given the thread runs on Claude
    When the user turns on Ultrathink and sends "design the cache"
    Then the agent receives "Ultrathink: design the cache"

  # Legacy: packages/shared/src/model.ts (applyClaudePromptEffortPrefix)
  @mc @priority-high
  Scenario Outline: Ultrathink is left off a message it would break
    Given the thread runs on Claude with Ultrathink turned on
    When the user sends "<message>"
    Then the agent receives "<received>"

    Examples:
      | message                  | received                 |
      | /review the cache        | /review the cache        |
      | /plugin:skill            | /plugin:skill            |
      | Ultrathink: the cache    | Ultrathink: the cache    |
      | /home/sam/app.ts is odd  | Ultrathink: /home/sam/app.ts is odd |

  # What the composer shows is what runs. Every change to a thread's model, provider,
  # runtime or interaction mode moves its selection revision; a send carries the
  # revision its pick was made against, and the MC refuses it once that has moved on.
  @mc @priority-high
  Scenario: A send picked against a selection that has since changed is refused
    Given another client has moved the thread to "gpt-5.5"
    When the user sends a message picked on "gpt-5.4" against the selection they saw
    Then the send is refused as stale, naming "gpt-5.5"
    And the thread still runs on "gpt-5.5"

  @mc @priority-high
  Scenario: A send that picks nothing keeps a model chosen elsewhere
    Given another client has moved the thread to "gpt-5.5"
    When the user sends a message that picks nothing
    Then its turn runs on "gpt-5.5"

  @mc @priority-high
  Scenario: A message that names another model on the same account changes the thread's model
    When the user sends a message that names "gpt-5.5"
    Then its turn runs on "gpt-5.5"
    And the thread runs on "gpt-5.5" at selection revision 1

  @mc
  Scenario: A queued message's pick gives way to a later change
    Given the agent is working
    And the user has queued a message that names "gpt-5.4"
    When another client moves the thread to "gpt-5.5"
    And the agent finishes its turn
    Then the queued message runs on "gpt-5.5"

  @mc
  Scenario: A change to what a thread runs on answers with the revision it made
    When a client switches the thread to planning
    Then the reply names selection revision 1
    When a client switches the thread to planning
    Then the reply names no selection revision

  @mc
  Scenario: A thread created without a model names the one it runs on
    Given new threads default to "gpt-5.5"
    When a client creates a thread without naming a model or permissions
    Then the new thread is recorded as running "gpt-5.5" in full access

  @mc
  Scenario: A project tells clients what a new thread there runs on
    When new threads default to "gpt-5.5"
    Then the project's sidebar row says a new thread there runs "gpt-5.5" in full access

  @desktop @mobile
  Scenario: Favourite models are listed first and can be unfavourited
    When the user marks "claude-opus" as a favourite
    Then "claude-opus" is listed among the favourites
    When the user removes it from the favourites
    Then it is no longer listed among the favourites

  @desktop @mobile @backlog-mobile @priority-high
  Scenario: Favourite, hidden and ordered models are remembered on the device
    When the user favourites one model, hides another and moves a third up
    Then the model picker on this device reflects those choices
    And other devices keep their own choices

  @desktop @mobile @backlog-mobile @priority-high
  Scenario: A hidden model can be shown again
    Given the user hid the model "Haiku"
    When the user shows "Haiku" in the picker again
    Then "Haiku" is offered in the model picker

  # Upstream #14961: the model picker offers every saved custom model, not just the first 32
  @shared
  Scenario: Every saved custom model is offered
    Given the user has saved 40 custom models for Codex
    When the user opens the model picker
    Then all 40 custom models are offered
    And a thread set to the 40th custom model shows that model as chosen

  @desktop @mobile @priority-high
  Scenario: A started thread can move to another provider
    Given the thread has already run a turn on Codex
    When the user chooses the model "claude-opus"
    Then the next turn moves the thread to Claude before it runs on "claude-opus"

  # Upstream #20886: a model picked earlier in a draft kept overriding a change made elsewhere.
  @shared @mobile
  Scenario: A draft follows a model change made on another client
    Given the user picked "gpt-5" in the draft of a thread on this client
    And then changed the thread to "claude-opus" on another client
    When the user returns to the thread here
    Then the draft is on "claude-opus"
    But an unsent pick in another thread's draft is kept

  # What the composer shows is what runs: a pick is made against what the thread ran then
  # (its selection revision), and the newest deliberate choice wins.
  @shared @priority-high
  Scenario: A send picked against a selection that moved elsewhere is refused
    Given a thread runs on "gpt-5" here
    And the user picked "gpt-5-codex" for its next turn
    And another client has moved the thread to "claude-opus", which this client has not heard yet
    When the user sends "Ship it"
    Then nothing is sent on the user's behalf and "Ship it" stays in the prompt
    And the user is told "This thread moved to Opus on Claude elsewhere. Check it and send again."
    And the composer shows "claude-opus" once the change arrives

  @shared @priority-high
  Scenario: A send with no pick keeps a change made on another client
    Given a thread runs on "gpt-5" here
    And another client has moved the thread to "claude-opus", which this client has not heard yet
    When the user sends "Carry on" without picking a model
    Then the message names no model, so the turn runs on "claude-opus"

  # An MC that keeps no selection revision takes a message's model into the thread only on a
  # steer or a provider switch, so the client makes the pick the thread's before it sends.
  @shared @priority-high
  Scenario: A pick reaches the thread on an MC that keeps no selection revision
    Given a thread runs on "gpt-5" on an MC that keeps no selection revision
    And the user picked "gpt-5-codex" for its next turn
    When the user sends "Ship it"
    Then the thread is set to "gpt-5-codex" before the message goes with that pick
    And the composer shows "gpt-5-codex", the thread's own now
    But a change made on another client after it replaces the pick

  @shared
  Scenario: The user's own access change keeps their unsent pick
    Given a thread runs on "gpt-5" here
    And the user picked "gpt-5-codex" for its next turn
    When the user changes the thread's access to Supervised
    Then the composer still shows "gpt-5-codex"
    But a change made on another client after it replaces the pick

  # An MC that keeps a selection revision names, in its reply, the one an own change moved
  # the thread to; a reply naming none moved nothing. Each thread is judged by its own MC, so
  # what one machine of a cluster answers says nothing about another's threads.
  @shared
  Scenario: In a cluster, each machine's answers decide only its own threads' picks
    Given one thread is on an MC that keeps no selection revision and another on one that does
    And the user changed the first thread's access to Supervised
    And the user picked "gpt-5-codex" for the second thread's next turn
    When the second thread's MC answers an access change to it without moving the thread
    Then the composer still shows "gpt-5-codex"
    But a change made on another client to the second thread replaces the pick

  @shared @priority-high
  Scenario: A thread whose account is off keeps it rather than move to another
    Given a thread runs on "gpt-5" on the account "Codex Personal"
    And "Codex Personal" is turned off and the account "Codex Work" is ready
    When the user opens the thread
    Then the composer shows "gpt-5" on "Codex Personal", which cannot run a turn now
    And a message is not sent until the user picks a model

  # The desktop and phone take the model of the thread they show into a new thread unless the
  # project sets one of its own, so the open thread's model wins over the project row's (#1525).
  @shared @priority-high
  Scenario: A new thread on another machine shows that machine's defaults
    Given this machine starts new threads on "gpt-5" with full access
    And the project's machine starts new threads there on "claude-opus" with Supervised access
    When the user starts a new thread in the project
    Then the draft is on "claude-opus" with Supervised access

  @desktop @tui @mobile @backlog-mobile @priority-high
  Scenario: The last model used with each provider is remembered
    Given the user last used "gpt-5" with Codex
    When the user starts a new thread on Codex
    Then "gpt-5" is chosen
    But a model set for the project takes precedence

  @desktop @tui @mobile @priority-high
  Scenario: New threads start with the default permissions
    Given the default permissions for new threads are Supervised
    When the user starts a new thread
    Then the thread runs in Supervised
    But a project that overrides the default uses its own permissions

  @desktop
  Scenario: The user chooses which environment runs a new thread
    Given two environments are connected
    When the user starts a new thread on the second environment
    Then the thread is created in the second environment

  @desktop
  Scenario: The user chooses to work in the current checkout or a new worktree
    Given the project is a Git repository
    When the user chooses to work in a new worktree from branch "main"
    Then the first turn works in a new worktree based on "main"

  # Upstream #27114: at the default chat width a project on several machines showed only the
  # machine's name, with the checkout or worktree choice hidden in its menu.
  @desktop @priority-low
  Scenario: At the default chat width the machine, workspace and branch each have their own control
    Given the project can run on more than one machine
    When the user starts a new thread at the default chat width
    Then the composer shows the machine, whether it works locally or in a new worktree, and the branch as separate controls
    And only a phone-width composer folds the machine and workspace into one control

  # Upstream #21404: the phone could inherit new-worktree mode for a plain folder and then
  # refuse to start on a branch that cannot exist. The TUI half is #1345.
  @shared
  Scenario: A project that is not a Git repository starts its thread in its folder
    Given the project is a plain folder with no Git repository
    And the last thread was started in a new worktree, or a saved draft asked for one
    When the user starts a new thread in the project
    Then the thread works in the project's folder
    And no branch or worktree can be chosen

  @desktop
  Scenario: A branch that does not exist is created when chosen
    Given the project has no branch "feature/cache"
    When the user searches for "feature/cache" and confirms it
    Then the thread works on a new branch "feature/cache"

  # From origin, a checkout on no branch still has origin's default branch as its base.
  @desktop
  Scenario: New worktree mode needs a base branch before sending
    Given "Start new worktrees from origin" is off in the settings
    And the user chose to work in a new worktree
    And no base branch is chosen
    When the user tries to send the first message
    Then the user is asked to select a base branch

  # Upstream #37041: the draft showed "main" as its base once the clone finished, yet sending still
  # asked for a base branch.
  @desktop @mobile @backlog
  Scenario: A draft opened during a clone takes its base branch when the clone finishes
    Given the user opened a new thread in new worktree mode while its repository was still being cloned
    When the clone checks out "main"
    Then the draft's base is the remote's "main" without the user choosing it
    And sending starts a worktree from it

  # Upstream #37392: with new worktrees as the default, a thread without a project could not be sent at all.
  @backlog @desktop @priority-high
  Scenario: A thread without a project needs no base branch
    Given new threads start in a new worktree by default
    And the folder for threads without a project is a Git repository with no commits
    When the user starts a thread without a project and sends "hello"
    Then "hello" is sent and the agent works in that folder
    And the user is not asked to select a base branch

  # Upstream #13590: a thread whose worktree is still being checked out is in worktree mode.
  @desktop
  Scenario: A thread still preparing its worktree says "New worktree" until checkout finishes
    Given the user started a thread in a new worktree
    And the worktree is still being checked out
    Then the workspace label reads "New worktree"
    When the checkout finishes
    Then the workspace label reads "Worktree"

  # Upstream #13555: the collapsed bar's labels must not flip while the user scrolls.
  # Upstream #25869: dropped with the collapsing composer.
  @desktop @dropped
  Scenario: The collapsed composer bar keeps its labels steady while the user scrolls
    Given the user has collapsed the composer bar on a thread with a long branch name
    When the user scrolls the thread
    Then the bar keeps the same labels and does not switch between labels and icons

  @desktop
  Scenario: A new thread can run on a machine that has other projects
    Given "laptop" has the project "shop" and the connected machine "server" has only "scratch"
    And the user has typed a prompt for a new thread in "shop"
    When the user chooses "server · scratch" as the machine the thread runs on
    Then the new thread is in "scratch" on "server"
    And the prompt is still there

  # Upstream #22242: reverted #15636, which listed every checkout as its own row; checkouts of
  # one repository are grouped as one project again.
  @desktop
  Scenario: Checkouts of one repository are one project in the new-thread picker
    Given "shop" has checkouts on "laptop" and "server"
    When the user opens the project picker for a new thread
    Then "shop" is listed once
    And both machines are offered under it

  # "Auto balance" is the machine choice of a draft no machine is tied to while balancing is on:
  # the MC places it when its first message is sent (settings/load-balancing.feature).
  @desktop
  Scenario: The user lets a new thread's machine be picked automatically
    Given the project exists on two connected machines and load balancing is on
    When the user chooses "Auto balance" as the machine a new thread runs on
    Then the thread starts on the machine with the most room when the first message is sent

  # Dropped: the MC picks the machine when the first message is sent
  # (settings/load-balancing.feature, "The MC chooses, not the client"), so the composer has no
  # checking, failing or "no room" state to show before the send (#1344).
  @dropped @desktop @priority-low
  Scenario: Auto balance says when it cannot check the machines
    Given the user chose "Auto balance" for a new thread
    When checking the machines' free resources fails
    Then the picker shows "Auto balance unavailable"

  @desktop @priority-low
  Scenario: The user takes a new thread off Auto balance
    Given the user chose "Auto balance" for a new thread
    When the user chooses the machine "laptop" instead
    And the user sends the first message
    Then the thread starts on "laptop"

  # Dropped: the MC picks the machine when the first message is sent
  # (settings/load-balancing.feature, "The MC chooses, not the client"), so the composer has no
  # checking, failing or "no room" state to show before the send (#1344).
  @dropped @desktop @priority-low
  Scenario: Auto balance says it is checking until a machine is picked
    Given the user chose "Auto balance" for a new thread
    When the machines' free resources are still being checked
    Then the picker shows "Checking machines…"

  # Dropped: the MC picks the machine when the first message is sent
  # (settings/load-balancing.feature, "The MC chooses, not the client"), so the composer has no
  # checking, failing or "no room" state to show before the send (#1344).
  @dropped @desktop
  Scenario Outline: A first message waits for Auto balance to pick a machine
    Given the user chose "Auto balance" for a new thread
    And <situation>
    When the user sends the first message
    Then the user is told "<notice>" and that a machine can be chosen in the composer
    And nothing is sent and the draft stays

    Examples:
      | situation                               | notice                       |
      | the machines are still being checked    | Checking machine resources   |
      | no machine has room for another thread  | Choose a machine to continue |

  @desktop @priority-low
  Scenario: Auto balance is refused while the draft has attachments
    Given the draft of a new thread has an attached file
    When the user chooses "Auto balance" as the machine the thread runs on
    Then the user is told "Keep attachments on this machine" and to remove them first
    And the thread still runs on the machine it was on

  @desktop @priority-low
  Scenario Outline: A machine is named the way its owner would know it
    Given the machine is <machine> and its own name is "<own>" and the user named it "<saved>"
    When the user opens the choice of machine for a new thread
    Then the machine reads "<label>"

    Examples:
      | machine             | own      | saved     | label       |
      | the one being used  | laptop   | Work Mac  | laptop      |
      | the one being used  | local    | Work Mac  | Work Mac    |
      | the one being used  |          |           | This device |
      | another one         | server   | Rack      | server      |
      | another one         |          | Rack      | Rack        |

  @desktop @priority-low
  Scenario: The only connected machine is still shown when it is a remote one
    Given the project runs on a remote machine "server" and no other machine is connected
    When the user looks at a new thread's composer
    Then the machine "server" is shown
    And it cannot be changed, because "The project is on no other machine."

  # Upstream #19900: a started thread offered other machines, and picking one did nothing.
  @desktop @priority-low
  Scenario: A started thread names its machine without offering others
    Given a thread has started on the machine "server" in a project on several machines
    When the user looks at the thread's composer
    Then the machine "server" is shown
    And no other machine is offered, by the menu or by the machine shortcut
    And it cannot be changed, because "Chosen when a thread starts."

  @desktop @priority-low
  Scenario: The machine is left out when it is the only one and it is this one
    Given the project runs on the machine being used and no other machine is connected
    When the user looks at a new thread's composer
    Then no machine is shown

  # In a cluster every thread says which machine it runs on, even one whose project no other
  # machine has.
  @desktop
  Scenario: In a cluster a thread names its machine
    Given a thread has started on the machine "laptop" and the connected machine "server" has none of its projects
    When the user looks at the thread's composer
    Then the machine "laptop" is shown
    And it cannot be changed

  # Dropped: the MC picks the machine when the first message is sent, so the composer does not
  # follow the balanced machines or their updates before the send (#1344).
  @dropped @desktop @priority-low
  Scenario Outline: Updates for every balanced machine are gathered in one notice
    Given the user chose "Auto balance" for a new thread
    And <state>
    When the user looks at the composer
    Then one notice reads "<notice>"
    And opening it lists each machine and its update

    Examples:
      | state                                      | notice                            |
      | "laptop" and "server" both have an update  | Update available for 2 machines   |
      | "server" is updating                       | Updating 1 machine                |
      | the update of "server" failed              | Could not update 1 machine        |

  @desktop
  Scenario: The model picker opens on the favourites when there are any
    Given the user has marked "claude-opus" as a favourite
    When the user opens the model picker
    Then the favourites are listed first, each under its own provider's name
    But in a thread that has already run a turn the picker opens on the thread's provider

  # Upstream #28076: the folded "Legacy models" section became a "Show more" row, so this is
  # replaced by "A provider's older models are shown in place from the end of the list".
  @dropped @desktop
  Scenario: A provider's older models are folded away until asked for
    Given Codex lists two current models and three it calls legacy
    When the user looks through Codex's models
    Then the two current models are listed above "Legacy models" marked "3 models"
    When the user opens "Legacy models"
    Then the three older models are listed
    And the section is already open when the thread runs on one of them

  # Upstream #11933: a favourited legacy model was hidden in the folded "Legacy models" section.
  @desktop
  Scenario: A favourite older model is listed outside the folded section
    Given Codex lists the legacy model "gpt-4.1" and the user marked it as a favourite
    When the user looks through Codex's models
    Then "gpt-4.1" is listed above Codex's current models without choosing "Show more"
    When the user removes it from the favourites
    Then "gpt-4.1" is back among the older models behind "Show more"

  @desktop
  Scenario: Searching the models finds a provider's older models too
    Given Codex lists the legacy model "gpt-4.1"
    When the user searches the models for "4.1"
    Then "gpt-4.1" is listed without choosing "Show more"

  @desktop
  Scenario: A search that matches no model says so
    When the user searches the models for "zzz"
    Then the user is told "No models found"

  # Upstream #23493: Enter or Escape that confirmed or cancelled input-method text closed the picker.
  @desktop
  Scenario: Confirming input-method text in the model search keeps the picker open
    Given the user is searching the models with a Japanese input method
    When the user presses Enter to confirm the composed text, or Escape to cancel it
    Then the picker stays open with the search text as the input method left it
    But Enter outside composition still chooses the highlighted model, and Escape closes the picker

  @desktop
  Scenario: A model the provider has just added is marked as new
    Given Codex reports "gpt-6" as a new model
    When the user looks through Codex's models
    Then "gpt-6" is marked as new

  # Upstream #25609: the new mark comes from the model's release date and lasts seven days.
  # The MC derives the mark for the providers whose models come from the model manifest.
  @mc @desktop @backlog-desktop
  Scenario Outline: A model is marked new for seven days after its release
    Given "gpt-6" was released <age> in the model manifest
    When the user looks through the manifest's models
    Then "gpt-6" <mark>

    Examples:
      | age               | mark                  |
      | six days ago      | is marked as new      |
      | eight days ago    | is not marked as new  |

  # A model whose provider gives no release date, as Codex does, gets no mark (#1335).
  @mc @desktop @backlog-desktop
  Scenario: A model with no release date is not marked as new
    Given "gpt-6" has no release date in the model manifest
    When the user looks through the manifest's models
    Then "gpt-6" is not marked as new

  @desktop @priority-high
  Scenario Outline: A provider that cannot be used says why in the model picker
    Given the provider instance "Codex Work" <state>
    When the user rests on "Codex Work" in the model picker
    Then the user reads "<reason>"

    Examples:
      | state                                         | reason                                   |
      | is turned off in settings                     | Codex Work — Disabled in settings.       |
      | failed its check with "codex not found"       | Codex Work — Unavailable. codex not found |
      | reports the warning "Signed out"              | Codex Work — Limited. Signed out         |
      | has not finished its check                    | Codex Work — Not ready.                  |

  @desktop
  Scenario: A provider that needs setting up offers its setup from the model picker
    Given Cursor is not installed and HAL-C2 can install it
    When the user looks through Cursor's models
    Then the picker says why Cursor cannot be used and offers "Open provider setup"
    When the user chooses it
    Then the picker closes and the setup for Cursor opens

  # Every provider on the MC takes a handoff (features/mc/orchestration/provider-handoff.feature),
  # so no started thread is held to its provider.
  @dropped @desktop
  Scenario: Another provider says why it cannot be chosen once the thread has started
    Given Claude is enabled
    And the thread has already run a turn on Codex
    When the user rests on Claude in the model picker
    Then the user reads "Claude is unavailable in this thread. Start a new thread to switch providers."

  @desktop @priority-high
  Scenario: The model cannot be changed while a message is on its way
    Given the user has sent a message the MC has not taken yet
    Then the model picker cannot be opened
    And it can be opened again once the MC takes the message

  @desktop @priority-low
  Scenario: The model picker waits for the provider list before it can be used
    Given the environment has not yet reported its providers
    Then the composer shows the thread's model and the model picker cannot be opened
    When the providers arrive
    Then the model picker can be opened

  @desktop @priority-high
  Scenario Outline: A composer with no usable provider says so in place of the model
    Given no provider can run a turn
    And <setup>
    When the user looks at the composer
    Then the composer shows "<shown>" where the model would be
    And no message can be sent

    Examples:
      | setup                                   | shown                  |
      | one of the providers can be set up      | Open provider settings |
      | none of the providers can be set up     | No provider available  |

  @desktop @priority-high
  Scenario: A saved model its provider no longer lists is kept and marked unavailable
    Given the thread runs on OpenCode with the model "kimi-k2"
    And OpenCode no longer lists "kimi-k2"
    When the user looks at the composer
    Then the model reads "kimi-k2 (Unavailable)"
    And the thread's model is not changed to another one

  # Upstream #37528: the next message went out on the default model when Pi or an ACP agent left the chosen one out for a moment.
  @backlog @desktop @priority-high
  Scenario Outline: A model missing from <provider>'s list for a moment is still the one that runs
    Given the thread runs on <provider> with a model and high effort the user chose
    And <provider>'s latest list leaves that model out
    When the user sends a message
    Then the message asks for the chosen model with high effort, not the default one
    And once the model is listed again it is no longer marked unavailable

    @plugin-pi
    Examples:
      | provider |
      | Pi       |

    @plugin-acp-registry
    Examples:
      | provider     |
      | an ACP agent |

  @backlog @desktop @priority-low
  Scenario: Several models are chosen for a new thread with Shift
    Given the project is a Git repository
    And the user is starting a new thread with "gpt-5-codex" chosen
    When the user chooses "opus" and "sonnet" with Shift held
    Then the composer names its models as "gpt-5-codex, opus, 1 more"
    When the user chooses "opus" and "sonnet" with Shift held again
    Then only "gpt-5-codex" is chosen and the thread starts on it alone

  # Upstream #23448: registry agents lost their own logos once several models were chosen.
  @backlog @desktop @priority-low @plugin-acp-registry
  Scenario: Several registry agents chosen together keep their own logos
    Given the user is starting a new thread with a model of the registry agent "Goose" chosen
    When the user chooses a model of the registry agent "Amp" with Shift held
    Then the composer shows the logos of "Goose" and "Amp"

  @backlog @desktop @priority-low
  Scenario: Choosing a model without Shift goes back to one model
    Given the user has chosen "gpt-5-codex" and "opus" for a new thread
    When the user chooses "sonnet"
    Then only "sonnet" is chosen

  @backlog @desktop @priority-low
  Scenario: A thread that has started takes one model only
    Given the thread has already run a turn on Codex
    When the user chooses a model with Shift held
    Then that model replaces the thread's model
    And no second model is chosen

  @desktop @priority-high
  Scenario: Planning and building are toggled on the desktop only when plan mode is on
    Given the plan mode setting is on
    Then the composer offers to switch between "Build" and "Plan"
    When the user turns the plan mode setting off
    Then the composer offers no such switch
    And the next turn builds

  @desktop @priority-high
  Scenario: Only the permissions the provider supports are offered
    Given the thread's provider supports only Supervised and Full access
    When the user opens the permissions
    Then only Supervised and Full access are offered, each with a line saying what it allows

  @desktop @priority-high
  Scenario: A thread whose saved permissions its provider no longer offers is shown as Supervised
    Given the thread was saved with Auto-accept edits
    And its provider now supports only Supervised and Full access
    When the user looks at the composer
    Then the permissions read "Supervised"
    And the thread's saved permissions are unchanged until the user chooses
    And the next turn runs in Supervised

  # Upstream #21406: the phone sums the options up too, beside both model controls.
  @backlog @desktop @mobile
  Scenario Outline: The model's options are summed up beside the model
    Given the thread runs on a model with <options>
    Then the composer sums the model's options up as "<summary>"

    Examples:
      | options                                  | summary             |
      | high effort and thinking on              | High · Thinking On  |
      | high effort and fast mode on             | High                |
      | fast mode on and nothing else to set     | Fast                |
      | fast mode off and nothing else to set    | Normal              |

  # Upstream #25869: the composer names the effort as a word after the model, such as
  # "Opus 5.5 Extra High", and a bolt after it when Fast is on. Settings › Appearance ›
  # Effort display shows the level as rising bars instead; Max, Ultracode and Ultrathink stay words.
  @shared @backlog-mobile
  Scenario Outline: The composer names the model's effort as the user chose to see it
    Given the thread runs on "Opus 5.5" with <effort> effort
    And the effort display is set to "<display>"
    When the user looks at the composer
    Then the model reads "Opus 5.5" followed by <shown>

    Examples:
      | effort     | display | shown                     |
      | Extra High | Word    | "Extra High"              |
      | Extra High | Bars    | four bars                 |
      | Low        | Bars    | one bar                   |
      | Max        | Bars    | "Max"                     |

  # Upstream #38684: Default drew as one bar, as Low does, and every real level sat a bar too high.
  @shared @backlog @priority-low
  Scenario Outline: An effort left to the provider is named, not drawn as its lowest level
    Given the thread's model offers Default, Low, Medium, High and Extra High effort
    And the effort display is set to "Bars"
    When the user picks <effort> effort
    Then the composer shows <shown> after the model

    Examples:
      | effort  | shown              |
      | Default | "Default"          |
      | Low     | one bar of four    |

  # Upstream #25869: the composer names the permissions only when they are not the user's
  # default; they change from the effort menu or the permissions key. HAL-C2 departs from
  # upstream here: a started thread always names its permissions, because switching a
  # thread back to the default left no sign that the switch happened.
  @shared @priority-high
  Scenario: A started thread always names its permissions
    Given the default permissions are Supervised
    And the open thread runs in Supervised
    When the user looks at the composer
    Then the composer names "Supervised" beside the model
    When the user sets the thread's permissions to Full access from the effort menu
    Then the composer names "Full access" beside the model
    When the user sets the thread's permissions to Supervised from the effort menu
    Then the composer names "Supervised" beside the model

  # The composer showed the permissions picked before the app last quit, over what the thread
  # was given since on another device: a pick waits only for the MC to take it.
  @desktop @priority-high
  Scenario: Permissions picked as the app quit give way to what the thread runs in
    Given the open thread runs in Full access
    And the MC holds its answers
    When the user sets the thread's permissions to Supervised from the effort menu
    And the app quits before the MC answers and starts again on the thread
    And another device gives the thread Full access
    Then the model control's permissions read "Full access"
    And the composer names "Full access" beside the model

  # The phone's system back steps out of the model control's permissions menu
  # before it leaves the control (MobileShell.stepBack).
  @mobile
  Scenario: The phone's back leaves the permissions menu before the model control
    When the user opens the permissions in the model control
    And the user presses the system's back
    Then the permissions menu closes and the model control stays open
    When the user presses the system's back
    Then the model control closes

  # Upstream #25869: a new thread always says which permissions its first message will use,
  # and choosing them there opens the permissions as the permissions key does.
  # Upstream #30275: choosing them opens the permissions menu directly, not the model list first.
  @shared @priority-high
  Scenario: A new thread says which permissions its first message uses
    Given the default permissions are Full access
    When the user starts a new thread
    Then the draft says it will run in "Full access"
    When the user chooses the permissions it names
    Then the user can pick other permissions for the thread

  # Choosing them hands the keyboard back to the prompt: the next keys typed write the prompt,
  # not choose other permissions.
  # Not for a terminal: the TUI's permissions are a modal picker, whose filter takes what is typed
  # (#2532).
  @desktop @mobile
  Scenario: Typing after choosing a new thread's permissions writes the prompt
    Given the default permissions are Full access
    When the user starts a new thread
    And the user chooses the permissions it names
    Then the user can pick other permissions for the thread
    When the user types F
    Then the draft says it will run in "Supervised"
    And the prompt reads "F"

  # Upstream #28057: the model and its effort were two touching targets that read as one label;
  # now one control opens the model list with the chosen model's efforts beside it.
  # Not for a terminal: the TUI has a model picker and an effort picker, not one control (#2532).
  @desktop @mobile @backlog-mobile
  Scenario: One control chooses the model and then its effort
    When the user opens the model control in the composer
    Then the models are listed with the chosen model's efforts beside them, and speed and permissions below
    When the user picks a model that has efforts
    Then the picker stays open on that model's current effort
    And picking a model without efforts chooses it at once

  # Upstream #28057: the effort and permissions keys open the same control at their part.
  @desktop @priority-low
  Scenario Outline: A key opens the model control at its part
    When the user presses <keys> while typing in the composer
    Then the model control opens on <part>
    And pressing it while the control is open moves there

    Examples:
      | keys        | part                   |
      | mod+shift+e | the current effort     |
      | mod+shift+a | the permissions        |

  # Upstream #28076: picks kept closing the picker at odd times; a pick now leaves it open.
  # Not for a terminal: the TUI has a model picker and an effort picker, not one control (#2532).
  @desktop @mobile @backlog-mobile @priority-low
  Scenario: The model control stays open until the user leaves it
    Given the user opened the model control
    When the user picks an effort, turns fast mode on or changes the permissions
    Then the control stays open with the focus in it
    And Escape or a click outside closes it

  # Upstream #28076: "Legacy models" became a "Show more" row at the end of the list. Replaces
  # "A provider's older models are folded away until asked for".
  @shared @priority-low
  Scenario: A provider's older models are shown in place from the end of the list
    Given Codex lists two current models and three it calls legacy
    When the user chooses "Show more" at the end of Codex's models
    Then the three older models are listed in place and the row reads "Show less"
    And the list scrolls inside the picker

  # Upstream #28409: an agent's own options stretched the control and its effort column.
  @shared @backlog-mobile @backlog-tui
  Scenario: An agent's own options do not crowd the model control
    Given an ACP agent offers a long model name, a session mode, auto-approve and its own thinking levels
    When the user opens the model control
    Then the agent's thinking levels are the efforts, shown as rising bars
    And each other option is one row naming its value, opening its choices beside it, and an on or off option is a switch
    And the composer names only the model, cut short when long, with its effort, fast mode and context window
    And the picker keeps one height while the user moves between providers

  # Upstream #28409: Grok listed its levels from strongest to weakest.
  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: Grok's efforts are listed from lowest to highest
    Given Grok advertises a model's efforts from the strongest to the weakest
    When the user opens the model control on a Grok model
    Then its efforts run from the lowest to the highest

  # Upstream #28044: Ultrathink is a word in the prompt, not a setting, so the effort choices
  # leave it out. Replaces turning on Ultrathink above.
  @shared @backlog-mobile @priority-low
  Scenario: Ultrathink is typed, not picked
    Given the thread runs on Claude
    When the user opens the effort choices or steps the effort
    Then Ultrathink is not offered
    When the user types "Ultrathink: design the cache" and sends it
    Then the effort reads "Ultrathink" and the turn runs at Ultrathink

  @backlog @desktop
  Scenario: Fast mode is marked beside the model's other options
    Given the thread runs on a model set to high effort with fast mode on
    Then the summary of the model's options is marked as fast mode on

  @desktop
  Scenario: Each option's default is marked
    When the user opens the model's options
    Then the provider's default effort is marked "Default"

  @desktop @priority-low
  Scenario: Choosing another effort takes Ultrathink off the prompt
    Given the thread runs on Claude
    And the user has typed "Ultrathink: design the cache"
    When the user sets the effort to high
    Then the draft reads "design the cache" without "Ultrathink:"
    And the next turn runs with high effort

  @desktop @priority-low
  Scenario: A prompt that says ultrathink in its own words fixes the effort
    Given the thread runs on Claude
    And the user has typed "please ultrathink about the cache"
    When the user opens the model's options
    Then the effort reads "Ultrathink" and cannot be changed
    And the user is told "Your prompt contains "ultrathink" in the text. Remove it to change this option."

  # Upstream #19928: two commands step the composer's effort one level without opening the picker.
  @desktop @tui
  Scenario Outline: The user steps the effort from the keyboard without leaving the prompt
    Given the thread runs on a model whose efforts are low, medium and high
    And the effort is <from> and the user is typing a draft
    When the user steps the effort <direction>
    Then the effort is <to>
    And the draft and where the user was typing are unchanged
    And the effort picker stays closed

    Examples:
      | from   | direction | to   |
      | medium | up        | high |
      | high   | up        | low  |
      | medium | down      | low  |
      | low    | down      | high |

  # Ultrathink, put on the prompt, sits above the model's top level: a step
  # leaves it from there, not from the level saved underneath.
  @desktop @tui
  Scenario Outline: Stepping the effort leaves Ultrathink from above the top level
    Given the thread runs on Claude
    And the user has typed "Ultrathink: design the cache"
    When the user steps the effort <direction>
    Then the effort is <to>
    And the draft reads "design the cache" without "Ultrathink:"

    Examples:
      | direction | to     |
      | up        | medium |
      | down      | high   |

  # Upstream #19928: stepping into Ultrathink follows the same rules as choosing it.
  # Upstream #28044: stepping no longer reaches Ultrathink, which is only typed.
  @dropped @desktop @tui
  Scenario: Stepping the effort into Ultrathink adds its prefix and keeps the caret in place
    Given the thread runs on Claude at the effort just below Ultrathink
    And the user has typed "design the cache" with the caret before "cache"
    When the user steps the effort up
    Then the effort reads "Ultrathink"
    And the draft reads "Ultrathink: design the cache"
    And the caret is still before "cache"

  # Upstream #19928: slash commands never get the Ultrathink prefix, so stepping skips it.
  # Upstream #28044: stepping never reaches Ultrathink now, so there is nothing to skip.
  @dropped @desktop @tui
  Scenario: Stepping the effort skips Ultrathink for a slash command
    Given the thread runs on Claude at the effort just below Ultrathink
    And the user has typed "/review the cache"
    When the user steps the effort up
    Then the effort wraps past Ultrathink to Claude's lowest effort
    And the draft reads "/review the cache"

  # Upstream #19928: writing "ultrathink" in the prompt locks effort for the step as for the picker.
  @desktop @tui @priority-low
  Scenario: Stepping the effort does nothing while the prompt says ultrathink in its own words
    Given the thread runs on Claude
    And the user has typed "please ultrathink about the cache"
    When the user steps the effort up
    Then the effort still reads "Ultrathink"

  # Upstream #19928: a level the provider reports outside the model's list (OpenCode's "default")
  # steps from the model's default instead of doing nothing.
  @desktop @tui @priority-low
  Scenario: An effort outside the model's levels steps from the model's default
    Given the provider reports an effort the model does not list
    And the model's default effort is medium
    When the user steps the effort up
    Then the effort is high

  # Upstream #19928: stepping saves the same options as the picker, so Cursor's Fast stays off.
  @backlog @desktop @tui @plugin-cursor @priority-low
  Scenario: Stepping the effort leaves Cursor's Fast mode off unless the user chose it
    Given the thread runs on a Cursor model whose default turns Fast mode on
    And the user has not chosen Fast mode
    When the user steps the effort up
    Then the next turn runs without Fast mode

  # Upstream #19928: the step stands down whenever something else owns the composer.
  # The TUI stands down on every row but cannot edit a queued message, so that row cannot run there.
  @desktop @tui
  Scenario Outline: Stepping the effort does nothing while the composer is taken
    Given <situation>
    When the user steps the effort up
    Then the effort is unchanged

    Examples:
      | situation                                            |
      | an approval is waiting for the user                  |
      | the agent's question is waiting for an answer        |
      | no provider is available                             |
      | the user is holding the step key down after one step |

    @backlog-tui
    Examples:
      | situation                            |
      | the user is editing a queued message |

  # Upstream #21406: the phone previewed different options from those it saved.
  @desktop @backlog-mobile @priority-high
  Scenario: Each model keeps the options the user last gave it
    Given the user set "opus" to high effort and "sonnet" to low effort
    When the user switches from "opus" to "sonnet" and back
    Then "sonnet" was offered with low effort and "opus" is back at high effort

  # Upstream #33090: going to another provider and back saved the thread's model without its effort.
  @backlog @desktop @mobile
  Scenario: Picking the thread's own model again brings back the thread's effort
    Given the thread runs "Opus" at effort High, set from another device
    And this device remembers no options for "Opus"
    When the user picks a model on another provider instance and then "Opus" on the thread's own instance
    Then the composer shows effort High
    And the thread still runs "Opus" at effort High after the next send

  # Upstream #33090: an unsent pick on an instance that was then turned off hid the thread's stored effort.
  @backlog @desktop @mobile @priority-low
  Scenario: Turning off the instance of an unsent pick shows the thread's own options again
    Given the thread runs "Opus" at effort High
    And the user picked a model on another provider instance without sending
    When that instance is turned off in settings
    Then the composer shows "Opus" at effort High

  # Upstream #21406: an existing thread on the phone hid accounts it could move to.
  @desktop @mobile
  Scenario: An existing thread offers every account its conversation can continue on
    Given the thread runs on one Codex account and a second Codex account can continue its conversation
    When the user opens the thread's model picker
    Then both Codex accounts are offered for the thread

  @backlog @desktop @priority-low
  Scenario: An unavailable model shows the options saved with it without letting them change
    Given the thread runs on OpenCode with a model OpenCode no longer lists, saved with high effort
    When the user opens the model's options
    Then high effort is shown and cannot be changed

  @backlog @desktop @priority-low
  Scenario: OpenCode's plan agent is offered only when plan mode is on
    Given the thread runs on OpenCode
    And the plan mode setting is off
    When the user opens the model's options
    Then the agent "plan" is not offered
    And a thread saved with the agent "plan" sends its next turn without it

  @backlog @shared @priority-low
  Scenario: The traits trigger names reasoning and speed in text
    Given Fast is on with high reasoning
    When the user looks at the traits trigger
    Then it reads "High Fast" with the reasoning icon, and Fast off still shows the icon

  # Upstream #23957: a fallback to another instance of the same provider dropped the picked effort.
  @shared @priority-high
  Scenario: A composer that falls back to another account keeps the effort picked for the model
    Given new threads default to Claude Opus at extra high effort on the account "Claude Personal"
    And "Claude Personal" is turned off and the account "Claude Team" is ready
    When the user starts a new thread
    Then the composer shows Claude Opus at extra high effort on "Claude Team"
    And the first turn is sent at extra high effort

  # Upstream #23957: options belong to the model they were picked with.
  @shared
  Scenario Outline: A fallback account takes no options that were not picked for what it shows
    Given new threads default to Claude Opus at extra high effort on the account "Claude Personal"
    And "Claude Personal" is turned off and <fallback> is ready
    When the user starts a new thread
    Then the composer shows <shown>

    Examples:
      | fallback                                       | shown                                       |
      | "Claude Team", with high effort of its own     | "Claude Team" at its own high effort        |
      | only a Codex account                           | the Codex model at its default effort       |

  # Upstream #27859: a thread saved under a model alias such as "5.4" lost its effort when the
  # composer fell back to another account. A started thread no longer falls back (see "A thread
  # whose account is off keeps it"); the alias still resolves to its model, effort and all.
  @shared
  Scenario: A thread saved under a model alias keeps its effort
    Given a thread saved on the account "Codex Personal" with the model "5.4" at high effort
    When the user opens the thread
    Then the composer shows "gpt-5.4" on "Codex Personal" at high effort
    But a custom model named "5.4" on "Codex Personal" is not taken for "gpt-5.4"

  # Upstream #29789: picking a custom model whose name matched a built-in Codex alias stored the
  # built-in model, and its effort was saved under the built-in model too.
  @shared @priority-high
  Scenario: A custom model named like a Codex alias stays the model the user picked
    Given the Codex account "Codex Proxy" has the custom model "gpt-5-codex"
    When the user picks "gpt-5-codex" on "Codex Proxy" at high effort and sends a message
    Then the turn runs on the custom model "gpt-5-codex", not on a built-in model it is an alias of
    And picking "gpt-5-codex" again offers high effort

  # Upstream #31739: a model picked in the composer stayed in the draft until a composer send, so
  # an answered question or a message from another agent ran on the old model. The pick governs
  # the turns that start once the MC has taken its save: an answer waits for the save, but another
  # agent's message that starts the turn first, while the save is still on its way, runs on the
  # previous selection.
  @shared @mc @priority-high
  Scenario Outline: A model picked in the composer runs the next turn however it starts
    Given the thread runs on "gpt-5.4"
    When the user picks "gpt-5.5" in the composer without sending
    And <start>
    Then that turn runs on "gpt-5.5"

    Examples:
      | start                                             |
      | the user answers the agent's question             |
      | another agent sends a message to the thread       |

  # A pick is saved when it is made (upstream #31739), against the revision it was made on: a pick
  # made before the last one's save answers is the user's own, and never refused for it.
  @shared @priority-high @backlog-desktop @backlog-mobile
  Scenario: Picks made one after another are all the user's own
    Given a thread runs on "gpt-5" here
    And the thread's MC is slow to answer a model change
    When the user picks "gpt-5-codex" and then low effort before the first is saved
    Then each pick is saved against the revision the one before it made
    And nothing says the thread moved elsewhere, and the composer shows "gpt-5-codex" at low effort

  @shared @priority-high @backlog-desktop @backlog-mobile
  Scenario: A pick made against a selection that moved elsewhere is refused
    Given a thread runs on "gpt-5" here
    And another client has moved the thread to "claude-opus", which this client has not heard yet
    When the user picks "gpt-5-codex" for its next turn
    Then the user is told "This thread moved to Opus on Claude elsewhere. Pick again."
    And the composer shows "claude-opus" once the change arrives

  # Upstream #28459: a started worktree thread's workspace label read only "Worktree", which did not
  # say which of several worktrees of one repository it was in.
  @backlog @desktop @priority-low
  Scenario: A worktree thread's workspace label names its worktree folder
    Given the thread works in the worktree "~/.worktrees/shop/hal-c886cfad"
    Then the workspace label reads "hal-c886cfad"
    And pointing at it shows the worktree's full path

  # Upstream #16546: a thread saved without model options took the project's or Settings'
  # options when reopened, and sent them on an untouched follow-up.
  @shared
  Scenario: A thread saved without model options keeps the model's defaults
    Given "t1" uses "gpt-6" with no options of its own, and Settings default to high effort
    When the user reopens "t1" and sends a follow-up without touching the picker
    Then the follow-up is sent with the model's own defaults
  # Upstream #23479: favouriting a model of a provider that was later disabled left an empty
  # favourites list, and stars on models gone from the catalog could not be removed.
  @backlog @desktop @priority-low
  Scenario: Favourites of a disabled provider leave the model choices usable
    Given the user favourited an OpenCode model and then disabled OpenCode
    When the user opens the model choices for Codex
    Then the favourites list does not open empty
    And a favourite whose model is gone can still be unfavourited in settings

  # Upstream #35658: auto-balanced drafts recheck machine load before sending.
  @mc @desktop @tui @priority-high
  Scenario: Auto balance checks load again at first send
    Given another eligible machine became less busy while the user wrote an automatic draft
    When the user sends the first message
    Then the choice uses fresh load readings and the chosen machine's context
    And the selected models and worktree base are preserved

  # Upstream #36621: model picks no longer inherit another model’s traits.
  @shared @priority-high
  Scenario: A newly chosen model starts with its own traits
    Given the current model uses high effort and another model has no remembered traits
    When the user switches to that other model
    Then the composer uses the new model's defaults

  # Upstream #24619: seeded default composer models could overwrite the model or traits already
  # selected on a thread that had started.
  @desktop
  Scenario: Seeded default models yield to a started thread's selection
    Given a thread has already started with a chosen provider model and traits
    When default composer models are seeded or refreshed
    Then the started thread keeps its selected model and traits instead of being overwritten by the seeded default

  # Upstream #37593: a draft moved to another machine kept the first machine's model.
  @backlog @desktop
  Scenario: A new draft moved to another machine takes that machine's default model
    Given "laptop" and "server" start new threads on different models
    And the user started a draft on "laptop" without choosing a model
    When the user moves the draft to "server"
    Then the draft shows the model a new thread on "server" starts with
    But a model the user chose for the draft is kept when the draft moves
