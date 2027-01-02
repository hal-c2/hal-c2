# Sources:
#   https://github.com/pingdotgg/t3code/pull/37457
#   https://github.com/pingdotgg/t3code/pull/29861
#   https://github.com/pingdotgg/t3code/pull/28454
#   https://github.com/pingdotgg/t3code/pull/33151
#   https://github.com/pingdotgg/t3code/pull/23856
#   https://github.com/pingdotgg/t3code/pull/19306
#   https://github.com/pingdotgg/t3code/pull/19195
#   https://github.com/pingdotgg/t3code/pull/19100
#   https://github.com/pingdotgg/t3code/pull/18266
#   https://github.com/pingdotgg/t3code/pull/19558
#   https://github.com/pingdotgg/t3code/pull/17082
#   https://github.com/pingdotgg/t3code/pull/17163
#   https://github.com/pingdotgg/t3code/pull/17329
#   https://github.com/pingdotgg/t3code/pull/18353
#   https://github.com/pingdotgg/t3code/pull/18409
#   docs/user/muse.md
#   apps/server-ex/lib/hal_c2/muse.ex, apps/server-ex/lib/hal_c2/muse/thread_runtime.ex
#   packages/contracts/src/settings.ts (MuseSettings)
#   upstream pingdotgg/t3code packages/provider-muse/src/settings.ts, packages/provider-muse/src/client.ts
#   upstream pingdotgg/t3code packages/provider-muse/src/server/status.ts (runtime modes, /compact, health messages)
#   upstream pingdotgg/t3code packages/provider-muse/src/server/adapter.ts (capabilities, approvals, questions, steering, MCP tools)
#   upstream pingdotgg/t3code packages/provider-muse/src/server/modelCatalog.ts (reasoning effort tiers)
#   upstream pingdotgg/t3code packages/provider-muse/src/server/protocol.ts (approval choices)
#   https://github.com/pingdotgg/t3code/pull/22346
#   https://github.com/pingdotgg/t3code/pull/29910
#   https://github.com/pingdotgg/t3code/pull/32154
#   https://github.com/hal-c2/hal-c2/issues/3469 (a failed turn dropped the steers Muse Code never read)
#   https://github.com/hal-c2/hal-c2/issues/3706 (a process that died mid-turn lost its exit code, signal and last words)
#   https://github.com/hal-c2/hal-c2/issues/1684 (work Muse Code started by itself had no run and could not be stopped)
#   https://github.com/hal-c2/hal-c2/issues/1413 (a delegated subagent's answer in a turn of its own never reached the caller)
#
# Steering, the hidden plan/build toggle and the missing rewind are in capabilities.feature.
#   https://github.com/pingdotgg/t3code/pull/34927

