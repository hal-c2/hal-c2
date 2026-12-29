# Sources:
#   https://github.com/pingdotgg/t3code/pull/16688
#   https://github.com/pingdotgg/t3code/pull/23226
#   https://github.com/pingdotgg/t3code/pull/12474
#   https://github.com/pingdotgg/t3code/pull/14584
#   https://github.com/pingdotgg/t3code/pull/16887
#   https://github.com/pingdotgg/t3code/pull/19354
#   https://github.com/pingdotgg/t3code/pull/13935
#   https://github.com/pingdotgg/t3code/pull/25805
#   docs/user/welcome-wizard.md
#   apps/web/src/components/onboarding/WelcomeWizard.tsx
#   apps/web/src/components/onboarding/FirstRunGate.tsx
#   apps/web/src/onboarding/firstRun.logic.ts (when the wizard appears, fresh workspace, persisted completion)
#   apps/web/src/onboarding/projectImport.logic.ts (default selection, grouping, landing project)
#   apps/web/src/onboarding/providerReadiness.logic.ts (install and login commands, agent states)
#   apps/web/src/onboarding/targetEnvironment.logic.ts
#   apps/server/src/project/AgentSessionScanner.ts
#   apps/desktop-qt/src/native/OnboardingController.cpp (the desktop's gate and wizard)
#   packages/qml/HalC2/Bricks/WelcomeWizard.qml
#   packages/qml/HalC2/Bricks/WindowControls.qml (the buttons it draws over its cover)
#   apps/desktop-qt/tests/native/features/OnboardingSteps.cpp (the @desktop steps)
#   apps/server-ex/lib/hal_c2/terminal.ex (the setup terminal as the provider instance)
#   https://github.com/pingdotgg/t3code/pull/24719
#   https://github.com/pingdotgg/t3code/pull/27500
#   https://github.com/pingdotgg/t3code/pull/30743
#   https://github.com/pingdotgg/t3code/pull/33209
#   https://github.com/pingdotgg/t3code/pull/33923
#   https://github.com/pingdotgg/t3code/pull/36477

