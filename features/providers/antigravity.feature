# Sources:
#   https://github.com/pingdotgg/t3code/pull/32182
#   https://github.com/pingdotgg/t3code/pull/19659
#   https://github.com/pingdotgg/t3code/pull/32446
#   https://github.com/pingdotgg/t3code/pull/19660
#   https://github.com/pingdotgg/t3code/pull/32503
#   https://github.com/pingdotgg/t3code/pull/25211
#   https://github.com/pingdotgg/t3code/pull/33143
#   https://github.com/pingdotgg/t3code/pull/29057
#   https://github.com/pingdotgg/t3code/pull/34486
#   https://github.com/pingdotgg/t3code/pull/25292
#   https://github.com/pingdotgg/t3code/pull/26929
#   https://github.com/pingdotgg/t3code/pull/26928
#   https://github.com/pingdotgg/t3code/pull/26910
#   https://github.com/pingdotgg/t3code/pull/26876
#   https://github.com/pingdotgg/t3code/pull/27153
#   https://github.com/pingdotgg/t3code/pull/24939
#   https://github.com/pingdotgg/t3code/pull/25435
#   https://github.com/pingdotgg/t3code/pull/23746
#   https://github.com/pingdotgg/t3code/pull/24652
#   https://github.com/pingdotgg/t3code/pull/21358
#   https://github.com/pingdotgg/t3code/pull/19796
#   https://github.com/pingdotgg/t3code/pull/15629
#   https://github.com/pingdotgg/t3code/pull/20980
#   https://github.com/pingdotgg/t3code/pull/20551
#   https://github.com/pingdotgg/t3code/pull/18623
#   https://github.com/pingdotgg/t3code/pull/18472
#   https://github.com/pingdotgg/t3code/pull/15746
#   https://github.com/pingdotgg/t3code/pull/7079
#   https://github.com/pingdotgg/t3code/pull/13339
#   https://github.com/pingdotgg/t3code/pull/13388 (Stop ends a command left running after its turn)
#   https://github.com/pingdotgg/t3code/pull/13328
#   https://github.com/pingdotgg/t3code/pull/13389 (the runtime's temp root beside the instance profile)
#   https://github.com/pingdotgg/t3code/pull/2829
#   https://github.com/pingdotgg/t3code/pull/9514 (the sign-in link on stderr)
#   https://github.com/pingdotgg/t3code/pull/22019
#   docs/user/antigravity.md
#   docs/internals/providers.md (isolated profiles, installer leases, sign-in owned by the initiating session, reject revert before touching files)
#   apps/server/src/provider/Layers/AntigravityProvider.ts, apps/server/src/provider/AntigravityAuth.ts
#   apps/server/src/provider/antigravityAuthSupport.ts (the sign-in link on stderr from 1.1.1, stdout before), apps/server/src/provider/antigravityCallback.ts
#   apps/server/src/provider/AntigravityInstallation.ts, apps/server/src/provider/antigravityRelease.ts
#   apps/server/src/provider/acp/AntigravityAcpSupport.ts, apps/server/src/provider/acp/AntigravityProtocol.ts
#   apps/server/src/provider/acp/AntigravityClientFiles.ts, apps/server/src/provider/acp/AntigravitySessionFiles.ts
#   apps/server/src/provider/Drivers/AntigravityDriver.ts, apps/server/src/provider/Drivers/AntigravitySkills.ts
#   apps/server/src/provider/acp/AcpSessionRuntime.ts (a stopped turn Antigravity never confirms)
#   apps/server/src/orchestration-v2/Adapters/AntigravityAdapterV2.ts (open execute tools complete with the turn)
#   apps/server-ex/lib/hal_c2/acp/thread_runtime.ex (open items close with the turn)
#   apps/web/src/components/settings/ProviderSetupSection.tsx
#   packages/contracts/src/rpc.ts (provider.install.start, provider.install.cancel, provider.install.remove, provider.install.subscribe, provider.auth.complete)
#   packages/contracts/src/providerSetup.ts (ProviderInstallState)
#   https://github.com/pingdotgg/t3code/pull/22217
#   https://github.com/pingdotgg/t3code/pull/26184
#   https://github.com/pingdotgg/t3code/pull/27651
#   https://github.com/pingdotgg/t3code/pull/27759
#   https://github.com/pingdotgg/t3code/pull/28629
#   https://github.com/pingdotgg/t3code/pull/30189
#   https://github.com/pingdotgg/t3code/pull/31158
#   https://github.com/pingdotgg/t3code/pull/30377
#   https://github.com/pingdotgg/t3code/pull/29594
#   https://github.com/pingdotgg/t3code/pull/30079
#   https://github.com/pingdotgg/t3code/pull/29823
#   https://github.com/pingdotgg/t3code/pull/26374
#   https://github.com/pingdotgg/t3code/pull/32425
#   https://github.com/pingdotgg/t3code/pull/33991
#   https://github.com/pingdotgg/t3code/pull/35171
#   https://github.com/pingdotgg/t3code/pull/21249
#   https://github.com/pingdotgg/t3code/pull/35409
#   https://github.com/hal-c2/hal-c2/issues/3412 (an ACP call outside a thread said nothing of why its agent died)
#   https://github.com/hal-c2/hal-c2/issues/3460 (ACP sign-in, the Antigravity model refresh and a failed thread launch said nothing of why the agent died)
#   https://github.com/hal-c2/hal-c2/issues/3706 (a process that died mid-turn lost its exit code, signal and last words)

