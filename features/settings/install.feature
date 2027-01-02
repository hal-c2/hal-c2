# Sources:
#   https://github.com/pingdotgg/t3code/pull/37903
#   https://github.com/pingdotgg/t3code/pull/38043
#   https://github.com/pingdotgg/t3code/pull/31878
#   https://github.com/pingdotgg/t3code/pull/31522
#   https://github.com/pingdotgg/t3code/pull/35854
#   https://github.com/pingdotgg/t3code/pull/13794
#   https://github.com/pingdotgg/t3code/pull/21592
#   https://github.com/pingdotgg/t3code/pull/33150
#   https://github.com/pingdotgg/t3code/pull/33153
#   https://github.com/pingdotgg/t3code/pull/28351
#   https://github.com/pingdotgg/t3code/pull/29241
#   https://github.com/pingdotgg/t3code/pull/17351
#   https://github.com/pingdotgg/t3code/pull/16676
#   https://github.com/pingdotgg/t3code/pull/16683
#   https://github.com/pingdotgg/t3code/pull/27286
#   https://github.com/pingdotgg/t3code/pull/30480
#   docs/user/install.md
#   docs/user/background-service.md (hal-c2 update, hal-c2 uninstall, macOS Full Disk Access)
#   apps/server/src/cli (hal-c2, hal-c2 serve, hal-c2 update, hal-c2 uninstall, hal-c2 app)
#   apps/server/src/bin.ts
#   apps/server-ex/rel/overlays/bin/hal-c2-service
#   apps/server-ex/lib/hal_c2/service.ex (uninstall)
#   scripts/install.sh, scripts/install.ps1 (checksum, channels, platform checks, shim, progress)
#   scripts/install.test.ts (download progress and failure behaviour)
#   packages/shared/src/cliRelease.ts (platform keys, channel of a version, mirror variable)
#   https://github.com/pingdotgg/t3code/pull/33885

