# Sources:
#   https://github.com/pingdotgg/t3code/pull/39246
#   https://github.com/pingdotgg/t3code/pull/39453
#   https://github.com/pingdotgg/t3code/pull/38348
#   https://github.com/pingdotgg/t3code/pull/39605
#   https://github.com/pingdotgg/t3code/pull/37826
#   https://github.com/pingdotgg/t3code/pull/38262
#   https://github.com/pingdotgg/t3code/pull/34844
#   https://github.com/pingdotgg/t3code/pull/23354
#   https://github.com/pingdotgg/t3code/pull/36323
#   https://github.com/pingdotgg/t3code/pull/30631
#   https://github.com/pingdotgg/t3code/pull/30539
#   https://github.com/pingdotgg/t3code/pull/31203
#   https://github.com/pingdotgg/t3code/pull/36918
#   https://github.com/pingdotgg/t3code/pull/36752
#   https://github.com/pingdotgg/t3code/pull/29785
#   https://github.com/pingdotgg/t3code/pull/32448
#   https://github.com/pingdotgg/t3code/pull/34553
#   https://github.com/pingdotgg/t3code/pull/28018
#   https://github.com/pingdotgg/t3code/pull/25938
#   https://github.com/pingdotgg/t3code/pull/27703
#   https://github.com/pingdotgg/t3code/pull/23326
#   https://github.com/pingdotgg/t3code/pull/24639
#   https://github.com/pingdotgg/t3code/pull/24702
#   https://github.com/pingdotgg/t3code/pull/26065
#   https://github.com/pingdotgg/t3code/pull/26592
#   https://github.com/pingdotgg/t3code/pull/21448
#   https://github.com/pingdotgg/t3code/pull/27143
#   https://github.com/pingdotgg/t3code/pull/24231
#   https://github.com/pingdotgg/t3code/pull/24595
#   https://github.com/pingdotgg/t3code/pull/23273
#   https://github.com/pingdotgg/t3code/pull/20046
#   https://github.com/pingdotgg/t3code/pull/19806
#   https://github.com/pingdotgg/t3code/pull/19678
#   https://github.com/pingdotgg/t3code/pull/18664
#   https://github.com/pingdotgg/t3code/pull/16146
#   https://github.com/pingdotgg/t3code/pull/17462
#   https://github.com/pingdotgg/t3code/pull/17419
#   https://github.com/pingdotgg/t3code/pull/19771
#   https://github.com/pingdotgg/t3code/pull/17389
#   https://github.com/pingdotgg/t3code/pull/19712
#   https://github.com/pingdotgg/t3code/pull/15875
#   https://github.com/pingdotgg/t3code/pull/13820
#   https://github.com/pingdotgg/t3code/pull/13870
#   https://github.com/pingdotgg/t3code/pull/13714
#   https://github.com/pingdotgg/t3code/pull/10409
#   https://github.com/pingdotgg/t3code/pull/2829
#   https://github.com/pingdotgg/t3code/pull/13328 (Cursor build-date ranges, dropped below)
#   https://github.com/pingdotgg/t3code/pull/22897
#   https://github.com/pingdotgg/t3code/pull/21074
#   https://github.com/pingdotgg/t3code/pull/29398
#   https://github.com/pingdotgg/t3code/pull/29419
#   https://github.com/pingdotgg/t3code/pull/29748
#   https://github.com/pingdotgg/t3code/pull/32583
#   docs/user/cursor.md (including Replay And Live Testing, dropped)
#   apps/server-ex/lib/hal_c2/acp.ex (cursor agent: MC + cursor-acp, HAL_C2_CURSOR_CREDENTIALS, --mode)
#   apps/server-ex/lib/hal_c2/acp/auth.ex, apps/server-ex/lib/hal_c2/acp/url_auth.ex (server.acceptAcpRegistryUrlAuth)
#   apps/server-ex/lib/hal_c2/provider_auth.ex (provider.auth.start, provider.auth.cancel, provider.auth.logout)
#   packages/cursor-acp/src/agent.ts, packages/cursor-acp/src/main.ts
#   apps/server-ex/lib/hal_c2/acp/thread_runtime.ex (open items close with the turn)
#   apps/server/src/provider/Layers/CursorProvider.ts, apps/server/src/provider/CursorAuth.ts, apps/server/src/provider/CursorCredentialStore.ts
#   apps/server/src/provider/Layers/CursorSdkCatalog.ts, apps/server/src/provider/cursorSdkModel.ts
#   apps/server/src/orchestration-v2/Adapters/CursorAdapterV2.ts
#   apps/server/src/orchestration-v2/Adapters/CursorAgentSdk.ts (what the protocol log leaves out)
#   apps/server/src/provider/Drivers/CursorDriver.ts, apps/server/src/provider/Drivers/CursorSkills.ts (skill folders and limits)
#   apps/server/src/provider/acp/CursorTransportFailure.ts (a reply that is only a connection error)
#   apps/server/src/provider/Layers/cursorUsageLimits.ts
#   https://github.com/pingdotgg/t3code/pull/26908
#   https://github.com/pingdotgg/t3code/pull/34421
#   https://github.com/pingdotgg/t3code/pull/28980
#   https://github.com/pingdotgg/t3code/pull/24540
#   https://github.com/pingdotgg/t3code/pull/34794
#   https://github.com/pingdotgg/t3code/pull/34843
#   https://github.com/pingdotgg/t3code/pull/34999
#   https://github.com/pingdotgg/t3code/pull/28722
#   https://github.com/pingdotgg/t3code/pull/25338
#   https://github.com/pingdotgg/t3code/pull/24872
#   https://github.com/pingdotgg/t3code/pull/24505
#   apps/server-ex/lib/hal_c2/orchestration/applied_model.ex (the model a run's provider ran)
#   https://github.com/hal-c2/hal-c2/issues/3706 (a process that died mid-turn lost its exit code, signal and last words)