Feature: Welcome wizard
  A new installation, or a first visit to the hosted app, walks the user through connecting
  computers, checking agents, importing projects and choosing how the app looks. Existing
  workspaces skip it.

  Rule: When the wizard appears

    @desktop
    Scenario: A new installation starts with the wizard
      Given a fresh installation with no workspace
      When the user opens HAL-C2
      Then the user sees "Set up HAL-C2"

    # The wizard covers the layout, and the window buttons the layout draws
    # with it, so a frameless window would have no way to be closed.
    @desktop
    Scenario: The wizard keeps a frameless window's controls in its corner
      Given a fresh installation with no workspace
      When the user opens HAL-C2 in its window
      Then the wizard covers the window
      And one set of window controls ends at the window's top right corner, over the wizard

    # A tablet's system frames the window and draws its buttons itself.
    @desktop
    Scenario: The wizard draws no window controls on a window its system frames
      Given a fresh installation with no workspace
      When the user opens HAL-C2 in a window its system frames
      Then the wizard covers the window
      And no window controls show over the wizard

    @desktop
    Scenario: An existing workspace skips the wizard
      Given a workspace that already has projects
      When the user opens HAL-C2
      Then the app opens without the wizard

    @desktop
    Scenario: A workspace that cannot be confirmed yet says it is still connecting
      Given the app cannot confirm the workspace during startup
      When the user opens HAL-C2
      Then the user sees "Still connecting"
      When the user reloads
      Then the app tries again

    @desktop
    Scenario: Unreadable settings are never replaced with defaults
      Given the saved settings cannot be read
      When the user opens HAL-C2
      Then the user sees "Could not read settings"
      And the saved settings are left untouched
      When storage becomes available and the user retries
      Then the app continues with the saved settings

    @desktop
    Scenario: Finishing setup can fail
      Given the settings cannot be saved
      When the user finishes the wizard
      Then the user is told "Could not finish setup"

    # Upstream #24719: going back to an earlier stage from Projects ticked the default projects again.
    @backlog @desktop
    Scenario: Going back a stage keeps the projects the user picked
      Given the user picked one project to import on the Projects stage
      When the user goes back to the Agents stage and continues to Projects again
      Then only that project is picked

    # Upstream #13935: one history that cannot be imported does not keep the wizard open.
    @backlog @desktop
    Scenario: A history import that partly fails still finishes setup and says so
      Given the user imports projects and one of their histories cannot be read
      When the user finishes the wizard
      Then the workspace opens
      And the user is told that one history could not be imported
      And that message can be dismissed

    @backlog @desktop
    Scenario: A successful history import says how many threads it brought in
      Given the user imports projects that bring in 28 threads
      When the user finishes the wizard
      Then the user is told "Imported 28 threads" once the workspace is open

    # Upstream #25805: the wizard stayed on "Importing…" when the landing project never arrived.
    @backlog @desktop
    Scenario: Importing finishes even when the landing project never arrives
      Given the user imports projects and the MC accepts them
      And the project to land in has not reached the client after 10 seconds
      When the user finishes the wizard
      Then setup finishes and the workspace opens without landing in that project
      And a wizard the user closed does not finish setup behind their back

    @backlog @desktop
    Scenario: Finishing setup again after a failure replaces the earlier message
      Given finishing setup failed and the user was told "Could not finish setup"
      When the user finishes the wizard again
      Then the earlier message is dismissed
      And at most one "Could not finish setup" message is shown if it fails again

    @backlog @desktop
    Scenario: Nothing is shown until the workspace has been confirmed
      Given the app has not yet heard from the computer it serves
      When the user opens HAL-C2
      Then neither the app nor the wizard is shown yet

    @backlog @desktop
    Scenario: A project and thread the server made for its own folder do not count as a workspace
      Given a new installation where the server added its own folder as a project with an empty thread
      When the user opens HAL-C2
      Then the user sees "Set up HAL-C2"

    @backlog @desktop
    Scenario Outline: A workspace the user has used skips the wizard
      Given the server added its own folder as a project at startup
      And <use>
      When the user opens HAL-C2
      Then the app opens without the wizard

      Examples:
        | use                                         |
        | the user added another project              |
        | the user started a second thread            |
        | the server's own thread has a message in it |

    @backlog @desktop
    Scenario: Projects remembered from an earlier visit open the app without finishing setup
      Given the app has only remembered projects and has not confirmed them with the computer
      When the user opens HAL-C2
      Then the app opens without the wizard
      And setup is not recorded as finished

    @backlog @desktop
    Scenario: Setup is recorded as finished once an existing workspace is confirmed
      Given a workspace that already has projects
      When the computer confirms it
      Then setup is recorded as finished
      And the wizard does not appear on later starts

    @backlog @desktop
    Scenario: The wizard stays once it has appeared
      Given the wizard is showing
      When the workspace is confirmed again with more evidence
      Then the wizard stays until the user finishes it

    @backlog @desktop
    Scenario: A desktop that had its local server turned off keeps the connections settings reachable
      Given the user had turned local execution off before the wizard existed
      And no computers are connected
      When the user opens HAL-C2
      Then the app opens without the wizard
      And the user can turn local execution back on from the connections settings

    # The hosted web app is a browser tab, which has no replacement.
    @dropped @desktop
    Scenario: The hosted app starts a first-time visitor with no computers in the wizard
      Given the user opens the hosted app for the first time
      And no computers are saved in this browser
      When the app loads
      Then the user sees "Set up HAL-C2"

  Rule: Connect your computers

    @desktop
    Scenario: The serving computer is already selected
      Given the user opened HAL-C2 from a desktop app named "studio"
      Then "studio" is connected and selected

    @desktop
    Scenario: Saved and cluster computers are selected by default
      Given a saved computer and a computer that joined the cluster
      Then both computers are selected

    @desktop
    Scenario: Unchecking a computer does not disconnect it
      Given a selected, connected computer "laptop"
      When the user unchecks "laptop"
      Then "laptop" is not set up by the wizard
      But "laptop" stays connected

    @desktop
    Scenario: Adding a computer with an invite link
      When the user adds a computer by pasting an invite link
      Then the computer connects and is selected

    @desktop
    Scenario: A bad invite link is reported
      When the user adds a computer with an invite link that fails
      Then the user is told "Pairing failed."

    @desktop
    Scenario: Continuing waits for the selected computers
      Given a selected computer is still connecting
      Then the user cannot continue yet
      When that computer connects
      Then the user can continue

    # Upstream #16887: a computer that will not connect no longer locks Continue.
    @backlog @desktop
    Scenario: A selected computer that keeps failing to connect does not hold up continuing
      Given the selected computer "studio" is connected
      And the selected computer "laptop" failed its first attempt and keeps retrying
      Then the user can continue

    @backlog @desktop @priority-low
    Scenario: A switched-off computer is not selected by default
      Given a saved computer "laptop" that is switched off
      Then "laptop" is not selected

    @desktop
    Scenario: Continuing needs at least one computer
      Given no computer is selected
      Then the user cannot continue

    @backlog @desktop
    Scenario: A computer that appears while the wizard is open is selected
      Given the wizard is on its first step
      When another computer connects
      Then it is added to the selected computers
      And the user's earlier choices are kept

    @backlog @desktop
    Scenario: A computer the user unchecked stays unchecked when others appear
      Given the user unchecked "laptop"
      When another computer connects
      Then "laptop" is still not selected

    @desktop
    Scenario: Each computer says whether it is connected or still connecting
      Given a connected computer "studio" and a computer "laptop" that is still connecting
      Then "studio" reads "Connected"
      And "laptop" reads "Connecting…"

    @backlog @desktop @priority-low
    Scenario: A switched-off computer reads "Off" rather than "Not connected"
      Given a computer "laptop" the user switched off
      Then "laptop" reads "Off"
      When the user pairs with "laptop" again
      Then "laptop" is switched on
      And "laptop" reads "Connected"

    # HAL-C2 Connect was removed; remote access is LAN pairing, Tailscale, SSH and clustering.
    @dropped @desktop
    Scenario: HAL-C2 Connect asks the user to sign in before listing computers
      Given the user is not signed in to HAL-C2 Connect
      When the user opens HAL-C2 Connect in the wizard
      Then the user is asked to sign in
      And no computers are listed

    # HAL-C2 Connect was removed; remote access is LAN pairing, Tailscale, SSH and clustering.
    @dropped @desktop
    Scenario: A signed-in account with no linked computers says so
      Given the user is signed in to HAL-C2 Connect
      And no computers are linked to the account
      When the user opens HAL-C2 Connect in the wizard
      Then the user sees "No computers linked yet."

    # HAL-C2 Connect was removed; remote access is LAN pairing, Tailscale, SSH and clustering.
    @dropped @desktop
    Scenario: Where HAL-C2 Connect is on, relayed computers are listed under it
      Given HAL-C2 Connect is available
      And a computer is reached through the relay
      Then the computer is listed under HAL-C2 Connect and not among the directly saved ones

    @backlog @desktop
    Scenario: Without a local server the wizard opens the pairing form first
      Given this client cannot reach a local server
      When the wizard opens
      Then the pairing link form is expanded and has focus

    @backlog @desktop
    Scenario: A pairing link is submitted once
      Given the user pasted a pairing link
      When the user submits it twice quickly
      Then the computer is paired once
      And the field cannot be edited while pairing

    @desktop
    Scenario: An empty pairing link cannot be submitted
      Given the pairing link field is empty
      Then the user cannot pair

    @backlog @desktop
    Scenario: Enter that confirms an input method's composition does not submit the pairing link
      Given the user is composing text with an input method in the pairing link field
      When the user presses Enter to confirm the composition
      Then the pairing link is not submitted

    @backlog @desktop
    Scenario: The wizard explains how to get a pairing link
      When the user asks how to get a pairing link
      Then the wizard names the command to run on the computer with the user's code
      And it says HAL-C2 must be running there and how to share it over a tailnet

    # HAL-C2 Connect was removed; remote access is LAN pairing, Tailscale, SSH and clustering.
    @dropped @desktop
    Scenario: The wizard explains how to link a computer to HAL-C2 Connect
      When the user expands the instructions for HAL-C2 Connect
      Then the wizard names the command to run on each computer to connect
      And it says to keep HAL-C2 running there

  Rule: Check your agents

    @desktop
    Scenario Outline: Each selected computer is checked for an agent
      Given the computer "studio" has <agent> <state>
      When the wizard checks agents
      Then <agent> on "studio" offers <action>

      Examples:
        | agent       | state                        | action           |
        | Claude Code | not installed                | Install          |
        | Claude Code | installed but signed out     | Sign in          |
        | Codex       | not installed                | Install          |
        | Codex       | installed and signed in      | nothing to do    |

    @desktop
    Scenario: Installing an agent opens a terminal with the command ready
      Given Codex is not installed on "studio"
      When the user chooses to install Codex
      Then a terminal opens on "studio" with the vendor's installer command ready
      And the user is asked to review the command and press Enter to run it

    @desktop
    Scenario: The setup terminal uses the provider's own home and environment
      Given the Codex instance on "studio" has its own home directory and a secret variable
      When the user chooses to sign in to Codex
      Then the terminal runs with that home and variable
      And the secret stays redacted where the user can see it

    @desktop
    Scenario: The setup terminal cannot open
      Given terminals cannot start on "studio"
      When the user chooses to install Codex
      Then the user is told "Could not open the setup terminal."

    @backlog @desktop
    Scenario: A setup terminal that failed to open can be retried or closed
      Given the setup terminal could not open on "studio"
      When the user retries
      Then the wizard tries to open the terminal again
      And closing it dismisses the terminal

    @backlog @desktop
    Scenario: A setup terminal that cannot be pre-typed tells the user the command
      Given the setup terminal opened on "studio" but the command could not be typed into it
      Then the wizard shows the command and asks the user to run it in the terminal

    @backlog @desktop
    Scenario Outline: The install command follows the computer's platform
      Given the agent <agent> is not installed on a computer running <platform>
      When the user chooses to install it
      Then the command typed into the setup terminal is "<command>"

      Examples:
        | agent       | platform | command                                        |
        | Claude Code | Linux    | curl -fsSL https://claude.ai/install.sh \| bash |
        | Claude Code | macOS    | curl -fsSL https://claude.ai/install.sh \| bash |
        | Claude Code | Windows  | irm https://claude.ai/install.ps1 \| iex        |
        | Codex       | Linux    | curl -fsSL https://chatgpt.com/codex/install.sh \| sh |
        | Codex       | Windows  | irm https://chatgpt.com/codex/install.ps1 \| iex |

    @backlog @desktop
    Scenario: The install command follows the computer, not the client
      Given the user's desktop runs Windows and the computer being set up is a WSL environment
      When the user chooses to install Claude Code
      Then the command typed is the shell installer

    @backlog @desktop
    Scenario Outline: Signing in runs the agent's own login command
      Given <agent> is installed on "studio" but signed out
      When the user chooses to sign in
      Then the command typed into the setup terminal is "<command>"

      Examples:
        | agent       | command          |
        | Claude Code | claude auth login |
        | Codex       | codex login      |

    @backlog @desktop
    Scenario: Signing in uses the binary the instance is configured with
      Given the Claude Code instance on "studio" is configured to use "/opt/my tools/claude"
      When the user chooses to sign in
      Then the command typed quotes that path so the shell reads it as one program

    @backlog @desktop
    Scenario: Agents are checked again when the step opens and when a setup terminal closes
      Given the user installed Codex in the setup terminal
      When the user closes the setup terminal
      Then Codex on "studio" is checked again and shows its new state

    @backlog @desktop
    Scenario: Closing or leaving a setup terminal ends its shell and discards its history
      Given a setup terminal is open on "studio"
      When the user closes it, continues, or opens setup for another agent
      Then the terminal's shell is ended
      And its history is deleted
      And nothing keeps running behind the wizard

    @backlog @desktop
    Scenario: A setup terminal closes by itself when its shell exits
      Given a setup terminal is open on "studio"
      When the shell exits
      Then the terminal closes

    @backlog @desktop
    Scenario: Only one setup terminal is open per computer
      Given a setup terminal is open for Codex on "studio"
      When the user chooses to install Claude Code on "studio"
      Then Claude Code's terminal replaces the Codex one
      And the button for the agent whose terminal is open is unavailable

    @desktop
    Scenario: Setup cannot start before the computer's configuration is known
      Given "studio" has connected but its configuration has not arrived
      Then the agents on "studio" cannot be installed or signed in yet

    @backlog @desktop
    Scenario Outline: An agent shows its state while it is checked
      Given the agent <agent> is <state> on "studio"
      Then the agent shows <shown>

      Examples:
        | agent       | state                   | shown                  |
        | Claude Code | still being checked     | "Checking..."          |
        | Codex       | turned off              | "Disabled"             |
        | Codex       | installed and ready     | "Ready"                |

    @backlog @desktop
    Scenario: The most usable instance represents each agent
      Given "studio" has two Codex instances, one signed out and one ready
      When the wizard checks agents
      Then Codex on "studio" shows the ready instance

    @backlog @desktop
    Scenario: Only Claude Code and Codex are offered in the wizard
      Given "studio" also has other agents set up
      When the wizard checks agents
      Then only Claude Code and Codex are listed

    # Upstream #36477: during onboarding, finishing an agent install command in the setup
    # terminal did not recheck agent availability until the user closed the terminal or refreshed.
    @backlog @desktop
    Scenario: Onboarding rechecks an agent as soon as its install command finishes
      Given the user is on the Check your agents onboarding step with an agent not yet installed
      When the agent's install command finishes inside the setup terminal while the terminal stays open
      Then onboarding immediately rechecks that agent and updates its status to installed

  @priority-low
  Rule: Import your projects

    @mc
    Scenario: Git repositories come first, newest first
      Given Claude Code and Codex used two git repositories and one plain folder
      When the wizard lists projects
      Then the git repositories are listed newest activity first
      And the plain folder is listed under "Other folders"

    @mc
    Scenario: Clones of the same GitHub repository share a group
      Given two folders are clones of github.com/acme/api
      When the wizard lists projects
      Then both folders are grouped under "acme/api"

    # Upstream #12474: long shared parent paths hid the folder names.
    @backlog @shared
    Scenario: Listed folders keep their names readable and are told apart by path
      Given two clones of github.com/acme/api share a long parent path
      And two repositories without a remote are both named "project"
      When the wizard lists projects in a narrow window
      Then each folder's name stays visible and its parent path is shortened instead
      And the two "project" repositories each show the path they live in

    @mc
    Scenario: Busy recent repositories are selected by default
      Given a repository with 3 conversations in the last 30 days
      And a repository with 1 conversation in the last 30 days
      When the wizard lists projects
      Then only the first repository is selected

    @desktop
    Scenario Outline: Selecting all or none
      When the user chooses "<choice>"
      Then <outcome>

      Examples:
        | choice      | outcome                         |
        | Select all  | every listed project is selected|
        | Select none | no project is selected          |

    # Upstream #14584: "Choose your projects" read as projects HAL-C2 already had.
    @desktop
    Scenario: The projects step names where it imports from
      When the user reaches the wizard's projects step
      Then it is titled "Import your projects"
      And it says it imports projects and conversations from Claude Code and Codex on the selected computers

    @desktop
    Scenario: A project Pi worked in is shown as Pi's
      Given Pi and Codex each used a git repository
      When the wizard lists projects
      Then only Pi's repository is shown as Pi's
      And the wizard says it imports from Claude Code, Codex and Pi

    @mc
    Scenario Outline: Some folders are never offered
      Given an agent used a folder that is <kind>
      When the wizard lists projects
      Then that folder is not offered

      Examples:
        | kind                          |
        | a linked git worktree         |
        | under Documents/Codex         |
        | under Downloads               |

    # Upstream #16688: worktrees of a bare repository have no main checkout to offer instead.
    @backlog @mc
    Scenario: A worktree of a bare repository is offered as its own project
      Given an agent used a linked worktree of a bare repository with no main checkout
      When the wizard lists projects
      Then that worktree is offered as a project of its own
      And a worktree HAL-C2 made for a thread is still not offered

    # Upstream #27500: a numeric core.bare such as 2 or -1, which git reads as true, was not taken for bare.
    @backlog @mc @priority-low
    Scenario Outline: A repository is bare when git reads its config as bare
      Given an agent used a linked worktree of a repository whose config sets "bare = <value>"
      When the wizard lists projects
      Then that worktree is <offered>

      Examples:
        | value | offered                           |
        | true  | offered as a project of its own   |
        | 2     | offered as a project of its own   |
        | -1    | offered as a project of its own   |
        | 0x1   | offered as a project of its own   |
        | 0     | not offered                       |
        | 9999g | not offered                       |

    # Upstream #30743: a config ending in an unfinished quoted value, which git refuses, was read as bare.
    @backlog @mc @priority-low
    Scenario: A config whose bare value never closes its quote is not bare
      Given an agent used a linked worktree of a repository whose config ends with an unclosed quoted "bare" value
      When the wizard lists projects
      Then that worktree is not offered

    @mc
    Scenario: A scan that hits its limit keeps what it found and warns
      Given an agent history too large to scan fully
      When the wizard lists projects
      Then the projects found so far are listed
      And the user is warned "Scan limit reached. Some projects or conversations may be missing."

    @mc
    Scenario: Imported conversations keep the first prompt and the newest messages
      Given a conversation of 500 visible messages from the last 30 days
      When the user imports its project
      Then the conversation keeps the first user prompt and the newest messages up to 200 in total
      And tool activity and attachments are left out

    @mc
    Scenario Outline: Conversations that cannot be imported are skipped
      Given a conversation that is <problem>
      When the user imports its project
      Then that conversation is skipped
      And the other conversations are imported

      # Upstream #23226: the user guide still said 16 MiB; the limit is 4 GiB.
      # Both servers skip transcripts over 4 GiB (MAX_IMPORTED_TRANSCRIPT_BYTES); 16 MiB was an older limit.
      Examples:
        | problem                    |
        | larger than 4 GiB          |
        | not parseable              |
        | older than 30 days         |

    @mc
    Scenario: A large import continues on the next run without duplicates
      Given a project with 150 conversation files
      When the user imports it
      Then at most 100 conversation files are read
      When the user runs the import again
      Then the rest are imported
      And conversations already imported are not imported again

    @desktop
    Scenario: A failed history import is reported
      Given reading thread history will fail
      When the user imports a project
      Then the user is told "Could not import thread history."

    @desktop
    Scenario: The wizard says it is looking while the projects are scanned
      Given the first computer has not answered the project scan
      Then the wizard says "Looking for projects from Claude Code and Codex…"
      And the user can choose "Do not import projects"

    @backlog @desktop
    Scenario: A computer whose scan fails can be rescanned
      Given the project scan on "studio" fails
      Then the wizard says "Could not check projects." with the reason
      When the user chooses "Retry"
      Then "studio" is scanned again

    @backlog @desktop
    Scenario: A computer with no agent history says so
      Given "studio" has no Claude Code or Codex projects
      Then the wizard says "No existing Claude Code or Codex projects found."

    @backlog @desktop
    Scenario: With several computers each list is headed by its computer
      Given two computers are being set up
      When the wizard lists projects
      Then each computer's projects are listed under that computer's name

    @backlog @desktop
    Scenario Outline: A project is selected by default only when it looks like real work
      Given an agent used a folder that <situation>
      When the wizard lists projects
      Then the folder is offered
      And it is <selected> by default

      Examples:
        | situation                                                    | selected     |
        | is a git repository with 3 conversations in the last 30 days | selected     |
        | is a git repository with 2 conversations in the last 30 days | not selected |
        | is a git repository last used 31 days ago                    | not selected |
        | is not a git repository                                      | not selected |

    @backlog @desktop
    Scenario: A computer that does not report git details has its folders treated as repositories
      Given an older computer that does not say which folders are git repositories
      When the wizard lists projects
      Then its busy recent folders are selected by default like repositories

    @desktop
    Scenario: The wizard counts the selected projects
      Given 5 projects are offered and 2 are selected
      Then the wizard shows "2 of 5 selected"
      And the import action reads "Import 2 projects"

    @desktop
    Scenario: Importing a single project reads in the singular
      Given exactly 1 project is selected
      Then the import action reads "Import 1 project"

    @desktop
    Scenario: Nothing can be imported with nothing selected
      Given no project is selected
      Then the import action is unavailable
      And the user can still choose "Do not import projects"

    @desktop
    Scenario: Select all and Select none are unavailable when they would change nothing
      Given every project is selected
      Then "Select all" is unavailable
      When the user chooses "Select none"
      Then "Select none" is unavailable

    @backlog @desktop
    Scenario: Choosing a repository selects all its clones
      Given a repository with two clones on "studio"
      When the user checks the repository
      Then both clones are selected
      When the user unchecks one clone
      Then the repository shows as partly selected

    @backlog @desktop
    Scenario: A repository with no origin is listed by its folder name
      Given a git repository whose origin is not on GitHub
      When the wizard lists projects
      Then it is listed on its own under its folder's name

    @backlog @desktop
    Scenario: Folders that are not repositories are folded away
      Given an agent used a plain folder
      When the wizard lists projects
      Then "Other folders" is collapsed
      And the folder is reachable by opening it

    @backlog @desktop
    Scenario: A project that is already known is reused rather than created again
      Given "~/code/api" is already a project on "studio"
      When the user imports it from the wizard
      Then its history is imported into that project
      And no second project is created

    @backlog @desktop
    Scenario: The same folder on two computers is two projects
      Given "~/code/api" exists on "studio" and on "laptop"
      When the user selects only the one on "laptop"
      Then only "laptop"'s project is imported

    @backlog @desktop
    Scenario Outline: A partial import says what happened
      Given an import where <outcome>
      When the import finishes
      Then the wizard says "<message>"
      And the user stays on the import step

      Examples:
        | outcome                                           | message                                                      |
        | 3 threads imported and 2 could not be imported    | Imported 3 threads. 2 threads could not be imported.         |
        | 1 thread imported and 1 could not be imported     | Imported 1 thread. 1 thread could not be imported.           |
        | no thread imported and 1 could not be imported    | 1 thread could not be imported.                              |
        | 4 threads imported but a project's history failed | Imported 4 threads. Some thread history could not be imported. |
        | nothing imported                                  | Could not import thread history.                             |

    @backlog @desktop
    Scenario: The user can leave after a partial import
      Given an import finished with an error message
      Then the skip action reads "Continue without the rest"
      When the user chooses it
      Then the app opens in a project whose history was imported

    @backlog @desktop
    Scenario: Importing again does not repeat projects that already landed
      Given an import finished with some projects imported and one failed
      When the user imports the same selection again
      Then only the project that failed is attempted
      And the wizard still counts the earlier projects as imported

    @backlog @desktop
    Scenario: A failed project is retried as the same project
      Given creating a project failed during the import
      When the user imports again
      Then no duplicate project is created if the first attempt had in fact succeeded

    @backlog @desktop
    Scenario: The wizard opens in the first selected project that has imported history
      Given the user selected "api" then "web"
      And "web" has imported history and "api" does not
      When the import finishes
      Then the app opens in "web"

    @backlog @desktop
    Scenario: With no imported history the wizard opens in a project that imported cleanly
      Given the user selected "api"
      And "api" was imported with no conversations to bring in
      When the import finishes
      Then the app opens in "api"

    # Upstream #33923: projects only worked on inside linked git worktrees were filtered out of Welcome page suggestions.
    @backlog @mc @shared
    Scenario: Repositories worked on in linked git worktrees are offered on the Welcome page
      Given the user's recent agent history only has sessions inside an external linked git worktree of a repository
      When the Welcome page builds its list of projects to import
      Then the repository's main checkout is offered as a project to import
      And HAL-C2's own managed worktrees remain excluded

  Rule: Make it yours

    # The last step, once there is something to look at: the wizard itself
    # changes as the user chooses.
    @desktop
    Scenario: Setup ends with how the app looks
      When the user continues without importing projects
      Then it is titled "Make it yours"
      And the user can choose a color scheme, a theme and a layout
      And the wizard says where to find them later

    @desktop
    Scenario: What is chosen shows at once and is kept when setup ends
      Given the user is on the last step
      When the user chooses the dark scheme and the "Minimal" layout there
      Then the wizard is dark and the "Minimal" layout is being tried
      When the user starts using HAL-C2
      Then the app opens
      And the dark scheme and the "Minimal" layout are kept

    @desktop
    Scenario: The last step is passed in one press
      Given the user is on the last step
      When the user starts using HAL-C2
      Then the app opens
      And the look and the layout are as they were

    @desktop
    Scenario: After an import the last step still leads to the imported project
      Given the user imported a project
      Then it is titled "Make it yours"
      When the user starts using HAL-C2
      Then the app opens in the imported project

    # The phone has one layout and no wizard: it opens on pairing. Its themes
    # and scheme are in Settings › Appearance.
    @backlog @mobile
    Scenario: A new phone offers its look once it is paired
      Given the phone was just paired for the first time
      When the app opens
      Then the user can choose a color scheme and a theme, or pass over them in one press

  Rule: Moving through the wizard

    @desktop
    Scenario: The user can skip configuring agents and importing projects
      When the user continues without importing projects
      And the user starts using HAL-C2
      Then the app opens

    @desktop
    Scenario: The progress bar returns to an earlier step
      Given the user is on the import step
      When the user returns to the connect step from the progress bar
      Then the connect step is shown with the earlier choices

    # A step taller than the window scrolls, and its actions stay under it
    # (hal-c2#568). 640 by 400 is the smallest window there is.
    @desktop
    Scenario Outline: A step's actions stay in reach in a small window
      Given the import step is open in a window <width> by <height>, with the interface text at <size>
      Then the step's title and its actions are all inside the window
      And the projects scroll between them to the last one
      And the user can start the import

      Examples:
        | width | height | size |
        | 640   | 400    | 16   |
        | 640   | 480    | 32   |

    @desktop
    Scenario Outline: The wizard says why it cannot go on
      Given <situation>
      Then the wizard gives the reason "<reason>"

      Examples:
        | situation                               | reason                                                         |
        | no computer is selected                 | Choose at least one computer.                                  |
        | a selected computer is still connecting | Waiting for laptop to connect. Uncheck it to go on without it. |
        | no project is selected                  | Choose at least one project to import.                         |

    @desktop
    Scenario: Navigation pauses while an import runs
      Given an import is running
      Then the user cannot move to another step until it finishes

    @backlog @desktop
    Scenario: The wizard cannot be dismissed
      Given the wizard is showing
      When the user presses Escape or clicks outside it
      Then the wizard stays open
      And it has no close action

    @desktop
    Scenario: The progress bar only goes back
      Given the user is on the agents step
      Then the connect step can be chosen from the progress bar
      But the import step cannot be reached from it

    @backlog @desktop
    Scenario: Setup covers only the computers that were selected when the user continued
      Given "studio" and "laptop" are connected and the user selected only "studio"
      When the user continues
      Then agents and projects are set up on "studio" only

    @backlog @desktop
    Scenario: Continuing from the connect step puts focus on Continue once every selected computer is connected
      Given a selected computer is still connecting and the user has not focused anything
      When that computer connects
      Then focus moves to the Continue action

  # Upstream #33209: first run became one Welcome page for the computer being set up, in place
  # of the three-step wizard above, which still passes until the page replaces it.
  Rule: One Welcome page

    # Upstream #33209: new users could not tell which agents they had or what each needed.
    @backlog-desktop @backlog-mobile @shared
    Scenario: The Welcome page lists this computer's agents with the one action each needs
      Given a fresh installation where Codex is signed in, Claude needs a sign-in and Cursor needs an update
      When the user opens HAL-C2
      Then the Welcome page lists Codex as "Ready", Claude with "Sign in" and Cursor with "Update"
      And no step about connecting other computers is shown

    # Upstream #33209: every other agent is offered A to Z, with none featured.
    @backlog-desktop @backlog-mobile @shared
    Scenario: Adding more agents lists every other agent and the ACP Registry
      Given the Welcome page is open
      When the user chooses "Add more agents"
      Then every agent not found on this computer is listed A to Z with the ACP Registry
      And no agent is featured above the others

    # Upstream #33209: the list of other agents opens by itself when nothing was found.
    @backlog-desktop @backlog-mobile @shared @priority-low
    Scenario: The other agents are listed at once when no agent was found
      Given a fresh installation with no agent installed
      When the user opens HAL-C2
      Then the Welcome page already lists the agents the user can add

    # Upstream #33209: one checkbox imports recent projects and their threads.
    @backlog-desktop @backlog-mobile @shared
    Scenario: One checkbox imports recent projects and their threads
      Given Claude Code, Codex and Pi have recent projects on this computer
      When the user leaves "Import recent projects" checked and starts
      Then those projects and their threads are imported
      And "Review all" lets the user pick from everything found instead

    # Upstream #33209: Start waits for an agent that is ready.
    @backlog-desktop @backlog-mobile @shared
    Scenario: Start waits for one ready agent
      Given the Welcome page is open and no agent is ready yet
      Then Start is not available
      When the user signs in to Claude from the page
      Then Start is available
      And "Start without an agent" was available all along

    # Upstream #33209: the page can be opened again after first run.
    @backlog-desktop @backlog-mobile @shared @priority-low
    Scenario: The Welcome page opens again from Settings
      Given the user finished first run
      When the user opens the Welcome page from Settings, About
      Then the Welcome page is shown with this computer's agents

    # Upstream #33209: the page's phone band offers a store QR code and pairing over T3 Connect.
    # HAL-C2 Connect was removed; a phone pairs with the MC by a pairing link from Settings.
    @dropped @desktop
    Scenario: The Welcome page sets up the phone through a hosted account
      When the user looks at the Welcome page's phone band
      Then a QR code opens the phone's app store and both sign in to the same hosted account
