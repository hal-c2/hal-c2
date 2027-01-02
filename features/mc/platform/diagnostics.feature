# Sources:
#   https://github.com/pingdotgg/t3code/pull/31761
#   https://github.com/pingdotgg/t3code/pull/39464
#   https://github.com/pingdotgg/t3code/pull/33782
#   https://github.com/pingdotgg/t3code/pull/29641
#   https://github.com/pingdotgg/t3code/pull/34488
#   https://github.com/pingdotgg/t3code/pull/28192
#   https://github.com/pingdotgg/t3code/pull/23274
#   https://github.com/pingdotgg/t3code/pull/24556
#   https://github.com/pingdotgg/t3code/pull/19789
#   https://github.com/pingdotgg/t3code/pull/13697
#   https://github.com/pingdotgg/t3code/pull/13355
#   https://github.com/pingdotgg/t3code/pull/22753
#   https://github.com/pingdotgg/t3code/pull/27904
#   https://github.com/pingdotgg/t3code/pull/27986
#   https://github.com/pingdotgg/t3code/pull/29770
#   https://github.com/pingdotgg/t3code/pull/27503
#   https://github.com/pingdotgg/t3code/pull/29786
#   https://github.com/pingdotgg/t3code/pull/32905
#   apps/server-ex/lib/hal_c2/diagnostics.ex (ps sampler, process list, telemetry, signalProcess, traces)
#   apps/server-ex/lib/hal_c2/environment.ex (server config observability, logs directory)
#   apps/server-ex/lib/hal_c2/web/socket.ex (resourceTelemetry shape)
#   apps/server-ex/test/hal_c2/features_backlog_test.exs (client-trace-forwarding)
#   apps/server/src/serverLogger.ts (log export to a configured logs endpoint)
#   packages/contracts/src/server.ts (server.getTraceDiagnostics, server.getProcessDiagnostics,
#     server.getHostResources, server.getProcessResourceHistory, server.getResourceTelemetryHistory,
#     server.retryResourceTelemetry, server.signalProcess, subscribeResourceTelemetry)
#   apps/server/src/observability/BrowserTraceCollector.ts
#   apps/server/src/cli/triage.ts, apps/server/src/cli/triagePrompt.ts, apps/server/src/triage/triageSession.ts (hal-c2 triage)
#   apps/server-ex/lib/hal_c2/triage.ex, apps/server-ex/priv/triage/playbook.md (hal-c2-service triage, server.prepareTriage)
#   apps/server/src/observability/RpcInstrumentation.ts, Attributes.ts, Metrics.ts (request spans, outcomes, model labels)
#   apps/server/src/resourceTelemetry/HostResources.ts, ResourceTelemetryHistory.ts, Model.ts (host reading, history bounds, deltas, identity, lifecycle counters)
#   apps/server/src/provider/Layers/EventNdjsonLogger.ts (per-record budget, transient event filter, rotation, retention)
#   apps/server/src/provider/Layers/ProviderEventLoggers.ts, apps/server/src/provider/NativeProtocolLogging.ts
#   apps/server/src/provider/acp/AcpNativeLogging.ts (a failed log write never fails the session)
#   apps/server/src/orchestration-v2/Adapters/CodexAdapterV2.ts, ClaudeAdapterV2.ts (what protocol logs leave out)
#   docs/internals/providers.md (Provider diagnostics)
#   docs/internals/resource-telemetry.md
#   docs/user/telemetry.md
#   https://github.com/pingdotgg/t3code/pull/35378
#   https://github.com/pingdotgg/t3code/pull/35975