@plugin-antigravity @mc @priority-low
Feature: Antigravity
  Antigravity runs Google's official Antigravity ACP agent. The MC downloads and
  verifies the runtime itself, keeps a private Google profile for each instance, and
  finishes browser sign-in even when the browser is on another device.

  Background:
    Given a connected environment with the project "shop"
    And Antigravity is enabled on that environment

  Scenario: Installing the Antigravity runtime shows its progress
    Given the Antigravity runtime is not installed
    When the user installs the Antigravity runtime
    Then the user sees the download progress in megabytes
    And then that it is extracting and then checking the runtime
    And finally that Antigravity is installed

  # Upstream #23746: Install was disabled and the runtime read "Not installed" until the first installation status arrived.
  @backlog @shared
  Scenario: The runtime can be installed while its status is still loading
    Given the MC has not yet reported whether the Antigravity runtime is installed
    When the user opens Antigravity's provider settings
    Then the runtime reads "Checking the Antigravity runtime"
    And the user can install the runtime

  # Windows can keep the checked runtime's files locked for a moment after its
  # processes end, so the check must not fail the installation.
  Scenario: Installing the Antigravity runtime finishes on Windows on ARM
    Given the MC runs on Windows on ARM and the Antigravity runtime is not installed
    When the user installs the Antigravity runtime
    Then the runtime is checked and Antigravity is installed
    And no process of the check is left running

  Scenario: Installation continues when the user leaves settings or reconnects
    Given the Antigravity runtime is downloading
    When the client disconnects and reconnects
    Then the download progress is still shown

  Scenario: Cancelling an installation keeps the previous runtime
    Given an older Antigravity runtime is installed and a new one is downloading
    When the user cancels the installation
    Then the user is told the previous runtime is unchanged

  Scenario: A download that does not match its checksum is rejected
    Given the downloaded runtime does not match the published checksum
    When the installation checks the download
    Then the installation fails
    And the previous runtime is unchanged

  Scenario: A failed installation can be retried
    Given the Antigravity installation failed for lack of disk space
    When the user frees space and retries the installation
    Then the runtime is installed

  # Upstream #30189: on Intel Macs Google's hardened signing kept the runtime from ever
  # answering, and installation failed with a disk-space error after 90 seconds.
  @backlog
  Scenario: Installing the Antigravity runtime finishes on an Intel Mac
    Given the MC runs on an Intel Mac and the Antigravity runtime is not installed
    When the user installs the Antigravity runtime
    Then the download is checked against Google's published checksum
    And the runtime is checked and Antigravity is installed
    And a later session starts with the installed runtime

  # Upstream #31158: Antigravity offered its other models only to clients it knew, so the
  # session named itself Zed; from agy acp 1.5.1 every client gets them.
  @backlog
  Scenario Outline: Antigravity is told who is asking by its runtime's version
    Given the Antigravity runtime is version <version>
    When an Antigravity session starts
    Then the session names its client <client>

    Examples:
      | version | client                          |
      | 1.5.1   | HAL-C2, with HAL-C2's version   |
      | 1.4.5   | "zed"                           |
      | unknown | "zed"                           |

  Scenario: Removing the downloaded runtime keeps the Google sign-in
    Given the Antigravity runtime is installed and the user is signed in
    And no Antigravity session is running
    When the user removes the downloaded runtime and confirms
    Then the runtime is removed
    And the Google sign-in and thread history are kept

  Scenario: The runtime cannot be removed while it is in use
    Given an Antigravity session is running
    When the user tries to remove the downloaded runtime
    Then the removal is refused until the sessions and sign-ins stop

  Scenario: The runtime cannot be removed while an instance's binary path points into it
    Given the Antigravity runtime is installed
    And an Antigravity instance's binary path is inside the downloaded runtime
    When the user tries to remove the downloaded runtime
    Then the removal is refused asking the user to clear that path first

  Scenario: An installation that would not fit on disk stops before downloading
    Given the environment has less free disk space than the Antigravity runtime needs
    When the user installs the Antigravity runtime
    Then the installation fails naming the free space it needs in megabytes
    And nothing is downloaded

  Scenario: A downloaded archive with unexpected contents is rejected
    Given the downloaded runtime matches its checksum but holds more than the executable and its helper
    When the installation extracts the download
    Then the installation fails
    And the previous runtime is unchanged

  Scenario: Installing a release that is already stored checks and activates it
    Given the downloaded runtime of this release is already stored on the environment
    When the user installs the Antigravity runtime
    Then the stored runtime is checked and activated without downloading it again

  Scenario: A half-installed runtime is reported at startup
    Given the downloaded Antigravity runtime is missing files the MC recorded
    When the MC starts
    Then the user is told the managed runtime is incomplete
    And is told to remove it and install again

  Scenario: Cancelling an installation that is no longer current is refused
    Given an Antigravity installation finished after the client last refreshed
    When the client cancels that earlier installation
    Then the user is told to refresh the installation status before cancelling

  Scenario: An unsupported platform cannot install the runtime
    Given the environment runs on an Intel Mac
    When the user opens Antigravity setup
    Then the user is told Google does not publish a runtime for this platform
    And is offered to set a binary path or use another environment

  Scenario: A manual installation is used through the binary path
    Given the user extracted the Antigravity executable and its helper into one folder
    When the user sets the binary path to that executable
    Then Antigravity uses that installation
    And the managed installer leaves it alone

  # The runtime unpacks deep paths. Windows fails them unless long paths are enabled, so its
  # temporary folder must not sit inside the instance's profile.
  @mc @plugin-antigravity
  Scenario: Antigravity starts on Windows with long paths disabled
    Given Windows has long paths disabled
    When the user signs in to an Antigravity instance with a Google account
    Then the instance starts and shows its models
    And the Google sign-in page opens in the browser

  Scenario: A manual installation missing its helper is explained
    Given the binary path points to an Antigravity executable without its helper
    When the user refreshes provider status
    Then the user is told the executable or its helper is missing

  # Upstream #18623: an unchecked Antigravity sign-in is shown neutrally, not as a warning.
  Scenario Outline: Antigravity's health states are explained
    Given <situation>
    When the user opens the provider list
    Then Antigravity is shown with the message "<message>"

    Examples:
      | situation                                                      | message                                                                  |
      | Antigravity is turned off in the provider settings             | Antigravity is disabled in HAL-C2 settings.                              |
      | the MC is still checking Antigravity                           | Checking Antigravity availability.                                       |
      | no Antigravity runtime is installed                            | Antigravity is not installed or its executable could not be found.       |
      | the runtime starts but fails its local health check            | Antigravity could not complete its local health check.                   |
      | the runtime does not answer its health check within 90 seconds | Antigravity did not respond to its local health check within 90 seconds. |
      | the runtime is installed and the user has not signed in        | Sign in with Google to use Antigravity.                                  |
      | the runtime is installed and the sign-in has not been checked  | Antigravity is installed. Google account access is not checked yet.      |

  # Upstream #25435: with the Antigravity app or CLI installed but no ACP runtime, the status said "Antigravity is not installed".
  @backlog
  Scenario: A missing runtime is named as the ACP runtime, not the Antigravity app
    Given the Antigravity app and its "agy" CLI are installed on the host
    And this environment has no Antigravity ACP runtime
    When the user opens the provider list
    Then Antigravity's message says its ACP runtime is missing on this environment
    And points to this environment's provider settings to install it
    And says the Antigravity app, IDE and CLI are separate installations

  Scenario: Signing in with a Google account in the browser
    Given the Antigravity runtime is installed
    When the user signs in with a Google account and finishes in the browser
    Then Antigravity confirms access and loads the account's models

  Scenario: Signing in with a runtime older than 1.1.1
    Given the Antigravity runtime is an older release that prints its sign-in link on standard output
    When the user signs in with a Google account and finishes in the browser
    Then Antigravity confirms access and loads the account's models

  Scenario: Finishing sign-in from another device by pasting the return address
    Given the user started sign-in from a phone connected to a remote environment
    And the final Google page failed to load
    When the user pastes the full return address into the sign-in
    Then Antigravity confirms access

  Scenario: A return address from another sign-in is rejected
    Given the user started sign-in on one client
    When a return address from a different sign-in attempt is pasted
    Then the user is told the address does not belong to the current sign-in

  Scenario: A successful callback page alone does not mean the user is signed in
    Given the Google page says sign-in succeeded
    When Antigravity cannot confirm account access
    Then Antigravity is not shown as signed in
    And the user is told why

  # Upstream #24652: with no route to Google, sign-in sat on "Starting sign-in…" for five
  # minutes and then said it had expired.
  @backlog
  Scenario: A sign-in that has not reached Google says so after 30 seconds
    Given the user started Google sign-in
    When 30 seconds pass without Antigravity offering a Google link
    Then the Account row says Antigravity has not reached Google yet
    And it names broken IPv6 as a common cause

  # Upstream #30079: on Windows the runtime takes about a minute to start, so the 30-second hint
  # always blamed the network before Google was even asked.
  @backlog
  Scenario: The hint that Google was not reached counts from when the runtime has started
    Given Antigravity takes 60 seconds to start on the MC's machine
    When the user starts Google sign-in
    Then the Account row does not say Antigravity has not reached Google while it starts
    And it says so only once 30 seconds pass after the start without a Google link

  # Upstream #24652: sign-in that never reached Google says so instead of reporting an expiry.
  @backlog
  Scenario: A sign-in that never reached Google says so when it gives up
    Given the user started Google sign-in
    When five minutes pass without Antigravity offering a Google link
    Then the user is told Antigravity could not reach Google, not that sign-in expired

  Scenario: An Antigravity sign-in expires after five minutes
    Given the user started Google sign-in
    When five minutes pass without finishing
    Then the user is told Google sign-in expired

  Scenario Outline: Antigravity sign-in methods
    When the user chooses the sign-in method <method> and provides <credentials>
    Then Antigravity connects with that method

    Examples:
      | method                     | credentials                                  |
      | Google account             | a browser sign-in                            |
      | Gemini Enterprise          | a browser sign-in, GCP project and location  |
      | Gemini API key             | an API key                                   |
      | Agent Platform             | an API key, or a GCP project and location    |

  # Upstream #29823: Antigravity text generation failed with only "Antigravity text generation
  # failed.", hiding a sign-in in progress, incomplete settings and a signed-out agent.
  @backlog
  Scenario Outline: Antigravity text generation that cannot run says why
    Given Antigravity is picked for text generation
    And <situation>
    When a commit message is generated
    Then the failure says <said>

    Examples:
      | situation                                 | said                                                                 |
      | a Google sign-in is still running         | "Antigravity sign-in or sign-out is in progress. Try again after it finishes." |
      | the Antigravity settings are incomplete   | which setting is missing                                             |
      | the user is signed out of Antigravity     | to sign in to Antigravity                                            |

  # Upstream #27759: instances set up with an API key still said "Google account access" and
  # "Sign in" before their first connection, hiding the step that loads their models.
  @backlog @shared
  Scenario Outline: An Antigravity instance that uses an API key asks to connect, not to sign in
    Given the Antigravity instance uses <method> and has not connected yet
    When the user opens its setup
    Then it describes access by <method> and offers "Connect"
    And it does not mention Google account access or offer "Sign in"

    Examples:
      | method         |
      | Gemini API key |
      | Agent Platform |

  # Upstream #27759
  @backlog @shared
  Scenario: An Antigravity instance signed out of its API key keeps its wording
    Given the Antigravity instance uses a Gemini API key
    When its authentication is cleared
    Then it still describes access by Gemini API key and offers "Connect"

  Scenario: Ambient Google credentials do not override the instance's method
    Given the environment has a Gemini API key in its variables
    And the Antigravity instance uses a Google account
    When a thread runs on Antigravity
    Then the Google account is used

  Scenario: Changing the sign-in method stops the instance's sessions
    Given an Antigravity session is running
    When the user changes the sign-in method
    Then the instance's sessions stop

  Scenario: Signing out removes the saved Google login and keeps history
    Given the user is signed in to Antigravity
    When the user signs out
    Then the instance's sessions stop and its saved Google login is removed
    And thread history is kept

  Scenario: Sending logout in a thread signs out its instance
    When the user sends "/logout" by itself in an Antigravity thread
    Then that instance is signed out

  Scenario: An older runtime that cannot sign out asks for an update
    Given the Antigravity runtime does not support sign-out
    When the user signs out
    Then the user is told to update the provider

  # hal-c2#3706: the turn named an exit code but neither a signal nor what the runtime printed.
  Scenario Outline: An Antigravity process that dies mid-turn says how it ended
    Given Antigravity is in the middle of a turn
    When the Antigravity process <ends>
    Then the turn's failure is "Antigravity <says>"
    And the MC's log gives the same reason on one line

    Examples:
      | ends                                                    | says                                   |
      | is killed with SIGABRT                                  | was terminated by SIGABRT              |
      | exits with code 3                                       | exited with code 3                     |
      | prints "bad key sk-test-12345678" and exits with code 1 | exited with code 1: bad key [redacted] |

  # hal-c2#3412, hal-c2#3460: a runtime that dies during a health check, a sign-out, text
  # generation, a sign-in or a model refresh says how it ended and what it last printed, its
  # keys redacted, and the sign-in stands.
  Scenario Outline: An Antigravity runtime that dies says why
    Given the Antigravity instance uses a Google account
    And the Antigravity runtime dies printing a key when it is sent "<method>"
    When <request>
    Then the failure says "<failure>" and the runtime printed "panic: refused key [redacted]"
    And the saved Google login is kept

    Examples:
      | request                                    | method       | failure                                                                                                             |
      | the MC checks Antigravity's health         | initialize   | Antigravity could not complete its local health check. Antigravity process exited with code 3.                      |
      | the user signs out                         | logout       | Antigravity sign-out failed. Antigravity process exited with code 3.                                                |
      | a thread title is generated on Antigravity | authenticate | Antigravity request failed: Antigravity process exited with code 3                                                  |
      | the user signs in to Antigravity again     | authenticate | Antigravity sign-in failed. Antigravity process exited with code 3.                                                 |
      | the user refreshes Antigravity's models    | session/new  | Could not refresh Antigravity models. The previous model list is unchanged. Antigravity process exited with code 3. |

  Scenario: Disabling Antigravity keeps the sign-in
    Given the user is signed in to Antigravity
    When the user disables Antigravity
    Then its sessions stop
    And the Google sign-in is kept for when it is enabled again

  Scenario: Each Google account is its own instance
    Given two Antigravity instances "work" and "personal"
    When the user signs in to each with a different Google account
    Then each instance uses its own account and the downloaded runtime is shared

  Scenario: A server restart keeps the Google sign-in
    Given the user is signed in to Antigravity
    When the MC restarts
    Then Antigravity still shows the saved account

  Scenario: Reverting an Antigravity thread is not offered
    Given an Antigravity thread with two turns
    When the user tries to revert to the first turn
    Then the revert is refused before any file is touched

  Scenario: Plan mode is not offered for Antigravity
    When the user opens the mode picker in an Antigravity thread
    Then plan mode is not offered

  Scenario Outline: Antigravity attachment limits
    When the user attaches <attachment> to an Antigravity message
    Then the attachment is <outcome>

    Examples:
      | attachment                    | outcome  |
      | a 900 KiB text file           | accepted |
      | a 2 MiB text file             | rejected |
      | a 12 MiB image                | rejected |
      | a 15 MiB audio clip           | accepted |
      | files totalling 60 MiB        | rejected |
      | an unsupported file format    | rejected |

  # Upstream #13339 turns the rejections of text, total and unsupported files into sends by saved
  # path (the scenario below). These rows still describe the MC until that lands.
  # Upstream #13339: files that are over a native limit, past the 50 MiB budget, or of a kind
  # Antigravity does not read natively go to the agent by their saved path. Images keep native
  # handling and are still refused over their limit.
  @backlog @plugin-antigravity
  Scenario Outline: Antigravity receives an attachment it cannot take natively by its saved path
    When the user attaches <attachment> to an Antigravity message
    Then the attachment is <outcome>

    Examples:
      | attachment                 | outcome                |
      | a 2 MiB text file          | sent by its saved path |
      | files totalling 60 MiB     | sent by its saved path |
      | an unsupported file format | sent by its saved path |

  Scenario: Antigravity reads a file of a kind it does not recognise by its path
    Given the project has a file whose kind Antigravity does not recognise
    When Antigravity asks for that file by its path
    Then Antigravity receives the file's contents

  # Upstream #25292: an image read as text came back as garbled characters, so the model saw nothing useful.
  @backlog
  Scenario Outline: Antigravity reading a binary file as text is told it is not text
    Given the project has <file>
    When Antigravity asks for that file as text
    Then Antigravity is told "<error>"

    Examples:
      | file                                   | error                                       |
      | an image "logo.png"                    | File 'logo.png' is not a UTF-8 text file.   |
      | a file "data.bin" that holds NUL bytes | File 'data.bin' contains binary data.       |

  Scenario: Antigravity cannot leave the workspace
    Given an Antigravity thread works in the project's folder
    When Antigravity asks for a path outside that folder
    Then the request is refused

  # Upstream #26184: only the file's parent was resolved, so a write into missing folders under
  # a link that leads out of the workspace passed the check and landed outside it.
  @priority-high
  Scenario: Antigravity cannot write outside the workspace through a linked folder
    Given the workspace holds a link "out" to a folder outside it
    When Antigravity writes "out/a/b/file.txt" where "a" and "b" do not exist yet
    Then the write is refused
    And nothing is created outside the workspace

  Scenario: Antigravity reads project skills from its skill folders in order
    Given the project has the skill "deploy" in both .gemini/skills and .agents/skills
    When the user opens the skill list in an Antigravity thread
    Then "deploy" is offered once, from .gemini/skills

  Scenario: Antigravity subagents are grouped into batches
    When Antigravity starts subagents
    Then their activity is shown as a subagent batch

  Scenario: A thread whose Google login expired asks for sign-in and stops its agent
    Given the saved Google login of the Antigravity instance expired
    When the user sends a message in an Antigravity thread
    Then the turn fails asking the user to sign in from Settings
    And the thread's Antigravity agent is stopped and the instance shows as signed out

  # Upstream #24939: each prompt tried to open a session five times while Antigravity wanted a browser sign-in.
  @backlog
  Scenario: A signed-out Antigravity is not started again and again for one message
    Given the saved Google login of the Antigravity instance expired
    When the user sends a message in an Antigravity thread
    Then Antigravity is started once for it
    And the turn fails at once asking the user to sign in from Settings

  Scenario: A model the account lost is explained on resume
    Given an Antigravity thread uses a model the account can no longer use
    When the user sends a message
    Then the user is asked to pick another available model

  Scenario: Antigravity account restrictions are passed on
    When Google reports that a subscription is required
    Then the thread shows Google's message and any retry time

  # Antigravity says so as the turn's whole reply, not as an error.
  Scenario: A spent Antigravity quota stops the thread on a usage limit
    When Antigravity answers that the quota resets in 4 hours, 26 minutes
    Then the thread is limited until 4 hours and 26 minutes after the answer

  # Upstream #29594: a plain rate limit (not a spent quota) was marked a usage limit but lost its
  # reset time, so the thread could not be snoozed and resumed when it cleared.
  @backlog @priority-low
  Scenario: A rate-limited Antigravity turn keeps the reset time Google gives
    When Google ends an Antigravity turn on a rate limit that names a retry delay of 90 seconds
    Then the thread is limited until 90 seconds after the answer
    And it resumes on its own once the limit clears

  Scenario: A reply that only mentions a usage limit is an ordinary answer
    When Antigravity's answer talks about a usage limit among other text
    Then the turn completes

  Scenario: Signing in from the mobile app once the runtime is installed
    Given the Antigravity runtime is installed on the environment
    When the user signs in from the mobile app's provider accounts
    Then Antigravity confirms access

  # hal-c2 a276c4574f (PR #2528, part of #1129): Antigravity keeps a command it
  # started running after its turn ended, so one still running when the turn
  # completes goes on as background work instead of ending with it.
  Scenario: A command Antigravity leaves running goes on as background work
    When Antigravity ends a turn with a command still running
    Then the command it left running stays open as background work

  Scenario: Checking Antigravity's status does not start the runtime
    Given the Antigravity runtime is installed
    When the MC checks provider status at startup
    Then the runtime is not launched and no Google request is made
    And account access is reported as not checked yet

  # Settings refreshes every provider's models at once, and that refresh only
  # started Antigravity's runtime, so models the account gained since its last
  # session (Gemini 4 Neon) never appeared.
  Scenario: Refreshing every provider's models reads Antigravity's models again
    Given Antigravity lists the models it loaded earlier
    And the Google account now offers another model
    When the user refreshes every provider's models
    Then Antigravity lists the model the account now offers

  Scenario: Refreshing every provider's models keeps Antigravity's models when it cannot read them
    Given Antigravity lists the models it loaded earlier
    And Antigravity cannot read the account's models
    When the user refreshes every provider's models
    Then Antigravity was asked for the account's models
    And the failed read is logged
    And the earlier models are still listed

  Scenario Outline: A model refresh that fails keeps the previous models
    Given Antigravity lists the models it loaded earlier
    When the user refreshes the Antigravity models and <problem>
    Then the user is told "<message>"
    And the earlier models are still listed

    Examples:
      | problem                                   | message                                                                     |
      | the runtime does not answer in 90 seconds | Antigravity model refresh timed out. Try again or check Google sign-in.     |
      | the instance is not signed in             | Sign in to Antigravity in provider settings before refreshing models.       |
      | the refresh fails for another reason      | Could not refresh Antigravity models. The previous model list is unchanged. |

  Scenario: Antigravity's temporary files are removed
    Given an Antigravity session created temporary runtime and session files
    When the session ends
    Then those files are removed
    And files left behind by an MC that was killed are removed the next time Antigravity starts

  # Upstream #27651: deleting the last session's extracted runtimes held up the server's startup
  # by seconds, most on Windows; they are moved aside and deleted in the background.
  @backlog
  Scenario: Removing leftover Antigravity runtimes does not hold up the MC's startup
    Given a killed MC left large extracted Antigravity runtimes behind
    When the MC starts
    Then the MC is ready without waiting for those files to be deleted
    And they are deleted in the background before any Antigravity session starts

  Scenario Outline: Antigravity skills are read from its own folders
    Given a skill "deploy" in <folder>
    When the user opens the skill list in an Antigravity thread
    Then "deploy" is <offered>

    Examples:
      | folder                                           | offered     |
      | the user's .gemini/config/skills                 | offered     |
      | the user's .gemini/antigravity-cli/skills        | offered     |
      | the project's .gemini/skills                     | offered     |
      | the project's .agents/skills                     | offered     |
      | the project's .agent/skills                      | offered     |
      | the user's .agents/skills                        | not offered |

  # Upstream #27153: sign-in failed when the user had no global skills folders.
  @backlog @priority-high
  Scenario: Antigravity signs in when the user has no global skills folders
    Given the user has no .gemini/config/skills or .gemini/antigravity-cli/skills folder
    When the user signs in to Antigravity
    Then the session starts and its models load
    And a global skills folder created later is read on the next start

  Scenario: A skill without a name in its header is named after its folder
    Given the project has a skill folder "deploy" whose skill file states no name
    When the user opens the skill list in an Antigravity thread
    Then the skill is offered as "deploy"

  Scenario: An Antigravity skill search that is too large is reported instead of cut short
    Given the project's skill folders hold more than 10,000 entries, or more than 8 MB of skill files
    When the MC reads the Antigravity skills
    Then reading fails naming the path where the scan limit was exceeded
    And no partial skill list is offered

  Scenario: A thread's chosen model is applied again after Antigravity restarts
    Given an Antigravity thread uses a model the user picked
    When the Antigravity runtime restarts and the thread continues
    Then the thread still uses that model

  # Upstream #21358: PDFs, audio and text go to Antigravity in these forms when it says it takes them.
  Scenario Outline: Each kind of attachment reaches Antigravity in a form it can use
    When the user sends an Antigravity message with <attachment>
    Then Antigravity receives <form>

    Examples:
      | attachment          | form                                         |
      | a PNG image         | the image itself                             |
      | an audio clip       | the audio itself                             |
      | a PDF               | a link to the file, without its bytes        |
      | a text file         | the file's text                              |
      | a long pasted text  | the text, kept apart from the typed message  |

  Scenario Outline: An attachment Antigravity cannot take is refused with a reason
    When the user sends an Antigravity message with <attachment>
    Then the message is refused with "<message>"

    Examples:
      | attachment                                    | message                                                                                                                                                              |
      | the spreadsheet "q3.xlsx"                     | Antigravity does not support 'q3.xlsx' (application/vnd.openxmlformats-officedocument.spreadsheetml.sheet). Attach a BMP, JPEG, PNG, WebP, PDF, audio, or text file. |
      | "notes.txt" that is not valid UTF-8           | Attachment 'notes.txt' is not a UTF-8 text file.                                                                                                                     |
      | "notes.txt" that holds binary data            | Attachment 'notes.txt' contains binary data.                                                                                                                         |
      | "log.txt" that grew past the limit while read | Attachment 'log.txt' changed while being read and is too large.                                                                                                      |
      | nothing but blank text                        | A turn requires text or supported attachments.                                                                                                                       |

  Scenario Outline: A file Antigravity cannot be given is explained
    When Antigravity asks for the workspace file "data.bin" and <problem>
    Then the request is refused with "<message>"

    Examples:
      | problem                                      | message                                                          |
      | the file does not exist                      | File 'data.bin' not found.                                       |
      | the file is not text or is larger than 8 MiB | File 'data.bin' is not a readable text file under 8388608 bytes. |

  Scenario: Antigravity can read part of a file and write into new folders
    When Antigravity asks for a range of lines of a workspace file
    Then it receives only those lines
    And a workspace file it writes in a folder that does not exist yet is created with its folders

  Scenario: Antigravity's questions are answered by picking one of its options
    When Antigravity asks the user to choose between options
    Then the user is shown the question, or "Choose an option." when Antigravity gave none
    And can pick exactly one of the options and cannot type a different answer
    And an answer that matches no single option leaves the question open

  Scenario: An Antigravity approval offers only the choices Antigravity gives
    Given Antigravity asks for approval and offers only to allow once or to reject
    When the user sees the request
    Then "Allow once", "Deny" and "Cancel" are offered
    And "Allow for this thread" is not

  Scenario: A command that exits with an error is shown with its exit code
    When a command Antigravity ran exits with code 2
    Then the command is shown with its output, its working folder and the exit code 2

  Scenario: An Antigravity turn that will not stop has its process stopped
    Given the user interrupted an Antigravity turn
    When Antigravity has not confirmed the stop after 15 seconds
    Then its process is stopped
    And the user is told "The ACP agent did not finish cancellation. Its process was stopped."

  # Antigravity keeps a command it started running after its turn ended. Cancelling the turn
  # does not reach it, so with no turn running the stop ends the session instead.
  @backlog
  Scenario: Stop ends a command Antigravity left running after its turn ended
    Given Antigravity's turn ended while a command it started is still running in the background
    When the user stops that command
    Then the command is shown as stopped
    And the command is no longer shown as running in the background
    And the Antigravity process is closed

  @backlog
  Scenario: Stop during an Antigravity turn still cancels only that turn
    Given an Antigravity turn is running with a command it started in the background
    When the user stops the turn
    Then the turn is cancelled
    And the background command keeps running

  # AntigravityAdapterV2.ts: what the Antigravity flavour changes in the shared ACP adapter.
  # Passes today; the backlog scenario below replaces it once the MC follows upstream #22217.
  Scenario: Sending /compact alone to Antigravity compacts its conversation
    Given an Antigravity thread with earlier turns
    When the user sends "/compact" with no attachments and the turn completes
    Then the work log shows "Context compacted" once

  # Upstream #22217: Antigravity's ACP runtime answers "/compact" as an ordinary prompt and its
  # context grows, so a compaction recorded after that reply was false. Compaction is unsupported.
  @backlog @priority-low
  Scenario: Sending /compact alone to Antigravity says compaction is not supported
    Given an Antigravity thread with earlier turns
    When the user sends "/compact" with no attachments
    Then the user is told Antigravity cannot compact its conversation
    And the work log does not show "Context compacted"

  Scenario: Antigravity can read a file the user attached although it is outside the workspace
    Given the user attached a file to an Antigravity message
    When Antigravity asks for that file at the path the message names
    Then Antigravity receives the file's contents
    And a path outside both the workspace and HAL-C2's attachments is still refused

  Scenario: An Antigravity subagent batch says what it started
    When Antigravity starts a subagent batch
    Then the batch is titled "Antigravity subagent batch"
    And it shows the batch's own output, or else its detail, or else its title

  Scenario Outline: An Antigravity subagent batch is not finished until its turn is
    Given Antigravity reported that a subagent batch started successfully
    When the turn <ending>
    Then the batch is shown as <state>

    Examples:
      | ending                 | state       |
      | is still running       | running     |
      | completes              | idle        |
      | is stopped by the user | interrupted |
      | fails                  | failed      |

  Scenario: A failed Antigravity subagent batch shows what went wrong
    When an Antigravity subagent batch fails
    Then the batch is shown as failed
    And its output is shown as its result

  Scenario: An Antigravity runtime that cannot be set up fails the turn with the reason
    Given the Antigravity runtime cannot be set up for the instance
    When the user sends a message in an Antigravity thread
    Then the turn fails with the setup problem's own explanation

  # AntigravitySkills.ts: the corners of reading Antigravity's skill folders.
  Scenario Outline: An Antigravity skill found in two folders is offered once, from the folder read first
    Given a skill "deploy" exists in <first> and in <second>
    When the user opens the skill list in an Antigravity thread
    Then "deploy" is offered once, from <first>

    Examples:
      | first                                     | second                                    |
      | the user's .gemini/config/skills          | the project's .gemini/skills              |
      | the project's .gemini/skills              | the user's .gemini/antigravity-cli/skills |
      | the user's .gemini/antigravity-cli/skills | the project's .agents/skills              |
      | the project's .agents/skills              | the project's .agent/skills               |

  Scenario: Antigravity skills are read one folder below a skill folder and no deeper
    Given the project's ".agents/skills" holds the skill "deploy" in "deploy" and the skill "audit" in "team/audit"
    When the user opens the skill list in an Antigravity thread
    Then "deploy" is offered
    And "audit" is not offered

  Scenario: A skill folder that is itself one skill offers only that skill
    Given the project's ".agents/skills" holds a skill file of its own and further skills in folders below it
    When the user opens the skill list in an Antigravity thread
    Then only the skill of the skill folder itself is offered

  Scenario Outline: An Antigravity skill file that does not describe a skill is left out
    Given the project has a skill folder whose skill file <problem>
    When the user opens the skill list in an Antigravity thread
    Then that skill is not offered
    And the other skills are still offered

    Examples:
      | problem                                         |
      | has no header block                             |
      | has a header that is not valid                  |
      | gives a name with a space before or after it    |

  Scenario: An Antigravity skill file is found whatever the letter case of its name
    Given the project has a skill folder "deploy" whose skill file is named "skill.md"
    When the user opens the skill list in an Antigravity thread
    Then the skill of that folder is offered

  Scenario: One Antigravity skill file over 1 MB stops the whole skill search
    Given the project has a skill file larger than 1 MB at "/w/.agents/skills/manual/SKILL.md"
    When the MC reads the Antigravity skills
    Then reading fails with "Antigravity skill discovery exceeded its scan limit at '/w/.agents/skills/manual/SKILL.md'."
    And no partial skill list is offered

  Scenario: Antigravity skill folders that cannot be read are reported instead of skipped
    Given the MC is not allowed to read the project's skill folder "/w/.agents/skills"
    When the user opens the skill list in an Antigravity thread
    Then the list fails with "Could not read Antigravity workspace skills."
    And the reason names "Antigravity could not read skills at '/w/.agents/skills'."
    But a skill folder that does not exist is simply skipped

  # AntigravityDriver.ts: each step of preparing the runtime names itself when it fails.
  Scenario Outline: An Antigravity runtime that cannot be prepared says which step failed
    Given <problem>
    When the MC prepares an Antigravity runtime for the instance
    Then it fails with "<message>"

    Examples:
      | problem                                                     | message                                                 |
      | the instance's temporary folder cannot be created           | Could not create an Antigravity runtime temp directory. |
      | the folder used to check the instance cannot be created     | Could not create an Antigravity setup workspace.        |
      | the instance's status cannot be prepared for another reason | Could not prepare the Antigravity provider status.      |

  # Legacy runs its sign-in helper on Node.js; whether the MC needs Node.js at all is open.
  Scenario: Antigravity sign-in without Node.js on the machine says what to install
    Given Node.js cannot be found on the machine running the MC
    When an Antigravity session is prepared
    Then it fails with "Antigravity sign-in requires Node.js. Install Node.js and make sure node is on PATH, then retry."

  # AntigravityAcpSupport.ts, AntigravityClientFiles.ts, AntigravitySessionFiles.ts: the corners of
  # models, attachments and workspace files.
  Scenario Outline: A thread on Antigravity's default model runs on the model HAL-C2 prefers when the account has it
    Given an Antigravity thread uses the default model
    When a turn starts and <situation>
    Then <outcome>

    Examples:
      | situation                                                | outcome                                             |
      | the account offers the model HAL-C2 ships as its default | the turn runs on that model                         |
      | the account does not offer that model                    | the turn runs on the model Antigravity has selected |
      | Antigravity already has that model selected              | Antigravity is not asked to change its model        |

  Scenario Outline: An attachment Antigravity cannot be sent says what is wrong with it
    When the user sends an Antigravity message with <attachment>
    Then the message is refused with "<message>"
    And the typed text is not sent without the attachment

    Examples:
      | attachment                                                    | message                                                                                                                                               |
      | the 2 MiB text file "big.txt"                                 | Attachment 'big.txt' is too large. Antigravity accepts text files up to 1 MiB, images up to 10 MiB, audio up to 20 MiB, and 50 MiB total attachments. |
      | "notes.txt" whose upload is no longer stored                  | Could not read attachment 'notes.txt'.                                                                                                                |
      | the pasted text "pasted.txt" whose upload is no longer stored | Could not read attachment 'pasted.txt'.                                                                                                               |
      | "notes.txt" whose stored id is not valid                      | Invalid attachment 'notes.txt'.                                                                                                                       |

  Scenario Outline: A workspace file request Antigravity cannot be served says why
    When Antigravity asks to <request> and <problem>
    Then the request is refused with "<message>"

    Examples:
      | request           | problem                           | message                                             |
      | read "/etc/hosts" | the path is outside the workspace | Path '/etc/hosts' is outside the session workspace. |
      | read "/w/app.ts"  | the file cannot be read           | Could not read '/w/app.ts'.                         |
      | write "/w/app.ts" | the file cannot be written        | Could not write '/w/app.ts'.                        |

  Scenario: A link out of the workspace does not let Antigravity read or write outside it
    Given the workspace holds a link to a folder outside it
    When Antigravity asks for a file through that link
    Then the request is refused as outside the session workspace

  Scenario: Antigravity edits workspace files through HAL-C2 only in chat sessions
    When Antigravity is started for a chat thread
    Then it is told HAL-C2 reads and writes workspace files for it, and that HAL-C2 runs no terminals for it
    And an Antigravity started for sign-in, a status check or text generation is told HAL-C2 does neither
  # Upstream #26876: offering writes made Antigravity drop its own edit tool and rewrite whole
  # files. Once the MC follows, this replaces the scenario above.
  @backlog
  Scenario: Antigravity edits files with its own diff edits, which still ask in supervised
    Given an Antigravity thread in supervised
    When Antigravity is started for the thread
    Then it is told HAL-C2 reads workspace files for it, but not that HAL-C2 writes them
    When Antigravity changes one line of "src/cart.ts"
    Then the change is shown as a one-line diff
    And the approval carries that diff


  Scenario: Session files of a conversation HAL-C2 did not create are left alone
    Given a temporary Antigravity session ended
    When the conversation stored under its id was recorded for a different folder than the temporary one
    Then that conversation's files are not removed
    And a failure to remove temporary files is logged without failing the session

  Scenario: An Antigravity turn cut off before Antigravity confirms it ended stops the process
    Given an Antigravity turn is running
    When the turn is broken off without Antigravity confirming that it ended
    Then the Antigravity process is stopped
    And the session reports "The ACP prompt stopped before the agent confirmed completion."

  # AntigravityProtocol.ts: the corners of approvals, questions and tool results.
  Scenario: Antigravity's warning about a lasting approval is shown with that choice
    Given Antigravity asks for approval and marks its allow-always choice with a security warning
    When the user sees the request
    Then "Allow for this thread" carries that warning
    And a warning longer than 512 characters is cut and ends with "..."

  # Upstream #22019: options keep their own values, an id matches first, then a unique label.
  Scenario Outline: An answer to an Antigravity question may name an option by its label
    Given Antigravity asks a question with the options <options>
    When a client answers "<answer>"
    Then <outcome>

    Examples:
      | options                              | answer   | outcome                   |
      | "Yes" and "No"                       | Yes      | Antigravity is told "Yes" |
      | two options both labelled "Continue" | Continue | the question stays open   |
      | "Yes" and "No"                       | Maybe    | the question stays open   |

  Scenario: Picking an option that sounds like a refusal answers the question and does not cancel it
    Given Antigravity asks a question and one of its options declines
    When the user picks that option
    Then Antigravity is told which option was picked
    And only cancelling the question tells Antigravity it was cancelled

  Scenario: A request from Antigravity whose options cannot be told apart is not shown as a question
    When Antigravity asks a question whose options share an id or have none
    Then the user is not shown a question to pick from

  Scenario: Long Antigravity questions and option labels are shortened
    When Antigravity asks a question longer than 8,000 characters with an option label longer than 512
    Then the question and the label are cut and end with "..."
    And picking the option still tells Antigravity the option's own id

  Scenario: An Antigravity tool that carries a command is shown as a command
    When Antigravity reports a tool with a command line and no kind
    Then the tool is shown as a command with that command line and its working folder
    And a command that exited with an error code is not shown as a failed tool for that reason alone

  Scenario: Images inside Antigravity tool results are not kept, but a local image is still shown
    When an Antigravity tool result carries an inline image and names a local image file
    Then the inline image is not stored with the thread
    And the local image file is offered as a preview
    And an image named by a web address or a file on another machine is not

  Scenario: Antigravity tool data is bounded before it is stored
    When an Antigravity tool reports very large or deeply nested data
    Then each piece of text keeps its last 8,000 characters under "[Earlier output truncated]"
    And at most 512 entries and 64,000 characters of one tool report are kept
    And what Antigravity writes as its answer is not shortened

  Scenario: A tool of another server that is named like Antigravity's subagent tool is not a subagent batch
    Given an MCP server offers a tool called "start_subagent"
    When Antigravity calls that tool
    Then it is shown as a tool call, not as a subagent batch

  # features/settings/subagents.feature: the setting is not wired for Antigravity yet.
  @mc
  Scenario: Antigravity's own subagents are left as they are when agents use HAL-C2 workers
    Given the subagents setting is HAL-C2 workers
    When an Antigravity session is started
    Then Antigravity starts as usual, because it has no switch for its subagents

  @backlog
  Scenario Outline: Only the pinned Antigravity release is known to work with this HAL-C2 release
    Given Antigravity version "<version>" is installed
    When the MC checks Antigravity
    Then Antigravity is reported as "<status>" for this HAL-C2 release

    # Statuses are the MC's (see the Claude Code outline); no range names a version yet.
    Examples:
      | version | status  |
      | 1.1.1   | unknown |
      | 1.2.0   | unknown |

  @backlog @mc @plugin-antigravity
  Scenario Outline: The agent is downloaded for each supported platform
    Given a <platform> machine
    When Antigravity is set up
    Then the 1.4.1 agent for it is downloaded and checked against its hash

    Examples:
      | platform     |
      | darwin-arm64 |
      | darwin-x64   |
      | linux-x64    |
      | linux-arm64  |
      | win32-x64    |
      | win32-arm64  |

  # Upstream #20980: the version learned at the ACP handshake survives a probe that cannot read it.
  @backlog
  Scenario: Antigravity keeps the version it reported when it started
    Given Antigravity runs from a custom executable
    And it reported version "1.4.0" when its session started
    When a later version check of that executable cannot tell its version
    Then Antigravity is still shown as version "1.4.0"

  # Upstream #20551: Antigravity uses the system certificate bundle so it can reach Google on NixOS.
  @backlog
  Scenario: Antigravity reaches Google on NixOS
    Given the MC runs on NixOS, where certificates are not in the usual places
    When the user sends a message to Antigravity
    Then Antigravity reaches Google and answers

  # Upstream #15629: an abort before ACP start without IPv6 loopback read as a generic failure.
  @backlog
  Scenario: Antigravity that cannot start without IPv6 loopback says so
    Given the MC's machine has no IPv6 loopback
    When the user installs the Antigravity runtime or starts a session
    Then the user is told Antigravity needs IPv6 loopback to start
    And no Google sign-in address is shown in the error
    And a failed check of a new runtime keeps the previous one

  # Upstream #19796: a published page reported as "Running html_render" was hidden.
  @backlog
  Scenario: An HTML page Antigravity publishes shows in the thread
    When Antigravity publishes an HTML page in the thread
    And Antigravity reports the call only as "Running html_render"
    Then the page shows in the thread as a published page
    And a publish that failed shows no page

  # Upstream #26876: Antigravity listed only Gemini models and had no thinking control.
  @backlog
  Scenario: Antigravity lists the account's Claude and GPT models alongside Gemini
    Given the Google account can use "Claude Opus 5.5", "GPT-OSS" and "Gemini 3.8 Flash"
    When the Antigravity models are refreshed
    Then all three are offered in the model picker

  # Upstream #26876: runtime 1.4 lists model families with a thinking level apart from the model.
  @backlog @shared
  Scenario Outline: Each Antigravity model offers its own thinking levels and default
    When the user picks the Antigravity model "<model>"
    Then the thinking levels offered are the ones Antigravity reports for "<model>"
    And "<default>" is selected until the user picks another
    And the turn runs with the thinking level the user picked

    Examples:
      | model            | default |
      | Claude Opus 5.5  | Low     |
      | Gemini 3.8 Flash | High    |

  # Upstream #26876: saved Antigravity 1.3.0 IDs such as gemini-3.8-flash-low map to the model family plus its thinking level.
  @backlog @priority-high
  Scenario: A thread saved with a model and level in one id keeps working
    Given an Antigravity thread was saved with the model "gemini-3.8-flash-low"
    When the thread sends its next message
    Then the turn runs on "Gemini 3.8 Flash" with the thinking level "Low"

  # Upstream #26876: the manifest marks Antigravity 1.4.1 as the recommended runtime, and the in-app install verifies it.
  # Upstream #28629: the managed runtime moved from 1.4.1 to 1.4.5; 1.4.2 to 1.4.5 wrote a stray
  # workflow skill into the project until its workflow tool was turned off.
  @backlog
  Scenario: Antigravity 1.4.5 is the release HAL-C2 installs and recommends
    When the MC installs Antigravity
    Then it installs version 1.4.5 and reports it as recommended
    And starting a session leaves nothing new in the project's git status

  # Upstream #26876: Antigravity 1.3.0 and later call subagents with invoke_subagent, so their subagents show in the subagent bar.
  @backlog
  Scenario: Subagents from current Antigravity releases show as a subagent batch
    When Antigravity 1.4.5 starts subagents with its "invoke_subagent" tool
    Then their activity is shown as a subagent batch

  # Upstream #28629: the runtime ended quota and provider errors as ordinary replies; the turn
  # now fails on what Antigravity recorded, never on the reply's wording.
  @backlog
  Scenario Outline: An Antigravity turn that ended on <error> fails
    When Antigravity ends a turn normally after recording <error>
    Then the turn fails with that error

    Examples:
      | error                     |
      | a spent quota             |
      | an invalid request        |

  # Upstream #30377: a runtime that went silent mid-prompt kept the thread working forever.
  @backlog
  Scenario: An Antigravity turn that stays silent for 15 minutes fails
    Given an Antigravity turn has sent nothing and waits on no question, tool or subagent
    When 15 minutes pass
    Then the turn fails and the stalled runtime is stopped
    And the next message starts a fresh runtime

  # Upstream #30377: only the turn's own output and answered requests count as activity.
  @backlog
  Scenario Outline: An Antigravity turn is not timed out while <waiting>
    Given an Antigravity turn is <waiting>
    When 15 minutes pass without output
    Then the turn is still running

    Examples:
      | waiting                                 |
      | waiting for the user to answer a request |
      | running a tool                          |
      | running a subagent                      |

  # Upstream #28629
  @backlog @shared
  Scenario: The work of an Antigravity subagent can be read
    Given an Antigravity turn started a subagent that read "src/cart.ts"
    When the user opens the subagent's work
    Then the subagent's role, prompt, tool calls and answer are shown
    And none of it can be changed

  # Upstream #28629: a batch is matched to its record only when nothing else could own it.
  @backlog @shared
  Scenario: Subagent work that cannot be matched to its record says so
    Given two Antigravity subagent batches in one session were started with the same text
    When the user opens the work of one of them
    Then the user is told there is no record of that subagent's work

  # Upstream #28629: video uploads became plain file paths.
  @backlog
  Scenario: An MP4 video attached to an Antigravity turn is sent as a video
    When the user sends a message to Antigravity with an MP4 video attached
    Then Antigravity receives the video itself, not its file path

  # Upstream #28629: an edit whose place could not be found exactly showed as a wrong change at line 1.
  @backlog @shared
  Scenario: An Antigravity edit that cannot be placed exactly has no inline preview
    Given Antigravity asks to edit "src/cart.ts" with text that matches no whole lines of the file
    When the approval is shown
    Then it shows no inline preview of the edit

  # Upstream #28629
  @backlog
  Scenario: The first Antigravity prompt does not wait for the quota read
    Given Antigravity's quota read is slow to answer
    When the user sends the first message to Antigravity
    Then the turn starts without waiting for the quota

  # Upstream #28629
  @backlog @shared
  Scenario: Signing in to another Google account clears the old account's limits
    Given the limits view shows the Antigravity limits of "a@example.com"
    When the user signs the Antigravity instance in to "b@example.com"
    Then the limits of "a@example.com" are no longer shown

  # Upstream #26910: Antigravity marks every open read failed with an unrelated step error,
  # and never completes a subagent's read that HAL-C2 served.
  # Upstream #26928: same change as #26910.
  @backlog @priority-high
  Scenario Outline: A file read HAL-C2 served for Antigravity is shown as it went
    Given an Antigravity subagent asks HAL-C2 to read "src/cart.ts"
    And HAL-C2 <served>
    When Antigravity later reports the read failed with "Tool execution failed"
    Then the read is shown <shown>

    Examples:
      | served                               | shown                                            |
      | served it                            | completed from the moment it was served, without the error |
      | refused it as outside the workspace  | failed                                           |

  # Upstream #26928: two Antigravity models listed under one name are labelled apart in the picker.
  @backlog @priority-low
  Scenario: Antigravity models that share a name are told apart in the picker
    Given Antigravity lists "gemini-3.8-flash" and "gemini-3.8-flash-demo" both as "Gemini 3.8 Flash"
    When the user opens the model picker
    Then the second reads "Gemini 3.8 Flash (gemini-3.8-flash-demo)"

  # Upstream #26929: the thinking level fell back to the old gauge and label in the composer.
  @backlog @shared @mobile
  Scenario: Antigravity's thinking level is the composer's effort
    Given an Antigravity thread on "Gemini 3.8 Flash" with the thinking level "High"
    Then the composer shows "High" the way it shows other providers' effort
    And the effort shortcut changes the thinking level
    And the thread details name the thinking level as its effort

  # Upstream #32446: installing Antigravity left Google account access unchecked until a refresh.
  @backlog
  Scenario: Antigravity checks account access once after it is installed
    Given the user installs Antigravity from provider settings
    When the installation finishes
    Then the MC checks Google account access once and every client sees the result
    And the check still runs when the client that started the installation has disconnected
    And a failed or cancelled installation, or a disabled instance, is not checked

  # Upstream #19660: a missing SOCKS dependency in Antigravity's runtime showed a generic refresh failure.
  @backlog
  Scenario: A refresh that fails for a missing SOCKS dependency says so
    Given Antigravity's runtime cannot reach its models without a SOCKS proxy dependency
    When the user refreshes Antigravity's models
    Then the error explains that the runtime is missing its SOCKS proxy dependency
    And the models listed before the refresh are kept

  # Upstream #32503: the binary path accepts the agy CLI, which serves ACP itself and needs no helper.
  @backlog
  Scenario Outline: The Antigravity CLI works as the binary path
    Given the user sets Antigravity's binary path to <path>
    When the user starts an Antigravity thread
    Then the CLI's own ACP server runs the thread without a helper file beside it

    Examples:
      | path                                             |
      | "agy"                                            |
      | "agy" on Windows, installed as "agy.exe"         |
      | a version manager's "agy" shim, such as mise's   |

  # Upstream #25211: a browser-suppression check slower than five seconds failed the session.
  @backlog
  Scenario: A slow start of Antigravity's browser check does not fail the thread
    Given the machine is busy and Antigravity's browser check takes ten seconds to start
    When the user starts an Antigravity thread
    Then the thread opens

  # Upstream #33143: the agy CLI rejected the managed runtime's Full access and Auto-accept edits modes.
  @backlog
  Scenario Outline: An Antigravity CLI thread opens in every permission mode
    Given Antigravity's binary path is the "agy" CLI
    When the user starts an Antigravity thread in <mode>
    Then the thread opens
    And <outcome>

    Examples:
      | mode              | outcome                                                     |
      | full access       | a shell command runs without asking                         |
      | auto-accept edits | a file edit applies without asking and a shell command asks |
      | supervised        | a shell command asks for approval                           |

  # Upstream #19659: Antigravity chat sessions dropped the form capability the adapter offers.
  @backlog
  Scenario: Antigravity is told its chats can ask the user to fill a form
    When a thread starts an Antigravity session
    Then Antigravity is told the clients can answer forms
  # Upstream #26374: a stale Windows Crashpad pipe name inherited by the MC failed the install
  # with "Antigravity browser suppression could not be verified."
  Scenario: Installing Antigravity on Windows ignores a stale crash reporter pipe
    Given the MC runs on Windows with a crash reporter pipe name left over from an installer
    When the user installs the Antigravity runtime
    Then the install finishes
    And the runtime, its sign-in and its browser check run without that pipe name
  # Upstream #32425: Antigravity's limits were read from a host that no longer metered quota.
  @backlog
  Scenario: Antigravity's limits come from its metered quota
    When the MC reads Antigravity's limits
    Then they come from the host that meters its quota

  # Upstream #33991: Gemini 4 Carbon's own quota read as the generic "Gemini · Weekly".
  @backlog
  Scenario: Gemini 4 Carbon is offered and its quota is named apart
    Then Antigravity offers Gemini 4 Carbon, marked as new
    And its weekly quota is labelled "Gemini 4 Carbon", apart from the default Gemini quota
  # Upstream #29057: when the Antigravity runtime hung at startup, sign-in blamed the network.
  @backlog @mc @plugin-antigravity
  Scenario: Antigravity sign-in reports a hung runtime instead of blaming the network
    Given the Antigravity runtime hangs during startup
    When the user starts Antigravity sign-in
    Then the failure reports that the Antigravity runtime did not respond rather than a network error

  # Upstream #34486: Antigravity install failures hid network errors and unsupported 16 KiB-page Linux kernels.
  @backlog @mc @plugin-antigravity
  Scenario Outline: Antigravity installation names why it could not install
    Given installing Antigravity encounters <cause>
    When the user installs Antigravity
    Then the error clearly names <explanation>

    Examples:
      | cause                                 | explanation                                      |
      | a network or HTTP download failure    | the download or network failure                  |
      | a Linux kernel using 16 KiB pages     | that 16 KiB-page Linux kernels are not supported |
  # Upstream #35171: Antigravity's binary path override did not expand a leading "~/" to the
  # user's home directory (Kiro and fx are not shipped as built-in providers in HAL-C2).
  @backlog
  Scenario: Antigravity expands a leading tilde in its custom binary path
    Given Antigravity's binary path is set to "~/.local/bin/agy"
    And an executable Antigravity runtime sits at that path in the user's home directory
    When the MC checks Antigravity's status and starts a session
    Then Antigravity is detected as installed and runs from the expanded home path

  # Upstream #21249: managed Antigravity installs stayed stuck on the pinned version; fresh
  # installs still use the pinned release, while installed runtimes can update to a newer
  # verified upstream release and Reinstall does not downgrade.
  @backlog @desktop
  Scenario: A managed Antigravity install can update past its pinned version without downgrading on reinstall
    Given a fresh managed Antigravity install starts on the pinned SHA-256-verified release
    And a newer upstream Antigravity release is available from Google's release host and allowed by the manifest
    When the user checks Antigravity in Settings
    Then "Update Antigravity" is offered and updates the managed install after verifying the ACP handshake
    And a release from an unexpected host or withdrawn by the manifest is rejected
    And clicking Reinstall after updating re-checks the active version instead of downgrading to the pin

  # Upstream #32182: large skill bodies leave Antigravity's discovery budget intact.
  @backlog
  Scenario: Large skill bodies leave Antigravity's discovery budget intact
    Given the skill descriptions fit the scan budget but their bodies exceed it
    When Antigravity discovers skills
    Then all their names and descriptions are available

  # Upstream #35409: managed Antigravity was pinned to an older ACP release without native /goal support and did not use Google's native CLI release channel.
  @backlog @mc @plugin-antigravity
  Scenario: Managed Antigravity installs and updates from the native CLI release channel
    Given Antigravity uses a managed installation with an existing login and conversation history
    When the MC installs or updates the managed Antigravity runtime
    Then it downloads a checksum-verified release from the native CLI channel and launches "agy acp"
    And the existing profile directory, login and conversation history are preserved

  # Upstream #35409: Antigravity native /goal capability negotiation and unsupported goal-control guidance.
  @backlog @mc @plugin-antigravity
  Scenario: Antigravity advertises native goals and explains how to stop an active goal
    Given an Antigravity runtime advertises native "/goal" support during startup
    When a session finishes capability negotiation
    Then native goal support is recorded for the thread
    And an unsupported goal-stop control fails with guidance to interrupt the running turn before asking Antigravity to stop the goal
