# Sources:
#   https://github.com/pingdotgg/t3code/pull/39422
#   https://github.com/pingdotgg/t3code/pull/39817
#   https://github.com/pingdotgg/t3code/pull/39772
#   https://github.com/pingdotgg/t3code/pull/39676
#   https://github.com/pingdotgg/t3code/pull/30471
#   https://github.com/pingdotgg/t3code/pull/38636
#   https://github.com/pingdotgg/t3code/pull/38973
#   https://github.com/pingdotgg/t3code/pull/26752
#   https://github.com/pingdotgg/t3code/pull/26751
#   https://github.com/pingdotgg/t3code/pull/33773
#   https://github.com/pingdotgg/t3code/pull/29149
#   https://github.com/pingdotgg/t3code/pull/36360
#   https://github.com/pingdotgg/t3code/pull/35913
#   https://github.com/pingdotgg/t3code/pull/30976
#   https://github.com/pingdotgg/t3code/pull/27588
#   https://github.com/pingdotgg/t3code/pull/18143
#   https://github.com/pingdotgg/t3code/pull/2829
#   https://github.com/pingdotgg/t3code/pull/23899
#   https://github.com/pingdotgg/t3code/pull/22850
#   https://github.com/pingdotgg/t3code/pull/27994
#   https://github.com/pingdotgg/t3code/pull/27925
#   apps/server-ex/lib/hal_c2/mcp/tools/queue.ex (hal_c2_queue_list, hal_c2_queue_read, hal_c2_queue_edit,
#     hal_c2_queue_cancel, hal_c2_queue_reorder, hal_c2_queue_promote_to_steer, hal_c2_queue_resume,
#     hal_c2_pending_request_list,
#     hal_c2_pending_request_read, hal_c2_pending_request_respond)
#   apps/server-ex/lib/hal_c2/mcp/tools/projects.ex (hal_c2_project_create, hal_c2_project_update,
#     hal_c2_project_delete, hal_c2_project_clone, hal_c2_worktree_list, hal_c2_worktree_status,
#     hal_c2_worktree_handoff)
#   apps/server-ex/lib/hal_c2/mcp/tools.ex (hal_c2_project_list, hal_c2_project_read)
#   apps/server-ex/lib/hal_c2/mcp/tools/pull_requests.ex (link_pull_request,
#     unlink_pull_request, list_thread_pull_requests)
#   V2 commands issued: queued-run.edit, queued-run.cancel, queued-run.reorder,
#     queued-message.promote-to-steer, queue.resume, runtime-request.respond, thread.delete,
#     thread.metadata.update, message.dispatch (queue_after_active),
#     thread.pull-request.link, thread.pull-request.unlink
#   apps/server/src/mcp/toolkits/orchestrator, project, worktree, pullRequests
#   https://github.com/pingdotgg/t3code/pull/25561
#   https://github.com/pingdotgg/t3code/pull/30564
#   https://github.com/pingdotgg/t3code/pull/30375
#   https://github.com/pingdotgg/t3code/pull/29810
#   https://github.com/pingdotgg/t3code/pull/24545
Feature: Agents managing queues, projects, worktrees and pull requests through MCP
  Beyond threads themselves, an agent can manage queued messages, answer
  questions, decide the approvals of the workers it delegated to, register
  projects, move its own thread into a worktree and link pull requests.

  Background:
    Given an MC with a project "demo"
    And thread "caller" in "demo" runs in full-access mode with a turn running on "codex"
    And thread "t2" in "demo" has a turn running and two queued messages

  @mc
  Scenario: Listing a thread's queue in start order
    When the agent of "caller" lists the queue of "t2"
    Then it receives the two queued messages in the order they will start
    And each text is cut to 1,000 characters with a truncated flag

  @mc
  Scenario: Reading one queued message gives up to 16,000 characters
    When the agent of "caller" reads a queued message of "t2"
    Then it receives its text up to 16,000 characters

  @mc
  Scenario Outline: Changing a queued message
    When the agent of "caller" <change> a queued message of "t2"
    Then the queue of "t2" shows the change

    Examples:
      | change                          |
      | edits the text of               |
      | cancels                         |
      | moves before the other          |
      | promotes to a steer of the turn |

  @mc
  Scenario: A message that is no longer queued cannot be changed
    Given the first queued message of "t2" has started
    When the agent of "caller" cancels it
    Then it fails with code "invalid_request" and "The queued message was not found."

  @mc
  Scenario: Listing and reading pending requests
    Given the agent of "t2" asked the user a question and asked for an approval
    When the agent of "caller" lists the pending requests of "t2"
    Then the question and the approval are listed with their kinds
    And reading it returns its questions
    And reading the approval returns what it asks and that "caller" may not decide it

  @mc
  Scenario: Answering another thread's question
    Given the agent of "t2" asked the user a question
    When the agent of "caller" answers it
    Then the turn of "t2" continues with the answer

  # A worker holds no more than its caller's modes, so a caller at full access may
  # already do what its worker asks; anyone else leaves the approval to the user.
  @mc
  Scenario: The full-access agent that delegated a worker decides its approvals
    Given "t2" works on a task "caller" delegated
    And the agent of "t2" asked for approval to run a command
    When the agent of "caller" decides that request with "accept"
    Then the approval of "t2" is answered with "accept"

  @mc
  Scenario Outline: Other agents leave approvals to the user
    Given <relation>
    And the agent of "t2" asked for approval to run a command
    When the agent of "caller" decides that request with "accept"
    Then it fails with code "capability_denied"
    And the approval of "t2" still waits for the user

    Examples:
      | relation                                                        |
      | "t2" is a thread of its own                                     |
      | "t2" works on a task "caller" delegated while "caller" is supervised |

  @mc
  Scenario: A standing rule stays the user's
    Given "t2" works on a task "caller" delegated
    And the agent of "t2" asked for approval to run a command
    When the agent of "caller" decides that request with "acceptAlways"
    Then it fails with code "invalid_request"
    And the approval of "t2" still waits for the user

  @mc
  Scenario: Resuming a held queue
    Given the queue of "t2" is held
    When the agent of "caller" resumes the queue of "t2"
    Then the queue of "t2" is no longer held

  # Upstream #22850: every request no longer pending was reported as not found.
  # A restart keeps questions, asked again from the new run, and expires only
  # approvals, so the expired row asks for one.
  @mc
  Scenario Outline: Answering a request that is no longer pending says why
    Given the agent of "t2" <asked>
    And <state>
    When the agent of "caller" answers it
    Then it fails saying "<message>"

    Examples:
      | asked                               | state                        | message                                                  |
      | asked the user a question           | the user already answered it | The user-input request was already answered.             |
      | asked for approval to run a command | it expired                   | The approval request is no longer pending (expired).     |
      | asked the user a question           | it was cancelled             | The user-input request is no longer pending (cancelled). |

  @mc
  Scenario: Listing and reading projects
    When the agent of "caller" lists the projects
    Then it receives every project of this MC that is not deleted, paged
    And reading project "nowhere" fails with "The project was not found."

  # Upstream #39676: agents were shown the actions stored with the project, not the ones saved in
  # Settings that run.
  @backlog @mc
  Scenario: Reading a project shows the actions HAL-C2 runs for it
    Given project "demo" was created with the action "Lint" and its Settings now hold only "Test"
    When the agent of "caller" lists the projects or reads "demo"
    Then "demo" has the action "Test" and not "Lint"

  # Legacy: apps/server/src/mcp/toolkits/project/tools.ts and handlers.ts (hal_c2_project_list)
  @mc
  Scenario Outline: A page of the project list holds 20 projects unless the agent asks for more
    Given this MC has 120 projects that are not deleted
    When the agent of "caller" lists the projects <asking>
    Then it receives <count> projects and a cursor for the rest

    Examples:
      | asking              | count |
      | without a limit     | 20    |
      | with a limit of 100 | 100   |

  @mc
  Scenario Outline: A page size below 1 is refused
    When the agent of "caller" lists the projects with a limit of <limit>
    Then the tool refuses the input as invalid

    Examples:
      | limit |
      | 0     |
      | -1    |

  @mc
  Scenario: Creating a project
    When the agent of "caller" creates a project for an existing folder
    Then the project exists with the folder name as its title

  @mc
  Scenario: A folder can belong to only one project
    When the agent of "caller" creates a project for the folder of "demo"
    Then it fails with code "invalid_request" and "The workspace is already registered to a project."

  @mc
  Scenario: Updating a project
    When the agent of "caller" renames project "demo" to "Demo app"
    Then the project is called "Demo app"

  # Upstream #30564: a change the project's rules refused came back as "The operation could not be
  # completed.", so agents retried the same input.
  @mc
  Scenario Outline: A project update the project's rules refuse says why
    When the agent of "caller" updates project "demo" with <change>
    Then it fails with code "invalid_request" and a reason naming <rule>

    Examples:
      | change                               | rule                                                  |
      | a new script with the id "Run Tests" | script ids being lowercase letters, digits or hyphens |
      | the monogram "ABC"                   | monograms holding at most two characters              |

  @mc
  Scenario: Deleting a project with threads needs force
    When the agent of "caller" deletes project "demo" without force
    Then it fails with code "invalid_request" and "The project is not empty; force=true is required to delete it."

  @mc
  Scenario: A forced project delete takes its threads with it
    Given project "scratch" has threads "s1" and "s2"
    When the agent of "caller" deletes project "scratch" with force
    Then "s1" and "s2" are deleted and project "scratch" is deleted

  # Upstream #33773: one forced delete removed the built-in "No project" and every thread in it.
  @mc @backlog @priority-high
  Scenario Outline: An agent cannot delete the built-in No project
    Given "No project" has a pinned thread and a running thread
    When the agent of "caller" deletes "No project" <how>
    Then the delete is refused, saying the user can remove it in Settings
    And both threads are still there

    Examples:
      | how           |
      | with force    |
      | without force |

  @mc
  Scenario: Cloning a repository as a project
    When the agent of "caller" clones a repository
    # hal_c2_project_clone only clones, in both servers; registering is a hal_c2_project_create call.
    Then the repository is cloned and can be registered as a project

  @mc
  Scenario: Worktree status of a thread in the project root
    When the agent of "caller" asks for its worktree status
    Then it is not attached to a worktree
    And it receives the project's root and whether new worktrees start from origin

  @mc
  Scenario: Listing branches and worktrees
    When the agent of "caller" lists worktrees
    Then it receives the branches and worktrees of the caller's workspace

  @mc
  Scenario: Handing the caller off to a new worktree
    Given project "demo" has a setup script marked to run on new worktrees
    When the agent of "caller" hands off to a worktree on new branch "feature/x" with a continuation prompt
    Then a worktree is created on "feature/x" from origin's copy of the current branch
    And "caller" now works in that worktree on that branch
    And the setup script runs in the thread's "setup" terminal
    And the continuation prompt is queued to start after the current turn

  @mc
  Scenario: A handoff without a continuation prompt waits for the next message
    When the agent of "caller" hands off to a worktree without a continuation prompt
    Then the continuation is skipped
    And the note says the conversation continues in the worktree on the next message

  # Upstream #29810: the handoff and the worktree status read the environment's "start from origin",
  # not the project's own setting.
  @mc @priority-high
  Scenario Outline: A handoff that does not say where to start follows the project's setting
    Given new worktrees do not start from origin on the environment
    And project "demo" sets new worktrees to start from origin
    When the agent of "caller" <asks>
    Then <outcome>

    Examples:
      | asks                                                            | outcome                                                               |
      | hands off to a worktree on new branch "feature/x"                 | the worktree is created from origin's copy of the current branch      |
      | asks for its worktree status                                     | it is told new worktrees start from origin                            |
      | hands off on new branch "feature/x" and says not to start from origin | the worktree is created from the local copy of the current branch |

  @mc
  Scenario Outline: Handoffs that are refused
    Given <situation>
    When the agent of "caller" hands off to a worktree on new branch "feature/x"
    Then it fails with code "<code>"

    Examples:
      | situation                                          | code                |
      | "caller" already works in a worktree               | already_in_worktree |
      | "caller" was archived and then given a turn        | parent_not_active   |
      | the requested path is relative                     | invalid_request     |
      | the project folder is not a git repository          | invalid_request     |
      | branch "feature/x" already exists                  | invalid_request     |
      | the project checkout is on a detached HEAD and no base is given | invalid_request |
      | origin cannot be fetched                           | operation_failed    |

  @mc
  Scenario: A handoff that loses a race removes its worktree
    Given "caller" is moved to another worktree while the handoff creates one
    When the handoff tries to point "caller" at the new worktree
    Then the new worktree and its branch are removed again
    And the handoff fails with code "already_in_worktree"

  @mc
  Scenario Outline: Linking pull requests from an agent
    When the agent of "caller" links a pull request by <reference>
    Then the pull request is linked to "caller" as linked by an agent

    Examples:
      | reference                                       |
      | its URL                                         |
      | repository and number on the project's host     |
      | host, repository and number                     |

  # Upstream #23899: GitCafe's own address for a pull request is /pull/<n> (/pulls/<n> redirects
  # to it), and the link, unlink and watch tools refused the address a user copies.
  @mc @priority-low
  Scenario Outline: An agent links a GitCafe pull request by either of its addresses
    When the agent of "caller" links the pull request "<url>"
    Then pull request 42 of "team/shop" on "<host>" is linked to "caller"
    And the same address can be unlinked and watched

    Examples:
      | url                                              | host             |
      | https://git.cafe/team/shop/pull/42               | git.cafe         |
      | https://git.cafe/team/shop/pulls/42              | git.cafe         |
      | https://staging.git.cafe/team/shop/pull/42/files | staging.git.cafe |

  @mc
  Scenario: Linking a pull request that is already linked changes nothing
    Given "caller" links pull request 12
    When the agent of "caller" links pull request 12 again
    Then the answer says it was already linked

  @mc
  Scenario: Linking a pull request dismissed from a stack links it again
    Given pull request 12 was dismissed from the stack of "caller"
    When the agent of "caller" links pull request 12
    Then it is linked again

  @mc
  Scenario: Unlinking reports whether the pull request was linked
    When the agent of "caller" unlinks pull request 99 that is not linked
    Then the answer says it was not linked

  # Upstream #25561: unlinking a pull request dismissed from a stack answered that it had been linked.
  @mc
  Scenario: Unlinking a pull request dismissed from a stack says it was not linked
    Given pull request 12 was dismissed from the stack of "caller"
    When the agent of "caller" unlinks pull request 12
    Then the answer says it was not linked
    And the thread is not changed

  # Upstream #27994: one call links several pull requests to a thread.
  @mc
  Scenario: An agent links several pull requests in one call
    Given "caller" already links pull request 12
    When the agent of "caller" links pull requests 12, 13 and 14 and one address that is not a pull request in one call
    Then 13 and 14 are reported as linked, 12 as already linked and the address as invalid
    And the work log of "caller" says 2 pull requests were linked

  # Upstream #27925: one call unlinks every linked pull request in the given states.
  @mc
  Scenario: An agent unlinks every pull request in the given states in one call
    Given "caller" links merged pull request 10, closed pull request 11, open pull request 12 and pull request 13 that has never been synced
    When the agent of "caller" unlinks its pull requests that are merged or closed
    Then 10 and 11 are unlinked and 12 and 13 stay linked
    And the answer groups the unlinked pull requests by repository and state with their count
    And the work log of "caller" says 2 pull requests were unlinked

  # A parent gets the pull requests its worker linked when the worker's task ends.
  @mc
  Scenario Outline: A pull request tool acts for the agent's own thread only
    When the agent of "caller" <calls> for thread "t2"
    Then the tool fails with code "capability_denied" saying an agent acts on its own thread's pull requests only
    And the same call naming "caller" itself works

    Examples:
      | calls                                |
      | links pull request 12                |
      | links pull requests 12 and 13        |
      | unlinks pull request 12              |
      | unlinks its merged pull requests     |
      | lists the linked pull requests       |
      | watches pull request 12              |
      | stops watching pull request 12       |
      | lists the pull requests it watches   |

  # Upstream #30375: the pull request tools looked the thread up on their own and gave no hint for
  # a bare id, as #22452 gave the thread tools.
  # Dropped: a pull request tool acts on the calling agent's own thread only (#2477), so another
  # thread's id is refused whether it is bare or full, and there is no thread to suggest.
  @dropped @mc @priority-low
  Scenario Outline: A pull request tool given a bare thread id suggests the full id
    Given thread "mcp:4f1c" exists
    When the agent of "caller" <calls> for thread "4f1c"
    Then the tool fails with code "thread_not_found" ending in "Did you mean `mcp:4f1c`?"

    Examples:
      | calls                                |
      | links pull request 12                |
      | unlinks pull request 12              |
      | lists the linked pull requests       |
      | watches pull request 12              |

  @mc
  Scenario Outline: Pull request references that cannot be used
    When the agent of "caller" links <reference>
    Then it fails with code "invalid_request"

    Examples:
      | reference                                           |
      | a URL that is not a pull request                    |
      | only a repository                                   |
      | a repository and number in a project with no remote |

  @mc
  Scenario Outline: A pull request linked by number gets its URL in the host's own shape
    Given the project of "caller" is hosted on <host kind>
    When the agent of "caller" links pull request 42 of its repository by number
    Then the pull request is linked with the URL <url>

    Examples:
      | host kind                                         | url                                                      |
      | GitLab with a nested group                        | https://gitlab.com/group/sub/project/-/merge_requests/42 |
      | Forgejo served from a port and a path prefix      | http://forge.example:3000/git/owner/repo/pulls/42        |
      | GitHub                                            | https://github.com/owner/repo/pull/42                    |

  @mc
  Scenario: A pull request on another host than the project's gets a default URL
    Given the project of "caller" is hosted on GitLab
    When the agent of "caller" links pull request 42 of "owner/repo" on "other.example"
    Then the pull request is linked with the URL "https://other.example/owner/repo/pull/42"
    And the project's own host is not used to guess its shape

  @mc
  Scenario: A Forgejo link made without its port is listed with the port from its URL
    Given "caller" has a Forgejo pull request linked as host "forge.example" with the URL "http://forge.example:3000/hal-c2/hal-c2/pulls/42"
    When the agent of "caller" lists its pull requests
    Then the pull request is reported on host "forge.example:3000"

  @mc
  Scenario: Listing a thread's pull requests groups stacks
    Given "caller" has pull requests 10, 11 and 12 stacked on each other and 12 dismissed
    When the agent of "caller" lists its pull requests
    Then it receives 10 and 11 and the chain they form

  # Upstream #26751: agents read pull requests through the MC's sign-in for the host instead of its command line tool.
  @backlog @mc
  Scenario: An agent reads its branch's pull request through the MC
    Given the agent's thread is on the branch of the pull request "acme/app#12"
    When the agent reads a pull request without giving a number
    Then it gets the summary, checks, diff and unresolved review threads of "acme/app#12"
    And a conversation or diff too long for one answer comes in pages
    And the MC's own sign-in for the host is used

  # Upstream #26751: part of the same change.
  @backlog @mc
  Scenario: A pull request an agent opens through the MC is linked to its thread
    Given the agent's thread has pushed commits and no pull request
    When the agent opens a draft pull request with its own title and description
    Then the draft is on the host with that title and description
    And the agent's thread is linked to it
    But when the branch already has an open pull request, the agent is given that one

  # Upstream #39817: GitLab takes a draft by its title, "Draft: ...", which is not added twice.
  # Upstream #39772: the pull request was opened ready for review and made a draft seconds later, so
  # CI ran in full.
  @backlog @mc
  Scenario Outline: A draft an agent opens on <host> is a draft from the start
    Given the agent's thread has pushed commits to a repository on <host>
    When the agent opens a draft pull request through the MC
    Then the host never shows it as ready for review
    And a pull request opened without asking for a draft is ready for review

    Examples:
      | host         |
      | GitHub       |
      | Azure DevOps |
      | GitLab       |

  # Upstream #26751: part of the same change.
  @backlog @mc
  Scenario Outline: An agent changes a pull request through the MC
    Given the open pull request "acme/app#12"
    When the agent asks the MC to <change>
    Then the host shows <result>

    Examples:
      | change                                          | result                                |
      | change its title and description                | the new title and description         |
      | mark the draft ready for review                 | it is ready for review                |
      | add a label and ask the team "acme/web" to look | the label and the requested reviewer  |
      | close it                                        | it is closed                          |
      | reopen it after closing it                      | it is open                            |
      | reply to a review thread and resolve it         | the reply, and the thread as resolved |
      | comment on it                                   | the comment                           |

  # Upstream #26751: a comment on a line the diff does not show fails before anything is posted.
  @backlog @mc
  Scenario: An agent's review is posted whole or not at all
    Given the diff of "acme/app#12" shows line 14 of "src/cart.ts" but not line 400
    When the agent requests changes with a comment on line 14
    Then the host shows the review with its comment on that line
    When the agent posts a review with one comment on line 14 and one on line 400
    Then the agent is told line 400 is not in the diff
    And nothing of that review is posted

  # Upstream #26751: a merge names the commit the agent looked at.
  @backlog @mc @priority-high
  Scenario: An agent merges a pull request only at the commit it looked at
    Given the agent read "acme/app#12" at commit "abc123"
    And someone pushed another commit to it since
    When the agent asks the MC to merge "acme/app#12" at "abc123"
    Then the merge is refused because the pull request has moved on
    And "acme/app#12" stays open

  # Upstream #38973: merging only the bottom of a stack restarted the checks of every layer above it.
  @backlog @mc @plugin-github
  Scenario: An agent lands a stack of pull requests in one merge
    Given the open GitHub stack "acme/app#12", "acme/app#13" and "acme/app#14", lowest first
    When the agent asks the MC to merge "acme/app#14" with its stack
    Then all three are merged together
    But when any of them was pushed to since it was read, none is merged

  # Upstream #38973: part of the same change.
  @backlog @mc @plugin-github @priority-low
  Scenario Outline: A stack merge that cannot be made says why
    When the agent asks the MC to merge a pull request with its stack and <problem>
    Then the agent is told why and nothing is merged

    Examples:
      | problem                                    |
      | the pull request is not part of a stack    |
      | it also asks to merge once the checks pass |

  # Upstream #26751: the tools are listed only where they can work.
  @backlog @mc
  Scenario Outline: Pull request reading and writing is offered to agents only where the MC reads the host
    Given the agent's project has <remote>
    When the agent lists its HAL-C2 tools
    Then the tools that read, open and merge pull requests are <listed>

    Examples:
      | remote                                | listed     |
      | a remote on GitHub                    | listed     |
      | no remote                             | not listed |
      | a remote on a host the MC cannot read | not listed |

  # These tools act with the MC's own sign-in for the host, which can do more than the agent's user asked
  # of it, so the limits are the MC's to keep. The limits are HAL-C2's; upstream #26751 states none.
  @backlog @mc @priority-high
  Scenario Outline: Who may change a pull request through the MC
    Given an agent that <access>
    When it asks the MC to <change> of its project's repository
    Then the request is refused, saying why
    And nothing changes on the host

    Examples:
      | access                                                  | change                                     |
      | runs in read-only mode                                  | merge a pull request                       |
      | runs in plan mode                                       | open a pull request                        |
      | belongs to a turn that has ended                        | close a pull request                       |
      | is outside HAL-C2 and was not given pull request access | post a review on a pull request            |
      | is outside HAL-C2 and was not given pull request access | run the failing checks of a pull request again |

  @backlog @mc @priority-high
  Scenario Outline: An agent changes only pull requests of its own project's repositories
    Given the agent's project has the remote "acme/app"
    When the agent asks the MC to <change>
    Then the request is refused, naming the repositories it may change
    And nothing changes in "other/repo"

    Examples:
      | change                                               |
      | merge "other/repo#7"                                 |
      | merge "other/repo#7" with its stack                  |
      | comment on "other/repo#7"                            |
      | run the failing checks of "other/repo#7" again       |

  # Upstream #26752: agents read failing CI by the check's name, without looking up run ids.
  @backlog @mc
  Scenario: An agent reads the logs of a pull request's failing checks
    Given the checks "test" and "lint" of "acme/app#12" failed and "build" passed
    When the agent asks the MC for the CI logs of "acme/app#12"
    Then it gets the end of the logs of "test" and "lint"
    When it asks for the log of "build" alone
    Then it gets the end of the log of "build"
    When it asks for the log of a check "deploy" that does not exist
    Then it is told the names of the checks there are

  # Upstream #26752: after a re-run the thread waits for the checks again instead of looking finished.
  @backlog @mc
  Scenario: An agent runs a pull request's failing checks again
    Given the agent's thread watches "acme/app#12", whose check "test" failed
    When the agent asks the MC to run the failing checks again and ends its turn
    Then "test" runs again on the host
    And the thread waits on the checks rather than returning to the user as done
    But a check the host cannot run again is named, with where to run it from

  # Upstream #18143: agents asked to prepare review guides had no tool to call.
  @backlog @mc @priority-low
  Scenario Outline: An agent starts review guides for several pull requests at once
    Given "Review guides (beta)" is on
    And <situation>
    When the agent of "caller" asks for guides of pull request 42 of "owner/repo" and pull request 43 of "<repo>"
    Then it is told at once that the guide of 42 has started
    And that 43 <outcome>

    Examples:
      | situation                                                  | repo       | outcome                                                                  |
      | a guide of 43 at its head is already being written          | owner/repo | joined the guide already being written                                   |
      | no project in this environment checks out "other/repo"      | other/repo | failed because no project checks out its repository, pointing at adding one |

  @backlog @mc @priority-low
  Scenario: At most twenty pull requests are guided in one call
    When the agent of "caller" asks for guides of 21 pull requests
    Then the call is refused for asking for more than 20

  @backlog @mc @priority-low
  Scenario: Every guide an agent asks for is refused while review guides are off
    Given "Review guides (beta)" is off
    When the agent of "caller" asks for guides of pull requests 42 and 43
    Then each is refused, naming the "Review guides (beta)" setting

  @backlog @mc @priority-low
  Scenario: Reading a guide never starts one
    Given the guide of pull request 42 was written before its latest push
    When the agent of "caller" reads the guide of pull request 42
    Then it receives the guide, that no guide is being written and that a push left it stale
    And no guide is started

  # Writing a guide changes no thread, so it needs the pull requests permission, not
  # control of a thread.
  @backlog @mc @priority-low
  Scenario Outline: Who may ask for review guides
    Given the agent of "caller" <access>
    When it asks for a guide of pull request 42
    Then the request is <result>

    Examples:
      | access                                                    | result   |
      | may work with pull requests but not control threads       | accepted |
      | runs in read-only mode                                    | refused  |
      | belongs to a turn that has ended                          | refused  |

  @backlog @shared @priority-low
  Scenario: An agent's guide requests are named in the thread's work log
    When the agent of "caller" starts review guides and later reads one
    Then the work log reads "Started review guides" and "Read a review guide"

  # Upstream #36360: a successful Claude or Pi handoff completes the old run and starts its continuation.
  # Upstream #24545: a handoff that worked marked the old run as interrupted by the provider.
  @backlog-desktop @backlog-mobile @mc @shared
  Scenario: A handoff that worked does not show the old run as interrupted
    When the agent of "caller" hands off to a worktree on new branch "feature/x" with a continuation prompt
    And the continuation starts in the worktree
    Then the thread does not show the run before the handoff as interrupted

  # Upstream #39422: the handoff ended the agent's session while its own call was open, and the thread
  # read as waiting on that call for good.
  @backlog @mc @shared @plugin-antigravity
  Scenario: A handoff by an ACP agent does not leave the thread waiting on the handoff
    Given "caller" runs on Antigravity
    When the agent of "caller" hands off to a worktree on new branch "feature/x" without a continuation prompt
    Then the handoff's call in the timeline has ended
    And "caller" is idle and ready for the next message, not waiting

  # Upstream #27588: an agent's clone took the two-minute deadline of a clone a client waits on,
  # and its failure did not say it had timed out.
  @mc
  Scenario: An agent's clone is not cut off after two minutes
    Given the agent of "caller" clones a repository that takes five minutes to transfer
    Then the clone keeps running until git finishes
    And a clone that does time out fails saying it timed out

  # Upstream #29149: a null model selection options value is treated as omitted.
  @mc @priority-high
  Scenario: A project model accepts null options
    When an agent updates the project's default model with null options
    Then the update succeeds as if the options were omitted

  # Upstream #30471: creating a project with a default model succeeded and silently dropped the model.
  # Its other half, naming a linked environment's access in a refusal, went with links (connections/links.feature).
  @backlog @mc @priority-low
  Scenario: Creating a project with a default model is refused, not done without the model
    When an agent asks to create a project from a folder and gives it a default model
    Then the request is refused, saying to set the default model on the project afterwards
    And no project is created

  # Upstream #38636: an agent was told a project had no default model although Settings held one.
  @mc @backlog
  Scenario: Reading a project tells an agent the default model saved in Settings
    Given the user set the default model of "demo" in Settings
    When an agent reads or lists the projects
    Then "demo" is given with that default model
    But a default on a provider that is turned off or removed is given as none, as new threads treat it

  # Upstream #35913: read_pull_request_guide reads no-checkout hosts through the caller's project.
  @backlog @mc
  Scenario: An agent reads a public review guide without a matching checkout
    Given no local project matches a public pull request on a host that supports remote reads
    When the agent requests its review guide
    Then the MC reads the guide using the caller's project

  # Upstream #30976: MCP list tools rejected a limit above their hidden maximum with a schema error
  # instead of clamping it to the maximum like hal_c2_thread_read does.
  @mc
  Scenario: MCP list tools clamp oversized limit arguments instead of failing
    When an agent calls "hal_c2_project_list", "hal_c2_queue_list", or "hal_c2_preview_list" with a limit above its maximum
    Then the MC clamps the limit to the tool's upper bound and returns results instead of failing argument validation
