# Sources:
#   https://github.com/pingdotgg/t3code/pull/37892
#   https://github.com/pingdotgg/t3code/pull/39522
#   https://github.com/pingdotgg/t3code/pull/39480
#   https://github.com/pingdotgg/t3code/pull/32363
#   https://github.com/pingdotgg/t3code/pull/35916
#   https://github.com/pingdotgg/t3code/pull/28277
#   https://github.com/pingdotgg/t3code/pull/35209
#   https://github.com/pingdotgg/t3code/pull/36929
#   https://github.com/pingdotgg/t3code/pull/37004
#   https://github.com/pingdotgg/t3code/pull/27733
#   https://github.com/pingdotgg/t3code/pull/27511
#   https://github.com/pingdotgg/t3code/pull/26770
#   https://github.com/pingdotgg/t3code/pull/16316
#   https://github.com/pingdotgg/t3code/pull/15395
#   https://github.com/pingdotgg/t3code/pull/19219
#   https://github.com/pingdotgg/t3code/pull/19362
#   https://github.com/pingdotgg/t3code/pull/11059
#   https://github.com/pingdotgg/t3code/pull/16353
#   https://github.com/pingdotgg/t3code/pull/15876
#   https://github.com/pingdotgg/t3code/pull/14781
#   docs/user/source-control.md (providers, CLI and auth setup, clone via Add Project, Publish Repository)
#   packages/contracts/src/sourceControl.ts (SourceControlDiscoveryResult, SourceControlRepositoryLookupInput, SourceControlCloneRepositoryInput, SourceControlPublishRepositoryInput)
#   packages/contracts/src/rpc.ts (server.discoverSourceControl, sourceControl.lookupRepository, sourceControl.cloneRepository, sourceControl.publishRepository, projectClone.start, projectClone.retry, projectClone.cancel, subscribeProjectClones)
#   apps/server-ex/lib/hal_c2/source_control.ex
#   apps/server-ex/lib/hal_c2/source_control/forgejo.ex (fj preferred over tea)
#   apps/server/src/sourceControl/ForgejoSourceControlProvider.ts (discovery probe, createRepository)
#   apps/server/src/sourceControl/ForgejoCli.ts (fj keys.json logins, subpath servers left to tea)
#   apps/server/src/sourceControl/SourceControlProviderDiscovery.ts, SourceControlProviderRegistry.ts,
#     gitHubAuthStatus.ts, gitLabAuthStatus.ts, GitHubSourceControlProvider.ts,
#     GitLabSourceControlProvider.ts, AzureDevOpsSourceControlProvider.ts (remote choice, probes, accounts)
#   apps/server/src/sourceControl/BitbucketApi.ts, BitbucketSourceControlProvider.ts (trusted origin, paging)
#   apps/server/src/sourceControl/GitLabCli.ts (createRepository namespaces), AzureDevOpsCli.ts (createRepository projects)
#   packages/shared/src/sourceControl.ts (the host of a remote read from its address)
#   apps/server-ex/lib/hal_c2/project_clones.ex
#   apps/web/src/components/GitActionsControl.tsx (publish repository)
#   packages/qml/HalC2/Bricks/GitActions.qml (Publish repository)
#   apps/tui/src/features.backlog.test.ts (repository-setup-publishing)
#   https://github.com/pingdotgg/t3code/pull/21325
#   https://github.com/pingdotgg/t3code/pull/22246
#   https://github.com/pingdotgg/t3code/pull/26176
#   https://github.com/pingdotgg/t3code/pull/29688
#   https://github.com/pingdotgg/t3code/pull/30142
#   https://github.com/pingdotgg/t3code/pull/29457
#   https://github.com/pingdotgg/t3code/pull/32681
#   https://github.com/pingdotgg/t3code/pull/33439
#   https://github.com/hal-c2/hal-c2/issues/1851
#   https://github.com/pingdotgg/t3code/pull/34857
#   https://github.com/pingdotgg/t3code/pull/36290
#   https://github.com/pingdotgg/t3code/pull/36547

