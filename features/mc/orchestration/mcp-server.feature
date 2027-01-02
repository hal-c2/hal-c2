# Sources:
#   https://github.com/pingdotgg/t3code/pull/31257
#   https://github.com/pingdotgg/t3code/pull/34634
#   https://github.com/pingdotgg/t3code/pull/38167
#   https://github.com/pingdotgg/t3code/pull/38237
#   https://github.com/pingdotgg/t3code/pull/33069
#   https://github.com/pingdotgg/t3code/pull/32764
#   https://github.com/pingdotgg/t3code/pull/36439
#   https://github.com/pingdotgg/t3code/pull/32542
#   https://github.com/pingdotgg/t3code/pull/35808
#   https://github.com/pingdotgg/t3code/pull/35783
#   https://github.com/pingdotgg/t3code/pull/35809
#   https://github.com/pingdotgg/t3code/pull/35810
#   https://github.com/pingdotgg/t3code/pull/31319
#   https://github.com/pingdotgg/t3code/pull/37031
#   https://github.com/pingdotgg/t3code/pull/33157
#   https://github.com/pingdotgg/t3code/pull/27748
#   https://github.com/pingdotgg/t3code/pull/32186
#   https://github.com/pingdotgg/t3code/pull/26151
#   https://github.com/pingdotgg/t3code/pull/30805
#   https://github.com/pingdotgg/t3code/pull/26145
#   https://github.com/pingdotgg/t3code/pull/23755
#   https://github.com/pingdotgg/t3code/pull/18552
#   https://github.com/pingdotgg/t3code/pull/24560
#   https://github.com/pingdotgg/t3code/pull/19491
#   https://github.com/pingdotgg/t3code/pull/18109
#   https://github.com/pingdotgg/t3code/pull/20411
#   https://github.com/pingdotgg/t3code/pull/19393
#   https://github.com/pingdotgg/t3code/pull/16909
#   https://github.com/pingdotgg/t3code/pull/19751
#   https://github.com/pingdotgg/t3code/pull/16741
#   https://github.com/pingdotgg/t3code/pull/16718
#   https://github.com/pingdotgg/t3code/pull/16337
#   https://github.com/pingdotgg/t3code/pull/16336
#   https://github.com/pingdotgg/t3code/pull/16335
#   https://github.com/pingdotgg/t3code/pull/15219
#   https://github.com/pingdotgg/t3code/pull/15947
#   https://github.com/pingdotgg/t3code/pull/15907
#   https://github.com/pingdotgg/t3code/pull/16219
#   https://github.com/pingdotgg/t3code/pull/24809
#   https://github.com/pingdotgg/t3code/pull/24850
#   https://github.com/pingdotgg/t3code/pull/2829
#   https://github.com/pingdotgg/t3code/pull/22889
#   https://github.com/pingdotgg/t3code/pull/26502
#   https://github.com/pingdotgg/t3code/pull/26503
#   https://github.com/pingdotgg/t3code/pull/26681
#   https://github.com/pingdotgg/t3code/pull/26448
#   https://github.com/pingdotgg/t3code/pull/25661
#   https://github.com/pingdotgg/t3code/pull/31670
#   https://github.com/pingdotgg/t3code/pull/31653
#   https://github.com/pingdotgg/t3code/pull/29825
#   https://github.com/pingdotgg/t3code/pull/29727
#   https://github.com/pingdotgg/t3code/pull/30257
#   https://github.com/pingdotgg/t3code/pull/33663
#   apps/server-ex/lib/hal_c2/mcp.ex (POST /mcp, per-thread bearer credentials, JSON-RPC methods)
#   apps/server-ex/lib/hal_c2/web/entry.ex (/mcp refuses a browser Origin)
#   apps/server-ex/lib/hal_c2/mcp/tools.ex (advertised tools, caller access rules, escalation checks)
#   apps/server-ex/lib/hal_c2/claude/thread_runtime.ex (a turn whose MCP server changed resumes in a new process)
#   apps/server-ex/priv/mcp_tools.json, priv/mcp_instructions.md (exported from the Node server)
#   apps/server/src/mcp/McpSessionRegistry.ts (credential idle expiry and revocation)
#   apps/server/src/orchestration-v2/ProviderSessionManager.ts (when a session's credential is made,
#     kept, replaced and revoked)
#   apps/server/src/mcp/toolkits/ (tool definitions and OrchestratorMcpFailure codes)
#   apps/server/src/mcp/AcpMcpStdioBridge.ts, AcpMcpOverAcpBridge.ts (acp-mcp-bridge, acp-mcp-call,
#     MCP over the ACP connection)
#   apps/server/src/mcp/McpHttpServer.ts, McpSessionRegistry.ts, McpProviderSession.ts
#   apps/server/src/orchestration-v2/Adapters/AcpAdapterV2.ts (the server given to ACP sessions)
#   apps/server/src/provider/HalC2OrchestrationInstructions.ts (instructions in ACP prompts)
#   apps/server/src/provider/RuntimeInstructions.ts, apps/server/src/provider/userInputAttachments.ts
#   (runtime info and pull-request linking instructions; first-run and system-prompt delivery)
#   https://github.com/pingdotgg/t3code/pull/33196
#   https://github.com/pingdotgg/t3code/pull/33600
#   https://github.com/pingdotgg/t3code/pull/33632
#   https://github.com/pingdotgg/t3code/pull/33645
#   https://github.com/pingdotgg/t3code/pull/34532
#   https://github.com/pingdotgg/t3code/pull/28683
Feature: The HAL-C2 MCP server agents receive
  Every agent running in a thread gets an MCP server named "hal-c2" so it can
  work with HAL-C2 itself. Each call acts as the thread whose agent made it, and an
  agent can never change a thread that has more power than its own or give a
  thread more.

  Background:
    Given an MC with a project "demo"
    And thread "caller" in "demo" runs on "codex" in full-access mode and default interaction mode
    And "caller" has a turn running on "codex"

  @mc
  Scenario: A thread's agent gets its own credential for the server
    When a run of "caller" starts on "codex"
    Then the agent is given the "hal-c2" server with a bearer credential for "caller" on "codex"
    And asking again for "caller" on "codex" gives the same credential

  @mc
  Scenario: A Codex agent's server allows a tool call longer than the longest wait
    When a run of "caller" starts on "codex"
    Then the agent's "hal-c2" server allows a tool call to run longer than an hour

  @mc
  Scenario: A Claude agent's tool timeout allows a tool call longer than the longest wait
    Then a Claude agent's tool timeout is longer than an hour

  @mc
  Scenario: A wait is cut short of the limit of a provider that cannot raise it
    Then a wait by an agent on "codex" may last an hour
    And a wait by an agent on "claudeAgent" may last an hour
    And a wait by an agent on an ACP provider may not reach a minute

  @mc @plugin-claude
  Scenario: A renewed credential replaces the old one in a running Claude thread
    Given the agent of a running Claude thread uses the "hal-c2" server
    When the thread's credential is renewed
    Then the agent keeps its tools with the new credential
    And the old credential is refused from then on

  @mc @plugin-claude
  Scenario: Claude's MCP credential never appears in process diagnostics
    Given the agent of a running Claude thread uses the "hal-c2" server
    When a client asks for the MC's process diagnostics
    Then Claude's launch and process diagnostics contain no MCP credential

  @mc
  Scenario: Credentials differ per provider instance of a thread
    When "caller" is given credentials for "codex" and for "claudeAgent"
    Then the two credentials are different

  @mc
  Scenario Outline: A request without a valid credential is refused
    When an MCP request arrives <credential>
    Then it is answered with status 401 and error "invalid_mcp_credential"

    Examples:
      | credential                         |
      | with no authorization              |
      | with an unknown bearer credential  |
      | with a non-bearer authorization    |

  @mc
  Scenario: A project can keep the server from its agents
    Given project "demo" turns agent access to HAL-C2 off
    When a run of "caller" starts
    Then the agent is given no "hal-c2" server

  # The sidebar lists a new thread a moment after it is made, and its first run can start
  # before then. The project still decides: the run read the environment's settings
  # once, and the next run, reading the project's, opened a new session.
  @mc
  Scenario: A new thread's first run follows its project's agent access
    Given project "demo" turns agent access to HAL-C2 off
    When a new thread in "demo" starts its first run before the sidebar lists it
    Then the agent is given no "hal-c2" server

  @mc
  Scenario: Initializing reports the server and the instructions for agents
    When the agent of "caller" initializes the MCP session
    Then the answer names server "hal-c2", offers tools and includes HAL-C2's agent instructions
    And the protocol version is the one the agent asked for

  @mc
  Scenario: The agent can ping the server
    When the agent of "caller" sends a ping
    Then it receives an empty result

  # Upstream #36439: a notification the protocol does not define was answered 400, and Antigravity's client then dropped the connection and failed the turn.
  @mc
  Scenario: Notifications get no answer
    When the agent of "caller" sends a notification without an id
    Then the server accepts it with status 202 and no body

  @mc
  Scenario: An unknown method is reported as not found
    When the agent of "caller" calls method "resources/list"
    Then it receives JSON-RPC error -32601 "Method not found: resources/list"

  @mc
  Scenario: An unreadable request is a parse error
    When the agent of "caller" sends a body that is not JSON
    Then it receives status 400 with JSON-RPC error -32700

  @mc
  Scenario: The MC advertises the same tools as the Node server
    When the agent of "caller" lists the tools
    Then every thread, queue, project, worktree, pull request, schedule, delegation, preview and device tool is listed

  @mc
  Scenario: A tool failure is a readable error result, not a protocol error
    When the agent of "caller" reads a thread that does not exist
    Then the tool result is marked as an error
    And it carries code "thread_not_found" with a message

  @mc
  Scenario: A request the MC fails on is answered with a request id to report
    When the agent of "caller" calls a tool without naming it
    Then the tool result is marked as an error
    And it carries code "internal_error" with a message
    And the message names the request id it carries

  @mc
  Scenario: Text that is not UTF-8 in an answer is replaced, not a failed request
    Given the last check of provider "codex" failed with a message that is not UTF-8
    When the agent of "caller" asks for the orchestrator capabilities
    Then "codex" is constrained by that message with its bad bytes replaced

  @mc
  Scenario: The capabilities an agent is told are small enough to read
    Given provider "codex" offers 600 models, each with its own option descriptors
    When the agent of "caller" asks for the orchestrator capabilities
    Then each provider lists at most 25 models, each with an id and a label
    And "codex" reports 600 models in all and that its list is cut short
    And no listed model carries option descriptors
    And the answer is under 20000 characters, where with every option descriptor it is over 100000

  @mc
  Scenario Outline: The capabilities can be narrowed to what the agent is choosing between
    Given provider "codex" offers 600 models, each with its own option descriptors
    When the agent of "caller" asks for the orchestrator capabilities with <arguments>
    Then <result>

    Examples:
      | arguments                                    | result                                                                                |
      | providerInstanceId "codex"                   | "codex" is the only provider and lists all 600 models                             |
      | model "bulk-model-7"                         | only "bulk-model-7" is listed, with its option descriptors                        |
      | query "MODEL 12"                             | the listed models are those whose id or label contains every word of "MODEL 12" |
      | providerInstanceId "codex" and includeOptions | every listed model carries its option descriptors                                 |
      | providerInstanceId "nowhere"                 | it fails with code "invalid_request"                                              |
      | model 7                                      | each provider lists at most 25 models, each with an id and a label                |

  # Upstream #26502: a search word found inside a provider's name was dropped, so "code" on Codex
  # gave the default listing instead of filtering models.
  @mc
  Scenario: A search word that is part of a provider's name still filters its models
    Given provider "codex" offers the models "gpt-code-1" and "gpt-chat-1"
    When the agent of "caller" asks for the orchestrator capabilities with query "code"
    Then "codex" lists "gpt-code-1" and not "gpt-chat-1"
    And a query of "codex" still names the provider and lists its models

  # Upstream #22889: the capabilities list the models worth choosing and say how many were left
  # out. The 25 of the scenarios above is still the most any provider lists.
  @mc
  Scenario: The capabilities list current models and count the rest
    Given provider "opencode" offers 40 current models, legacy models and hidden models
    And the user marked one legacy OpenCode model as a favourite
    When the agent of "caller" asks for the orchestrator capabilities
    Then "opencode" lists its first 8 current models in the user's order, the favourite and any custom models
    And the models left out are counted
    And no legacy or hidden model is listed unless it is a favourite, custom or the caller's own

  # Upstream #22889: these providers have few enough models to list every current one.
  @mc
  Scenario Outline: The capabilities list every current model of a provider with a short catalog
    When the agent of "caller" asks for the orchestrator capabilities
    Then "<provider>" lists every current model it offers

    Examples:
      | provider |
      | codex    |

    # The scenario's test MC offers no model of these providers.
    @backlog
    Examples:
      | provider |
      | claude   |
      | muse     |
      | grok     |

  # Upstream #22889: a search matches every word, legacy models included.
  @mc
  Scenario: Searching the capabilities matches every word
    Given provider "codex" offers the models "sonnet-4-5", "sonnet-3-7" and "opus-4", and the legacy model "sonnet-4"
    When the agent of "caller" asks for the orchestrator capabilities searching "sonnet 4"
    Then the listed models are those whose id or label has both words, legacy models included

  # Upstream #26448: "codex" found only the one legacy model with "codex" in its id. A word that
  # names a provider (its id, driver or name) matches all its models; the rest still narrow.
  @mc
  Scenario: Searching the capabilities by a provider's name lists that provider's current models
    Given provider "codex" offers current models and one legacy model "gpt-5.3-codex-spark"
    When the agent of "caller" asks for the orchestrator capabilities searching "codex"
    Then "codex" lists its current models
    And "codex" reports its legacy model as left out
    And searching "codex gpt 5" lists only its models whose id or label has "gpt" and "5"

  # Upstream #22889: delegating is not limited to the models the short list shows.
  @mc
  Scenario: A task can be delegated to a model the capabilities left out
    Given the capabilities left the OpenCode model "glm-4.5" out of the list
    When the agent of "caller" delegates a task to OpenCode with "glm-4.5"
    Then the subagent runs on "glm-4.5"

  # Upstream #18109: a disabled provider is reported only as disabled, not as missing its
  # executable or failing its health and sign-in checks, which it never ran.
  @mc
  Scenario: A switched-off provider is reported as switched off and nothing else
    Given provider "claude" is switched off
    When the agent of "caller" asks for the orchestrator capabilities
    Then "claude" is unavailable because it is switched off
    And it is not reported as missing, unhealthy or signed out

  @mc
  Scenario: A tool the MC does not implement is refused by name
    When the agent of "caller" calls a tool "hal_c2_teleport"
    Then it fails with code "capability_denied" and "hal_c2_teleport is not available on this MC."

  @mc
  Scenario: A deleted thread's credential no longer acts
    Given "caller" was deleted
    When its agent calls any tool
    Then it fails with code "thread_not_found" and "The calling thread was not found."

  # A running thread is not archived (thread-organization.feature), so its turn ends first.
  @mc
  Scenario: Archiving a thread revokes its agent's credential
    Given the agent of "caller" holds a credential
    And "caller" has no active run
    When "caller" is archived
    Then a call with that credential is refused with "invalid_mcp_credential"

  @mc
  Scenario: A thread that leaves its provider session and comes back keeps its credential
    Given the agent of "caller" holds a credential
    When "caller" leaves its provider session to change workspace and a run of "caller" starts again
    Then the agent is given the same credential

  @mc
  Scenario: Releasing a session that was replaced leaves the new session's credential working
    Given the provider session of "caller" was replaced by a new one that holds the thread's credential
    When the old session is released
    Then the agent of the new session can still call tools

  @mc
  Scenario: A credential made for a session that failed to open is revoked
    Given a credential was made for "caller" and its provider session then failed to open
    When a tool is called with that credential
    Then the call is refused with "invalid_mcp_credential"

  @mc
  Scenario: Browser and device tools are withheld when the access settings cannot be read
    Given the settings that grant agents browser and device access cannot be read
    When a run of "caller" starts
    Then the agent's credential carries neither the browser nor the device capability

  # Upstream #25661: agents drove simulators over ssh and simctl, out of sight of the Device panel
  # and fighting other threads for them, since only Codex was told to use the device tools.
  @mc @priority-high
  Scenario Outline: Every session with device access is told to drive devices through the device tools
    Given the agent of "caller" runs on <provider> with the device capability
    When its session starts
    Then its instructions say to open devices with the device tools and run every launch, tap, screenshot and recording through them
    And they say ssh, simctl and adb stay for builds, installs and logs, and for device actions only when the user asks

    Examples:
      | provider                         |
      | Codex                            |
      | Claude, and its native subagents |
      | OpenCode                         |
      | Cursor                           |
      | an ACP agent                     |

  # Upstream #25661: a session without device access is told nothing new.
  @mc
  Scenario: A session without device access gets no device instructions
    Given the agent of "caller" runs without the device capability
    When its session starts
    Then its instructions say nothing about devices

  # Upstream #32542: with device support off, a project or server that let agents use devices still
  # gave them device tools that could only fail, and told Claude and each of its subagents how.
  @mc @backlog
  Scenario Outline: Agents get no device tools while device support is off
    Given device support is off on the MC
    And agent device access is on for <scope>
    When a run of "caller" starts
    Then the agent is offered no device tools
    And neither its instructions nor its native subagents' say anything about devices
    When the user turns device support on
    Then the agent's next session has the device tools

    Examples:
      | scope              |
      | the environment    |
      | the thread's project |

  # Upstream #25661: a failed screenshot said only "Device screenshot failed.".
  @mc
  Scenario: A device tool that fails says why
    Given no device is open in the thread of "caller"
    When the agent of "caller" asks for a device screenshot
    Then it fails saying no device is open in this thread and to open one first

  # Upstream #26442: thread tools reach any thread of the MC, the caller's project being
  # only where a listing starts (see "Thread tools take any thread in the environment").
  @mc
  Scenario: Threads of other projects can be read
    Given thread "other" belongs to project "elsewhere"
    When the agent of "caller" reads "other"
    Then it receives thread "other"

  @mc
  Scenario Outline: Changing things needs a caller that is itself running
    Given "caller" <state>
    When the agent of "caller" sends a message to another thread of "demo"
    Then it fails with code "parent_not_active"

    Examples:
      | state                                        |
      | has no run starting, running or waiting       |
      | was archived and then given a turn            |
      | is running on a different provider instance   |

  # Upstream #19751: a background subagent outlives its parent's turn and calls tools with
  # the parent thread's credential. The thread lists it as background work while it runs.
  @mc
  Scenario: A caller whose background subagent still runs can still change things
    Given "caller" has no active run
    And "caller" lists a subagent of its own provider instance running in the background
    When that subagent sends a message to another thread of "demo"
    Then the message is sent

  @mc
  Scenario Outline: Background work that is not the caller's does not keep it running
    Given "caller" has no active run
    And "caller" lists a subagent running in the background that <owner>
    When the agent of "caller" sends a message to another thread of "demo"
    Then it fails with code "parent_not_active"

    Examples:
      | owner                                                       |
      | an earlier provider of the thread started                    |
      | runs on a different provider instance than the caller        |
      | has no known owner                                           |

  @mc
  Scenario: Stopping the background work ends the caller's standing
    Given "caller" has no active run and a subagent running in the background
    When the user stops the background work of "caller"
    And the agent of "caller" sends a message to another thread of "demo"
    Then it fails with code "parent_not_active"

  @mc
  Scenario: Delegating still needs a running caller
    Given "caller" has no active run and a subagent running in the background
    When that subagent delegates a task
    Then it fails with code "parent_not_active"

  @mc
  Scenario: Reading does not need a running caller
    Given "caller" has no active run
    When the agent of "caller" lists the threads of "demo"
    Then it receives them

  @mc
  Scenario Outline: A caller never gives a thread broader modes than its own
    Given "caller" runs in <caller mode>
    And thread "target" in "demo" runs in <target mode>
    When the agent of "caller" changes "target"
    Then it fails with code "<code>"

    Examples:
      | caller mode                          | target mode                      | code                               |
      | approval-required runtime mode       | auto-accept-edits runtime mode   | runtime_mode_escalation_denied     |
      | auto-accept-edits runtime mode       | auto runtime mode                | runtime_mode_escalation_denied     |
      | auto runtime mode                    | full-access runtime mode         | runtime_mode_escalation_denied     |
      | plan interaction mode                | default interaction mode         | interaction_mode_escalation_denied |

  @mc
  Scenario: A caller may change a thread with narrower modes
    Given "caller" runs in full-access runtime mode
    And thread "target" in "demo" runs in approval-required runtime mode
    When the agent of "caller" changes "target"
    Then the change is made

  @mc
  Scenario Outline: Environment-wide changes need a full-access, default-mode caller
    Given "caller" runs in <mode>
    When the agent of "caller" <change>
    Then it fails with code "capability_denied"

    Examples:
      | mode                           | change                               |
      | auto runtime mode              | creates a project                    |
      | plan interaction mode          | launches a thread                    |
      | approval-required runtime mode | updates the environment preferences  |

  @mc
  Scenario: An idle credential expires
    Given the agent of "caller" has made no call for longer than the idle limit and has no turn in progress
    When it calls a tool
    Then the call is refused with "invalid_mcp_credential"

  # Upstream #19491: expiry deleted the credential, so the next turn had nothing to renew.
  # Shown on Codex, Claude and an ACP agent.
  @mc
  Scenario: An idle credential works again once its thread starts a turn
    Given the credential of "caller" expired while the thread was idle
    When "caller" starts a new turn and its agent calls a tool
    Then the call is allowed
    But a credential that was revoked stays refused

  # Upstream #18552: a turn waiting over a day on a question or approval lost its credential.
  @mc @priority-high
  Scenario: A credential stays valid while its turn waits longer than the idle limit
    Given "caller" has a turn in progress waiting on the user's answer
    When the user answers after longer than the idle limit
    And the agent of "caller" calls a tool
    Then the call is allowed

  @mc
  Scenario: Stopping a provider session revokes its credentials
    Given the provider session of "caller" stops
    When the old agent calls a tool with its credential
    Then the call is refused with "invalid_mcp_credential"

  @mc
  Scenario: An ACP agent that takes servers over HTTP gets the server with its credential in a header
    Given an ACP agent that advertises HTTP MCP servers
    When a session of "caller" starts on it
    Then the agent is given the "hal-c2" server by address with its credential as an authorization header

  @mc
  Scenario: An ACP agent that takes no HTTP servers gets the server through a local command
    Given an ACP agent that advertises no HTTP MCP servers
    When a session of "caller" starts on it
    Then the agent is given the "hal-c2" server as a local command speaking over standard input and output
    And the credential and address reach that command through its environment, never its command line

  @mc
  Scenario: An ACP agent that can carry MCP over its own connection is offered it there too
    Given an ACP agent that can carry MCP messages over the ACP connection
    When a session of "caller" starts on it
    Then the agent is also offered the "hal-c2" server over the ACP connection under the id "hal-c2"

  @mc
  Scenario: The agent's terminal can find the way to call HAL-C2 tools
    When a session of "caller" starts on an ACP agent
    Then the agent's environment names the MCP address, the credential and the command to run the call
    And the agent's instructions say to call the tools from its terminal when its tools are absent

  @mc
  Scenario: The local command relays an agent's requests to the MC
    Given the local command runs with the MCP address and credential of "caller"
    When the agent writes a request on its input
    Then the MC's answer is written to its output as one line
    And acknowledgements without a body write nothing

  @mc
  Scenario: The local command keeps the MCP session the MC gave it
    Given the MC answered the agent's initialization with a session and a protocol version
    When the agent sends its next request
    Then the request carries that session and protocol version

  @mc
  Scenario: The local command waits for the session to be initialized
    When the agent sends a request before its initialization has been answered
    Then the request is held until the initialization has finished
    And the agent's own responses to the MC are not held

  @mc
  Scenario: A streamed answer reaches the agent event by event
    Given the MC answers a request as a stream of events
    When the local command relays it
    Then each event is written to the agent's output as one line

  # Upstream #29727: events framed with CR-only or mixed line endings were lost, merged into the
  # next one, or held until the stream closed.
  @mc @priority-low
  Scenario Outline: A streamed answer is split into events whatever its line endings
    Given the MC answers a request as a stream of events ended by <endings>
    When the local command relays it
    Then each event is written to the agent's output as one line as soon as it ends

    Examples:
      | endings                   |
      | a carriage return alone   |
      | a carriage return and a line feed |
      | a mix of the two          |

  @mc
  Scenario Outline: The MC being unwell is reported to the agent that asked
    Given the MC answers with an HTTP error <status>
    When the agent had sent <message>
    Then <result>

    Examples:
      | status | message         | result                                                                                       |
      | 502    | a request       | the agent receives error -32603 "HAL-C2 MCP endpoint responded with HTTP 502." for that request |
      | 401    | a notification  | nothing is written, since a notification expects no answer                                   |

  @mc
  Scenario: A line that is not a message is a parse error
    When the agent writes a line that is not valid JSON to the local command
    Then it receives error -32700 "Parse error"

  @mc
  Scenario Outline: The local command refuses to start without what it needs
    Given the local command is started <without>
    Then it ends with status 2 saying what is missing

    Examples:
      | without                            |
      | with no MCP address                |
      | with no credential                 |

  # hal-c2#571: an agent could not find the machines of the cluster it is part of.
  @mc
  Scenario: An agent sees the cluster's other machines
    Given a cluster of two MCs
    And the cluster also holds a machine "Studio" that is offline
    When the agent of "caller" reads the environment and asks what it can delegate to
    Then both answers list the second MC as online and "Studio" as offline, and nothing about how to reach them

  @mc
  Scenario: An MC on its own lists no other machines
    When the agent of "caller" reads the environment and asks what it can delegate to
    Then both answers list no other machines

  # hal-c2#513: an argument under a wrong name was dropped, so a task asked into its own
  # worktree ran in the caller's checkout.
  @mc
  Scenario: A tool refuses an argument it does not have before it does anything
    When the agent of "caller" delegates a task with the argument "worktree"
    Then it is refused naming "worktree" and asking whether "workspace" was meant
    And "caller" has no subagent

  @mc
  Scenario: Metadata a provider adds to a call is not refused
    When the agent of "caller" asks what it can delegate to, sending a "_meta" argument
    Then the capabilities are answered

  @mc
  Scenario: A tool can be called from a terminal in one command
    Given the terminal has the MCP address and credential of "caller"
    When "call orchestrator_capabilities with {}" is run
    Then the tool's result is printed as JSON
    And the call used a fresh authenticated MCP session

  # Upstream #23755: a terminal call printed structured JSON twice, once more as its text fallback.
  @mc
  Scenario: A terminal tool call prints structured JSON once
    Given a tool answers with a structured result and the same JSON as its text, plus the text "The command failed."
    When the tool is called from a terminal
    Then the printed result holds the structured result and "The command failed."
    And not the JSON a second time as text

  @mc
  Scenario Outline: A terminal tool call that cannot be made says why
    When the terminal call is made <how>
    Then it ends with a non-zero status and <message>

    Examples:
      | how                                       | message                                                        |
      | with arguments that are not a JSON object | says the arguments must be a JSON object                       |
      | to an MC that rejects the initialization  | says "HAL-C2 MCP endpoint rejected initialization."            |
      | for a tool that fails                     | says "HAL-C2 MCP tool call failed" with the reason             |

  @mc
  Scenario: Only the HAL-C2 server is offered over the ACP connection
    Given an ACP agent connects to an MCP server over the ACP connection
    When it names a server other than "hal-c2"
    Then the connection is refused with "Unknown ACP MCP server" and the name

  @mc
  Scenario: An ACP session holds at most 16 MCP connections
    Given an ACP agent has 16 MCP connections open over the ACP connection
    When it opens another
    Then it is refused with "Too many MCP-over-ACP connections."

  @mc
  Scenario: A message over 8 MiB is refused over the ACP connection
    When an ACP agent sends an MCP message larger than 8 MiB over the ACP connection
    Then it is refused with "MCP-over-ACP message exceeds 8 MiB."
    And the connection stays usable for smaller messages

  @mc
  Scenario: Closing an MCP connection over ACP ends its MCP session on the MC
    Given an ACP agent has an MCP connection open over the ACP connection
    When it disconnects
    Then the MC's MCP session for it is ended
    And a session the MC no longer has is not an error

  # Upstream #33069: a close that failed forgot the connection, so it could not be tried again and
  # its session stayed open.
  @mc @backlog @priority-low
  Scenario: Closing an MCP connection over ACP can be tried again when it fails
    Given an ACP agent has an MCP connection open over the ACP connection
    When it disconnects and ending the MCP session fails
    Then the agent is told the disconnect failed
    And messages sent while the connection was closing were refused
    When it disconnects again
    Then the MC's MCP session for it is ended
    And an agent that never tries again has the session ended with its own

  @mc
  Scenario: Ending an ACP session closes all its MCP connections
    Given an ACP agent has several MCP connections open over the ACP connection
    When its session ends
    Then every one of them is closed

  # Upstream #38237: an endpoint that never answered the goodbye held up the end of the session, and with
  # it a restore of the thread's files.
  @backlog @mc @priority-low
  Scenario: An MCP connection that does not answer does not hold up the end of an ACP session
    Given an ACP agent has three MCP connections open and their endpoint has stopped answering
    When its session ends or its thread's checkpoint is restored
    Then the MC gives up on all three within about five seconds
    And the session ends and the restore goes ahead

  @mc
  Scenario: ACP prompts carry HAL-C2's instructions only when they change
    Given an ACP agent of "caller" has the "hal-c2" server
    When the agent receives its first prompt, then another in the same mode, then one after the mode changed
    Then the instructions are in the first prompt and in the one after the change, but not in the second

  # Upstream #19393: native slash commands keep their prompt shape. (A bare `/compact` on a
  # thread with no conversation yet is refused before any prompt, so another command stands in.)
  @mc
  Scenario: A slash command stays at the start of an ACP prompt
    When the user sends "/review the open diff" to an ACP agent of "caller"
    Then the prompt is sent without HAL-C2's instructions in front of it

  # Runtime and pull-request instructions of apps/server/src/provider/RuntimeInstructions.ts,
  # given to Cursor, OpenCode, Claude and ACP agents.
  @mc
  Scenario: The agent is told which harness and model it is running as
    Given "caller" runs on "claude" with the model "Opus" and high reasoning effort
    When a run of "caller" starts
    Then the agent's instructions say it is running in HAL-C2 through the Claude Code harness as "Opus" with high reasoning effort
    And they say there is no need to mention this unless asked

  @mc
  Scenario: The model is left out of the runtime instructions when the provider picks it
    Given "caller" runs on a provider whose model is chosen automatically
    When a run of "caller" starts
    Then the agent's instructions name the harness but no model

  @mc
  Scenario: The agent is told it can embed images and videos by absolute path
    When a run of "caller" starts
    Then the agent's instructions say it can embed images and videos in its answer using Markdown with absolute file paths

  @mc
  Scenario: The agent is told to link every pull request it opens
    Given the "hal-c2" server is attached to "caller"
    When a run of "caller" starts
    Then the agent's instructions require linking every pull request it creates or updates to the thread, each layer of a stack included
    And they tell it to list the thread's pull requests before finishing
    And they forbid linking unrelated pull requests
    And they tell it to report a link that failed

  # Upstream #24560: the guidance forbade follow-ups to the same child although the thread send
  # tool supports them.
  @mc @priority-low
  Scenario: The agent is told when to reuse a delegated child and when to delegate afresh
    Given the "hal-c2" server is attached to "caller"
    When a run of "caller" starts
    Then the agent's instructions say an independent review round is a new delegated task
    And they say a follow-up that needs the same child's context is sent to that child's thread

  # Upstream #24850: the instructions and tool text were cut by 60%, each rule stated once where
  # the agent decides, and these rules changed.
  # Upstream #26503: the preview rule also forbade checking an edit the user asked to see in the browser.
  # Upstream #26681: the no-sleep rule had lost its pull request scope, so agents stopped waiting on deploys.
  @mc
  Scenario Outline: The agent's instructions say when to use each HAL-C2 tool
    Given the "hal-c2" server is attached to "caller"
    When a run of "caller" starts
    Then the agent's instructions say <rule>

    Examples:
      | rule                                                                                                          |
      | delegate_task is for another provider's model, settings the user asked for, a worktree, or work past the turn |
      | to link a pull request it creates, takes over or pushes to, and not one it only reads or reviews              |
      | to open the browser preview only when the current request asks for browser work                               |
      | to check and record its own edit in the browser preview when the current request asks for browser work        |

    # The first contradicts "Agents are told work asked for in the background goes to delegate_task"
    # in mcp-thread-tools.feature. The other two need `watch_pull_request`, which the MC lacks.
    @backlog
    Examples:
      | rule                                                                                                          |
      | the provider's own subagent is for same-provider work with no extra settings that ends within the turn        |
      | to watch a pull request only when asked to, or when the asked work waits on its checks or reviews             |
      | to wait on a pull request only through watch_pull_request, while a wait such as a deploy is allowed           |

  @mc
  Scenario: Agents without a system prompt receive the orchestration instructions on a thread's first run only
    Given "caller" runs on an agent that has no system prompt of its own
    And the "hal-c2" server is attached to "caller"
    When the user sends the first message of "caller" and then a second one
    Then the orchestration instructions are in front of the first message
    And the second message is sent without them

  @mc
  Scenario: Orchestration instructions are not given to an agent that has no HAL-C2 server
    Given "caller" runs on an agent that has no system prompt of its own
    And the "hal-c2" server is not attached to "caller"
    When the user sends the first message of "caller"
    Then the message is sent without the orchestration instructions

  @mc
  Scenario: Agents with a system prompt receive the orchestration instructions in it
    Given "caller" runs on an agent that takes a system prompt
    And the "hal-c2" server is attached to "caller"
    When a run of "caller" starts
    Then the orchestration instructions are in the agent's system prompt
    And the user's messages are sent as written

  @mc
  Scenario: Browser tools withheld from an agent are refused and not promised to it
    Given the user withholds agent browser access from "demo"
    When a run of "caller" starts
    Then the agent's credential carries no browser capability
    And a call to a "preview_" tool fails with code "capability_denied"
    And the instructions the agent receives do not tell it that browser tools exist

  @mc
  Scenario: Changing browser access gives a running thread a new credential
    Given the agent of "caller" holds a credential made while browser access was allowed
    When the user withholds agent browser access from "demo" and a run of "caller" starts
    Then the agent is given a new credential without the browser capability
    And the old credential is refused from then on

  @mc
  Scenario: A credential refused at the door is never cached
    When an MCP request arrives with an unknown bearer credential
    Then the answer asks for a bearer credential
    And it forbids storing the answer

  @mc
  Scenario: Thread tools take any thread in the environment
    Given threads in two projects
    When an agent reads, updates or messages a thread of the other project
    Then the tool targets it
    And listing covers one project, the one named or else the caller's
    And writing to another thread needs the caller's live run and a target whose modes are no broader than the caller's

  @backlog @mc @shared
  Scenario: An agent asks for a secret through a private card
    Given an agent needs a credential
    When it asks for a secret with a label and a reason
    Then a card in its thread asks the user for the value
    And saving it gives the agent a one-use reference, never the value
    And the transcript never holds the value

  # Upstream #24809: a one-use reference cannot feed a shell CLI, so agents asked for tokens in
  # chat instead; a secret can now be delivered as a private file the agent's commands read.
  @backlog-desktop @backlog-mobile @mc @shared
  Scenario: An agent asks for a secret its shell commands can read from a private file
    Given an agent needs a token for a command-line tool
    When it asks for a secret to be delivered as a file
    Then the card tells the user the value stays out of chat, in a private file this agent's commands can read for 24 hours
    And saving it gives the agent only the path of a file only the user's account can read
    And the value leaves the secret store, and the file is removed 24 hours after it was made
    And the transcript never holds the value

  # Upstream #33157: a sign-in link in the card's reason could not be clicked, and one in a note was summarized away.
  @backlog-desktop @backlog-mobile @mc @shared @mobile
  Scenario: A secret card shows the agent's sign-in link as a button
    Given an agent signing a CLI in asks for the code with the sign-in address "https://auth.example.com/device"
    Then the card offers "Open auth.example.com"
    And the full address is shown as text the user can copy
    And an address that is not http or https is refused

  # Upstream #27748: agents asked for a sudo password gave up instead of asking through a card.
  @mc
  Scenario: An agent asks for a sudo password through a private card
    Given sudo on the machine asks for a password
    When the user asks the agent to run a command with sudo
    Then the agent asks for the password through a card that delivers it as a file
    And sudo reads the password from that file, never from the command line or chat
    And on a machine where sudo needs no password the agent asks for nothing and runs the command once

  # Upstream #31670: a user who keeps the secret in 1Password had to copy it out into the card.
  @backlog @mc @shared
  Scenario: A secret card is answered with a secret provider reference
    Given the 1Password secret provider "Work" is set up
    And an agent asks for a secret
    When the user answers the card with "op://vault/item/field" in "Work"
    Then the MC reads the value once and keeps it like a typed answer
    And the agent gets only its one-use reference

  # Upstream #31670: a retry after unlocking reads the reference again without a Settings refresh.
  @backlog-desktop @backlog-mobile @mc @shared
  Scenario: A secret card answered with a reference that cannot be read stays open
    Given an agent asks for a secret
    When the user answers the card with a reference that "Work" cannot read
    Then the card says the secret could not be read from "Work", to unlock it and try again or enter the value
    And the card stays open
    When the user unlocks "Work" and answers with the same reference
    Then the card is answered

  # The MC reads the vault with the user's own sign-in, as Settings' check of a reference does.
  @mc
  Scenario: A device that may not use the terminal cannot answer a secret card with a reference
    Given an agent asks for a secret
    And a device paired without terminal:operate
    When the device answers the card with a reference held in "Work"
    Then the MC refuses saying terminal:operate is required
    And the card stays open
    And nothing was read from "Work"

  # Upstream #31653: a masked text field still handed the secret to screen readers.
  # Upstream #29825: Android offered password manager logins in the field.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario Outline: A secret typed into a card <stays>
    Given an agent asks for a secret
    When the user types the secret into the card
    Then it <stays>

    Examples:
      | stays                                                       |
      | is read out by screen readers as hidden, never as its value |
      | is not offered a saved login or kept by a password manager  |

  # Upstream #24809: a retried request to save a secret to a file returns the same file.
  @mc
  Scenario: A retried file secret request returns the same file
    Given an agent asked for a secret delivered as a file and the user saved it
    When the agent repeats the same request
    Then it is given the same file path

  # Upstream #38167: after a context compaction an agent reused an earlier run's request key, and the
  # request came back cancelled with no card shown.
  @backlog @mc @shared
  Scenario: A later run that reuses a request key for a secret gets a card of its own
    Given an agent asked for a secret with the request key "token" and its card timed out with the run
    When a later run of the thread asks for a secret with the request key "token"
    Then a new card asks the user for the value
    And repeating the request within that run still shows only the one card

  # Upstream #34634: a steer that restarted the turn left the card open for good and the agent waiting on it.
  @backlog @mc @shared
  Scenario: A secret card closes when a steer restarts the turn that asked for it
    Given an agent is waiting on an open secret card
    When the user steers the thread in a way that restarts the turn
    Then the card closes as cancelled and can no longer be answered
    And the restarted turn goes on without waiting for it

  # Upstream #24809: a secret saved as a one-use reference cannot be turned into a file.
  @backlog @mc
  Scenario: A secret asked for as a reference cannot be turned into a file
    Given the user saved a secret on a card that asked for a one-use reference
    When the agent asks to save that secret to a file
    Then the request is refused

  # Upstream #30257: a secret the user pasted into chat was copied into children's briefs; the
  # agent now saves it to a private file instead of passing it on.
  @mc
  Scenario: A secret the user pasted in the thread is saved to a private file without a card
    Given the user pasted a pairing code into the thread
    When the agent hands the pasted code to the secret tool to save as a file
    Then the code is saved exactly as pasted to a file only the user's account can read, removed after 24 hours
    And the agent gets the file's path at once, with no card and no wait
    And the code is not logged
    But handing a pasted secret over while asking for a one-use reference is refused

  # Upstream #30257: Claude Code kept the MC's tools behind its tool search, so Claude never saw
  # the secret tool and asked for logins and codes in chat.
  @backlog @mc @plugin-claude
  Scenario: Claude has the secret tool at hand without searching for it
    Given a Claude thread with the MC's tools
    When Claude needs a login, token, PIN or pairing code only the user can give
    Then the secret tool is loaded from the start of the session, the only MC tool that is
    And its instructions tell Claude to open a secret card rather than ask in chat

  # Upstream #30805: agents bundled several credentials into one card whose single-line
  # field collapsed them; the tool now takes one secret per request.
  @backlog-desktop @backlog-mobile @mc @shared
  Scenario: An agent needing several credentials asks for each on its own card
    Given an agent needs three credentials the user copied as three lines
    When it asks the user for them
    Then the thread shows three cards, one labelled for each credential
    And a single request naming more than one value is refused

  # Upstream #26145: a long link in the reason ran off the card and could not be copied whole.
  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: A long link in a secret card's reason can be read and copied whole
    Given an agent asks for a secret with a reason holding a long dashboard link
    When the user looks at the card
    Then the whole link is shown within the card
    And the user can select and copy it

  # Upstream #26151: clicking the card's empty space left nothing focused, so a paste went nowhere.
  @backlog @desktop @priority-low
  Scenario: Clicking a secret card puts the cursor in its field
    Given an agent asks for a secret
    When the user clicks the card outside its field
    Then the card's field takes the typing and a paste
    But a click that ends selecting the reason keeps that selection

  @mc @priority-low
  Scenario: A delegation to a provider whose probe failed tries it again once
    Given the cached state of a provider says it was not found
    And the user has since fixed it
    When an agent delegates a task or creates threads on that provider
    Then the MC probes the provider once more and goes on if it is healthy
    And healthy providers are not probed again

  @backlog @mc
  Scenario: A tool is limited to the callers it declares
    Given a thread runs in a supervised or plan mode
    When its agent starts a thread in another project
    Then the call is allowed
    And the new thread never gets a higher access or interaction mode than the caller has

  @backlog @mc
  Scenario: An agent outside HAL-C2 signs in to an MC's server
    Given the user pointed Claude Code or another agent at the MC's MCP address
    When the agent asks to connect
    Then it is sent through a sign-in where the user approves access with a pairing code or as an administrator
    And the user chooses how much access it gets, from read only to full access
    And the agent can then use the tools that access allows

  # Upstream #32764: an agent signed in from outside a thread was offered tools that could only refuse it.
  # Changes the last step of the passing "An agent outside any thread is told which tools need a thread
  # and how to list threads" (mcp-thread-tools.feature), where those tools are listed and say they need one.
  @backlog @mc
  Scenario: An agent outside HAL-C2 is offered only the tools it can use
    Given an agent outside HAL-C2 has access to the MC's MCP address and works in no thread
    When it asks for the list of tools
    Then tools that act for the calling thread, such as asking the user for a secret or delegating a task, are not in the list
    And calling one of them by name is answered as a tool that does not exist
    And an agent in a thread is still offered them

  # Upstream #32186: the sign-in started on read only; it now starts on Auto, or on a managed policy's highest allowed mode.
  @backlog @mc
  Scenario Outline: An outside agent's sign-in starts on the highest access the user would usually give
    Given <policy>
    When an agent outside HAL-C2 asks to sign in to the MC
    Then the access chosen when the sign-in opens is <chosen>
    And read only and the other allowed choices can still be picked

    Examples:
      | policy                                                   | chosen      |
      | no managed policy limits agent access                    | auto        |
      | a managed policy allows agents no more than auto-accept edits | auto-accept edits |

  @backlog @mc @priority-low
  Scenario: A hosted agent can sign in with an https callback
    Given a hosted agent such as ChatGPT registers an https callback address
    Then it is accepted and the callback must match exactly
    And a loopback callback matches on any port
    And an http callback off loopback is refused
    And a client that asks for a secret is registered as a public client proved by PKCE

  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: Copying an environment's MCP address
    Given the user has an environment saved
    When the user chooses to copy its MCP address
    Then the address is copied with an example command for adding it to an agent

  # Upstream #16909: plain http routes (LAN, Tailscale) get the action too.
  @backlog-desktop @backlog-mobile @shared
  Scenario Outline: The MCP address copied is the route the client reaches the environment by
    Given the user's environment "studio" is reached over <routes>
    When the user chooses to copy its MCP address
    Then the copied address is <address>

    Examples:
      | routes                                                      | address                       |
      | plain http at "http://studio.lan:3773", connected            | on "http://studio.lan:3773"   |
      | "https://studio.ts.net" not connected and "http://10.0.0.5:3773" connected | on "http://10.0.0.5:3773" |
      | "https://studio.ts.net" and "http://10.0.0.5:3773", neither connected | on the first ranked of them, "https://studio.ts.net" |

  # Upstream #20411: optional tool arguments accept null as left out.
  @mc
  Scenario: A HAL-C2 tool called with null for an optional argument treats it as left out
    When an agent reads a thread with "afterPosition" set to null
    Then the thread is read as if "afterPosition" had not been given
    And an argument where null means clearing, such as a project's icon, still clears it

  # Upstream #33196: one-click approval of an outside agent with no code started at Auto; it now
  # starts at Read only, and a typed code is always checked as a code.
  @backlog @mc @shared
  Scenario Outline: An outside agent's sign-in starts at <level> when the code field is <field>
    Given an agent outside HAL-C2 is asking to sign in to the MC
    When the user approves it with the code field <field>
    Then the access it is offered starts at <level>
    And the MC's access policy still caps what can be granted

    Examples:
      | field                        | level     |
      | left empty                   | Read only |
      | holding a valid pairing code | Auto      |

  # Upstream #33196: "Use T3 Code in another app (MCP)" walked app, access and connect over T3
  # Connect's public tunnel, with codes that carry the access level. HAL-C2 Connect was removed;
  # outside agents reach the MC at its own address.
  @dropped @mc @shared
  Scenario: A wizard connects another app to the MC through a hosted tunnel
    When the user chooses "Use in another app (MCP)"
    Then the wizard checks the hosted tunnel, then walks the user through the app, the access level and a code that carries it

  # Upstream #33600: outside agents could approve their sign-in with a T3 Connect account.
  # HAL-C2 Connect was removed; sign-in is approved with a pairing code or as an administrator.
  @dropped @mc @shared
  Scenario: An outside agent's sign-in is approved with a hosted account
    Given an agent outside HAL-C2 is asking to sign in to the MC
    When the user approves it by signing in to a hosted account
    Then the agent gets the access the user chose

  # Upstream #33632: an agent sign-in arriving over T3 Connect is approved on the hosted web app.
  # Upstream #33645: the hosted approval page bound its form token to the browser's relay key.
  # HAL-C2 has no hosted web app and no Connect relay.
  @dropped @mc
  Scenario: An outside agent's sign-in over a hosted tunnel is approved on a hosted page
    Given an agent's sign-in reaches the MC over a hosted tunnel
    Then the MC sends the user to a hosted page to approve it
  # Upstream #33663: "Use in another app (MCP)" opened Grok Bot's web page, not the app.
  @backlog @desktop @priority-low
  Scenario: Setting up HAL-C2 in Grok Bot opens the Grok Bot app
    Given the user is setting up HAL-C2 for use in another app
    When the user chooses Grok Bot
    Then the setup message is copied and the Grok Bot app opens
    And its web page opens when the app cannot
  # Upstream #34532: per-thread MCP token expiry relied only on wall-clock time, so a clock step
  # backward kept an idle or already-expired token alive past 24 hours. Shown on Claude, whose
  # next turn starts with a new credential; a Codex or ACP session keeps its own, which its
  # next turn makes work again (see the upstream #19491 scenario above).
  @mc @plugin-claude
  Scenario: A per-thread MCP token still expires after 24 idle hours if the host clock steps back
    Given a thread's MCP token has been idle for 24 hours
    When the host wall clock steps backward
    Then the token is still rejected as expired until a new turn refreshes it

  # Upstream #35783: secret field gets an eye toggle to show what you typed.
  @backlog @mobile @priority-high
  Scenario: A phone user can check a secret before saving
    When the user types a secret requested by the agent on a phone
    Then the text starts hidden
    And the user can reveal and hide it again without losing the text

  # Upstream #31257: the desktop's card had no way to see what was typed.
  @backlog @desktop @tui
  Scenario: A secret typed on the computer can be checked before saving
    When the user types a secret requested by the agent
    Then the text starts hidden
    And the user can show and hide it again without losing the text or their place in it

  # Upstream #31257: a login took two cards, or the agent asked for the email in the chat.
  # The passing scenarios describe cards that take one value.
  @backlog @mc @shared
  Scenario: One secret card asks for several values
    Given an agent asks for an "Email", which is not secret, and a "Password" on one card
    When the user fills in both and saves
    Then the email was shown as it was typed and the password hidden
    And the agent gets one private file for each value, and never the values
    And the card keeps what was typed when saving fails

  # Upstream #31257: an answer covers exactly the values that were asked for.
  @backlog @mc
  Scenario Outline: A card of several values is not answered in part
    Given an agent asks for an email and a password on one card
    When <answer>
    Then the card stays open and no file is left behind

    Examples:
      | answer                                            |
      | a client answers with one value                   |
      | a client answers with a secret provider reference |
      | the second of the two values cannot be stored     |

  # Upstream #37031: MCP tools no longer advertise non-string enums that Gemini rejects.
  @mc
  Scenario: MCP tools omit enumerations containing non-string values
    Given a tool accepts a numeric version with a fixed set of choices
    When a client requests the tool definitions
    Then the version is advertised as a number without an enumeration

  # Upstream #31319: registration accepts ten redirects but limits the signed client id to 10 KiB.
  # Dropped: the MC has no MCP OAuth sign-in to register with; outside agents use a project
  # credential from a paired client (`/api/mcp/outside`) (#3151).
  @dropped @mc @priority-high
  Scenario: An MCP client can register up to ten redirect addresses
    Given a client supplies ten distinct valid redirect addresses
    When it registers for OAuth access
    Then registration succeeds with all ten addresses

  # Upstream #31319: registration accepts ten redirects but limits the signed client id to 10 KiB.
  # Dropped: the MC has no MCP OAuth sign-in to register with; outside agents use a project
  # credential from a paired client (`/api/mcp/outside`) (#3151).
  @dropped @mc @priority-high
  Scenario: An oversized MCP client identifier is refused at registration
    Given the redirect addresses would produce a signed client identifier over 10 KiB
    When the client registers
    Then registration fails before the client receives an unusable authorization address

  # Upstream #35810: MCP refuses disallowed browser origins with 403 before auth and CORS.
  @mc
  Scenario: A disallowed browser origin cannot probe MCP authentication
    Given a browser origin is not allowed to use MCP
    When it sends an unauthenticated request or a preflight to "/mcp"
    Then the MC returns 403 without a sign-in challenge or a cross-origin grant

  # Upstream #35809: malformed MCP client registration returns an RFC 7591 error body.
  # Dropped: the MC has no MCP OAuth sign-in to register with; outside agents use a project
  # credential from a paired client (`/api/mcp/outside`) (#3151).
  @dropped @mc @priority-high
  Scenario: Malformed MCP registration returns a readable OAuth error
    Given an MCP client sends a string instead of a list of redirect addresses
    When the MC processes registration
    Then it returns HTTP 400 with "invalid_client_metadata" and a description of the mistake

  # Upstream #35808: an MCP sign-in for a resource address ending in a bare "#" was accepted.
  # Dropped: the MC has no MCP OAuth sign-in to register with; outside agents use a project
  # credential from a paired client (`/api/mcp/outside`) (#3151).
  @dropped @mc
  Scenario: An MCP sign-in for a resource address with an empty fragment is refused
    Given an MCP client asks to sign in for the MC's MCP address followed by "#"
    When the MC processes the request
    Then it is refused with "invalid_target"

  # Upstream #28683: clients speaking only MCP 2026-07-28 opened with server/discover and received HTTP 400.
  @mc
  Scenario: The MCP endpoint negotiates protocol 2026-07-28 alongside 2025-06-18
    Given an authenticated MCP client speaks only protocol version "2026-07-28"
    When the client sends a "server/discover" request to "/mcp"
    Then the MC responds with valid discovery metadata instead of HTTP 400
    And clients speaking "2025-06-18" keep their existing behaviour