@plugin-muse @mc @priority-low
Feature: Muse Code
  Muse Code uses the user's own Muse installation and login on the environment. Muse Code is in
  beta: it stays off until the user enables it.

  Background:
    Given a connected environment with the project "shop"

  Scenario: Muse Code does nothing until the user enables it
    Given Muse Code is installed but not enabled
    When the MC starts
    Then no Muse Code process is started

  Scenario: Muse Code is only offered when the muse command is installed
    Given the muse command is not installed on the MC
    When the user opens the list of agents to enable
    Then Muse Code is not offered

  Scenario: An enabled Muse Code that cannot be found says so
    Given the muse command is not installed on the MC
    When the user enables Muse Code
    Then Muse Code is listed as not installed, saying it was not found

  Scenario: A Muse Code whose version check fails says it could not be run
    Given Muse Code is installed but its version check fails
    When the user enables Muse Code
    Then Muse Code is listed as unavailable, saying it could not be run

  Scenario: A Muse Code that exits while listing its models says so
    Given Muse Code is installed but exits while listing its models
    When the user enables Muse Code
    Then Muse Code is listed as unavailable, saying it could not list its models

  Scenario: Enabling Muse Code lists it with its models
    Given Muse Code is installed but not enabled
    When the user enables Muse Code
    Then Muse Code is listed with the models from Muse's catalog

  # Upstream #19100: Muse model ids show as readable names
  Scenario: Muse Code models are listed by readable names
    Given Muse Code offers the model "muse-wonder-full-1.0"
    When the user opens the model picker
    Then the model is listed as "Muse Wonder Full 1.0"

  # Upstream #37457: models a provider stopped listing stayed in the picker for good.
  @backlog
  Scenario: A Muse Code refresh drops models Muse no longer lists
    Given Muse Code listed "muse-old" earlier
    When the MC reads Muse Code's models again and "muse-old" is not among them
    Then "muse-old" is no longer offered
    But a refresh that fails or finds Muse Code signed out leaves the models as they were

  Scenario: A Muse Code turn runs on the user's own installation
    Given Muse Code is installed and enabled
    When the user sends a message to Muse Code
    Then the turn runs on the user's own Muse Code installation

  # Upstream #22346: on a case-insensitive disk, a project path in another case failed every turn.
  Scenario: A Muse Code turn runs when the project path's case differs from the disk
    Given the MC runs on macOS
    And the project was added as "~/code/EEVEE" while the folder on disk is "~/code/eevee"
    When the user sends a message to Muse Code in that project
    Then the turn runs in "~/code/eevee"

  Scenario: A Muse Code instance the user added is read again after its binary changes
    Given a Muse Code instance the user added runs a muse whose version check fails
    When the user points that instance at a working muse
    Then that instance is listed with the models from Muse's catalog

  Scenario: A custom Muse Code binary path is used
    Given Muse Code's binary path is set to "/opt/muse/bin/muse"
    When the user sends a message to Muse Code
    Then that Muse Code binary runs the turn

  Scenario: A Muse Code thread keeps its conversation across turns
    Given a Muse Code thread with history
    When the MC restarts and the user sends another message
    Then Muse Code continues the same session

  # hal-c2#3706: every such turn said only that Muse Code exited unexpectedly.
  Scenario Outline: A Muse Code process that dies mid-turn says how it ended
    Given Muse Code is in the middle of a turn
    When the Muse Code process <ends>
    Then the turn's failure is "Muse Code <says>"
    And the MC's log gives the same reason on one line

    Examples:
      | ends                                                    | says                                   |
      | is killed with SIGABRT                                  | was terminated by SIGABRT              |
      | exits with code 3                                       | exited with code 3                     |
      | prints "bad key sk-test-12345678" and exits with code 1 | exited with code 1: bad key [redacted] |

  Scenario: A Muse Code thread keeps its conversation when Muse Code exits between turns
    Given a Muse Code thread with history
    When Muse Code exits and the user sends another message
    Then Muse Code continues the same session

  # Upstream #32154: Muse resumed a session whose history view was unavailable and still took the
  # turn, whose events never arrived, so the thread ran forever.
  Scenario: A resumed Muse Code session whose history is unavailable is replaced by a fresh one
    Given a Muse Code thread with history
    And Muse Code resumes its session reporting that the session's history is unavailable
    When the user sends another message
    Then the turn runs in a fresh Muse Code session that is handed the conversation so far
    And the thread does not stay running

  Scenario Outline: A Muse Code host that answers <command> for another id is replaced
    Given a Muse Code thread whose host answers <command> for another id
    When the user sends a message that Muse Code takes under that other id
    Then the turn fails and that Muse Code host is stopped
    And the next message runs on a new Muse Code host

    Examples:
      | command        |
      | session/start  |
      | session/resume |
      | turn/start     |

  Scenario: Muse Code with no models tells the user to sign in
    Given Muse Code reports no models
    When the user refreshes provider status
    Then Muse Code is shown with a warning to run "muse login" on the environment

  Scenario: Muse Code's sign-in state is not guessed
    Given Muse Code is installed and enabled
    When the user refreshes provider status
    Then Muse Code is shown as ready without claiming the user is signed in or out

  Scenario: Muse Code reasoning levels follow the model
    Given the Muse Code model reports the reasoning levels low, medium, high and max with high as its default
    When the user opens the options for the Muse Code model
    Then low, medium, high and max are offered under "Reasoning"
    And high is marked as the default

  Scenario: A Muse Code model that reports no reasoning levels gets the usual ones
    Given the Muse Code model does not report its reasoning levels
    When the user opens the options for the Muse Code model
    Then low, medium, high, extra high and max are offered under "Reasoning"
    And high is marked as the default

  Scenario: A custom Muse Code model gets the usual reasoning levels
    Given the Muse Code model reports the reasoning levels low, medium, high and max with high as its default
    And the user adds the custom Muse Code model "fake/custom"
    When the user opens the options for the custom Muse Code model
    Then low, medium, high, extra high and max are offered under "Reasoning"
    And high is marked as the default

  Scenario: The chosen reasoning level reaches Muse Code
    Given a Muse Code thread with reasoning set to max
    When the user sends a message to Muse Code
    Then Muse Code runs the turn at max reasoning

  Scenario: A reasoning level the Muse Code model does not offer is left to Muse
    Given a Muse Code thread with reasoning set to max on a model that offers low, medium and high
    When the user sends a message to Muse Code
    Then Muse Code runs the turn at the model's own default reasoning

  Scenario: Context usage Muse Code reports after a turn reaches the context meter
    Given Muse Code is installed and enabled
    When Muse Code reports its context usage after the turn has ended
    Then the turn's context usage is shown

  Scenario: Context usage Muse Code reports as the next turn starts stays with its turn
    Given Muse Code is installed and enabled
    When Muse Code reports a turn's context usage as the next turn starts
    Then the usage stays with the turn it followed

  Scenario: Steps Muse Code cancelled are left out of its plan
    Given Muse Code shares a plan with a step it cancelled
    Then the plan leaves the cancelled step out

  Scenario: A Muse Code subagent is shown as a subagent with its progress and answer
    Given Muse Code delegates a review to a subagent that reports progress and answers
    Then the subagent is shown as a child of the turn with its progress and its answer
    And the user can open the subagent's own thread with its task and its answer

  Scenario: A Muse Code subagent that fails shows why
    Given Muse Code delegates a review to a subagent that fails
    Then the subagent is shown as failed with Muse's reason

  Scenario: Muse Code subagents running at once each show their own progress and answer
    Given Muse Code delegates two reviews to subagents that run at once
    Then each subagent is shown with its own progress and its own answer

  Scenario: A Muse Code subagent first reported as done shows what it did
    Given Muse Code delegates a review to a subagent it first reports as done
    Then the subagent is shown with what it did and its answer

  Scenario: Muse Code subagents in different turns are different subagents
    Given Muse Code delegates a review to a subagent in each of two turns
    Then each turn's subagent is its own, with its own thread

  Scenario: A Muse Code subagent that answers only with a summary shows the summary
    Given Muse Code delegates a review to a subagent that answers only with a summary
    Then the subagent's answer is its summary

  Scenario: A Muse Code subagent that Muse cancels shows as cancelled
    Given Muse Code delegates a review to a subagent it cancels
    Then the subagent is shown as cancelled, without an answer

  Scenario: A Muse Code subagent that fails without a reason shows what it answered
    Given Muse Code delegates a review to a subagent that fails without a reason after answering in part
    Then the subagent is shown as failed with what it answered

  Scenario: A Muse Code subagent that fails with a reason after answering in part shows both
    Given Muse Code delegates a review to a subagent that fails with a reason after answering in part
    Then the subagent is shown as failed with Muse's reason and what it answered

  Scenario: A Muse Code subagent Muse ends in the other spelling of cancelled shows as cancelled
    Given Muse Code delegates a review to a subagent it cancels in the other spelling after answering in part
    Then the subagent is shown as cancelled with what it answered

  # Muse may name states of its own; only one it ends a subagent with ends it.
  Scenario: A Muse Code subagent in a state Muse has not named before is still running
    Given Muse Code delegates a review to a subagent it reports in a state of its own before it answers
    Then the subagent is shown running, then with its answer

  Scenario: A Muse Code subagent ended in a status HAL-C2 has not seen keeps its answer
    Given Muse Code delegates a review to a subagent it ends with a status HAL-C2 has not seen
    Then the subagent is shown as stopped with the turn, with the answer it had already sent

  # As upstream's Muse adapter does: a subagent that outlives a completed turn stays the
  # thread's background work until it answers; a turn that fails or is stopped ends it.
  Scenario: A Muse Code subagent still running when its turn completes answers afterwards
    Given Muse Code delegates a review to a subagent and the turn completes first
    When the subagent answers after the turn has ended
    Then the subagent is shown with its answer in its own thread

  # Upstream #23856: Muse lists a running child as background work under one id while its turn
  # item uses another that changes as the child runs, so the same child could show twice.
  Scenario: A running Muse Code subagent is listed once as background work
    Given Muse Code delegates a review to a subagent that is still running
    When Muse Code names the subagent's own session while it runs
    Then the thread lists the subagent once as background work
    And recovering after a restart does not stop it a second time

  # Upstream #18353. Muse child threads have no session of their own to answer through.
  Scenario: A Muse Code subagent's approval is asked on the parent thread
    Given the thread is supervised
    And Muse Code delegates a review to a subagent that asks to run a command
    Then the approval is asked on the parent thread
    And approving it lets the subagent go on

  Scenario Outline: A Muse Code turn that is <ended> ends its subagents and workflows
    Given Muse Code delegates a review to a subagent and starts a workflow
    When the turn is <ended> while both are running
    Then neither is shown as background work of the thread any longer

    Examples:
      | ended   |
      | stopped |
      | failed  |

  Scenario: A Muse Code subagent keeps its title across updates
    Given Muse Code delegates a review titled "Review cart" to a subagent
    When Muse Code updates the subagent without its title
    Then the subagent and its thread are still titled "Review cart"

  # Upstream #18409 (Muse Code 1.4.6).
  Scenario: A Muse Code web search shows each hit as a link
    When Muse Code searches the web and finds three pages
    Then the search shows three results, each with its title, link and snippet

  Scenario: A Muse Code page fetch links the page it fetched
    When Muse Code fetches "https://example.com/docs"
    Then the fetch shows one result linking "https://example.com/docs"

  Scenario: A finished Muse Code workflow shows its result
    Given Muse Code runs a workflow that ends with a summary
    Then the workflow shows that summary rather than its generated label

  Scenario: A Muse Code workflow agent reported completed with a failure shows as failed
    Given a Muse Code workflow agent ends as completed with a failure kind and no reason
    Then the agent is shown as failed with the failure kind as its result

  Scenario: Muse Code offers only supervised and full access
    When the user opens the permission mode choices in a Muse Code thread
    Then supervised and full access are offered
    And auto-accept edits and auto are not offered

  Scenario Outline: Muse Code asks first only in supervised
    Given the thread runs Muse Code in <mode>
    When Muse Code wants to run a command
    Then the command is <outcome>

    Examples:
      | mode        | outcome                |
      | supervised  | asked for approval     |
      | full access | allowed without asking |

  # Signed in, Muse's own default lets an AI reviewer decide approvals, so the
  # mode names Muse's profile on every start and resume.
  Scenario Outline: A signed-in Muse Code leaves supervised approvals to the user
    Given the user is signed in to Muse Code
    And a Muse Code thread in supervised <how>
    When Muse Code wants to run a command
    Then the user is asked for approval, not Muse's reviewer

    Examples:
      | how                                                  |
      | starts                                               |
      | resumes after it ran with Muse's reviewer deciding   |
      | resumes after the user switched it from full access  |

  Scenario: Switching a running Muse Code turn to full access stops it asking
    Given Muse Code asked to run the first of two commands
    When the user switches the Muse Code thread to full access
    Then the waiting command is approved without the user
    And Muse Code runs the second command without asking

  Scenario: A Muse Code workflow's request with a second requirement is approved for it too
    Given the thread runs Muse Code in full access
    When a Muse Code workflow asks twice to run a command it can be approved for
    Then both approvals are given without asking the user

  Scenario: A Muse Code workflow's request that cannot be approved for it asks the user
    Given the thread runs Muse Code in full access
    When a Muse Code workflow asks to run a command it offers no way to approve
    Then the request is shown to the user

  Scenario: A workflow subagent's request after its parent turn ended is still answered
    Given the thread runs Muse Code in supervised
    And a Muse Code workflow's subagent is still running after the parent turn ended
    When the subagent asks to run a command
    Then the request is shown to the user and stays open until answered or Muse Code stops
    And answering it lets the subagent continue

  Scenario: A workflow subagent's request is approved for the user in full access
    Given the thread runs Muse Code in full access
    And a Muse Code workflow's subagent is still running after the parent turn ended
    When the subagent asks to run a command
    Then the request is approved without asking the user
    And if Muse Code refuses that answer, the request is shown to the user

  Scenario: Approving a Muse Code request lets the turn continue
    Given Muse Code asked to edit a file
    When the user approves the Muse Code request
    Then Muse Code edits the file and the turn continues

  Scenario: A Muse Code request that needs a second approval asks again
    Given Muse Code asked to run a command that needs two approvals
    When the user approves the Muse Code command
    Then the request still waits for the user
    When the user approves the Muse Code command
    Then Muse Code runs the command and the turn continues

  Scenario: Declining a Muse Code request is reported back to Muse
    Given Muse Code asked to run a command
    When the user declines the Muse Code request
    Then Muse Code is told the command was declined and the turn continues without it

  Scenario: Muse Code questions are answered from the composer
    When Muse Code asks the user a question with choices
    Then the choices appear in the composer and the answer goes back to Muse Code

  Scenario: A dismissed Muse Code question is closed and the turn goes on
    When Muse Code asks the user a question with choices
    And the user dismisses the Muse Code question
    Then Muse Code is told and the turn goes on

  Scenario: An overloaded Muse Code is asked again
    Given Muse Code is busy with a long task and overloaded the first two times it is steered
    When the user steers the Muse Code turn
    Then Muse Code is asked again until the steer lands

  Scenario: Stopping a Muse Code turn interrupts it
    Given a Muse Code turn is running
    When the user stops the turn
    Then Muse Code stops working and the turn is shown as interrupted

  # hal-c2#1684: a workflow or a command Muse left running ends after its turn did, and Muse
  # goes on by itself. That work was not shown and nothing could stop it.
  Scenario: Work Muse Code starts by itself is shown in its thread
    Given a Muse Code thread whose turn ended with a command still running
    When the command ends and Muse Code goes on by itself
    Then the thread is working again and shows what Muse Code says
    And the thread is done with all of it shown once Muse Code ends that turn

  Scenario: Stopping work Muse Code started by itself
    Given Muse Code went on by itself after its turn ended
    When the user stops the turn
    Then Muse Code stops that work and it is shown as interrupted

  # hal-c2#1413: the caller only ever heard that the subagent was waiting.
  Scenario: What a Muse Code subagent finds in work it started by itself reaches its caller
    Given a delegated Muse Code task whose subagent answered that it waits for a command it left running
    When the command ends and the subagent's Muse Code goes on by itself to its answer
    Then the caller receives that answer as the subagent's result, once

  # hal-c2#3340: Muse queues a steer until its turn takes it in, and drops it if the turn
  # is stopped first, so the user never learned it was lost.
  Scenario: Stopping Muse Code says which steers it never read
    Given a Muse Code turn is running that has not taken in its steers
    And the user steers the Muse Code turn with "use the staging database"
    When the user stops the turn
    Then the Muse Code thread shows a notice quoting "use the staging database"
    And the notice asks the user to send it again if it is needed

  # hal-c2#3469: a turn that fails drops the steers Muse queued as a stopped one does,
  # and the user's text was lost without a word.
  Scenario: A Muse Code turn that fails says which steers it never read
    Given a Muse Code turn is running that has not taken in its steers
    And the user steers the Muse Code turn with "use the staging database"
    When Muse Code ends the turn with an error
    Then the Muse Code thread shows a notice quoting "use the staging database"
    And the notice asks the user to send it again if it is needed

  Scenario Outline: Stopping a Muse Code turn that will not stop closes its host
    Given a Muse Code turn is running on a Muse that <answers> its interrupt
    When the user stops the turn
    Then the turn is shown as interrupted and its Muse host is closed

    Examples:
      | answers       |
      | refuses       |
      | never answers |

  Scenario: /compact compacts the Muse Code conversation
    Given a Muse Code thread with history
    When the user sends "/compact" to Muse Code
    Then Muse Code compacts its conversation
    And the compaction is shown in the thread

  Scenario: Forking a Muse Code thread hands the conversation over as context
    Given a Muse Code thread with three turns
    When the user forks the Muse Code thread after the second turn
    Then the fork's first Muse Code turn starts from a summary of the first two turns

  Scenario: HAL-C2's tools are offered to Muse Code without blocking it
    Given Muse Code is installed and enabled
    When the user sends a message to Muse Code
    Then HAL-C2's orchestration tools are attached as an optional MCP server

  Scenario: Muse Code does not write titles, commit messages or pull requests
    Given Muse Code is installed and enabled
    When the user opens the model choices for generated text
    Then no Muse Code model is offered

  # Upstream #29861: a failed Muse title or commit message says whether quota, sign-in or the request was the cause.
  # Dropped: HAL-C2 never asks Muse Code to write text (the scenario above), so there is no failure to explain.
  @dropped
  Scenario: A title Muse Code could not write says why
    Given Muse Code is chosen to write titles and its quota is used up
    When a title is generated
    Then the failure says the usage limit was reached, not that the user should sign in

  # features/settings/subagents.feature: the setting is not wired for Muse yet.
  @backlog @mc
  Scenario: Muse Code's own subagents are turned off when agents use HAL-C2 workers
    Given the subagents setting is HAL-C2 workers
    When a Muse Code session is started
    Then it has no built-in subagent tool, if Muse Code can turn it off

  # HalC2.Plugins.Kinds: another instance runs with its own settings, home and account,
  # so its turn needs its own host rather than the first instance's.
  Scenario: A turn on another instance of Muse Code starts its own host
    Given Muse Code is installed and enabled
    And the user sends a message to Muse Code
    And a second instance "muse-work" of it with a binary of its own
    When the next message goes to "muse-work"
    Then a process of "muse-work" runs that turn in place of the first instance's
    And another message to "muse-work" stays in that process

  @backlog @mc @plugin-muse
  Scenario: Muse Code runs turns on Windows
    Given the MC runs on Windows with Muse Code installed by its installer
    When the user sends a message to Muse Code in a project on "C:\work\shop"
    Then Muse Code is found and started
    And it accepts the project folder and runs the turn

  # Upstream #17082 ran Muse against live sessions; these are what the recordings found.
  Scenario: A Muse Code turn runs in a project reached through a symbolic link
    Given the project "shop" is opened through a symbolic link to its folder
    When the user sends a message to Muse Code
    Then Muse Code runs the turn in the folder the link points to

  Scenario: Muse Code's internal reminders are not shown as steps
    When Muse Code runs a turn that reminds itself of its skills
    Then the timeline shows no row for that reminder

  Scenario: A Muse Code workflow's report arrives in the thread after its turn ended
    Given Muse Code launched a workflow of two agents and ended its turn
    Then the workflow stays live and is listed as the thread's background work
    And its agents show as "Agent 1" and "Agent 2" with their status under it
    When Muse Code starts a turn on its own to report the workflow's result
    Then the report runs in the thread as a continuation and is not interrupted

  Scenario: A Muse Code thread saved with a permission mode Muse lacks runs supervised
    Given a Muse Code thread saved with auto-accept edits
    When the user sends a message to it
    Then Muse Code asks first, as in supervised

  # Upstream #18266: Muse turns stopped by the subscription quota are Limited with their reset time.
  Scenario: A Muse Code turn stopped by its subscription quota is Limited
    Given Muse Code reported a usage window that resets at 10:45
    When a turn is refused because the subscription quota is used up
    Then the thread is Limited until 10:45, not failed
    And a plain rate limit still fails the turn

  # Upstream #19195: a Muse host that died between turns stranded the thread.
  Scenario: A Muse Code host that died between turns is started again
    Given a Muse Code thread finished a turn
    And its Muse Code host has since exited
    When the user sends the next message
    Then a new Muse Code host starts and resumes the saved conversation
    And nothing the old host left behind shows in the thread

  # Upstream #19306: approvals HAL-C2 answers for a workflow's agents in full access flashed up.
  Scenario: A Muse Code workflow's approvals in full access are not shown
    Given a Muse Code thread in full access runs a workflow of two agents
    When a workflow agent asks for approval
    Then the approval is given without showing it to the user
    And the thread does not wait on it after a reconnect
    But if giving it fails while the agent is still running, the user is asked

  # Upstream #29910: the thread's error banner showed the failure unredacted and uncut, while the
  # timeline redacted it.
  Scenario: A failed Muse Code turn shows the same redacted error in the banner as in the timeline
    Given a Muse Code turn fails with "Provider rejected this turn: api_key=abc123"
    Then the timeline and the thread's error banner both show "api_key=[REDACTED]"
    And a failure longer than 4,096 characters is cut the same way in both

  # Upstream #28454: a /compact Muse declined showed "Provider turn failed." and the next message failed too.
  Scenario: A /compact Muse Code declines says why and leaves the thread usable
    Given Muse Code is running background work for the thread
    When the user sends "/compact" and Muse Code declines it as busy
    Then the thread shows Muse Code's reason for declining
    And the background work keeps its output
    And the user's next message starts a turn

  # Upstream #33151: Muse's model retries showed nothing, then stayed pinned as warnings after it recovered.
  Scenario Outline: A Muse Code model retry is shown like other providers' retries
    Given a Muse Code model request failed with HTTP 429 and Muse Code retries it
    When <ending>
    Then the turn's work log has one retry entry reading "<title>"

    Examples:
      | ending                           | title                       |
      | Muse Code is waiting to retry    | Provider retry (2/9)        |
      | the model answers                | Provider recovered          |
      | the user stops the turn          | Provider retry stopped      |
  # Upstream #34927: when Muse's launcher exits nonzero with "installed binary is missing", the
  # generic failure message gave no next step.
  Scenario: An unfinished Muse install tells the user how to finish setup
    Given the Muse launcher exits nonzero reporting that its installed binary is missing
    When the MC checks Muse's status
    Then the status says Muse Code has not finished installing and tells the user to run "muse --version" on the host and refresh
