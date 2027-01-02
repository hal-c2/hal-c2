# Sources:
#   https://github.com/pingdotgg/t3code/pull/26820
#   https://github.com/pingdotgg/t3code/pull/37747
#   https://github.com/pingdotgg/t3code/pull/37030
#   https://github.com/pingdotgg/t3code/pull/19949
#   https://github.com/pingdotgg/t3code/pull/19166
#   https://github.com/pingdotgg/t3code/pull/28482
#   docs/user/project-settings.md (Import actions, Submodules)
#   packages/contracts/src/halC2ProjectFile.ts
#   packages/shared/src/halC2ProjectFile.ts (parseHalC2ProjectFile)
#   packages/shared/src/projectSettings.ts
#   apps/web/src/hooks/useHalC2ProjectFileScripts.ts
#   apps/web/src/lib/halC2ProjectFileDefaults.ts
#   apps/web/src/hooks/useHandleNewThread.ts (defaultThreadEnvMode)
#   apps/server-ex/lib/hal_c2/vcs.ex (submodules)
#   apps/server-ex/lib/hal_c2/project_file.ex (scripts)
#   apps/server-ex/lib/hal_c2/worktree_setup.ex (setup_script)
#   apps/desktop-qt/src/native/ProjectFile.cpp (parse)
#   apps/desktop-qt/src/native/ProjectActionsController.cpp (importScripts: the project keeps its setup script)
#   apps/server/src/project/HalC2ProjectFileLoader.ts
#   apps/server/src/project/ProjectFaviconResolver.ts (iconPath)

