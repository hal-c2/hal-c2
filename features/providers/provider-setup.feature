# Sources:
#   https://github.com/pingdotgg/t3code/pull/39434
#   https://github.com/pingdotgg/t3code/pull/39427
#   https://github.com/pingdotgg/t3code/pull/37896
#   https://github.com/pingdotgg/t3code/pull/38849
#   https://github.com/pingdotgg/t3code/pull/36392
#   https://github.com/pingdotgg/t3code/pull/36917
#   https://github.com/pingdotgg/t3code/pull/21524
#   https://github.com/pingdotgg/t3code/pull/33974
#   https://github.com/pingdotgg/t3code/pull/33975
#   https://github.com/pingdotgg/t3code/pull/34485
#   https://github.com/pingdotgg/t3code/pull/31186
#   https://github.com/pingdotgg/t3code/pull/27706
#   https://github.com/pingdotgg/t3code/pull/30641
#   https://github.com/pingdotgg/t3code/pull/34309
#   https://github.com/pingdotgg/t3code/pull/24763
#   https://github.com/pingdotgg/t3code/pull/27321
#   https://github.com/pingdotgg/t3code/pull/22941
#   https://github.com/pingdotgg/t3code/pull/25235
#   https://github.com/pingdotgg/t3code/pull/20386
#   https://github.com/pingdotgg/t3code/pull/18110
#   https://github.com/pingdotgg/t3code/pull/20796
#   https://github.com/pingdotgg/t3code/pull/14295
#   https://github.com/pingdotgg/t3code/pull/19580
#   https://github.com/pingdotgg/t3code/pull/21451
#   https://github.com/pingdotgg/t3code/pull/21452
#   https://github.com/pingdotgg/t3code/pull/19157
#   https://github.com/pingdotgg/t3code/pull/19887
#   https://github.com/pingdotgg/t3code/pull/18851
#   https://github.com/pingdotgg/t3code/pull/18425
#   docs/internals/providers.md (setup never as a health-check side effect, update ownership proven by real path)
#   apps/server-ex/lib/hal_c2/provider_auth.ex (provider.auth.start, provider.auth.respond, provider.auth.complete, provider.auth.cancel, provider.auth.logout, provider.auth.subscribe)
#   apps/server-ex/lib/hal_c2/provider_updates.ex (server.updateProvider, versionAdvisory)
#   apps/server/src/provider/providerMaintenance.ts, apps/server/src/provider/providerMaintenanceRunner.ts
#   apps/server/src/provider/providerMaintenanceCommandCoordinator.ts, apps/server/src/provider/providerInstallation.ts
#   apps/server/src/provider/ProviderAuthFlow.ts, apps/server/src/provider/Layers/ProviderAuthService.ts
#   apps/server/src/provider/providerCompatibility.ts (applyProviderCompatibility, latestVersionStatus)
#   apps/server-ex/lib/hal_c2/provider_compatibility.ex (compatibilityAdvisory)
#   apps/web/src/components/settings/providerStatus.ts (getProviderVersionAdvisoryPresentation)
#   apps/web/src/components/settings/ProviderAuthenticationSection.tsx, apps/web/src/components/settings/ProviderAuthTerminal.tsx
#   apps/web/src/components/settings/ProviderSetupSection.tsx
#   apps/mobile/src/features/settings/SettingsProviderAccountsRouteScreen.tsx
#   packages/contracts/src/providerSetup.ts (ProviderAuthState, ProviderInstallState, ProviderSetupError)
#   apps/desktop-qt/src/native/ProviderSettingsController.cpp (the desktop's sign-out and email)
#   packages/contracts/src/rpc.ts (provider.install.start, provider.install.cancel, provider.install.remove, provider.install.subscribe, server.updateProvider)
#   https://github.com/pingdotgg/t3code/pull/15416
#   https://github.com/pingdotgg/t3code/pull/15539
#   https://github.com/pingdotgg/t3code/pull/15501
#   https://github.com/pingdotgg/t3code/pull/22504
#   https://github.com/pingdotgg/t3code/pull/27847
#   https://github.com/pingdotgg/t3code/pull/22044
#   https://github.com/pingdotgg/t3code/pull/27466
#   https://github.com/pingdotgg/t3code/pull/28278
#   https://github.com/pingdotgg/t3code/pull/24655
#   https://github.com/pingdotgg/t3code/pull/27992
#   https://github.com/pingdotgg/t3code/pull/33448
#   https://github.com/pingdotgg/t3code/pull/34885
#   https://github.com/pingdotgg/t3code/pull/35086
#   https://github.com/pingdotgg/t3code/pull/32340
#   https://github.com/pingdotgg/t3code/pull/36229
#   https://github.com/pingdotgg/t3code/pull/24338
#   https://github.com/pingdotgg/t3code/pull/33275
#   https://github.com/hal-c2/hal-c2/issues/3412 (an ACP call outside a thread said nothing of why its agent died)
#   https://github.com/hal-c2/hal-c2/issues/3460 (ACP sign-in, the Antigravity model refresh and a failed thread launch said nothing of why the agent died)