Feature: Finding hosting tools, cloning and publishing repositories
  The MC finds which version control and hosting tools it can use and whether they are
  signed in. It clones repositories into new projects and publishes local ones to a host.

  Background:
    Given a connected environment

  @mc
  Scenario Outline: The MC reports each tool it finds
    Given <tool> is installed and signed in on the MC's machine
    When the user asks which source control tools are available
    Then <name> is reported available with its version and signed-in account

    Examples:
      | tool  | name            |
      | git   | Git             |
      | jj    | Jujutsu         |
      | gh    | GitHub          |
      | glab  | GitLab          |
      | tea   | Forgejo / Gitea |
      | az    | Azure DevOps    |

  @mc
  Scenario: A missing tool comes with how to install it
    Given the GitHub CLI is not installed
    When the user asks which source control tools are available
    Then GitHub is reported missing with how to install the GitHub CLI

  @mc
  Scenario: A tool that is not signed in says how to sign in
    Given the GitHub CLI is installed but not signed in
    When the user asks which source control tools are available
    Then GitHub is reported not authenticated and the user is told to run gh auth login

  # hal-c2#3894: the check asks every server the CLI knows, and sent each one the token.
  @mc @priority-high
  Scenario Outline: A sign-in check sends a token from the environment to its own server alone
    Given the login of <tool> on "git.example.org" has expired
    And the MC's environment has a <tool> token for "git.example.com"
    When the user asks which source control tools are available
    Then "git.example.org" is asked without that token
    And <name> is reported signed in to "git.example.com"

    Examples:
      | tool | name   |
      | gh   | GitHub |
      | glab | GitLab |

  # Upstream #27733: GitHub reads sent the GitHub CLI's placeholder token straight to GitHub, past its configured Unix socket.
  @backlog @mc @plugin-github @priority-low
  Scenario: GitHub requests go through the Unix socket the GitHub CLI is set to use
    Given the GitHub CLI is set to reach GitHub through a credential proxy's Unix socket
    When the user opens the pull requests of a GitHub project
    Then the MC's GitHub requests go through that socket
    And the pull requests are listed

  # Upstream #27511: an expired glab login failed as "GitLab CLI command failed.", and the pull
  # request list only said it could not load.
  @mc
  Scenario: An expired GitLab CLI login says to sign in again
    Given the GitLab CLI's login can no longer be renewed and glab answers "invalid_grant"
    When the user opens the pull requests of a GitLab project
    Then the user is told "GitLab CLI is not authenticated. Run `glab auth login` and retry."
    But a glab network failure is not reported as a sign-in problem

  @mc
  Scenario: Bitbucket is found through its environment variables
    Given the MC was started with a Bitbucket access token in its environment
    When the user asks which source control tools are available
    Then Bitbucket is reported available and signed in

  @mc
  Scenario Outline: The Forgejo CLI is preferred over tea
    Given both fj and tea are installed and fj holds a login for "<server>"
    When the user asks which source control tools are available
    Then Forgejo is reported through <cli>

    Examples:
      | server                  | cli |
      | codeberg.org            | fj  |
      | git.example.com/forgejo | tea |

  # Legacy: apps/server/src/sourceControl/ForgejoCli.ts (matchForgejoLogin, resolveTarget)
  @mc @priority-high
  Scenario Outline: A Forgejo login is chosen by the address of the checkout's remote
    Given the Forgejo CLIs hold <logins>
    When the MC reads a Forgejo repository whose remote is <remote>
    Then <outcome>

    Examples:
      | logins                                                           | remote                                      | outcome                                         |
      | one login for "git.example.com"                                  | an https address on "git.example.com"       | that login is used                              |
      | one login for "git.example.com" with the SSH alias "ssh.example" | an SSH address on "ssh.example"             | that login is used                              |
      | two logins for "git.example.com", one of them the default        | an https address on "git.example.com"       | the default login is used                       |
      | two logins for "git.example.com", neither the default            | an https address on "git.example.com"       | the user is told to choose a default login      |
      | logins for two servers                                           | an https address on a third server          | the user is told no matching login was found    |
      | a login for "git.example.com/forgejo"                            | an address on "git.example.com/other"       | the user is told no matching login was found    |

  # Upstream #35916: a login for the root of a host hid the login for an instance mounted below it,
  # so the repository had "No matching Forgejo login".
  @mc @backlog
  Scenario Outline: The Forgejo login mounted deepest on the remote's path is used
    Given the Forgejo CLIs hold a login for "forge.example" and one for "forge.example/gitea"
    When the MC reads a Forgejo repository whose remote is "<remote>"
    Then the login for "<login>" is used

    Examples:
      | remote                                     | login               |
      | https://forge.example/gitea/acme/app.git   | forge.example/gitea |
      | https://forge.example/acme/app.git         | forge.example       |

  # Legacy: apps/server/src/sourceControl/ForgejoCli.ts (listLogins, publicLogins)
  @mc @priority-high
  Scenario: The Forgejo CLI is read for its servers and tokens from its own storage
    Given the Forgejo CLI is signed in to "codeberg.org" and stores its tokens in its data folder
    When the MC reads a repository on "codeberg.org"
    Then the stored token of "codeberg.org" is used for the request
    And the server is reached over https unless the checkout's remote is an explicit http address of that server

  # Legacy: apps/server/src/sourceControl/ForgejoCli.ts (readKeys, listLogins: missing-cli)
  @mc @priority-high
  Scenario Outline: Credentials of a Forgejo CLI that is unusable are reported or ignored
    Given <state>
    When the MC reads a Forgejo repository
    Then <outcome>

    Examples:
      | state                                                          | outcome                                                                 |
      | the Forgejo CLI's stored credentials cannot be read            | the user is told "Could not read fj authentication storage."            |
      | the Forgejo CLI's stored credentials are damaged               | the user is told "fj authentication storage is invalid. Authenticate again with fj." |
      | stored credentials remain from an uninstalled Forgejo CLI and the Gitea CLI has a login | the Gitea CLI's login is used |
      | the Forgejo CLI has no credentials for the server after it renewed them | the user is told "fj has no credentials for this server. Authenticate again with fj." |

  # Legacy: apps/server/src/sourceControl/SourceControlDiscovery.test.ts (falls back to tea when fj is missing or has no account for this server)
  @mc @priority-low
  Scenario Outline: A Forgejo read falls back to the Gitea CLI only when the Forgejo CLI has no account for the server
    Given <state>
    When the MC reads a Forgejo repository on "git.example.com"
    Then the read goes through <cli>

    Examples:
      | state                                                                                 | cli                |
      | the Forgejo CLI is not installed and the Gitea CLI has a login for the server         | the Gitea CLI      |
      | the Forgejo CLI has no login for the server and the Gitea CLI has one                 | the Gitea CLI      |
      | the Forgejo CLI has a login for the server and the Gitea CLI has one too              | the Forgejo CLI    |

  # Legacy: apps/server/src/sourceControl/SourceControlDiscovery.test.ts (a configured fj account owns its requests, including authentication errors)
  @mc @priority-low
  Scenario: A refusal on a server the Forgejo CLI is signed in to is reported as it is
    Given the Forgejo CLI has a login for "git.example.com" and the Gitea CLI has one too
    And "git.example.com" refuses the Forgejo CLI's token
    When the MC reads a Forgejo repository on "git.example.com"
    Then the user is told the refusal
    And the Gitea CLI is not tried

  # Legacy: apps/server/src/sourceControl/SourceControlDiscovery.test.ts (handles fj mutation statuses without retrying failures)
  @mc @priority-low
  Scenario: A failed change to a Forgejo server is not repeated through another account or tool
    Given the Forgejo CLI and the Gitea CLI both have a login for "git.example.com"
    When the MC posts a comment on "git.example.com" and the server answers with a failure
    Then the user is told the failure
    And the comment is not sent again

  # Legacy: apps/server/src/sourceControl/SourceControlDiscovery.test.ts (rejects HTTP failures even when tea exits successfully)
  @mc @priority-low
  Scenario: A Forgejo server's failure counts even when the Gitea CLI itself ends well
    Given the Gitea CLI's request to the server is answered with an HTTP error but the CLI exits without an error
    When the MC reads a Forgejo repository
    Then the read fails with the server's error

  # Legacy: apps/server/src/sourceControl/ForgejoCli.ts (authenticateFj)
  @mc @priority-high
  Scenario: An expired Forgejo token is renewed by the Forgejo CLI and not asked for again for half a minute
    Given the Forgejo CLI holds an expired token for "codeberg.org"
    When the MC reads two repositories there within half a minute
    Then the Forgejo CLI is asked to renew its token once
    And both reads use the renewed token

  # Legacy: apps/server/src/sourceControl/ForgejoCli.ts (resolveTarget: owner of a bare repository name)
  @mc @priority-high
  Scenario Outline: A Forgejo repository named without its owner belongs to the signed-in account
    Given the Forgejo CLI is signed in to "codeberg.org" as "ada"
    When the user looks up <repository> on Forgejo
    Then the repository read is "<read>"

    Examples:
      | repository      | read          |
      | "notes"         | ada/notes     |
      | "acme/notes"    | acme/notes    |
      | "a/b/c"         | nothing, the user is told to specify owner/repository or the full server URL |

  # Legacy: apps/server/src/sourceControl/ForgejoCli.ts (requestFj, api: server mounted under a path)
  @mc @priority-high
  Scenario: A Forgejo server under a path prefix is read through its own prefix
    Given the Forgejo CLI is signed in to "git.example.com/forgejo"
    When the MC reads the repository "acme/notes" there
    Then the request goes to the server's api below "git.example.com/forgejo"
    And the repository is named "acme/notes" without the prefix

  # Legacy: apps/server/src/sourceControl/ForgejoCli.ts (requestFj: errors, limits)
  @mc @priority-high
  Scenario Outline: A Forgejo server's refusal is reported in the user's words
    Given the repository is read through <cli>
    And the Forgejo server answers with <answer>
    When the MC reads a Forgejo repository
    Then the user is told "<message>"

    Examples:
      | cli      | answer                      | message                                                                             |
      | fj       | "not found"                 | Forgejo repository or pull request was not found.                                   |
      | tea      | "not found"                 | Forgejo repository or pull request was not found.                                   |
      | tea      | "unauthorized" or "forbidden" | Forgejo denied access. Check this server's `tea login` credentials and permissions. |
      | tea      | "too many requests"         | Forgejo API rate limit exceeded.                                                    |

  # Legacy: apps/server/src/sourceControl/ForgejoCli.ts (requestFj: manual redirects, 8 MiB cap, 30 s timeout)
  @mc @priority-high
  Scenario Outline: A Forgejo server's odd answer is not trusted when the MC calls its API itself
    Given the repository is read through fj
    And the Forgejo server <answer>
    When the MC reads a Forgejo repository
    Then <outcome>

    Examples:
      | answer                             | outcome                                                                            |
      | answers with more than 8 MB        | the user is told "Forgejo returned an oversized or invalid response."              |
      | answers with text that is invalid  | the user is told "Forgejo returned an oversized or invalid response."              |
      | redirects to another server        | the redirect is not followed and the token is not sent there                       |
      | does not answer within 30 seconds  | the user is told "Forgejo API request failed or timed out."                        |

  # Legacy: apps/server/src/sourceControl/ForgejoCli.ts (execute: missing-cli)
  @mc @priority-high
  Scenario: Forgejo without either command line tool says what to install
    Given neither the Forgejo CLI nor the Gitea CLI is installed
    When the MC reads a Forgejo repository
    Then the user is told to install the Forgejo CLI 0.6 or later or the Gitea CLI 0.16 or later

  @mc @priority-high
  Scenario: Forgejo with fj installed but no login for the server says how to sign in
    Given the Forgejo CLI is installed with no login for the server and the Gitea CLI is not installed
    When the MC reads a Forgejo repository
    Then the user is told "No matching Forgejo login. Use `fj auth login`, `fj auth add-token`, or `tea login add` for this server; choose a default when multiple tea accounts match."

  # Legacy: apps/server/src/sourceControl/SourceControlProviderDiscovery.ts (selectRemote)
  @mc
  Scenario Outline: The host of a checkout is read from the most telling remote
    Given the checkout's remotes are <remotes>
    When the user asks which host the checkout is on
    Then the host is the one of <chosen>

    Examples:
      | remotes                                                         | chosen                |
      | "origin" on GitLab and "backup" on GitHub                       | "origin"              |
      | "backup" on an unknown server and "mirror" on GitHub, no origin | "mirror"              |
      | "backup" on an unknown server and "mirror" on another unknown  | "backup", the first   |

  # Upstream #16316: git lists a partial clone's remotes with a filter such as "[blob:none]", and
  # those lines were not read.
  @mc @priority-low
  Scenario: A partial clone's remotes are read like any other
    Given the checkout is a partial clone of "https://github.com/acme/shop.git" made with a blob filter
    When the user asks which host the checkout is on
    Then the host is reported as GitHub for "acme/shop"
    And "origin" is listed among the checkout's remotes

  # Upstream #26176: a lookup for "evil.com#.ghe.com/o/n" passed the ".ghe.com" check and sent the
  # GitHub token to api.evil.com; a host that is not a plain host name is refused.
  @mc @priority-high
  Scenario Outline: A repository lookup on a host that is not a plain host name sends no token
    Given the MC has a GitHub token
    When a client looks up the repository "<selector>"
    Then the lookup is refused as a repository it cannot read
    And no request carrying the token leaves the MC

    Examples:
      | selector                  |
      | evil.com#.ghe.com/o/n     |
      | evil.com?.ghe.com/o/n     |
      | user@evil.com.ghe.com/o/n |

  # Upstream #39480: gh hands the enterprise token to any host it is asked about but github.com.
  @backlog @mc @priority-high
  Scenario Outline: The GitHub Enterprise token is sent only to the host it is for
    Given "GH_HOST" is "github.acme.com" and "<variable>" is set for the MC
    When a client looks up a repository on "github.other.com"
    Then no request to "github.other.com" carries that token
    And a host the user signed in to with the GitHub CLI still gets its own token

    Examples:
      | variable                |
      | GH_ENTERPRISE_TOKEN     |
      | GITHUB_ENTERPRISE_TOKEN |

  # Upstream #39522: glab before 1.131 sends the token in its environment to whatever host a command
  # names.
  @backlog @mc @priority-high
  Scenario Outline: The GitLab token is sent only to GitLab's default host
    Given "<variable>" is set for the MC and "GITLAB_HOST" is not
    When a client looks up a repository on "gitlab.other.com", or a link to one is previewed
    Then no request to "gitlab.other.com" carries that token
    And a host the user signed in to with the GitLab CLI still gets its own token

    Examples:
      | variable            |
      | GITLAB_TOKEN        |
      | GITLAB_ACCESS_TOKEN |
      | OAUTH_TOKEN         |

  # hal-c2#3894: the lookup sent GH_ENTERPRISE_TOKEN or GITLAB_TOKEN to whichever server it named.
  @mc @priority-high
  Scenario Outline: A repository lookup on another server is not given the environment's token
    Given the MC's environment has a <tool> token for "git.example.com"
    When the user looks up "https://git.example.net/acme/app" on <name> with only that token
    Then the token is not sent to "git.example.net"
    And the user is told that they are not signed in to "git.example.net"

    Examples:
      | tool | name   |
      | gh   | GitHub |
      | glab | GitLab |

  # Legacy: packages/shared/src/sourceControl.ts (detectSourceControlProviderFromRemoteUrl, isSshRemoteUrl)
  @mc
  Scenario Outline: A remote is told apart by its host name, however the address is written
    Given the checkout's only remote is "<remote>"
    When the user asks which host the checkout is on
    Then the host is reported as "<host>"

    Examples:
      | remote                                          | host                  |
      | https://github.com/acme/app.git                 | GitHub                |
      | git@github.com:acme/app.git                     | GitHub                |
      | git@github.mycorp.example:acme/app.git          | GitHub Self-Hosted    |
      | ssh://git@gitlab.mycorp.example/acme/app.git    | GitLab Self-Hosted    |
      | https://bitbucket.org/acme/app.git              | Bitbucket             |
      | https://bitbucket.mycorp.example/acme/app.git   | Bitbucket Self-Hosted |
      | git@ssh.dev.azure.com:v3/org/project/app        | Azure DevOps          |
      | https://org.visualstudio.com/project/_git/app   | Azure DevOps          |
      | https://codeberg.org/acme/app.git               | Forgejo               |
      | https://git.gitea.mycorp.example/acme/app.git   | Forgejo               |
      | https://git.example.test/acme/app.git          | git.example.test      |

    # Upstream #29457: git reads "host:path" with no user as an SSH remote, taking the user from the
    # SSH config, but no host was found in it, so its pull requests never listed.
    Examples:
      | remote                           | host               |
      | github.com:acme/app.git          | GitHub             |
      | gitlab.mycorp.example:acme/app   | GitLab Self-Hosted |

    # Upstream #19362: "*.ghe.com" remotes are GitHub by their name; "ghe.com" itself is not.
    Examples:
      | remote                                          | host                  |
      | https://acme.ghe.com/acme/app.git               | GitHub                |
      | https://ghe.com/acme/app.git                    | ghe.com               |

    # Upstream #22246: a per-account SSH alias such as "github.com-work" asked for the alias's
    # credentials and skipped pull request sync.
    Examples:
      | remote                                          | host                     |
      | git@github.com-work:acme/app.git                | GitHub                   |
      | ssh://git@github.com-work/acme/app.git          | GitHub                   |
      | git@github.com-evil.example:acme/app.git        | github.com-evil.example  |
      | https://github.com-work/acme/app.git            | github.com-work          |

  # Upstream #37892: a remote on Bitbucket Cloud's own SSH hosts was called self-hosted.
  @mc @backlog
  Scenario Outline: A remote on Bitbucket's SSH hosts is a Bitbucket repository
    Given the checkout's only remote is "<remote>"
    When the user asks which host the checkout is on
    Then the host is reported as "Bitbucket"
    And its pull requests are those of "https://bitbucket.org/acme/app"

    Examples:
      | remote                                             |
      | git@ssh.bitbucket.org:acme/app.git                 |
      | ssh://git@altssh.bitbucket.org:443/acme/app.git    |

  # Upstream #32363: a GitCafe remote over SSH with no user in its address was recognised as
  # GitCafe, but every action on it failed with no repository found.
  @mc @backlog @priority-low
  Scenario Outline: A GitCafe remote that names no SSH user is read
    Given the checkout's only remote is "<remote>"
    When the user opens its pull requests
    Then the pull requests of "team/project" on git.cafe are read

    Examples:
      | remote                                |
      | ssh://git.cafe/team/project.git       |
      | ssh://git.cafe:2222/team/project.git  |

  # Upstream #15395: a self-hosted GitLab without "gitlab" in its name stayed unknown, so linking a bare merge request number asked for a full URL.
  # Legacy: apps/server/src/sourceControl/SourceControlProviderDiscovery.ts (refineUnknownRemote), gitLabAuthStatus.ts
  @mc @priority-low
  Scenario Outline: A self-hosted server is recognised only when the user is signed in to it
    Given the checkout's remote is on "<server>", which is not a well-known host
    And <login>
    When the user asks which host the checkout is on
    Then the host is reported as <host>

    Examples:
      | server           | login                                      | host                  |
      | git.example.com  | the GitLab CLI has a login for it          | "GitLab Self-Hosted"  |
      | git.example.com  | the Forgejo CLI has a login for it         | Forgejo               |
      | git.example.com  | no hosting tool has a login for it         | unknown               |

  @mc @priority-low
  Scenario Outline: A GitHub Enterprise server the GitHub CLI knows is recognised
    Given the checkout's remote is on "ghe.example.com", which is not a well-known host
    And the GitHub CLI lists "ghe.example.com" with <account>
    When the user asks which host the checkout is on
    Then the host is reported as "GitHub Self-Hosted"
    And the checkout's pull requests are listed from "ghe.example.com", not github.com

    Examples:
      | account            |
      | a working login    |
      | an expired login   |

  # hal-c2#3895: only an address with "github.com" somewhere in it was asked about as GitHub's.
  @mc @priority-low
  Scenario: A branch on a GitHub Enterprise server shows its pull request
    Given the checkout's remote is on "code.example.com", which is not a well-known host
    And the GitHub CLI lists "code.example.com" with a working login
    And the checkout's branch has a pull request there
    When the user looks at the checkout
    Then that pull request is shown, read from "code.example.com"

  # hal-c2#3895
  @mc @priority-low
  Scenario: A server that only has GitHub's name in its address is not asked as GitHub
    Given the checkout's remote is on "github.com.evil.example", which is not a well-known host
    And the GitHub CLI lists "github.com" with a working login
    And the checkout's branch has a pull request there
    When the user looks at the checkout
    Then no pull request is shown and GitHub is asked for none

  # Legacy: apps/server/src/sourceControl/GitLabSourceControlProvider.test.ts (mixed-case provider hosts), gitLabAuthStatus.ts (ports, single-label names)
  @mc @priority-low
  Scenario Outline: A self-hosted GitLab is recognised however its name is written
    Given the checkout's remote is on "<remote host>", which is not a well-known host
    And the GitLab CLI has a login for "<login host>"
    When the user asks which host the checkout is on
    Then the host is reported as "GitLab Self-Hosted"

    Examples:
      | remote host             | login host              |
      | Self-Hosted.Example.Test | self-hosted.example.test |
      | localhost:8080          | localhost:8080          |
      | selfhosted              | selfhosted              |

  # Legacy: apps/server/src/sourceControl/SourceControlProviderDiscovery.ts (probe timeouts, detection cache)
  @mc
  Scenario Outline: A hosting tool that does not answer in time is reported without holding up the rest
    Given <tool> takes longer than <limit> to answer when probed
    When the user asks which source control tools are available
    Then <tool> is reported unavailable without its version or account
    And the other tools are reported as usual

    Examples:
      | tool        | limit      |
      | the GitHub CLI | 5 seconds  |
      | the Azure CLI  | 20 seconds |

  # Legacy: apps/server/src/sourceControl/SourceControlProviderDiscovery.ts (cached results)
  @mc
  Scenario: Asking again within moments reuses the answer but a failure is asked again
    Given the user asked which source control tools are available a moment ago
    When the user asks again within a few seconds
    Then the earlier answer is returned without probing the tools again
    But a tool that failed to answer is probed again

  # Legacy: apps/server/src/sourceControl/gitHubAuthStatus.ts (minimum gh version, active account)
  @mc
  Scenario: A GitHub CLI too old to list its accounts says it needs updating
    Given the GitHub CLI on the MC's machine is older than version 2.81
    When the user asks which source control tools are available
    Then GitHub is reported with a note that the GitHub CLI must be updated to list its accounts

  # Legacy: apps/server/src/sourceControl/gitHubAuthStatus.ts, gitLabAuthStatus.ts
  @mc
  Scenario: The active account is the one shown when several are signed in
    Given the GitHub CLI is signed in to "work" and "home" on the same host and "home" is active
    When the user asks which source control tools are available
    Then GitHub is reported with the account "home"

  # Legacy: apps/server/src/sourceControl/gitHubAuthStatus.ts (token lines removed)
  @mc
  Scenario: A token printed by a hosting tool never reaches clients
    Given the GitHub CLI's status output includes a line with the token
    When the user asks which source control tools are available
    Then the account detail shown to the client has no token line

  # Legacy: apps/server/src/sourceControl/SourceControlProviderRegistry.ts (resolveLink), GitHubSourceControlProvider.ts, GitLabSourceControlProvider.ts
  @mc
  Scenario: A pasted link is resolved with the user's credentials only on github.com and gitlab.com
    When the user pastes a link to a pull request on a host that is not github.com or gitlab.com
    Then the link is not looked up with the signed-in tools' credentials

  # Legacy: apps/server/src/sourceControl/BitbucketApi.ts (trusted origin, redirects)
  @mc @priority-low
  Scenario: A Bitbucket answer that points at another server is not followed
    Given a Bitbucket answer links to the next page or a redirect on a different host
    When the MC reads the list
    Then the link is not followed and no Bitbucket credential is sent there
    And the user is told "The response pointed at that host, outside the configured Bitbucket."

  # Legacy: apps/server/src/sourceControl/BitbucketApi.ts (MAX_REDIRECTS, manual redirects)
  @mc @priority-low
  Scenario: Bitbucket redirects on the same server are followed a few times only
    Given Bitbucket redirects a request more times than the MC allows
    When the MC makes the request
    Then the request fails instead of following the redirects forever

  # Legacy: apps/server/src/sourceControl/BitbucketApi.ts (pagelen clamp, sort, bounded bodies)
  @mc @priority-low
  Scenario: Bitbucket lists are limited and most recently updated first
    When the MC lists Bitbucket pull requests asking for 500 at a time
    Then at most 50 are asked for, the most recently updated first
    And a Bitbucket answer larger than the allowed size is refused

  # Legacy: apps/server/src/sourceControl/BitbucketApi.ts, BitbucketSourceControlProvider.ts (default branch, clone URL)
  @mc @backlog @priority-low
  Scenario Outline: A Bitbucket repository's default branch and clone address follow its settings
    Given <model>
    And the checkout's origin uses <protocol>
    When the user looks up the repository
    Then the default branch is <branch>
    And the clone address uses <protocol>

    Examples:
      | model                                                           | protocol | branch                       |
      | its branching model names "develop" as the development branch   | ssh      | "develop"                    |
      | its branching model has no development branch                   | https    | the repository's main branch |

  @mc
  Scenario Outline: Looking up a repository on a host
    When the user looks up "<repository>" on <host>
    Then the repository's name, web address and clone addresses are returned

    Examples:
      | host   | repository |
      | GitHub | acme/shop  |
      | GitLab | acme/infra |

  # Upstream #21325: ".git" was dropped only at the very end, so "web.git/" and "web.git?tab=readme"
  # looked up "acme/web.git" and found nothing. The pasted host is kept for every host,
  # github.com included (#1851): without it, `gh` would read the repository on its
  # default host — GH_HOST's, or a sole Enterprise login's. The user has that login here: a
  # server they are not signed in to is refused before `gh` is asked (hal-c2#3894).
  @mc
  Scenario Outline: A pasted GitHub address ending in ".git" with more after it names the repository
    Given the GitHub CLI is signed in to "github.example.com"
    When the user looks up "<pasted>" on GitHub
    Then the repository "<repository>" is looked up

    Examples:
      | pasted                                     | repository       |
      | https://github.com/acme/web.git/           | github.com/acme/web |
      | https://github.com/acme/web.git?tab=readme | github.com/acme/web |
      | acme/web.git/                              | acme/web         |
      | github.com/acme/web.git                    | github.com/acme/web |
      | acme/web.git.git                           | acme/web.git     |
      | https://github.example.com/acme/web.git/   | github.example.com/acme/web |
      | github.example.com/acme/web                | github.example.com/acme/web |

  @mc
  Scenario Outline: Looking up, cloning and publishing on other hosts
    When the user looks up "acme/shop" on <host>
    Then the repository's name, web address and clone addresses are returned

    Examples:
      | host         |
      | Forgejo      |
      | Azure DevOps |
      | Bitbucket    |

  @mc
  Scenario Outline: Cloning over the protocol the user chose
    When the user clones "acme/shop" from GitHub over <protocol>
    Then the clone uses the repository's <protocol> address

    Examples:
      | protocol |
      | ssh      |
      | https    |

  @mc
  Scenario: Cloning needs something to clone
    When the user clones without naming a repository or address
    Then the user is told "A repository or remote URL is required."

  @mc
  Scenario: A cloned project is usable at once and shows its progress
    When the user adds a project by cloning "https://github.com/acme/shop"
    Then the project appears straight away
    And the clone's progress is streamed until the files are in place

  @mc
  Scenario: Cancelling a clone
    Given a clone of "acme/shop" is in progress
    When the user cancels it
    Then the clone stops and is reported as cancelled

  @mc
  Scenario: Retrying a failed clone
    Given the clone of "acme/shop" failed because the network dropped
    When the user retries it
    Then the clone starts again into the same project

  @mc
  Scenario: A failed clone waits for the user while a finished one goes away
    Given one clone finished and another failed
    When some time passes
    Then the finished clone is no longer reported
    But the failed clone is still reported until it is retried

  @mc
  Scenario Outline: Publishing a local repository
    Given the project "notes" is a git repository with commits and no remote
    When the user publishes "notes" to <host> as a <visibility> repository
    Then the repository is created on <host> as <visibility>
    And it is added as the remote and the current branch is pushed and tracked

    Examples:
      | host   | visibility |
      | GitHub | private    |
      | GitHub | public     |
      | GitLab | private    |

  @mc
  Scenario: Publishing a repository with nothing to push only adds the remote
    Given the project "notes" is a git repository with no commits
    When the user publishes "notes" to GitHub
    Then the repository is created and added as the remote
    And the result says the remote was added without pushing

  # Upstream #26770: the Forgejo CLI's sign-in check read the empty repository and failed before reaching the server.
  @mc @priority-low
  Scenario: A repository with no commits can be published to Forgejo
    Given the project "notes" is a git repository with no commits
    And the Forgejo CLI is signed in to "codeberg.org"
    When the user publishes "notes" to Forgejo on "codeberg.org"
    Then the repository is created and added as the remote
    And Forgejo is not reported as signed out

  # Upstream #19219: a publish whose first push failed said only that it could not be completed,
  # and publishing again failed too.
  @mc
  Scenario: A publish whose first push fails says what to do next
    Given the user publishes "notes" to GitHub over SSH
    And GitHub refuses the user's SSH key
    When the repository is created but the first push fails
    Then the user is told the repository was created and the push was refused
    And they are told to push again rather than publish again
    And they are given the command that switches the remote to HTTPS

  # Upstream #30142: a publish that chose SSH itself left an SSH remote the machine's key could not
  # use, so every later fetch failed too.
  @mc
  Scenario Outline: A publish over SSH the host refuses falls back to HTTPS unless the user chose SSH
    Given the user publishes "notes" to GitHub <choice>
    And GitHub refuses the user's SSH key
    When the repository is created and the first push is refused
    Then <outcome>

    Examples:
      | choice                       | outcome                                                                  |
      | without choosing a protocol  | the remote is switched to the HTTPS address and the push is tried again  |
      | choosing SSH                 | the publish says the push was refused, as before                         |

  # Upstream #29688: status refreshed only when the whole publish succeeded, so Git actions still
  # offered Publish, which would create the repository again.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A publish whose first push fails still shows the new remote
    Given the user publishes "notes" to GitHub over SSH
    When the repository is created and added as "origin" but the first push fails
    Then the project's Git actions offer to push to "origin" rather than to publish
    And "notes" is grouped with other checkouts of its new repository

  # Legacy: apps/server/src/sourceControl/SourceControlRepositoryService.ts (publishRepository: selectRemoteUrl)
  @mc @priority-high
  Scenario Outline: A published repository is added as a remote over the protocol the user chose
    Given the project "notes" is a git repository with commits and no remote
    When the user publishes "notes" to GitHub choosing <protocol>
    Then the remote added to "notes" uses the <protocol> address of the new repository

    Examples:
      | protocol |
      | https    |
      | ssh      |

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (ensureRemote), SourceControlRepositoryService.ts (publishRepository)
  @mc
  Scenario Outline: A published repository is added under the remote name the user chose
    Given the project "notes" is a git repository with commits
    And <existing>
    When the user publishes "notes" to GitHub with the remote name "backup"
    Then <outcome>

    Examples:
      | existing                                                              | outcome                                                          |
      | it has no remote                                                      | the remote is added as "backup"                                  |
      | it already has a remote "backup" that points at another repository    | the remote is added as "backup-1" and "backup" is not changed    |
      | it already has the remote "mirror" that points at the new repository | "mirror" is used and no remote is added                          |

  # A push to that remote would go to the other repository.
  @mc
  Scenario: Publishing leaves alone a remote that pushes to another repository
    Given the project "notes" is a git repository with commits
    And its remote "backup" points at the new repository but pushes to another
    When the user publishes "notes" to GitHub with the remote name "backup"
    Then the remote is added as "backup-1" and "backup" is not changed

  # Legacy: apps/server/src/sourceControl/SourceControlRepositoryService.ts (publishRepository: createRepository fails first)
  @mc
  Scenario: A repository the host refuses to create leaves the checkout as it was
    Given the project "notes" is a git repository with commits and no remote
    And GitHub refuses the repository name
    When the user publishes "notes" to GitHub
    Then the user is told why GitHub refused it
    And "notes" still has no remote

  # Legacy: apps/server/src/sourceControl/GitLabCli.ts (createRepository, parseRepositoryPath)
  # Legacy: apps/server/src/sourceControl/AzureDevOpsCli.ts (createRepository, parseRepositorySpecifier)
  @mc
  Scenario Outline: A repository is published into the group or project named before its name
    Given the project "notes" is a git repository with commits and no remote
    When the user publishes "notes" to <host> as "<repository>"
    Then the repository is created <where>

    Examples:
      | host         | repository             | where                                         |
      | GitLab       | acme/tools/notes       | in the group "acme/tools"                     |
      | GitLab       | notes                  | under the signed-in user's own namespace      |
      | Azure DevOps | shop/notes             | in the Azure DevOps project "shop"            |
      | Azure DevOps | notes                  | in the project the checkout's tool defaults to |

  # hal-c2#3895: both went to gitlab.com whatever the user was signed in to.
  @mc @priority-low
  Scenario Outline: A GitLab project named without its server is on the one the user is signed in to
    Given the project "notes" is a git repository with commits and no remote
    And the GitLab CLI is signed in to "git.example.org" but not to gitlab.com
    When the user <asks>
    Then only "git.example.org" is asked

    Examples:
      | asks                                         |
      | looks up "acme/notes" on GitLab              |
      | publishes "notes" to GitLab as "acme/notes"  |

  # hal-c2#3895
  @mc @priority-low
  Scenario Outline: A GitLab project that could be on several servers is on none until one is named
    Given the project "notes" is a git repository with commits and no remote
    And the GitLab CLI is signed in to "one.example.org" and "two.example.org" but not to gitlab.com
    When the user <asks>
    Then the user is told to name "one.example.org" or "two.example.org"
    And GitLab is not asked

    Examples:
      | asks                                         |
      | looks up "acme/notes" on GitLab              |
      | publishes "notes" to GitLab as "acme/notes"  |

  # Legacy: apps/server/src/sourceControl/GitLabCli.ts (createRepository: namespace lookup fails)
  @mc
  Scenario: Publishing into a group that cannot be found creates nothing
    Given the project "notes" is a git repository with commits and no remote
    And GitLab has no group "acme/tools"
    When the user publishes "notes" to GitLab as "acme/tools/notes"
    Then the user is told why GitLab refused it
    And "notes" still has no remote

  # Legacy: apps/server/src/sourceControl/AzureDevOpsCli.ts (createRepository: visibility not translated)
  @mc @priority-low
  Scenario: Azure DevOps repositories take their visibility from their project
    Given the project "notes" is a git repository with commits and no remote
    When the user publishes "notes" to Azure DevOps as a public repository
    Then the repository is created and no visibility is asked of Azure DevOps
    And it is as visible as its Azure DevOps project is

  # Legacy: apps/server/src/sourceControl/ForgejoSourceControlProvider.ts (createRepository)
  @mc @priority-low
  Scenario Outline: A Forgejo repository is created under the account or the organization named before its name
    Given the Forgejo CLI is signed in to "codeberg.org" as "ada"
    And the project "notes" is a git repository with commits and no remote
    When the user publishes "notes" to Forgejo as a <visibility> repository named "<repository>"
    Then the repository is created <where>
    And it is created empty and <visibility>

    Examples:
      | visibility | repository  | where                              |
      | private    | ada/notes   | under the signed-in account        |
      | public     | acme/notes  | in the organization "acme"         |

  # Legacy: apps/server/src/sourceControl/BitbucketApi.ts (createRepository, parseBitbucketRepositorySlug)
  @mc @priority-high
  Scenario Outline: A Bitbucket repository is published as workspace and repository
    Given the project "notes" is a git repository with commits and no remote
    When the user publishes "notes" to Bitbucket as a <visibility> repository named "<repository>"
    Then <outcome>

    Examples:
      | visibility | repository   | outcome                                                                                       |
      | private    | acme/notes   | the repository is created in the workspace "acme" as private                                  |
      | public     | acme/notes   | the repository is created in the workspace "acme" as public                                   |
      | private    | notes        | the user is told "Bitbucket repositories must be specified as workspace/repository." and nothing is created |

  # Legacy: apps/server/src/sourceControl/BitbucketApi.ts (authFromConfig, probeAuth)
  @mc @priority-high
  Scenario Outline: Bitbucket's sign-in state follows what the MC was started with
    Given the MC was started with <credentials>
    And Bitbucket <answer> when asked who the account is
    When the user asks which source control tools are available
    Then Bitbucket is reported <state>

    Examples:
      | credentials                                | answer                  | state                                                                              |
      | an access token                            | names the account       | signed in as that account                                                          |
      | an email address and an API token          | names the account       | signed in as that account                                                          |
      | an access token                            | cannot be reached       | configured, with "Bitbucket access token is configured." and no account            |
      | an email address and an API token          | cannot be reached       | configured as the email address, with "Bitbucket API token is configured."         |
      | an email address without an API token      | is not asked            | not authenticated and told which variables to set                                  |
      | nothing                                    | is not asked            | not authenticated and told which variables to set                                  |

  # Legacy: apps/server/src/sourceControl/BitbucketApi.ts (resolveRepository: BitbucketRepositoryRemoteNotFoundError)
  @mc @priority-low
  Scenario: A checkout with no Bitbucket remote cannot be asked about Bitbucket
    Given the checkout "notes" has only a remote that is not on Bitbucket
    When the user looks up its Bitbucket pull requests
    Then the user is told that no Bitbucket repository remote was detected for the checkout

  # Legacy: apps/server/src/sourceControl/GitHubCli.ts (deriveRepositoryCloneUrlsFromCreateOutput)
  @mc
  Scenario: A repository created a moment ago is not looked up before it is used
    Given the project "notes" is a git repository with commits and no remote
    And GitHub has not yet made the new repository visible to lookups
    When the user publishes "notes" to GitHub
    Then the remote is the address GitHub printed when it created the repository
    And the branch is pushed to it

  @desktop @mobile @backlog-mobile
  Scenario: Publishing walks through provider, repository and summary
    Given the project "notes" has no remote
    When the user publishes the repository
    Then the user picks a host, names the repository, picks its visibility and confirms a summary

  @desktop @mobile @backlog-mobile
  Scenario: A host that is not ready is explained before publishing
    Given the GitHub CLI is not signed in
    When the user picks GitHub to publish to
    Then the user is told GitHub is not authenticated and how to fix it

  # Delivered natively (GitController, GitActions' publish dialog); source-control/git-actions.feature runs it in its own words, not these steps.
  @desktop
  Scenario: Starting to publish from the git actions
    Given the project "notes" has commits and no remote
    When the user chooses to publish the repository
    Then publishing begins for "notes"

  @mc
  Scenario: A clone address or folder that starts with a dash is not read as a git option
    When the user clones the repository "--bare" into the folder "-checkout"
    Then both are taken as the repository and the destination
    And the clone does not fail with a git option error

  @mc @priority-low
  Scenario: A Bitbucket repository must be written as workspace and repository
    When the user names the Bitbucket repository "myrepo"
    Then the MC says to use "workspace/repository"
    And it does not fall back to the repository of the MC's working directory
    And leaving the repository out still uses the current checkout

  @backlog @mc @shared
  Scenario: A fork is grouped and labelled by its own repository, not the one it tracks
    Given the checkout "shop-fork" has its origin on the user's fork
    And its "upstream" remote names the original repository
    When the user looks at the project picker
    Then "shop-fork" is grouped and labelled by the fork
    And pull request features still target the repository in "upstream"

  # Upstream #32681: a repository page copied from the browser, such as a branch or file page, was
  # handed to git as is, and the suggested folder was named after the branch.
  @mc
  Scenario Outline: A repository page address clones the repository into its own folder
    When the user adds a project by cloning "<page>"
    Then "<repository>" is cloned
    And the suggested folder is named "<folder>"

    Examples:
      | page                                             | repository                      | folder |
      | https://github.com/acme/shop/tree/main           | https://github.com/acme/shop    | shop   |
      | https://github.com/acme/shop/blob/main/README.md | https://github.com/acme/shop    | shop   |
      | https://gitlab.com/group/shop/-/tree/main        | https://gitlab.com/group/shop   | shop   |
      | https://codeberg.org/acme/shop/src/branch/main   | https://codeberg.org/acme/shop  | shop   |
      | https://bitbucket.org/acme/shop/src/main         | https://bitbucket.org/acme/shop | shop   |

  # Upstream #33439: a failed or cancelled clone left its project and an empty folder; after a
  # restart that project had no Retry, and every new clone into the folder failed.
  @mc
  Scenario: Cloning into the empty folder of a failed clone's project reuses that project
    Given the clone of "acme/shop" into "~/code/shop" failed and left the folder empty
    And the MC restarted since
    When the user clones "acme/shop" into "~/code/shop" again
    Then the clone runs for the project the failed clone left
    And no second project is added for that folder

  @desktop @mobile
  Scenario: A clone given an earlier clone's project opens that project
    Given a failed clone left the project "earlier" with an empty folder
    When the user clones into that folder again
    Then the project "earlier" opens

  @mc
  Scenario: Cloning into a folder waits while something an earlier clone started still works there
    Given the clone of "acme/shop" into "~/code/shop" failed and left the folder empty
    But a helper that clone's git started still works in the folder
    And the MC restarted since
    When the user clones "acme/shop" into "~/code/shop" again
    Then that clone is refused before git starts, naming the helper
    And the file the helper then writes is kept
    When the helper has ended and the user clones "acme/shop" into the emptied folder
    Then the clone runs for the project the failed clone left

  # Were it cloned into, a clone that then failed would keep new threads out of the project.
  @mc
  Scenario: Cloning into the empty folder of a project that has threads is refused
    Given the project "shop" has a thread and its folder "~/code/shop" is empty
    When the user clones "acme/shop" into "~/code/shop"
    Then the clone is refused, as the folder is the project's
    And "shop" is as it was, and takes another thread

  # Upstream #34857: a query string or fragment after ".git" broke repository identity
  # normalisation, and a repo named "*.git" had both ".git" suffixes stripped.
  @mc @priority-low
  Scenario Outline: Normalising a remote URL keeps repository identity across query strings and ".git" suffixes
    Given a checkout has the remote URL "<url>"
    When the MC identifies its repository
    Then the repository identity is "<identity>"

    Examples:
      | url                                          | identity          |
      | https://github.com/acme/shop.git?ref=main    | acme/shop         |
      | https://github.com/acme/shop.git#readme      | acme/shop         |
      | https://github.com/acme/my.git.git           | acme/my.git       |

  # Upstream #28277: the publish-repository path no longer submits on an IME composition Enter.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Confirming a composition cannot publish a repository
    Given the user is composing a repository path with an input method
    When the user presses Enter to accept a candidate
    Then the path is updated and publishing waits for a separate confirmation

  # Upstream #35209: a pasted repository URL is looked up by its project path on its host.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A pasted GitLab URL selects the project on its own host
    Given the user adds a GitLab project
    When the user pastes "https://git.example.org/group/sub/app"
    Then the MC looks up "group/sub/app" on "git.example.org" and offers its clone addresses

  # Upstream #36290: for Forgejo servers hosted under a URL subpath, the sign-in hint told users
  # to run fj auth login even though fj cannot target subpath servers and loops back to the error.
  @mc @plugin-forgejo
  Scenario: Forgejo sign-in hint points subpath-hosted servers to tea
    Given a Forgejo server is hosted under a URL subpath such as "https://git.example.com/forgejo"
    And the user is not signed in to that host
    When the MC reports the sign-in hint for that Forgejo host
    Then the hint directs the user to sign in with "tea" instead of looping on "fj"

  # Upstream #36547: bracketed IPv6 SCP-style remotes (such as git@[2001:db8::1]:org/repo.git)
  # failed to normalise to the same repository identity as ssh://git@[2001:db8::1]/org/repo.git.
  @mc
  Scenario: Bracketed IPv6 SCP remotes match equivalent ssh:// repository identities
    Given a repository remote is configured as "git@[2001:db8::1]:acme/shop.git"
    When the MC normalises its repository identity
    Then it matches the identity produced for "ssh://git@[2001:db8::1]/acme/shop.git"

  # Upstream #36929: repository paths whose segments were percent-encoded differently between a
  # Git remote and a pull request or commit URL failed to match the same project.
  @mc
  Scenario: Repository paths match regardless of how their segments are percent-encoded
    Given a project's remote URL and a pull request or commit URL name the same repository with different percent-encoding or casing
    When the MC resolves the canonical repository key for both URLs
    Then both resolve to the same canonical repository key so the pull request or commit matches the project

  # Upstream #37004: with "Clone into host folders" enabled, cloning a URI-escaped HTTPS or SSH
  # repository URL kept literal "%20" in the folder path instead of matching ghq's decoded path.
  @backlog @mc @priority-low
  Scenario: Cloning into host folders decodes percent-encoded HTTPS and SSH URI paths
    Given "Clone into host folders" is enabled
    When the user clones "https://example.invalid/Research%20Tools/cli.git"
    Then the target clone folder decodes the URI path once to "example.invalid/Research Tools/cli"
    And SCP-style paths keep literal characters while malformed percent escapes fail safely
