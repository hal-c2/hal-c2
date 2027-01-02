# Sources:
#   https://github.com/pingdotgg/t3code/pull/38852
#   https://github.com/pingdotgg/t3code/pull/31661
#   https://github.com/pingdotgg/t3code/pull/17340
#   https://github.com/pingdotgg/t3code/pull/20035
#   https://github.com/pingdotgg/t3code/pull/13129
#   https://github.com/pingdotgg/t3code/pull/19202
#   https://github.com/pingdotgg/t3code/pull/32359
#   https://github.com/pingdotgg/t3code/pull/32342
#   apps/server-ex/lib/hal_c2/projects.ex (projects.mutate: project.create, project.update,
#     project.delete; which project a folder belongs to; repository identity)
#   apps/server/src/project/RepositoryIdentityResolver.ts,
#     packages/client-runtime/src/state/projectGrouping.ts (grouping by canonicalKey)
#   packages/contracts/src/project.ts (ProjectMutation, ProjectMutationError, Project)
#   packages/contracts/src/orchestrationV2.ts (project.updated, project.removed)
#   apps/server/src/orchestration/decider.ts (project.create, project.meta-update,
#     project.delete with force), apps/server/src/project/ProjectMutation.ts
#   apps/server/src/project/ProjectService.ts (create, update, bootstrap, forced delete),
#     apps/server/src/project/ProjectEnrichmentService.ts (background repository and icon lookups)
#   packages/shared/src/path.ts (the same folder written with a trailing separator or another case)
#   https://github.com/pingdotgg/t3code/pull/35005
#   https://github.com/pingdotgg/t3code/pull/35080
#   https://github.com/pingdotgg/t3code/pull/21574
Feature: Projects on an MC
  A project is a workspace folder on the MC with its own settings. Threads live
  in projects.

  Background:
    Given an MC

  @mc
  Scenario: Creating a project for an existing folder
    Given the folder "~/code/app" exists
    When a client creates project "p1" for "~/code/app"
    Then project "p1" exists with title "app" and the folder expanded to a full path
    And it has no scripts and is not deleted

  @mc
  Scenario: Workspace trust is off for a new project and can be reversed
    Given the folder "~/code/app" exists
    When a client creates project "p1" for "~/code/app"
    Then project "p1" is untrusted
    When the user trusts "p1"
    Then project "p1" is trusted
    When the user marks "p1" untrusted
    Then project "p1" is untrusted

  @mc
  Scenario: Projects recorded before workspace trust stay trusted
    Given project "legacy" existed before workspace trust
    Then project "legacy" is trusted

  @mc
  Scenario: A project can be created with its own title, model and scripts
    When a client creates project "p1" titled "App" with a default model and a test script
    Then project "p1" has that title, default model and script

  @mc
  Scenario: A missing folder can be created with the project
    Given the folder "~/code/new" does not exist
    When a client creates project "p1" for "~/code/new" asking to create the folder
    Then the folder exists and project "p1" points at it

  @mc
  Scenario Outline: Projects that cannot be created
    When a client creates a project <input>
    Then it fails with "<message>"

    Examples:
      | input                                             | message                                     |
      | with no folder                                    | a workspace folder is required              |
      | for missing folder /missing without asking to create it | /missing does not exist on this machine     |

  @mc @priority-low
  Scenario: A monogram of more than two characters is refused
    Given project "p1" exists
    When a client sets the icon of "p1" to the monogram "ABC"
    Then it fails with "Project monograms must contain at most two characters."

  @mc @priority-low
  Scenario Outline: A new project script needs an id that can be a shortcut
    Given project "p1" exists
    When a client adds a script to "p1" with the id "<id>"
    Then it fails with "Script ID '<id>' must be 1-24 lowercase letters, digits or hyphens, starting with a letter or digit."

    Examples:
      | id                        |
      | Build                     |
      | -build                    |
      | build_all                 |
      | abcdefghijklmnopqrstuvwxy |

  @mc @priority-low
  Scenario: A script saved with an id that is no longer valid can still be edited and removed
    Given project "p1" has a script whose id "Old_Build" predates the id rules
    When a client edits that script's command
    And a client removes that script
    Then both updates are accepted

  @mc
  Scenario Outline: Updating a project's settings
    Given project "p1" exists
    When a client updates the <field> of "p1"
    Then "p1" has the new <field> and a later update time

    Examples:
      | field                          |
      | title                          |
      | folder                         |
      | default model                  |
      | scripts                        |
      | automatic pull choice          |
      | icon                           |
      | favicon path                   |
      | default thread workspace mode  |

  @mc
  Scenario: An update that changes nothing records nothing
    Given project "p1" is titled "App"
    When a client sets its title to "App"
    Then no change is recorded for "p1"

  @mc
  Scenario: Deleting a project hides it
    Given project "p1" exists
    When a client deletes "p1"
    Then "p1" is marked deleted and no longer listed for clients

  @mc
  Scenario Outline: Changing an unknown project fails
    When a client <action> project "nowhere"
    Then it fails with "unknown project nowhere"

    Examples:
      | action  |
      | updates |
      | deletes |

  @mc
  Scenario: An unknown project change is refused
    When a client sends a project change of type "project.rename"
    Then it fails with "project.rename is not supported"

  @mc
  Scenario: A folder inside a thread's worktree belongs to that thread's project
    Given thread "t1" of project "p1" works in a worktree outside the project folder
    Then a path inside that worktree belongs to project "p1"

  @mc
  Scenario: The deepest project folder owns a path
    Given project "outer" has "~/code" and project "inner" has "~/code/app"
    Then "~/code/app/src" belongs to project "inner"
    And "~/code/other" belongs to project "outer"

  # Upstream #31661: t3 project add brings back an archived project instead of refusing it.
  @mc
  Scenario: Adding an archived folder from the command line restores its project
    Given the folder belongs to an archived project
    When the user adds that folder again from the command line
    Then the same project becomes active and the command reports its restoration

  Rule: A project knows the repository its folder is a checkout of, so clients can
    group checkouts of one repository on different machines

    @mc
    Scenario: A project in a checkout carries its repository
      Given the folder "~/code/app" is a checkout whose origin is "git@github.com:Acme/Shop.git"
      When a client creates project "p1" for "~/code/app"
      Then project "p1" is a checkout of "github.com/acme/shop" named "Shop" owned by "Acme"

    @mc
    Scenario: A project outside a repository has none
      Given the folder "~/code/app" exists
      When a client creates project "p1" for "~/code/app"
      Then project "p1" is not a checkout of any repository

    @mc
    Scenario: Credentials in an origin stay on the machine
      Given the folder "~/code/app" is a checkout whose origin is "https://bot:secret@github.com/acme/shop.git"
      When a client creates project "p1" for "~/code/app"
      Then project "p1" is a checkout of "github.com/acme/shop" named "shop" owned by "acme"
      And its remote is "https://github.com/acme/shop.git"

    @mc
    Scenario: A project moved to another checkout takes on its repository
      Given project "p1" is a checkout of "https://github.com/acme/shop"
      When a client moves "p1" to a checkout of "git@github.com:acme/other.git"
      Then project "p1" is a checkout of "github.com/acme/other" named "other" owned by "acme"

    @mc
    Scenario: A project learns its repository when the MC loads new code in place
      Given project "p1" was added before its checkout had the origin "git@github.com:acme/shop.git"
      When the MC loads new code in place
      Then project "p1" is a checkout of "github.com/acme/shop" named "shop" owned by "acme"

    @mc
    Scenario: A project learns its repository when the MC starts
      Given project "p1" was added before its checkout had the origin "git@github.com:acme/shop.git"
      When the MC restarts
      Then project "p1" is a checkout of "github.com/acme/shop" named "shop" owned by "acme"

    @mc
    Scenario: A project stored before names kept their capitals and remotes their names is corrected once
      Given project "p1" has the origin "https://github.com/acme/shop.git" and the upstream "https://github.com/Acme/Shop.git"
      And project "p1" is stored with the lowercase identity of its origin
      When the MC identifies the repositories of its projects
      Then project "p1" is a checkout of a repository named "Shop" owned by "Acme" through its remote "upstream"

    @mc
    Scenario: A project whose repository identity is already right is not written again
      Given project "p1" has the origin "https://github.com/Acme/Shop.git"
      When the MC identifies the repositories of its projects
      Then project "p1" is not written to

    # Legacy: apps/server/src/project/RepositoryIdentityResolver.ts (pickPrimaryRemote)
    @mc
    Scenario Outline: A checkout with several remotes is grouped by the most telling one
      Given the folder "~/code/app" is a checkout whose remotes are <remotes>
      When a client creates project "p1" for "~/code/app"
      Then project "p1" is a checkout of the repository at <chosen>

      Examples:
        | remotes                                        | chosen               |
        | origin "acme/fork" and upstream "acme/shop"    | upstream "acme/shop" |
        | origin "acme/fork" only                        | origin "acme/fork"   |
        | "zeta" "acme/z" and "beta" "acme/b", no origin | "beta" "acme/b"      |

    # Upstream #17340: bare repositories carry their remote's identity and group with checkouts of it.
    @mc
    Scenario: A project in a bare repository carries its repository
      Given a project whose folder is a bare repository with the origin "git@github.com:acme/shop.git"
      When a client reads the project
      Then the project carries the repository "acme/shop"
      And it is grouped with the other checkouts of "acme/shop"

    # Upstream #13129: a remote that is a local path is not a repository identity
    @mc
    Scenario Outline: A remote that points at a folder does not group checkouts
      Given project "p1" and project "p2" each have only the origin "<remote>"
      When a client reads the projects
      Then neither project is a checkout of a known repository
      And they are not grouped together

      Examples:
        | remote               |
        | .                    |
        | ../shared            |
        | /srv/git/shop        |
        | ~/git/shop           |
        | C:\git\shop          |
        | \\\\server\git\shop  |
        | file:///srv/git/shop |

    # Upstream #13129: a checkout with a local and a real remote uses the real one
    @mc
    Scenario: A checkout with a folder remote and a hosted remote is grouped by the hosted one
      Given project "p1" has the remote "local" at "/srv/git/shop" and the origin "https://github.com/acme/shop.git"
      When a client reads the projects
      Then project "p1" is a checkout of "github.com/acme/shop" named "shop" owned by "acme"

    # Upstream #19202: repository names keep the remote's capitalisation
    @mc
    Scenario: A repository's name keeps the capitals its remote writes
      Given project "p1" has the origin "https://github.com/Acme/Shop.git"
      And project "p2" has the origin "https://github.com/acme/shop.git"
      When a client reads the projects
      Then project "p1" is a checkout of a repository named "Shop" owned by "Acme"
      And projects "p1" and "p2" are grouped as checkouts of one repository

    # Legacy: apps/server/src/project/RepositoryIdentityResolver.ts (resolve)
    @mc
    Scenario: A project in a subfolder of a checkout is the checkout's repository
      Given the folder "~/code/app/packages/ui" is inside a checkout rooted at "~/code/app" with an origin
      When a client creates project "p1" for "~/code/app/packages/ui"
      Then project "p1" is a checkout of that repository rooted at "~/code/app"

    # Legacy: apps/server/src/project/ProjectEnrichmentService.ts
    @mc
    Scenario: Repository and icon lookups never hold up the project list
      Given many projects were added whose checkouts are slow to inspect
      When a client reads the project list
      Then every project is listed at once with whatever is known so far
      And the repository and icon of each follow as the lookups finish

    # Legacy: apps/server/src/project/ProjectEnrichmentService.ts (failureTtl, successTtl)
    @mc @backlog @priority-low
    Scenario: A failed repository lookup is tried again soon but a good one is kept for a while
      Given a project's repository lookup failed
      When a client reads the project again a few seconds later
      Then the lookup is run again
      But a lookup that succeeded is reused for about a minute unless the folder moves or the project is created or deleted

  @mc
  Scenario: Projects imported from the Node server read like native ones
    Given a project was imported from a Node server's history
    When a client reads it
    Then it has the same shape as a project created on the MC

  @mc
  Scenario: Two projects cannot share a folder
    Given project "p1" has the folder "~/code/app"
    When a client creates or moves another project to "~/code/app"
    Then it fails because the folder already belongs to a project

  @mc
  Scenario: The refusal names the project that owns the folder
    Given project "p1" has the folder "~/code/app"
    When a client creates or moves another project to "~/code/app"
    Then it fails because the folder already belongs to a project
    And the refusal names project "p1"

  # Legacy: packages/shared/src/path.ts (normalizeProjectPathForComparison), apps/server/src/orchestration/commandInvariants.ts (workspace already in use)
  @mc
  Scenario Outline: The same folder written another way still belongs to its project
    Given project "p1" has the folder "<folder>"
    When a client creates another project for "<other>"
    Then it fails because the folder already belongs to a project

    Examples:
      | folder        | other           |
      | /home/sam/app | /home/sam/app/  |
      | /home/sam/app | /home/sam/app// |

    # Windows spellings compare as Windows paths: a POSIX MC has no drive
    # root to create them under, so these wait for a Windows test host.
    @backlog
    Examples:
      | folder        | other           |
      | C:\code\app   | C:\code\app\    |
      | C:\code\app   | c:/code/App     |
      | C:\          | C:              |

  @mc
  Scenario: Deleting a project with threads needs force
    Given project "p1" has threads
    When a client deletes "p1" without force
    Then it fails because the project is not empty
    When a client deletes "p1" with force
    Then its threads are deleted and then the project

  # Legacy: apps/server/src/project/ProjectService.ts (delete: stable command ids per thread)
  @mc
  Scenario: A forced delete that was interrupted can be repeated and finishes
    Given a client deleted "p1" with force and the MC stopped after deleting some of its threads
    When a client deletes "p1" with force again
    Then the remaining threads are deleted without repeating the cleanup of the deleted ones
    And then the project is deleted

  # Legacy: apps/server/src/project/ProjectService.ts (assertWorkspaceAvailable ignores deleted projects)
  @mc
  Scenario: A deleted project's folder can be added as a project again
    Given project "p1" had the folder "~/code/app" and was deleted
    When a client creates project "p2" for "~/code/app"
    Then project "p2" exists with that folder

  # Legacy: apps/server/src/project/ProjectService.ts (update keeps the project's own folder)
  @mc
  Scenario: A project can be updated without its own folder counting as a conflict
    Given project "p1" has the folder "~/code/app"
    When a client updates the title of "p1" and names the same folder
    Then the update is accepted

  # Legacy: apps/server/src/project/ProjectService.ts (update of a deleted project)
  @mc
  Scenario: A deleted project cannot be updated or deleted again
    Given project "p1" was deleted
    When a client updates or deletes "p1"
    Then it fails with "unknown project p1"

  # Legacy: apps/server/src/project/ProjectService.ts (bootstrap),
  #   apps/server/src/serverRuntimeStartup.ts (autoBootstrapProjectFromCwd)
  # Dropped: the MC runs as a service or from any folder and makes no project of its starting
  # folder; projects are added from a client or the command line (#2408).
  @dropped @mc
  Scenario: An MC that starts in a folder that is already a project uses that project
    Given project "p1" has the folder "~/code/app"
    When the MC starts in "~/code/app" set to make its starting folder a project
    Then project "p1" is used and marked as already existing
    And no second project is created

  # Upstream #20035: startup's first thread for the starting folder is skipped, not fatal,
  # when its provider instance is switched off or the thread cannot be launched.
  # Dropped: the MC runs as a service or from any folder and makes no project of its starting
  # folder; projects are added from a client or the command line (#2408).
  @dropped @mc
  Scenario: A switched-off provider does not stop the MC starting in a project folder
    Given the MC is set to make its starting folder a project and start a thread there
    And the provider that thread would use is switched off
    When the MC starts in "~/code/app"
    Then the MC finishes starting with the project and no new thread

  # Upstream #32359: a project's repository read as none once a minute while it refreshed, so it
  # split out of its repository's group.
  @mc
  Scenario: A project keeps its repository while the MC checks it again
    Given project "p1" is a checkout of "github.com/acme/shop"
    When the MC is checking the repository again
    Then project "p1" is still a checkout of "github.com/acme/shop"

  # Upstream #32342: No project threads were turned off without a reason when the data folder sat
  # inside a git repository.
  @backlog @mc
  Scenario: No project threads say why they are unavailable
    Given the MC's data folder is inside the git repository "~/work"
    When an agent starts a No project thread
    Then it is refused naming the data folder and "~/work"
    And it says to move that repository's ".git" or the data folder elsewhere
    And the MC logs the same reason once
  # Upstream #35005: when a repository has a single default remote set via "gh repo set-default"
  # (remote.<name>.gh-resolved = base), project repository identity now prefers it ahead of
  # upstream and origin.
  @mc
  Scenario: Repository identity follows the default remote chosen with gh repo set-default
    Given a project repository has both an "origin" fork remote and a single remote configured as the gh default base
    When the MC resolves the project's repository identity
    Then it uses the gh default remote ahead of "upstream" and "origin"

  # Upstream #35080: Git remote URLs containing spaces (such as Azure DevOps project names)
  # failed URL parsing and left the project with no repository identity.
  @mc
  Scenario: A project whose Git remote URL contains spaces resolves its repository identity
    Given a project repository has a Git remote URL whose path contains a space
    When the MC resolves the project's repository identity
    Then it parses the remote URL and resolves the project's repository identity instead of leaving it blank

  # Upstream #38852: a checkout cloned through an SSH alias was listed apart from the others of its
  # repository.
  @mc @backlog
  Scenario: A checkout cloned through an SSH alias is recognised as its real repository
    Given the user's SSH config gives "github.com-work" the host name "github.com"
    And project "p1" has the remote "git@github.com-work:acme/shop.git"
    When the MC resolves the project's repository identity
    Then project "p1" is a checkout of "github.com/acme/shop"
    And its remote address is still shown as written

    # Upstream #21574: repository identity also resolves gh-resolved OWNER/REPO marks to the
    # matching fetch remote on that host, keeping upstream/origin/alphabetical fallback when
    # missing, ambiguous, or unmatched.
    @mc
    Scenario: Repository identity resolves a gh-resolved OWNER/REPO remote and falls back when unmatched
      Given a fork checkout with remotes "origin" and "upstream" has remote.origin.gh-resolved set to "octocat/shop"
      When the MC resolves the project repository identity
      Then the project identity uses the fetch remote matching "octocat/shop" with its real remote name and URL
      But when gh-resolved marks are ambiguous or match no fetch remote the MC falls back to upstream, then origin, then alphabetical order