@mc
Feature: Provider setup, updates and sign-in
  Every provider plugin goes through the same setup: find or install its runtime, keep
  it current through whatever installed it, and sign in when the provider supports
  signing in from HAL-C2. Checking a provider never installs or signs in anything.

  Background:
    Given a connected environment with the project "shop"

  Scenario: Checking provider status never installs or signs in anything
    Given Grok is enabled but not signed in
    When the MC checks its providers in the background
    Then no sign-in or installation is started

  # Upstream #18851: disabled providers skip periodic health checks; manual refresh and enabling still check them.
  Scenario: A disabled provider is not checked on a schedule
    Given Grok is disabled and a client is watching provider status
    When the periodic provider check runs
    Then Grok is not checked and no status is sent for it
    When the user refreshes providers
    Then Grok is checked
    When the user enables Grok
    Then Grok is checked at once and on the schedule after that

  Scenario: An update is run by the installer that owns the provider
    Given Codex was installed with Homebrew and is outdated
    When the user updates Codex
    Then Codex is updated through Homebrew

  Scenario: Only npm installs can install a chosen version
    Given Codex was installed with Homebrew and is outdated
    When the user installs Codex "0.1.5"
    Then the user is told this installation cannot install "v0.1.5"

  # Neither server invents a command for an installation it cannot prove it owns
  # (provider_updates.ex update_command/2, providerMaintenance.ts manual-only);
  # settings/updates.feature covers the refusal when the user updates anyway.
  # Upstream #22504: a Codex at a path no installer claims shows manual guidance, no update button.
  Scenario: A provider no installer owns is not offered an update
    Given Claude was installed in a way the MC cannot identify
    When the user opens Claude's update details
    Then no update command is offered for Claude

  # Upstream #18110: a provider that is behind with no update command says which version is
  # out and asks the user to update the executable it names with whatever installed it.
  @backlog @desktop
  Scenario: A provider behind with no update command says how to update it
    Given Codex's executable is a package inside a project's node_modules
    And a newer Codex is out
    When the user looks at Codex's update details
    Then the user is told the newer version is out
    And the user is told to update the executable at that path with the app or tool that installed it

  # Ownership is proven from where the executable really lives, never from a name
  # (apps/server/src/provider/providerMaintenance.ts resolvePackageManagedProviderMaintenance).
  # Upstream #19887: Vite+ provider installs get update prompts, Windows included.
  @mc
  Scenario Outline: A package manager that proves it owns the executable updates it
    Given Codex's executable lives in <location>
    When the user opens Codex's update details
    Then the update command runs <updater> to install the latest Codex

    Examples:
      | location                         | updater                                   |
      | a Vite+ global install           | Vite+ against that global install         |
      | a Bun global install             | Bun against that global install           |
      | a pnpm global install            | pnpm against that global install          |
      | an npm global prefix             | npm against that same prefix              |

  # Upstream #14295: pnpm global updates install the advertised version rather than "latest".
  @priority-low
  Scenario: A pnpm global update installs the version it advertised
    Given Codex's executable lives in a pnpm global install
    And Codex "0.2.0" is advertised as the latest version
    When the user updates Codex
    Then pnpm is asked to install Codex "0.2.0" and not "latest"
    And the copyable update command names "0.2.0" too

  # Upstream #20796: on pnpm 10.4 or newer a pnpm global update allows the provider package's
  # install script, which pnpm otherwise skips silently.
  @priority-low
  Scenario: A pnpm global update lets the provider finish installing
    Given OpenCode was installed as a pnpm global package with pnpm 10.4 or newer
    When the user updates OpenCode
    Then OpenCode's install script runs as part of the update
    And OpenCode is usable afterwards

  @mc @priority-low
  Scenario: A package inside a project folder is not a global install
    Given Codex's executable is a package inside a project's node_modules
    When the user opens Codex's update details
    Then no update command is offered for Codex

  @mc @priority-low
  Scenario: A Node installed by Homebrew still updates its global packages through npm
    Given Codex was installed with npm into a Node that Homebrew installed
    When the user opens Codex's update details
    Then the update command runs npm and not Homebrew

  @mc @priority-low
  Scenario: A Homebrew keg outside the Homebrew that would run the upgrade is not updated by it
    Given Codex's executable sits in a Homebrew keg under a different prefix than the brew on the path
    When the user opens Codex's update details
    Then no update command is offered for Codex

  @mc @priority-low
  Scenario: A version manager's shim is never updated through Homebrew
    Given Codex's executable is a shim that resolves into Homebrew's mise
    When the user opens Codex's update details
    Then no update command is offered for Codex

  # Upstream #19157: a provider launcher mise owns in a native install location gets mise's update, not the native updater.
  Scenario: A mise launcher in a native install location is updated through mise
    Given Claude's launcher sits in its native install location but is owned by mise
    When an update for Claude is available
    Then the update is offered through mise
    And the native updater is not run

  # Upstream #27466: a claude on the path that is a mise command wrapper ran Claude's own updater,
  # which declined to update a package-managed install and still reported success.
  @priority-low
  Scenario: A provider behind a mise command wrapper is not updated by its own updater
    Given Claude's executable on the path is a mise command wrapper for a pinned version
    When the user opens Claude's update details
    Then no update command is offered for Claude

  # Upstream #21524: mise is checked first; a provider mise installs as "latest" updates with mise's upgrade,
  # however it is reached, and a pinned one stays manual. Narrows the scenario above to pinned wrappers.
  Scenario Outline: A provider mise installed is updated through mise when mise tracks its latest version
    Given Claude was installed by mise <how> and is reached through <path>
    When the user opens Claude's update details
    Then <outcome>

    Examples:
      | how                 | path                      | outcome                                                        |
      | as "latest"         | a mise shim               | the update runs "mise upgrade claude" to mise's latest version |
      | as "latest"         | a mise command wrapper    | the update runs "mise upgrade claude" to mise's latest version |
      | pinned to a version | a mise shim               | no update command is offered for Claude                        |
      | as "latest"         | a "mise x" wrapper script | no update command is offered for Claude                        |

  # Upstream #28278: OpenCode's own upgrade asked "Install anyways?" and waited forever, or failed,
  # for installs it could not identify, so the update spun until it timed out.
  @plugin-opencode
  Scenario Outline: OpenCode's own upgrade is offered only where OpenCode's installer put it
    Given OpenCode's executable is <location>
    When the user opens OpenCode's update details
    Then <offer>

    Examples:
      | location                                      | offer                                                |
      | in OpenCode's own install folder              | the update command runs OpenCode's own upgrade       |
      | a launcher script no installer claims         | no update command is offered for OpenCode            |
      | a distribution package the MC cannot identify | no update command is offered for OpenCode            |

  @mc
  Scenario: A provider's own updater targets the home that instance uses
    Given Codex was installed by its own installer
    And this Codex instance uses its own provider home
    When the user updates Codex
    Then Codex's updater runs against that home and not the default one

  @mc @priority-low
  Scenario: The update command is copyable as written
    Given Codex's executable path contains spaces
    When the user opens Codex's update details
    Then the update command quotes that path so it can be pasted into a shell

  @mc @priority-low
  Scenario: The installer's own answer decides whether a newer Homebrew version exists
    Given Codex was installed with Homebrew
    And npm already has a release that Homebrew has not published yet
    When the MC checks provider versions
    Then Codex is compared against the version Homebrew would install

  # Upstream #22941: a Chocolatey Claude was compared with npm and offered Update now, which
  # installed a second, native copy and left the Chocolatey one behind.
  @mc @plugin-claude @priority-low
  Scenario Outline: A Chocolatey Claude on Windows is compared against Chocolatey and updated by hand
    Given Claude was installed with Chocolatey on Windows
    And Chocolatey <offers>
    When the user opens Claude's update details
    Then <outcome>
    And the user is not offered to update Claude now

    Examples:
      | offers                                    | outcome                                                            |
      | a newer Claude than the installed one     | the user can copy "choco upgrade claude-code"                      |
      | a newer four-part release of the installed version | the user can copy "choco upgrade claude-code"             |
      | the installed version, though npm has a newer one | Claude shows no update                                     |
      | no answer to the version lookup           | Claude's latest version is unknown and npm is not asked             |

  # Upstream #21451: refreshing a provider reused cached Homebrew metadata; an explicit refresh now
  # rereads it, background checks keep the cache.
  @priority-low
  Scenario: Refreshing a provider rereads what its installer knows
    Given Codex was installed with Homebrew and upgraded outside HAL-C2
    When the user refreshes Codex's status
    Then the installed and latest versions are read anew from Homebrew
    And background checks keep using the cached answer

  @mc @priority-low
  Scenario: A Homebrew install whose latest version cannot be read shows no update
    Given Codex was installed with Homebrew
    And Homebrew does not answer within ten seconds
    When the MC checks provider versions
    Then Codex's update status is unknown

  # Upstream #19580: a pnpm install was offered the registry's newest version even when pnpm
  # would not install it; the offer now follows pnpm's own answer.
  @priority-low
  Scenario: A pnpm install is compared against the version pnpm will install
    Given Codex was installed globally with pnpm
    And the registry's newest Codex is one pnpm will not install yet
    When the MC checks Codex for updates
    Then only a version pnpm will install is offered

  # Upstream #20386: a Homebrew cask without a version is not offered an update.
  @priority-low
  Scenario: A Homebrew cask with no version of its own shows no update
    Given Pi was installed from a Homebrew cask whose version is "latest"
    When the MC checks provider versions
    Then Pi's update status is unknown
    And no update to a version called "latest" is offered

  @priority-low
  Scenario: Latest versions are looked up at most once an hour per package
    Given Codex was installed with npm
    When the MC checks provider versions twice within an hour
    Then the registry is asked for the latest Codex version once

  @priority-low
  Scenario: A registry that does not answer leaves the update status unknown
    Given Codex was installed with npm
    And the package registry does not answer within four seconds
    When the MC checks provider versions
    Then Codex's update status is unknown, with no message for the user

  # Upstream #22044: the four-second deadline ended when headers arrived, not when the body did.
  @priority-low
  Scenario: A registry that stalls after it starts answering still ends the lookup at four seconds
    Given Codex was installed with npm
    And the package registry answers at once but stops sending before the version arrives
    When the MC checks provider versions
    Then after four seconds Codex's update status is unknown

  # Upstream #27847: provider version checks went straight to the public npm registry. When
  # npm cannot say, upstream logs it and leaves the status unknown, with no message.
  @priority-high
  Scenario Outline: Provider version checks go through the npm setup on the machine
    Given Codex was installed with npm
    And <setup>
    When the MC checks provider versions
    Then <outcome>

    Examples:
      | setup                                                     | outcome                                                                    |
      | npm on the MC's path is configured for a company registry | the latest version comes from the company registry                         |
      | npm on the MC's path fails to look the version up         | Codex's update status is unknown and the public registry is not asked      |
      | npm is not installed on the machine                       | the latest version comes from the public npm registry                      |

  # Upstream #27321: a provider whose settings put a version manager's Node on its PATH failed to
  # update with "npm: NotFound", because the update ran with the server's PATH.
  @mc
  Scenario: A provider update runs with the PATH the provider's settings give it
    Given Codex was installed with npm into a Node that only Codex's environment puts on the PATH
    When the user updates Codex
    Then the update finds npm on Codex's PATH and installs the latest Codex

  @mc @priority-low
  Scenario Outline: A provider that cannot be updated yet is not checked against the registry
    Given Codex is <state>
    When the MC checks provider versions
    Then no latest version is looked up for Codex

    Examples:
      | state                            |
      | disabled                         |
      | not installed                    |
      | installed but reports no version |

  # Codex here is on the Codex CLI's own login, its default. HAL-C2 signs in only a Codex
  # whose ChatGPT account it connects (codex.feature "Codex connects a ChatGPT account from HAL-C2").
  # Upstream #18425: providers whose CLI owns setup declare they cannot be installed or signed in from the app.
  Scenario: Only providers that support it sign in from HAL-C2
    When the user tries to sign in to Codex from HAL-C2
    Then the user is told this provider does not sign in here

  # ProviderAuthFlow.ts (upstream beaeeff) keeps a running sign-in private to the client
  # that started it; every client sees its progress, only that one sees where to sign in.
  Scenario: Every client of the MC sees a sign-in's progress
    Given two clients are connected to the MC
    When the user starts signing in to an ACP agent on one client
    Then the other client shows the same sign-in in progress
    And both clients see it finish when the client that started it completes it

  Scenario: Only one sign-in runs per provider instance
    Given a sign-in is in progress for an ACP agent
    When the user starts another sign-in for the same instance
    Then the running sign-in is kept

  Scenario: A pasted return address is refused by providers that do not use one
    Given a sign-in is in progress for an ACP agent
    When the user pastes a return address
    Then the user is told this provider does not accept a pasted redirect URL

  Scenario: Sign-in errors never show sign-in codes or addresses
    When a sign-in fails
    Then the error shown to the user contains no sign-in code or return address

  Scenario: Another client sees that a sign-in is running but not its address or code
    Given the user started a sign-in for an ACP agent on one client
    When another client looks at that provider
    Then it shows "Sign-in is in progress in another client."
    And it shows no sign-in address or interaction

  @priority-high
  Scenario: Only the client that started a sign-in can answer or cancel it
    Given the user started a sign-in for an ACP agent on one client
    When another client answers or cancels that sign-in
    Then the user is told "This sign-in is no longer active in this client."
    And the sign-in keeps running

  Scenario: A sign-in that expired cannot be answered
    Given a sign-in for an ACP agent expired after five minutes
    When the user answers the expired sign-in
    Then the user is told "This sign-in is no longer active in this client."

  Scenario: A sign-in method the provider does not offer is refused
    When the user starts a sign-in with a method the provider did not advertise
    Then the user is told "The provider did not advertise this sign-in method."

  Scenario Outline: A sign-in tells the user where it is
    Given the user started a sign-in for an ACP agent
    When <event>
    Then the sign-in shows "<message>"

    Examples:
      | event                                          | message                         |
      | the provider has been asked to start           | Starting sign-in.               |
      | the provider waits for the user to finish      | Complete sign-in to continue.   |
      | the provider is checking the finished sign-in  | Checking provider sign-in.      |
      | the user cancels the sign-in                   | Sign-in cancelled.              |
      | the sign-in fails for no known reason          | Sign-in failed. Start again.    |
      | five minutes pass with no answer from the user | Sign-in expired. Start again.   |

  Scenario: Signing out says whether it worked
    Given the user is signed in to an ACP agent
    When the user signs out and it succeeds
    Then the provider shows "Signed out."
    When the user signs out and it fails
    Then the provider shows "Could not sign out. Try again."

  Scenario: Sign-in methods already known stay listed when a refresh fails
    Given an ACP agent's sign-in methods were listed
    When the MC cannot refresh them
    Then the earlier methods stay listed
    And the user is told why they could not be refreshed

  # hal-c2#3412: an agent that dies listing them says how it ended and what it printed.
  Scenario: Sign-in methods an agent dies while listing say why
    Given an ACP agent's sign-in methods were listed
    When the agent dies printing a key as the MC refreshes them
    Then the earlier methods stay listed
    And the user is told the agent exited with code 3 and printed "panic: refused key [redacted]"

  # hal-c2#3460: an agent that dies as the user signs in says how it ended and what it printed,
  # its keys redacted.
  Scenario Outline: A sign-in an agent dies during says why
    Given an ACP agent's sign-in methods were listed
    When the user signs in and the agent dies printing a key when it is sent "<method>"
    Then the sign-in fails saying "<failure>" and the agent printed "panic: refused key [redacted]"

    Examples:
      | method       | failure                                                                                  |
      | initialize   | Could not initialize the selected ACP agent. Grok process exited with code 3.            |
      | authenticate | The ACP agent could not complete sign-in. Grok process exited with code 3.               |
      | session/new  | The provider could not create a session after sign-in. Grok process exited with code 3.  |

  # hal-c2#3460: a sign-in link or device code the agent printed is for the sign-in
  # interaction only, so a failure leaves out everything it printed.
  Scenario: A sign-in an agent dies during after printing its sign-in code keeps it out
    Given an ACP agent's sign-in methods were listed
    When the user signs in and the agent dies after printing a sign-in code
    Then the sign-in shows "The ACP agent could not complete sign-in. Grok process exited with code 3."

  Scenario: A sign-in cannot start while the provider is signing out
    Given the provider is signing out
    When the user starts a sign-in
    Then the user is told "Provider setup is already in progress."

  Scenario: A second client cannot start a sign-in while another client's runs
    Given the user started a sign-in for an ACP agent on one client
    When another client starts a sign-in for the same instance
    Then the user is told "Provider setup is already in progress."
    And the first sign-in keeps running

  @mc
  Scenario: Instances that share a login are told when it changed
    Given two instances of a provider share one login
    When the login of one of them changes
    Then the other instance shows "This provider's shared sign-in changed."
    And its running sessions stop

  Scenario: A provider update waits for another update to finish
    Given a Claude update is running
    When the user updates Codex
    Then Codex's update waits for the Claude update to finish

  # Upstream #24763: an update of a provider already on the latest version still ran its installer.
  Scenario: Updating a provider already on its latest version does not run the installer
    Given a fresh check finds Claude installed at its latest version
    When the user updates Claude
    Then the update finishes with "Already up to date."
    And Claude's installer is not run

  # Upstream #24763: the version an update is checked against is the one the installer would fetch,
  # not the hour's cached read of it.
  Scenario: An update to a latest release that turned broken since the cached read is refused
    Given a read within the hour found Claude behind a supported latest version
    And the latest version has since been marked broken for this HAL-C2 release
    When the user updates Claude
    Then the update fails saying Claude's latest version is incompatible with this HAL-C2 release
    And Claude's installer is not run

  # Upstream #27992: an older provider list could be published after the update's final state,
  # and open clients stayed on "Updating Claude" until reloaded.
  @backlog-desktop @backlog-mobile @mc @shared
  Scenario: Open clients see an update's final state
    Given a client is open on Settings while Claude updates
    When the update finishes without changing Claude's version
    Then the client stops showing Claude as updating
    And it shows what a client opened afterwards shows

  Scenario: An update that leaves the provider outdated is reported as unchanged
    When an update finishes but the provider still reports the old version
    Then the user is told the provider is still outdated

  Scenario: An update fails if the provider moved since it was checked
    Given Codex was reinstalled somewhere else after the last check
    When the user updates Codex
    Then the update fails asking the user to refresh and try again

  Scenario: An update that runs too long is stopped
    Given Codex is behind the latest version
    And its update command does not finish within 30 minutes
    When the user updates Codex
    Then the update fails as timed out

  Scenario: A failed update command reports its exit code and output
    Given Codex is behind the latest version
    And its update command exits with code 1 and prints an error
    When the user updates Codex
    Then the update fails naming exit code 1
    And the update's result carries the command's error output

  @priority-low
  Scenario: An update's output is capped
    Given Codex is behind the latest version
    And its update command prints far more than ten thousand characters
    When the user updates Codex
    Then the update's result carries only the first ten thousand characters of that output

  Scenario: An update to a version that is no longer recommended is refused
    Given the user asked to install the recommended "0.1.5" of Codex
    And "0.1.5" stopped being the recommended version before the update ran
    When the update starts
    Then the update fails telling the user to refresh provider settings
    And no update command is run

  Scenario Outline: An update to a latest release that turned incompatible is refused when it runs
    Given Codex is behind the latest version
    And that latest release was marked <status> for this HAL-C2 release after the last check
    When the user updates Codex
    Then the update fails saying the latest version is incompatible with this HAL-C2 release
    And no update command is run

    Examples:
      | status      |
      | unsupported |
      | broken      |

  Scenario: An update that cannot be verified is reported as unchanged
    Given Codex is behind the latest version
    And its update command succeeds but the provider's version cannot be read afterwards
    When the user updates Codex
    Then the user is told the update finished but the version could not be verified

  Scenario: A second update for the same provider is refused while one runs
    Given a Codex update is running
    When the user updates Codex again
    Then the second update is refused saying an update is already running for that provider

  # Upstream #25235: accounts with their own Codex homes share one standalone Codex, which failed to
  # find its install when updated with an account's home.
  @backlog @mc @plugin-codex @priority-low
  Scenario: A standalone Codex shared by accounts with their own homes updates from its own install
    Given two Codex accounts with their own Codex homes run one standalone Codex
    And Codex is behind the latest version
    When the user updates Codex
    Then Codex is updated where it is installed
    And both accounts keep their own homes and sign-ins

  Scenario Outline: A provider version outside the supported range is flagged
    Given the installed provider version is <status> for this HAL-C2 release
    When the user opens the provider list
    Then the provider shows "<title>"

    Examples:
      | status              | title                 |
      | of limited support  | Limited support       |
      | unsupported         | Unsupported version   |
      | known to be broken  | Known broken version  |

  # Upstream #39427: only Codex and Antigravity refused a version marked broken; for the others it was a banner.
  @backlog
  Scenario Outline: No provider starts a session on a version known to be broken
    Given the installed <provider> is a version marked broken for this HAL-C2 release
    When the user sends a message on <provider>
    Then the turn fails naming the version and the range to update to, and no session is started
    When the user updates <provider> to a supported version and sends the message again
    Then the turn runs without waiting for the next scheduled check

    Examples:
      | provider |
      | Claude   |
      | Cursor   |
      | Grok     |
      | OpenCode |
      | Pi       |

  # Upstream #39434: OpenCode and Pi compared against a minimum of their own that disagreed with the policy.
  @backlog
  Scenario Outline: The oldest version of a provider that may run comes from the compatibility policy alone
    Given a newer compatibility policy marks the installed <provider> as broken
    When the MC checks <provider>, starts a session on it and has it write a title
    Then all three refuse it with the same message, naming the range that policy recommends
    And a prerelease or build of a version is judged as that version

    Examples:
      | provider |
      | OpenCode |
      | Pi       |

  Scenario: No update is offered when the latest release is itself incompatible
    Given Codex is behind the latest release
    And that latest release is known to be broken with this HAL-C2 release
    When the user opens the provider list
    Then Codex is not offered an update to that release

  # Upstream #21452: Homebrew reporting the same incompatible release as installed and latest left
  # no recovery; the provider now shows the Homebrew commands to run.
  @backlog @priority-low
  Scenario: A Homebrew install stuck on an incompatible release says how to get past it
    Given Codex was installed with Homebrew
    And Homebrew reports the installed Codex and its latest Codex as the same unsupported release
    When the user opens the provider list
    Then Codex shows the Homebrew commands to refresh and upgrade it on the environment's machine
    And the hint goes once a compatible latest release is found

  # Antigravity is the one provider whose runtime the MC installs itself
  # (apps/server/src/provider/AntigravityInstallation.ts, installation.ex).
  @plugin-antigravity
  Scenario: A managed runtime reports install progress to every client
    Given Antigravity is enabled on that environment
    And two clients are connected to the MC
    When the user installs a managed provider runtime on one client
    Then both clients show the download progress

  @plugin-antigravity
  Scenario: A managed installation can be cancelled
    Given Antigravity is enabled on that environment
    And a managed provider runtime is downloading
    When the user cancels the installation
    Then the download stops and the previous runtime is unchanged

  # Upstream #24655: a second Install pressed before the first had started got the first one's
  # answer, so it looked started while nothing installed, and showed the first one's error.
  # Client-only: it is about whose answer a client shows. An MC has one Antigravity runtime for
  # all its instances and installs it once, so the feature's @mc keeps @backlog-mc.
  @backlog-mc @backlog-desktop @backlog-mobile @shared @plugin-antigravity
  Scenario: Installing two provider instances at once starts both
    Given the Antigravity instances "work" and "personal" are not installed
    When the user installs "work" and then "personal" before "work" has started
    Then both installations start
    And an error installing "work" shows only on "work"

  @plugin-antigravity
  Scenario: A managed runtime can be removed and installed again
    Given Antigravity is enabled on that environment
    And a managed provider runtime is installed and not in use
    When the user removes it
    Then the provider shows that it is not installed
    When the user installs it again
    Then the provider is installed

  # Upstream #37896: a runtime that did not start in time was reported as a disk problem or as one to reinstall.
  @plugin-antigravity @plugin-codex @shared @backlog @priority-low
  Scenario Outline: A managed runtime that does not start in time says so
    Given <provider> is <step>
    When the runtime has not answered its check after 90 seconds
    Then the user is told that verifying <provider>'s runtime timed out, and to look in the environment's logs
    And the user is not told to check disk space or to reinstall
    And the runtime that worked before stays in use

    Examples:
      | provider    | step                                   |
      | Antigravity | being installed                        |
      | Antigravity | being switched to a stored release     |
      | Codex       | being updated                          |
      | Codex       | having its installed runtime checked   |

  @backlog @mobile
  Scenario: The mobile app lists providers that can sign in from HAL-C2
    When the user opens provider accounts on the mobile app
    Then only providers with in-app sign-in are listed, per device

  @mobile @backlog-mobile
  Scenario: Answering a terminal sign-in from the mobile app
    Given a terminal sign-in for an ACP agent is waiting for input
    When the user sends a response from the mobile app
    Then the response reaches the sign-in terminal on the MC

  @desktop @mobile @backlog-mobile
  Scenario: Signing out asks for confirmation and keeps history
    Given the user is signed in to an ACP agent
    When the user signs out and confirms
    Then running threads sharing that sign-in stop
    And thread history is kept

  @desktop @mobile @backlog-mobile @backlog-mc @priority-low @backlog-desktop
  Scenario: The signed-in email is hidden until the user reveals it
    Given a provider is signed in as "me@example.com"
    When the user opens the provider
    Then the account is shown as signed in with the email hidden
    When the user reveals the email
    Then "me@example.com" is shown

  # Upstream #15416: a provider no package manager is proven for falls back to its own updater
  Scenario: A provider installed by its own installer is updated by its own updater
    Given a provider whose package manager cannot be proven
    When the user updates it
    Then the MC runs the provider's own update command
    And a version check afterwards reports an updater that exited without updating

  # Upstream #15539: the copied update command matches the installed CLI
  @backlog @shared
  Scenario: The copied update command matches how the MC was installed
    Given the MC runs from a global package install
    When the user copies the update command
    Then the command updates that installation rather than starting a cached copy
    And an install it cannot identify copies a relaunch command saying that it does not update the installed MC

  # What a client chooses that command by.
  @mc
  Scenario Outline: The MC says how it was installed
    Given the MC was started from <place>
    When a client asks the MC for its configuration
    Then the MC says its installation is "<kind>"

    Examples:
      | place                                | kind     |
      | where the release installer puts it  | release  |
      | a release that was put anywhere else | unknown  |
      | a source checkout                    | checkout |

  # Upstream #15501: both update icons open the version details
  @backlog @shared @priority-low
  Scenario: Wherever a provider offers an update, its version details open
    Given a provider with an update available
    When the user selects the update offer in either place it shows
    Then the version details open, with copy and update as separate actions
    And a read-only connection can read and copy but not update

  # Upstream #33448: checking a provider's status made mise download tools, and a failed
  # "--version" still published a version.
  @mc
  Scenario: Checking a provider's status installs nothing and reports no version it could not read
    Given the provider's CLI is run through mise
    When the MC checks the provider's status
    Then mise downloads nothing
    And when the CLI's version check fails the provider shows no version
  # Upstream #33974: an update command that read its input waited until it timed out.
  @mc
  Scenario: A provider update that asks for input fails at once
    Given a provider's update command stops to read an answer
    When the user updates the provider
    Then the update fails with the command's own message
    And it does not wait until it times out

  # Upstream #33975: an update cut off when its client went away stayed running for good.
  @backlog @mc
  Scenario: A provider update cut off before it finished ends as failed
    Given the user started a provider update
    When the client that asked for it disconnects before it finishes
    Then the update ends as failed with "Update stopped before it finished."

  # Upstream #38849: two servers updated one CLI at the same moment, and one found it missing.
  @mc @backlog
  Scenario: Two MCs on one machine do not update the same provider CLI at once
    Given two MCs on one machine run the same Grok CLI, which has an update
    When a client updates Grok on both MCs within a second
    Then the second update waits until the first has finished
    And both end well, the second reporting that Grok is already up to date
  # Upstream #34485: applying provider settings returned a cached failed sign-in snapshot when the provider's own fields were unchanged.
  @mc
  Scenario: Applying settings rechecks a provider whose previous sign-in failed
    Given a provider's last probe reported a sign-in failure
    And the user signs in externally without changing the provider's saved settings
    When settings are applied
    Then the MC re-probes that provider instead of reusing the failed sign-in snapshot

  # Upstream #31186: provider turns and text generation started while a one-click provider update was still installing.
  @mc
  Scenario: Provider launches and text generation wait for an in-progress provider update
    Given a one-click update is currently installing for a provider
    When a thread launch or text generation request targets that provider
    Then it waits for the update to finish before starting the provider process

  # Upstream #27706: a provider CLI installed in the read-only Nix store offered an update that could never modify it.
  @mc
  Scenario: A provider installed in the Nix store does not offer an in-app update
    Given a provider CLI binary resides in the read-only Nix store
    When HAL-C2 checks for updates to that provider
    Then it does not offer an in-app update action that would fail on the read-only store

  # Upstream #30641: bun-global installs advertised versions newer than bun's minimumReleaseAge that bun would refuse to install.
  @backlog @mc @priority-low
  Scenario: A provider installed via bun global only offers versions bun will install
    Given a provider CLI is installed with bun global and bun has a minimum release age configured
    When HAL-C2 checks for newer versions
    Then it ignores versions too new for bun's minimum release age

  # Upstream #34309: the npm latest-version cache returned one registry's version for another lookup environment.
  @backlog @mc @priority-low
  Scenario: npm version checks isolate caches by lookup environment and registry
    Given two provider lookups use different npm registries or lookup environments for the same package
    When HAL-C2 checks the latest version for each
    Then one lookup does not reuse the cached version from the other environment
  # Upstream #34885: a single transient non-auth periodic status failure replaced a Ready snapshot
  # for a full 5-minute interval; periodic checks now defer one failure and recheck after 30 seconds.
  @mc @priority-high
  Scenario: One transient periodic status check failure does not mark a ready provider unavailable
    Given an enabled provider is ready
    When a periodic status check returns a non-authentication error
    Then the provider stays marked ready and schedules a recheck in 30 seconds
    And only if the recheck also fails does the provider become unavailable
    But an unauthenticated result still updates the provider status immediately

  # Upstream #35086: Vite+ system_first shims checked XDG config before VP_HOME, so updates could
  # follow PATH to a different install than the shim actually ran.
  @backlog @mc @priority-low
  Scenario: Vite+ system_first shims honour VP_HOME when resolving which install to update
    Given a provider CLI is invoked through a Vite+ shim with VP_HOME set
    When HAL-C2 resolves which installation owns the binary
    Then it reads the Vite+ configuration under VP_HOME and only falls back to XDG config when VP_HOME is unset
    And updates target the installation the shim actually runs

  # Upstream #36392: provider sign-in opens only HTTP and HTTPS addresses.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Provider sign-in opens only HTTP and HTTPS addresses
    Given an environment supplies a sign-in address with a script scheme
    When the user tries to open it
    Then the client refuses the address without executing it

  # Upstream #36917: recognize Windows Volta provider installs.
  @mc @shared @backlog-desktop @backlog-mobile @backlog-tui @priority-low
  Scenario: Windows provider updates recognize Volta command scripts
    Given Volta installed a provider on Windows with a generated command script and matching package
    When a new version is available
    Then the user can update the provider in the app

  # Upstream #32340: provider CLI update checks for Vite+-installed npm packages ignored npm's
  # min-release-age and before policies and offered releases too new for the policy.
  @backlog @mc @priority-low
  Scenario: Vite+ provider updates respect npm release-age policies
    Given a provider CLI is managed through Vite+ with an npm min-release-age or before policy configured
    When the MC checks for provider updates
    Then releases newer than the configured release-age policy are not offered for update

  # Upstream #36229: agent CLIs installed via MacPorts under /opt/local were treated as
  # self-updating or npm-updatable instead of manual package-manager installs.
  @mc @priority-low
  Scenario: MacPorts-owned agent CLIs are marked manual-only instead of auto-updating
    Given an agent CLI binary is owned by MacPorts under "/opt/local"
    When the MC checks how to update that provider
    Then it does not run npm or the CLI's built-in updater
    And it reports the install as managed by MacPorts with "sudo port upgrade"

  # Upstream #24338: after a provider update finished as failed or unchanged, the stale message stayed on the provider row even after refreshing showed the provider was up to date.
  @mc
  Scenario: Refreshing providers clears a stale update failure once the provider is current
    Given a provider's previous update ended as failed or unchanged
    And the provider is then updated outside HAL-C2 to the latest version
    When the user refreshes providers
    Then the stale update error or unchanged notice clears from the provider row

  # Upstream #33275: provider readiness probes had hardcoded timeouts that could not be overridden per provider on slow machines.
  @mc
  Scenario: Provider readiness probes honor valid per-provider timeout overrides
    Given a valid per-provider readiness timeout override is configured
    When the MC runs that provider's readiness probe and nested discovery checks
    Then the probe uses the configured override instead of the default deadline
    And unset, non-positive, fractional or overflowing override values fall back to the default timeout