Feature: Installing and uninstalling
  The user installs the server with one command, tries it without installing,
  keeps it current from the command line, and can remove it without losing
  their data.

  # Dropped: a release is one executable that installs its own service (docs/user/install.md); the
  # install script is gone (#241).
  @dropped @mc
  Scenario Outline: The install script puts hal-c2 on the machine
    When the user runs the install script <options>
    Then hal-c2 <result> is installed in the user's local bin folder
    And the user is told how to add it to their PATH if it is missing

    Examples:
      | options                 | result                 |
      | with no options         | from the stable channel |
      | on the nightly channel  | from the nightly channel |
      | pinned to "1.3.0"       | at version "1.3.0"     |

  # Blocked with the install script above.
  # Upstream #29241: a relative T3CODE_HOME reported success and left a dangling t3 command.
  @backlog @blocked @mc @priority-low
  Scenario: Installing into a relative home gives a command that runs from any folder
    When the user runs the install script with a relative HAL-C2 home
    Then the home is taken relative to the folder the script ran in
    And the installed hal-c2 command runs from another folder

  # Dropped: a release runs under the operating system's service manager
  # (background-service.feature) and a checkout under a mise daemon. There is no web app
  # to open and no npm package to run.
  # Upstream #33150: npx t3 offers once to install the t3 command; dropped with the npm package.
  @dropped @mc
  Scenario Outline: The user starts the server
    When the user runs "<command>"
    Then the server starts <how>

    Examples:
      | command         | how                           |
      | hal-c2              | and opens the web app          |
      | hal-c2 serve        | without opening anything       |
      | npx hal-c2@latest   | without installing it          |

  # Dropped: a release is one executable that installs its own service (docs/user/install.md); the
  # MC is updated from a client (docs/user/updating.md) and the `hal-c2 update` command is gone
  # (#241).
  @dropped @mc
  Scenario Outline: The user updates from the command line
    When the user runs "<command>"
    Then <result>

    Examples:
      | command                            | result                                             |
      | hal-c2 update                          | the user is asked before the service restarts      |
      | hal-c2 update --yes                    | the service restarts on the new version unasked    |
      | hal-c2 update 1.2.0 --allow-downgrade  | the server moves back to version 1.2.0             |
      | hal-c2 update --channel preview        | the user is asked to confirm the preview channel   |

  # Dropped: a release is one executable that installs its own service (docs/user/install.md); the
  # MC is updated from a client (docs/user/updating.md) and the `hal-c2 update` command is gone
  # (#241).
  @dropped @mc
  Scenario: Declining the restart leaves the old server running
    When the user runs "hal-c2 update" and declines the restart
    Then the old version keeps running until the user restarts the service

  # Upstream #30480: `t3 up --base-dir` printed its retry and restart hints without --base-dir,
  # so following them set up or restarted the default home instead.
  # Blocked: how does a release reach the user's machine? The install script and the
  # `hal-c2 update` and `hal-c2 uninstall` commands belong to the legacy CLI.
  @backlog @blocked @mc @priority-low
  Scenario: The next steps setup prints keep the home it was given
    Given the user is setting up the HAL-C2 home "/srv/sandbox"
    When setup fails to update the service, or the user declines its restart
    Then the command it says to run next names the HAL-C2 home "/srv/sandbox"

  # Upstream #31878: the other hints of setup and status dropped the home they were given, so
  # following them changed the default home.
  # Blocked: as above, on how a release reaches the user's machine.
  @backlog @blocked @mc @priority-low
  Scenario Outline: Every command <printed> suggests names the home it was given
    Given the HAL-C2 home "/srv/sandbox" has a background service
    When the user runs <printed> for that home
    Then every command it suggests next names "/srv/sandbox"
    And without a home of its own the commands are printed plain

    Examples:
      | printed |
      | setup   |
      | status  |

  # The legacy `hal-c2 uninstall` listed what it would remove and asked first; the MC's own command
  # removes only its service (#241).
  @mc
  Scenario: Uninstalling keeps the user's data
    Given the background service runs an MC with a thread and changed settings
    When the user runs "hal-c2-mc uninstall"
    Then the background service is stopped and removed
    But the user's threads and settings are kept

  # Upstream #38043: on Windows the uninstall said the runtime would be removed even when the program
  # meant to remove it could not start.
  # Dropped: `hal-c2-mc uninstall` removes only its service and leaves no cleanup for later (#241).
  @dropped @mc @priority-low
  Scenario: A Windows uninstall whose cleanup cannot start says so
    Given Windows cannot start the program that removes the runtime folder
    When the user uninstalls HAL-C2 from the command line
    Then the command fails and tells the user to delete the remaining folder

  # Dropped: a release is one executable that installs its own service (docs/user/install.md); the
  # install script that said this is gone, and the guide lists the platforms with a build (#241).
  @dropped @mc @priority-low
  Scenario: An Intel Mac has no prebuilt server
    Given an Intel Mac
    When the user runs the install script
    Then the user is told to build the server from source

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  # The MC's updater carries this as "A bundle that does not match its checksum is refused" (mc/platform/upgrades.feature).
  @dropped @mc
  Scenario: The install script refuses an archive that does not match its published checksum
    Given the release archive does not match the SHA-256 published for it
    When the user runs the install script
    Then the installer refuses the archive
    And nothing is installed

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  # The MC's updater carries this as "A download cut off midway leaves no half-installed version" (mc/platform/upgrades.feature).
  @dropped @mc
  Scenario: A download that fails or is cancelled part way leaves nothing installed
    Given the release archive download fails or is cancelled part way
    When the user runs the install script
    Then the installer reports the failure
    And no version is recorded as installed
    And the hal-c2 command is left as it was

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  # The MC's updater carries this as "A bundle is taken from the MC's own cache first" (mc/platform/upgrades.feature).
  @dropped @mc
  Scenario: Running the install script again for an installed version downloads nothing
    Given version "1.2.3" is already installed
    When the user runs the install script for "1.2.3"
    Then nothing is downloaded
    And the hal-c2 command runs "1.2.3"

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  # The MC's updater carries this as "Two installs of one version never run side by side" (mc/platform/upgrades.feature).
  @dropped @mc
  Scenario: A newer install keeps the older version and moves the hal-c2 command to the new one
    Given version "1.2.3" is installed
    When the user runs the install script for "1.3.0"
    Then the hal-c2 command runs "1.3.0"
    And "1.2.3" is still installed

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  @dropped @mc
  Scenario: A stable install never picks up a nightly or preview build
    Given the newest nightly and preview builds are newer than the newest stable release
    When the user runs the install script with no options
    Then the installer installs the newest stable release

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  @dropped @mc
  Scenario Outline: A preview build is installed only when the user asks for it by channel or version
    When the user runs the install script <options>
    Then the installer warns that preview builds can be broken and receive no fixes
    And the installer <result>

    Examples:
      | options                     | result                              |
      | on the preview channel      | installs the newest preview build   |
      | pinned to a preview version | installs that version               |

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  @dropped @mc
  Scenario: An unknown release channel is refused before anything downloads
    When the user runs the install script on the "beta" channel
    Then the installer says the channel must be stable, nightly or preview
    And nothing is downloaded

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  @dropped @mc
  Scenario: A pinned version with no archive for this machine says how to install it another way
    Given release "1.2.3" has no archive for this machine
    When the user pins "1.2.3" with the install script
    Then the installer stops and names "npm install -g hal-c2@1.2.3" as the other way to install it

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  @dropped @mc
  Scenario Outline: A machine HAL-C2 has no command-line server for is refused
    Given the machine runs <system>
    When the user runs the install script
    Then the installer stops and <result>

    Examples:
      | system         | result                                             |
      | FreeBSD        | says to use the desktop app or npm instead         |
      | 32-bit Linux   | says the architecture is not supported             |
      | 32-bit Windows | says the architecture is not supported             |

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  # The MC's updater carries this as "The bundle location can be overridden" (mc/platform/upgrades.feature).
  @dropped @mc
  Scenario: An operator installs from a mirror of the release downloads
    Given the release downloads are mirrored at "https://mirror.example/hal-c2"
    When the user pins "1.2.3" and runs the install script with that mirror
    Then the archive and its checksums come from the mirror

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  @dropped @mc
  Scenario: On Windows the hal-c2 command is a shim that runs the installed version
    Given the user runs the Windows install script
    When the install finishes
    Then a hal-c2 command in the user's local bin folder runs the installed version

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  @dropped @mc
  Scenario: The background service reuses a version the install script already downloaded
    Given the install script downloaded version "1.2.3"
    When the user installs the background service on that machine
    Then the service runs "1.2.3" without downloading it again

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  @dropped @mc
  Scenario: A download shows how much of the archive has arrived
    When the user runs the install script in a terminal
    Then the download shows a percentage and the megabytes received out of the total

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  @dropped @mc
  Scenario: Output that is not a terminal is plain lines with no progress bar
    When the user runs the install script with its output going to a file
    Then each step is printed on a line of its own
    And no progress bar is written

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  @dropped @mc
  Scenario Outline: The install script stops when a tool it needs is missing
    Given the machine has no <tool>
    When the user runs the install script
    Then the installer stops and says "<tool> is required"

    Examples:
      | tool                |
      | tar                 |
      | sha256sum or shasum |
      | curl or wget        |

  # Dropped: scripts/install.sh and install.ps1 are gone and no release publishes what they
  # installed; releases ship only the single-file MC bundle (.github/workflows/release.yml).
  @dropped @mc
  Scenario: An old home named in HAL_C2_HOME is not installed into
    Given HAL_C2_HOME is set to the T3 Code home "~/.t3"
    When the user runs the install script
    Then the CLI is installed in the default data directory instead

  @backlog @desktop @priority-low
  Scenario: The user opens a folder in the desktop app from the terminal
    Given the desktop app is running
    When the user runs "hal-c2 app ~/code/api"
    Then the desktop app opens a new thread for "api", adding the project if needed
    But if the desktop app cannot be reached the command fails with an error

  # Dropped: upstream #16676 and #16683 give the Electron app a launcher for the server CLI it
  # bundles, and a Settings action to put it on PATH. The Qt desktop bundles no server; the MC
  # is its own release, run by the operating system's service manager (background-service.feature).
  # Upstream #16676: setup prompts name a t3 that runs on desktop installs
  # Upstream #16683: Settings installs the t3 command
  @dropped @desktop
  Scenario Outline: The desktop app puts its bundled command on the PATH
    Given only the desktop app is installed
    When the user chooses <action> for the command in Settings
    Then <result>

    Examples:
      | action  | result                                                        |
      | Install | the app's command is linked into a folder on the PATH         |
      | Remove  | only the link the app made is removed                         |

  # Dropped with the desktop's bundled command above: upstream #17351 refuses to link it behind
  # another t3 that comes first on the PATH. The hal-c2 command comes from the MC's install.
  # Upstream #17351: the t3 command warns instead of installing behind another t3
  # Upstream #27286: Install is also disabled up front while another t3 blocks it, and Remove stays
  # offered for the app's own shadowed link; dropped with the rest of the bundled command.
  # Upstream #33153: a fresh desktop install sets up t3 on first launch; dropped with the rest of
  # the bundled command.
  @dropped @desktop
  Scenario: The desktop app will not put its command behind another one on the PATH
    Given another "t3" comes earlier on the PATH than the folder the app would link into
    When the user looks at the command in Settings
    Then the settings say which "t3" a new terminal runs
    And Install is refused, naming that command

  # Upstream #31522: an updated AppImage rewrites the command's launcher even with the local environment off.
  # Dropped with the desktop's bundled command above: the hal-c2 command comes from the MC's install.
  @dropped @desktop
  Scenario: Opening the updated desktop app repairs its command with the local environment off
    Given the command's launcher names an AppImage that an update removed, and the local environment is off
    When the user opens the updated desktop app
    Then the launcher names the app that is running

  # Upstream #37903: the install command took a folder or a file that cannot run for another command ahead of its own.
  # Dropped with the legacy install command: a release is one executable that installs its own service.
  @dropped @mc
  Scenario: Only something that runs counts as another command ahead on the PATH
    Given a folder named "hal-c2" comes earlier on the PATH than the installed command
    When the user installs the command
    Then the install does not warn that another command runs instead

  @backlog @mc @priority-low
  Scenario: The background service on macOS needs Full Disk Access for protected folders
    Given the background service runs on macOS without Full Disk Access
    And a project lives in the user's Documents folder
    When an agent works in that project
    Then the agent cannot read the project
    When the user grants Full Disk Access to the hal-c2 executable the service runs
    Then the agent can work in the project

  # Upstream #21592: calendar commands failed with no prompt because the app declared no Calendar use.
  @backlog @mc @priority-low
  Scenario: A command that reads the calendar on macOS asks for Calendar access
    Given the background service runs on macOS
    When an agent runs a command that reads the user's calendar
    Then macOS asks the user to give HAL-C2 Calendar access

  # Upstream #28351: Electron's Linux download ships its files world-writable and the .deb kept
  # those modes, so any local user could replace the app the next person launched.
  @backlog @desktop @priority-high
  Scenario: The desktop's Linux packages install no file another local user can change
    When the desktop app is installed from its Linux package
    Then no installed file or folder of the app can be written by other users or its group

  # Upstream #35854: name the archive when its download fails.
  @backlog @mc @priority-low
  Scenario: A failed installer identifies the missing archive
    When the release archive download fails in a noninteractive install
    Then the error names the archive that could not be downloaded

  # Blocked with the install script above.
  # Upstream #13794: Launching through PATH finds Cursor helpers in the installation.
  @backlog @blocked @mc @plugin-cursor @priority-high
  Scenario: Launching through PATH finds Cursor helpers in the installation
    Given the project contains a namesake of an installed Cursor helper
    When the user starts the installed command through PATH from that project
    Then the MC uses the helper from its installation

  # Blocked with the install script above.
  # Upstream #13794: Updating an installation leaves a customized launcher alone.
  @backlog @blocked @mc @priority-high
  Scenario: Updating an installation leaves a customized launcher alone
    Given the user replaced the installed command with a custom script
    When the user runs the command line update
    Then the custom script remains unchanged

  # Dropped with the desktop's bundled command above: HAL-C2's Ljós desktop does not bundle
  # a Node server CLI AppImage shim or manage a Node compile cache.
  # Upstream #33885: the Electron AppImage t3 shim exported APPIMAGE and pruned versioned v*
  # compile-cache folders so repeated AppImage launches stopped growing the CLI compile cache.
  @dropped @desktop
  Scenario: The Electron AppImage CLI shim skips and prunes per-mount Node compile caches
    Given the Electron desktop AppImage installs a bundled CLI shim
    When the shim launches the bundled Node CLI across AppImage mounts
    Then it skips writing a new per-mount Node compile cache and prunes stale versioned caches
