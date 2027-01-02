# Sources:
#   https://github.com/pingdotgg/t3code/pull/39134
#   https://github.com/pingdotgg/t3code/pull/37894
#   https://github.com/pingdotgg/t3code/pull/30932
#   https://github.com/pingdotgg/t3code/pull/37826
#   https://github.com/pingdotgg/t3code/pull/37829
#   https://github.com/pingdotgg/t3code/pull/39451
#   https://github.com/pingdotgg/t3code/pull/37319
#   https://github.com/pingdotgg/t3code/pull/37300
#   https://github.com/pingdotgg/t3code/pull/36519
#   https://github.com/pingdotgg/t3code/pull/35893
#   https://github.com/hal-c2/hal-c2/issues/4039 (a message to an idle agent that had just exited failed)
#   https://github.com/pingdotgg/t3code/pull/36526
#   https://github.com/pingdotgg/t3code/pull/36430
#   https://github.com/pingdotgg/t3code/pull/36386
#   https://github.com/pingdotgg/t3code/pull/23120
#   https://github.com/pingdotgg/t3code/pull/35401
#   https://github.com/pingdotgg/t3code/pull/36887
#   https://github.com/pingdotgg/t3code/pull/33640
#   https://github.com/pingdotgg/t3code/pull/30492
#   https://github.com/pingdotgg/t3code/pull/21461
#   https://github.com/pingdotgg/t3code/pull/28348
#   https://github.com/pingdotgg/t3code/pull/28375
#   https://github.com/pingdotgg/t3code/pull/34169
#   https://github.com/pingdotgg/t3code/pull/27839
#   https://github.com/pingdotgg/t3code/pull/31074
#   https://github.com/pingdotgg/t3code/pull/24552
#   https://github.com/pingdotgg/t3code/pull/27779
#   https://github.com/pingdotgg/t3code/pull/21460
#   https://github.com/pingdotgg/t3code/pull/29535
#   https://github.com/pingdotgg/t3code/pull/22661
#   https://github.com/pingdotgg/t3code/pull/29221
#   https://github.com/pingdotgg/t3code/pull/29877
#   https://github.com/pingdotgg/t3code/pull/26165
#   https://github.com/pingdotgg/t3code/pull/24734
#   https://github.com/pingdotgg/t3code/pull/27757
#   https://github.com/pingdotgg/t3code/pull/25230
#   https://github.com/pingdotgg/t3code/pull/23939
#   https://github.com/pingdotgg/t3code/pull/15672
#   https://github.com/pingdotgg/t3code/pull/19636
#   https://github.com/pingdotgg/t3code/pull/21007
#   https://github.com/pingdotgg/t3code/pull/22938
#   https://github.com/pingdotgg/t3code/pull/20446
#   https://github.com/pingdotgg/t3code/pull/20882
#   https://github.com/pingdotgg/t3code/pull/17922
#   https://github.com/pingdotgg/t3code/pull/16544
#   https://github.com/pingdotgg/t3code/pull/21103
#   https://github.com/pingdotgg/t3code/pull/16796
#   https://github.com/pingdotgg/t3code/pull/16145
#   https://github.com/pingdotgg/t3code/pull/16448
#   https://github.com/pingdotgg/t3code/pull/10606
#   https://github.com/pingdotgg/t3code/pull/18315
#   https://github.com/pingdotgg/t3code/pull/21507
#   https://github.com/pingdotgg/t3code/pull/21979
#   https://github.com/pingdotgg/t3code/pull/18561
#   https://github.com/pingdotgg/t3code/pull/19367
#   https://github.com/pingdotgg/t3code/pull/17134
#   https://github.com/pingdotgg/t3code/pull/19319
#   https://github.com/pingdotgg/t3code/pull/17414
#   https://github.com/pingdotgg/t3code/pull/17424
#   https://github.com/pingdotgg/t3code/pull/12469
#   https://github.com/pingdotgg/t3code/pull/14752
#   https://github.com/pingdotgg/t3code/pull/14744
#   https://github.com/pingdotgg/t3code/pull/16142
#   https://github.com/pingdotgg/t3code/pull/13651
#   https://github.com/pingdotgg/t3code/pull/12003
#   https://github.com/pingdotgg/t3code/pull/14198
#   https://github.com/pingdotgg/t3code/pull/13368
#   https://github.com/pingdotgg/t3code/pull/13328
#   https://github.com/pingdotgg/t3code/pull/2829
#   docs/user/opencode.md
#   docs/internals/providers.md (OpenCode server per thread, full-access replies once)
#   apps/server-ex/lib/hal_c2/acp.ex (opencode acp, models split into subProvider)
#   apps/server-ex/lib/hal_c2/acp/thread_runtime.ex, apps/server-ex/lib/hal_c2/acp/opencode.ex (rewind, fork)
#   https://github.com/hal-c2/hal-c2/issues/3914 (OpenCode 2; its source: anomalyco/opencode v2.4.5,
#   packages/cli/src/commands/commands.ts, packages/cli/src/acp/service.ts)
#   apps/server/src/provider/Layers/OpenCodeProvider.ts, apps/server/src/provider/Drivers/OpenCodeDriver.ts
#   apps/server/src/provider/opencodeRuntime.ts, apps/server/src/provider/OpenCodeServerOwner.ts
#   apps/server/src/orchestration-v2/Adapters/OpenCodeAdapterV2.ts
#   apps/server-ex/priv/model-manifest.json (compatibility: opencode ranges)
#   apps/server/src/provider/providerCompatibility.ts
#   apps/server/src/provider/Layers/openCodeUsageLimits.ts, apps/server/src/textGeneration/OpenCodeTextGeneration.ts
#   https://github.com/pingdotgg/t3code/pull/14978
#   https://github.com/pingdotgg/t3code/pull/22596
#   https://github.com/pingdotgg/t3code/pull/26182
#   https://github.com/pingdotgg/t3code/pull/26302
#   https://github.com/pingdotgg/t3code/pull/23591
#   https://github.com/pingdotgg/t3code/pull/23598
#   https://github.com/pingdotgg/t3code/pull/23270
#   https://github.com/pingdotgg/t3code/pull/28294
#   https://github.com/pingdotgg/t3code/pull/28372
#   https://github.com/pingdotgg/t3code/pull/29301
#   https://github.com/pingdotgg/t3code/pull/29762
#   https://github.com/pingdotgg/t3code/pull/30643
#   https://github.com/pingdotgg/t3code/pull/30201
#   https://github.com/pingdotgg/t3code/pull/29326
#   https://github.com/pingdotgg/t3code/pull/29765
#   https://github.com/pingdotgg/t3code/pull/29824
#   https://github.com/pingdotgg/t3code/pull/27677
#   https://github.com/pingdotgg/t3code/pull/32434
#   https://github.com/pingdotgg/t3code/pull/33758
#   https://github.com/pingdotgg/t3code/commit/71a1c49b75a209284ea24617e6a4b0cc339390e7
#   https://github.com/pingdotgg/t3code/pull/34089
#   https://github.com/pingdotgg/t3code/commit/ed52af3a478652c55aeaaf5a64bbf6584dd6a0b4
#   https://github.com/pingdotgg/t3code/pull/22839
#   https://github.com/pingdotgg/t3code/pull/26743
#   https://github.com/pingdotgg/t3code/pull/19000
#   https://github.com/pingdotgg/t3code/pull/24585
#   https://github.com/pingdotgg/t3code/pull/34840
#   https://github.com/pingdotgg/t3code/pull/34606
#   https://github.com/pingdotgg/t3code/pull/35049
#   https://github.com/pingdotgg/t3code/pull/35084
#   https://github.com/pingdotgg/t3code/pull/35384
#   https://github.com/pingdotgg/t3code/pull/35432
#   https://github.com/pingdotgg/t3code/pull/34959
#   https://github.com/pingdotgg/t3code/pull/34961
#   https://github.com/pingdotgg/t3code/pull/30263
#   https://github.com/pingdotgg/t3code/pull/25596
#   https://github.com/pingdotgg/t3code/pull/35272
#   https://github.com/pingdotgg/t3code/pull/24701
#   https://github.com/pingdotgg/t3code/pull/36523
#   https://github.com/hal-c2/hal-c2/issues/3706 (a process that died mid-turn lost its exit code, signal and last words)