Feature: MC diagnostics
  The MC reports what it and the processes it started are doing, so the user can find a
  runaway agent or terminal and stop it.

  Background:
    Given a running MC that started a provider and a terminal

  @mc
  Scenario: The MC samples its process tree only on request
    Given nobody watches the resource monitor
    Then the MC takes no samples of the processes under it on its own

  @mc
  Scenario: Watching the resource monitor samples faster
    When a client follows the MC's resource telemetry
    Then the MC samples every two seconds
    And each sample is pushed to the client

  @mc
  Scenario: The faster sampling ends when nobody watches
    Given a client follows the MC's resource telemetry
    When it stops following
    Then the MC stops sampling on its own

  @mc
  Scenario: The process list shows everything the MC started
    When a client asks for the MC's process diagnostics
    Then it lists the provider and the terminal with their CPU and memory

  @mc
  Scenario: The MC keeps an hour of resource history
    Given the MC has run for two hours
    When a client asks for its resource telemetry history
    Then it receives the last hour of samples

  @mc
  Scenario: A process's history is available on its own
    When a client asks for one process's resource history
    Then it receives that process's samples from the last hour

  @mc
  Scenario: The MC reports the host's resources
    When a client asks for the host's resources
    Then it receives the host's CPU count and memory

  @mc
  Scenario: Retrying telemetry samples at once
    When a client asks the MC to retry resource telemetry
    Then the MC takes a sample immediately

  @mc
  Scenario: I/O counters are reported as unavailable
    # The MC reads I/O from /proc/<pid>/io; where that is missing it says so.
    When a client reads a process sample on a platform that does not count I/O
    Then its I/O is marked unavailable rather than zero

  @mc
  Scenario: A client stops a runaway process
    Given the process list shows a provider process
    When a client signals that process to terminate
    Then the process stops

  @mc
  Scenario: The MC refuses to signal a process that is not its own
    When a client signals a process id that is not under the MC
    Then the MC refuses

  @mc
  Scenario: The MC refuses to signal a reused process id
    Given a process the client saw has exited and its id was reused
    When the client signals it with the start time it saw
    Then the MC refuses because it is no longer the same process

  @mc
  Scenario: Trace diagnostics say the MC records no traces
    When a client asks for trace diagnostics
    Then the MC answers that it does not record traces

  @mc
  Scenario: The server config names the logs directory
    When a client reads the MC's server config
    Then it names the directory the MC writes its logs to
    And it says tracing export is off

  @mc
  Scenario: The MC records traces the user can inspect
    Given tracing is enabled on the MC
    When a turn runs
    Then trace diagnostics list the turn's spans

  # Upstream #27904: traces and logged failures kept the connection ticket and proof in request URLs,
  # and the state folder was readable by everyone.
  # Upstream #27986: pairing tokens and OAuth codes, states and challenges are redacted the same way.
  @mc @priority-high
  Scenario Outline: Credentials in a request's address never reach a trace or a log
    Given tracing is enabled on the MC
    When a request arrives whose address carries <credential>
    Then its traces, exported spans and logged failures show the value replaced by a redaction marker
    And the rest of the request is still traced

    Examples:
      | credential                                  |
      | the ticket that opens a connection          |
      | the proof that binds a request to a device  |
      | a pairing token or pairing link             |
      | an OAuth code, state or challenge           |

  # Upstream #27904: the state folder was readable by everyone.
  @mc @priority-low
  Scenario: The MC's state folder is readable only by its owner
    When the MC starts
    Then its state folder can be read only by the user the MC runs as

  # Upstream #13697 times Node's event loop. The MC runs on the BEAM, which has no single loop
  # to time, so a stall recorder is not carried.
  @dropped @mc
  Scenario: The MC records a stall in its trace when it stops answering for seconds
    Given tracing is enabled on the MC
    When the MC does not answer for ten seconds
    Then the trace records a stall with the CPU and memory use around it

  # Legacy: apps/server/src/observability/RpcInstrumentation.ts (RPC_SPAN_PREFIX, DEFAULT_RPC_SPAN_ATTRIBUTES)
  @mc @priority-low
  Scenario: Each request a client makes is a span naming its method
    Given tracing is enabled on the MC
    When a client makes a request over its connection
    Then trace diagnostics list a span "ws.rpc.<method>" for it
    And the span says the request came over a websocket

  # Legacy: apps/server/src/observability/RpcInstrumentation.ts (RPC_METHODS_WITH_TRACING_DISABLED)
  @mc @priority-low
  Scenario: Reading diagnostics does not fill the trace with its own requests
    Given tracing is enabled on the MC
    When a client reads trace diagnostics, process diagnostics or a process's resource history, or signals a process
    Then those requests leave no spans
    And other requests still do

  # Legacy: apps/server/src/observability/RpcInstrumentation.ts (observeRpcEffect, observeRpcStream), Attributes.ts (outcomeFromExit)
  @mc @priority-low
  Scenario Outline: Requests are counted by how they ended
    When a client's request <ending>
    Then the MC counts it with the outcome "<outcome>"
    And its duration is recorded

    Examples:
      | ending                                        | outcome   |
      | is answered                                   | success   |
      | fails                                         | failure   |
      | is stopped because the client left            | interrupt |
      | is a subscription that ends with an error     | failure   |
      | is a subscription that ends in success        | success   |

  # Legacy: apps/server/src/observability/Attributes.ts (normalizeModelMetricLabel), Metrics.ts
  @mc @priority-low
  Scenario Outline: Metrics name a model's family, never the model
    When a turn runs on the model "<model>"
    Then its metrics carry the model label "<label>"

    Examples:
      | model              | label  |
      | gpt-5.4            | gpt    |
      | Claude-Opus-4      | claude |
      | gemini-2.5-pro     | gemini |
      | grok-build         | other  |

  # Legacy: apps/server/src/resourceTelemetry/HostResources.ts (sample: two readings 200 ms apart)
  @mc @priority-high
  Scenario Outline: Host CPU use is measured over a short interval or left blank
    Given the host's CPU counters <state>
    When a client asks for the host's resources
    Then CPU use is <reported>

    Examples:
      | state                                              | reported                              |
      | advance between two readings a moment apart        | the share of that interval not idle   |
      | did not advance                                    | left blank                            |
      | belong to a different number of cores than before  | left blank                            |

  # Legacy: apps/server/src/resourceTelemetry/HostResources.ts (MemAvailable, vm_stat, clamp to total)
  @mc @priority-low
  Scenario: Available memory is what the host says can be used without swapping
    When a client asks for the host's resources
    Then available memory is the figure the operating system reports as available, not merely free
    And it is never above the host's total memory

  # Legacy: apps/server/src/resourceTelemetry/HostResources.ts (Cache with a five second TTL)
  @mc @priority-low
  Scenario: Many clients asking for the host's resources cause one reading
    Given three clients ask for the host's resources within five seconds
    Then the host is read once and all three get that reading

  # Legacy: apps/server/src/resourceTelemetry/ResourceTelemetryHistory.ts (normalizeResourceTelemetryHistoryInput)
  @mc @priority-high
  Scenario Outline: A history request is held to what the MC keeps
    When a client asks for resource history over <window> in buckets of <bucket>
    Then the history covers <window used> in buckets of <bucket used>

    Examples:
      | window     | bucket     | window used | bucket used |
      | 3 hours    | 1 minute   | 1 hour      | 1 minute    |
      | 100 ms     | 100 ms     | 1 second    | 1 second    |
      | 10 minutes | 1 hour     | 10 minutes  | 10 minutes  |
      | 10 minutes | 10 ms      | 10 minutes  | 1 second    |

  # Legacy: apps/server/src/resourceTelemetry/ResourceTelemetryHistory.ts (observed RSS, "uses observed RSS for the history-window peak")
  @mc @priority-high
  Scenario: A process's peak memory in a history window is what was seen in that window
    Given a process whose memory reached 2 GiB an hour ago and has been 300 MiB since
    When a client asks for the last ten minutes of resource history
    Then that process's peak memory for the window is 300 MiB

  # Legacy: apps/server/src/resourceTelemetry/ResourceTelemetryHistory.ts ("prorates a cumulative delta that crosses the history window boundary",
  #   "uses the preceding sample as a baseline without attributing pre-window deltas", "retains cumulative baselines while a process is absent")
  @mc @priority-low
  Scenario Outline: CPU time and I/O in a history window count only what happened inside it
    Given a process whose counters were read before and during the window
    When a client asks for resource history over that window
    Then <counted>

    Examples:
      | counted                                                                                      |
      | what the process did before the window started is not attributed to the window               |
      | a reading that straddles the window's start is shared out by the time that falls inside      |
      | a process missing from one sample keeps its earlier reading as its baseline for the next     |
      | a process that started inside the window counts what it did before its first reading         |

  # Legacy: apps/server/src/resourceTelemetry/Model.ts (delta, MAX_DELTA_INTERVAL_MS)
  @mc @priority-high
  Scenario Outline: A process's CPU time and I/O are counted as differences between samples
    Given a process with a reading of <earlier> and then a reading of <later> taken <apart>
    Then the interval adds <added>

    Examples:
      | earlier | later | apart       | added       |
      | 100     | 160   | 5 seconds   | 60          |
      | 160     | 100   | 5 seconds   | nothing     |
      | 100     | 160   | 90 seconds  | nothing     |

  # Legacy: apps/server/src/resourceTelemetry/Model.ts (processIdentityKey: pid and start time)
  @mc @priority-high
  Scenario: A process that reuses an id is a new process
    Given a process was sampled and then exited
    And a new process took the same id with a different start time
    When the MC takes the next sample
    Then the new process is counted from zero rather than as a continuation of the old one

  # Legacy: apps/server/src/resourceTelemetry/Model.ts (processStarts, processExits per group)
  @mc @priority-low
  Scenario: The monitor counts the processes it saw start and exit
    Given the MC saw an agent process start and exit between two samples
    When a client reads the resource telemetry
    Then the backend group shows one start and one exit
    And the total across everything HAL-C2 runs shows them too

  # Legacy: apps/server/src/resourceTelemetry/Model.ts (tree ordering by depth then id)
  # The MC lists only the processes under its own, so no listed process lacks a parent:
  # the legacy rule for those (after the rooted trees) has nothing to order here.
  @mc @priority-low
  Scenario: The process list is ordered as a tree
    Given the MC started a provider that started two helpers
    When a client asks for the MC's process diagnostics
    Then each process is listed right after its parent, followed by that process's own children
    And a process's children are ordered by id
    And the list starts at the MC's own process

  # The clients' half is "Process diagnostics show which thread a process belongs to" in
  # threads/heavy-runs.feature.
  @mc
  Scenario: The process list says which thread a process belongs to
    Given the agent of one thread started two helpers
    And a program runs in the terminal of another thread
    When a client asks for the MC's process diagnostics
    Then the agent and its helpers are listed under its thread
    And the terminal's shell and the program in it are listed under the other thread
    And the MC's own process is listed under no thread

  @mc @priority-high
  Scenario: The trace file rolls over at 10 MiB and keeps ten older files
    Given tracing is enabled on the MC
    When the trace file reaches 10 MiB
    Then it moves aside as the newest backup and the oldest backup is dropped
    And the MC keeps writing to a new trace file

  # Upstream #27503: rotation read any number-like suffix as a backup, so files such as
  # "debug.log.04" or "debug.log.4.0" beside the log were deleted.
  @mc @priority-low
  Scenario Outline: Rolling the trace file over keeps files that are not its backups
    Given tracing is enabled on the MC
    And the trace file's folder holds the file "<name>" beside the trace file's backups
    When the trace file reaches 10 MiB
    Then "<name>" is kept

    Examples:
      | name                    |
      | server.trace.ndjson.04  |
      | server.trace.ndjson.4.0 |
      | server.trace.ndjson.0x4 |

  @mc
  Scenario: The MC accepts client spans
    Given client tracing is on
    When a client exports spans to its MC
    Then the MC accepts them instead of answering not found

  # Sending those spans on to the user's collector is the observability plugin's
  # job: features/settings/observability.feature (@plugin-observability). With no
  # exporter running the MC sends nothing anywhere.

  @mc
  Scenario: The MC reports per-process I/O
    When a client reads a process sample on a platform that counts I/O
    Then the sample includes read and write bytes

  @mc
  Scenario: A large provider payload is logged as a summary within 64 KiB
    Given provider event logging is on
    When a provider sends a response larger than 64 KiB or nested deeper than the log allows
    Then its log record is a structural summary of at most 64 KiB
    And the summary keeps the routing ids, method, status and error fields
    And the provider still receives and handles the full response

  # Upstream #29641: Cursor turns wrote every streamed assistant and thinking delta to
  # provider logs; Cursor now skips streaming deltas like the other providers.
  @mc
  Scenario: Streaming deltas are left out of provider event logs
    Given provider event logging is on
    When a provider streams text, command output and plan deltas
    Then the log keeps lifecycle events, responses and failures but not the deltas

  # Upstream #19789: provider logs skip Claude's thinking-token counters
  @mc @plugin-claude @priority-low
  Scenario: Claude's thinking-token counters are left out of provider event logs
    Given provider event logging is on
    When a Claude turn thinks and finishes
    Then the log has no thinking-token counter updates
    And it keeps Claude's usage and result records

  # Rotation and retention of apps/server/src/provider/Layers/EventNdjsonLogger.ts
  # (10 MiB a file, ten files a thread, 512 MiB and 14 days in all). The MC rotates in
  # provider_log.ex and prunes in provider_log/retention.ex.
  @mc @priority-low
  Scenario: Provider event logs rotate at 10 MiB and keep ten files for each thread
    Given provider event logging is on
    When a thread's provider log passes 10 MiB
    Then the log continues in a new file for that thread
    And at most ten files are kept for that thread, the oldest dropped first

  # Upstream #29770: delegated thread IDs share a long prefix, so every delegated thread of one
  # parent wrote into the same provider log.
  @mc @priority-low
  Scenario: Delegated threads each get their own provider event log
    Given provider event logging is on
    And "parent" delegated two tasks whose thread IDs share a prefix longer than a log name holds
    When both delegated threads run
    Then each writes its events to a provider log of its own
    And a thread with a short ID keeps its log's name

  @mc @priority-low
  Scenario: Old and excess provider event logs are removed
    Given provider event logging is on
    And the provider logs hold files older than 14 days and more than 512 MiB in all
    When the MC checks the provider logs
    Then files older than 14 days are removed
    And the oldest files are removed until the logs fit in 512 MiB
    And the file a thread is still writing to is kept

  # Upstream #23274: a running server held every finished thread's current log as in use, so neither limit reclaimed it.
  @mc @priority-low
  Scenario: A finished thread's provider log falls under the limits while the MC keeps running
    Given provider event logging is on
    And a thread wrote its provider log and has written nothing since the last check
    When the MC checks the provider logs again without restarting
    Then that thread's log is removed like any other once it is older than 14 days
    And it counts as removable when the logs pass 512 MiB

  @mc @priority-low
  Scenario: Provider events outside any thread share one log
    Given provider event logging is on
    When a provider sends an event that belongs to no thread
    Then the event is written to the shared provider log

  @mc @priority-low
  Scenario: Provider event logging that cannot start does not stop the MC
    Given provider event logging is on
    And the provider log folder cannot be created
    When the MC starts
    Then the MC starts without provider event logging
    And a warning says why

  @mc @priority-low
  Scenario: A provider event that cannot be logged does not fail the agent's session
    Given provider event logging is on
    And an ACP agent is running a turn
    When writing one of its events to the log fails
    Then the turn carries on
    And the MC logs a warning about the write

  @mc @priority-low
  Scenario: Provider event logs hold HAL-C2's own events beside the provider's
    Given provider event logging is on
    When a provider runs a turn
    Then the log holds the events as the provider sent them
    And the events HAL-C2 made of them

  @mc @priority-low
  Scenario: A running tool's growing output is logged once it settles
    Given provider event logging is on
    When a provider reports a tool's output growing while the tool runs
    Then the log keeps the tool's start and its final result
    And not each intermediate snapshot

  @mc @priority-low
  Scenario: Raw frames are not logged when their decoded form is
    Given provider event logging is on
    When a provider's raw frame is decoded
    Then the log keeps the decoded frame
    And a frame that failed to decode is logged as a failure

  # CodexAdapterV2.ts redactCodexProtocolValue, ClaudeAdapterV2.ts (query options logged
  # without env, MCP server headers or callbacks).
  @mc @plugin-codex
  Scenario Outline: Codex protocol logs never hold credentials
    Given provider event logging is on
    When a Codex protocol message carries <content>
    Then the log shows "[REDACTED]" in its place

    Examples:
      | content                                                                     |
      | a value that starts with "Bearer "                                          |
      | a field whose name ends in authorization, apikey, token, password or secret |
      | either of those inside JSON carried as text                                 |
      | a credential field that holds an object rather than text                    |
      | a bearer token in the middle of a command line or tool output               |

  @mc @plugin-claude
  Scenario: Claude's logged start-up options leave out its environment and credentials
    Given provider event logging is on
    When a Claude session starts with the "hal-c2" server attached
    Then the logged options name the model, mode and working folder
    And they hold no environment values and no credential for the "hal-c2" server

  # Upstream #24556: signed asset and upload URLs carry their token in the path, so they get no HTTP span.
  # The MC traces them with the token replaced by a redaction marker instead.
  @mc @priority-high
  Scenario Outline: Traces never record a signed URL's token
    Given tracing is enabled on the MC
    When a client uses <url>
    Then no recorded trace holds that URL's token

    Examples:
      | url                      |
      | a signed asset URL       |
      | an attachment upload URL |
      | a webhook URL            |

  # Upstream #39464: with request logging on, the whole path of a signed address was written to the
  # log.
  @backlog @mc @priority-high
  Scenario Outline: The MC's logs never hold a signed URL's token
    Given the MC logs every request it gets
    When a client uses <url>
    Then the MC's logs do not hold that URL's token
    And requests to other addresses are still logged

    Examples:
      | url                      |
      | a signed asset URL       |
      | an attachment upload URL |
      | a webhook URL            |

  # The triage command is run by an operator next to an installed HAL-C2, with or without an
  # MC running.
  @mc @priority-low
  Scenario: The triage command writes a context file and a prompt for an agent to investigate
    When the operator runs "hal-c2 triage"
    Then a new folder under the triage reports holds "context.md" and "prompt.md"
    And the context names the HAL-C2 version, its release tag, the operating system and the launch command
    And the context says whether an MC is running, naming the dead process when its state file is stale
    And the context lists the folders HAL-C2 keeps its files in

  @mc @priority-low
  Scenario: The triage command hands the prompt to the one agent that is installed
    Given only the Claude command-line agent is installed
    When the operator runs "hal-c2 triage"
    Then Claude opens interactively in the triage folder with the prompt
    And the triage command exits with Claude's exit status

  @mc @priority-low
  Scenario: The triage command can pass a model to the agent
    Given only the Codex command-line agent is installed
    When the operator runs "hal-c2 triage --model gpt-5"
    Then Codex opens with the model "gpt-5"

  @mc @priority-low
  Scenario: With two agents installed the triage command asks which to use
    Given both Claude and Codex are installed
    And the operator is at a terminal
    When the operator runs "hal-c2 triage"
    Then the operator is asked which agent to use

  @mc @priority-low
  Scenario: With two agents installed and no terminal the triage command asks for a choice up front
    Given both Claude and Codex are installed
    And there is no terminal to ask on
    When the operator runs "hal-c2 triage"
    Then the command fails saying to re-run with an agent named

  @mc @priority-low
  Scenario: Naming an agent that is not installed fails
    Given Codex is not installed
    When the operator runs "hal-c2 triage --agent codex"
    Then the command fails saying "codex" is not installed or was not found on the path

  # Upstream #31761: a machine with only Antigravity's command-line agent had no agent to triage with.
  @mc @backlog @priority-low
  Scenario: The triage command can hand the prompt to Antigravity
    Given the Antigravity command-line agent "agy" is installed beside Codex
    When the operator runs "hal-c2 triage --agent antigravity"
    Then Antigravity opens interactively in the triage folder with the prompt
    And without "--agent" Antigravity is among the agents the operator is asked to choose from
    But the runtime HAL-C2 installs for Antigravity threads does not count as that agent

  # Upstream #22753: triage ran only from a terminal, out of reach from the apps.
  @mc @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: The user starts triage from the command palette
    When the user chooses "Triage an issue" in the command palette
    Then a thread under "No project" opens on the machine on screen, asking "What went wrong?"
    And its draft links the triage playbook
    And the user can pick any provider, describe the problem and send it

  # Upstream #22753: the source of the running version is fetched while the user writes.
  @mc @priority-low
  Scenario: Triage from the app fetches the source of the version the MC runs
    When a client asks the MC to prepare triage
    Then the context file and the prompt are written as "hal-c2 triage" writes them
    And the source of the MC's version is fetched into the triage source checkouts in the background
    And the context tells the agent it runs inside the MC it checks, so it gives restart steps instead of restarting

  # Upstream #22753
  @backlog @desktop @mobile @priority-low
  Scenario: Triage that cannot start points to the command
    Given the machine on screen cannot start threads under "No project"
    When the user chooses "Triage an issue"
    Then the user is told triage could not start and to run "hal-c2 triage" instead

  @mc @priority-low
  Scenario: With no agent installed the triage files are left to paste into any agent
    Given neither Claude nor Codex is installed
    When the operator runs "hal-c2 triage"
    Then the command says where "prompt.md" and "context.md" were written
    And it says to paste the prompt into an agent of the operator's choice

  @mc @priority-low
  Scenario: The triage prompt investigates without changing the installation or filing on its own
    When the agent follows the triage prompt
    Then it asks the user what went wrong before looking
    And it reads the source at the installed release tag, not the latest source
    And it does not patch the installed source
    And it files a report only after the user explicitly agrees

  # Upstream #32905: every status refresh of a repository without a remote counted as a failure.
  @mc @priority-low
  Scenario: A repository without a remote adds no failures to diagnostics
    Given a project's repository has no remote
    When its git status refreshes
    Then diagnostics count no failure for it
  # Upstream #34488: a failed stdout log write on a full disk crashed the MC process.
  @mc
  Scenario: A full disk does not crash the MC through a failed log write
    Given the filesystem holding the MC's log output becomes completely full
    When the MC writes log lines while handling requests
    Then the MC absorbs the log-write failure and stays running instead of crashing

  # Upstream #28192: when hal-c2 triage's launched agent exited non-zero, triage stopped silently without pointing at the prompt.
  @mc @priority-low
  Scenario: When the triage agent fails to start, hal-c2 triage points at the written prompt
    Given Codex or Claude is installed but exits with a non-zero status when started
    When the operator runs "hal-c2 triage"
    Then the command exits with the agent's status and prints which agent exited and its exit code
    And it prints the paths to "prompt.md" and "context.md" along with the launch prompt so the operator can run an agent manually
  # Upstream #35378: desktop startup log pruning parsed backup suffixes with Number(), deleting
  # non-canonical neighbour files such as ".04", ".4.0", ".4e0", ".0x4" and ".+4".
  @backlog @desktop @priority-low
  Scenario Outline: Desktop startup log pruning keeps files whose suffix rotation never creates
    Given the desktop log folder holds "<name>" beside the rotating log backups
    When the desktop app starts and prunes overflow log backups
    Then "<name>" is kept while canonical overflow backups above the retention limit are removed

    Examples:
      | name                 |
      | server-child.log.04  |
      | server-child.log.4.0 |
      | server-child.log.4e0 |
      | server-child.log.0x4 |
      | server-child.log.+4  |

  # Upstream #33782: triage follows the draft when you switch machines.
  @mc @shared @backlog-desktop @backlog-mobile @backlog-tui
  Scenario: A triage draft follows its destination
    When the user moves an unsent triage draft to another machine
    Then the destination prepares its own context and playbook
    And the draft links the new playbook while preserving edits made during the move

  # Upstream #33782: triage follows the draft when you switch machines.
  @mc @shared @priority-high @backlog-desktop @backlog-mobile @backlog-tui
  Scenario: A failed triage move keeps the original draft
    Given the destination cannot prepare triage
    When the user moves a triage draft there
    Then the draft stays on the original machine and the user sees the reason

  # Upstream #35975: Codex protocol records from a shared app-server were written to _global
  # instead of the thread's own protocol log file. The MC never shares one: each Codex thread
  # runs its own app-server, logged under that thread (codex/thread_runtime.ex).
  @dropped @mc @priority-low
  Scenario: Codex protocol records are written to the log of the thread they belong to
    Given two Codex threads share one Codex app-server process
    When protocol records arrive carrying a thread identifier
    Then each record is written to that thread's own protocol log
    And records without a thread identifier are written to the global protocol log