@plugin-cursor @mc
Feature: Cursor
  Cursor runs through the Cursor SDK behind a small ACP agent that ships with the MC.
  There is no Cursor binary to install. The user signs in with a Cursor account in the
  browser, or sets an API key for the instance.

  Background:
    Given a connected environment with the project "shop"

  # Cursor runs through the Cursor SDK with no binary to install (see the header), so no
  # installed version exists for a compatibility range to judge. Revisit if the SDK reports one.
  @dropped
  Scenario: Cursor's build date is judged against a compatibility range
    Given Cursor reports the build "2026.05.08"
    When the MC checks its providers
    Then Cursor is reported as a known broken version for this HAL-C2 release

  Scenario: Cursor does nothing until the user enables it
    Given Cursor is not enabled on the MC
    When the MC starts
    Then no Cursor process is started

  Scenario: Enabling Cursor lists its models
    Given the user is signed in to Cursor
    When the user enables Cursor
    Then the Cursor models are offered in the model picker

  Scenario: Signing in to Cursor opens the Cursor sign-in page
    Given Cursor is enabled and signed out
    When the user signs in to Cursor
    Then every client of the MC is offered the Cursor sign-in page
    And Cursor is signed in once the user finishes on the website

  # Upstream #24702: a sign-in whose account had no email was refused as "Could not save the Cursor sign-in."
  Scenario: A Cursor account without an email still signs in
    Given Cursor is enabled and signed out
    And the user's Cursor account reports no email
    When the user signs in to Cursor and finishes on the website
    Then Cursor is signed in
    And the user is not told the sign-in could not be saved

  # Both servers end a sign-in after five minutes (ProviderAuth, CursorAuth AUTH_TIMEOUT_MS).
  Scenario: The Cursor sign-in request expires if nobody answers it
    Given Cursor is waiting for the user to open its sign-in page
    When five minutes pass without an answer
    Then the sign-in request is declined
    And the user can start sign-in again

  # Health states of CursorProvider.ts checkCursorProviderStatus.
  Scenario Outline: Cursor's health states are explained
    Given <situation>
    When the user opens the provider list
    Then Cursor is shown with the message "<message>"

    Examples:
      | situation                                                 | message                                                                     |
      | Cursor is turned off in the provider settings             | Cursor is disabled in HAL-C2 settings.                                      |
      | the MC is still looking for Cursor                        | Checking Cursor SDK availability...                                         |
      | Cursor has neither a sign-in nor a CURSOR_API_KEY         | Sign in with Cursor or add CURSOR_API_KEY in provider settings.             |
      | a browser sign-in was rejected by Cursor                  | Cursor sign-in expired or was rejected. Sign in again in provider settings. |
      | the CURSOR_API_KEY was rejected by Cursor                 | Cursor SDK authentication failed. Check CURSOR_API_KEY.                     |
      | the Cursor model catalog request fails for another reason | Cursor SDK catalog request failed. Check server logs for details.           |

  # Upstream #19771: a free-plan Cursor account is told a paid plan is needed; its credentials are discarded.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A free-plan Cursor account is told it needs a paid plan
    Given the user signs in to Cursor with a free-plan account
    When Cursor rejects the account
    Then Cursor's status and the sign-in say a paid Cursor plan is needed
    And the rejected sign-in is not kept

  # Upstream #24639: Enterprise teams can block Cursor's account endpoint while models and local
  # runs still work; the blocked read failed the whole status check.
  @priority-low
  Scenario: Cursor is ready when the team blocks reading the account
    Given the user's Cursor team has turned off the account details endpoint
    When the user opens the provider list
    Then Cursor is ready with its models
    And the account shows as "Cursor account" or "Cursor API key" without an email
    And a rejected sign-in or key still fails as an authentication error

  Scenario: A Cursor model catalog request that does not finish is reported
    Given the user has a CURSOR_API_KEY
    And the Cursor model catalog request does not finish in time
    When the user opens the provider list
    Then Cursor is shown as unavailable with a message that the catalog request timed out

  Scenario: Cancelling Cursor sign-in leaves Cursor signed out
    Given Cursor sign-in is in progress
    When the user cancels sign-in
    Then Cursor stays signed out

  Scenario: Signing out of Cursor
    Given the user is signed in to Cursor
    When the user signs out of Cursor
    Then Cursor is shown as signed out

  Scenario: Each Cursor instance keeps its own sign-in
    Given two Cursor instances "work" and "personal"
    When the user signs in to "work"
    Then "personal" stays signed out

  Scenario: An API key in the instance's environment is used instead of sign-in
    Given the Cursor instance has a Cursor API key in its environment
    When the user sends a message to Cursor
    Then the turn runs with that API key
    And no browser sign-in is offered

  Scenario: A Cursor turn follows the thread's access mode
    Given the thread runs Cursor with approval required
    When the user sends a message
    Then Cursor runs with its review and sandbox turned on

  Scenario: Cursor writes thread titles and commit messages
    Given Cursor is picked for text generation
    When a new thread needs a title
    Then Cursor writes the title without using any tools

  # Upstream #29748: a Cursor text generation stopped by a usage limit failed with only "Cursor SDK
  # request finished with an error."
  Scenario: Cursor text generation stopped by a usage limit says so
    Given Cursor is picked for text generation
    And the user has reached a Cursor usage limit
    When a commit message is generated
    Then the failure says the Cursor usage limit was reached
    And it says to try again later or choose another text-generation provider

  Scenario Outline: Cursor's access modes map to Cursor's own safety settings
    Given the thread runs Cursor in <mode>
    Then Cursor's review is <review> and its sandbox is <sandbox>

    # Upstream #19712: auto turns Cursor's review on too, so escalations are
    # reviewed instead of denied.
    Examples:
      | mode              | review | sandbox |
      | approval required | on     | on      |
      | auto-accept edits | off    | on      |
      | auto              | on     | on      |
      | full access       | off    | off     |

  # Upstream #37826: a project's own Cursor settings are loaded only where the thread's access is unrestricted.
  @backlog @priority-high
  Scenario Outline: A project's own Cursor settings are loaded only in full access
    Given the project's folder holds Cursor settings of its own
    When a Cursor turn runs in <mode>
    Then the project's Cursor settings are <loaded>

    Examples:
      | mode              | loaded   |
      | approval required | left out |
      | auto-accept edits | left out |
      | auto              | left out |
      | full access       | loaded   |

  Scenario: A Cursor sign-in that takes too long expires
    Given Cursor sign-in has been waiting for five minutes
    When the time runs out
    Then the user is told Cursor sign-in expired and to start again

  Scenario: Browser sign-in is refused while an API key is set
    Given the Cursor instance has a Cursor API key in its environment
    When the user tries to sign in with the browser
    Then the user is told to remove the API key first

  Scenario: An expired Cursor sign-in is explained
    Given the Cursor sign-in was revoked
    When the user opens the provider list
    Then Cursor says the sign-in expired and to sign in again

  Scenario: Cursor model options come from the Cursor catalog
    When the user opens the options for a Cursor model
    Then the reasoning, context size, fast mode and thinking choices Cursor offers for that model are shown

  # Upstream #17462: Cursor handoffs used a 128K fallback whatever window the model ran with; the
  # chosen window, or the catalog's default for the model, now sets the budget.
  Scenario Outline: A handoff to Cursor is budgeted by the context window the model runs with
    Given "t1" is switched to a Cursor model whose catalog default context window is 1,000,000 tokens
    And <chosen>
    When the conversation is handed over with a new message
    Then the history is budgeted against <window>

    Examples:
      | chosen                                  | window           |
      | the user chose the 500,000 token window | 500,000 tokens   |
      | the user chose no window                | 1,000,000 tokens |

  # Upstream #21074: Cursor rejected its long-context variants ("Invalid parameters for registry
  # model") because the request never asked for Max Mode.
  @priority-high
  Scenario: A Cursor model variant that only runs in Max Mode runs
    Given Cursor's catalog marks every variant of a model with a long context as Max Mode
    When the user sends a message on that model with the long context, in a new thread or an existing one
    Then the turn runs in Max Mode instead of failing with "Invalid parameters"

  # Upstream #39453: the SDK kept the model list it read first, so Max Mode was lost once Cursor changed
  # the model, until a restart.
  @backlog
  Scenario Outline: A Max Mode choice keeps working after Cursor changes the model
    Given the MC has run since before Cursor changed the variants of a model
    And Cursor's current catalog runs that model's 1 million token window in Max Mode only
    When <use> runs on that model with <window>
    Then it is run <mode>

    Examples:
      | use             | window                       | mode             |
      | a turn          | the 1 million token window   | in Max Mode      |
      | a commit message | the 1 million token window  | in Max Mode      |
      | a turn          | the 300,000 token window     | without Max Mode |

  # Upstream #19678: a model the account's catalog rejects is explained
  Scenario: A model the Cursor account does not offer says so
    Given a Cursor thread set to a model the account's catalog does not include
    When the turn fails because Cursor rejects the model
    Then the user is told the model must be one the Cursor account offers
    And the error does not suggest trying again

  # Upstream #39246: a project that had run Cursor before refused the account's new models until a restart.
  @backlog
  Scenario: A model new to the Cursor account runs in a project that already ran Cursor
    Given a thread in "shop" has run on Cursor
    And the Cursor account has gained the model "composer-2.5" since
    When the user starts a thread in "shop" on "composer-2.5"
    Then the turn runs on "composer-2.5" without the MC restarting

  Scenario: An empty Cursor catalog is a warning
    Given Cursor returns no models
    When the user opens the provider list
    Then Cursor is shown with a warning that no models were found

  # Upstream #29398: "/compact" reached Cursor's model as plain text, which either did not know it or
  # replied with a summary, and the context stayed the same size.
  Scenario: Sending /compact compacts the Cursor conversation
    Given a Cursor thread with a long conversation
    When the user sends "/compact" to the Cursor thread
    Then the thread shows that its context was compacted
    And Cursor's summary is not shown as a reply in the chat
    And Cursor still knows what the conversation covered

  Scenario: Cursor's plan and task list are shown
    Given the thread is in plan mode on Cursor
    When Cursor finishes planning
    Then the plan is shown as a proposed plan with its task list

  Scenario: Cursor's monthly allowance is shown in the limits view
    Given Cursor is signed in with a file-based login
    When the user opens the limits view
    Then Cursor shows its monthly, Auto and API usage with the billing cycle end

  # Upstream #29419: a Cursor sign-in from HAL-C2 or a CURSOR_API_KEY showed Cursor as signed in
  # but no limits and no history; only a Cursor CLI login could be read. The key is traded for a
  # token at Cursor's default endpoint, as the Cursor SDK does.
  Scenario Outline: Cursor limits show for an account signed in with <credential>
    Given the user signed in to Cursor with <credential> and has no Cursor CLI login
    When the user opens the limits view
    Then Cursor shows its monthly allowance
    And the user is not asked to allow access to a Cursor CLI login

    Examples:
      | credential                                     |
      | Sign in with Cursor                            |
      | a CURSOR_API_KEY in the instance's environment |

  # The Cursor SDK's stored sign-in records `apiKeyExpiresAtMs` (StoredSdkCredentials in @cursor/sdk).
  # An expired key is never traded for a token; with no Cursor CLI login either, there are no limits.
  Scenario: Cursor limits ignore a stored sign-in whose key has expired
    Given the user signed in to Cursor with Sign in with Cursor and has no Cursor CLI login
    And the stored Cursor sign-in expired yesterday
    When the user opens the limits view
    Then Cursor shows no usage limits
    And the expired key was not sent anywhere

  # Upstream #29419: an API key is sent only to Cursor's own endpoint.
  Scenario: Cursor limits for an API key are not read from a custom endpoint
    Given the user signed in to Cursor with a CURSOR_API_KEY in the instance's environment and has no Cursor CLI login
    And the Cursor instance uses a custom API endpoint
    When the user opens the limits view
    Then Cursor says usage for an API key needs the default Cursor endpoint
    And the API key was not sent anywhere

  # Upstream #29419: the MC reads no Cursor usage history at all yet (upstream #10409's Cursor
  # account history reader, `DashboardService/GetFilteredUsageEvents`).
  @backlog
  Scenario Outline: Cursor usage history shows for an account signed in with <credential>
    Given the user signed in to Cursor with <credential> and has no Cursor CLI login
    When the user opens the usage history
    Then Cursor's usage history lists its requests

    Examples:
      | credential                                     |
      | Sign in with Cursor                            |
      | a CURSOR_API_KEY in the instance's environment |

  Scenario: Cursor usage is unavailable with a keychain login
    Given Cursor is signed in through the system keychain
    When the user opens the limits view
    Then Cursor says usage needs a file-based login

  # Upstream #10409: the keychain is read for Cursor usage only after the user opts in. Replaces
  # the scenario above once the MC carries it.
  # Upstream #32448: Cursor usage no longer falls back to a Cursor CLI login or the keychain. Dropped to follow upstream.
  @dropped @priority-low
  Scenario: Cursor usage through a keychain login waits until the user enables it
    Given Cursor is signed in through the system keychain
    When the user opens the limits view
    Then Cursor does not read the keychain
    And the user is offered to enable Cursor account usage

  # Upstream #13714: the keychain read is offered only where the Cursor provider is ready, so a
  # machine without a working Cursor sees no prompt.
  # Upstream #32448: Cursor usage no longer falls back to a Cursor CLI login or the keychain. Dropped to follow upstream.
  @dropped @shared @plugin-cursor @priority-low
  Scenario: The Cursor keychain prompt is offered only where Cursor is ready
    Given Cursor is not set up in this environment
    When the user opens the limits view
    Then Cursor's keychain prompt is not offered

  # Upstream #13820: a missing login is not a login problem; only an unreadable saved login is.
  @backlog @priority-low
  Scenario: Cursor usage names no login problem when none is saved
    Given Cursor has no saved login
    When the user opens the limits view
    Then Cursor shows no login warning

  # Upstream #27143: a Keychain token left behind by an old Cursor install was read and its 401
  # shown as "Sign in to Cursor again" to users who no longer have Cursor.
  # Upstream #32448: Cursor usage no longer falls back to a Cursor CLI login or the keychain. Dropped to follow upstream.
  @dropped @priority-low
  Scenario: A keychain login left by a removed Cursor install is ignored
    Given the user turned on Cursor account usage
    And the system keychain still holds a login from a Cursor install that was removed
    When the user opens the limits view
    Then the keychain is not read for Cursor
    And Cursor shows no login warning

  # Upstream #13870: once one environment reports Cursor account usage, another environment's
  # keychain is not read to report the same account again.
  # Upstream #32448: Cursor usage no longer falls back to a Cursor CLI login or the keychain. Dropped to follow upstream.
  @dropped @priority-low
  Scenario: The Cursor keychain is not read again for an environment that already reports the account
    Given one selected environment already reports Cursor account usage
    And another selected environment has Cursor signed in through the system keychain
    When the user opens the limits view
    Then the keychain of the other environment is not read

  # Upstream #13870: a keychain request nobody answers times out and says how to allow it.
  # Upstream #32448: Cursor usage no longer falls back to a Cursor CLI login or the keychain. Dropped to follow upstream.
  @dropped @priority-low
  Scenario: An unanswered Cursor keychain request times out with guidance
    Given Cursor is signed in through the system keychain
    And the keychain request is not answered
    When the request times out
    Then the user is told to allow keychain access and refresh

  # Upstream #32448: Cursor usage comes only from the Cursor sign-in, a CURSOR_API_KEY or a CURSOR_AUTH_TOKEN.
  # The passing scenarios above that read a Cursor CLI login stay until the MC follows.
  @backlog
  Scenario: Cursor usage never reads a Cursor CLI login
    Given the user has a Cursor CLI login and no Cursor sign-in, CURSOR_API_KEY or CURSOR_AUTH_TOKEN
    When the user opens the limits view
    Then Cursor shows no usage limits
    And the Cursor CLI login and the keychain are not read

  Scenario: Cursor skills can be mentioned in the composer
    Given the project has the Cursor skill "deploy"
    When the user mentions "deploy" in a message
    Then Cursor receives the skill reference

  @priority-low
  Scenario: Credentials from an older Cursor login are copied to the MC's secrets once
    Given an older Cursor login file exists
    When Cursor starts for the first time on this version
    Then the login is copied into the MC's secrets and the old file is left where it was

  @dropped
  Scenario: Cursor turns can be recorded and replayed against the SDK boundary
    Given a recorded Cursor replay fixture
    When the MC's tests replay it
    Then the thread receives the recorded updates, results and cancellation in order
    # docs/user/cursor.md "Replay And Live Testing" is contributor tooling for the TypeScript
    # adapter (record:cursor-replay), not product behaviour; the MC does not carry it.

  # Cursor's SDK says nothing once a run finishes, and nothing Cursor starts outlives it.
  Scenario: A command Cursor leaves running ends with its turn
    When Cursor ends a turn with a command still running
    Then the command it left running ends with the turn

  # Upstream #38348: Cursor's background commands outlive the turn and wake the agent when they end.
  # The passing scenario beside this one ends the command with the turn, as Cursor's SDK did.
  @backlog @mc @shared
  Scenario: A command Cursor leaves running wakes it when it ends
    Given a Cursor turn ended with a build still running in the background
    Then the thread is shown as waiting on the build
    When the build ends
    Then Cursor is woken with the build's exit code and where its output is
    But the user's Stop ends the build without waking Cursor

  # Upstream #38348: the wait tool was not available on Cursor, and is offered only where it works.
  @backlog @mc
  Scenario: Cursor can wait explicitly on a command it left running
    Given a Cursor thread has a background command running
    When the agent calls "hal_c2_background_wait" for that command
    Then the thread stays Working until the command ends
    And a provider that cannot wait on its background commands is not offered that tool

  # Upstream #21448: a read Cursor never reported back was closed as a successful read with no
  # output when the run finished normally, while the reply said the read failed.
  @priority-high
  Scenario: A tool call Cursor never finished is not shown as a success
    Given Cursor starts reading "secret.txt" and never reports a result for it
    When the Cursor run finishes normally
    Then the read of "secret.txt" is shown as interrupted
    And it stays visible in the timeline

  Scenario: A Cursor command the user stops shows as interrupted
    Given Cursor is running a command
    When the user stops the turn
    Then the command is shown as interrupted
    And it is not shown as a successful command

  Scenario: A full-access Cursor thread does not loosen a sandboxed one
    Given a Cursor thread runs in a sandbox and another Cursor thread runs in full access
    When the full-access thread runs and then the sandboxed thread runs again
    Then the sandboxed thread still runs in its sandbox
    And its tools still work

  # Upstream #20046: Cursor's SDK has no sandbox on Windows, so default threads failed to start.
  Scenario Outline: A Cursor thread on a Windows MC runs without Cursor's default sandbox
    Given the MC runs on Windows
    When a Cursor thread in <mode> starts its first turn
    Then the turn runs without Cursor's sandbox
    And the thread warns that Cursor has no sandbox on Windows

    Examples:
      | mode              |
      | auto              |
      | approval required |

  # Upstream #20046: Cursor has no sandbox on Windows, so a mode that needs one is refused.
  Scenario: A Cursor mode that needs a sandbox is refused on a Windows MC
    Given the MC runs on Windows
    When a Cursor thread in auto-accept edits starts its first turn
    Then the turn fails saying Cursor cannot sandbox on Windows

  # Upstream #34844: the retry also covers a sandbox the SDK refuses only when the prompt is sent, as on Windows.
  Scenario: Cursor text generation that its sandbox blocks is retried without the sandbox
    Given Cursor is picked for text generation
    And generating a title fails only because Cursor's sandbox blocks it
    When the MC retries the request
    Then the retry removes only the restriction that blocked it
    And the thread gets its title

  Scenario: Cursor text generation that fails for another reason keeps its sandbox
    Given Cursor is picked for text generation
    And generating a title fails because the host "api.sandbox.example.test" cannot be reached
    When the MC generates the title
    Then Cursor ran once, in its sandbox, and the title fails

  @priority-low
  Scenario: Cursor keeps its metadata out of the workspace
    Given a Cursor thread in a project folder
    When a Cursor turn runs
    Then the project folder gains no files generated for Cursor

  Scenario: Cursor receives the project's skills and rules
    Given the project has skills and rules for Cursor
    When a Cursor turn starts in the project
    Then Cursor receives the project's skills and rules

  # Upstream #39605: HAL-C2's instructions were added to every prompt again.
  @backlog @mc
  Scenario: Cursor is told HAL-C2's instructions only when they change
    Given a Cursor thread whose first turn carried HAL-C2's instructions
    When the user sends a second message
    Then the prompt does not carry the instructions again
    But they are sent again after the model changes, the conversation is compacted or rewound, or the turn that carried them failed

  # Upstream #15875. HAL-C2's own MCP server is added when the agent opens or resumes;
  # a send that named MCP servers replaced the user's, project's and plugins' ones.

  Scenario: Cursor keeps the user's own MCP servers alongside HAL-C2's
    Given the user's Cursor settings, the project and a Cursor plugin each configure an MCP server
    When the user sends a message on a Cursor thread
    Then the Cursor agent can use those MCP servers and HAL-C2's MCP server

  Scenario: A Cursor shell command that fails to start does not stop the turn
    Given Cursor is running a turn
    When a shell command Cursor tries fails to start
    Then the turn keeps going
    And the command is shown as failed

  Scenario: A Cursor send whose run was abandoned is ended
    Given a message was sent to Cursor but the MC kept only its local run record and no live Cursor session
    When the MC checks its Cursor sessions
    Then the send is completed or failed explicitly
    And the user's next message starts a new Cursor run


  Scenario Outline: Cursor skills are read from every skill folder Cursor reads
    Given a skill "deploy" in <folder> of the project or of the user's home
    When the user opens the skill list in a Cursor thread
    Then "deploy" is offered

    Examples:
      | folder         |
      | .cursor/skills |
      | .agents/skills |
      | .codex/skills  |
      | .claude/skills |

  # Upstream #24595: Cursor's built-in skills live in ~/.cursor/skills-cursor and were missing.
  @priority-low
  Scenario: Cursor's built-in skills are offered as system skills after the others
    Given Cursor's built-in skill "review" in ".cursor/skills-cursor" of the user's home
    And the project has its own skill "review"
    When the user opens the skill list in a Cursor thread
    Then Cursor's built-in skills are offered as system skills
    And "review" is the project's skill

  @priority-low
  Scenario: A project's Cursor skill wins over the user's skill of the same name
    Given the skill "deploy" exists in the project and in the user's home
    When the user opens the skill list in a Cursor thread
    Then "deploy" is offered once, from the project

  @priority-low
  Scenario: A skill that is not meant for the Cursor CLI is not offered
    Given the project has a Cursor skill whose header limits it to surfaces other than the CLI
    When the user opens the skill list in a Cursor thread
    Then that skill is not offered

  @priority-low
  Scenario: A Cursor skill only the user may run is marked so
    Given the project has a Cursor skill whose header forbids the model from starting it
    When the user opens the skill list in a Cursor thread
    Then the skill is offered as one only the user can run

  @priority-low
  Scenario: A skill folder nested too deep does not hide the other skills
    Given the project has the Cursor skill "review"
    And the user's ".claude/skills" holds a folder tree deeper than the scan reaches
    When the user opens the skill list in a Cursor thread
    Then "review" is offered
    And skills inside the too-deep part of the tree are not

  # Upstream #18664: skill discovery walks a folder once even when two skill roots link to
  # it, so a linked root no longer doubles the scan and exhausts its budget.
  @priority-low
  Scenario: A skill folder linked from a second root is read once
    Given the user's "~/.agents/skills" is a link to "~/.claude/skills"
    And "~/.claude/skills" holds 6,000 entries including the skill "review"
    When the user opens the skill list in a Cursor thread
    Then "review" is offered once
    And the skill search is not reported as incomplete

  # Upstream #19806: installed node_modules no longer exhaust skill discovery

  Scenario: Installed dependencies inside a skill do not hide the other skills
    Given a Cursor skill folder holds an installed "node_modules" with thousands of files
    And other skills sit beside it
    When the user lists Cursor's skills
    Then every skill is listed
    And nothing inside "node_modules" is searched for skills

  # Upstream #23326: supporting files used up the skill search's shared budget, so 11,000 files
  # under one skill hid its sibling and failed the provider check.
  @priority-low
  Scenario: A skill's supporting files do not hide the skills beside it
    Given the project has the Cursor skills "review" and "deploy"
    And "review" holds 11,000 files under its "artifacts" folder
    When the user lists Cursor's skills
    Then "review" and "deploy" are both listed
    And Cursor's provider check passes

  @priority-low
  Scenario Outline: A Cursor skill search that cannot finish is reported, not cut short
    Given <situation>
    When the MC reads the Cursor skills
    Then reading fails saying skill discovery was incomplete because of <reason>

    Examples:
      | situation                                          | reason                |
      | the skill folders hold more than 10,000 entries    | scan-budget-exhausted |
      | the skill folders hold more than 8 MB of skill files | scan-budget-exhausted |
      | a skill folder cannot be read                      | filesystem-error      |

  @priority-low
  Scenario: Only a known Cursor skill is turned into a skill reference
    Given the project has the Cursor skill "deploy"
    When the user sends "run $deploy with $HOME set" to Cursor
    Then "deploy" reaches Cursor as a skill reference
    And "$HOME" reaches Cursor as typed

  Scenario Outline: A Cursor sign-in that cannot be checked is explained
    Given <problem>
    When the MC checks Cursor
    Then the user is told "<message>"

    Examples:
      | problem                                         | message                                         |
      | the MC cannot open its store of Cursor logins   | Could not open the Cursor credential store.     |
      | Cursor cannot confirm the saved sign-in         | Could not verify the Cursor sign-in. Try again. |

  Scenario: A Cursor reply that is only a connection error fails the turn
    Given a Cursor turn is running
    When Cursor's whole reply is a connection error such as "Something went wrong communicating with the server. Please try again."
    Then the turn fails as a connection problem instead of showing the error as Cursor's answer

  # Upstream #23273: commentary earlier in the turn hid a later message that was only the error.
  Scenario: A Cursor message that is only a connection error fails the turn after commentary
    Given a Cursor turn wrote "Checking the build first." and ran a step
    When Cursor's next message is only the error "Error: RetriableError: WritableIterable is closed" and the run finishes
    Then the turn fails with "Provider turn failed."
    And a later ordinary message in the same turn lets it complete

  # Upstream #16146: a failed Cursor run fails the turn with Cursor's own message and code,
  # and an SDK failure names the SDK's reason, code and HTTP status.
  # Upstream #24231: Cursor's SDK resumed a finished turn from an older checkpoint after its
  # connection broke, gave up, and the answered turn read "Provider error".
  Scenario: A finished Cursor turn whose late resume gives up still completes
    Given a Cursor turn has answered and Cursor reported the turn ended
    When the connection to Cursor breaks and the run ends with "Agent turn stopped after repeated resume attempts made no progress"
    Then the turn completes instead of failing
    And the failed resume's text is not shown as the answer

  # Upstream #24231: a Cursor turn that had not finished still fails when the run gives up.
  Scenario Outline: A Cursor run that gives up still fails when the turn had not finished
    Given a Cursor turn is running
    When <event>
    Then the turn fails

    Examples:
      | event                                                                                     |
      | the run ends with the no-progress error before Cursor reports the turn ended              |
      | Cursor reports the turn ended and the run then ends with "Checkpoint persistence failed"  |
      | Cursor continues after the turn ended and stops mid-answer with the no-progress error     |

  Scenario: A failed Cursor turn shows the reason Cursor gave
    Given a Cursor turn is running
    When Cursor ends the run with the error "Model Blocked Please ask your admin to enable access"
    Then the turn fails with "Model Blocked Please ask your admin to enable access"
    And a thread that delegated the turn is told the same reason

  @priority-low
  Scenario: An answer that quotes a connection error is still an answer
    Given the user asked Cursor what a connection error means
    When Cursor answers and its answer quotes the error text
    Then the turn completes with that answer

  # CursorAdapterV2.ts: what the Cursor SDK's run stream becomes in the thread.
  Scenario: Compacting a Cursor thread uses Cursor's own compress command
    Given a Cursor thread with history
    When the user compacts the thread
    Then Cursor receives "/compress" as its whole message
    And nothing is added to it

  Scenario Outline: Cursor's tool calls are shown by kind
    When Cursor <does>
    Then the thread shows <shown>

    Examples:
      | does                               | shown                                   |
      | runs a shell command               | a command with its output and exit code |
      | writes, edits or deletes a file    | a file change naming the file           |
      | generates an image                 | a file change naming the image file     |
      | reads a file or lists a folder     | a file search                           |
      | searches by name, text or meaning  | a file search with what it looked for   |
      | reads the lint problems of a file  | a file search                           |

  Scenario: A Cursor MCP tool call is named after its server and tool
    When Cursor calls the tool "search" of the MCP server "docs"
    Then the thread shows the tool call as "mcp__docs__search"
    And a result the server marks as an error shows the call as failed

  # Upstream #26065: a file with one match in a counting grep said "1 matches".
  @shared @priority-low @backlog-desktop @backlog-mobile
  Scenario: A counting search says "1 match" for a file with one match
    When Cursor counts the matches of a text search across files
    Then a file with one match says "1 match"
    And a file with three matches says "3 matches"

  Scenario: A Cursor command shows its output while it runs
    Given Cursor is running a long shell command
    When the command prints output before it finishes
    Then the output appears in the thread while the command is still running

  Scenario: A Cursor edit shows its diff and line counts
    When Cursor edits a file
    Then the file change shows the diff
    And it shows how many lines were added and removed

  @priority-low
  Scenario: A folder Cursor lists shows every file under it
    When Cursor lists a folder with nested folders
    Then every file under it is listed with its path

  @priority-low
  Scenario: Lint problems Cursor reads are listed with their position
    When Cursor reads the lint problems of a file
    Then each problem is listed with its message, line and column

  Scenario: A Cursor subagent runs in its own child thread
    When Cursor hands a task to one of its subagents
    Then a child thread opens with the task as its first message
    And the subagent's tool calls appear in the child thread
    And the subagent's result is shown when it finishes
  # Upstream #26592: a subagent's empty directory listing, lint check or MCP result failed the parent run.
  Scenario Outline: A Cursor subagent's <tool> with nothing in it does not fail the parent run
    Given Cursor hands a task to one of its subagents
    When the subagent's <tool> comes back with <empty>
    Then the parent run goes on
    And the child thread shows the <tool>

    Examples:
      | tool              | empty                         |
      | directory listing | a folder holding only folders |
      | lint check        | no problems                   |
      | MCP tool call     | no content                    |


  # Upstream #17419: subagent cards show Cursor's reasoning effort.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A Cursor subagent's card names its reasoning effort
    Given Cursor starts a subagent with high reasoning effort
    When the user looks at the subagent's card
    Then the card reads the effort "High"

  @shared @backlog-desktop @backlog-mobile
  Scenario: A Cursor subagent on another model does not inherit the parent's effort
    Given Cursor starts a subagent on another model than its high-effort parent
    When the user looks at the subagent's card
    Then the card names no effort

  @priority-low
  Scenario Outline: A Cursor subagent that never reported back takes the run's outcome
    Given a Cursor subagent is still working
    When the Cursor run <ends> without the subagent reporting a result
    Then the Cursor subagent is shown as <status>

    Examples:
      | ends                   | status      |
      | finishes               | idle        |
      | is cancelled           | cancelled   |
      | fails                  | failed      |
      | is stopped by the user | interrupted |

  @priority-low
  Scenario: Signing out of Cursor mid-run shows its working subagent as interrupted, not cancelled
    Given a Cursor subagent is still working
    When the user signs out of Cursor
    Then the Cursor subagent is shown as interrupted

  @priority-low
  Scenario: Cancelled and empty Cursor to-dos are left out of the task list
    When Cursor updates its to-do list with a cancelled item and an item with no text
    Then neither item appears in the task list

  Scenario: A Cursor answer that arrives only with the run's result is still shown
    Given Cursor streamed no text during a run
    When the run finishes with a result text
    Then the result text is shown as Cursor's answer

  Scenario: Images attached to a Cursor message are sent as images
    When the user sends a Cursor message with a screenshot attached
    Then Cursor receives the screenshot as an image with the message

  Scenario: Stopping a Cursor turn does not wait on Cursor for more than 10 seconds
    Given a Cursor turn is running
    When the user stops it and Cursor does not confirm the cancellation within 10 seconds
    Then the turn ends as interrupted anyway

  @backlog
  Scenario Outline: What the Cursor SDK cannot do is refused with a reason
    Given a Cursor thread
    When <request>
    Then it is refused with "<reason>"

    Examples:
      | request                                  | reason                                                          |
      | an approval answer is sent to Cursor     | Cursor Agent SDK does not expose interactive approval requests. |
      | the thread is forked                     | Cursor Agent SDK does not expose native agent forks.            |

  # Upstream #38262: Cursor threads could not be rewound; the same Cursor conversation is now moved back to where the kept turn ended.
  @backlog @shared @priority-high
  Scenario: Rewinding a Cursor thread continues the same Cursor conversation from the kept turn
    Given a Cursor thread where the user taught it APPLE, then BANANA, then CHERRY in three turns
    When the user rewinds the Cursor thread to its first turn and asks what it was taught
    Then Cursor answers APPLE only
    And Cursor is given HAL-C2's instructions again with that message
    And a rewind Cursor could not carry out leaves the thread and its conversation as they were

  # CursorAgentSdk.ts: the protocol log keeps the shape of what was sent, not its secrets.

  Scenario: Cursor is offered the HAL-C2 tools without the credential reaching the logs
    Given protocol logging is on
    When a Cursor turn starts in a thread that has the HAL-C2 tools
    Then Cursor is offered them as the MCP server "hal-c2"
    And the protocol log records the model and mode of the run
    And it holds neither the Cursor API key nor the HAL-C2 tools credential

  # CursorSkills.ts: the corners of reading Cursor's skill folders.
  @priority-low
  Scenario: Cursor skills kept in sub-folders of a skill folder are found
    Given the project keeps the skill "deploy" in "team/release/deploy" under ".cursor/skills"
    When the user opens the skill list in a Cursor thread
    Then "deploy" is offered

  @priority-low
  Scenario: A Cursor skill is known by its folder and shown by the name in its header
    Given the project has a Cursor skill in the folder "deploy" whose header names it "Ship it"
    When the user opens the skill list in a Cursor thread
    Then the skill is shown as "Ship it"
    And the user mentions it as "deploy"

  @priority-low
  Scenario: A Cursor skill linked from outside its skill folder is offered without searching where it lives
    Given ".cursor/skills" holds a link "shared" to a skill kept elsewhere on the machine
    And that skill's own folder holds further skills below it
    When the user opens the skill list in a Cursor thread
    Then "shared" is offered
    And the skills below it are not searched for

  @priority-low
  Scenario: A Cursor skill whose header cannot be read is not offered
    Given the project has a Cursor skill whose header is not valid
    When the user opens the skill list in a Cursor thread
    Then that skill is not offered
    And the other skills are still offered

  @priority-low
  Scenario: A Cursor skill file larger than 1 MB is offered without its description
    Given the project has a Cursor skill "manual" whose skill file is larger than 1 MB
    When the user opens the skill list in a Cursor thread
    Then "manual" is offered under its folder's name with no description

  @priority-low
  Scenario: A Cursor skill the user may not start is listed as unavailable to them
    Given the project has a Cursor skill whose header says the user cannot start it
    When the user opens the skill list in a Cursor thread
    Then the skill is listed as one the user cannot start

  # features/settings/subagents.feature: the setting is not wired for Cursor yet.
  @mc
  Scenario: Cursor's own subagents are left as they are when agents use HAL-C2 workers
    Given the subagents setting is HAL-C2 workers
    When a Cursor session is started
    Then Cursor starts as usual, because it has no switch for its subagents

  # Upstream #22897: a write to a stream the Cursor SDK already closed took the whole server down.
  @priority-high
  Scenario: A Cursor stream closing under a write does not stop the MC
    Given a Cursor turn is running
    When the Cursor SDK rejects a write because its stream already closed
    Then the MC keeps running
    And other threads are unaffected

  # Upstream #23354: the Cursor SDK gave up on a stalled request in a way nothing caught, and the
  # whole server stopped with every provider's sessions.
  @backlog @priority-high
  Scenario: A Cursor request that stalls does not stop the MC
    Given a Cursor turn is running beside a turn of another provider
    When the Cursor SDK gives up on a request that stalled
    Then the MC keeps running
    And the other provider's turn goes on

  # Upstream #27703: when the Cursor SDK ended a run's request with a write still in flight, as after
  # an account ran out of usage, the rejected write took the whole server down.
  @priority-high
  Scenario: A Cursor write left over after its request ended does not stop the MC
    Given a Cursor turn is running
    When the Cursor SDK ends the run's request while a write is still in flight
    Then the MC keeps running
    And other threads are unaffected

  # Upstream #32583: steering Cursor lost the prompt it was working on.
  Scenario: Steering Cursor keeps the prompt it was interrupted on
    Given Cursor is working on the user's prompt
    When the user steers it
    Then the interrupted prompt stays in the thread and Cursor gets the steer
  # Upstream #26908: Cursor added its co-author trailer to commits even when its own settings
  # turned attribution off.
  @backlog
  Scenario: Cursor follows its own setting to leave commits unattributed
    Given Cursor's own settings on the MC turn commit and pull request attribution off
    When Cursor commits through HAL-C2
    Then the commit carries no Cursor co-author trailer
  # Upstream #34553: one slow read of Cursor's models flipped the provider to unavailable.
  @mc @plugin-cursor
  Scenario: A read of Cursor's models that times out once is tried again
    Given Cursor's model list does not answer within 15 seconds once
    When the MC checks the Cursor provider
    Then it reads the model list again
    And Cursor is reported unavailable only if the second read times out too
  # Upstream #28018: refreshing the Cursor catalog only merged models so removed models stayed forever.
  @mc @plugin-cursor
  Scenario: A completed Cursor catalog refresh drops models Cursor no longer lists
    Given a previous Cursor refresh listed "old-model"
    When a fresh Cursor model catalog completes without "old-model"
    Then "old-model" is removed from the Cursor model list

  # Upstream #25938: a failed Cursor browser sign-in always showed a generic message instead of the failure reason.
  @mc @plugin-cursor
  Scenario: A failed Cursor sign-in shows why it failed
    Given Cursor browser sign-in fails with a specific error
    When the settings panel shows the sign-in failure
    Then it reports the actual failure reason rather than only a generic retry message
  # Upstream #34421: Cursor usage limits showed both Overall and Cursor Models with identical
  # pooled numbers.
  @backlog @shared @priority-low
  Scenario: Cursor hides a duplicate Overall limit when it matches the pooled Cursor Models limit
    Given Cursor reports an Overall usage window identical to its pooled Cursor Models window
    When the user opens the usage limits
    Then only the Cursor Models limit is shown and the duplicate Overall row is omitted

  # Upstream #28980: steering a live Cursor turn restarted the run instead of steering in place.
  @backlog
  Scenario: Steering a live Cursor turn steers in place and falls back to queueing if declined
    Given a Cursor turn is running
    When the user steers the turn with "Check edge cases too"
    Then the follow-up is sent into the live run without reconnecting
    And if the Cursor runtime declines steering, the message is queued as a normal follow-up

  # Upstream #24540: Cursor recovery listed only the first 50 runs, losing threads with longer history.
  @priority-high
  Scenario: Cursor recovers a restarted thread with more than 50 older runs
    Given a Cursor thread has more than 50 previous runs
    When the MC restarts and reconnects to that thread
    Then recovery follows run-list pagination until it finds the current run

  # Upstream #34794: a Cursor thread moved into a worktree could not resume because Cursor looked
  # up sessions by the new worktree path instead of the original session store directory.
  @priority-high
  Scenario: Cursor resumes a thread moved to a worktree from its original session directory
    Given a Cursor thread started in the project folder and was later moved into a worktree
    When the user sends a follow-up in that thread
    Then Cursor resumes the session from its original session directory

  # hal-c2#3706: the turn named an exit code but neither a signal nor what Cursor printed.
  Scenario Outline: A Cursor process that dies mid-turn says how it ended
    Given Cursor is in the middle of a turn
    When the Cursor process <ends>
    Then the turn's failure is "Cursor <says>"
    And the MC's log gives the same reason on one line

    Examples:
      | ends                                                    | says                                   |
      | is killed with SIGABRT                                  | was terminated by SIGABRT              |
      | exits with code 3                                       | exited with code 3                     |
      | prints "bad key sk-test-12345678" and exits with code 1 | exited with code 1: bad key [redacted] |

  # Upstream #34843: Cursor shell commands buffered stdout and stderr until the command exited.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Cursor shell commands stream output while running
    Given Cursor runs a shell command that prints progress lines before exiting
    Then the thread shows the command's stdout and stderr lines as they arrive
  # Upstream #34999: Cursor hides disable-model-invocation skills from the model catalog, so
  # rewriting $name to /name alone never loaded them; the adapter now appends the skill body.
  @mc @plugin-cursor
  Scenario: User-invoked skills hidden from the model reach the Cursor prompt
    Given a discovered Cursor skill "release" is marked for user invocation only
    When the user sends a prompt invoking "$release" or "/release"
    Then the Cursor prompt includes the skill's instructions with its frontmatter removed

  # Upstream #36323: Cursor shows token usage and context fill.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Cursor shows token usage and context fill
    Given a Cursor turn reports token counts and the model's context limit
    When the user checks the thread's usage
    Then the user sees the token totals and how much of the context window is in use

  # Upstream #36323: a run's token totals are not how full the context is. A run Cursor
  # saved no context fill for leaves its turn without usage, and the thread's room for
  # the next message is estimated from what was sent, as before.
  @mc @priority-high
  Scenario: Cursor's token totals are not taken for its context fill
    Given a Cursor turn reports token counts but no context fill
    When the user checks the thread's usage
    Then the turn has no token usage and the thread's room is estimated from what was sent

  # Upstream #28722: Cursor runs and text generation omitted the model catalog's default model
  # parameters unless the user explicitly changed them.
  @mc
  Scenario: Cursor runs and text generation send the catalog default model parameters
    Given a Cursor model in the catalog declares default model parameters
    When a user starts a Cursor turn or text generation without overriding those parameters
    Then the MC sends the catalog's default parameters to Cursor

  # Upstream #25338: Cursor turns hung or failed ALPN negotiation behind HTTP/1.1-only proxies because network.useHttp1ForAgent from cli-config.json was ignored.
  @mc @plugin-cursor
  Scenario: Cursor honors HTTP/1.1 transport configured in its CLI config
    Given Cursor's "cli-config.json" sets "network.useHttp1ForAgent" to true
    When the MC initializes the Cursor runtime for chat turns or text generation
    Then the Cursor runtime is configured to use HTTP/1.1 transport
    And a missing or false setting leaves the default transport unchanged

  # Upstream #24872: a Cursor thread whose stored model disappeared from the catalog silently reset to Auto and dropped its saved traits on send.
  @backlog @desktop @plugin-cursor
  Scenario: A Cursor thread keeps an unavailable stored model and its options instead of resetting to Auto
    Given an existing Cursor thread has a stored model and reasoning options that are no longer in the current Cursor catalog
    When the user opens the thread and sends another message
    Then the picker shows the stored model as unavailable instead of silently switching to Auto
    And the turn sends with the stored model and options intact

  # Upstream #24505: Cursor project MCP servers defined with ${workspaceFolder} in .cursor/mcp.json failed to start because editor variables were left literal.
  @mc @plugin-cursor
  Scenario: Cursor threads resolve editor variables in project MCP server definitions
    Given a project's ".cursor/mcp.json" defines a stdio MCP server whose command or arguments use "${workspaceFolder}"
    When a Cursor thread starts in that workspace
    Then "${workspaceFolder}" is resolved to the thread's workspace directory and unset "${env:NAME}" references resolve to empty strings
    And the MCP server starts and answers tool calls

  # Upstream #30631: when Cursor emitted a standalone transport failure diagnostic as assistant
  # text, HAL-C2 recognized the failure but replaced the diagnostic text with a generic message.
  @backlog
  Scenario: Cursor preserves recognized transport failure diagnostics when failing a turn
    Given Cursor emits a recognized transport diagnostic such as a closed stream error during a turn
    When the adapter fails the turn with a transport error
    Then the recorded failure keeps Cursor's diagnostic message instead of replacing it with a generic fallback

  # Upstream #30539: Cursor Task subagent progress only appeared after completion because nested
  # tool-call-delta / taskUpdate events were ignored while the child ran.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Cursor streams Task subagent thinking, tools, and text into child threads live
    Given a running Cursor turn spawns a Task subagent and emits live taskUpdate deltas
    When the user opens the child thread while the Task is still running
    Then the child thread displays mid-flight thinking, tool calls, and assistant text live without duplicating them on completion

  # Upstream #31203: Cursor provider snapshots omitted /compact from advertised slash commands,
  # hiding it from the slash menu and disabling the context-meter compact action.
  Scenario: Cursor advertises manual compaction in its provider slash commands
    Given a thread is using the Cursor provider
    When the client inspects Cursor's advertised slash commands
    Then "/compact" is advertised so the slash menu and context-meter compaction action are available

  # Upstream #36918: resuming a stopped Cursor turn was unsupported instead of calling Cursor's
  # native ResumeAction from the latest checkpoint (or replaying if stopped before the first checkpoint).
  @backlog
  Scenario: Resuming a stopped Cursor turn uses Cursor's native resume action
    Given a Cursor turn was stopped after reaching its first checkpoint
    When the user resumes the stopped turn
    Then Cursor continues natively via its resume action from the latest checkpoint without sending a duplicate user message
    And if the turn was stopped before the first checkpoint, resuming replays the original user message

  # Upstream #36752: Cursor model discovery decoded catalog aliases and then dropped them, so
  # prompt links naming an advertised alias fell back to the default model with a warning.
  @mc @plugin-cursor
  Scenario: Cursor model discovery preserves catalog aliases for prompt links
    Given Cursor's model catalog advertises a model alias such as "composer-2"
    When a prompt link selects that Cursor model by its alias
    Then the advertised model is selected without falling back to the default model

  # Upstream #29785: Cursor reports failed shell commands with status "success" and a non-zero
  # exitCode, so stored tool items showed as completed when read via hal_c2_thread_read.
  @mc @plugin-cursor
  Scenario: Cursor shell commands that exit non-zero are recorded as failed
    Given a Cursor turn runs a shell command that returns status "success" with a non-zero exit code
    When the turn item is stored and inspected through the timeline or hal_c2_thread_read
    Then the command execution is recorded as failed rather than completed

  # Cursor's session reports "auto" for a turn picked on auto, never the model auto chose, so
  # the turn cannot say which model answered it.
  @backlog @mc
  Scenario: A Cursor turn on auto records the model auto chose
    Given a Cursor thread on "auto"
    When Cursor answers a turn on a model it chose
    Then the run records that model as the one it ran on