Feature: The hal-c2.json project file
  A checkout can carry a hal-c2.json file with shared defaults for everyone who opens it:
  actions, the script that sets up a new worktree, the default workspace for new threads,
  how deep submodules go, and an icon.
  Settings the user saves always win over the file, and the file wins over built-in defaults.

  Background:
    Given a connected environment with the project "shop"

  @mc
  Scenario Outline: New worktrees fill submodules as deep as the project asks
    Given <source> asks for "<mode>" submodules
    When a new worktree is created for "shop"
    Then its submodules are filled <depth>

    Examples:
      | source                                | mode      | depth                    |
      | the checkout's hal-c2.json                | top-level | one level deep           |
      | the checkout's hal-c2.json                | none      | not at all               |
      | the project's settings                | top-level | one level deep           |

  # #649: every reader of the file takes comments and trailing commas, not only the scripts.
  @mc
  Scenario: A hal-c2.json with comments still sets the submodule depth and the icon
    Given the checkout's hal-c2.json has comments and asks for "top-level" submodules and names "branding/mark.svg" as its icon
    When a new worktree is created for "shop"
    Then its submodules are filled one level deep
    When a client asks for the icon of "shop"
    Then "branding/mark.svg" is served

  # Upstream #28482: submodule checkouts inherited git's 30-second limit, so a slow clone was cut
  # off mid-checkout while the worktree still reported success.
  @mc
  Scenario: A slow submodule checkout is not cut off
    Given a submodule of "shop" takes two minutes to clone
    When a new worktree is created for "shop"
    Then the submodule is filled in full before the worktree is ready

  # Upstream #28482
  @backlog @mc @priority-low
  Scenario: A submodule checkout that fails says the submodules may be incomplete
    Given a submodule of "shop" cannot be cloned
    When a new worktree is created for "shop"
    Then the worktree is created
    And the user is warned that its submodules may be incomplete

  @mc
  Scenario: Project settings win over hal-c2.json for submodules
    Given the checkout's hal-c2.json asks for "none" submodules
    And the project's settings ask for "recursive" submodules
    When a new worktree is created for "shop"
    Then its submodules are filled at every level

  @mc
  Scenario: Without hal-c2.json or a setting every submodule level is filled
    Given "shop" has no hal-c2.json and no submodule setting
    When a new worktree is created for "shop"
    Then its submodules are filled at every level

  @mc
  Scenario: An unreadable hal-c2.json falls back to filling every submodule level
    Given the checkout's hal-c2.json is not valid JSON
    When a new worktree is created for "shop"
    Then its submodules are filled at every level

  # Upstream #26820: a project can name sparse-checkout patterns so a new worktree holds only part of a large repository.
  @mc @backlog
  Scenario: A new worktree holds only the files the project's sparse patterns name
    Given the hal-c2.json of "shop" on the worktree's base names the pattern file "tools/worktree-sparse.txt"
    And that file leaves out the folder "assets"
    When a new worktree is created for "shop"
    Then the worktree is complete but for "assets", which was never written to disk
    And git does not report the files of "assets" as deleted
    And submodules are filled as the project asks, whatever the patterns say

  # Upstream #26820: patterns that cannot be used leave nothing behind.
  @mc @backlog
  Scenario Outline: A worktree whose sparse patterns cannot be used is not created
    Given the hal-c2.json of "shop" names the sparse pattern file "<file>", which <problem>
    When a new worktree is created for "shop"
    Then it fails naming "<file>"
    And no branch and no worktree is left behind

    Examples:
      | file               | problem                                |
      | tools/missing.txt  | is not on the worktree's base          |
      | ../outside.txt     | points outside the repository          |

  # Upstream #37747: reading the project file of a thread whose worktree was cleaned up failed and was logged as an error.
  @mc @backlog @priority-low
  Scenario: A cleaned-up worktree reads as having no hal-c2.json
    Given storage cleanup removed the worktree of a thread of "shop"
    When a client reads the hal-c2.json of that thread's worktree
    Then it is answered that there is no such file, and no error is logged
    And once the worktree is made again its hal-c2.json is read

  @mc
  Scenario: A cloned repository's setup script waits until imported
    Given the checkout's hal-c2.json marks "Setup" to run on new worktrees
    And "shop" has no saved actions
    When a thread starts in a new worktree of "shop"
    Then the new worktree skips the setup script until it is imported

  # A checked-in setup action runs only after the user imports or saves it.
  @mc
  Scenario: A branch's changed setup script waits until imported
    Given the checkout's hal-c2.json marks "Setup" to run on new worktrees
    And the branch "contrib" changes the command of "Setup"
    When a thread starts in a new worktree of "shop" from "contrib"
    Then the new worktree skips the setup script until it is imported

  @mc
  Scenario: A setup script only a branch's hal-c2.json has waits until imported
    Given the branch "contrib" adds a hal-c2.json marking "Setup" to run on new worktrees
    When a thread starts in a new worktree of "shop" from "contrib"
    Then the new worktree skips the setup script until it is imported

  @mc
  Scenario: A saved setup script wins over hal-c2.json
    Given the checkout's hal-c2.json marks "Setup" to run on new worktrees
    And "shop" has the saved action "Install" marked to run on new worktrees
    When a thread starts in a new worktree of "shop"
    Then "Install" runs in the new worktree

  @mc
  Scenario: An untrusted project defers its saved setup script until trusted
    Given "shop" is marked untrusted
    And "shop" has the saved action "Install" marked to run on new worktrees
    When a thread starts in a new worktree of "shop"
    Then the new worktree skips the setup script because the project is untrusted
    When the user trusts "shop"
    And a thread starts in a new worktree of "shop"
    Then "Install" runs in the new worktree

  @mc
  Scenario: The first setup script imported from hal-c2.json is the one that runs
    Given the checkout's hal-c2.json marks "Setup" and then "Setup (Windows)" to run on new worktrees
    And "shop" imports its setup actions from hal-c2.json
    When a thread starts in a new worktree of "shop"
    Then "Setup" runs in the new worktree

  @mc
  Scenario: hal-c2.json is read from the new worktree's branch
    Given the project folder of "shop" has an uncommitted hal-c2.json marking "Setup" to run on new worktrees
    When a thread starts in a new worktree of "shop"
    Then the new worktree runs no setup script

  @mc
  Scenario: A hal-c2.json that does not match the format runs no setup script
    Given the checkout's hal-c2.json marks "Setup" to run on new worktrees with an unknown icon
    When a thread starts in a new worktree of "shop"
    Then the new worktree runs no setup script
    And a warning is logged that the project file was ignored

  @desktop @mobile @tui @backlog-mobile
  Scenario: hal-c2.json sets the default workspace for new threads
    Given the checkout's hal-c2.json sets the default workspace to "worktree"
    And the user never chose a default workspace for "shop"
    When the user starts a new thread in "shop"
    Then the draft starts in a new worktree

  @desktop @mobile @tui @backlog-mobile
  Scenario: A saved default workspace wins over hal-c2.json
    Given the checkout's hal-c2.json sets the default workspace to "worktree"
    And the user set the default workspace for "shop" to "local"
    When the user starts a new thread in "shop"
    Then the draft starts in the project folder

  @desktop @mobile @tui @backlog-mobile
  Scenario: Actions declared in hal-c2.json are offered for import
    Given the checkout's hal-c2.json declares the actions "Dev" and "Test"
    When the user looks at the actions of "shop"
    Then "Dev" and "Test" are offered to import from hal-c2.json

  @desktop @mobile @tui @backlog-mobile
  Scenario: Importing skips actions that already exist
    Given "shop" already has an action "dev" running "bun dev"
    And the checkout's hal-c2.json declares "Dev" running "bun dev" and "Lint" running "bun lint"
    When the user imports actions from hal-c2.json
    Then only "Lint" is added

  @desktop
  Scenario: An invalid hal-c2.json is reported and ignored
    Given the checkout's hal-c2.json does not match the project file format
    When the user looks at the actions of "shop"
    Then the user is warned that hal-c2.json is invalid
    And no actions are offered from it

  # Upstream #19166: a block comment holding a URL hid the project file's settings; comments are now stripped in one pass.
  @desktop
  Scenario: hal-c2.json may contain comments
    Given the checkout's hal-c2.json has comments and declares the action "Dev"
    When the user looks at the actions of "shop"
    Then "Dev" is offered to import from hal-c2.json

  @mc
  Scenario: The icon named in hal-c2.json is used before the usual icon locations
    Given the checkout's hal-c2.json names "branding/mark.svg" as its icon
    And the checkout also has "public/favicon.ico"
    When a client asks for the icon of "shop"
    Then "branding/mark.svg" is served

  # Legacy: apps/server/src/project/HalC2ProjectFileLoader.ts (HAL_C2_PROJECT_FILE_NAMES)
  # Likely already implemented: apps/server-ex/lib/hal_c2/project_file.ex
  @mc @priority-high
  Scenario: A checkout that only has the old t3.json is read from it
    Given the checkout has a "t3.json" declaring the action "Dev" and no hal-c2.json
    When the user looks at the actions of "shop"
    Then "Dev" is offered to import from the project file

  # Legacy: apps/server/src/project/HalC2ProjectFileLoader.ts (only a missing file falls through)
  @mc
  Scenario: hal-c2.json wins over t3.json, even when hal-c2.json cannot be read
    Given the checkout has a "t3.json" declaring the action "Old" and a hal-c2.json that cannot be read
    When the user looks at the actions of "shop"
    Then no actions are offered from either file
    And a warning is logged that the project file could not be read

  # Upstream #19949: a missing t3.json is not a failed read.
  @mc
  Scenario: A project without hal-c2.json or t3.json is not reported as failing to read it
    Given the project has neither hal-c2.json nor t3.json
    When the MC reads the project's settings
    Then the project uses the defaults
    And no read failure is reported or logged

  # Upstream #37030: check out cloned submodules when one submodule clone fails in a new worktree.
  @mc
  Scenario: A failed submodule clone leaves successful siblings usable
    Given a new worktree needs two submodules
    When one clones successfully and the other fails
    Then the successful submodule is checked out at the pinned commit
