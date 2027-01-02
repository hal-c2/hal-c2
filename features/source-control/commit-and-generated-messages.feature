# Sources:
#   https://github.com/pingdotgg/t3code/pull/29658
#   https://github.com/pingdotgg/t3code/pull/33115
#   https://github.com/pingdotgg/t3code/pull/31763
#   https://github.com/pingdotgg/t3code/pull/35781
#   https://github.com/pingdotgg/t3code/pull/35778
#   https://github.com/pingdotgg/t3code/pull/36716
#   https://github.com/pingdotgg/t3code/pull/36938
#   https://github.com/pingdotgg/t3code/pull/36817
#   https://github.com/pingdotgg/t3code/pull/28912
#   https://github.com/pingdotgg/t3code/pull/28850
#   https://github.com/pingdotgg/t3code/pull/34595
#   https://github.com/pingdotgg/t3code/pull/29879
#   https://github.com/pingdotgg/t3code/pull/24744
#   https://github.com/pingdotgg/t3code/pull/31819
#   https://github.com/pingdotgg/t3code/pull/22939
#   https://github.com/pingdotgg/t3code/pull/22503
#   https://github.com/pingdotgg/t3code/pull/23164
#   https://github.com/pingdotgg/t3code/pull/20175
#   https://github.com/pingdotgg/t3code/pull/19605
#   https://github.com/pingdotgg/t3code/pull/19181
#   https://github.com/pingdotgg/t3code/pull/18754
#   docs/user/source-control.md (Commit, push and PR with generated messages)
#   packages/contracts/src/git.ts (GitStackedAction, GitRunStackedActionInput, GitActionProgressEvent)
#   packages/contracts/src/rpc.ts (git.runStackedAction)
#   apps/server-ex/lib/hal_c2/git_actions.ex
#   apps/server-ex/lib/hal_c2/text_generation.ex (commit_message, branch_name)
#   apps/server-ex/lib/hal_c2/text_generation/style.ex (policy, pr_template)
#   apps/server-ex/lib/hal_c2/text_generation.ex (pr_content)
#   apps/web/src/components/GitActionsControl.tsx (commit dialog)
#   packages/qml/HalC2/Bricks/GitActions.qml (commit dialog)
#   packages/qml/HalC2/Bricks/js/commitFiles.js (which files a commit takes)
#   apps/desktop-qt/src/native/GitController.cpp (runs the desktop's actions through gitAction, its toasts)
#   apps/server-ex/lib/hal_c2/web/socket.ex (a cluster member's requests)
#   apps/desktop-qt/tests/tst_GitActions.qml
#   apps/tui/src/components/ChatView.tsx (onRunGitAction, commit message prompt)
#   apps/tui/src/store.ts (runGitAction)
#   apps/server/src/textGeneration/TextGenerationUtils.ts (commit subject cap, PR title fallback)
#   apps/server/src/git/GitManager.ts (runPrStep: reuse, base branch, bounded context, body file)
#   https://github.com/pingdotgg/t3code/pull/15532
#   https://github.com/pingdotgg/t3code/pull/15441
#   https://github.com/pingdotgg/t3code/pull/22848
#   https://github.com/pingdotgg/t3code/pull/29580
#   https://github.com/pingdotgg/t3code/pull/28275
#   https://github.com/pingdotgg/t3code/pull/29126
#   https://github.com/pingdotgg/t3code/pull/35120
#   https://github.com/pingdotgg/t3code/pull/35128
#   https://github.com/pingdotgg/t3code/pull/35132
#   https://github.com/pingdotgg/t3code/commit/49b858b807faf994569bd435c942abee478adcaf