@plugin-opencode @mc
Feature: OpenCode
  OpenCode reaches the models of every upstream provider it is connected to. The MC
  runs OpenCode locally, or connects to an OpenCode server the user already runs.

  Background:
    Given a connected environment with the project "shop"

  Scenario: OpenCode does nothing until the user enables it
    Given OpenCode is installed but not enabled
    When the MC starts
    Then no OpenCode process is started

  Scenario: OpenCode lists the models of its connected providers
    Given OpenCode is connected to OpenAI and Anthropic
    When the user enables OpenCode
    Then the model picker offers the OpenAI and Anthropic models through OpenCode
    And each model is grouped under its upstream provider

  # Upstream #16448: a freshly started OpenCode server's first, partial model list was cached;
  # the catalog now settles first.
  Scenario: OpenCode's model list is not cut short by a server still starting
    Given a newly started OpenCode server first reports only some of its models
    When the MC lists OpenCode's models
    Then every model OpenCode lists once it settles is offered without a refresh

  # Upstream #17424: OpenCode 2 lost the provider beside each model, so one model offered by
  # two subscriptions read the same twice.
  @mc @shared @mobile @backlog-desktop @backlog-mobile @priority-low
  Scenario Outline: A model offered by two OpenCode providers says which one it bills
    Given OpenCode 2 is connected to <provider>, which names itself "<name>" and lists "Step 5 Preview Free"
    When the user opens the model picker
    Then "Step 5 Preview Free" from it reads "<label>"
    And searching the picker for "<search>" finds it

    Examples:
      | provider          | name         | label                                       | search       |
      | OpenCode Zen      | OpenCode Zen | OpenCode Zen                                | Zen          |
      | OpenRouter        | OpenRouter   | OpenCode · OpenRouter                       | OpenRouter   |
      | OpenCode itself   | OpenCode     | OpenCode                                    | Step 5       |
      | OpenCode Go       | (blank)      | OpenCode · opencode-go                      | opencode-go  |

  @mc
  Scenario: OpenCode's models are still listed when it cannot name its providers
    Given OpenCode 2 lists its models but its list of providers cannot be read
    When the MC checks OpenCode's status
    Then its models are offered, each with its provider's id

  # Upstream #23939: a failed version check or model list left OpenCode unusable until the user
  # refreshed providers.
  @mc
  Scenario: An OpenCode whose models could not be read is checked again until it recovers
    Given an installed and enabled OpenCode whose model list could not be read
    When the provider health check interval passes
    Then the MC reads OpenCode's models again, each interval, until they are listed
    And the reason each read failed is in the MC's log

  # Upstream #23939: a server that rejects the password is marked signed out and not retried.
  @mc @priority-low
  Scenario: An OpenCode server that rejects the MC's password is not retried
    Given an OpenCode server refuses the MC's password
    Then OpenCode is shown as signed out
    And the MC does not keep retrying it in the background

  Scenario: OpenCode is only offered when the opencode command is installed
    Given the opencode command is not installed on the MC
    When the user opens the list of agents to enable
    Then OpenCode is not offered

  Scenario: OpenCode permission requests become approvals
    Given the thread runs OpenCode with approval required
    When OpenCode asks to edit a file
    Then the user is asked to approve it

  Scenario: OpenCode in full access is never asked about anything
    Given the thread runs OpenCode with full access
    When OpenCode asks to run a command
    Then the request is granted without asking the user

  Scenario: OpenCode writes thread titles and commit messages
    Given OpenCode is picked for text generation
    When a new thread needs a title
    Then OpenCode writes it with every tool refused

  # Upstream #23598: the 3-minute limit started only after OpenCode answered the session and prompt.
  # Upstream #28372: OpenCode 1.x had no limit at all and kept generating after the MC gave up.
  Scenario: An OpenCode title that never comes back fails within three minutes
    Given OpenCode is picked for text generation
    And OpenCode accepts the request but never answers it
    When a new thread needs a title
    Then within three minutes the title fails with "OpenCode did not finish generating in time."
    And OpenCode is told to stop generating it

  # Upstream #23598: the interrupt after a timeout had no deadline of its own.
  @priority-low
  Scenario: An OpenCode generation that times out is not held up by a stalled interrupt
    Given an OpenCode title generation reached its three-minute limit
    And OpenCode does not answer the request to stop it
    When five more seconds pass
    Then the title has failed with "OpenCode did not finish generating in time."

  # Upstream #23591: a reconnect mid-reply replaced the text already streamed with what came after.
  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own; the
  # reply comes on that connection, with no event stream to reconnect (#1299).
  @dropped @priority-high
  Scenario: An OpenCode reply keeps its streamed text across an event stream reconnect
    Given OpenCode has streamed one paragraph and part of a second
    When OpenCode's event stream drops and the MC reconnects
    And OpenCode streams the rest of the second paragraph
    Then the reply shows both whole paragraphs

  # Upstream #28294: each OpenCode 1.x title, branch name or commit message left a "T3 Code"
  # session behind in the user's OpenCode history.
  @priority-low
  Scenario Outline: An OpenCode text generation leaves no session behind
    Given OpenCode is picked for text generation
    When OpenCode writes a commit message and <ends>
    Then OpenCode's session history has no session for that generation

    Examples:
      | ends              |
      | it succeeds       |
      | it fails          |
      | the user cancels it |

  # Upstream #10606: a cancelled OpenCode text generation kept running; it is now aborted.
  @priority-low
  Scenario: A cancelled OpenCode title or commit message stops OpenCode generating it
    Given OpenCode is writing a commit message
    When the user cancels it
    Then OpenCode stops generating it
    And another generation on the same server still finishes

  # Upstream #29877: a failed OpenCode 1.x generation copied the model provider's raw text into
  # its error, sometimes only "<none>"; known failures now get fixed explanations.
  @priority-low
  Scenario Outline: An OpenCode text generation the model provider fails says why in plain words
    Given OpenCode 1.x is picked for text generation
    When OpenCode writes a commit message and the model provider fails with <failure>
    Then the commit message fails with "<explanation>"
    And the error carries none of the model provider's own text

    Examples:
      | failure                    | explanation                                                                                     |
      | a sign-in error            | The model provider rejected the credentials. Check the provider's sign-in or API key in OpenCode. |
      | HTTP 403                   | The model provider rejected the credentials. Check the provider's sign-in or API key in OpenCode. |
      | HTTP 429                   | The model provider's usage or rate limit was reached. Try again later.                          |
      | a context overflow         | The prompt is too long for the selected model's context window.                                 |
      | an aborted message         | OpenCode stopped the generation.                                                                |
      | HTTP 502                   | The model provider failed the request (HTTP 502).                                               |
      | an error body of "<none>"  | OpenCode could not generate the text.                                                           |

  Scenario: Refreshing providers picks up a changed OpenCode login
    Given the user connected a new upstream provider in OpenCode
    When the user refreshes provider status
    Then the new provider's models are offered

  Scenario: OpenCode older than the supported version is refused
    Given the installed OpenCode is older than 1.14.19
    When the user enables OpenCode
    Then OpenCode is shown as too old with the version to upgrade to

  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own, so its
  # threads cannot run on a server elsewhere (#1299).
  @dropped
  Scenario: OpenCode can use an external server
    Given the user runs an OpenCode server elsewhere
    When the user sets its URL and password on the OpenCode instance
    Then OpenCode threads run on that server

  # Upstream #30932: an external OpenCode 2 server was asked for its models in a folder only the environment has.
  # Dropped with the external server above: OpenCode threads run on a local OpenCode of their own (#1299).
  @dropped
  Scenario: An OpenCode 2 server on another machine lists its models
    Given the OpenCode instance points at an OpenCode 2 server on a machine without the MC's folders
    When the user refreshes provider status
    Then the server's models are listed

  # Upstream #25230: health checks and session requests left out the configured password.
  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own, so its
  # threads cannot run on a server elsewhere. The MC does check one with its password ("An OpenCode
  # server that rejects the MC's password is not retried") (#1299).
  @dropped @priority-high
  Scenario: A password-protected OpenCode server is checked and used with its password
    Given the OpenCode instance points at a server that requires the password the user set
    When the user starts an OpenCode thread
    Then the server's health check and the thread's session both use that password
    And the thread runs
    But a server the user set up elsewhere is never sent the MC's own OpenCode password

  # Upstream #20446: the OpenCode server password moves to the secret store and is never read back.
  @priority-high
  Scenario: The external OpenCode server's password is kept as a secret
    Given the user saved a password for the external OpenCode server
    When a client reads the settings or is told they changed
    Then the password is not in what it receives, only that one is stored
    And the password is not written to the settings file
    And saving other settings keeps the stored password

  # Upstream #20446: a password saved in plain text by an older version moves to the secret store.
  @priority-high
  Scenario: An OpenCode password saved in plain text moves to the secret store
    Given the settings file holds the OpenCode server password in plain text
    When the MC reads the settings
    Then the password is kept in the secret store and removed from the settings file
    And OpenCode still reaches the external server with it

  Scenario: A wrong password for an external OpenCode server is explained
    Given the OpenCode instance points at a server with the wrong password
    When the user refreshes provider status
    Then OpenCode says the server rejected authentication and to check the URL and password

  Scenario: An unreachable external OpenCode server is explained
    Given the OpenCode instance points at a server that is not running
    When the user refreshes provider status
    Then OpenCode says it could not reach the server at that URL

  Scenario: Clearing the server URL goes back to a local OpenCode
    Given the OpenCode instance uses an external server
    When the user clears the server URL
    Then OpenCode threads run on a local OpenCode again

  Scenario: OpenCode with no connected providers is a warning
    Given OpenCode has no upstream providers connected
    When the user refreshes provider status
    Then OpenCode is shown with a warning that no providers are connected

  # Health states of OpenCodeProvider.ts (probeFailureMessage, version probe).
  Scenario Outline: A local OpenCode that cannot run explains why
    Given the opencode command fails with <failure>
    When the user refreshes provider status
    Then OpenCode is shown with the message "<message>"

    Examples:
      | failure                     | message                                                                                                                      |
      | an invalid code signature   | macOS killed the OpenCode process due to an invalid code signature. The binary may be corrupted — try reinstalling OpenCode. |
      | a macOS quarantine block    | macOS is blocking the OpenCode binary (quarantine). Run `xattr -d com.apple.quarantine $(which opencode)` to fix this.       |
      | the command not being found | OpenCode CLI (`opencode`) is not installed or not on PATH.                                                                   |

  # Upstream #17922: OpenCode starts are retried briefly when the shared database is locked.
  Scenario: An OpenCode start that finds its database locked is tried again
    Given another OpenCode is holding the shared database
    When an OpenCode session starts and its database is locked
    Then the start is tried again up to three times, a quarter of a second apart
    And a start that fails on its configuration is not retried

  @priority-low
  Scenario: An OpenCode whose version cannot be read is refused
    Given the opencode command prints no version
    When the user refreshes provider status
    Then OpenCode says it could not determine the version and that 1.14.19 or newer is required

  @priority-low
  Scenario: An OpenCode version check that does not finish is reported
    Given the opencode version check does not finish in time
    When the user refreshes provider status
    Then OpenCode says its CLI version probe timed out

  # Upstream #16544: a slow OpenCode version check gets ten seconds.
  Scenario: A slow OpenCode version check is given ten seconds
    Given OpenCode runs through a wrapper that takes six seconds to report its version
    When the MC checks OpenCode
    Then OpenCode is shown as available

  @priority-low
  Scenario: A disabled OpenCode with a server URL says the URL is kept
    Given OpenCode is turned off and its instance has a server URL
    When the user opens the provider list
    Then OpenCode is shown with the message "OpenCode is disabled in HAL-C2 settings. A server URL is configured."

  @priority-low
  Scenario: An OpenCode that has not been checked yet says so
    Given the MC has just started and has not checked OpenCode yet
    When the user opens the provider list
    Then OpenCode is shown with a warning that its status has not been checked in this session yet

  Scenario Outline: OpenCode approvals follow the access mode
    Given the thread runs OpenCode in <mode>
    When OpenCode wants to <action>
    Then it is <outcome>

    Examples:
      | mode              | action                  | outcome                   |
      | approval required | read a source file      | allowed without asking    |
      | approval required | read the .env file      | asked for approval        |
      | approval required | read .env.example       | allowed without asking    |
      | approval required | edit a file             | asked for approval        |
      | auto-accept edits | edit a file             | allowed without asking    |
      | auto-accept edits | run a command           | asked for approval        |
      | full access       | work outside the project| allowed without asking    |

  # Upstream #26182: an OpenCode session kept the rules it was created with, so a thread moved
  # from full access to approval required was never asked. #26302 does the same for subagents,
  # which keep their own limits such as not delegating further.
  # Upstream #26302: subagent sessions follow the thread's access mode too, keeping their own limits.
  @priority-high
  Scenario Outline: Changing the access mode of an OpenCode thread changes what its sessions are asked
    Given the thread started OpenCode in full access and <session> exists
    When the user changes the thread to approval required and sends a message
    Then OpenCode is asked for approval before <session> runs a command
    And a subagent session still cannot start subagents of its own

    Examples:
      | session                                         |
      | the thread's own session                        |
      | a subagent session the thread started           |
      | a subagent session the thread later resumes     |

  Scenario Outline: OpenCode approval decisions
    Given OpenCode asked to run a command
    When the user answers <decision>
    Then OpenCode <result>

    Examples:
      | decision              | result                                          |
      | allow once            | runs it this time only                          |
      | allow for the session | runs matching commands without asking again     |
      | decline               | does not run it                                 |

  Scenario: OpenCode reasoning variants and agents are offered as options
    When the user opens the options for an OpenCode model
    Then the model's reasoning variants are offered
    And OpenCode's primary agents are offered with "build" as the default

  # Upstream #39451: a discovered model's "xhigh" variant was shown as "Xhigh".
  @backlog @mc @shared @priority-low
  Scenario: OpenCode's "xhigh" reasoning variant reads "Extra High"
    Given OpenCode reports a model with the reasoning variants "high" and "xhigh"
    When the user opens the options for that model
    Then the variants read "High" and "Extra High"
    And a turn sent with "Extra High" asks OpenCode for the variant "xhigh"

  Scenario: OpenCode plan mode uses OpenCode's plan agent
    When the user switches an OpenCode thread to plan mode
    Then the turn runs with OpenCode's plan agent

  # OpenCode keeps the agent and variant a turn set for the session's later turns, so taking
  # them off the thread has to set them back, or the next turn runs on the old ones.
  Scenario: An OpenCode agent and variant taken off the thread go back to the session's own
    Given an OpenCode session that opened on the agent "build" and the "low" variant
    When a turn runs with the agent "reviewer" and the "high" variant and the next with neither
    Then the next turn sets the agent back to "build" and the variant back to "low"

  # OpenCode reports its options as a turn changes them; what the session opened on stays the same.
  Scenario: An OpenCode agent and variant taken off the thread go back even after OpenCode reports its options
    Given an OpenCode session that opened on the agent "build" and the "low" variant
    And OpenCode reports its options in the middle of each turn
    When a turn runs with the agent "reviewer" and the "high" variant and the next with neither
    Then the next turn sets the agent back to "build" and the variant back to "low"

  # Variants belong to a model, so the variant the session opened on goes back only on that model.
  Scenario: An OpenCode turn on another model is not sent a variant that model does not offer
    Given an OpenCode session that opened on "anthropic/claude-sonnet-4" at the "max" variant
    When a turn runs on a model that offers no "max" variant, with no variant chosen
    Then the turn runs and OpenCode is not asked for the "max" variant

  # Each model has its own variant, the one OpenCode reports when the session first lands on it.
  Scenario: A variant taken off the thread goes back to the turn's model's own on a model the session did not open on
    Given an OpenCode session that opened on "anthropic/claude-sonnet-4" at the "max" variant
    When a turn runs on another model at the "high" variant and the next on it with none
    Then the next turn sets the variant back to "medium", that model's own

  Scenario: An OpenCode turn can be steered while it runs
    Given an OpenCode turn is running
    When the user sends a follow-up message
    Then OpenCode receives the message during the running turn

  # Upstream #23270: a steer to OpenCode 1.x sent only the text, so the rest of the turn ran with
  # OpenCode's default agent, no reasoning variant and none of HAL-C2's instructions.
  @priority-high
  Scenario: A steer keeps the OpenCode turn's agent, variant and instructions
    Given an OpenCode turn is running with the agent "reviewer" and the "high" variant in plan mode
    When the user steers the OpenCode turn with "check the tests too"
    Then the rest of the turn still runs with the agent "reviewer" and the "high" variant
    And OpenCode still has HAL-C2's plan mode instructions

  Scenario: A message sent as an OpenCode turn ends is answered in that turn
    Given an OpenCode turn is running that ends as it is steered
    When the user sends a follow-up message
    Then OpenCode's answer to the message is the turn's

  Scenario: A message OpenCode answers after the turn's loop failed ends the turn with its answer
    Given an OpenCode turn is running that fails as it is steered
    When the user sends a follow-up message
    Then OpenCode's answer to the message is the turn's

  Scenario: A message whose own OpenCode loop fails fails the turn
    Given an OpenCode turn is running that ends as it is steered
    When the user steers the OpenCode turn with "look here, its loop fails"
    Then the OpenCode turn fails with "The steer's loop failed"

  Scenario: Stopping an OpenCode turn ends it while a message sent into it goes unanswered
    Given an OpenCode turn is running that ends as it is steered
    And the user steers the OpenCode turn with "this is never answered"
    And the user steers the OpenCode turn with "this keeps working"
    And OpenCode answers the turn's prompt and the message in a loop of its own
    When the user stops the turn
    Then the OpenCode turn is interrupted

  # Upstream #29762: OpenCode 1.x rewrites a tool it stopped as an error, so every running command,
  # edit or subagent read as failed, and a stopped edit showed "Tool execution aborted" as its diff.
  @priority-high
  Scenario Outline: A <tool> running when an OpenCode turn is stopped shows as interrupted
    Given an OpenCode 1 turn is running <tool>
    When the user stops the turn
    Then <tool> shows as interrupted, not failed
    And no error text is shown as its output or diff

    Examples:
      | tool                |
      | a command           |
      | a file edit         |
      | a subagent task     |

  # Upstream #30643: an edit replacing text with nothing, or with only whitespace, lost its before
  # and after text, so its diff had no after state.
  @priority-low
  Scenario Outline: An OpenCode edit that <change> keeps its before and after text
    Given an OpenCode turn made an edit that <change>
    When the user opens the edit's diff
    Then the diff shows the text before and the text after, empty or blank as it is

    Examples:
      | change                                |
      | deletes text                          |
      | replaces text with only spaces        |
      | writes an empty file                  |

  Scenario: A running OpenCode command shows what it runs and its output so far
    Given an OpenCode turn is running
    Then the running command reads "ls" with the output "a.txt"

  Scenario: Reverting an OpenCode turn rewinds OpenCode's session
    Given an OpenCode thread with three turns
    When the user reverts to the end of the first turn
    Then OpenCode's session is rewound to that point

  Scenario: Forking an OpenCode thread forks OpenCode's session
    Given an OpenCode thread with three turns
    When the user forks from the second turn
    Then the new thread continues from a fork of OpenCode's session

  # Upstream #29221: OpenCode 2.2.5 compactions lack a field the bundled client required, so every
  # send of a fork from a compacted thread failed with an empty error.
  @priority-high
  Scenario: Forking an OpenCode thread whose session was compacted forks OpenCode's session
    Given an OpenCode 2.2 thread with three turns whose session OpenCode compacted
    When the user forks from the second turn and sends a message
    Then the new thread continues from a fork of OpenCode's session

  # Upstream #22661: OpenCode 2.1 compactions lack a field the bundled client required, so reading
  # the session's history failed before the revert was asked for.
  @priority-high
  Scenario: Reverting an OpenCode 2.1 thread whose session was compacted rewinds OpenCode's session
    Given an OpenCode 2.1 thread with three turns whose session OpenCode compacted
    When the user reverts to the end of the first turn
    Then OpenCode's session is rewound to that point

  # hal-c2#3914: OpenCode 2's `opencode acp` has no server beside it and refuses to start when
  # asked for one, so no thread could start on it.
  @priority-high
  Scenario: A thread on OpenCode 2 goes on in its session after the MC restarts
    Given a thread on OpenCode 2 with three turns
    When the MC restarts
    Then the thread's next message goes on in the same OpenCode session

  # OpenCode 2 cannot cut a session at a message.
  @priority-high
  Scenario: Reverting a thread on OpenCode 2 starts a new session with the turns kept
    Given a thread on OpenCode 2 with three turns
    When the user reverts to the end of the first turn
    Then the thread's next message starts a new OpenCode session that is told only the first turn

  Scenario: Forking a thread on OpenCode 2 from its latest turn forks OpenCode's session
    Given a thread on OpenCode 2 with three turns
    When the user forks from the latest turn
    Then the new thread continues in a copy of the whole OpenCode session

  Scenario: Forking a thread on OpenCode 2 from an earlier turn starts from the thread's history
    Given a thread on OpenCode 2 with three turns
    When the user forks from the second turn
    Then the new thread starts a new OpenCode session that is told only the first two turns
    And the new thread's timeline shows that it was handed the history

  @priority-high
  Scenario: A thread begun on OpenCode 1 goes on in its session after an update to OpenCode 2
    Given an OpenCode thread with three turns
    And OpenCode is updated to version 2
    When the MC restarts
    Then the thread's next message goes on in the same OpenCode session

  Scenario: OpenCode Go limits are shown for a local OpenCode
    Given OpenCode is signed in to OpenCode Go and runs locally
    When the user opens the limits view
    Then OpenCode Go shows its session, weekly and monthly windows

  # Upstream #27757: one timed-out usage read at startup left Go limits unavailable until restart,
  # though OpenCode itself was ready and signed in.
  @priority-low
  Scenario: OpenCode Go limits come back after a usage read times out at startup
    Given OpenCode is signed in to OpenCode Go and runs locally
    And reading its Go usage timed out when OpenCode started
    When the next health check comes round
    Then the Go usage is read again without restarting OpenCode
    And OpenCode Go shows its session, weekly and monthly windows

  # Upstream #26165: a Go key replaced in OpenCode 2 lived only in its credential store, so usage used the old key.
  @priority-low
  Scenario: OpenCode Go limits use a Go key replaced in OpenCode 2
    Given a local OpenCode 2 whose Go key was replaced after it imported "auth.json"
    And the key left in "auth.json" has expired
    When the user opens the limits view
    Then OpenCode Go shows its session, weekly and monthly windows
    And the user is not told "OpenCode Go could not read usage."

  # Upstream #36519: OpenCode 2 reports no limits for an account with only a Go key, and that
  # empty answer stopped the Go key from being asked.
  @backlog
  Scenario: OpenCode Go limits are shown for an OpenCode 2 that holds only a Go key
    Given a local OpenCode 2 is signed in with an OpenCode Go key and no Console workspace
    When the user opens the limits view
    Then OpenCode Go shows its session, weekly and monthly windows

  # Upstream #21007: OpenCode 2 running Go through a Console API key showed "could not read usage".
  @priority-low
  Scenario: OpenCode Go limits are read through a connected Console API key
    Given a local OpenCode runs Go through a connected Console API key
    And its separate OpenCode Go key has expired
    When the user opens the limits view
    Then OpenCode Go shows its windows read through the Console API key

  # Upstream #19636: a probe timeout cached an empty command list for good.
  @mc @priority-low
  Scenario: OpenCode's workspace commands are read again after a probe times out
    Given OpenCode's workspace command list did not arrive within ten seconds
    When the MC checks OpenCode again
    Then the commands it read before are still offered
    And the command list is asked for again

  # Upstream #15672: OpenCode 2 waiting to retry a failed model request looked silently busy.
  Scenario: An OpenCode turn waiting to retry its model request says so
    Given an OpenCode turn is running
    When OpenCode schedules a retry of a failed model request
    Then the turn shows one retry row that updates with each attempt
    And the row settles when the request recovers, fails or is interrupted

  # Upstream #18315: OpenCode's quota and rate-limit stops read as provider errors; they are now
  # usage limits, with no reset time made up.
  Scenario Outline: An OpenCode stop for <reason> shows as a usage limit
    Given an OpenCode turn is running
    When OpenCode stops it for <reason>
    Then the turn shows it hit a usage limit, not a provider error
    And no reset time is given

    Examples:
      | reason             |
      | an exhausted quota |
      | a rate limit       |

  # Upstream #29301: a spent Claude plan used through OpenCode's Claude provider failed as a plain
  # provider error, so Snooze until reset and auto-resume never turned on.
  Scenario Outline: A Claude plan limit reached through OpenCode is a usage limit
    Given an OpenCode turn is running on OpenCode's Claude provider
    When OpenCode fails it with "<message>"
    Then the turn shows it hit a usage limit <reset>

    Examples:
      | message                                                                          | reset                                 |
      | You've hit your weekly limit · resets 9pm Resets at 2026-11-02T20:00:00.000Z.     | that resets at 2026-11-02T20:00:00Z   |
      | You've hit your weekly limit · resets 9pm                                         | with no reset time given              |

  # Upstream #22596: a quota stop that is a payment problem (HTTP 402) is not a usage limit.
  Scenario Outline: An OpenCode quota stop shows as a usage limit only when it is one
    Given an OpenCode turn is running
    When OpenCode stops it for its quota with status <status> and the message "<message>"
    Then the turn shows <shown>

    Examples:
      | status | message                      | shown                                              |
      | 429    | Too many requests            | it hit a usage limit                               |
      | 402    | Add credits to keep going    | a provider error saying "Add credits to keep going" |

  Scenario: OpenCode Go limits are unsupported on an external server
    Given the OpenCode instance uses an external server
    When the user opens the limits view
    Then OpenCode's limits are shown as unsupported

  Scenario: An existing thread keeps its OpenCode model when it leaves the catalog
    Given an OpenCode thread uses a model that OpenCode no longer lists
    When the user opens the thread
    Then the thread still shows its model
    And if OpenCode rejects the model the user can pick another and retry

  Scenario: Deleting a thread whose OpenCode turn was interrupted before its message was sent
    Given the user sent a message to an OpenCode thread
    And the turn was interrupted before OpenCode received the message
    When the user deletes the thread
    Then the thread is deleted
    And the user can start a new thread straight away

  Scenario: An OpenCode older than the supported range is flagged as known broken
    Given OpenCode 1.14.10 is installed
    When the MC checks its providers
    Then OpenCode is reported as a known broken version for this HAL-C2 release
    And the user is told to use OpenCode 1.14.19 or newer

  # #3914: threads run on OpenCode 2, so it is not reported as broken and nobody is told to downgrade.
  @dropped @priority-low
  Scenario: An OpenCode 2 or later is flagged as known broken with 1.14.19 to downgrade to
    Given OpenCode 2.0.3 is installed
    When the MC checks its providers
    Then OpenCode is reported as a known broken version for this HAL-C2 release
    And the user is told to downgrade to OpenCode 1.14.19

  # #3914: OpenCode 2 is supported, so there is no downgrade notice to show before the error.
  @dropped @shared @priority-low
  Scenario: A broken OpenCode version's notice is shown even when OpenCode also reports an error
    Given OpenCode 2.0.3 is installed and its inventory times out
    When the user opens the provider settings
    Then the compatibility notice with the downgrade advice is shown before the timeout
    And an unauthenticated OpenCode still shows its authentication error

  Scenario: OpenCode in the supported range carries no compatibility warning
    Given OpenCode 1.14.19 is installed
    When the MC checks its providers
    Then OpenCode carries no compatibility warning

  # OpenCode has no background tasks; its subagents finish inside the turn.
  Scenario: A command OpenCode leaves running ends with its turn
    When OpenCode ends a turn with a command still running
    Then the command it left running ends with the turn

  @priority-low
  Scenario: A current OpenCode server is accepted as ready
    Given the MC starts an OpenCode server of the supported version
    When OpenCode reports that the server is ready
    Then the first prompt is sent to it

  Scenario: An OpenCode event stream that ends fails the turn
    Given an OpenCode turn is streaming
    When the event stream ends unexpectedly
    Then the turn fails saying OpenCode was terminated by SIGKILL
    And the thread takes the next message

  # Upstream #30201: a server that accepted the event request but never answered it held the session
  # open for about five minutes, since the 45-second silence limit starts only after an answer.
  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own, and a
  # session opens on that connection, with no event stream request to wait for (#1299).
  @dropped
  Scenario: An OpenCode event stream that is never answered fails within 10 seconds
    Given OpenCode 2 takes the event stream request and never answers it
    When the MC opens an OpenCode session or reconnects its event stream
    Then the attempt fails after 10 seconds
    And the session is cleaned up or reconnects as it would after any failed attempt

  # Upstream #39134: five stalled attempts to reopen the event stream failed every thread of a server that was only slow.
  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own, with no
  # event stream to reopen (#1299).
  @dropped
  Scenario: A slow OpenCode server keeps its turns while its event stream is reopened
    Given the event stream of a running OpenCode turn was lost
    And OpenCode's server is alive but answers nothing for two minutes
    When the server answers again
    Then the event stream is reopened
    And the turn ends as OpenCode's history says it did

  Scenario: An idle report for an earlier prompt does not end a later run
    Given two OpenCode prompts were sent close together
    When OpenCode reports the first prompt idle
    Then the second run is still working

  Scenario: Stopping an OpenCode run stops its descendant processes
    Given an OpenCode run has descendant processes
    When the user stops the run
    Then the descendant processes are asked to stop
    And the MC reports any that could not be stopped

  Scenario: An OpenCode server whose owner crashed is stopped
    Given an OpenCode server was started for a thread
    When the provider process that owned it crashes
    Then the OpenCode server is stopped
    And no OpenCode process stays owned by the thread

  # Upstream #21103: on Windows npm's shim is bypassed so OpenCode's server is a direct child
  # that the system ends when the server is killed, hard kill included.
  @backlog @priority-low
  Scenario: An OpenCode server does not outlive a killed MC
    Given the MC started an OpenCode server installed through npm
    When the MC is killed without shutting down
    Then the OpenCode server stops too

  # OpenCodeServerOwner.ts: one lazy local server per instance, shared by status checks,
  # model listing and text generation, stopped 30 seconds after its last user.
  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own; a status
  # check or a title starts one of its own, so no server is shared or kept warm (#1299).
  @dropped
  Scenario: Status checks and title writing share one local OpenCode server
    Given OpenCode runs locally
    When the MC refreshes OpenCode's status and a thread title is written at the same time
    Then both use the same OpenCode server process

  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own; a status
  # check or a title starts one of its own, so no server is shared or kept warm (#1299).
  @dropped @priority-low
  Scenario: An OpenCode server nobody uses is stopped after 30 seconds
    Given the MC started a local OpenCode server for a status check
    When 30 seconds pass without anything using it
    Then the OpenCode server is stopped

  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own; a status
  # check or a title starts one of its own, so no server is shared or kept warm (#1299).
  @dropped @priority-low
  Scenario: Using the OpenCode server again keeps it from being stopped
    Given a local OpenCode server is waiting to be stopped as idle
    When a thread title needs it before the 30 seconds pass
    Then the server is kept and used

  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own; a status
  # check or a title starts one of its own, so no server is shared or kept warm (#1299).
  @dropped @priority-low
  Scenario: A local OpenCode server that exited is started again on next use
    Given the local OpenCode server exited on its own
    When the MC refreshes OpenCode's status
    Then a new OpenCode server is started for it

  # Upstream #19367: a tool killed for memory no longer stops every OpenCode thread.
  @priority-high
  Scenario: A tool killed for using too much memory stops only its own thread's turn
    Given two threads run on the same local OpenCode server
    When a tool in the first thread is killed for using too much memory
    Then the first thread's turn says the tool was killed
    And the second thread keeps working

  # OpenCodeAdapterV2.ts: OpenCode has no sandbox, so its permission rules are the only guard.
  Scenario Outline: OpenCode tools that never need approval
    Given the thread runs OpenCode in approval required
    When OpenCode wants to <action>
    Then it is allowed without asking

    Examples:
      | action                       |
      | ask the user a question      |
      | search file names            |
      | search file contents         |
      | use the language server      |
      | update its to-do list        |
      | start a subagent             |
      | load a skill                 |

  @backlog
  Scenario Outline: OpenCode running where nobody can approve
    Given an OpenCode run that no user can answer and that <network> use the network
    When OpenCode wants to <action>
    Then it is <outcome>

    Examples:
      | network | action                      | outcome |
      | may     | read the .env file          | denied  |
      | may     | read .env.example           | allowed |
      | may     | run a command               | denied  |
      | may     | fetch a web page            | allowed |
      | may not | fetch a web page            | denied  |
      | may not | search the web              | denied  |

  @backlog
  Scenario: OpenCode running where nobody can approve may use the extra folders it was given
    Given an OpenCode run that no user can answer may write to the project and to one folder outside it
    When OpenCode works in that folder
    Then it is allowed
    And work in any other folder outside the project is denied

  Scenario: An OpenCode subagent works under the thread's access mode
    Given the thread runs OpenCode in approval required
    When an OpenCode subagent wants to edit a file
    Then the user is asked for approval in the parent thread
    And the subagent keeps the limits its own agent adds

  Scenario: A request from a subagent OpenCode has not announced yet is not lost
    Given an OpenCode subagent asks for approval before OpenCode says which run it belongs to
    When OpenCode names the subagent's parent shortly after
    Then the approval reaches the thread that started the subagent

  Scenario: The question OpenCode asks is not also shown as a tool call
    When OpenCode asks the user a question
    Then the thread shows the question to answer
    And no separate tool entry for it

  # Upstream #20882: OpenCode's multi-select and custom-answer flags are kept
  @shared @backlog-desktop @backlog-mobile
  Scenario: An OpenCode question keeps how it may be answered
    Given OpenCode asks a question that allows several answers and no typed answer
    When the user answers it
    Then several options can be picked
    And no typed answer is offered

  Scenario Outline: Answering an OpenCode request is refused when it cannot be applied
    When a client <answers>
    Then the answer is refused with "<message>"

    Examples:
      | answers                                         | message                                          |
      | answers the request "r9" that is not open       | No pending OpenCode request r9                   |
      | answers the question "q1" without any answers   | OpenCode question request q1 requires answers    |
      | answers the approval "a1" without a decision    | OpenCode approval request a1 requires a decision |

  @backlog
  Scenario: An answer OpenCode does not take within 10 seconds is given up
    Given OpenCode asked for approval
    When the user's answer is not accepted by OpenCode within 10 seconds
    Then sending the answer is abandoned
    And the user is told the answer did not go through

  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own, and the
  # user answers on that connection, with no event stream to reconnect and repeat a request (#1299).
  @dropped
  Scenario: A request answered once is not raised again
    Given the user answered an OpenCode approval
    When OpenCode repeats the same request after its event stream reconnects
    Then the thread does not ask again

  Scenario: An OpenCode slash command runs as OpenCode's own command
    Given OpenCode offers the command "/review"
    When the user sends "/review the last change" to an OpenCode thread
    Then OpenCode runs its "review" command with "the last change"

  # Upstream #29765: a custom command in a subfolder, such as "git/commit", was sent to the model as
  # plain text, because a command name could not hold a "/".
  Scenario: An OpenCode command from a subfolder runs as OpenCode's own command
    Given OpenCode offers the command "/git/commit" from ".opencode/command/git/commit.md"
    When the user sends "/git/commit staged changes" to an OpenCode thread
    Then OpenCode runs its "git/commit" command with "staged changes"
    And a message starting with a file path such as "/Users/me/file.ts explain" is still sent as a message

  # Upstream #37826: the details of attached files were added to the words passed to an OpenCode command.
  @backlog
  Scenario: A file attached to an OpenCode command is not written into the command's words
    Given OpenCode offers the command "/review"
    When the user sends "/review the last change" with "notes.txt" attached
    Then OpenCode runs its "review" command with exactly "the last change"
    And "notes.txt" reaches OpenCode as an attached file

  Scenario Outline: A slash message OpenCode cannot run as a command is sent as a message
    Given <situation>
    When the user sends "/review the last change" to an OpenCode thread
    Then OpenCode receives it as an ordinary message

    Examples:
      | situation                                                  |
      | OpenCode offers no command named "/review"                 |
      | OpenCode does not list its commands within 10 seconds      |
      | listing OpenCode's commands fails                          |

  @backlog
  Scenario: An OpenCode command that never starts fails the turn
    Given OpenCode offers the command "/review"
    When the user sends "/review" and OpenCode does not start it within 10 seconds
    Then the turn fails saying "OpenCode command admission did not complete within 10 seconds."

  Scenario: Sending /compact summarizes the OpenCode session
    When the user sends "/compact" by itself to an OpenCode thread
    Then OpenCode summarizes its session
    And the work log shows "Context compacted" once

  Scenario: An OpenCode summary that fails fails the turn
    When the user sends "/compact" by itself and OpenCode cannot summarize the session
    Then the turn fails with OpenCode's reason

  Scenario: OpenCode compacting on its own is shown once per turn
    When OpenCode compacts its session by itself during a turn
    Then the work log shows "Context compacted" once for that turn

  # OpenCode 2 reports what a whole turn used. OpenCode 1 reports its last message only, so
  # the MC calls that partial.
  Scenario Outline: OpenCode's token usage says how complete it is
    When an OpenCode turn finishes and <situation>
    Then the turn's token usage is reported as <completeness>

    Examples:
      | situation                                             | completeness |
      | every step reported its tokens                        | complete     |
      | OpenCode reported no tokens                           | unavailable  |

    # The MC reads no event stream of OpenCode's.
    @backlog
    Examples:
      | situation                                             | completeness |
      | the event stream reconnected during the turn          | partial      |

  @mc @priority-low
  Scenario: A step's tokens are counted once
    When OpenCode reports the tokens of one step several times
    Then the turn's token usage counts that step once

  Scenario Outline: An OpenCode turn that cannot start says why
    When <attempt>
    Then it is refused with "<message>"

    Examples:
      | attempt                                                              | message                                                                                       |
      | a turn is sent with no text and no usable attachment                 | OpenCode turns require text or at least one valid attachment                                  |
      | a turn asks for the model "sonnet"                                   | OpenCode model 'sonnet' must use provider/model format                                        |
      | a steer is sent with no text and no attachment                       | OpenCode steering requires text or an attachment                                              |

    @backlog
    Examples:
      | attempt                                                              | message                                                                                       |
      | a turn is sent after the event stream ended                          | OpenCode event stream has ended; reconnect the provider session before starting another turn. |

  # Upstream #19319: OpenCode passes text files other than plain text to the model API, which refuses them.
  Scenario Outline: A text attachment OpenCode cannot pass on is given to it by path
    When the user sends an OpenCode turn with the attachment "<file>"
    Then the turn runs and the prompt names the file's path instead of attaching it
    But a plain text file is still attached as a file

    Examples:
      | file       |
      | page.html  |
      | notes.md   |
      | data.csv   |
      | style.css  |

  # Upstream #16145: OpenCode turns and steers got saved images only as paths; a local OpenCode
  # now receives them as files, with the path kept in the prompt.
  Scenario Outline: An image sent to a local OpenCode reaches the model as an image
    When the user <sends> with an attached image
    Then OpenCode receives the image as a file
    And the prompt still names the image's path

    Examples:
      | sends                          |
      | sends an OpenCode turn         |
      | steers a running OpenCode turn |

  # Upstream #16145: external servers and missing or unsupported files keep the path only.
  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own, so its
  # threads cannot run on a server elsewhere (#1299).
  @dropped
  Scenario: An image sent to an external OpenCode server is named by its path only
    Given the OpenCode instance uses an external server
    When the user sends an OpenCode turn with an attached image
    Then the prompt names the image's path and attaches nothing

  # Upstream #16145: a Stop that lands while an image steer is being prepared keeps the turn stopped.
  @backlog @priority-low
  Scenario: Stopping while an image steer is prepared leaves the turn stopped
    Given an OpenCode turn is running
    When the user steers it with an attached image and stops the turn before the steer is sent
    Then the steer is not sent
    And the turn shows as stopped, not completed, and does not run the steer afterwards

  Scenario: An OpenCode server that exits says its exit code
    Given an OpenCode turn is running on a local server
    When the OpenCode server exits with code 1
    Then the turn fails saying "OpenCode exited with code 1. Retry the turn; if it keeps failing, check the provider and server logs."

  # hal-c2#3706: the turn named an exit code but neither a signal nor what the server printed.
  Scenario Outline: An OpenCode process that dies mid-turn says how it ended
    Given OpenCode is in the middle of a turn
    When the OpenCode process <ends>
    Then the turn's failure is "OpenCode <says>"
    And the MC's log gives the same reason on one line

    Examples:
      | ends                                                    | says                                   |
      | is killed with SIGABRT                                  | was terminated by SIGABRT              |
      | exits with code 3                                       | exited with code 3                     |
      | prints "bad key sk-test-12345678" and exits with code 1 | exited with code 1: bad key [redacted] |

  # hal-c2#4039: the exit was not yet known when the message came, which failed at once.
  Scenario: A message sent to an idle OpenCode agent that has just exited is answered
    Given OpenCode has answered a message and is idle
    When its process exits as the user sends another message
    Then a new OpenCode process gets the message once, in the same conversation
    And the message is answered and no run has failed

  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own, so two
  # turns never share a server and a failure is always of its own thread (#1299).
  @dropped
  Scenario: An OpenCode failure that names no session fails every running turn
    Given two OpenCode turns are running on one server
    When OpenCode reports an error without saying which session it belongs to
    Then both turns fail with that error

  @priority-low
  Scenario: An OpenCode failure without details gets a plain message
    When OpenCode reports that a session failed without saying why
    Then the turn fails saying "OpenCode session failed without an error payload."

  # Upstream #24734: a model provider's unreadable error page showed as "<none>".
  @priority-low
  Scenario: An OpenCode failure from an error page names the page and its status
    Given an OpenCode turn is running
    When OpenCode reports a provider error with no message, status 502 and an HTML page titled "Bad gateway"
    Then the turn fails naming "Bad gateway" and status 502
    And the failure is not shown as "<none>"
    And a provider error with a message still shows that message

  Scenario: An OpenCode timeout without a message still fails the turn readably
    Given an OpenCode turn is running
    When the request to OpenCode times out with an error that carries no message
    Then the turn fails with a readable error instead of the MC failing to describe it

  Scenario: A stopped OpenCode turn shows as stopped, not failed
    Given an OpenCode turn is running
    When the user stops the turn and OpenCode reports it aborted
    Then the turn is shown as interrupted

  # Over ACP a stop is a notification: OpenCode 2.4.5 only logs that it was refused, so its
  # third row needs OpenCode's own server.
  Scenario Outline: Stopping an OpenCode turn that OpenCode does not stop
    Given an OpenCode turn is running
    When the user stops the turn and <situation>
    Then <outcome>

    Examples:
      | situation                                             | outcome                                                    |
      | OpenCode says the turn had already finished           | the stop succeeds                                          |
      | OpenCode does not answer the stop within 10 seconds   | the stop fails and the turn is not shown as interrupted    |

    @backlog
    Examples:
      | situation                                             | outcome                                                    |
      | OpenCode refuses the stop while the turn still runs   | the stop fails and the turn is not shown as interrupted    |

  @backlog @priority-low
  Scenario: Stopping OpenCode's subagents is bounded
    Given an OpenCode run started more than eight subagents
    When the user stops the run
    Then the subagents are stopped eight at a time
    And the stop gives up after 15 seconds and reports the first one that could not be stopped

  # Upstream #2829: the new orchestrator's OpenCode rollback refuses while a turn is active, or
  # when its rewind boundary is no longer available or was not preserved.
  Scenario Outline: OpenCode refuses a revert it cannot carry out
    Given <situation>
    When the user <action>
    Then it is refused with a message that <says>

    Examples:
      | situation                                        | action                  | says                                                      |
      | an OpenCode turn is running                      | reverts an earlier turn | the thread cannot be rolled back while a turn is active   |
      | OpenCode no longer has the message to return to  | reverts to that turn    | the OpenCode rewind boundary is no longer available       |
      | OpenCode's rewound session kept the wrong turns  | reverts to that turn    | OpenCode did not preserve the requested rewind boundary   |

  # The MC forks a running thread from its last finished turn, and a fork names an MC
  # run, not an OpenCode turn: both rows contradict how it forks.
  # Upstream #2829: the new orchestrator's OpenCode fork refuses while a turn is active, or
  # when the fork boundary turn was not found.
  @backlog
  Scenario Outline: OpenCode refuses a fork it cannot carry out
    Given <situation>
    When the user <action>
    Then it is refused with a message that <says>

    Examples:
      | situation                                        | action                  | says                                                      |
      | an OpenCode turn is running                      | forks the thread        | the thread cannot be forked while a turn is active        |
      | the turn to fork from is unknown to OpenCode     | forks from that turn    | the fork boundary turn was not found                      |

  Scenario: A reverted OpenCode thread stays reverted after a restart
    Given an OpenCode thread that was reverted to its first turn
    When the MC restarts and reads the thread back from OpenCode
    Then the turns after the first are not shown again

  # Upstream #17414: an untitled session made OpenCode run its own title model, and the
  # session list showed OpenCode's title rather than the thread's.
  Scenario: OpenCode's session carries the thread's name
    When the thread "Fix login" starts on OpenCode
    Then its OpenCode session is titled "Fix login"
    And OpenCode does not write a title of its own

  @priority-low
  Scenario: A renamed thread renames its OpenCode session at its next turn
    Given the thread "Fix login" runs on OpenCode
    When the thread is renamed "Fix the login redirect" and the user sends a message
    Then its OpenCode session is titled "Fix the login redirect" before the message reaches OpenCode
    And a turn under an unchanged name does not retitle the session
    And a title that cannot be written does not fail the turn

  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own, so there
  # is no external one to leave them out of; a local agent gets them as "An ACP agent that takes
  # servers over HTTP gets the server with its credential in a header" says
  # (mc/orchestration/mcp-server.feature) (#1299).
  @dropped
  Scenario Outline: The HAL-C2 tools are offered only to a local OpenCode
    Given OpenCode runs <where>
    When a thread starts on OpenCode
    Then the HAL-C2 tools are <offered>

    Examples:
      | where                         | offered                                   |
      | on the MC's own local server  | added to OpenCode under the name "hal-c2" |
      | on an external server         | not added                                 |

  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own, so its
  # threads cannot run on a server elsewhere (#1299).
  @dropped
  Scenario: Closing a thread on an external OpenCode server stops its sessions there
    Given a thread runs on an external OpenCode server
    When the thread's OpenCode session is closed
    Then its sessions and their subagents on that server are stopped
    And the server itself keeps running
    And a session that does not stop within a second does not hold up closing

  Scenario Outline: Updating OpenCode uses the installer that owns it
    Given the opencode command on the MC <installed>
    When the user updates OpenCode from HAL-C2
    Then <update>

    Examples:
      | installed                                         | update                                    |
      | is OpenCode's own install under the user's home   | OpenCode's own upgrade command is run     |
      | was installed with npm                            | the opencode-ai package is updated by npm |

  Scenario: OpenCode's skills and commands are read for the project being worked in
    Given the project has the OpenCode skill "deploy" and the command "/review"
    When the user opens the skill and command lists in an OpenCode thread
    Then "deploy" and "/review" are offered

  @backlog @priority-low
  Scenario: OpenCode commands that do not load in 10 seconds are left out
    Given OpenCode does not answer when asked for its commands
    When 10 seconds pass
    Then the project's OpenCode skills are still offered
    And no OpenCode commands are offered

  @priority-low
  Scenario: OpenCode skills and commands that cannot be read in 20 seconds are reported
    Given the OpenCode server for the project does not answer
    When 20 seconds pass
    Then reading fails naming the project folder
    And the failure is not remembered as an empty list

  # Upstream #29535: OpenCode 2 lists a folder's skills while it scans it in the background, and a
  # $skill missing from one early read was dropped, so the model saw only the literal "$name".
  Scenario: A $skill sent before OpenCode finishes scanning the folder still reaches OpenCode
    Given the project has the OpenCode skill "greet"
    And OpenCode 2 was restarted and has not finished scanning the project folder
    When the user sends "$greet again please" in an OpenCode thread
    Then OpenCode receives the message with the skill "greet" attached

  # OpenCodeAdapterV2.ts: how OpenCode's own tools, permissions and to-dos read in the thread.
  Scenario Outline: OpenCode's tool calls are shown by kind
    When OpenCode <does>
    Then the thread shows <shown>

    Examples:
      | does                                                     | shown                                    |
      | runs a shell command                                     | a command with its output and exit code  |
      | edits, writes or patches a file                          | a file change with the file and its diff |
      | fetches a web page or searches the web                   | a web search with what it looked for     |
      | reads a file, searches files or asks the language server | a file search with what it looked for    |
      | uses any other tool                                      | a tool call with its input and output    |

  # Upstream #29824: OpenCode reports a shell command that exits non-zero as completed, so a failing
  # test run was stored, and read by agents, as a command that succeeded.
  @priority-high
  Scenario: An OpenCode command that exits non-zero is shown as failed
    When OpenCode runs "vp test" and it exits with code 1
    Then the thread shows the command as failed with exit code 1
    And an agent reading the thread is told the command failed

  # Upstream #21507: OpenCode's native reads render without their XML envelopes
  @backlog
  Scenario: An OpenCode file read shows the file, not OpenCode's wrapping
    When OpenCode reads a file or a folder with its own read tool
    Then the expanded call shows the numbered lines or the folder's entries
    And OpenCode's notices about where the read stopped are kept
    And output from other tools is shown as it came

  Scenario Outline: OpenCode's approval kind follows the permission it asks for
    Given the thread runs OpenCode in approval required
    When OpenCode asks for permission to <action>
    Then the user is asked to approve <kind>

    Examples:
      | action                          | kind          |
      | edit, write or patch a file     | a file change |
      | read or search files            | a file read   |
      | work outside the project folder | a file read   |
      | do anything else                | a command     |

  Scenario: An OpenCode approval says which permission and patterns it covers
    Given the thread runs OpenCode in approval required
    When OpenCode asks for the "bash" permission for "npm test" and "npm run build"
    Then the approval is titled "bash"
    And it lists "npm test" and "npm run build" on separate lines

  Scenario: An OpenCode approval without patterns names only the permission
    Given the thread runs OpenCode in approval required
    When OpenCode asks for the "bash" permission without saying what for
    Then the approval's text is "bash"

  Scenario Outline: An OpenCode question with blanks is still readable
    When OpenCode asks a question whose <part> is blank
    Then <shown>

    Examples:
      | part               | shown                                                |
      | heading            | the question is headed by its position, "Question 1" |
      | text               | the heading is shown as the question                 |
      | option label       | the option reads "Option"                            |
      | option description | the option's label is shown as its description       |

  Scenario: OpenCode's to-do list is shown and finishes with its last item
    When OpenCode updates its to-do list with one item in progress and one done
    Then the thread shows a "Todo list" with one step running and one done
    And the list is finished only once every item is done

  # Upstream #22938: a cancelled OpenCode to-do was shown as pending, so the list never finished.
  Scenario: A cancelled OpenCode to-do is left out and the list can finish
    When OpenCode updates its to-do list with two items done and one cancelled
    Then the thread's "Todo list" shows the two done steps
    And the list is finished
    And a list whose every item was cancelled is finished too

  @priority-low
  Scenario: An OpenCode to-do without text is numbered
    When OpenCode's second to-do has no text
    Then it reads "Todo 2"

  # OpenCode sends such text over ACP only when a conversation is read back, marked with who it
  # is for. The MC leaves out what carries the mark whenever it comes.
  Scenario: Text OpenCode marks as not for the user is never shown
    When OpenCode adds text to its conversation that it marks as generated for itself or to be ignored
    Then the thread does not show that text
    And it is still left out when the conversation is read back from OpenCode

  Scenario: An OpenCode subagent's thread opens with its task and names its model
    When OpenCode starts a subagent with a task
    Then a child thread opens once OpenCode names the subagent's session
    And its first message is the task the subagent was given
    And it shows the model the subagent ran with, or the parent's when OpenCode names none

  Scenario: A failure inside an OpenCode subagent fails only that subagent
    Given an OpenCode run with a subagent at work
    When OpenCode reports an error for the subagent's session
    Then the subagent's turn fails with that error
    And the parent thread's OpenCode session is not marked as failed

  # Upstream #37300: the question of a background subagent disappeared when its parent's turn ended, and the subagent waited for ever.
  @backlog @shared @priority-high
  Scenario: A background OpenCode subagent's question outlives its parent's turn
    Given an OpenCode subagent running in the background asks the user "Which color?"
    When the parent's turn ends before the user answers
    Then the question can still be answered in the parent's thread
    When the user answers "Red"
    Then the subagent goes on with "Red" and reports to its parent

  # Upstream #37319: dismissing that question stopped the subagent, which then read as running for ever.
  @backlog @shared
  Scenario: Dismissing a background OpenCode subagent's question lets the subagent carry on
    Given an OpenCode subagent running in the background asks the user "Which color?"
    When the user dismisses the question
    Then the subagent is told the question was dismissed, goes on and reports to its parent
    And dismissing a question of the thread's own turn still stops that turn

  Scenario Outline: OpenCode requests that cannot be carried out say why
    When <problem>
    Then the request fails with "<message>"

    Examples:
      | problem                                                 | message                                               |
      | OpenCode answers creating a session with nothing at all | OpenCode session.create returned no response payload. |

    @backlog
    Examples:
      | problem                                                 | message                                               |
      | a steer reaches OpenCode after the turn "t1" has ended  | OpenCode turn t1 is not active                        |
      | a turn starts on a session "s1" the MC no longer tracks | OpenCode session s1 is not registered                 |

  @priority-low
  Scenario: OpenCode's protocol log records the shape of events, never their content
    Given protocol logging is on
    When OpenCode streams text, tool input and tool output
    Then the protocol log records each event's direction, kind and structure
    And it holds none of the text, input or output

  @priority-low
  Scenario: A protocol log that cannot be written does not disturb the OpenCode turn
    Given protocol logging is on and the log cannot be written
    When an OpenCode turn runs
    Then the turn runs normally
    And the MC logs the warning "Failed to write native OpenCode event log."

  # OpenCodeDriver.ts: a status check starts an OpenCode server, so it runs only when asked for.
  @backlog @priority-low
  Scenario: OpenCode's status is checked when asked, not on the background interval
    Given OpenCode is enabled and the background health check interval is on
    When the interval passes, or the user changes an OpenCode setting
    Then no OpenCode status check is run and no OpenCode server is started for one
    But OpenCode's status is checked when the user refreshes provider status

  @mc
  Scenario: OpenCode's own subagent tool is turned off when agents use HAL-C2 workers
    Given the project allows the HAL-C2 tools
    And the subagents setting is HAL-C2 workers
    When an OpenCode session is started
    Then its task permission is denied, through the config OpenCode is started with

  @mc
  Scenario: OpenCode keeps its own subagent tool when it has no HAL-C2 tools to delegate with
    Given the project turns the HAL-C2 tools off
    And the subagents setting is HAL-C2 workers
    When an OpenCode session is started
    Then OpenCode is started with its own config

  # HalC2.Plugins.Kinds: another instance runs with its own settings, home and account,
  # so its turn needs its own agent rather than the first instance's.
  Scenario: A turn on another instance of OpenCode starts its own agent
    Given OpenCode is installed and enabled
    And the user sends a message to OpenCode
    And a second instance "opencode-work" of it with a binary of its own
    When the next message goes to "opencode-work"
    Then a process of "opencode-work" runs that turn in place of the first instance's
    And another message to "opencode-work" stays in that process

  # Upstream #29326: OpenCode's binary path was used as written, so "~/.local/bin/opencode" failed
  # to start; Codex and Claude already expanded it.
  @priority-low
  Scenario: An OpenCode binary path starting with "~" is found in the user's home
    Given OpenCode's binary path is set to "~/.local/bin/opencode", a wrapper in a home folder with spaces in its name
    When the MC checks OpenCode
    Then OpenCode is ready, with its version and models
    And its turns run that wrapper

  # Upstream #13651: OpenCode 2.x prints "server listening on <url>", not the 1.x line.
  # Dropped: the MC drives OpenCode over ACP on stdio, each thread in a process of its own, picks
  # the port of an OpenCode 1 itself and waits for no listening line (#1299).
  @dropped @mc @plugin-opencode @priority-low
  Scenario: OpenCode counts as started when it prints either listening line
    Given OpenCode prints "server listening on http://127.0.0.1:4096" when it starts
    When the MC starts an OpenCode server
    Then the MC uses http://127.0.0.1:4096 and does not time out waiting for it

  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: A blank reasoning label shows Default
    Given OpenCode reports a default variant its reasoning menu does not list
    When no explicit choice is saved
    Then the reasoning label reads Default rather than blank

  @mc @plugin-opencode @priority-low
  Scenario: A thread's HAL-C2 tools reach OpenCode however long the thread id is
    Given a delegated child thread whose id would make the server's name longer than OpenCode allows
    When an OpenCode turn starts in it
    Then the HAL-C2 tool server is registered under a shorter name that is the same on every turn
    And the thread can use the HAL-C2 tools

  # Upstream #16796: each OpenCode 2 turn adds the HAL-C2 tool server again, since OpenCode drops it with an idle project.
  @priority-low
  Scenario: A thread keeps its HAL-C2 tools after OpenCode 2 forgets an idle project
    Given a thread on OpenCode 2 whose project OpenCode evicted while it sat idle
    When the user sends the thread another message
    Then the HAL-C2 tool server is added to OpenCode again before the turn
    And the thread can use the HAL-C2 tools

  # Upstream #16796: a failed registration drops the tools from that turn's instructions but runs the turn.
  @backlog @priority-low
  Scenario: A turn whose HAL-C2 tools could not be added still runs without them
    Given a thread on OpenCode 2
    And adding the HAL-C2 tool server fails for the next turn
    When the user sends the thread a message
    Then the turn runs
    And the agent is not told about the HAL-C2 tools for that turn

  # OpenCode 2 runs background subagents; when one reports back, OpenCode replies on its own
  # and HAL-C2 shows that reply as a continuation turn.
  @backlog @mc @plugin-opencode @priority-low
  Scenario: Each OpenCode 2 continuation shows its own background reply
    Given an OpenCode 2 turn started two background subagents
    And each one's report woke a reply, first "A" and then "B"
    When only the continuation for "B" runs
    Then that turn shows reply "B", not "A"
    And no reply is left waiting

  @backlog @mc @plugin-opencode @priority-low
  Scenario: An OpenCode 2 continuation ends after a reconnect lost a stop's end
    Given an OpenCode 2 turn with a background subagent was stopped and its stop timed out
    And the event stream dropped before the stopped turn's end arrived
    When the subagent's report wakes a continuation turn
    Then the continuation turn completes

  # Upstream #17134: steering a running subagent joins its run, and OpenCode sends one
  # report for both calls; the second call stayed "Running" until a restart.
  @mc @plugin-opencode @priority-low
  Scenario: Steering a running OpenCode 2 subagent finishes with the run it joined
    Given an OpenCode 2 turn started the background subagent "A"
    When the agent steers "A" while it is still running
    And "A" reports back once
    Then both the subagent call and the steer show "A"'s report
    And the thread is no longer waiting on background work

  @mc @plugin-opencode @priority-low
  Scenario: A steer that joins a background run waits for its report
    Given an OpenCode 2 background subagent "A" is running
    When the agent steers "A" without asking for it to run in the background
    And the turn ends before "A" reports back
    Then the steer stays running until "A"'s report arrives

  @backlog @mc @plugin-opencode @priority-low
  Scenario: A finished OpenCode 2 subagent asked again waits for its new run
    Given the OpenCode 2 subagent "A" finished its run
    When the agent calls "A" again and the old report arrives late
    Then the old report settles only the first call
    And the new call waits for the report of its own run

  # Upstream #21979: a failed OpenCode background subagent no longer leaves its thread working
  @priority-low
  Scenario: A failed OpenCode 2 background subagent stops counting as background work
    Given the OpenCode 2 subagent "A" runs in the background
    When the turn of "A" fails without reporting back
    Then the call to "A" ends as failed
    And the thread no longer shows an agent working in the background

  # Upstream #21979: the child's failure settles every call attached to it, a joined steer included.
  @mc @plugin-opencode @priority-low
  Scenario: A failed OpenCode 2 subagent ends the steer that joined its run as well
    Given an OpenCode 2 background subagent "A" that a later turn steers in the background
    When the agent steers "A" while it is still running
    And the turn of "A" fails without reporting back
    Then both the subagent call and the steer end as failed

  # Upstream #21979: a steer that fails ends with its own error; only a completed steer joins the run.
  @mc @plugin-opencode @priority-low
  Scenario: A failed steer of a running OpenCode 2 subagent ends with its own error
    Given an OpenCode 2 background subagent "A" is running and a steer of it fails
    When the agent steers "A" and the steer fails
    Then the steer ends as failed while "A" keeps running

  # hal-c2#1316: a child's end counts only when it is live and the child is the thread's own:
  # a load replays what the thread already saw, and a grandchild is its parent subagent's work.
  @mc @plugin-opencode @priority-low
  Scenario Outline: A child status <how> does not end an OpenCode 2 subagent
    Given the OpenCode 2 subagent "A" runs in the background
    When OpenCode reports a finished child status <how>
    Then "A" still runs in the background

    Examples:
      | how                              |
      | replayed while the session loads |
      | from a subagent that "A" started |

  # Upstream #21460: background work an OpenCode 2 subagent queued while the root turn ended was
  # lost behind the session's newer idle state.
  @priority-high
  Scenario: A subagent's queued background continuation still runs after the root turn ends
    Given an OpenCode 2 subagent queued a background continuation of its nested work
    When the root turn ends
    Then the thread still shows an agent working in the background
    And the continuation runs and its result reaches the subagent's caller

  # Upstream #18561: an upgraded CLI kept being reported at the running server's old version.
  Scenario: An OpenCode update is checked against the installed CLI
    Given OpenCode was upgraded on disk to 1.15.0 while its running server still reports 1.14.19
    When the user checks for provider updates
    Then OpenCode is shown as 1.15.0 and up to date
    And the running server is not restarted to find out

  # Upstream #27779: an OpenCode upgraded from 1.x to 2 while the MC ran kept being opened as 1.x,
  # so every new session failed until the provider status was refreshed.
  @priority-high
  Scenario: An OpenCode upgraded in place from 1.x to 2 opens its sessions as OpenCode 2
    Given the MC started with OpenCode 1.18 installed
    And OpenCode is upgraded in place to 2.2
    When the user sends a message in a new OpenCode thread
    Then the session opens through OpenCode 2
    And an OpenCode already seen as 2 is not checked again

  # Upstream #27677: an OpenCode command running longer than the request timeout failed the turn.
  Scenario: A long OpenCode command does not fail its turn
    Given OpenCode is running a command that takes longer than one request may wait
    When the request's wait runs out
    Then the turn keeps running until OpenCode reports the command finished

  # Upstream #32434: a question OpenCode asked during a turn it started itself was never shown.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A question OpenCode asks while it woke itself is shown
    Given OpenCode started a turn on its own, without a message from the user
    When it asks the user a question in that turn
    Then the question is shown and can be answered

  # Upstream #33758: OpenCode's own goals were not mirrored in the thread.
  Scenario: OpenCode's goal shows in the thread
    When OpenCode sets a goal for the session
    Then the thread shows the goal and its state
    And the goal follows OpenCode when it changes or ends

  # Upstream #37894: a goal OpenCode paused without saying so kept its turn running for good.
  @shared @backlog @priority-high
  Scenario: A turn ends when OpenCode has paused its goal without saying so
    Given an OpenCode turn is working toward a goal
    And OpenCode paused the goal, as it does when another OpenCode starts on the same data
    When OpenCode finishes its work and answers
    Then the turn ends and the thread no longer shows as working
    And the goal shows as paused
    But a goal that is still active after a reconnect keeps its turn running

  # Upstream 71a1c49b75a209284ea24617e6a4b0cc339390e7: OpenCode's native todowrite results became
  # checklists, through reconnects and clears, leaving failed results as tool calls.
  @shared @backlog-desktop @backlog-mobile
  Scenario: OpenCode's to-do list survives a reconnect and can be cleared
    Given OpenCode's to-do list is shown in the thread
    When the MC reconnects to OpenCode
    Then the list shows OpenCode's latest to-dos
    And when OpenCode clears its to-dos the list is cleared
    And a failed to-do update is shown as a failed tool call

  # Upstream #37829: a background report that arrived right after the answer folded the answer away behind the reply to the report.
  @shared @backlog @priority-high
  Scenario: OpenCode's answer stays in view when a background report follows it
    Given an OpenCode 2 turn wrote its answer and did nothing more
    When a background command it started reports that it ended, in the same turn, and OpenCode replies to the report
    Then the answer stays in view, and so does the reply to the report
    And the report is shown as a notice between them
  # Upstream #34089: OpenCode's image tool returns once it starts a job, so the call looked
  # finished before the image existed, and the outcome was lost on a reconnect.
  # Waits for OpenCode: its ACP agent never says when an image job ends.
  @backlog @blocked
  Scenario: An OpenCode image job stays running until its image is ready
    Given an OpenCode turn starts generating an image
    When the image tool call returns having only started the job
    Then the call shows as running until OpenCode reports the job done, failed or cancelled
    And the finished call shows the image
    And a client that reconnects later sees the same outcome and image

  # Upstream ed52af3a478652c55aeaaf5a64bbf6584dd6a0b4: an OpenCode shell tool can return once a
  # background command launches; the command is now followed until it exits or is stopped.
  # Waits for OpenCode: its ACP agent sends no exit code or output for a background command.
  @backlog @blocked
  Scenario: A background command an OpenCode turn starts is followed until it exits
    Given an OpenCode turn starts a shell command in the background
    When the turn ends while the command still runs
    Then the command shows as running background work with its output so far
    And it shows its exit code once it ends, even after the MC restarts
    And stopping it stops only that session's command

  # Upstream #22839: with a server URL on this machine, an OpenCode update was reported as not
  # done because the running server still reported the old version.
  @priority-low
  Scenario: Updating OpenCode is verified by the CLI while its own server still runs
    Given the OpenCode instance uses a server on this machine started with the old CLI
    When the user updates OpenCode and the new CLI is installed
    Then the update is reported as done
    And the user is told the server keeps the old version until it restarts

  # Upstream #26743: OpenCode reports a context overflow, compacts and keeps working, but the turn
  # was failed at the first error while the session went on editing unwatched. Over ACP a turn ends
  # only when OpenCode answers its prompt, which it does once it goes idle.
  Scenario: A context overflow that OpenCode compacts does not fail the turn
    Given an OpenCode turn's request runs past the model's context window
    When OpenCode compacts the session and keeps working
    Then the turn is still running
    And it ends when OpenCode goes idle

  # Upstream #19000: catalog models that advertise no reasoning variants offered an invented
  # menu, and a saved "medium" was sent and refused. OpenCode names the variants of the model a
  # session is on, so a model no session has been on yet is offered the usual levels.
  Scenario: An OpenCode model without reasoning variants offers none
    Given OpenCode's catalog model "glm" advertises no reasoning variants
    And the thread had "medium" saved from another model
    When the user picks "glm" and sends a message
    Then no reasoning choice is offered for "glm"
    And the turn is sent without a variant

  # Upstream #34169: OpenCode's upgrade could not tell how it was installed and refused.
  @mc @plugin-opencode
  Scenario: Updating OpenCode's own install names how it was installed
    Given the opencode command on the MC is OpenCode's own install under the user's home
    When the user updates OpenCode from HAL-C2
    Then OpenCode's upgrade is run saying it was installed by its curl installer
  # Upstream #27839: prompts sent into a shared OpenCode 2 session from another OpenCode client did not show in HAL-C2.
  # Waits for OpenCode: its ACP agent tells of another client's prompts only when a session is
  # loaded again.
  @backlog @blocked @mc @plugin-opencode
  Scenario: Prompts sent from another OpenCode 2 client appear in the HAL-C2 thread
    Given an OpenCode 2 thread is open in HAL-C2
    When another OpenCode client sends a prompt into that same OpenCode session
    Then the prompt and its reply appear in the HAL-C2 thread

  # Upstream #31074: opening the $ picker in a cold OpenCode directory cached an empty skill list.
  @mc @plugin-opencode
  Scenario: OpenCode waits for a cold directory scan before caching its skills
    Given the OpenCode server has not yet served project "shop"
    When the user opens the "$" skill picker in "shop"
    Then HAL-C2 waits for OpenCode's directory scan to finish instead of caching an empty skill list

  # Upstream #24552: stopping an OpenCode turn whose end event was lost broke forking from an earlier response.
  # The MC notes where a turn begins in OpenCode's session while the turn runs, not once it ended.
  @mc @plugin-opencode
  Scenario: A stopped OpenCode session can be forked even after a lost end event
    Given the user stopped an OpenCode turn whose completion event was lost
    When the user forks from an earlier assistant response and sends a message
    Then the fork starts cleanly and sends the message

  # Upstream #24585: models declared in a project's opencode.json or opencode.jsonc did not appear
  # in that project's model picker.
  @backlog @shared
  Scenario: OpenCode models defined in a project's configuration appear for that project
    Given the project "api" defines a custom OpenCode model in "opencode.jsonc"
    When the user opens the model picker for a thread in "api"
    Then the project's custom OpenCode model is listed for "api"
    And threads in another project without that configuration do not list it

  # Upstream #34840: when OpenCode 2 never answers a Stop within the deadline, the stop fails so
  # the client offers Force stop, and a late finish still marks the turn interrupted. The
  # clients show it from the same unanswered-stop state as any agent's (mc/orchestration/runs.feature).
  @mc @shared @plugin-opencode @priority-high @backlog-desktop @backlog-mobile
  Scenario: An unanswered Stop on OpenCode 2 offers Force stop and honours a late finish
    Given an OpenCode 2 turn is running
    When the user chooses Stop and OpenCode 2 does not answer within the stop timeout
    Then the stop fails and the client offers Force stop
    And if OpenCode 2 later finishes that turn on its own, the turn is still marked interrupted
  # Upstream #34606: updating OpenCode 2 left the registered local background service on the old
  # binary; HAL-C2 now stops it with terminal handoff and starts the new binary when the updated
  # instance's Server URL matches this machine's registered service.
  @backlog @mc @plugin-opencode
  Scenario: Updating OpenCode 2 restarts the registered local background service on the new version
    Given an OpenCode 2 instance points at this machine's registered OpenCode background service
    When the user updates that OpenCode instance
    Then HAL-C2 replaces the registered background service with terminal handoff so it runs the new binary and keeps persistent terminals
    And a separate external or non-matching OpenCode server is left untouched with the restart hint
    And if replacement fails, the normal version check still reports what is running

  # Upstream #35049: a model list slower than 5 seconds on OpenCode 2 startup failed status with an
  # empty model list instead of keeping the previously loaded catalog.
  @mc @plugin-opencode
  Scenario: A slow OpenCode 2 model list keeps the previously loaded models
    Given an OpenCode 2 instance previously loaded a model catalog
    When its server starts slowly and listing models takes longer than 5 seconds
    Then the status check falls back to the previously loaded model catalog instead of failing with an empty list

  # Upstream #35084: OpenCode 2 reloads its MCP tool registry after a 100 ms debounce, so a prompt
  # sent right after attaching the per-thread MCP server missed HAL-C2's MCP tools on the first turn.
  # Over ACP the MC hands OpenCode the server in `session/new`, which OpenCode answers only once
  # it has registered it, and the MC prompts only the session that answer names.
  @mc @plugin-opencode @priority-high
  Scenario: An OpenCode 2 thread sees HAL-C2's MCP tools on its first turn
    Given a new OpenCode 2 thread attaches its per-thread HAL-C2 MCP server
    When the first prompt is sent immediately afterward
    Then HAL-C2 waits for OpenCode's MCP tool list to include the newly attached tools before sending the prompt
    And the agent can call HAL-C2's MCP tools on that first turn
  # Upstream #35384: OpenCode 2 reported a location as loaded while its skill scan was still
  # running, caching only built-in skills and hiding project skills even after reload. The MC reads
  # a folder's list from a session opened there, which OpenCode sends once its scan is done.
  Scenario: A project opened while OpenCode is still scanning lists all of its skills
    Given a project contains project-local skills and OpenCode is still finishing its initial scan for that location
    When the user opens a draft thread on OpenCode and lists slash skills
    Then the MC waits for OpenCode's location scan to settle before caching the skills
    And the project's skills are listed and remain available after reload

  # Upstream #35432: OpenCode Go models with variants such as low/high/max lacked a default
  # variant and failed with VariantUnavailableError when a saved selection forwarded "medium".
  Scenario: OpenCode Go threads infer a valid default and drop unsupported saved variants
    Given an OpenCode Go model offers reasoning variants "low", "high" and "max"
    And the user's saved model selection carries variant "medium"
    When the MC reads OpenCode's catalog and starts a thread on that model
    Then the catalog marks "high" as the model's default variant
    And the unsupported saved "medium" variant is dropped instead of failing the turn

  # Upstream #35893: /goal clear with no goal set finishes as a no-op.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Clearing or pausing an absent OpenCode goal succeeds
    Given OpenCode has no goal set
    When the user sends "/goal clear" or "/goal pause"
    Then the turn completes with no change

  # Upstream #36526: resume stopped provider threads natively. OpenCode 1 runs an ACP
  # prompt with no content on the session as it stands. Nothing shows OpenCode 2 does, so
  # the MC refuses the resume there and asks for a message (hal-c2/hal-c2#2717). Desktop and
  # mobile offer Resume; neither has run this scenario yet.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: OpenCode resumes a stopped thread without a new user message
    When the user resumes a stopped OpenCode turn whose input was accepted
    Then OpenCode continues its saved session with an empty prompt

  @mc
  Scenario: Resuming a stopped OpenCode 2 thread is refused
    Given a stopped OpenCode 2 thread whose input was accepted
    When the user resumes the stopped OpenCode thread
    Then the resume is refused, asking for a message to continue

  # Upstream #23120: a native OpenCode fork counts shared usage once.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A native OpenCode fork counts shared usage once
    Given an OpenCode fork copied earlier replies under new message IDs
    When the user checks usage across both threads
    Then only requests after the fork add tokens and cost to the original totals

  # Upstream #36386: a resumed OpenCode call gets its own completion report.
  @shared @priority-high
  Scenario: A resumed OpenCode call gets its own completion report
    Given the completion report for an earlier call to the same child was lost
    When the resumed child reports its result
    Then both calls leave the running list and the resumed call shows its own result

  # Upstream #36430: OpenCode 1.x reports context usage without a selected variant.
  @shared @backlog-desktop @backlog-mobile
  Scenario: OpenCode 1.x reports context usage without a selected variant
    Given the model catalog lists a context limit and the thread uses the default variant
    When an OpenCode 1.x turn reports its usage
    Then the thread shows used tokens against the model's limit

  # Upstream #35401: Full access subagents start without approval prompts. A subagent asks
  # by its own agent's rules, not the thread's mode, and OpenCode 1 never forwards that ask
  # over ACP, so the MC starts OpenCode in Full access with work outside the project allowed.
  # The clients show nothing new: no prompt in Full access, the usual approval otherwise.
  @priority-high
  Scenario: A Full access OpenCode child can work outside the project
    Given the user started OpenCode with Full access
    When a new subagent reads a folder outside the project
    Then the read proceeds without a permission prompt

  # Full access is the only mode that lets a subagent leave the project unasked.
  @priority-high
  Scenario: An OpenCode child outside the project still asks when the thread is not in Full access
    Given the user started OpenCode 2 with approval required
    When a new subagent reads a folder outside the project
    Then the user is asked to approve the subagent's read in the parent thread

  # OpenCode 1 waits forever on a subagent's ask that its ACP never forwards, so the MC
  # refuses it over OpenCode's own server, and the subagent goes on without (hal-c2#3139).
  @priority-high
  Scenario: An OpenCode 1 child that asks for permission is refused and the turn goes on
    Given the user started OpenCode 1 with approval required
    When a new subagent reads a folder outside the project
    Then the subagent is told that the read was refused
    And the turn completes without a permission prompt
    And the parent thread shows which permission was refused and how to allow it

  # In Full access the main agent is never asked about anything, and neither is its subagent.
  @priority-high
  Scenario: An OpenCode 1 child in Full access is granted what it asks for
    Given the user started OpenCode with Full access
    When a new subagent reads the project's .env file
    Then the read is granted that one time
    And the turn completes without a permission prompt
    And the parent thread shows no refusal

  # Upstream #33640: OpenCode keeps its cached models when a cold probe lists none.
  @shared @priority-high
  Scenario: OpenCode keeps cached models through an empty startup probe
    Given the MC restarts with a saved list of OpenCode models
    When OpenCode is running but reports no models yet
    Then the user can still choose the saved models

  # Upstream #36887: show background replies after a turn settles.
  # Backlog: OpenCode's ACP agent streams the follow-up but never says when it ended (it keeps
  # the parent session's idle to itself). The MC hears that from the server of an OpenCode 1.x
  # (below); one of OpenCode 2 has none, so its new run has no end yet (hal-c2#3324).
  @backlog @blocked @shared @priority-high
  Scenario: An OpenCode background reply appears after the foreground turn settles
    Given an OpenCode background agent finishes after the foreground run has settled
    When OpenCode follows up in the parent session
    Then a new run shows the follow-up once in the parent thread

  @mc @priority-high
  Scenario: An OpenCode 1.x background reply appears after the foreground turn settles
    Given an OpenCode 1.x background agent finishes after the foreground run has settled
    When OpenCode follows up in the parent session
    Then a new run shows the follow-up once in the parent thread

  # Upstream #34959: an OpenCode server launched via a wrapper script had a different child PID
  # than the wrapper, so a restarted MC failed to stop the orphaned OpenCode server. The MC stops
  # the whole process group, and what else carries the program's mark.
  @mc
  Scenario: A restarted MC stops an orphaned OpenCode server launched through a wrapper
    Given OpenCode was launched through a wrapper executable and survived an MC crash
    When the MC restarts and cleans up previous OpenCode servers
    Then the orphaned OpenCode server process is stopped cleanly

  # Upstream #34961: resuming an OpenCode Task subagent reused turn ordinal 1 and collided with
  # the subagent's first turn.
  @mc
  Scenario: Resuming an OpenCode Task subagent keeps monotonic turn ordinals
    Given an OpenCode Task subagent completed its first turn
    When the parent resumes that same Task subagent for another turn, including after an MC restart
    Then the resumed turn gets the next monotonic turn ordinal without colliding with turn 1

  # Upstream #30263: OpenCode 2 reported an empty model list while plugins were still activating,
  # leaving the model picker empty until a manual refresh.
  @mc
  Scenario: OpenCode 2 model discovery waits for plugin activation before settling
    Given OpenCode 2 starts and initially returns no models while plugins are activating
    When the MC loads models for OpenCode
    Then the MC retries briefly until plugin activation finishes and populates the available models

  # Upstream #25596: a slow but live managed OpenCode server exhausted five recovery attempts and failed active turns, and recovery held the event lock during history reads.
  @mc @plugin-opencode
  Scenario: Managed OpenCode recovery keeps retrying without failing active turns or blocking Stop
    Given a HAL-C2-owned OpenCode server is still alive but slow to respond during recovery
    When recovery retries more than five times while a turn is active
    Then recovery keeps retrying with capped backoff instead of failing the active turn
    And stopping the turn is not blocked while recovery reads history

  # Upstream #35272: OpenCode threads did not support explicit hal_c2_background_wait markers on
  # running background shell processes.
  @mc
  Scenario: OpenCode threads support explicit background waits
    Given an OpenCode thread has a background shell command running
    When the agent calls "hal_c2_background_wait" for that background process
    Then the MC records the wait marker and wakes the OpenCode thread when the watched condition fires

  # Upstream #24701: when a steer prompt failed on OpenCode 1.x, the provider kept holding the
  # session idle guard and left the turn stuck Working indefinitely. Over ACP each prompt has an
  # answer of its own, so a steer's failure holds nothing.
  @mc
  Scenario: A failed steer on OpenCode 1.x releases the idle hold instead of hanging Working
    Given an OpenCode 1.x thread is actively running a turn
    When a steer prompt fails to dispatch to the session
    Then the idle hold is released and the turn finishes normally instead of staying stuck Working

  # Upstream #36523: OpenCode 1.x marked background subagent tool calls as completed immediately
  # after launching them instead of tracking the child session until it finished or aborted.
  @mc
  Scenario: OpenCode 1.x background subagents stay running until their child session finishes
    Given an OpenCode 1.x thread launches a background subagent session
    When the launch call returns while the child session is still active
    Then the subagent stays reported as running until the child session finishes, aborts or disconnects

  # Upstream #30492: in OpenCode 2 Code Mode, pages published via html_render inside an execute
  # script were never rendered inline in the thread.
  @backlog @shared
  Scenario: Pages published by an OpenCode Code Mode script render inline in the thread
    Given an OpenCode 2 thread with Code Mode enabled runs an execute script that calls "html_render" on the thread's MCP server
    When the execute step completes
    Then each published page renders inline in the thread once per turn without duplicating on reconnect

  # Upstream #21461: a root OpenCode turn could finish while native child continuation events
  # were still queued, closing ingestion early and dropping the child continuation.
  @mc
  Scenario: Queued OpenCode native child continuations finish draining before ingestion closes
    Given a root OpenCode turn completes while native child continuation work is still queued in the adapter
    When the MC processes the root turn completion
    Then ingestion stays open until the owned pending child continuations drain cleanly

  # Upstream #28348: managed OpenCode startup parsed the unfinished last stdout line, reading a
  # truncated port when "server listening on <url>" was split across pipe chunks.
  @backlog @mc @plugin-opencode
  Scenario: Managed OpenCode startup waits for a complete listening line before reading its URL
    Given a managed OpenCode server prints its "server listening on http://127.0.0.1:40961" line split across stdout chunks
    When the MC reads stdout during startup
    Then it waits for the trailing newline before parsing the server URL and connects to port 40961

  # Upstream #28375: while OpenCode 2 retried an HTTP 429 rate or usage limit, the running retry
  # row was classified as a generic provider error instead of a usage-limit warning.
  @mc @shared @plugin-opencode @priority-low @backlog-desktop @backlog-mobile @backlog-tui
  Scenario: OpenCode 2 retry rows for HTTP 429 limits show as usage-limit warnings while retrying
    Given an OpenCode 2 turn hits an HTTP 429 rate limit or usage window and schedules a retry
    When the client displays the running retry row
    Then the retry row is classified as a usage-limit warning matching the terminal failure rule
    And an HTTP 402 quota error is not classified as a usage limit
