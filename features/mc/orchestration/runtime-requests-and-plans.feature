# Sources:
#   https://github.com/pingdotgg/t3code/pull/14884
#   https://github.com/pingdotgg/t3code/pull/33535
#   packages/contracts/src/orchestrationV2.ts (runtime-request.respond, runtime-request.updated,
#     thread.user-input.dismiss, plan.updated, turn-item.updated, node.updated)
#   apps/server-ex/lib/hal_c2/orchestration.ex (runtime-request.respond, thread.user-input.dismiss,
#     implemented_plan, a run start or a taken steer closing background questions)
#   apps/server-ex/lib/hal_c2/orchestration/recovery.ex (background questions left open at start)
#   apps/server-ex/lib/hal_c2/orchestration/turn_writer.ex (open_request, open_question,
#     resolve_request, plans)
#   apps/server/src/orchestration-v2/ (runtime request lifecycle)
#   apps/server/src/orchestration-v2/Orchestrator.ts, RuntimeRequestService.ts (answers given by
#     message, optional questions, requests that cannot be resumed)
#   apps/server/src/orchestration-v2/ProviderRuntimeRecoveryService.ts (requests at startup and shutdown)
#   apps/server/src/orchestration-v2/ProviderSessionManager.ts (requests when a session closes, requests
#     raised before a run)
#   apps/server/src/orchestration-v2/ProviderEventIngestor.ts (requests at turn end, step durations)
#   apps/server/src/orchestration-v2/EventSink.ts (an answer racing the end of its turn)
#   apps/server/src/orchestration/decider.ts (thread.user-input.respond and .dismiss refusals)
Feature: Approvals, questions and plans
  A provider can stop to ask for approval or to ask the user questions. The
  engine records each as a pending runtime request with a waiting item, and the
  user's answer resolves it. Plans the agent proposes are tracked so a later
  message can implement them.

  Background:
    Given an MC with a project "demo"
    And thread "t1" exists in "demo" with a running turn

  @mc
  Scenario Outline: A provider asking for approval opens a pending request
    When the provider asks for approval of a <kind> with prompt "May I?"
    Then "t1" has a pending runtime request of kind "<kind>" answerable live
    And the run has a waiting approval request item with prompt "May I?"

    Examples:
      | kind        |
      | command     |
      | file-change |
      | file-read   |
      | permission  |

  @mc
  Scenario: Approving a request resolves it and resumes the provider
    Given the provider asked for approval of a command
    When the user approves the request
    Then the request is resolved with decision accept
    And the approval item is completed

  # Codex is told to accept a command once even when the user allows it for longer: it would
  # keep an acceptForSession past the access mode the user gave it in, and could not be told
  # to forget. HAL-C2 remembers the allowance (providers/permission-modes.feature).
  @mc
  Scenario Outline: Every approval decision reaches the provider
    Given the provider asked for approval of a command
    When the user responds with decision "<decision>"
    Then the provider receives decision "<received>"
    And the request records decision "<decision>"

    Examples:
      | decision         | received         |
      | accept           | accept           |
      | acceptForSession | accept           |
      | acceptAlways     | accept           |
      | decline          | decline          |
      | cancel           | cancel           |

  @mc
  Scenario: A response without a decision declines
    Given the provider asked for approval of a command
    When the user responds to the request without a decision
    Then the request is resolved with decision decline

  @mc
  Scenario: Responding to a request nobody is waiting for is refused
    When the user responds to request "runtime-request:codex:gone"
    Then the command fails with "no pending request"

  @mc
  Scenario: A provider asking questions opens a user input request
    When the provider asks the user "Which database?" with options
    Then "t1" has a pending runtime request of kind "user_input"
    And the run has a waiting user input request item with the question

  @mc
  Scenario: Answering questions sends the answers to the provider
    Given the provider asked the user "Which database?"
    When the user answers "Postgres"
    Then the provider receives the answer "Postgres"
    And the user input item is completed with the answer

  # Codex's own shape for chosen options, `{"answers": [...]}`, is the same answer as
  # the list: the provider, the transcript and the recorded answer have the list.
  @mc
  Scenario: Options chosen in Codex's own shape are answered as chosen
    Given the provider asked the user "Which database?"
    When the user answers with the options "SQLite" in Codex's own shape
    Then the provider receives the answer "SQLite"
    And the user input item is completed with the options "SQLite"

  # A runtime given answers it cannot send as text leaves them out instead of failing.
  @mc
  Scenario: Codex is given only the answers that are text
    Given the provider asked the user "Which database?"
    When the Codex runtime is given the options "SQLite" in Codex's own shape and a map
    Then the provider receives the answer "SQLite"

  # Upstream #14884: unusable answers are refused while the question stays open
  @mc
  Scenario: An answer the provider cannot use is refused and the question stays open
    Given the provider asked the user "Which database?"
    When a caller answers with a number instead of text
    Then the answer is refused
    And "Which database?" is still waiting for an answer

  @mc
  Scenario: Files attached to an answer are named with where they were saved
    Given the provider asked the user "Show me the error"
    When the user answers "Here" attaching "error.png"
    Then the provider receives "Here" followed by a line naming "error.png" and its saved path

  @mc
  Scenario: An answer whose attachment is no longer available is refused
    Given the provider asked the user "Show me the error"
    When the user answers attaching a file whose upload expired
    Then the command fails asking the user to attach it again

  @mc
  Scenario: Dismissing questions closes them without answering
    Given the provider asked the user "Which database?"
    When the user dismisses the questions
    Then the provider is told the questions were dismissed
    And the request is no longer pending

  # The MC lets the user dismiss any question, and each adapter tells its provider so
  # (Codex gets no answers, Claude a denial, ACP and Antigravity a cancel); the Node
  # server refuses to dismiss one the provider waits on. Which is right is open.
  @backlog @mc @priority-high
  Scenario: A question the provider is blocked on cannot be dismissed
    Given the provider is blocked until it gets an answer to "Which database?"
    When the user dismisses the questions
    Then the command fails with "This question needs an answer. Answer it or stop the turn."
    And the request is still pending

  @mc
  Scenario Outline: A question that was already answered or dismissed cannot be dismissed again
    Given the provider asked the user "Which database?"
    And the questions were already <done>
    When the user dismisses the questions
    Then the command fails with "This question has already been answered."

    Examples:
      | done      |
      | answered  |
      | dismissed |

  @mc
  Scenario: A question answered by message needs every question answered
    Given the provider asked two questions it does not wait on
    When the user answers only the first
    Then the command fails with "Answer each question before sending."
    And nothing is sent to the thread

  @mc
  Scenario: A file cannot be attached to a question that only takes fixed choices
    Given the provider asked the user "Which database?" with fixed choices only
    When the user answers attaching "schema.sql"
    Then the command fails with "This question does not accept file references."

  @mc
  Scenario: Files attached to an answer for a question that is no longer pending are refused
    Given the provider asked the user "Show me the error"
    And the question has since closed
    When the user answers attaching "error.png"
    Then the command fails with "This question is no longer pending."

  @mc @priority-high
  Scenario: Answers given by message reach the agent as one message of questions and answers
    Given the provider asked "Which database?" and "Which port?" without waiting on them
    When the user answers "Postgres" and "5432"
    Then "t1" receives one user message pairing each question with its answer, in the order asked
    And the questions are closed as answered

  @mc @priority-high
  Scenario: Files attached to an answer given by message go with the message
    Given the provider asked "Which database?" and "Which port?" without waiting on them
    When the user answers "Postgres" and "5432", attaching "ports.png" to the second
    Then the message answering "t1" carries "ports.png", which the thread keeps
    And the questions are closed as answered

  @mc
  Scenario: A file alone answers a question answered by message
    Given the provider asked a question the user can answer with a message
    When the user answers it with "error.png" and no text
    Then the message answering "t1" carries "error.png", which the thread keeps

  @mc @priority-high
  Scenario: An answer given by message with a file that cannot be sent leaves the question open
    Given the provider asked a question the user can answer with a message
    When the user answers it attaching "error.png", whose upload expired
    Then the command fails with "Attachment 'error.png' was not uploaded."
    And nothing is sent to the thread

  @mc @priority-high
  Scenario Outline: An answer given by message is delivered the way the provider can take it
    Given the running turn of "t1" is on a provider that <steering>
    And the provider asked a question it does not wait on and its turn is still running
    When the user answers
    Then the answer <delivery>

    Examples:
      | steering                       | delivery                                   |
      | can take messages mid-turn     | joins the running turn                     |
      | cannot take messages mid-turn  | waits in the queue behind the running turn |

  @mc
  Scenario: Optional questions answered by message may be left blank
    Given the provider asked a required question and an optional one without waiting on them
    When the user answers only the required question
    Then the answer is sent with the required question alone

  @mc
  Scenario: Leaving every optional question blank sends nothing
    Given the provider asked only optional questions without waiting on them
    When the user sends without answering any
    Then the command fails with "Enter an answer before sending."
    And nothing is sent to the thread

  @mc @priority-high
  Scenario: A request that can no longer be answered refuses the answer with its reason
    Given a request of "t1" is still pending but marked as one that cannot be resumed, with a reason
    When the user responds to it
    Then the command fails with the reason recorded on the request
    And nothing is sent to the provider

  # Both servers mark a request left pending at startup expired, not cancelled.
  @mc
  Scenario: Pending requests expire when the MC restarts
    Given the provider asked for approval of a command
    When the MC restarts
    Then the request expires

  @mc
  Scenario: A pending request that cannot be answered after a restart is marked not resumable
    Given the provider asked for approval of a command
    When the MC restarts
    Then the request is marked not resumable rather than cancelled
    And the thread explains the request can no longer be answered

  @mc
  Scenario: Requests pending at a clean shutdown are cancelled rather than expired
    Given the provider asked for approval of a command
    When the MC shuts down cleanly
    Then the request is cancelled and marked not resumable
    And it says the server shut down before the request was resolved

  @mc @priority-high
  Scenario: A question that can be answered by message survives a restart
    Given the provider asked a question the user can answer with a message
    When the MC restarts
    Then the question is still pending
    And the user can still answer it

  # The agent reads the message, so it is the answer; the question closes as dismissed
  # rather than as answered, as nobody gave its answers.
  @mc @priority-high
  Scenario: A question asked in the background closes when the user writes to the thread
    Given the provider asked a question the user can answer with a message
    When the user sends "Use Postgres" to "t1"
    Then the question is closed by the message rather than answered

  @mc
  Scenario: A message another thread's agent sends leaves the question open
    Given the provider asked a question the user can answer with a message
    When another thread's agent sends a message to "t1"
    Then the question is still pending

  # The agent has not read a queued message yet, and the user can still take it back.
  @mc @priority-high
  Scenario: A message queued behind the running turn closes the question once it starts
    Given the provider asked a question the user can answer with a message
    When the user queues "Use Postgres" behind the running turn of "t1"
    Then the question is still pending
    When the running turn of "t1" completes
    Then the question is closed by the message rather than answered

  # The user did not see a question asked after they wrote.
  @mc
  Scenario: A question asked after the user queued a message stays open when it starts
    Given the user queued "Use Postgres" behind the running turn of "t1"
    And the provider asked a question the user can answer with a message
    When the running turn of "t1" completes
    Then the question is still pending

  # Codex answering `turn/start` with an error: the agent never got the message.
  @mc
  Scenario: A queued message Codex refuses to start leaves the question open
    Given the provider asked a question the user can answer with a message
    And the user queued "refuse to start" behind the running turn of "t1"
    When the running turn of "t1" completes and Codex refuses to start the next
    Then the question is still pending

  # A locked store fails every try of the turn start: the agent never got the message.
  @mc
  Scenario: A queued message whose turn cannot read the thread leaves the question open
    Given the provider asked a question the user can answer with a message
    And the user queued "Use Postgres" behind the running turn of "t1"
    When the running turn of "t1" completes and the next turn cannot read the thread's state
    Then the question is still pending

  @mc @priority-high
  Scenario: Cancelling a queued message leaves the question open
    Given the provider asked a question the user can answer with a message
    And the user queued "Use Postgres" behind the running turn of "t1"
    When the user cancels the queued message
    Then the question is still pending

  @mc @priority-high
  Scenario Outline: A steer closes the question only when the provider takes it
    Given the provider asked a question the user can answer with a message
    And Codex <takes> messages into the running turn of "t1"
    When the user steers the running turn of "t1" with "Use Postgres"
    Then the question <ends>

    Examples:
      | takes   | ends                                         |
      | takes   | is closed by the message rather than answered |
      | refuses | is still pending                             |

  @mc @priority-high
  Scenario: Answering a question closes the older ones the thread still has open
    Given the provider asked a question the user can answer with a message
    And the provider then asked "Which port?" without waiting on it
    When the user answers the newer question with "5432"
    Then the newer question is closed as answered
    And the older question is closed by the message rather than answered

  @mc @priority-high
  Scenario: A question left open from before closes at start
    Given the provider asked a question the user can answer with a message
    And the user wrote to "t1" after it, before a message closed such questions
    When the MC restarts
    Then the question is closed by the message rather than answered

  @mc
  Scenario Outline: A request left pending when its provider session closes says why
    Given the provider asked for approval of a command
    When the provider session of "t1" <ends>
    Then the request is <status> and marked not resumable
    And it says "<reason>"

    Examples:
      | ends                   | status    | reason                                                                |
      | fails                  | expired   | Provider session failed before this runtime request was resolved.     |
      | is stopped by the user | cancelled | Provider session was closed before this runtime request was resolved. |

  @mc
  Scenario Outline: A question only its running turn could take is closed when the turn ends
    Given the provider asked the user a question that only the running turn can receive the answer to
    When the provider's turn <ends> before the user answers
    Then the question is cancelled and no longer pending

    Examples:
      | ends           |
      | completes      |
      | fails          |
      | is interrupted |

  @mc @priority-high
  Scenario: An answer given just as the turn ends is not erased
    Given the provider asked the user a question
    And the provider's turn ends at the same moment the user answers
    When the user's answer is recorded first
    Then the question stays answered with what the user chose
    And the turn's end does not mark it cancelled

  @backlog @mc
  Scenario: A provider that asks before any turn has started can be answered
    Given thread "t2" exists in "demo" and has not run a turn
    When the provider of "t2" asks the user to trust the project folder while its session starts
    Then "t2" has a pending request the user can answer
    And the answer reaches the provider

  # The run itself stays running: an MC run is "waiting" once its provider finished and
  # its checkpoint has not settled. The thread's row names the request it waits on.
  @mc @priority-high
  Scenario: A run waiting on a request shows as waiting
    When the provider asks for approval of a command
    Then the run of "t1" is waiting
    And it returns to running when the request is resolved

  @mc
  Scenario: A proposed plan is a draft until the provider finishes it
    When the provider streams a proposed plan
    Then "t1" has a draft plan that grows as it streams
    And the plan becomes active when the provider finishes it

  @mc
  Scenario: A to-do list is tracked as a plan that completes with its steps
    When the provider reports a to-do list with two steps, one done
    Then "t1" has an active to-do plan
    And the plan completes when every step is done

  @mc @priority-low
  Scenario: A to-do step records how long it took
    Given the provider reported a to-do list whose first step is in progress
    When the provider reports that step done
    Then the step records the time from when it started until it was done
    And a step whose wording changed since does not take over that time

  @mc
  Scenario: Implementing a proposed plan completes it
    Given "t1" has an active proposed plan "p1"
    When the user sends "Implement it" to "t1" referring to plan "p1"
    Then plan "p1" is completed

  # The Node server completes a plan implemented from another thread of its project
  # (the composer's "Implement in a new thread").
  @mc
  Scenario: A plan implemented from another thread is completed
    Given thread "t2" has an active proposed plan "p2"
    When the user sends a message to "t1" referring to plan "p2" of "t2"
    Then plan "p2" is completed

  @mc
  Scenario: A plan from a thread of another project cannot be implemented
    Given thread "t2" of project "other" has an active proposed plan "p2"
    When the user sends a message to "t1" referring to plan "p2" of "t2"
    Then the command fails with "Proposed plan 'p2' belongs to thread 't2' in a different project."
    And plan "p2" is still active

  @mc
  Scenario: A plan that does not exist cannot be implemented
    When the user sends a message to "t1" referring to plan "gone" of "t1"
    Then the command fails with "Proposed plan 'gone' does not exist on thread 't1'."

  # Two devices, or a second press, can both ask to implement the same plan.
  @mc
  Scenario: A plan that was already implemented cannot be implemented again
    Given plan "p1" of "t1" was implemented and is completed
    When the user sends another message to "t1" referring to plan "p1"
    Then the command fails with "Proposed plan p1 is not active."
    And no second run starts for the plan

  # A client that reconnects resends what it may not have delivered, with the same
  # message id and a new command id.
  @mc
  Scenario: Resending a message that implemented a plan is not refused
    Given plan "p1" of "t1" was implemented and is completed
    When the client resends that message under a new command id
    Then the resend is accepted
    And no second run starts for the plan

  # The MC can stop between claiming the plan and sending the message, by a crash or
  # a restart; the client resends the message once it reconnects.
  @mc
  Scenario: A message lost after claiming its plan is sent when it is resent
    Given thread "t2" has an active proposed plan "p2"
    And the MC stopped sending a message to "t1" referring to plan "p2" of "t2" once it claimed the plan
    Then plan "p2" is completed
    And "t1" does not have the message
    When the client resends that message under a new command id
    Then the resend is accepted
    And "t1" has the message
    And plan "p2" records that message as the one that implemented it

  @mc
  Scenario: Two messages implementing the same plan at once implement it once
    Given thread "t2" has an active proposed plan "p2"
    When two devices send a message to "t1" referring to plan "p2" of "t2" at once
    Then one message is sent and the other fails with "Proposed plan p2 is not active."
    And plan "p2" is completed

  # Upstream #33535: detaching a thread's session left its approval request pending, so a later
  # answer went to a session that no longer existed.
  @mc @priority-high
  Scenario: Detaching a session cancels its pending approval
    Given the agent is waiting for the user to approve a command
    When the thread's provider session is detached
    Then the approval request is cancelled
    And no client still offers to answer it