Feature: Committing with written or generated messages
  The user reviews what goes into a commit, may leave the message to the writer model,
  and may move the work onto a new branch as part of the commit.

  Background:
    Given a connected environment with a thread in the git project "shop"
    And the user has changed "src/cart.ts" and "src/tax.ts"

  @mc @desktop @tui
  Scenario: Committing with a message the user wrote
    When the user commits with the message "Add tax to the cart"
    Then a commit "Add tax to the cart" holds both files
    And the user is told the commit was made with its short hash

  # Upstream #19605: a message the user wrote skips building the diff the writer model would
  # need; a blank message still gets the full context.
  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: A commit with the user's own message does not need a readable diff
    Given a git text converter configured for "src/tax.ts" fails
    When the user commits with the message "Add tax to the cart"
    Then a commit "Add tax to the cart" holds both files

  @mc @desktop
  Scenario: A blank message is written by the writer model
    When the user commits without writing a message
    Then the writer model writes the commit message from the staged diff
    And the commit is made with that message

  @mc
  Scenario Outline: The commit subject the writer gives is cleaned up
    When the writer model answers the commit message <raw>
    Then the commit subject is <subject>

    Examples:
      | raw                                  | subject                                  |
      | a subject longer than 72 characters  | cut to at most 72 characters             |
      | empty                                | "Update project files"                   |

    # Upstream #19181: a subject cut to length could split an emoji or an accented letter.
    Examples:
      | raw                                                                                | subject                                            |
      | a subject longer than 72 characters, with an emoji and accented letters at the cut | cut to at most 72 characters without splitting one |

  @tui
  Scenario: A blank message is written for the user in the terminal client
    When the user commits from the terminal client without writing a message
    Then the writer model writes the commit message

  @tui
  Scenario: The terminal client asks for a message before committing
    When the user commits from the terminal client with an empty message
    Then nothing is committed
    And the status line reads "Commit needs a message."

  @mc @desktop @tui
  Scenario: Committing only the files the user picked
    When the user leaves "src/tax.ts" out of the commit and commits
    Then the commit holds only "src/cart.ts"
    And "src/tax.ts" is still changed in the working tree

  # The terminal client lists the changed files in its picker, from the commit message prompt.
  @tui
  Scenario: A file left out of the commit can be put back
    When the user leaves "src/tax.ts" out of the commit and puts it back
    And the user finishes the commit
    Then a commit "Add tax to the cart" holds both files

  @tui
  Scenario: With every file left out nothing is committed
    When the user leaves every file out of the commit
    And the user asks to commit anyway
    Then nothing is committed
    And the user is told every file is left out

  @tui
  Scenario Outline: The choice of files holds for one commit
    When the user leaves "src/tax.ts" out of a commit and then <moves on>
    Then the next commit holds every changed file

    Examples:
      | moves on                            |
      | cancels it                          |
      | commits it                          |
      | switches to another thread and back |

  @desktop @mobile @tui @backlog-mobile
  Scenario: A file left out stays out while the list of changes moves
    When the user leaves "src/tax.ts" out of the commit and "src/total.ts" changes
    And the user finishes the commit
    Then the commit holds "src/cart.ts" and "src/total.ts"

  # The MC lists a folder of very many new files as one row, "new/".
  @desktop @mobile @tui @backlog-mobile
  Scenario: A file left out stays out when its folder is listed as one row
    When the user leaves "new/key.pem" out of the commit and "new/" is listed as one row
    And the user finishes the commit
    Then the commit holds "src/cart.ts" and "src/tax.ts"

  # The changes list a rename as one row, under its new name.
  @mc
  Scenario: A renamed file the user picked is committed as a move
    Given the user has renamed "src/cart.ts" to "src/basket.ts" since the last commit
    When the user leaves "src/tax.ts" out of the commit and commits
    Then the last commit moves "src/cart.ts" to "src/basket.ts"
    And "src/tax.ts" is still changed in the working tree

  # Upstream #28275: a failed index reset before committing picked files was ignored, so the commit
  # could hold files the user left out; the commit now stops with the reset's error.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Committing picked files stops when the index cannot be reset
    Given the index of "shop" cannot be rewritten
    When the user leaves "src/tax.ts" out of the commit and commits
    Then the commit fails with the error of resetting the index
    And nothing is committed
    And "src/tax.ts" is still staged

  # Upstream #20175: in a project nested inside its repository the picked files resolved against
  # the wrong folder. A listed file opens against the status's rootPath (#3285, #3468).
  @mc @desktop @priority-high
  Scenario: Committing only the picked files of a project inside a larger repository
    Given "shop" is the folder "apps/shop" of a larger repository
    When the user leaves "src/tax.ts" out of the commit and commits
    Then the commit holds only "apps/shop/src/cart.ts"
    And opening "src/cart.ts" in the editor opens "apps/shop/src/cart.ts"

  # Upstream #24744: picking files during a merge ended the merge and made a commit with one parent.
  @mc @priority-high
  Scenario: A merge in progress commits all its files or none
    Given the project is in the middle of a merge
    When the user leaves "src/tax.ts" out of the commit and commits
    Then the commit is refused because a merge must be committed whole
    And the merge, the files and the branch are as they were
    And committing every file finishes the merge with both of its parents

  @desktop
  Scenario: Leaving every file out disables committing
    When the user leaves every file out of the commit
    Then neither committing nor committing on a new branch is possible

  # Upstream #29658: the checkboxes that leave files out of a commit had no names for a screen reader.
  @desktop @backlog @priority-low
  Scenario: A screen reader names the file each commit checkbox includes
    Given "src/cart.ts" and "notes.txt" have changed and the user is choosing the files to commit
    When a screen reader reads the choices
    Then they are announced as "Include all files", "Include src/cart.ts" and "Include notes.txt", each with whether it is checked
    And with one file left out "Include all files" is announced as mixed

  @desktop @tui
  Scenario: Cancelling the commit leaves everything as it was
    When the user starts a commit and then cancels it
    Then nothing is committed and both files are still changed

  @desktop
  Scenario: Committing on the default branch carries a warning
    Given the checkout is on the default branch "main"
    When the user starts a commit
    Then the user is warned that the commit lands on "main"

  @mc @desktop
  Scenario: Committing on a new branch
    Given the checkout is on the default branch "main"
    When the user commits on a new branch with the message "Add tax to the cart"
    Then a branch named after the message under "feature/" is created and checked out
    And the commit is made on that branch

  @mc
  Scenario: A new branch name that is taken gets a number
    Given a branch "feature/add-tax" already exists
    When the user commits on a new branch with the message "Add tax"
    Then the new branch is "feature/add-tax-2"

  @mc
  Scenario: A new branch needs something to commit
    Given the working tree is clean
    When the user asks to commit on a new branch
    Then the action fails with "Cannot create a feature branch because there are no changes to commit."

  @mc
  Scenario: Only commit actions may move onto a new branch
    When the user asks to push on a new branch
    Then the action fails with "Feature-branch checkout is only supported for commit actions."

  @mc
  Scenario Outline: The generated message follows the writing style
    Given the project's source control writing style is <style>
    When the user commits without writing a message
    Then the writer model is told to <instruction>

    Examples:
      | style                  | instruction                                                         |
      | Repository conventions | follow the repository's recent commit subjects and AGENTS.md         |
      | Conventional Commits   | use Conventional Commits with the narrowest accurate type            |
      | Custom instructions    | follow the user's own instructions                                   |

  @mc
  Scenario: Repository conventions read CLAUDE.md only when Claude writes
    Given the writing style is Repository conventions and the writer model is a Claude model
    When the user commits without writing a message
    Then the writer model also sees the repository's CLAUDE.md

  # Upstream #22848: a CLAUDE.md that copies AGENTS.md was sent twice.
  @mc @priority-low
  Scenario: A CLAUDE.md that says the same as AGENTS.md is not read twice
    Given the writing style is Repository conventions and the writer model is a Claude model
    And the repository's CLAUDE.md holds the same text as its AGENTS.md
    When the user commits without writing a message
    Then the writer model sees the conventions once

  # Upstream #29580: with log.showSignature on, "No signature" lines were read as commit subjects.
  @mc @priority-low
  Scenario: Signature lines from git log never reach the writer model
    Given the user's git config shows commit signatures in git log
    And the writing style is Repository conventions
    When the user commits, pushes and opens a pull request without writing any text
    Then the recent commit subjects and the pull request's commits the writer model sees hold no signature lines

  # Upstream #29126: with color.ui=always the staged patch, log and diff stat reached the writer
  # model as colored output, and the color codes used up its byte limits.
  @mc @priority-low
  Scenario: Git's color setting never reaches the writer model
    Given the thread's checkout is on the feature branch "feature/tax"
    And the user's git config sets color.ui to always
    When the user commits, pushes and opens a pull request without writing any text
    Then the patch, commit log and diff stat the writer model sees hold no color codes

  # Upstream #29879: with diff.relative on, a project in a subfolder showed the writer model only
  # the changes inside that folder, though the commit and the pull request carried the rest too.
  @mc @priority-low
  Scenario: A subfolder project's writer sees changes outside the folder when diff.relative is set
    Given "shop" is the folder "apps/shop" of a larger repository
    And the user's git config sets diff.relative
    And the change also touches "packages/tax/rate.ts"
    When the user commits, pushes and opens a pull request without writing any text
    Then the patch, diff stat and pull request changes the writer model sees include "packages/tax/rate.ts"

  @mc
  Scenario Outline: A generated pull request follows the writing style
    Given the thread's checkout is on the feature branch "feature/tax"
    And the project's source control writing style is <style>
    When the user commits, pushes and opens a pull request without writing its text
    Then the writer model is told to <instruction> for the pull request title and description

    Examples:
      | style                  | instruction                                                                |
      | Repository conventions | follow the repository's pull request style, recent subjects and AGENTS.md |
      | Conventional Commits   | keep the title concise without forcing Conventional Commit syntax         |
      | Custom instructions    | follow the user's own instructions                                        |

  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A pull request title the writer leaves empty falls back to a generic title
    Given the thread's checkout is on the feature branch "feature/tax"
    When the writer model answers the pull request title with nothing
    Then the pull request title is "Update project changes"

  # Upstream #31819: a later request in the conversation, such as babysitting the pull request,
  # was followed by the writer and published a status message as the title and body.
  @mc
  Scenario: The writer of a pull request is not steered by unrelated requests in the conversation
    Given the thread's conversation ends with the user asking the agent to watch the pull request's checks
    When the user opens a pull request without writing its text
    Then the title and description describe the branch's changes
    And a description that only reports a status is not accepted

  # Legacy: apps/server/src/git/GitManager.ts (runPrStep: findOpenPr before generating)
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A branch that already has an open pull request gets no second one
    Given the branch "feature/tax" is pushed and has the open pull request #42
    When the user runs "Create PR"
    Then no text is written and nothing is created on the host
    And the result is the existing pull request #42 with its link

  # Legacy: apps/server/src/git/GitManager.ts (runPrStep)
  # Dropped: Create PR pushes an unpublished branch first (`push?/2` in
  # apps/server-ex/lib/hal_c2/git_actions.ex), so it never fails this way (#3292).
  @dropped @mc
  Scenario: A pull request is not created for a branch that was never pushed
    Given the branch "feature/tax" has commits and no upstream
    When the user runs "Create PR" without pushing
    Then the action fails with "Current branch has not been pushed. Push before creating a PR."

  # Legacy: apps/server/src/git/GitManager.ts (runPrStep)
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A pull request is not created from a detached checkout
    Given the checkout is on a detached HEAD
    When the user runs "Create PR"
    Then the action fails with "Cannot create a pull request from detached HEAD."

  # hal-c2#3658: the clients hold the action back themselves; the MC refuses it too.
  @mc
  Scenario: A pull request is not created while a merge waits on its commit
    Given a resolved merge has no changes against HEAD
    When the user runs "Create PR"
    Then the action fails with "Commit the merge before creating a PR."
    And nothing is pushed and no pull request is opened

  # Legacy: apps/server/src/git/GitManager.ts (resolveBaseBranch)
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario Outline: The pull request goes to the branch the checkout was set up to target
    Given <situation>
    When the user runs "Create PR"
    Then the pull request targets "<base>"

    Examples:
      | situation                                                                              | base    |
      | "feature/tax" has the recorded merge base "release" and the host's default is "main"   | release |
      | "feature/tax" tracks "origin/develop" and is not from a fork                           | develop |
      | "feature/tax" tracks a branch of the same name and the host's default is "trunk"       | trunk   |
      | the host cannot be asked and the remote's default branch is "master"                   | master  |
      | nothing records a default branch                                                       | main    |

  # Upstream #18754: configured pull request bases resolve to branch names
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario Outline: A recorded base that is not a branch gives way to the default branch
    Given "feature/tax" has the recorded merge base <ref> and the host's default is "main"
    When the user runs "Create PR"
    Then the pull request targets "main"

    Examples:
      | ref                     |
      | the commit "a1b2c3d"    |
      | the tag "v1.2.0"        |
      | the revision "HEAD~2"   |

  # Upstream #18754: configured pull request bases resolve to branch names
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario Outline: A recorded base names the branch the pull request targets
    Given "feature/tax" has the recorded merge base "<ref>"
    When the user runs "Create PR"
    Then the pull request targets "<base>"

    Examples:
      | ref            | base    |
      | release        | release |
      | origin/release | release |

  # Upstream #18754: configured pull request bases resolve to branch names
  @mc
  Scenario: A worktree made from a commit records no pull request base
    When the user makes a worktree for "feature/tax" from the commit "a1b2c3d"
    Then "feature/tax" has no recorded merge base

  # Legacy: apps/server/src/git/GitManager.ts (resolveBaseRangeRef)
  @mc
  Scenario: The pull request text describes the changes since the base as the remote has it
    Given the local "main" is behind "origin/main"
    When the user runs "Create PR" for a branch based on "main"
    Then the writer is given the commits and changes since "origin/main"

  # Upstream #22503: the writer was given the
  # output of the repository's text conversion diff driver, which git also ran to make it.
  # Upstream #23164: same change as #22503.
  @mc
  Scenario Outline: The writer of a <text> is given the source lines, not a text conversion's output
    Given the repository shows "notes.doc" through a text conversion diff driver
    And the thread's checkout is on the feature branch "feature/tax"
    And the change being written up edits the line "source line" in "notes.doc"
    When <text> is generated
    Then the writer is given "source line" as it is in the file
    And the text conversion command does not run

    Examples:
      | text                |
      | commit message      |
      | pull request text   |

  # Legacy: apps/server/src/git/GitManager.ts (runPrStep: limitContext 20,000 / 20,000 / 60,000)
  @mc @priority-low
  Scenario Outline: The writer is given a bounded view of a large pull request
    Given the branch has a <part> longer than <limit> characters
    When the user runs "Create PR"
    Then the writer is given at most <limit> characters of the <part>

    Examples:
      | part              | limit  |
      | commit list       | 20,000 |
      | summary of files  | 20,000 |
      | patch             | 60,000 |

  # Legacy: apps/server/src/git/GitManager.ts (runPrStep: bodyFile)
  @mc @priority-low
  Scenario: The written description is handed to the host through a file that is removed afterwards
    When the user runs "Create PR" and the host accepts or refuses the pull request
    Then the description file in the MC's temporary folder is gone
    And a description that cannot be written there fails the action with "Failed to write pull request body temp file."

  # Upstream #31763: a glab installed from the Snap Store cannot read the temporary folder, so creating the merge request failed.
  @mc @backlog
  Scenario: A merge request is created when GitLab's command cannot read the MC's temporary folder
    Given the "glab" on the MC's machine comes from the Snap Store and sees none of the MC's temporary files
    When the user runs "Create MR"
    Then the merge request is created with the whole written description
    And a description the MC itself cannot read fails the action saying so, with no merge request made

  # mc/orchestration/text-generation.feature holds which pull request template the writer
  # is given, and which model writes commits, pull requests and branch names.
  @mc
  Scenario: A commit message that cannot be written fails the action
    Given the writer model is unreachable
    When the user commits without writing a message
    Then the action fails with a message starting "Could not write a commit message:"
    And nothing is committed

  @mc
  Scenario: Commit hook output is streamed while the hook runs
    Given the repository has a pre-commit hook that prints "lint ok"
    When the user commits
    Then the action reports the hook starting, its output "lint ok" and the hook finishing

  @mc
  Scenario: A git that a commit hook runs prints to the hook as it would anywhere
    Given the repository has a pre-commit hook that prints "inside: " and what "git rev-parse --is-inside-work-tree 2>&1" prints
    When the user commits
    Then the action reports the hook starting, its output "inside: true" and the hook finishing

  @mc
  Scenario: A commit hook that prints what looks like git's trace has it reported as output
    Given the repository has a pre-commit hook that prints a line shaped like a git trace record
    When the user commits
    Then the action reports the hook starting, that line as its output and the hook finishing

  # Upstream #22939: git's hook exit records carry no hook class, so hooks never reported their
  # real finish or exit code.
  @mc
  Scenario: A failing commit hook's output and exit code are reported before the commit fails
    Given the repository has a pre-commit hook that prints "lint failed" without a newline and exits with 3
    When the user commits
    Then the hook's output "lint failed" is reported before it finishes with exit code 3
    And the action fails with "lint failed"
    And nothing is committed

  @desktop @mobile @tui @backlog-mobile
  Scenario: The running action shows its stage, elapsed time and last hook line
    Given the repository has a slow pre-commit hook
    When the user commits without writing a message
    Then the user sees "Generating commit message..." and then "Committing..." with the elapsed time
    And the last line the hook printed

  @tui
  Scenario: Committing with nothing to commit in the terminal client
    Given the working tree is clean
    When the user runs a commit from the terminal client
    Then the status line reads "Nothing to commit."

  @tui
  Scenario: Commit and push with a clean tree only pushes
    Given the working tree is clean and the branch is ahead of its upstream
    When the user runs commit and push from the terminal client
    Then no commit message is asked for and the branch is pushed

  @desktop
  Scenario: Opening a changed file from the commit review
    When the user opens "src/cart.ts" from the commit review
    Then the file opens in the user's editor

  @desktop
  Scenario: No editor to open a changed file in
    Given no editor is available on this environment
    When the user opens "src/cart.ts" from the commit review
    Then the user is told "Editor opening is unavailable."

  @desktop
  Scenario: The progress toast names the stage and the hook's last line
    Given the pre-commit hook prints "lint ok" and waits
    When the user starts committing with the message "Add tax"
    Then the user sees a "loading" toast "Committing..." saying "lint ok"
    When the hook finishes
    Then the toast "Committing..." is gone
    And the user sees a "success" toast "Committed abc0001" saying "Add tax"

  @desktop
  Scenario: A failed action is reported
    Given the MC fails the action with "pre-commit hook failed"
    When the user starts committing with the message "Add tax"
    Then the user sees an "error" toast "Action failed" saying "pre-commit hook failed"

  @desktop
  Scenario: A commit offers to push it
    When the user commits with the message "Add tax"
    And the user chooses "Push" on the toast "Committed abc0001"
    Then the MC is asked to push

  @desktop
  Scenario: A git action on another machine of the cluster runs there
    Given the MC is clustered with "mc-c", which serves "env-c"
    And "env-c" has the thread "t7" titled "Deploy" in "shop" on the branch "feature/tax"
    When the user goes to "env-c:t7"
    And the user commits with the message "Add tax"
    Then the action ran on "env-c"
    And a commit "Add tax" holds both files

  # Upstream #15532: failed message generation no longer stages the user's changes
  @mc @priority-high
  Scenario: Failing to write a commit message leaves staging alone
    Given some changes are unstaged
    When generating the commit message fails
    Then nothing was staged and no commit exists

  # Upstream #15441: Forgejo and Gitea mergeability maps only true to mergeable
  @backlog @mc @priority-low
  Scenario: A Forgejo or Gitea pull request is not called conflicted without evidence
    Given the host reports the pull request as not mergeable
    When its status is read
    Then mergeability is unknown, not conflicted

  # Upstream #34595: preparing a generated commit message stored a copy of every changed file in
  # the repository, kept until git cleaned it up even when no commit followed.
  @mc @priority-low
  Scenario: Generating a commit message stores nothing in the repository
    Given "shop" has a large changed data file
    When the user asks for a commit message and then cancels the commit
    Then the repository holds no new objects
  # Upstream #35120: partial commits with selected files were blocked during a merge but allowed
  # during a cherry-pick or revert, silently dropping the rest of the operation's changes.
  @mc @priority-high
  Scenario Outline: Committing selected files is refused during an in-progress cherry-pick or revert
    Given a repository has an in-progress <operation>
    When the user tries to commit only selected files
    Then the commit is refused naming the in-progress <operation>
    And the repository's <operation> state stays intact

    Examples:
      | operation   |
      | cherry-pick |
      | revert      |

  # Upstream #35128: staging or committing thousands of selected files passed every path as a CLI
  # argument and failed with E2BIG; file paths are now passed over stdin with --pathspec-from-file.
  @mc
  Scenario: Committing a very large selection of files passes paths via stdin instead of hitting E2BIG
    Given the user selects thousands of files whose combined paths exceed the OS argument length limit
    When the user commits the selected files
    Then the MC streams the file paths over stdin so the commit succeeds without an E2BIG error

  # Upstream #35132: committing could accidentally commit unresolved conflict markers in unmerged
  # files, while a naive check for "=======" falsely rejected Markdown or text headings.
  @mc @priority-high
  Scenario: Committing refuses unmerged files that still hold conflict markers but accepts resolved headings
    Given an unmerged file still contains conflict markers with opening and closing boundaries
    When the user tries to commit
    Then the commit is refused naming the unresolved conflict markers
    But a resolved file that contains a standalone "=======" heading line is accepted for commit

  # Upstream #33115: committing one file made git forget that another was conflicted, and the next
  # commit of everything recorded its conflict markers.
  @mc @backlog @priority-high
  Scenario: Committing selected files keeps another file's conflict
    Given applying a stash left "list.md" conflicted beside an ordinary change to "notes.md"
    When the user commits only "notes.md"
    Then the commit holds only "notes.md" and git still lists "list.md" as unmerged
    When the user then commits everything
    Then the commit is refused naming "list.md"
  # Upstream 49b858b807faf994569bd435c942abee478adcaf: selected-file commits resolved git's
  # index and object paths against the symlinked cwd instead of the physical path.
  @mc
  Scenario: Selected-file commits work when the project is opened through a symlinked subdirectory
    Given a project's path is a symlink to a nested directory inside a git repository
    And "sub/dir/a.txt" and "b.txt" are both changed
    When the user commits only "sub/dir/a.txt"
    Then the commit holds only "sub/dir/a.txt"
    And "b.txt" remains uncommitted

  # Upstream #35778: Commit finishes a merge resolved to the current branch's tree.
  @mc @shared
  Scenario: Commit finishes a merge resolved entirely in favour of the current branch
    Given a resolved merge has no changes against HEAD
    When the user commits
    Then the merge commit records both parents

  # Upstream #35781: a failed commit keeps the commit message you typed.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: A rejected commit keeps the typed message
    Given a hook rejects the user's commit
    When the user tries to commit again
    Then the message they wrote is still available

  # Upstream #36716: first commit dialog shows net file changes.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: The first commit shows net changes
    Given the user staged a new one-line file and replaced that line without staging again
    When the user prepares the first commit with all changes
    Then the file shows one addition and no deletions

  # Upstream #36817: refuse unresolved UTF-16 merge commits.
  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Commit all detects unresolved conflicts in UTF-16 files
    Given Git decodes a UTF-16 working file containing unresolved merge markers
    When the user tries to commit all changes
    Then the commit is refused before staging the file

  # Upstream #36938: conventional commit subjects start lowercase.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Generated Conventional Commit descriptions start lowercase
    Given the user chose Conventional Commits for generated messages
    When the writer proposes "fix(api): Retry failed calls"
    Then the suggested subject is "fix(api): retry failed calls"

  # Upstream #28912: partial commits with selected files went through during a conflicted
  # multi-commit cherry-pick (--no-commit, which writes .git/sequencer) and during a stopped
  # cherry-pick or revert in a reftable repository, erasing conflict state or ending the operation.
  @mc
  Scenario Outline: Selected-file commits are refused during conflicted multi-commit or reftable cherry-picks and reverts
    Given the repository is stopped in <operation>
    When the user tries to commit only a subset of selected files
    Then the partial commit is refused so the conflict state and ongoing operation are preserved
    And committing all files still works

    Examples:
      | operation                                                  |
      | a conflicted multi-commit cherry-pick with .git/sequencer  |
      | a stopped cherry-pick in a reftable repository             |
      | a stopped revert in a reftable repository                  |

  # Upstream #28850: staging selected files via --pathspec-from-file failed on Git older than
  # 2.25, breaking every selected-file commit on those servers.
  @mc @priority-low
  Scenario: Selected-file commits still work when the host runs Git older than 2.25
    Given the environment's Git binary is older than 2.25
    When the user commits only a subset of selected files
    Then the MC stages the selected paths using the legacy pathspec argument form and commits them cleanly
