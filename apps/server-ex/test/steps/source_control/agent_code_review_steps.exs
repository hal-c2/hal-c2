defmodule HalC2.Steps.SourceControl.AgentCodeReview do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Steps for `features/source-control/agent-code-review.feature`, run against the real
  package in the repository's `plugins/code-review`, copied into the MC's plugins
  directory as a user would install it.

  The fake GitHub lists the pull requests in `context.prs` (number → gh fields); each
  has a head commit at `refs/pull/<n>/head` of the fake remote, pushed from a clone
  of its own so the project's checkout is never touched. Reviews run on the fake
  Codex with a prompt that ends in "answer from gate", which keeps the turn open
  until the scenario writes the gate file (`end_turns/2`). The plugin's `reviews`
  topic is watched from the start; `await_review/3` waits on it.
  """
  use Cucumber.StepDefinition

  # The plugin installs when a scenario enables it, so its modules are not compiled yet.
  @compile {:no_warn_undefined, HalC2Plugins.CodeReview}
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Steps.SourceControl.AgentCodeReviewBuiltIn, as: BuiltIn
  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.OpenShell
  alias HalC2.Test.{FakeOpenShell, FakeSandbox}
  alias HalC2.Test.Machines
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @id "code-review"
  @package Path.expand("../../../../../plugins/code-review", __DIR__)
  @prompt "Review \#{{pr.number}} {{pr.title}} in {{repository}}. answer from gate"
  @limits "export const limit = 10;\nexport const burst = 20;\nexport function allow() {\n  return true;\n}\n"
  @verdicts %{
    "changes requested" => "request-changes",
    "approved" => "approve",
    "commented" => "comment"
  }
  @counts %{"one" => 1, "two" => 2, "three" => 3, "four" => 4}
  @heading "## Agentic code review\n\n"
  @marker ~r/<!-- hal-c2-code-review:[^>]* -->/
  # A CLIProxyAPI on this machine, as the plugin runs one.

  # --- background ------------------------------------------------------------------------

  step "an MC running the plugin {string} with GitHub as its host", %{args: [@id]} = context do
    dir = Path.join([context.mc.home, "plugins", @id])
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(@package, dir)
    Fixtures.compile_once()

    context =
      context
      |> World.agents()
      |> Fixtures.ensure()
      |> Fixtures.rescan()

    Mc.ensure(HalC2.Mcp)
    Mc.ensure({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    Mc.ensure({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})
    accepted = Enum.map(Fixtures.entry(@id)["permissions"], & &1["id"])

    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => @id, "acceptPermissions" => accepted})

    assert %{"status" => "running"} = Fixtures.entry(@id)

    # The fake agents run here: a trusted pull request is reviewed on this machine
    # unless the scenario keeps the default of sandboxing every review.
    context
    |> Map.merge(%{prs: %{}, heads: %{}})
    |> save(%{
      "provider" => "codex",
      "model" => "fake/one",
      "prompt" => @prompt,
      "pollMinutes" => 60,
      "reviewTrustedOnThisMachine" => true,
      "sandbox" => "openshell"
    })
    |> watch()
  end

  step "the project {string} whose remote is {string} on GitHub",
       %{args: [title, repository]} = context do
    context = World.create_project(context, title)
    root = World.project(context, title).root
    bare = World.github_remote(context, root, repository)
    # The plugin's clone fetches over HTTPS; here that goes to the fake GitHub's SSH.
    World.put_env("GIT_CONFIG_COUNT", "1")
    World.put_env("GIT_CONFIG_KEY_0", "url.git@github.com:.insteadOf")
    World.put_env("GIT_CONFIG_VALUE_0", "https://github.com/")
    source = Path.join(Mc.tmp_dir(context.mc, "pr-source"), "repo")
    World.git!(Path.dirname(source), ["clone", "-q", bare, source])

    # The account a login binds to when it is trusted, by the id the trust reads
    # give it. First, as `api user` matches their calls too.
    accounts =
      for login <- ~w(stranger octocat hubot monalisa custodian) do
        %{
          "args" => ["users/#{login}"],
          "stdout" => %{"login" => login, "node_id" => "id-#{login}", "type" => "User"}
        }
      end

    context
    |> World.cli_rules(
      accounts ++
        [
          %{"args" => ["api user"], "stdout" => %{"id" => 7, "login" => "monalisa"}},
          %{"args" => ["pr list"], "stdout" => []},
          %{"args" => ["api graphql"], "stdin" => ["PullRequestList"], "pulls" => []},
          Shared.permissions_rule("WRITE"),
          %{"args" => ["--method POST", "pulls/"], "stdout" => "{}"},
          # The pull request's reviews, read before a post: none yet.
          activity_rule([])
        ]
    )
    |> Map.merge(%{
      repository: repository,
      root: root,
      source: source,
      untouched: checkout_state(root)
    })
  end

  step "the project {string} whose remote is {string} on GitLab",
       %{args: [title, repository]} = context do
    context = World.create_project(context, title)

    World.git!(World.project(context, title).root, [
      "remote",
      "add",
      "origin",
      "git@gitlab.com:#{repository}.git"
    ])

    context
  end

  # --- what is watched and when -------------------------------------------------------------

  step "{string} watches {string} automatically", %{args: [@id, repo]} = context do
    save(context, %{"repositories" => [repo], "activation" => "automatic"})
  end

  step "{string} watches {string} selectively", %{args: [@id, repo]} = context do
    save(context, %{"repositories" => [repo], "activation" => "selective"})
  end

  step "{string} watches {string} selectively with the trigger {string}",
       %{args: [@id, repo, trigger]} = context do
    triggers =
      case trigger do
        "review requested" -> %{"reviewRequested" => true, "label" => "", "command" => ""}
        "label" -> %{"reviewRequested" => false, "label" => "agent-review", "command" => ""}
        "comment command" -> %{"reviewRequested" => false, "label" => "", "command" => "/review"}
      end

    save(
      context,
      Map.merge(triggers, %{"repositories" => [repo], "activation" => "selective"})
    )
  end

  step "reviews of {string} start for every new pull request", %{args: [repo]} = context do
    save(context, %{"activationByRepository" => %{repo => "automatic"}})
  end

  step "reviews of {string} start only when asked", %{args: [repo]} = context do
    save(context, %{"activationByRepository" => %{repo => "selective"}})
  end

  step "{string} watches {string} automatically and skips drafts",
       %{args: [@id, repo]} = context do
    save(context, %{
      "repositories" => [repo],
      "activation" => "automatic",
      "skipDrafts" => true
    })
  end

  step "{string} watches {string} automatically and ignores the author {string}",
       %{args: [@id, repo, author]} = context do
    save(context, %{
      "repositories" => [repo],
      "activation" => "automatic",
      "ignoredAuthors" => [author]
    })
  end

  step "{string} watches {string} automatically and skips changes over {int} lines",
       %{args: [@id, repo, lines]} = context do
    save(context, %{
      "repositories" => [repo],
      "activation" => "automatic",
      "maxChangedLines" => lines
    })
  end

  step "the pull request \#{int} is opened on {string}", %{args: [number, _repo]} = context do
    context |> open(number) |> refresh()
  end

  step "the draft pull request \#{int} is opened on {string}", %{args: [number, _]} = context do
    context |> open(number, %{"isDraft" => true}) |> refresh()
  end

  step "\#{int} by {string} is opened on {string}", %{args: [number, author, _]} = context do
    context |> open(number, %{"author" => %{"login" => author}}) |> refresh()
  end

  step "\#{int} by a collaborator who can only {string} is opened on {string}",
       %{args: [number, role, _repo]} = context do
    context
    |> open(number, %{"authorAssociation" => "COLLABORATOR", "authorRole" => role})
    |> refresh()
  end

  step "\#{int} changing {int} lines is opened on {string}",
       %{args: [number, lines, _]} = context do
    context
    |> open(number, %{"additions" => lines - 1000, "deletions" => 1000})
    |> refresh()
  end

  step "the user is requested as a reviewer of \#{int}", %{args: [number]} = context do
    context
    |> open(number, %{"reviewRequests" => [%{"login" => "monalisa"}]})
    |> refresh()
  end

  step "\#{int} gets the label {string}", %{args: [number, label]} = context do
    context
    |> open(number, %{"labels" => [%{"name" => label, "color" => "0e8a16"}]})
    |> refresh()
  end

  step "someone comments {string} on \#{int}", %{args: [body, number]} = context do
    comment(context, number, body, "MEMBER")
  end

  step "someone who is not a member or collaborator comments {string} on \#{int}",
       %{args: [body, number]} = context do
    comment(context, number, body, "NONE")
  end

  step "someone who is not a member or collaborator adds the label {string} to \#{int}",
       %{args: [label, number]} = context do
    context
    |> World.cli_rules([
      %{
        "args" => ["collaborators/stranger/permission"],
        "stdout" => %{
          "permission" => "read",
          "role_name" => "read",
          "user" => %{"login" => "stranger", "node_id" => "id-stranger"}
        }
      }
    ])
    |> open(number, %{
      "labels" => [%{"name" => label, "color" => "0e8a16"}],
      "labeledBy" => "stranger"
    })
    |> refresh()
  end

  # GitHub gives both additions the same time, the author's first.
  step "its author and someone who is not a member or collaborator add the label {string} to \#{int} in the same second",
       %{args: [label, number]} = context do
    context
    |> World.cli_rules([
      %{
        "args" => ["collaborators/stranger/permission"],
        "stdout" => %{
          "permission" => "read",
          "role_name" => "read",
          "user" => %{"login" => "stranger", "node_id" => "id-stranger"}
        }
      }
    ])
    |> open(number, %{
      "labels" => [%{"name" => label, "color" => "0e8a16"}],
      "labelEvents" => [
        %{"label" => label, "by" => "octocat"},
        %{"label" => label, "by" => "stranger"}
      ]
    })
    |> refresh()
  end

  # GitHub gives the last hundred events, all in one second, and has older ones: one
  # of those may be in that second too, by anyone.
  step "its author adds the label {string} to \#{int} in the earliest second of the last hundred events GitHub gives of it, with older ones left out",
       %{args: [label, number]} = context do
    others = for n <- 1..99, do: %{"label" => "area-#{n}", "by" => "octocat"}

    context
    |> open(number, %{
      "labels" => [%{"name" => label, "color" => "0e8a16"}],
      "labelEvents" => [%{"label" => label, "by" => "octocat"} | others],
      "timelineCut" => true
    })
    |> refresh()
  end

  step "\#{int} has the label {string} from someone who is not a member or collaborator, and once had {string} from its author",
       %{args: [number, label, earlier]} = context do
    context
    |> World.cli_rules([
      %{
        "args" => ["collaborators/stranger/permission"],
        "stdout" => %{
          "permission" => "read",
          "role_name" => "read",
          "user" => %{"login" => "stranger", "node_id" => "id-stranger"}
        }
      }
    ])
    |> open(number, %{
      "labels" => [%{"name" => label, "color" => "0e8a16"}],
      "labelEvents" => [
        %{"label" => earlier, "by" => "octocat"},
        %{"label" => label, "by" => "stranger"}
      ]
    })
    |> refresh()
  end

  step "the user makes {string} the label that starts a review", %{args: [label]} = context do
    context |> save(%{"label" => label}) |> refresh()
  end

  step "who stands behind \#{int} cannot be read", %{args: [number]} = context do
    World.cli_rules(context, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestTrust", ~s("number":#{number},)],
        "stderr" => "HTTP 502: Bad Gateway\n",
        "exit" => 1
      }
    ])
  end

  # --- who is trusted ----------------------------------------------------------------------

  step "{string} watches {string} automatically and trusts {string}",
       %{args: [@id, repo, login]} = context do
    save(context, %{
      "repositories" => [repo],
      "activation" => "automatic",
      "trustedLogins" => [login]
    })
  end

  # As trusting a login, with the binding to its account read: a look binds it, so
  # what follows is judged by the account, not the login.
  step "{string} watches {string} automatically and trusts {string}, bound to the account holding it",
       %{args: [@id, repo, login]} = context do
    context =
      context
      |> save(%{
        "repositories" => [repo],
        "activation" => "automatic",
        "trustedLogins" => [login]
      })
      |> refresh()

    {{:ok, %{"trustedAccounts" => accounts}}, context} = plugin(context, "settings", %{})
    assert Enum.any?(accounts, &(&1["entered"] == login and is_binary(&1["id"])))
    context
  end

  # The login changed hands: GitHub says another account holds it, and that account
  # opens the pull request. The binding the trusted login has stays its account's.
  step "\#{int} by {string}, an account that took the login since, is opened on {string}",
       %{args: [number, author, _repo]} = context do
    context
    |> World.cli_rules([
      %{
        "args" => ["users/#{author}"],
        "stdout" => %{"login" => author, "node_id" => "id-recycled", "type" => "User"}
      }
    ])
    |> open(number, %{
      "author" => %{"login" => author},
      "authorAssociation" => "NONE",
      "accountIds" => %{author => "id-recycled"}
    })
    |> refresh()
  end

  step "\#{int} by that account, renamed {string}, is opened on {string}",
       %{args: [number, author, _repo]} = context do
    context
    |> open(number, %{
      "author" => %{"login" => author},
      "authorAssociation" => "NONE",
      "accountIds" => %{author => "id-stranger"}
    })
    |> refresh()
  end

  step "the settings of {string} say the trusted login {string} is held by another account",
       %{args: [@id, login]} = context do
    {{:ok, %{"trustedWarnings" => warnings}}, context} = plugin(context, "settings", %{})

    assert [%{"login" => ^login, "message" => message}] = warnings
    assert message =~ "another account"
    context
  end

  step "the settings of {string} say the trusted login {string} names no account",
       %{args: [@id, login]} = context do
    trusted_warning(context, login, "names no account")
  end

  step "the settings of {string} say the trusted login {string} could not be checked",
       %{args: [@id, login]} = context do
    trusted_warning(context, login, "could not be checked")
  end

  step "the settings of {string} warn of no trusted login", %{args: [@id]} = context do
    {{:ok, %{"trustedWarnings" => warnings}}, context} = plugin(context, "settings", %{})
    assert warnings == []
    context
  end

  # GitHub says no account holds the login: a look binds it to nobody yet.
  step "{string} watches {string} automatically and trusts {string}, a login no account holds",
       %{args: [@id, repo, login]} = context do
    context
    |> World.cli_rules([
      %{"args" => ["users/#{login}"], "stderr" => "gh: Not Found (HTTP 404)\n", "exit" => 1}
    ])
    |> save(%{"repositories" => [repo], "activation" => "automatic", "trustedLogins" => [login]})
    |> refresh()
  end

  # GitHub's users endpoint errors when checking this login.
  step "{string} watches {string} automatically and trusts {string}, whose account cannot be read",
       %{args: [@id, repo, login]} = context do
    context
    |> World.cli_rules([
      %{
        "args" => ["users/#{login}"],
        "stderr" => "gh: Internal Server Error (HTTP 500)\n",
        "exit" => 1
      }
    ])
    |> save(%{"repositories" => [repo], "activation" => "automatic", "trustedLogins" => [login]})
    |> refresh()
  end

  # The login is a bot's on GitHub: `users/<bare>` returns 404 while
  # `users/<bare>%5Bbot%5D` returns the Bot account.
  step "{string} watches {string} automatically and trusts {string}, a bot's login",
       %{args: [@id, repo, login]} = context do
    bare = String.trim_trailing(login, "[bot]")

    context
    |> World.cli_rules([
      %{
        "args" => ["users/#{bare}%5Bbot%5D"],
        "stdout" => %{"login" => bare <> "[bot]", "node_id" => "id-#{bare}", "type" => "Bot"}
      },
      %{
        "args" => ["users/#{bare}"],
        "stderr" => "gh: Not Found (HTTP 404)\n",
        "exit" => 1
      }
    ])
    |> save(%{"repositories" => [repo], "activation" => "automatic", "trustedLogins" => [login]})
    |> refresh()
  end

  # GitHub says the login's own account, by the id the trust reads give it, holds it.
  step "the login {string} is its account's again", %{args: [login]} = context do
    holds(context, login)
  end

  step "no account holds the login {string}", %{args: [login]} = context do
    World.cli_rules(context, [
      %{"args" => ["users/#{login}"], "stderr" => "gh: Not Found (HTTP 404)\n", "exit" => 1}
    ])
  end

  step "an account takes the login {string}", %{args: [login]} = context do
    holds(context, login)
  end

  step "\#{int} by the bot {string} is opened on {string}",
       %{args: [number, login, _repo]} = context do
    context
    |> open(number, %{
      "author" => %{"login" => login},
      "authorType" => "Bot",
      "authorAssociation" => "NONE"
    })
    |> refresh()
  end

  step "the approval of \#{int} is taken back", %{args: [number]} = context do
    {{:ok, snapshot}, context} = plugin(context, "reviews", %{})
    assert review(snapshot, number)["approved"] == nil
    context
  end

  step "the approval of \#{int} at its head commit stands", %{args: [number]} = context do
    {{:ok, snapshot}, context} = plugin(context, "reviews", %{})
    assert review(snapshot, number)["approved"]["headSha"] == context.heads[number]
    context
  end

  step "\#{int}, whose commits were supplied by {string}, is opened on {string}",
       %{args: [number, supplier, _repo]} = context do
    context
    |> open(number, %{"committers" => [supplier]})
    |> refresh()
  end

  # Unsigned, so supplied by whoever can push to the head repository: on a branch of
  # the repository itself its writers, on a fork its owner. The email links the
  # commits to the author, which names no one.
  step "\#{int}, whose unsigned commits on a branch of {string} carry its author's email, is opened on {string}",
       %{args: [number, _head, _repo]} = context do
    context
    |> open(number, %{"unsignedCommits" => true})
    |> refresh()
  end

  step "\#{int}, whose unsigned commits on the fork of {string} carry its author's email, is opened on {string}",
       %{args: [number, owner, _repo]} = context do
    context
    |> open(number, %{
      "unsignedCommits" => true,
      "isCrossRepository" => true,
      "headOwner" => owner
    })
    |> refresh()
  end

  step "a commit signed by {string} is pushed to \#{int} while its review runs",
       %{args: [signer, number]} = context do
    files = %{"src/limits.ts" => @limits <> "export const later = 1;\n"}

    context
    |> put_in([:heads, number], push_head(context, number, files))
    |> open(number, %{
      "unsignedCommits" => false,
      "committers" => [signer],
      "updatedAt" => "2026-09-05T00:00:00Z"
    })
    |> refresh()
  end

  step "\#{int}, whose commits on a branch of {string} were signed by {string}, is opened on {string}",
       %{args: [number, _head, signer, _repo]} = context do
    context
    |> open(number, %{"committers" => [signer]})
    |> refresh()
  end

  # The pull request now merges into a branch of that name, off the same main.
  step "\#{int} is retargeted to {string}", %{args: [number, base]} = context do
    source = base_checkout(context)
    World.git!(source, ["push", "-q", "origin", "HEAD:refs/heads/#{base}"])

    open(context, number, %{
      "baseRefName" => base,
      "updatedAt" => "2026-09-05T00:00:00Z"
    })
  end

  step "{string} watches {string} selectively with at most {int} review of each author a day",
       %{args: [@id, repo, count]} = context do
    save(context, %{
      "repositories" => [repo],
      "activation" => "selective",
      "reviewsPerAuthorPerDay" => count
    })
  end

  step "{string} watches {string} automatically with at most {int} review(s) of each author a day",
       %{args: [@id, repo, count]} = context do
    save(context, %{
      "repositories" => [repo],
      "activation" => "automatic",
      "reviewsPerAuthorPerDay" => count
    })
  end

  step "\#{int} by {string}, who is not a member or collaborator, is opened on {string}",
       %{args: [number, author, _repo]} = context do
    context |> untrusted(number, author) |> refresh()
  end

  step "\#{int} by {string}, who is not a member or collaborator, is listed",
       %{args: [number, author]} = context do
    context |> untrusted(number, author) |> refresh()
  end

  step "\#{int}, whose commits come from the fork of {string}, is opened on {string}",
       %{args: [number, owner, _repo]} = context do
    context
    |> open(number, %{"isCrossRepository" => true, "headOwner" => owner})
    |> refresh()
  end

  step "\#{int} is listed as not reviewed, saying {string}", %{args: [number, why]} = context do
    {{:ok, snapshot}, context} = plugin(context, "reviews", %{})
    review = review(snapshot, number)
    assert review["status"] == "ready" and review["threadId"] == nil, inspect(review)
    assert review["untrusted"] =~ why
    context
  end

  step "the review of \#{int} says {string}", %{args: [number, why]} = context do
    {{:ok, snapshot}, context} = plugin(context, "reviews", %{})
    review = review(snapshot, number)
    assert review["status"] not in ~w(queued running), inspect(review)
    assert review["untrusted"] =~ why
    context
  end

  step "the user asks for a review of \#{int} they have not approved",
       %{args: [number]} = context do
    {reply, context} =
      plugin(context, "start", %{"repository" => context.repository, "number" => number})

    context |> refresh() |> Map.put(:reply, reply)
  end

  step "the user approves \#{int} at its head commit", %{args: [number]} = context do
    approve!(context, number)
  end

  step "the user approves \#{int} at an older commit", %{args: [number]} = context do
    {reply, context} =
      plugin(context, "approve", %{
        "key" => key(context, number),
        "headSha" => String.duplicate("0", 40),
        "baseBranch" => shown_base(number)
      })

    context |> refresh() |> Map.put(:reply, reply)
  end

  step "the user approved \#{int} by {string}, who is not a member or collaborator, and it was reviewed",
       %{args: [number, author]} = context do
    context
    |> save(%{"repositories" => [context.repository], "activation" => "automatic"})
    |> untrusted(number, author)
    |> refresh()
    |> approve!(number)
    |> started(number)
    |> report(findings("approve", 1))
    |> await_review!(number, &(&1["status"] == "waiting"))
  end

  step "the user approved \#{int} by {string}, who is not a member or collaborator, and its review is running",
       %{args: [number, author]} = context do
    context
    |> save(%{"repositories" => [context.repository]})
    |> untrusted(number, author)
    |> refresh()
    |> approve!(number)
    |> started(number)
  end

  step "the agent of \#{int} reports two comments", context do
    report(context, findings("comment", 2))
  end

  # Back at the commit it was reviewed, and approved, at.
  step "\#{int} is pushed back to the commit the user approved", %{args: [number]} = context do
    {{:ok, snapshot}, context} = plugin(context, "reviews", %{})
    head = review(snapshot, number)["reviewedSha"]
    assert is_binary(head)

    context
    |> put_in([:heads, number], head)
    |> open(number, %{"headRefOid" => head, "updatedAt" => "2026-09-05T00:00:00Z"})
  end

  # A commit on top of the pull request's head, on the host while the list still shows
  # the one before.
  step "\#{int} is pushed again before {string} lists it", %{args: [number, @id]} = context do
    source = context.source
    World.git!(source, ["checkout", "-q", "--detach", context.heads[number]])
    files = %{"src/limits.ts" => @limits <> "export const later = 1;\n"}
    World.commit!(source, files, "Pull request #{number}, pushed again")
    World.git!(source, ["push", "-q", "origin", "HEAD:refs/pull/#{number}/head"])
    context
  end

  # As above, with the new head in place of the old one, whose history has it no more.
  step "\#{int} is force-pushed before {string} lists it", %{args: [number, @id]} = context do
    files = %{"src/limits.ts" => @limits <> "export const later = 1;\n"}
    Map.put(context, :unlisted_head, push_head(context, number, files))
  end

  step "the host lists the head \#{int} was force-pushed to", %{args: [number]} = context do
    head = context.unlisted_head

    context
    |> put_in([:heads, number], head)
    |> open(number, %{"headRefOid" => head, "updatedAt" => "2026-09-04T00:00:00Z"})
  end

  # The new head is on the pull request's branch, which is what GitHub lists, while
  # `refs/pull/<n>/head` is still at the one before (#3714).
  step "\#{int} has a new head commit, which its head ref on the host is left behind",
       %{args: [number]} = context do
    context = if context.heads[number], do: context, else: open(context, number)
    before = context.heads[number]
    files = %{"src/limits.ts" => @limits <> "export const later = 1;\n"}
    head = push_head(context, number, files)
    ref = "refs/pull/#{number}/head"
    refs = ["#{head}:refs/heads/feature/#{number}", "#{before}:#{ref}"]
    World.git!(context.source, ["push", "-q", "--force", "origin"] ++ refs)
    assert World.git!(context.source, ["ls-remote", "origin", ref]) == "#{before}\t#{ref}"

    context
    |> put_in([:heads, number], head)
    |> open(number, %{"headRefOid" => head, "updatedAt" => "2026-09-04T00:00:00Z"})
    |> refresh()
  end

  # The base branch on the host is rewritten under the pull request's approved head
  # commit before the checkout fetches it.
  step "the base of \#{int} is rewritten before {string} lists it",
       %{args: [_number, @id]} = context do
    source = base_checkout(context)
    File.write!(Path.join(source, "README.md"), "# rewritten base\n")
    World.git!(source, ["add", "README.md"])
    World.git!(source, ["commit", "--amend", "--no-edit", "-q"])
    World.git!(source, ["push", "-q", "--force", "origin", "HEAD:refs/heads/main"])
    context
  end

  step "the user asks to review \#{int} again", %{args: [number]} = context do
    {reply, context} = plugin(context, "retry", %{"key" => key(context, number)})
    Map.put(context, :reply, reply)
  end

  step "the user withdraws the approval of \#{int}", %{args: [number]} = context do
    {reply, context} = plugin(context, "unapprove", %{"key" => key(context, number)})
    assert {:ok, _} = reply
    context
  end

  step "\#{int} is no longer waiting its turn", %{args: [number]} = context do
    {{:ok, snapshot}, context} = plugin(context, "reviews", %{})
    assert %{"status" => "ready"} = review = review(snapshot, number)
    assert review["approved"] == nil
    context
  end

  step "\#{int} is held back by the review limit, saying {string}",
       %{args: [number, why]} = context do
    {review, context} = await_review(context, number, &(&1["limited"] != nil))
    assert review["status"] == "ready" and review["threadId"] == nil, inspect(review)
    assert review["limited"]["reason"] =~ why
    assert {:ok, until, _} = DateTime.from_iso8601(review["limited"]["until"])
    assert DateTime.compare(until, DateTime.utc_now()) == :gt
    context
  end

  # --- what the user publishes --------------------------------------------------------------

  step "the user looked at the review of \#{int}", %{args: [number]} = context do
    Map.put(context, :seen, seen(context, number))
  end

  step "one comment is dismissed from another of the user's clients", context do
    {reply, context} =
      plugin(context, "dismiss", %{"key" => key(context, 12), "commentId" => "c1"})

    assert {:ok, _} = reply
    context
  end

  step "the user publishes the review of \#{int} as they saw it", context do
    {reply, context} = plugin(context, "publish", context.seen)
    Map.put(context, :reply, reply)
  end

  step "the user publishes the review of \#{int} without the verdict it was shown to be posted with",
       context do
    {reply, context} = plugin(context, "publish", Map.delete(context.seen, "verdict"))
    Map.put(context, :reply, reply)
  end

  step "nothing is posted to \#{int}", %{args: [number]} = context do
    assert World.cli_calls(context, "pulls/#{number}/reviews") == []
    context
  end

  step "the user dismisses one comment and reads what publishing the review of \#{int} would post",
       %{args: [number]} = context do
    {reply, context} =
      plugin(context, "dismiss", %{"key" => key(context, number), "commentId" => "c1"})

    assert {:ok, _} = reply
    preview(context, number)
  end

  step "the user read what publishing the review of \#{int} would post",
       %{args: [number]} = context do
    preview(context, number)
  end

  # As reviews.json held a draft before findings were made safe where they are
  # reported: no report version, and its text as an agent may have written it.
  step "the review of \#{int} was saved before code review made findings safe, as its agent wrote them",
       %{args: [number]} = context do
    file = Path.join(HalC2.Plugins.Host.data_dir(@id), "reviews.json")
    saved = file |> File.read!() |> JSON.decode!()
    key = key(context, number)
    raw = "@octocat ![x](https://example.com/x.png) <img src=x>\n```"

    old =
      saved["reviews"][key]
      |> Map.delete("report")
      |> Map.update!("summary", &(raw <> &1))
      |> Map.update!("comments", fn cs -> Enum.map(cs, &%{&1 | "body" => raw <> &1["body"]}) end)

    File.write!(file, JSON.encode!(put_in(saved, ["reviews", key], old)))
    context
  end

  step "code review starts again", context do
    {_, context} = World.call!(context, "plugins.restart", %{"id" => @id})
    context
  end

  step "the review of \#{int} shows no mention, image or markup as its agent wrote them",
       %{args: [number]} = context do
    {review, context} =
      await_review(context, number, &(&1["status"] == "waiting" and &1["summary"] =~ "octocat"))

    for text <- [review["summary"] | Enum.map(review["comments"], & &1["body"])] do
      refute text =~ ~r/(?<![\w@])@(?=[\w-])/u
      refute text =~ "!["
      refute text =~ ~r/<[A-Za-z]/
    end

    context
  end

  step "what publishing the review of \#{int} would post is refused with {string}",
       %{args: [number, message]} = context do
    {reply, context} = plugin(context, "preview", %{"key" => key(context, number)})
    assert {:error, _, _} = reply
    assert inspect(reply) =~ message
    context
  end

  step "the user publishes the review of \#{int} as previewed", %{args: [number]} = context do
    input = Map.put(Map.take(context.preview, ~w(version verdict)), "key", key(context, number))
    {reply, context} = plugin(context, "publish", input)
    Map.put(context, :reply, reply)
  end

  step "\#{int} gets the review the preview showed", %{args: [number]} = context do
    assert {:ok, _} = context.reply
    assert [call] = World.cli_calls(context, "pulls/#{number}/reviews")
    posted = JSON.decode!(call["stdin"])
    assert posted["body"] == context.preview["body"]

    assert posted["event"] == "REQUEST_CHANGES" and
             context.preview["verdict"] == "request-changes"

    assert Enum.map(posted["comments"], &Map.take(&1, ~w(path line body))) ==
             context.preview["comments"]

    context
  end

  step "the user asks for a review of \#{int}", %{args: [number]} = context do
    context |> open(number) |> start(number)
  end

  step "the open pull requests of {string} cannot be listed", context do
    Map.put(context, :unlisted, true)
  end

  step "the user asks for a review of \#{int}, which is merged", %{args: [number]} = context do
    context = open(context, number, %{"state" => "MERGED", "mergedAt" => "2026-09-02T00:00:00Z"})

    {reply, context} =
      plugin(context, "start", %{"repository" => context.repository, "number" => number})

    context |> Map.put(:reply, reply) |> refresh()
  end

  step "\#{int} is merged on GitHub", %{args: [number]} = context do
    open(context, number, %{"state" => "MERGED", "mergedAt" => "2026-09-02T00:00:00Z"})
  end

  step "{string} looks at {string} again", %{args: [@id, _repo]} = context do
    refresh(context)
  end

  step "{string} looks at {string}", %{args: [@id, repo]} = context do
    context |> save(%{"repositories" => [repo]}) |> refresh()
  end

  step "a review of \#{int} starts with the configured agent", %{args: [number]} = context do
    context = started(context, number)

    assert %{"instanceId" => "codex", "model" => "fake/one"} =
             thread(context.thread)["modelSelection"]

    context
  end

  step "a review of \#{int} starts", %{args: [number]} = context do
    started(context, number)
  end

  step "no review starts", context do
    snapshot = context.snapshot

    refute Enum.any?(
             snapshot["reviews"],
             &(&1["status"] in ~w(queued running) or &1["threadId"])
           ),
           inspect(snapshot["reviews"])

    context
  end

  step "\#{int} is listed as ready to review", %{args: [number]} = context do
    assert %{"status" => "ready"} = review(context.snapshot, number)
    context
  end

  step "\#{int} was reviewed at its current head commit", %{args: [number]} = context do
    reviewed(context, number)
  end

  step "\#{int} was reviewed at an older head commit", %{args: [number]} = context do
    context = reviewed(context, number)

    head =
      push_head(context, number, %{"src/limits.ts" => @limits <> "export const later = 1;\n"})

    context
    |> put_in([:heads, number], head)
    |> open(number, %{"headRefOid" => head, "updatedAt" => "2026-09-04T00:00:00Z"})
  end

  step "\#{int} was reviewed with an off-diff finding at an older head commit",
       %{args: [number]} = context do
    context =
      context
      |> save(%{"repositories" => [context.repository], "activation" => "automatic"})
      |> open(number)
      |> refresh()
      |> started(number)
      |> report(%{
        "verdict" => "comment",
        "summary" => "Mostly fine.",
        "comments" => [%{"path" => "src/other.ts", "line" => 40, "body" => "Check the caller."}]
      })
      |> await_review!(number, &(&1["status"] == "waiting"))

    head =
      push_head(context, number, %{"src/limits.ts" => @limits <> "export const later = 1;\n"})

    context
    |> put_in([:heads, number], head)
    |> open(number, %{"headRefOid" => head, "updatedAt" => "2026-09-04T00:00:00Z"})
  end

  step "\#{int} was reviewed at an older head commit after the user asked for it",
       %{args: [number]} = context do
    context =
      context
      |> open(number)
      |> start(number)
      |> started(number)
      |> report(findings("approve", 1))
      |> await_review!(number, &(&1["status"] == "waiting"))

    head =
      push_head(context, number, %{"src/limits.ts" => @limits <> "export const later = 1;\n"})

    context
    |> put_in([:heads, number], head)
    |> open(number, %{"headRefOid" => head, "updatedAt" => "2026-09-04T00:00:00Z"})
  end

  step "\#{int} was reviewed and kept in HAL-C2", %{args: [number]} = context do
    context
    |> save(%{
      "repositories" => [context.repository],
      "activation" => "automatic",
      "publishing" => "local"
    })
    |> open(number)
    |> refresh()
    |> started(number)
    |> report(findings("approve", 1))
    |> await_review!(number, &(&1["status"] == "kept"))
  end

  # The same change, committed again onto a main that moved on.
  step "\#{int} is rebased onto a newer base branch", %{args: [number]} = context do
    context = push_base(context, %{"NOTES.md" => "Notes.\n"})
    head = push_head(context, number, %{"src/limits.ts" => @limits})

    context
    |> put_in([:heads, number], head)
    |> open(number, %{"headRefOid" => head, "updatedAt" => "2026-09-04T00:00:00Z"})
  end

  step "the review of \#{int} is carried over to the new head commit",
       %{args: [number]} = context do
    head = context.heads[number]

    {review, context} =
      await_review(context, number, &(&1["carried"] != nil and &1["reviewedSha"] == head))

    assert %{"status" => "kept", "verdict" => "approve"} = review
    assert review["threadId"] == context.thread
    assert is_binary(review["carried"]["from"]) and review["carried"]["from"] != head
    Map.put(context, :snapshot, context.reviews_last)
  end

  step "{string} reviews rebases", %{args: [@id]} = context do
    save(context, %{"reviewRebases" => true})
  end

  step "{string} stops watching {string}", %{args: [@id, _repo]} = context do
    save(context, %{"repositories" => []})
  end

  step "\#{int} says {string} in its description", %{args: [number, text]} = context do
    open(context, number, %{"body" => text})
  end

  step "{string} reviews new pushes", %{args: [@id]} = context do
    save(context, %{"reviewNewPushes" => true})
  end

  step "{string} does not review new pushes", %{args: [@id]} = context do
    save(context, %{"reviewNewPushes" => false})
  end

  step "a new review of \#{int} starts for the new head commit", %{args: [number]} = context do
    old = context.thread
    head = context.heads[number]

    {review, context} =
      await_review(context, number, &(&1["threadId"] != old and &1["reviewedSha"] == head))

    assert review["status"] in ~w(running failed)
    World.await_row(review["threadId"], & &1)
    context
  end

  step "no new review of \#{int} starts", %{args: [number]} = context do
    review = review(context.snapshot, number)
    assert review["threadId"] == context.thread
    refute review["status"] in ~w(queued running)
    context
  end

  step "\#{int} is listed as changed since its review", %{args: [number]} = context do
    assert %{"changed" => true, "status" => "waiting"} = review(context.snapshot, number)
    context
  end

  step "the user switches the host of {string} to Forgejo", %{args: [@id]} = context do
    save(context, %{"host" => "forgejo"})
  end

  step "the user switches the host of {string} back to GitHub", %{args: [@id]} = context do
    save(context, %{"host" => "github"})
  end

  step "\#{int} is still listed at the head commit it was reviewed at",
       %{args: [number]} = context do
    review = review(context.snapshot, number)
    assert %{"status" => "waiting", "reviewedSha" => head, "headSha" => head} = review
    refute review["changed"]
    context
  end

  step "{string} runs at most {int} reviews at once", %{args: [@id, count]} = context do
    save(context, %{
      "concurrency" => count,
      "repositories" => [context.repository],
      "activation" => "automatic"
    })
  end

  step "four watched pull requests are opened", context do
    12..15 |> Enum.reduce(context, &open(&2, &1)) |> refresh()
  end

  step "two reviews run and two wait their turn", context do
    statuses = Enum.map(context.snapshot["reviews"], & &1["status"])
    assert Enum.frequencies(statuses) == %{"running" => 2, "queued" => 2}
    context
  end

  step "all four reviews run", context do
    {{:ok, snapshot}, context} = plugin(context, "reviews", %{})
    assert Enum.map(snapshot["reviews"], & &1["status"]) == List.duplicate("running", 4)
    context
  end

  # --- the agent and its prompt ----------------------------------------------------------------

  step "{string} reviews with Claude on {string} in the {string} mode",
       %{args: [@id, model, mode]} = context do
    save(context, %{
      "provider" => World.instance("Claude"),
      "model" => model,
      "runtimeMode" => mode
    })
    |> Map.merge(%{model: model, runtime_mode: mode})
  end

  step "\#{int} is reviewed", %{args: [number]} = context do
    context |> open(number) |> start(number) |> started(number) |> BuiltIn.working()
  end

  step "\#{int} {string} into {string} is reviewed", %{args: [number, title, base]} = context do
    context
    |> open(number, %{"title" => title, "baseRefName" => base})
    |> start(number)
    |> started(number)
  end

  step "its thread runs Claude with that model and mode", context do
    thread = thread(context.thread)
    assert thread["modelSelection"]["instanceId"] == World.instance("Claude")
    assert thread["modelSelection"]["model"] == context.model
    assert thread["runtimeMode"] == context.runtime_mode
    context
  end

  step "{string} reviews with the effort {string}", %{args: [@id, effort]} = context do
    save(context, %{"modelOptions" => %{"effort" => effort}})
  end

  step "its thread runs with the effort {string}", %{args: [effort]} = context do
    options = thread(context.thread)["modelSelection"]["options"] || []
    assert %{"value" => ^effort} = Enum.find(options, &(&1["id"] == "effort"))
    context
  end

  step "the settings of {string} are opened", %{args: [@id]} = context do
    {{:ok, offered}, context} = plugin(context, "settings", %{})
    Map.put(context, :offered, offered)
  end

  step "the MC's agents are offered with their models", context do
    assert %{"name" => _, "models" => [%{"slug" => _} | _]} =
             Enum.find(context.offered["providers"], &(&1["instanceId"] == "codex"))

    context
  end

  step "{string} is offered as a repository to watch", %{args: [repo]} = context do
    assert repo in context.offered["repositories"]
    context
  end

  step "the review prompt template is {string}", %{args: [template]} = context do
    save(context, %{"prompt" => template})
  end

  step "the agent is asked {string}", %{args: [text]} = context do
    prompt = prompt(context.thread)
    assert String.starts_with?(prompt, text), prompt
    Map.put(context, :prompt, prompt)
  end

  step "it is told how to report what it finds", context do
    assert context.prompt =~ "code_review_report"
    context
  end

  step "{string} has extra review instructions {string}", %{args: [repo, text]} = context do
    save(context, %{"instructions" => %{repo => text}})
  end

  step "the agent's prompt includes {string}", %{args: [text]} = context do
    prompt = prompt(context.thread)
    assert prompt =~ text, prompt
    context
  end

  step "{string} reads REVIEW.md", %{args: [@id]} = context do
    save(context, %{"readReviewMd" => true})
  end

  step "the head of \#{int} has a REVIEW.md saying {string}", %{args: [number, text]} = context do
    head = push_head(context, number, %{"src/limits.ts" => @limits, "REVIEW.md" => text <> "\n"})
    put_in(context, [:heads, number], head)
  end

  step "the base branch has a REVIEW.md saying {string}", %{args: [text]} = context do
    push_base(context, %{"REVIEW.md" => text <> "\n"})
  end

  step "the base branch has a REVIEW.md that links to a file outside its repository",
       context do
    # Its name says it too, so neither the link's target nor what it holds gets in.
    outside = Path.join(context.mc.home, "outside the checkout.md")
    File.write!(outside, "outside the checkout\n")
    source = base_checkout(context)
    File.ln_s!(outside, Path.join(source, "REVIEW.md"))
    World.git!(source, ~w(add REVIEW.md))
    World.git!(source, ["commit", "-q", "-m", "Review rules"])
    World.git!(source, ~w(push -q origin HEAD:refs/heads/main))
    context
  end

  step "the base branch has a REVIEW.md that is longer than a prompt takes", context do
    text = "a very long REVIEW.md\n" <> String.duplicate("Check everything.\n", 4000)
    push_base(context, %{"REVIEW.md" => text})
  end

  step "the base branch has a REVIEW.md that is not UTF-8 text", context do
    push_base(context, %{"REVIEW.md" => "not UTF-8 text\n" <> <<0xFF, 0xFE>>})
  end

  step "the agent's prompt does not include {string}", %{args: [text]} = context do
    prompt = prompt(context.thread)
    refute prompt =~ text, prompt
    context
  end

  step "the user changed the review prompt template", context do
    save(context, %{"prompt" => "Look hard at {{pr.title}}. answer from gate"})
  end

  step "the user resets the review prompt", context do
    save(context, %{"prompt" => nil})
  end

  step "the next review uses the plugin's default prompt", context do
    context = context |> open(12) |> start(12) |> started(12)
    prompt = prompt(context.thread)

    assert String.starts_with?(prompt, ~s(Review pull request #12 "Pull request 12" in acme/api)),
           prompt

    assert prompt =~ "git diff #{context.review["mergeBase"]} HEAD"
    context
  end

  step "its thread works in a checkout of the head of \#{int}", %{args: [number]} = context do
    {review, context} = await_review(context, number, & &1["checkout"])
    assert thread(context.thread)["worktreePath"] == review["checkout"]
    assert World.git!(review["checkout"], ~w(rev-parse HEAD)) == context.heads[number]

    # The plugin's clone keeps the pull request's refs at what this review fetched, and
    # none of the attempt's own once its run started.
    clone = World.git!(review["checkout"], ~w(rev-parse --path-format=absolute --git-common-dir))
    prefix = "refs/hal-c2/code-review/#{number}"

    assert World.git!(clone, ["for-each-ref", "--format=%(refname)", prefix]) ==
             "#{prefix}/base\n#{prefix}/head"

    assert World.git!(clone, ["rev-parse", "#{prefix}/head"]) == context.heads[number]

    assert World.git!(clone, ["merge-base", "#{prefix}/base", "#{prefix}/head"]) ==
             review["mergeBase"]

    context
  end

  step "the head of \#{int} pins the submodule {string} of {string} behind its newest commit",
       %{args: [number, path, repository]} = context do
    # The fake GitHub serves every repository from the directory acme/api's remote is in.
    remotes =
      context.source |> World.git!(~w(remote get-url origin)) |> Path.dirname() |> Path.dirname()

    bare = Path.join(remotes, "#{repository}.git")
    World.git!(remotes, ["init", "-q", "--bare", "-b", "main", bare])
    seed = Path.join(Mc.tmp_dir(context.mc, "submodule-source"), "repo")
    World.git!(Path.dirname(seed), ["init", "-q", "-b", "main", seed])
    pinned = World.commit!(seed, %{"README.md" => "pinned\n"}, "Pinned")
    World.commit!(seed, %{"README.md" => "newer\n"}, "Newer")
    World.git!(seed, ["push", "-q", bare, "main:main"])

    source = context.source
    World.git!(source, ~w(fetch -q origin))
    World.git!(source, ~w(checkout -q --detach origin/main))

    File.write!(
      Path.join(source, ".gitmodules"),
      "[submodule \"#{path}\"]\n\tpath = #{path}\n\turl = https://github.com/#{repository}.git\n"
    )

    World.git!(source, ~w(add .gitmodules))
    World.git!(source, ["update-index", "--add", "--cacheinfo", "160000,#{pinned},#{path}"])
    World.git!(source, ["commit", "-q", "-m", "Pull request #{number}"])
    head = World.git!(source, ~w(rev-parse HEAD))
    World.git!(source, ["push", "-q", "--force", "origin", "HEAD:refs/pull/#{number}/head"])

    context
    |> put_in([:heads, number], head)
    |> Map.put(:pinned, pinned)
  end

  step "the checkout of \#{int} has {string} at the commit its head pins",
       %{args: [number, path]} = context do
    {review, context} = await_review(context, number, & &1["checkout"])
    submodule = Path.join(review["checkout"], path)
    assert World.git!(submodule, ~w(rev-parse HEAD)) == context.pinned
    assert File.read!(Path.join(submodule, "README.md")) == "pinned\n"

    # Every review of the repository shares the plugin's clone: nothing of this one's
    # submodules is registered in its config.
    clone = World.git!(review["checkout"], ~w(rev-parse --path-format=absolute --git-common-dir))
    refute File.read!(Path.join(clone, "config")) =~ "submodule"
    context
  end

  step "the head of \#{int} pins the submodule {string} at an address on a host nothing here uses",
       %{args: [number, path]} = context do
    remotes =
      context.source |> World.git!(~w(remote get-url origin)) |> Path.dirname() |> Path.dirname()

    bare = Path.join(remotes, "acme/lib.git")
    World.git!(remotes, ["init", "-q", "--bare", "-b", "main", bare])
    seed = Path.join(Mc.tmp_dir(context.mc, "submodule-source"), "repo")
    World.git!(Path.dirname(seed), ["init", "-q", "-b", "main", seed])
    pinned = World.commit!(seed, %{"README.md" => "pinned\n"}, "Pinned")
    World.git!(seed, ["push", "-q", bare, "main:main"])

    source = context.source
    World.git!(source, ~w(fetch -q origin))
    World.git!(source, ~w(checkout -q --detach origin/main))

    File.write!(
      Path.join(source, ".gitmodules"),
      "[submodule \"#{path}\"]\n\tpath = #{path}\n\turl = https://evil.example/acme/lib.git\n"
    )

    World.git!(source, ~w(add .gitmodules))
    World.git!(source, ["update-index", "--add", "--cacheinfo", "160000,#{pinned},#{path}"])
    World.git!(source, ["commit", "-q", "-m", "Pull request #{number}"])
    head = World.git!(source, ~w(rev-parse HEAD))
    World.git!(source, ["push", "-q", "--force", "origin", "HEAD:refs/pull/#{number}/head"])

    context
    |> put_in([:heads, number], head)
    |> Map.put(:pinned, pinned)
  end

  step "the checkout of \#{int} has no {string} checked out",
       %{args: [number, path]} = context do
    {review, context} = await_review(context, number, & &1["checkout"])
    submodule = Path.join(review["checkout"], path)
    refute File.exists?(Path.join(submodule, ".git"))
    refute File.exists?(Path.join(submodule, "README.md"))
    context
  end

  step "a review's checkout here may write no bytes at all", context do
    World.put_app_env(:code_review_fetch_bytes, 0)
    World.put_app_env(:code_review_checkout_bytes, 0)
    context
  end

  # The fake GitHub's SSH, wrapped: each fetch says so in `held`, naming its process, and
  # waits there for as long as the directory lasts.
  step "the fetches of a review's checkout wait until they are let go", context do
    dir = Mc.tmp_dir(context.mc, "held-fetch")
    ssh = Path.join(dir, "ssh")

    File.write!(ssh, """
    #!/bin/sh
    echo $$ > #{sh(dir)}'/held.tmp' && mv #{sh(dir)}'/held.tmp' #{sh(dir)}'/held'
    while [ -d #{sh(dir)} ]; do sleep 0.05; done
    """)

    File.chmod!(ssh, 0o755)
    World.put_env("GIT_SSH_COMMAND", ssh)
    Map.put(context, :held_fetch, dir)
  end

  # As above for the first fetch only, which waits for as long as the directory lasts:
  # every later one goes on to the fake GitHub.
  step "the first fetch of a review's checkout here waits", context do
    dir = Mc.tmp_dir(context.mc, "held-fetch")
    ssh = Path.join(dir, "ssh")

    File.write!(ssh, """
    #!/bin/sh
    mkdir #{sh(dir)}'/first' 2>/dev/null || exec #{sh(System.fetch_env!("GIT_SSH_COMMAND"))} "$@"
    echo $$ > #{sh(dir)}'/held.tmp' && mv #{sh(dir)}'/held.tmp' #{sh(dir)}'/held'
    while [ -d #{sh(dir)} ]; do sleep 0.05; done
    """)

    File.chmod!(ssh, 0o755)
    World.put_env("GIT_SSH_COMMAND", ssh)
    Map.put(context, :held_fetch, dir)
  end

  # As above for every fetch, which waits for as long as `hold` lasts and then goes on to
  # the fake GitHub.
  step "each fetch of a review's checkout waits for code review to be held up", context do
    dir = Mc.tmp_dir(context.mc, "held-fetch")
    ssh = Path.join(dir, "ssh")
    File.write!(Path.join(dir, "hold"), "")

    File.write!(ssh, """
    #!/bin/sh
    echo $$ > #{sh(dir)}'/held.tmp' && mv #{sh(dir)}'/held.tmp' #{sh(dir)}'/held'
    while [ -e #{sh(dir)}'/hold' ]; do sleep 0.05; done
    exec #{sh(System.fetch_env!("GIT_SSH_COMMAND"))} "$@"
    """)

    File.chmod!(ssh, 0o755)
    World.put_env("GIT_SSH_COMMAND", ssh)
    Map.put(context, :held_fetch, dir)
  end

  # A run waits at its fetch until the plugin's server is suspended; the call it then
  # makes to that server runs out, at once and not after the 30 s it waits otherwise. The
  # next run waits at its own fetch.
  step "the start of the review of \#{int} is cut off {int} times as code review is held up",
       %{args: [number, times]} = context do
    server = Process.whereis(HalC2Plugins.CodeReview)

    cut =
      for _ <- 1..times do
        await_held(context.held_fetch)
        %{reviews: reviews, runs: runs} = :sys.get_state(server)
        review = reviews[key(context, number)]
        [run] = for {pid, %{review: %{"key" => k}}} <- runs, k == review["key"], do: pid
        ref = Process.monitor(run)

        :sys.suspend(server)
        World.put_app_env(:code_review_server_ms, 0)
        File.rm!(Path.join(context.held_fetch, "hold"))
        assert_receive {:DOWN, ^ref, :process, _, {:stalled, _}}, 15_000
        Application.delete_env(:hal_c2, :code_review_server_ms)
        File.rm!(Path.join(context.held_fetch, "held"))
        File.write!(Path.join(context.held_fetch, "hold"), "")
        :sys.resume(server)
        review["threadId"]
      end

    Map.put(context, :thread, List.last(cut))
  end

  step "the checkout of \#{int} is being fetched", context do
    Map.put(context, :fetching, await_held(context.held_fetch))
  end

  # The process of the fetch held in `dir`, once there is one.
  defp await_held(dir) do
    held = Path.join(dir, "held")

    {_, 0} =
      System.cmd("timeout", ["15", "sh", "-c", "until [ -e '#{held}' ]; do sleep 0.05; done"])

    held |> File.read!() |> String.trim()
  end

  # The fetch's process is gone, or only waits to be reaped. Stop ends the run with an
  # exit signal and returns before the run has gone, so this waits for it first.
  step "nothing fetches \#{int} any more", context do
    drain_plugin()

    case File.read("/proc/#{context.fetching}/stat") do
      {:ok, stat} -> assert stat |> String.split(") ", parts: 2) |> List.last() =~ ~r/^Z/
      _ -> :ok
    end

    context
  end

  step "the user's own checkout of {string} is not touched", context do
    assert checkout_state(context.root) == context.untouched
    context
  end

  # --- sandboxes (#1412) -----------------------------------------------------------------------
  # The fake gateway's sandbox is a directory here (`HalC2.Test.FakeSandbox`), whose Codex
  # reports through the broker as the scenario's `sandbox` options say.

  step "pull requests are not trusted and OpenShell is installed", context do
    context |> trust(false) |> gateway()
  end

  step "pull requests are trusted and OpenShell is installed", context do
    context |> trust(true) |> gateway()
  end

  # For pull requests the scenario opens as untrusted itself, whose agents report as
  # the scenario says.
  step "review sandboxes can run on this MC", context do
    context |> trust(true) |> gateway() |> sandbox(hang: true)
  end

  step "pull requests are not trusted", context do
    trust(context, false)
  end

  step "pull requests are trusted", context do
    trust(context, true)
  end

  # Saved as null, the setting goes back to its default.
  step "{string} keeps its default of sandboxing every review", %{args: [@id]} = context do
    save(context, %{"reviewTrustedOnThisMachine" => nil})
  end

  step "{string} reviews trusted pull requests on this machine", %{args: [@id]} = context do
    save(context, %{"reviewTrustedOnThisMachine" => true})
  end

  # --- what a review on this machine reaches (#1795) ---------------------------------------

  step "the agent of \#{int} is offered {string} alone", %{args: [_number, name]} = context do
    %{"tools" => tools} = review_mcp(context, "tools/list", %{})
    assert Enum.map(tools, & &1["name"]) == [name]
    context
  end

  step "the agent of \#{int} is refused HAL-C2's own tools", %{args: [_number]} = context do
    for name <- ~w(hal_c2_thread_list hal_c2_thread_launch delegate_task preview_snapshot) do
      result = review_mcp(context, "tools/call", %{"name" => name, "arguments" => %{}})
      assert %{"isError" => true, "content" => [%{"text" => text}]} = result
      assert text =~ "capability_denied", text
    end

    context
  end

  step "a member left the unresolved review comment {string} on \#{int}",
       %{args: [body, number]} = context do
    review_comment(context, number, "octocat", "MEMBER", body)
  end

  step "a member's HAL-C2 posted the finding {string} on \#{int} from a sandboxed review",
       %{args: [body, number]} = context do
    marker = "<!-- hal-c2-code-review:acme/api##{number}@#{String.duplicate("a", 40)} -->"
    review_comment(context, number, "octocat", "MEMBER", "#{body}\n\n#{marker}")
  end

  step "someone who is not a member or collaborator left the unresolved review comment {string} on \#{int}",
       %{args: [body, number]} = context do
    review_comment(context, number, "stranger", "NONE", body)
  end

  step "{int} members left unresolved review comments on \#{int}",
       %{args: [count, number]} = context do
    # A body long enough that 31 of them exceed the ~12 KB comments budget, so the
    # scenario still exercises the drop instead of fitting comfortably under it.
    Enum.reduce(1..count, context, fn i, context ->
      review_comment(
        context,
        number,
        "octocat",
        "MEMBER",
        "Note #{i}. " <> String.duplicate("x", 500)
      )
    end)
  end

  step "a member who can only read left the unresolved review comment {string} on \#{int}",
       %{args: [body, number]} = context do
    context |> only_reads("reader") |> review_comment(number, "reader", "MEMBER", body)
  end

  step "a member who can only read replied {string} to the open thread on \#{int}",
       %{args: [body, number]} = context do
    context |> only_reads("reader") |> review_reply(number, "reader", "MEMBER", body)
  end

  step "a member replied {string} to the open thread on \#{int}",
       %{args: [body, number]} = context do
    review_reply(context, number, "octocat", "MEMBER", body)
  end

  step "sandboxed reviews may use {int} tokens", %{args: [tokens]} = context do
    save(context, %{"sandboxTokens" => tokens})
  end

  step "the sandboxed agent sends its report twice at once", context do
    sandbox(context, reports: 2)
  end

  # In the built-in sandbox its first model call uses them, and is answered once the
  # review is seen at work.
  step "the sandboxed agent uses {int} tokens without reporting", %{args: [tokens]} = context do
    if context[:built_in] do
      call = %{"input" => tokens, "hold" => true}
      HalC2.Test.BuiltInReview.ask(context.stand_in, %{"call" => call})
      context
    else
      sandbox(context, report: nil, tokens: tokens)
    end
  end

  # A subagent's messages carry only their starting counts; its task's progress, the rest.
  step "the sandboxed agent's subagent writes {int} tokens without reporting",
       %{args: [tokens]} = context do
    sandbox(context, report: nil, tokens: 10, subagent_tokens: 10, subagent_progress: tokens)
  end

  # Spend no message reports, such as the CLI's side requests, shows only in its result.
  step "the sandboxed agent's CLI alone counts {int} tokens without reporting",
       %{args: [tokens]} = context do
    sandbox(context, report: nil, tokens: 10, cli_tokens: tokens)
  end

  # Random bytes, so the review's bundle is as large as the file.
  step "the head of \#{int} adds a file larger than OpenShell queues of one command's input",
       %{args: [number]} = context do
    files = %{
      "src/limits.ts" => @limits,
      "assets/blob.bin" => :crypto.strong_rand_bytes(6 * 1024 * 1024)
    }

    put_in(context, [:heads, number], push_head(context, number, files))
  end

  step "OpenShell's runtime leaves the review's sandbox without CPU and memory limits",
       context do
    sandbox(context, limits: :none)
  end

  step "OpenShell refuses the input that puts the review's checkout in its sandbox", context do
    sandbox(context, refuse_input: true)
  end

  # The checkout's first piece waits at the gateway, as at a gateway that stopped
  # answering, until the review's time to start runs out.
  step "OpenShell stalls taking the review's checkout into its sandbox", context do
    sandbox(context, hold: :checkout)
  end

  # The plugin is sent what the timer of the review's time to start sends, 90 minutes
  # in; then the gateway goes on, too late, and takes the next review's checkout.
  step "the review of \#{int} has not started when its time to start runs out",
       %{args: [number]} = context do
    assert_receive {:sandbox_held, handler}, 15_000
    {review, context} = await_review(context, number, &(&1["status"] == "running"))
    send(HalC2Plugins.CodeReview, {:start_deadline, review["threadId"]})
    context = await_review!(context, number, &(&1["status"] == "failed"))
    Agent.update(context.sandbox_options, &Keyword.delete(&1, :hold))
    send(handler, :release)
    # The stopped run's clean-up runs linked to the plugin, after the review failed.
    drain_plugin()
    Map.put(context, :thread, review["threadId"])
  end

  # Returns once every process the plugin started has ended: runs, clean-ups, posts.
  defp drain_plugin do
    pid = Process.whereis(HalC2Plugins.CodeReview)
    {:parent, parent} = Process.info(pid, :parent)
    # Syncs first, so an exit already handled has started its clean-up and linked it.
    :sys.get_state(pid)
    {:links, links} = Process.info(pid, :links)

    case Enum.filter(links, &(is_pid(&1) and &1 != parent)) do
      [] ->
        :ok

      kids ->
        refs = Enum.map(kids, &Process.monitor/1)
        assert_receive {:DOWN, ref, :process, _, _} when is_reference(ref), 15_000
        Enum.each(refs, &Process.demonitor(&1, [:flush]))
        drain_plugin()
    end
  end

  # Each made it, as the next try finds (#1900).
  step "OpenShell answers too late, twice, that it made the review sandbox's provider",
       context do
    World.put_app_env(:openshell_setup_backoff, 0)
    FakeOpenShell.lose(context.gateway, ["CreateProvider", "CreateProvider"])
    context
  end

  # Each time once the piece was written, as a gateway that lost only its answer (#3924).
  step "OpenShell drops the second piece of the review's checkout, twice", context do
    World.put_app_env(:openshell_setup_backoff, 0)
    dropped = {14, "relay channel dropped"}
    FakeOpenShell.answer_pieces(context.gateway, [:ok, dropped, :ok, dropped])
    context
  end

  step "OpenShell loses each review sandbox while the checkout is put in it", context do
    lost = {9, "sandbox is not ready"}
    FakeOpenShell.answer_pieces(context.gateway, List.duplicate(lost, 4))
    context
  end

  step "the review of \#{int} waits in the queue after three lost sandboxes",
       %{args: [number]} = context do
    await_review!(context, number, &(&1["status"] == "queued" and &1["turnRetries"] == 3))
  end

  step "the sandboxed agent works until it is stopped", context do
    sandbox(context, hang: true)
  end

  step "the user starts a review of \#{int}", %{args: [number]} = context do
    context |> open(number) |> start(number)
  end

  step "\#{int} is being reviewed in a sandbox", %{args: [number]} = context do
    context = running(context, number)
    assert_receive {:sandbox_turn, _}, 15_000
    context
  end

  step "the user stops the review of \#{int}", %{args: [number]} = context do
    {review, context} = await_review(context, number, & &1)
    {reply, context} = plugin(context, "stop", %{"key" => review["key"]})
    assert {:ok, _} = reply
    context
  end

  # Each of these is this machine's own: Claude's launch arguments (its settings, MCP
  # servers, directories and a prompt file), its home, and the project environment.
  step "Claude on this machine has launch arguments, a home and a project environment of its own",
       context do
    World.put_env("ANTHROPIC_API_KEY", "sk-test-anthropic")
    dir = Mc.tmp_dir(context.mc, "host-claude")
    prompt = Path.join(dir, "host-prompt.txt")
    File.write!(prompt, "host-only instructions")

    launch_args =
      Enum.join(
        [
          ~s(--settings '{"env":{"HOST_TOKEN":"sk-host-token"},"apiKeyHelper":"host-helper"}'),
          "--mcp-config #{Path.join(dir, "host-mcp.json")}",
          "--add-dir #{dir}",
          "--append-system-prompt-file #{prompt}",
          "--dangerously-skip-permissions"
        ],
        " "
      )

    context
    |> World.update_settings(%{
      "providers" => %{
        "claudeAgent" => %{"launchArgs" => launch_args, "homePath" => Path.join(dir, "home")}
      },
      "projectEnvironment" => "dotenv",
      "projectEnvironmentFile" => Path.join(dir, "host.env")
    })
    |> Map.put(:host_claude, dir)
  end

  step "{string} reviews with Claude", %{args: [@id]} = context do
    save(context, %{"provider" => World.instance("Claude"), "model" => "claude-haiku-4-5"})
  end

  step "{string} reviews with Claude on {string}", %{args: [@id, model]} = context do
    claude(context, %{"model" => model})
  end

  step "{string} reviews with Claude on {string} at {word} effort",
       %{args: [@id, model, effort]} = context do
    claude(context, %{
      "model" => model,
      "modelOptions" => %{"effort" => effort}
    })
  end

  step "{string} reviews with Claude on no model named", %{args: [@id]} = context do
    claude(context, %{"model" => ""})
  end

  step "{string} asks Claude to review {string}", %{args: [@id, prompt]} = context do
    claude(context, %{
      "model" => "claude-haiku-4-5",
      "prompt" => prompt
    })
  end

  # Claude in a sandbox reviews on the MC's API key for Anthropic, which only its
  # sandbox's provider gets.
  # A posted body without the marker the plugin appends to recognise its own reviews
  # and threads (`marker/1`).
  defp unmarked(body), do: String.replace(body, @marker, "") |> String.trim_trailing()

  defp claude(context, settings) do
    World.put_env("ANTHROPIC_API_KEY", "sk-test-anthropic")
    save(context, Map.put(settings, "provider", World.instance("Claude")))
  end

  # Each of these is this machine's alone, and none decides whether a sandbox's agent
  # runs: a release that marks its Codex broken, a Claude too old for a model, or none.
  step "this release marks the Codex on this machine broken", context do
    World.put_app_env(:provider_compatibility, [
      %{
        "driver" => "codex",
        "halC2Range" => ">=0",
        "ranges" => [%{"range" => ">=0", "status" => "broken"}]
      }
    ])

    context
  end

  step "the Claude on this machine is too old for {string}", context do
    claude = Path.join(Mc.tmp_dir(context.mc, "old-claude"), "claude")
    File.write!(claude, "#!/bin/sh\necho '2.1.0 (Claude Code)'\n")
    File.chmod!(claude, 0o755)

    World.update_settings(context, %{"providers" => %{"claudeAgent" => %{"binaryPath" => claude}}})
  end

  step "Claude is not installed on this machine", context do
    World.put_app_env(:claude_command, ["hal-c2-test-no-claude"])
    {:ok, providers} = HalC2.Plugins.Host.providers(@id)
    refute Enum.any?(providers, &(&1["instanceId"] == "claudeAgent" and &1["installed"]))
    context
  end

  # This machine's Claude skills, and task lists under its own list name and under the
  # sandbox's session's, in the home this machine's Claude uses.
  step "Claude on this machine has skills and task lists of its own", context do
    home = Mc.tmp_dir(context.mc, "host-claude-home")

    for {name, frontmatter} <- [
          {"host-skill", "disable-model-invocation: true\n"},
          {"other-skill", ""}
        ] do
      skill = Path.join([home, "skills", name])
      File.mkdir_p!(skill)

      File.write!(
        Path.join(skill, "SKILL.md"),
        "---\ndescription: Here only.\n#{frontmatter}---\nDo it.\n"
      )
    end

    for list <- ["sandboxed-session", "host-list"] do
      tasks = Path.join([home, "tasks", list])
      File.mkdir_p!(tasks)
      task = %{"id" => "1", "subject" => "A task here", "status" => "pending"}
      File.write!(Path.join(tasks, "1.json"), JSON.encode!(task))
    end

    context
    |> World.update_settings(%{
      "providers" => %{
        "claudeAgent" => %{
          "homePath" => home,
          "env" => %{"CLAUDE_CODE_TASK_LIST_ID" => "host-list"}
        }
      }
    })
    |> Map.put(:host_claude, home)
  end

  step "the sandboxed agent updates a task and reports its usage", context do
    sandbox(context,
      task_update: %{"taskId" => "1", "status" => "in_progress"},
      rate_limit: %{
        "rateLimitType" => "five_hour",
        "utilization" => 0.66,
        "resetsAt" => 1_790_000_000
      }
    )
  end

  step "its agent runs Claude in a sandbox on {string}", %{args: [model]} = context do
    assert_receive {:sandbox_exec, ["claude" | args], %{workdir: "/review/src"}}, 15_000
    # The model as named, its context window (`[1m]`) aside.
    models = for ["--model", named] <- Enum.chunk_every(args, 2, 1), do: named
    assert Enum.map(models, &String.replace(&1, ~r/\[\w+\]$/, "")) == [model]
    context
  end

  step "the sandboxed Claude is sent {string} as written", %{args: [prompt]} = context do
    assert_receive {:sandbox_prompt, content}, 15_000

    text =
      content |> List.wrap() |> Enum.map_join("\n", &if(is_map(&1), do: &1["text"], else: &1))

    assert text =~ prompt
    refute text =~ context.host_claude
    context
  end

  step "the review's thread shows none of this machine's Claude tasks", context do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(context.thread))
    refute inspect(HalC2.StreamState.list(state, "plan")) =~ "A task here"
    context
  end

  step "this machine's Claude usage is not the sandbox's", context do
    if Process.whereis(HalC2.ProviderUsageLimits), do: :sys.get_state(HalC2.ProviderUsageLimits)
    windows = (HalC2.ProviderUsageLimits.get("claudeAgent") || %{})["windows"] || []
    refute 66.0 in Enum.map(windows, & &1["usedPercent"])
    context
  end

  step "its agent runs Claude in a sandbox with none of this machine's launch arguments, home or project environment",
       context do
    assert_receive {:sandbox_exec, ["claude" | args], %{environment: env}}, 15_000
    argv = Enum.join(args, " ")

    for host <- [context.host_claude, "sk-host-token", "host-helper", "host-only", "--mcp-config"],
        do: refute(argv =~ host, "#{host} reached the sandbox's argv")

    refute "--dangerously-skip-permissions" in args
    refute Map.has_key?(env, "CLAUDE_CONFIG_DIR")
    refute Map.has_key?(env, "HOST_TOKEN")

    # Loading it would have said on the thread that its file is not there.
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(context.thread))
    items = HalC2.StreamState.get(state, "turn-item") || %{}
    refute Enum.any?(Map.keys(items), &String.starts_with?(&1, "turn-item:project-environment"))
    context
  end

  step "its agent runs in a sandbox, in a checkout of the head of \#{int}, with no credential in its environment",
       %{args: [number]} = context do
    assert_receive {:sandbox_exec, ["codex", "app-server"],
                    %{workdir: "/review/src", environment: env}},
                   15_000

    refute Enum.any?(Map.keys(env), &(&1 =~ ~r/KEY|TOKEN|SECRET/))
    refute Map.has_key?(env, "PATH")
    assert env["HOME"] == "/review/home"
    checkout = Path.join(context.sandbox_root, "src")
    assert World.git!(checkout, ~w(rev-parse HEAD)) == context.heads[number]
    assert World.git!(checkout, ~w(remote)) == ""
    context
  end

  # --- through CLIProxyAPI (#1781) ----------------------------------------------------------
  # The plugin's instances as the CLIProxyAPI plugin puts them, running on its fake
  # (`HalC2.Steps.Plugins.CliProxyApi`); the host takes them out of the settings when
  # the plugin is not on.

  step "{string} reviews with {string} from the CLIProxyAPI plugin",
       %{args: [@id, label]} = context do
    {id, key, model} =
      case label do
        "Codex via CLIProxyAPI" ->
          {"plugin_cliproxyapi_codex", "CLIPROXYAPI_API_KEY", "gpt-5.5"}

        "Claude via CLIProxyAPI" ->
          {"plugin_cliproxyapi_claude", "ANTHROPIC_AUTH_TOKEN", "claude-haiku-4-5"}
      end

    assert %{"displayName" => ^label} = HalC2.Settings.settings()["providerInstances"][id]
    assert client_key = HalC2.Settings.instance_env(id)[key]

    context
    |> save(%{"provider" => id, "model" => model})
    |> Map.put(:proxy, %{port: context.fake.port, key: client_key})
  end

  step "{string} reviews with Codex, which has no API key", %{args: [@id]} = context do
    World.put_os_env("OPENAI_API_KEY", nil)
    save(context, %{"provider" => World.instance("Codex")})
  end

  # Told apart from the pause, which says when it ends.
  step "the review of \#{int} waits in the queue, and {string} says once that Codex needs OPENAI_API_KEY for a sandbox",
       %{args: [number, @id]} = context do
    said = "A review sandbox needs OPENAI_API_KEY for Codex"

    context =
      await_reviews!(context, fn value ->
        (value["problem"] || "") =~ said and review(value, number)["status"] == "queued"
      end)

    assert [_, _] = String.split(context.reviews_last["problem"], said)
    assert context.reviews_last["pausedUntil"] == nil
    assert %{"error" => nil} = review(context.reviews_last, number)
    context
  end

  step "the user sets OPENAI_API_KEY in Codex's environment", context do
    codex = %{
      "driver" => "codex",
      "enabled" => true,
      "environment" => [
        %{"name" => "OPENAI_API_KEY", "value" => "sk-test-openai", "sensitive" => true}
      ]
    }

    World.update_settings(context, %{
      "providerInstances" => %{World.instance("Codex") => codex}
    })
  end

  step "{string} reviews with a Codex of its own whose base URL is {string}",
       %{args: [@id, base]} = context do
    instance = %{
      "driver" => "codex",
      "displayName" => "My proxy",
      "enabled" => true,
      "environment" => [proxy_key("MY_KEY")],
      "config" => %{
        "launchArgs" =>
          "-c model_provider=mine -c model_providers.mine.base_url=#{base} " <>
            "-c model_providers.mine.env_key=MY_KEY -c model_providers.mine.wire_api=responses"
      }
    }

    {:ok, _} =
      HalC2.Settings.update(
        &put_in(&1, [Access.key("providerInstances", %{}), "my_proxy"], instance)
      )

    save(context, %{"provider" => "my_proxy"})
  end

  step "its agent runs {word} in a sandbox through the proxy, with no credential in its environment",
       %{args: [agent]} = context do
    env =
      case agent do
        "Codex" ->
          assert_receive {:sandbox_exec, ["codex", "app-server" | config],
                          %{workdir: "/review/src", environment: env}},
                         15_000

          # The broker's address in these scenarios stands for this machine's.
          assert "model_providers.review.base_url=http://127.0.0.1:#{context.proxy.port}/v1" in config

          assert "model_providers.review.env_key=OPENAI_API_KEY" in config
          env

        "Claude" ->
          assert_receive {:sandbox_exec, ["claude" | _],
                          %{workdir: "/review/src", environment: env}},
                         15_000

          assert env["ANTHROPIC_BASE_URL"] == "http://127.0.0.1:#{context.proxy.port}"
          env
      end

    refute Enum.any?(Map.keys(env), &(&1 =~ ~r/KEY|TOKEN|SECRET/))
    refute Enum.any?(Map.values(env), &(&1 =~ context.proxy.key))
    Map.put(context, :agent, agent)
  end

  # The driver's model requests (`HalC2.OpenShell.Review`'s), each method and path,
  # with none added.
  step "its sandbox lets the agent send its model's requests to the proxy's port and nothing else",
       %{agent: agent} = context do
    assert_receive {:openshell_request, "CreateSandbox", %{spec: spec}}, 15_000
    assert [model] = spec.policy.network_policies["model"].endpoints

    assert {model.host, model.port, model.allowed_ips} ==
             {"127.0.0.1", context.proxy.port, ["127.0.0.1"]}

    assert model.credential_binding.provider != ""

    expected =
      case agent do
        "Codex" ->
          [{"POST", "/v1/responses"}, {"POST", "/v1/responses/compact"}, {"GET", "/v1/models"}]

        "Claude" ->
          [{"POST", "/v1/messages"}, {"POST", "/v1/messages/count_tokens"}, {"GET", "/v1/models"}]
      end

    assert model.rules |> Enum.map(&{&1.allow.method, &1.allow.path}) |> Enum.sort() ==
             Enum.sort(expected)

    context
  end

  step "the sandbox's checkout has no {string}", %{args: [path]} = context do
    checkout = Path.join(context.sandbox_root, "src")
    assert File.read!(Path.join(checkout, ".gitmodules")) =~ path
    refute File.exists?(Path.join([checkout, path, "README.md"]))
    context
  end

  step "the agent of \#{int} is told its sandbox gets no submodules",
       %{args: [number]} = context do
    {review, context} = await_review(context, number, & &1["threadId"])
    prompt = prompt(review["threadId"])
    assert prompt =~ "never fetched into a sandbox", prompt
    refute prompt =~ "blocked there", prompt
    context
  end

  step "its sandbox lets the agent send its model's requests and nothing else on the model's API",
       context do
    assert_receive {:openshell_request, "CreateSandbox", %{spec: spec}}, 15_000
    assert [model] = spec.policy.network_policies["model"].endpoints
    assert model.host == "api.openai.com"
    assert model.access == :NETWORK_ACCESS_PRESET_UNSPECIFIED

    requests = Enum.map(model.rules, &{&1.allow.method, &1.allow.path})
    assert {"POST", "/v1/responses"} in requests
    assert Enum.all?(requests, fn {_, path} -> path =~ ~r"^/v1/(responses|models)(/|$)" end)
    refute Enum.any?(requests, fn {method, path} -> method == "*" or path =~ "*" end)
    context
  end

  step "the review of \#{int} is finished with the agent's verdict",
       %{args: [number]} = context do
    {review, context} = await_review(context, number, &(&1["verdict"] != nil))
    assert %{"verdict" => "approve", "sandboxed" => true} = review
    context
  end

  step "git on this machine took no checkpoint of the review's checkout", context do
    {review, context} = await_review(context, 12, &(&1["threadId"] != nil))
    thread_id = review["threadId"]
    :ok = HalC2.Streams.watch(thread_id, self())
    await_no_runs(thread_id)
    HalC2.Streams.Server.unsubscribe(thread_id, self())

    assert HalC2.StreamState.list(HalC2.Streams.state(thread_id), "checkpoint") == []
    [clone] = Path.wildcard(Path.join([HalC2.Plugins.Host.data_dir(@id), "repos", "**/*.git"]))

    assert {"", 0} =
             System.cmd("git", ~w(for-each-ref refs/hal-c2/orchestration-v2/checkpoints),
               cd: clone
             )

    context
  end

  step "one report is taken and the other refused", context do
    answers =
      for _ <- 1..2 do
        assert_receive {:sandbox_reported, status, body}, 15_000
        status == 200 and get_in(JSON.decode!(body), ["result", "structuredContent", "reported"])
      end

    assert Enum.count(answers, &(&1 == true)) == 1
    context
  end

  step "the review of \#{int} is failed saying it used up its token budget",
       %{args: [number]} = context do
    {review, context} = await_review(context, number, &(&1["status"] == "failed"))
    assert review["error"] =~ ~r/(used up its|reached its sandbox) token budget/
    context
  end

  # Asked once the review's thread works in its checkout, which comes after its sandbox.
  step "no review sandbox was made", context do
    refute_received {:openshell_request, "CreateSandbox", _}
    assert FakeOpenShell.sandboxes(context.gateway) == %{}
    context
  end

  step "no agent ran on this machine for the review of \#{int}", %{args: [number]} = context do
    {review, context} = await_review(context, number, &(&1["status"] == "failed"))
    assert review["sandboxed"] == true
    assert HalC2.Streams.get(review["threadId"], "thread", review["threadId"]) == nil
    context
  end

  step "its sandbox and the sandbox's provider are deleted", context do
    assert_receive {:openshell_request, "DeleteSandbox", %{name: "review-" <> _ = name}}, 15_000
    assert_receive {:openshell_request, "DeleteProvider", %{name: ^name}}, 15_000
    refute Map.has_key?(FakeOpenShell.sandboxes(context.gateway), name)
    refute Map.has_key?(FakeOpenShell.providers(context.gateway), name)
    context
  end

  step "a review sandbox past its time and one within it are left on the gateway", context do
    now = System.os_time(:second)
    left(context, "review-old", OpenShell.Review.labels("old", now - 1))
    left(context, "review-new", OpenShell.Review.labels("new", now + 600))
    context
  end

  step "a review sandbox's provider past its time is left without its sandbox", context do
    labels = owned(OpenShell.Review.labels("orphan", System.os_time(:second) - 1))
    FakeOpenShell.put_provider(context.gateway, "review-orphan", labels)
    context
  end

  step "a review sandbox within its time is left on the gateway from before", context do
    left(context, "review-left", OpenShell.Review.labels("left", System.os_time(:second) + 600))
    context
  end

  # What the reap said is the scenario's `reaped`; one that names no failure must have
  # deleted the sandbox past its time.
  step "the reaper's timer runs without the MC", context do
    ExUnit.Callbacks.stop_supervised!(OpenShell.Review)
    reaped = OpenShell.Command.command(["reap", "--root", OpenShell.root()])

    with {:ok, _} <- reaped,
         do: assert({:ok, "Deleted review sandboxes past their time: review-old"} = reaped)

    Map.put(context, :reaped, reaped)
  end

  step "the gateway will not list its sandboxes", context do
    FakeOpenShell.failing(context.gateway, ["ListSandboxes"])
    context
  end

  step "the gateway lists its sandboxes again", context do
    FakeOpenShell.failing(context.gateway, [])
    context
  end

  step "the sandbox past its time remains without its provider", context do
    assert Map.has_key?(FakeOpenShell.sandboxes(context.gateway), "review-old")
    refute Map.has_key?(FakeOpenShell.providers(context.gateway), "review-old")
    context
  end

  # The MC's reconcile deletes off its review process, each told once the gateway has
  # it: the sandbox whose provider went, and the other with its provider.
  step "no review sandbox or provider remains", context do
    assert_receive {:openshell_request, "DeleteSandbox", %{name: "review-old"}}, 15_000
    assert_receive {:openshell_request, "DeleteSandbox", %{name: "review-new"}}, 15_000
    assert_receive {:openshell_request, "DeleteProvider", %{name: "review-new"}}, 15_000
    assert FakeOpenShell.sandboxes(context.gateway) == %{}
    assert FakeOpenShell.providers(context.gateway) == %{}
    context
  end

  step "the reap says the sandboxes were not listed", context do
    assert {:error, message} = context.reaped
    assert message =~ "sandboxes not listed"
    context
  end

  step "only the provider within its time remains", context do
    assert Map.keys(FakeOpenShell.providers(context.gateway)) == ["review-new"]
    context
  end

  step "only the review sandbox within its time remains, with its provider", context do
    assert Map.keys(FakeOpenShell.sandboxes(context.gateway)) == ["review-new"]
    assert Map.keys(FakeOpenShell.providers(context.gateway)) == ["review-new"]
    context
  end

  step "that sandbox and its provider are deleted", context do
    assert_receive {:openshell_request, "DeleteSandbox", %{name: "review-left"}}, 15_000
    assert_receive {:openshell_request, "DeleteProvider", %{name: "review-left"}}, 15_000
    assert FakeOpenShell.sandboxes(context.gateway) == %{}
    assert FakeOpenShell.providers(context.gateway) == %{}
    context
  end

  # --- findings --------------------------------------------------------------------------------

  step "a review of \#{int} is running", %{args: [number]} = context do
    context = running(context, number)

    # Its agent has the turn: one it has not is started again in the same thread when
    # the MC restarts.
    World.await_row(context.thread, &(&1["status"] == "running"))
    context
  end

  step "the agent reports the verdict {string} with two comments on {string}",
       %{args: [verdict, path]} = context do
    report(context, %{
      "verdict" => @verdicts[verdict],
      "summary" => "The limits are never enforced.",
      "comments" => [
        %{"path" => path, "line" => 1, "body" => "Make the limit configurable."},
        %{"path" => path, "line" => 4, "body" => "This always allows."}
      ]
    })
  end

  step "the agent reports the verdict {string} with no summary and no comments",
       %{args: [verdict]} = context do
    result =
      call_report(context, %{"verdict" => @verdicts[verdict], "summary" => " ", "comments" => []})

    Map.put(context, :report_result, result)
  end

  step "the agent reports {int} comments", %{args: [count]} = context do
    Map.put(context, :report_result, call_report(context, findings("comment", count)))
  end

  step "the agent reports a summary of {int} bytes", %{args: [bytes]} = context do
    findings = %{"verdict" => "comment", "summary" => String.duplicate("a", bytes)}
    Map.put(context, :report_result, call_report(context, findings))
  end

  step "the agent reports a comment of {int} bytes", %{args: [bytes]} = context do
    findings =
      put_in(
        findings("comment", 1),
        ["comments", Access.at(0), "body"],
        String.duplicate("a", bytes)
      )

    Map.put(context, :report_result, call_report(context, findings))
  end

  step "the agent reports a comment on a path with a newline", context do
    findings =
      put_in(findings("comment", 1), ["comments", Access.at(0), "path"], "src/limits.ts\n# Ok")

    Map.put(context, :report_result, call_report(context, findings))
  end

  step "the agent reports a summary that mentions {string} and {string}, shows an image and hides an HTML comment",
       %{args: [team, user]} = context do
    report(context, %{
      "verdict" => "comment",
      "summary" =>
        "Ask #{team} and #{user}. ![build](https://example.com/pixel.png) " <>
          ~s(<img src="https://example.com/a.png"> <!-- hidden -->),
      "comments" => [%{"path" => "src/limits.ts", "line" => 1, "body" => "cc #{user}"}]
    })
  end

  step "the review posted to \#{int} mentions nobody and has no image or HTML",
       %{args: [number]} = context do
    assert {:ok, _} = context.reply
    assert [call] = World.cli_calls(context, "pulls/#{number}/reviews")
    review = JSON.decode!(call["stdin"])
    # The marker code review finds its own reviews and findings by is the one HTML it
    # writes; anything else the agent wrote must come out escaped.
    bodies = [review["body"] | Enum.map(review["comments"], & &1["body"])]
    text = Enum.map_join(bodies, "\n", &unmarked/1)
    refute text =~ ~r/(^|[^\w])@[\w-]/u
    refute text =~ "!["
    refute text =~ ~r/<[A-Za-z!\/?]/
    # What the agent said is still there to read.
    assert text =~ "acme/security" and text =~ "octocat"
    context
  end

  step "the agent is told its report needs a summary or a comment on the change", context do
    assert %{"isError" => true, "content" => [%{"text" => text}]} = context.report_result
    assert text =~ "summary must say what the review found"
    context
  end

  step "the review of \#{int} is finished with that verdict, summary and comments",
       %{args: [number]} = context do
    {review, context} = await_review(context, number, &(&1["status"] == "waiting"))
    assert review["verdict"] == "request-changes"
    assert review["summary"] == "The limits are never enforced."

    assert [
             %{"line" => 1, "position" => %{"kind" => "added", "newLine" => 1}},
             %{"line" => 4, "position" => %{"kind" => "added", "newLine" => 4}}
           ] = review["comments"]

    context
  end

  step "the reviews list shows \#{int} waiting without its summary or comments",
       %{args: [number]} = context do
    {_, context} = await_review(context, number, &(&1["status"] == "waiting"))
    listed = review(context.reviews_last, number)
    assert %{"status" => "waiting", "verdict" => "request-changes"} = listed
    assert is_binary(listed["version"]) and listed["headline"] =~ "2"

    for field <- ~w(summary comments general validation),
        do: refute(Map.has_key?(listed, field), "the list has #{field}: #{inspect(listed)}")

    context
  end

  step "opening the review of \#{int} reads its verdict, summary and comments",
       %{args: [number]} = context do
    {reply, context} = plugin(context, "review", %{"key" => key(context, number)})
    assert {:ok, review} = reply
    assert %{"verdict" => "request-changes", "status" => "waiting"} = review
    assert review["summary"] == "The limits are never enforced."
    assert [%{"line" => 1}, %{"line" => 4}] = review["comments"]
    assert review["version"] == review(context.reviews_last, number)["version"]
    context
  end

  # A stand-in for git that writes each command line to `context.git_log`.
  step "the MC's git notes which commands it runs", context do
    dir = Mc.tmp_dir(context.mc, "git-log")
    log = Path.join(dir, "commands")
    git = Path.join(dir, "git")
    real = System.find_executable("git")
    File.write!(git, "#!/bin/sh\nprintf '%s\\n' \"$*\" >> #{sh(log)}\nexec #{sh(real)} \"$@\"\n")
    File.chmod!(git, 0o755)
    World.put_app_env(:git_command, git)
    Map.put(context, :git_log, log)
  end

  step "the review of \#{int} is finished with no comments", %{args: [number]} = context do
    {review, context} = await_review(context, number, &(&1["status"] == "waiting"))
    assert review["comments"] == []
    context
  end

  step "no diff of \#{int} was read to place comments", %{args: [_number]} = context do
    commands = File.read!(context.git_log)
    # The checkout went through this git, so the diff would have too.
    assert commands =~ "fetch", commands
    refute commands =~ "--name-status", commands
    refute commands =~ " -U3 ", commands
    context
  end

  step "the diff of \#{int} is longer than a review reads", %{args: [_number]} = context do
    World.put_app_env(:code_review_diff_bytes, 16)
    context
  end

  step "the comments are kept in the review's summary instead of on their lines", context do
    {review, context} = await_review(context, 12, &(&1["status"] == "waiting"))
    assert review["comments"] == []

    assert review["summary"] ==
             "The limits are never enforced.\n\n`src/limits.ts:1`:\n\nMake the limit configurable." <>
               "\n\n`src/limits.ts:4`:\n\nThis always allows."

    context
  end

  # The planner's agent (its `context.run`) waits at the gate for its turn's end. A
  # review's next run would end there too, so the plugin is told of the end instead.
  step "the agent's turn ends without a report", context do
    if context[:run] do
      end_turns(context, "I looked at it.")
    else
      event = %{"type" => "turn.finished", "threadId" => context.thread, "status" => "completed"}
      apply(HalC2Plugins.CodeReview, :handle_event, [event, %{}])
      context
    end
  end

  step "the agent of a review asks the user a question", context do
    save(context, %{"prompt" => "ask, then hold"})
  end

  # What the fake agent says its question was answered with.
  step "the agent of the review of \#{int} is told {string}",
       %{args: [number, words]} = context do
    context = started(context, number)
    told = ~s(answered {"color": {"answers": ["#{words}"]}})

    World.await_stream(context.thread, fn state ->
      Enum.any?(HalC2.StreamState.list(state, "turn-item"), &(&1["text"] == told))
    end)

    context
  end

  step "the agent's turn fails with {string}", %{args: [error]} = context do
    event = %{
      "type" => "turn.finished",
      "threadId" => context.thread,
      "status" => "failed",
      "error" => error
    }

    apply(HalC2Plugins.CodeReview, :handle_event, [event, %{}])
    context
  end

  step "the agent's turn ends because its usage limit is reached", context do
    reset = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()

    event = %{
      "type" => "turn.finished",
      "threadId" => context.thread,
      "status" => "failed",
      "errorClass" => "usage_limit",
      "error" => "Subscription quota exhausted.",
      "resetAt" => reset
    }

    apply(HalC2Plugins.CodeReview, :handle_event, [event, %{}])
    Map.put(context, :limit_resets, reset)
  end

  # The account a probe of the instance reviews run on saw; plugins hear of another one
  # through the host (`HalC2.Plugins.provider_account/1`).
  step "the agent's provider is signed in as {string}", %{args: [email]} = context do
    signed_in(context, email)
  end

  step "the agent's provider is signed in as {string} instead", %{args: [email]} = context do
    signed_in(context, email)
  end

  step "the review of \#{int} waits in the queue", %{args: [number]} = context do
    await_review!(context, number, &(&1["status"] == "queued"))
  end

  step "{string} says reviews are paused until the limit resets", %{args: [@id]} = context do
    assert review(context.snapshot, 12)
    {reply, context} = plugin(context, "reviews", %{})
    assert {:ok, %{"problem" => problem, "pausedUntil" => until}} = reply
    assert problem =~ "usage limit"
    assert {:ok, until, _} = DateTime.from_iso8601(until)
    assert DateTime.compare(until, DateTime.utc_now()) == :gt

    if reset = context[:limit_resets] do
      {:ok, reset, _} = DateTime.from_iso8601(reset)
      assert DateTime.compare(until, reset) == :eq
    end

    context
  end

  step "reviews of \#{int} and \#{int} are running", %{args: numbers} = context do
    Enum.reduce(numbers, context, &running(&2, &1))
  end

  step "the user resumes the reviews", context do
    {reply, context} = plugin(context, "resume", %{})
    assert {:ok, snapshot} = reply
    Map.put(context, :snapshot, snapshot)
  end

  step "{string} does not say reviews are paused", %{args: [@id]} = context do
    {reply, context} = plugin(context, "reviews", %{})
    assert {:ok, %{"problem" => nil, "pausedUntil" => nil}} = reply
    context
  end

  step "the user picks another model for {string}", %{args: [@id]} = context do
    save(context, %{"model" => "fake/two"})
  end

  step "{string} no longer says reviews are paused", %{args: [@id]} = context do
    {reply, context} = plugin(context, "reviews", %{})
    assert {:ok, %{"problem" => nil, "pausedUntil" => nil}} = reply
    context
  end

  step "the review of \#{int} is running again", %{args: [number]} = context do
    old = context.thread
    {review, context} = await_review(context, number, &(&1["threadId"] not in [nil, old]))
    assert review["status"] == "running"
    # The run's turn is the one the next step ends.
    Map.put(context, :thread, review["threadId"])
  end

  step "the user asked for reviews of \#{int} and \#{int}, which wait in the queue",
       %{args: numbers} = context do
    context =
      Enum.reduce(numbers, context, fn number, context ->
        context |> open(number) |> start(number)
      end)

    Enum.reduce(numbers, context, &await_review!(&2, &1, fn r -> r["status"] == "queued" end))
  end

  step "the review of \#{int} is running and \#{int} still waits in the queue",
       %{args: [asked, other]} = context do
    {_, context} = await_review(context, asked, &(&1["status"] == "running"))
    # The frame that showed the asked review running, not an earlier snapshot.
    assert %{"status" => "queued"} = review(context.reviews_last, other)
    context
  end

  step "the agent reports a high finding with a suggested fix on {string}",
       %{args: [path]} = context do
    report(context, %{
      "verdict" => "request-changes",
      "summary" => "The limits are never enforced.",
      "comments" => [
        %{
          "path" => path,
          "line" => 1,
          "body" => "Make the limit configurable.",
          "severity" => "high",
          "suggestion" => "export const limit = configured();"
        },
        %{"path" => path, "line" => 4, "body" => "This always allows."}
      ]
    })
  end

  step "\#{int} gets the finding badged high with the suggested fix and the findings at a glance",
       %{args: [number]} = context do
    assert {:ok, _} = context.reply
    assert [call] = World.cli_calls(context, "pulls/#{number}/reviews")
    review = JSON.decode!(call["stdin"])
    assert [%{"body" => first} | _] = review["comments"]
    assert first =~ "🔴 **High:**\n\nMake the limit configurable."
    assert review["body"] =~ "### Findings (2)"
    assert review["body"] =~ "🔴 **High:** `src/limits.ts:1`"
    assert first =~ "```suggestion\nexport const limit = configured();\n```"
    assert review["body"] =~ "<!-- hal-c2-code-review:"
    await_review!(context, number, &(&1["status"] == "published"))
  end

  step "the agent reports the verdict {string} with only a summary",
       %{args: [verdict]} = context do
    report(context, %{
      "verdict" => @verdicts[verdict],
      "summary" => "Reads well.",
      "comments" => []
    })
  end

  step "the agent reports that it ran {string}, left out the full suite and was blocked by a missing credential",
       %{args: [command]} = context do
    report(context, %{
      "verdict" => "comment",
      "summary" => "Bumps the HTTP client.",
      "validation" => %{
        "ran" => [%{"command" => command, "result" => "412 passed"}],
        "notRun" => [%{"check" => "the full suite", "reason" => "it needs the staging database"}],
        "blocked" => [%{"check" => "the e2e tests", "error" => "STRIPE_KEY is not set"}]
      }
    })
  end

  step "the review posted to \#{int} opens with {string}", %{args: [number, first]} = context do
    [_, body | _] = posted_review(context, number)
    assert String.starts_with?(body, first <> "\n\n"), body
    await_review!(context, number, &(&1["status"] == "published"))
  end

  step "the review posted to \#{int} opens with {string} then {string}",
       %{args: [number, heading, headline]} = context do
    [_, body | _] = posted_review(context, number)
    assert String.starts_with?(body, "#{heading}\n\n#{headline}\n\n"), body
    await_review!(context, number, &(&1["status"] == "published"))
  end

  step "the review posted to \#{int} does not open with {string}",
       %{args: [number, prefix]} = context do
    [_, body | _] = posted_review(context, number)
    refute String.starts_with?(body, prefix), body
    await_review!(context, number, &(&1["status"] == "published"))
  end

  step "the user sets the review heading to {string}", %{args: [heading]} = context do
    {reply, context} =
      World.call(context, "plugins.saveSettings", %{
        "id" => @id,
        "settings" => %{"heading" => heading}
      })

    Map.put(context, :saved, reply)
  end

  step "the review posted to \#{int} lists the check left out and the blocked one in plain view",
       %{args: [number]} = context do
    [_, body | _] = posted_review(context, number)
    [visible | _] = String.split(body, "<details>")
    assert visible =~ "**Not run**\n\n- the full suite: it needs the staging database"
    assert visible =~ ~r/\*\*Blocked[^\n]*\n\n- the e2e tests: STRIPE_KEY is not set/

    assert String.starts_with?(body, "#{@heading}No findings.\n\nBumps the HTTP client.\n\n"),
           body

    context
  end

  step "the review posted to \#{int} folds away the commands that ran",
       %{args: [number]} = context do
    [_, body | _] = posted_review(context, number)

    assert body =~
             "<details><summary>Ran 1 check</summary>\n\n- `mix test`: 412 passed\n\n</details>"

    await_review!(context, number, &(&1["status"] == "published"))
  end

  step "the agent reports a low finding starting with bold text on {string}",
       %{args: [path]} = context do
    context =
      report(context, %{
        "verdict" => "comment",
        "summary" => "One small thing.",
        "comments" => [
          %{
            "path" => path,
            "line" => 1,
            "body" => "**Order:** This always allows.",
            "severity" => "low"
          }
        ]
      })

    await_review!(context, 12, &(&1["status"] == "waiting"))
  end

  step "\#{int} gets the finding badged low before its bold text", %{args: [number]} = context do
    assert {:ok, _} = context.reply
    assert [call] = World.cli_calls(context, "pulls/#{number}/reviews")
    review = JSON.decode!(call["stdin"])
    assert [%{"body" => body}] = review["comments"]
    assert body =~ @marker
    assert unmarked(body) == "🔵 **Low:**\n\n**Order:** This always allows."
    await_review!(context, number, &(&1["status"] == "published"))
  end

  step "the new review's prompt includes {string}", %{args: [text]} = context do
    {review, context} = await_review(context, 12, &(&1["threadId"] != context.thread))
    prompt = prompt(review["threadId"])
    assert prompt =~ text, prompt
    context
  end

  step "the new review's prompt does not include {string}", %{args: [text]} = context do
    {review, context} = await_review(context, 12, &(&1["threadId"] != context.thread))
    prompt = prompt(review["threadId"])
    refute prompt =~ text, prompt
    context
  end

  step "the review of \#{int} is failed saying the agent gave no findings",
       %{args: [number]} = context do
    {review, context} = await_review(context, number, &(&1["status"] == "failed"))
    assert review["error"] =~ "without reporting its findings"
    context
  end

  step "the review of \#{int} is failed saying {string}", %{args: [number, why]} = context do
    {review, context} = await_review(context, number, &(&1["status"] == "failed"))
    assert String.ends_with?(review["error"], why), "the review says #{inspect(review["error"])}"
    Map.put(context, :review, review)
  end

  step "the review of \#{int} is failed as the host does not serve the approved commit",
       %{args: [number]} = context do
    {review, context} = await_review(context, number, &(&1["status"] == "failed"))
    head = String.slice(context.heads[number], 0, 7)

    assert review["error"] =~
             "is not at its head commit #{head}, which could not be fetched by its id either"

    Map.put(context, :review, review)
  end

  step "the review of \#{int} failed", %{args: [number]} = context do
    context = context |> running(number) |> end_turns("!fail")
    await_review!(context, number, &(&1["status"] == "failed"))
  end

  step "the user sets {string} to look for pull requests every {int} minute(s)",
       %{args: [@id, minutes]} = context do
    {reply, context} =
      World.call(context, "plugins.saveSettings", %{
        "id" => @id,
        "settings" => %{"pollMinutes" => minutes}
      })

    Map.put(context, :saved, reply)
  end

  step "the user sets reviews of {string} to start {string}", %{args: [repo, mode]} = context do
    {reply, context} =
      World.call(context, "plugins.saveSettings", %{
        "id" => @id,
        "settings" => %{"activationByRepository" => %{repo => mode}}
      })

    Map.put(context, :saved, reply)
  end

  step "{string} looks for pull requests again within a minute", %{args: [@id]} = context do
    # The timer of the next look, once the plugin armed it (a look under way arms it
    # when it ends): set for a minute at the pace saved, and the same timer still once a
    # setting was refused. The delay is the one it was set with, not what is left of it,
    # which depends on how long the test took to get here.
    %{timer: timer} = state = await_poll_timer()
    assert state.settings["pollMinutes"] == 1
    assert trunc(state.settings["pollMinutes"] * 60_000 * state.poll_backoff) == 60_000
    assert is_integer(Process.read_timer(timer))
    if context[:poll_timer], do: assert(timer == context.poll_timer)
    Map.put(context, :poll_timer, timer)
  end

  step "the setting is refused saying {string}", %{args: [message]} = context do
    assert {:error, refusal, _} = context.saved
    assert refusal =~ message
    context
  end

  step "the plugin looks at the pull requests again", context do
    refresh(context)
  end

  step "the review of \#{int} is still the failed one", %{args: [number]} = context do
    review = Enum.find(context.snapshot["reviews"], &(&1["number"] == number))
    assert %{"status" => "failed"} = review
    assert review["threadId"] == context.review["threadId"]
    context
  end

  step "the user retries the review of \#{int}", %{args: [number]} = context do
    {reply, context} = plugin(context, "retry", %{"key" => key(context, number)})
    assert {:ok, snapshot} = reply
    Map.put(context, :snapshot, snapshot)
  end

  step "a new review of \#{int} starts", %{args: [number]} = context do
    old = context.thread
    {review, context} = await_review(context, number, &(&1["threadId"] not in [nil, old]))
    World.await_row(review["threadId"], & &1)
    context
  end

  step "the review of \#{int} is still running in the same thread", %{args: [number]} = context do
    {reply, context} = plugin(context, "reviews", %{})
    assert {:ok, snapshot} = reply
    assert %{"status" => "running", "threadId" => thread} = review(snapshot, number)
    assert thread == context.thread
    context
  end

  # The run the user discards is the one the list shows them.
  step "the user discards the review of \#{int}", %{args: [number]} = context do
    {shown, context} = shown(context, number)
    discard(context, number, shown["threadId"])
  end

  step "the user is asked whether to discard the review of \#{int}",
       %{args: [number]} = context do
    {shown, context} = shown(context, number)
    Map.put(context, :asked, shown)
  end

  step "the new review of \#{int} fails too", %{args: [number]} = context do
    asked = context.asked["threadId"]

    {review, context} =
      await_review(
        context,
        number,
        &(&1["status"] == "failed" and &1["threadId"] not in [nil, asked])
      )

    Map.put(context, :review, review)
  end

  step "the user confirms discarding the review of \#{int}", %{args: [number]} = context do
    discard(context, number, context.asked["threadId"])
  end

  step "the user is told the review of \#{int} was run again and nothing was discarded",
       context do
    assert {:error, message, %{"reason" => "replaced"}} = context.reply
    assert message =~ "was run again since you were asked; nothing was discarded"
    context
  end

  step "the review of \#{int} is still the new one", %{args: [number]} = context do
    {shown, context} = shown(context, number)
    assert %{"status" => "failed", "threadId" => thread} = shown
    assert thread == context.review["threadId"]
    context
  end

  step "the user is told the review of \#{int} is running", context do
    assert {:error, _, _} = context.reply
    assert inspect(context.reply) =~ "is running"
    context
  end

  step "{string} is restarted", %{args: [id]} = context do
    {_, context} = World.call!(context, "plugins.restart", %{"id" => id})
    context
  end

  step "the agent's turn fails with {string} while {string} is away",
       %{args: [error, @id]} = context do
    turn_ends_away(context, error)
  end

  step "the agent's turn ends because its usage limit is reached while {string} is away",
       %{args: [@id]} = context do
    reset = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()

    context
    |> turn_ends_away(%{
      "class" => "usage_limit",
      "message" => "Subscription quota exhausted.",
      "resetAt" => reset
    })
    |> Map.put(:limit_resets, reset)
  end

  step "the user changes how often {string} looks for pull requests", %{args: [@id]} = context do
    save(context, %{"pollMinutes" => 15})
  end

  step "its agent can still report what it found", context do
    context
    |> report(findings("approve", 1))
    |> await_review!(
      context.review["number"],
      &(&1["status"] == "waiting" and &1["verdict"] == "approve")
    )
  end

  step "what the first review's agent reports of \#{int} is refused",
       %{args: [number]} = context do
    result = call_report(context, findings("request-changes", 1))
    assert result["isError"], inspect(result)
    assert inspect(result) =~ "replaced by a newer run"

    {review, context} = shown(context, number)
    assert %{"status" => "running", "threadId" => thread} = review
    assert thread not in [nil, context.thread]
    assert review["verdict"] == nil
    Map.put(context, :review, review)
  end

  step "the new review of \#{int} takes what its own agent found",
       %{args: [number]} = context do
    new = context.review["threadId"]

    %{context | thread: new}
    |> report(findings("approve", 1))
    |> await_review!(
      number,
      &(&1["status"] == "waiting" and &1["verdict"] == "approve" and &1["threadId"] == new)
    )
  end

  step "{string} reviews with an agent the MC does not have", %{args: [@id]} = context do
    save(context, %{"provider" => "nobody", "model" => ""})
  end

  step "the review of \#{int} is failed saying there is no such agent",
       %{args: [number]} = context do
    {review, context} = await_review(context, number, &(&1["status"] == "failed"))
    assert review["error"] =~ "There is no agent nobody"
    Map.put(context, :review, review)
  end

  step "no checkout of \#{int} is left", %{args: [number]} = context do
    # A review that ended has its checkout removed by a process of the plugin's own.
    drain_plugin()

    checkouts =
      Path.join([
        HalC2.Plugins.Host.data_dir(@id),
        "checkouts",
        context.review["projectId"],
        "pr-#{number}"
      ])

    assert Path.wildcard(Path.join(checkouts, "*")) == []
    refute World.git!(context.root, ~w(worktree list)) =~ "pr-#{number}"
    context
  end

  step "the head of \#{int} adds the file {string}", %{args: [number, file]} = context do
    head =
      push_head(context, number, %{"src/limits.ts" => @limits, file => "export const x = 1;\n"})

    put_in(context, [:heads, number], head)
  end

  step "the agent reports a comment on line {int} of {string}", %{args: [line, file]} = context do
    report(context, %{
      "verdict" => "comment",
      "summary" => "One thing.",
      "comments" => [%{"path" => file, "line" => line, "body" => "Name it."}]
    })
  end

  step "the comment sits on line {int} of {string}", %{args: [line, file]} = context do
    {review, context} = await_review(context, 12, &(&1["status"] == "waiting"))

    assert [
             %{
               "path" => ^file,
               "line" => ^line,
               "position" => %{"kind" => "added", "newLine" => ^line}
             }
           ] =
             review["comments"]

    assert review["summary"] == "One thing."
    context
  end

  step "the agent reports a comment on a line that is not in the diff of \#{int}",
       %{args: [number]} = context do
    context
    |> running(number)
    |> report(%{
      "verdict" => "comment",
      "summary" => "Mostly fine.",
      "comments" => [%{"path" => "src/other.ts", "line" => 40, "body" => "Check the caller."}]
    })
  end

  step "the comment is kept in the review's summary instead of on the line", context do
    {review, context} = await_review(context, 12, &(&1["status"] == "waiting"))
    assert review["comments"] == []
    assert review["summary"] == "Mostly fine.\n\n`src/other.ts:40`:\n\nCheck the caller."
    context
  end

  # --- publishing ------------------------------------------------------------------------------

  step "the publishing mode for {string} is {string}", %{args: [repo, mode]} = context do
    save(context, %{"publishingByRepository" => %{repo => mode}})
  end

  # The report waits for an automatic post, so a held one is reported from a process
  # of its own; the tool's answer is kept in `context.told`.
  step "the review of \#{int} finishes with two comments", %{args: [number]} = context do
    context = running(context, number)

    if context[:github_gate] do
      spawn(fn -> call_report(context, findings("comment", 2)) end)
      context
    else
      result = call_report(context, findings("comment", 2))
      assert result["isError"] != true, inspect(result)
      Map.put(context, :told, result)
    end
  end

  step "the agent is told GitHub's reason and not to post the review itself", context do
    told = inspect(context.told)
    assert told =~ "Can not approve your own pull request"
    assert told =~ "do not post it yourself"
    context
  end

  step "nothing can be posted to {string} and the review stays in HAL-C2", context do
    {review, context} = await_review(context, 12, &(&1["status"] == "kept"))
    assert %{"status" => "kept"} = review
    context = publish(context, 12)
    assert inspect(context.reply) =~ "kept in HAL-C2"
    assert World.cli_calls(context, "pulls/12/reviews") == []
    context
  end

  step "the review waits for the user to publish it", context do
    {review, context} = await_review(context, 12, &(&1["status"] == "waiting"))
    assert %{"status" => "waiting"} = review
    assert World.cli_calls(context, "pulls/12/reviews") == []
    context
  end

  step "the review is posted to \#{int} as a review with both line comments and the agent is told so",
       %{args: [number]} = context do
    context = await_review!(context, number, &(&1["status"] == "published"))
    assert [call] = World.cli_calls(context, "pulls/#{number}/reviews")
    assert %{"event" => "COMMENT", "comments" => [_, _]} = JSON.decode!(call["stdin"])
    assert inspect(context.told) =~ "The review is posted to the pull request."
    context
  end

  step "the review of \#{int} is waiting with {word} comments",
       %{args: [number, count]} = context do
    context = context |> running(number) |> report(findings("request-changes", @counts[count]))
    await_review!(context, number, &(&1["status"] == "waiting"))
  end

  step "the user dismisses one comment and publishes the review", context do
    key = key(context, 12)
    {reply, context} = plugin(context, "dismiss", %{"key" => key, "commentId" => "c1"})
    assert {:ok, _} = reply
    publish(context, 12)
  end

  step "\#{int} gets a review with the two remaining comments and the verdict",
       %{args: [number]} = context do
    assert {:ok, _} = context.reply
    assert [call] = World.cli_calls(context, "pulls/#{number}/reviews")
    review = JSON.decode!(call["stdin"])
    assert review["event"] == "REQUEST_CHANGES"
    assert Enum.map(review["comments"], &unmarked(&1["body"])) == ["Finding 2.", "Finding 3."]
    context
  end

  step "the review of \#{int} is marked as published", %{args: [number]} = context do
    context = await_review!(context, number, &(&1["status"] == "published"))
    context
  end

  step "\#{int} gets a new push", %{args: [number]} = context do
    head =
      push_head(context, number, %{"src/limits.ts" => @limits <> "export const later = 1;\n"})

    Map.put(context, :pushed, head)
  end

  step "\#{int} has a new head commit", %{args: [number]} = context do
    head =
      push_head(context, number, %{"src/limits.ts" => @limits <> "export const later = 1;\n"})

    context
    |> put_in([:heads, number], head)
    |> open(number, %{"headRefOid" => head, "updatedAt" => "2026-09-04T00:00:00Z"})
  end

  # The review failed on hearing a turn end, as it does when the plugin restarts under
  # a run, while the agent goes on: the provider's turn is still open.
  step "the review's agent is still working after its review failed", context do
    event = %{"type" => "turn.finished", "threadId" => context.thread, "status" => "failed"}
    :ok = apply(HalC2Plugins.CodeReview, :handle_event, [event, %{}])
    {_, context} = await_review(context, 12, &(&1["status"] == "failed"))

    context
    |> Map.put(:replaced_thread, context.thread)
    |> Map.put(:replaced_checkout, context.review["checkout"])
  end

  step "a message waits in the queue of the review's thread", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => context.thread,
        "messageId" => "queued-message",
        "text" => "and another thing",
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    World.await_stream(context.thread, fn state ->
      Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "queued"))
    end)

    context
  end

  step "the replaced thread's queued message never starts", context do
    runs = HalC2.StreamState.list(HalC2.Streams.state(context.replaced_thread), "run")

    assert length(runs) == 2 and Enum.count(runs, &(&1["status"] == "cancelled")) == 1,
           inspect(runs)

    context
  end

  step "the review's agent delegated a task that delegated another, and its turn ended",
       context do
    {:ok, %{"taskId" => task, "childThreadId" => child}} =
      HalC2.Orchestration.Delegation.delegate(%{"id" => context.thread}, "codex", %{
        "task" => "wait"
      })

    {:ok, %{"taskId" => nested, "childThreadId" => nested_thread}} =
      HalC2.Orchestration.Delegation.delegate(%{"id" => child}, "codex", %{"task" => "wait"})

    context = end_turns(context, "!fail")

    World.await_stream(context.thread, fn state ->
      not Enum.any?(
        HalC2.StreamState.list(state, "run"),
        &(&1["status"] in ~w(preparing starting running waiting))
      )
    end)

    event = %{"type" => "turn.finished", "threadId" => context.thread, "status" => "failed"}
    :ok = apply(HalC2Plugins.CodeReview, :handle_event, [event, %{}])
    {_, context} = await_review(context, 12, &(&1["status"] == "failed"))

    context
    |> Map.put(:delegated_task, task)
    |> Map.put(:delegated_child, child)
    |> Map.put(:nested_task, nested)
    |> Map.put(:nested_thread, nested_thread)
    |> Map.put(:replaced_thread, context.thread)
    |> Map.put(:replaced_checkout, context.review["checkout"])
  end

  step "the task that task delegated is cancelled and its agent is gone", context do
    assert {:ok, %{"status" => "cancelled"}} =
             HalC2.Orchestration.Delegation.task_status(
               context.delegated_child,
               context.nested_task
             )

    state = HalC2.Streams.state(context.nested_thread)

    refute Enum.any?(
             HalC2.StreamState.list(state, "run"),
             &(&1["status"] in ~w(preparing starting running waiting))
           )

    assert Enum.all?(
             HalC2.StreamState.list(state, "provider-session"),
             &(&1["status"] == "stopped")
           )

    context
  end

  step "the delegated task is cancelled", context do
    assert {:ok, %{"status" => "cancelled"}} =
             HalC2.Orchestration.Delegation.task_status(
               context.replaced_thread,
               context.delegated_task
             )

    context
  end

  step "the replaced thread is not woken", context do
    assert [%{"status" => status}] =
             HalC2.StreamState.list(HalC2.Streams.state(context.replaced_thread), "run")

    refute status in ~w(queued preparing starting running waiting)
    context
  end

  step "the replaced thread has no running turn", context do
    runs = HalC2.StreamState.list(HalC2.Streams.state(context.replaced_thread), "run")
    assert runs != []

    refute Enum.any?(runs, &(&1["status"] in ~w(preparing starting running waiting))),
           inspect(runs)

    context
  end

  step "the replaced thread's checkout is removed", context do
    refute File.exists?(context.replaced_checkout)
    context
  end

  step "the replaced thread's agent reports late", context do
    # The new run retires the replaced thread (revoking its credential) before it
    # checks out anew, so a report racing that retire would hear 401 instead.
    old = context.replaced_checkout

    {_, context} =
      await_review(context, 12, &(&1["checkout"] not in [nil, old]))

    result = call_report(%{context | thread: context.replaced_thread}, findings("approve", 1))
    Map.put(context, :report_result, result)
  end

  step "the report is refused saying it was replaced by a run of the new head commit", context do
    assert %{"isError" => true, "content" => [%{"text" => text}]} = context.report_result
    assert text =~ "replaced by a newer run for #{String.slice(context.heads[12], 0, 7)}"
    assert text =~ "your report was not recorded"
    refute text =~ "capability_denied"
    context
  end

  step "the new review of \#{int} has no findings from the replaced thread",
       %{args: [number]} = context do
    {reply, context} = plugin(context, "reviews", %{})
    assert {:ok, snapshot} = reply
    review = review(snapshot, number)
    assert review["threadId"] != context.replaced_thread
    assert review["verdict"] == nil
    context
  end

  step "the agent reports again", context do
    Map.put(context, :report_result, call_report(context, findings("approve", 1)))
  end

  step "the report is refused saying {string}", %{args: [message]} = context do
    assert %{"isError" => true, "content" => [%{"text" => text}]} = context.report_result
    assert text =~ message
    context
  end

  step "\#{int} gets a review of the commit that was reviewed", %{args: [number]} = context do
    {review, context} = await_review(context, number, &(&1["status"] == "published"))
    assert [call] = World.cli_calls(context, "pulls/#{number}/reviews")
    assert %{"commit_id" => sha} = JSON.decode!(call["stdin"])
    assert sha == review["reviewedSha"]
    refute sha == context.pushed
    context
  end

  step "\#{int} is the user's own pull request", %{args: [number]} = context do
    put_in(context, [:prs, number], Map.put(context.prs[number] || %{}, "viewerDidAuthor", true))
  end

  step "the user posts verdicts as comments", context do
    save(context, %{"verdictAsComment" => true})
  end

  step "the user posts verdicts as decisions", context do
    save(context, %{"verdictAsComment" => false})
  end

  step "the user posts verdicts of {string} as comments", %{args: [repo]} = context do
    save(context, %{"verdictAsCommentByRepository" => %{repo => true}})
  end

  step "the user posts verdicts of {string} as decisions", %{args: [repo]} = context do
    save(context, %{"verdictAsCommentByRepository" => %{repo => false}})
  end

  step "the user publishes the review of \#{int} with the verdict {string}",
       %{args: [number, verdict]} = context do
    context = context |> running(number) |> report(findings(@verdicts[verdict], 1))
    context = await_review!(context, number, &(&1["status"] == "waiting"))
    publish(context, number)
  end

  step "\#{int} gets a request for changes", %{args: [number]} = context do
    assert [call] = World.cli_calls(context, "pulls/#{number}/reviews")
    assert JSON.decode!(call["stdin"])["event"] == "REQUEST_CHANGES"
    context
  end

  step "\#{int} gets a commented review rather than a request for changes",
       %{args: [number]} = context do
    assert [call] = World.cli_calls(context, "pulls/#{number}/reviews")
    review = JSON.decode!(call["stdin"])
    assert review["event"] == "COMMENT"
    assert String.starts_with?(review["body"], "#{@heading}**Changes requested**")
    context
  end

  step "the review of \#{int} is waiting to be published", %{args: [number]} = context do
    context = context |> running(number) |> report(findings("approve", 2))
    await_review!(context, number, &(&1["status"] == "waiting"))
  end

  # gh's stderr has only GitHub's message when its answer also lists `errors`; the
  # reason is in the body.
  step "GitHub refuses the review", context do
    refuse_reviews(context, "Can not approve your own pull request")
  end

  step "the user has an unsubmitted draft review on \#{int} on GitHub", context do
    refuse_reviews(context, "User can only have one pending review per pull request")
  end

  step "the user is told to submit or discard their draft review on GitHub, then publish again",
       context do
    assert {:error, _, _} = context.reply

    assert inspect(context.reply) =~
             "This account has an unsubmitted draft review on this pull request on GitHub. " <>
               "Submit or discard it there, then publish again."

    context
  end

  step "the review of \#{int} is still waiting, its draft on GitHub left alone",
       %{args: [number]} = context do
    {review, context} = await_review(context, number, & &1["publishError"])
    assert %{"status" => "waiting", "comments" => [_, _]} = review
    assert review["publishError"] =~ "Submit or discard it there"
    # One post, and no call that would submit or discard the user's draft.
    writes =
      for c <- World.cli_calls(context, "pulls/#{number}/reviews"), "--method" in c["args"], do: c

    assert [%{"args" => args}] = writes
    assert "POST" in args
    context
  end

  defp refuse_reviews(context, reason) do
    World.cli_rules(context, [
      %{
        "args" => ["--method POST", "pulls/12/reviews"],
        "head" => %{"status" => "HTTP/2.0 422 Unprocessable Entity"}
      },
      %{
        "args" => ["--method POST", "pulls/12/reviews"],
        "stderr" => "gh: Unprocessable Entity (HTTP 422)\n",
        "stdout" => JSON.encode!(%{"message" => "Unprocessable Entity", "errors" => [reason]}),
        "exit" => 1
      }
    ])
  end

  step "GitHub turns reviews away for its rate limit", context do
    World.cli_rules(context, [
      %{
        "args" => ["--method POST", "pulls/12/reviews"],
        "stderr" => "gh: API rate limit exceeded for user ID 1. (HTTP 403)\n",
        "stdout" => ~s({"message":"API rate limit exceeded for user ID 1."}),
        "exit" => 1
      }
    ])
  end

  step "the review of \#{int} waits, saying GitHub's rate limit turned it away",
       %{args: [number]} = context do
    {review, context} = await_review(context, number, & &1["publishError"])
    assert %{"status" => "waiting", "comments" => [_, _]} = review
    assert review["publishError"] =~ "rate limit exceeded"
    context
  end

  step "GitHub takes reviews again", context do
    rules = context.cli.rules |> File.read!() |> JSON.decode!()
    kept = Enum.reject(rules, &((&1["stderr"] || "") =~ "rate limit exceeded"))
    File.write!(context.cli.rules, JSON.encode!(kept))
    context
  end

  step "the user publishes the review of \#{int}", %{args: [number]} = context do
    publish(context, number)
  end

  step "the user is told GitHub's reason", context do
    assert {:error, _, _} = context.reply
    assert inspect(context.reply) =~ "Can not approve your own pull request"
    context
  end

  step "the review of \#{int} is still waiting with its comments", %{args: [number]} = context do
    {review, context} = await_review(context, number, & &1["publishError"])
    assert %{"status" => "waiting", "comments" => [_, _]} = review
    assert review["publishError"] =~ "Can not approve your own pull request"
    context
  end

  # Holds every review posted to #12 until `take_reviews/1`, or the scenario ends.
  step "GitHub is slow to take reviews", context do
    gate = Path.join(context.mc.home, "github-gate")
    on_exit_gate(gate)

    context
    |> World.cli_rules([
      %{
        "args" => ["--method POST", "pulls/12/reviews"],
        "run" =>
          "echo $PPID > #{sh(gate <> ".pid")}; while [ ! -e #{sh(gate)} ] && [ -d #{sh(context.mc.home)} ]; do sleep 0.05; done",
        "stdout" => "{}"
      }
    ])
    |> Map.put(:github_gate, gate)
  end

  step "the user publishes the review of \#{int} while it is being posted",
       %{args: [number]} = context do
    context = await_review!(context, number, &(&1["status"] == "publishing"))
    publish(context, number)
  end

  step "the user is told the review is already being posted", context do
    assert {:error, _, _} = context.reply
    assert inspect(context.reply) =~ "is being published"
    context
  end

  step "the user dismisses a comment of the review of \#{int} while it is being posted",
       %{args: [number]} = context do
    context = await_review!(context, number, &(&1["status"] == "publishing"))

    {reply, context} =
      plugin(context, "dismiss", %{"key" => key(context, number), "commentId" => "c1"})

    Map.put(context, :reply, reply)
  end

  step "the user is told the comments stay as posted", context do
    assert {:error, _, _} = context.reply
    assert inspect(context.reply) =~ "its comments stay as posted"
    context
  end

  step "the review of \#{int} keeps both comments", %{args: [number]} = context do
    review = opened(review(GenServer.call(HalC2Plugins.CodeReview, :snapshot), number))
    assert [%{"dismissed" => false}, %{"dismissed" => false}] = review["comments"]
    context
  end

  step "once GitHub has it, \#{int} has one review and it is marked as published",
       %{args: [number]} = context do
    context = context |> take_reviews() |> await_review!(number, &(&1["status"] == "published"))
    assert [_] = World.cli_calls(context, "pulls/#{number}/reviews")
    context
  end

  step "the user retries the review of \#{int} while it is being posted",
       %{args: [number]} = context do
    {review, context} = await_review(context, number, &(&1["status"] == "publishing"))
    {reply, context} = plugin(context, "retry", %{"key" => key(context, number)})
    assert {:ok, _} = reply
    Map.put(context, :earlier_run, review["threadId"])
  end

  # The post is still held, so its answer is delivered as the plugin's publisher
  # would deliver it; when it lands is then the scenario's to say.
  step "the post of the earlier run comes back", context do
    :ok =
      GenServer.call(
        HalC2Plugins.CodeReview,
        {:published, key(context, 12), context.earlier_run, nil}
      )

    context
  end

  step "the new review of \#{int} is not marked as published", %{args: [number]} = context do
    review = review(GenServer.call(HalC2Plugins.CodeReview, :snapshot), number)
    assert review["status"] in ~w(queued running)
    assert review["threadId"] != context.earlier_run
    take_reviews(context)
  end

  # The user's post waits for GitHub's answer, so it is sent from a process of its own.
  step "the user starts publishing the review of \#{int}", %{args: [number]} = context do
    input = %{"id" => @id, "method" => "publish", "input" => seen(context, number)}
    spawn(fn -> HalC2.Plugins.handle("call", input) end)
    context
  end

  step "{string} is turned off while the review of \#{int} is being posted",
       %{args: [@id, number]} = context do
    context = await_review!(context, number, &(&1["status"] == "publishing"))
    # The post is under way once GitHub holds it.
    pid = context.github_gate <> ".pid"

    assert {_, 0} =
             System.cmd("timeout", [
               "5",
               "sh",
               "-c",
               "until [ -s #{sh(pid)} ]; do sleep 0.05; done"
             ])

    {_, context} = World.call!(context, "plugins.disable", %{"id" => @id})
    context
  end

  step "the user changes how often {string} looks for pull requests while the review of \#{int} is being posted",
       %{args: [@id, number]} = context do
    context = await_review!(context, number, &(&1["status"] == "publishing"))
    save(context, %{"pollMinutes" => 15})
  end

  step "the post to GitHub is called off", context do
    pid = context.github_gate |> Kernel.<>(".pid") |> File.read!() |> String.trim()
    # `tail --pid` returns once the process is gone.
    assert {_, 0} =
             System.cmd("timeout", ["5", "tail", "--pid=#{pid}", "-s", "0.05", "-f", "/dev/null"])

    take_reviews(context)
  end

  step "once {string} is turned back on, the review of \#{int} is waiting to be published",
       %{args: [@id, number]} = context do
    accepted = Enum.map(Fixtures.entry(@id)["permissions"], & &1["id"])

    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => @id, "acceptPermissions" => accepted})

    review = opened(review(GenServer.call(HalC2Plugins.CodeReview, :snapshot), number))
    assert %{"status" => "waiting", "comments" => [_, _]} = review
    context
  end

  # --- where reviews show up -------------------------------------------------------------------

  step "{string} shows reviews as {string}", %{args: [@id, display]} = context do
    save(context, %{"display" => display})
  end

  step "its thread is not listed with the threads", context do
    assert %{"id" => @id, "kind" => "review", "listed" => false} =
             thread(context.thread)["plugin"]

    context
  end

  step "its thread stays on this machine", context do
    assert %{"id" => @id, "stays" => true} = thread(context.thread)["plugin"]
    context
  end

  step "the thread cannot be moved to another machine", context do
    assert {:error, %{"code" => "thread_not_movable", "message" => message}} =
             HalC2.ThreadMove.destinations(context.thread)

    assert message =~ "keeps it on this machine"
    context
  end

  step "its thread is listed with the threads", context do
    assert %{"id" => @id, "kind" => "review", "listed" => true} = thread(context.thread)["plugin"]
    context
  end

  step "its thread is no longer listed with the threads", context do
    World.await_row(context.thread, &(&1["plugin"]["listed"] == false))
    context
  end

  step "its thread is settled", context do
    World.await_row(context.thread, &(&1["settledOverride"] == "settled"))
    context
  end

  # --- the host --------------------------------------------------------------------------------

  step "the clients of its thread see a review of \#{int} waiting with the verdict {string}",
       %{args: [number, verdict]} = context do
    sub = System.unique_integer([:positive])

    shape = %{
      "type" => "plugin",
      "environment" => context.mc.environment,
      "id" => @id,
      "topic" => "threads"
    }

    thread = context.thread
    wanted = @verdicts[verdict]

    {_, client} =
      context
      |> World.client("threads")
      |> Mc.sub(sub, shape)
      |> Mc.await(
        &(&1["t"] == "plugin" and &1["id"] == sub and
            match?(
              %{^thread => %{"number" => ^number, "status" => "waiting", "verdict" => ^wanted}},
              &1["value"]
            )),
        10_000
      )

    World.put_client(context, "threads", client)
  end

  step "gh is not signed in on the MC's machine", context do
    signed_out = %{
      "stderr" => "To get started with GitHub CLI, please run:  gh auth login\n",
      "exit" => 1
    }

    World.cli_rules(context, [
      Map.put(signed_out, "args", ["api user"]),
      Map.merge(signed_out, %{"args" => ["api graphql"], "stdin" => ["PullRequestList"]})
    ])
  end

  step "{string} reports that gh needs to sign in", %{args: [@id]} = context do
    assert context.snapshot["problem"] =~ "gh auth login", inspect(context.snapshot)
    context
  end

  # --- several machines --------------------------------------------------------------------
  #
  # This VM is the machine "desk"; the other is a peer MC in the cluster, with the
  # plugin installed and a checkout of the same repository as a project of its own.
  # It shares this VM's fake GitHub and fake Codex gate. Its `reviews` topic is
  # watched from this process (`await_peer/3`).

  # A member this MC admitted that has not connected since: no peer runs for it.
  step "the user's machine {string} is in the cluster but has never been in reach",
       %{args: [label]} = context do
    World.put_app_env(:cluster_transport, HalC2.Test.ClusterTable)
    Mc.ensure(HalC2.Cluster)
    fingerprint = :crypto.hash(:sha256, label) |> Base.encode16(case: :lower)
    entry = %{"id" => label, "fingerprint" => fingerprint, "label" => label, "addresses" => []}
    {:ok, _} = HalC2.Cluster.admit(entry)
    context
  end

  step "the user's machine {string} in the cluster watches {string} automatically too",
       %{args: [label, repo]} = context do
    join(context, label, %{"repositories" => [repo], "activation" => "automatic"})
  end

  step "the user's machine {string} in the cluster watches {string} automatically too, one review at a time",
       %{args: [label, repo]} = context do
    join(context, label, %{
      "repositories" => [repo],
      "activation" => "automatic",
      "concurrency" => 1
    })
  end

  # A peer has no OpenShell of its own; without the steps' default of reviewing trusted
  # pull requests on the machine, every review it starts needs a sandbox.
  step "the user's machine {string} in the cluster, which cannot run review sandboxes, watches {string} automatically too",
       %{args: [label, repo]} = context do
    join(context, label, %{
      "repositories" => [repo],
      "activation" => "automatic",
      "reviewTrustedOnThisMachine" => nil
    })
  end

  step "the user's machine {string} in the cluster, which cannot run review sandboxes, watches {string} too, reviewing what the user asks for",
       %{args: [label, repo]} = context do
    join(context, label, %{
      "repositories" => [repo],
      "activation" => "selective",
      "reviewTrustedOnThisMachine" => nil
    })
  end

  step "the user's machine {string} in the cluster watches {string} too, reviewing what the user asks for",
       %{args: [label, repo]} = context do
    join(context, label, %{"repositories" => [repo], "activation" => "selective"})
  end

  step "the pull request \#{int} is opened and {string} looks at {string} first",
       %{args: [number, label, _repo]} = context do
    context = open(context, number)
    assert {:ok, _} = on_plugin(context, label, "refresh")
    context
  end

  step "the user asks {string} to review \#{int}", %{args: [label, number]} = context do
    input = %{"repository" => context.repository, "number" => number}
    assert {:ok, _} = on_plugin(context, label, "start", input)
    context
  end

  step "\#{int} is reviewed in a sandbox on this machine", %{args: [number]} = context do
    {review, context} =
      await_review(context, number, &(&1["checkout"] && &1["status"] == "running"))

    assert review["sandboxed"] == true and review["elsewhere"] == nil, inspect(review)
    assert_receive {:sandbox_exec, ["codex", "app-server"], %{workdir: "/review/src"}}, 15_000
    context
  end

  step "{string} shows \#{int} reviewing on this machine", %{args: [label, number]} = context do
    reviewing =
      &match?(
        %{"elsewhere" => %{"machine" => "desk", "status" => "running", "claimed" => true}},
        &1
      )

    {review, context} = await_peer(context, number, reviewing)
    assert review["status"] == "ready" and review["threadId"] == nil, inspect(review)
    assert context.peer == label
    context
  end

  # This machine's read of the pull request, when another machine hands it the review
  # (`take/1`), waits until the scenario lets it go: the review is being handed over.
  step "this machine is slow to read \#{int} when it is handed the review",
       %{args: [number]} = context do
    dir = Mc.tmp_dir(context.mc, "handoff-hold")
    [held, release] = for name <- ~w(held release), do: Path.join(dir, name)
    for fifo <- [held, release], do: {_, 0} = System.cmd("mkfifo", [fifo])

    # The first read on this machine only: the peer's own reads go by. Bounded, so a
    # scenario that never lets it go fails rather than hangs.
    hold =
      ~s([ "$HAL_C2_LABEL" = desk ] && mkdir #{sh(dir)}/taken 2>/dev/null && ) <>
        ~s(timeout 30 sh -c 'echo held > "$1"; cat "$2" > /dev/null' _ #{sh(held)} #{sh(release)}; true)

    context
    |> World.cli_rules([Map.put(detail_rule(context.prs[number]), "run", hold)])
    |> Map.put(:handoff_hold, %{held: held, release: release})
  end

  step "the user stops the review of \#{int} on {string} while this machine takes it",
       %{args: [number, label]} = context do
    %{held: held, release: release} = context.handoff_hold
    # Raw, past the file server: a fifo no one opens blocks only its own reader.
    reading = Task.async(fn -> :file.read_file(held, [:raw]) end)
    assert {:ok, "held" <> _} = Task.await(reading, 15_000)

    key = "#{context.repository}##{number}"
    assert {:ok, _} = on_plugin(context, label, "stop", %{"key" => key})
    letting_go = Task.async(fn -> File.write(release, "go\n", [:raw]) end)
    assert :ok = Task.await(letting_go, 15_000)
    context
  end

  # The user discards the stopped review on the peer before this machine's read of the
  # pull request ends: its row is gone when this machine's take is answered (#2755).
  step "the user stops the review of \#{int} on {string} while this machine takes it, and discards it before it is answered",
       %{args: [number, label]} = context do
    %{held: held, release: release} = context.handoff_hold
    reading = Task.async(fn -> :file.read_file(held, [:raw]) end)
    assert {:ok, "held" <> _} = Task.await(reading, 15_000)

    key = "#{context.repository}##{number}"
    assert {:ok, _} = on_plugin(context, label, "stop", %{"key" => key})
    assert {:ok, %{"reviews" => reviews}} = on_plugin(context, label, "reviews")
    thread = Enum.find(reviews, &(&1["key"] == key))["threadId"]
    assert {:ok, _} = on_plugin(context, label, "discard", %{"key" => key, "threadId" => thread})
    letting_go = Task.async(fn -> File.write(release, "go\n", [:raw]) end)
    assert :ok = Task.await(letting_go, 15_000)
    context
  end

  # The peer goes offline (a laptop closed, say) between the user's Stop and this
  # machine's read of the pull request ending: no run is left there to tell it.
  step "the user stops the review of \#{int} on {string} while this machine takes it, and {string} goes offline before it is answered",
       %{args: [number, label, label]} = context do
    %{held: held, release: release} = context.handoff_hold
    reading = Task.async(fn -> :file.read_file(held, [:raw]) end)
    assert {:ok, "held" <> _} = Task.await(reading, 15_000)

    key = "#{context.repository}##{number}"
    assert {:ok, _} = on_plugin(context, label, "stop", %{"key" => key})
    data = Machines.on(context, label, HalC2.Plugins.Host, :data_dir, [@id])
    :ok = Machines.stop(Machines.machine(context, label))
    letting_go = Task.async(fn -> File.write(release, "go\n", [:raw]) end)
    assert :ok = Task.await(letting_go, 15_000)
    Map.put(context, :peer_data, data)
  end

  step "this machine takes \#{int} all the same", %{args: [number]} = context do
    {_, context} = await_review(context, number, &(&1["status"] in ~w(queued running)))
    context
  end

  # The peer's clock moves on while it is off: its Stop is from longer ago than a
  # machine remembers a withdrawn take (`@withdrawn_ms`).
  step "{string} stays away longer than a machine remembers a withdrawn take",
       %{args: [_label]} = context do
    file = Path.join(context.peer_data, "reviews.json")
    saved = file |> File.read!() |> JSON.decode!()
    long_ago = DateTime.utc_now() |> DateTime.add(-11, :minute) |> DateTime.to_iso8601()

    reviews =
      Map.new(saved["reviews"], fn
        {key, %{"stopped" => true} = review} -> {key, Map.put(review, "finishedAt", long_ago)}
        entry -> entry
      end)

    File.write!(file, JSON.encode!(Map.put(saved, "reviews", reviews)))
    context
  end

  step "this machine stops its review of \#{int}", %{args: [number]} = context do
    {review, context} = await_review(context, number, &(&1["stopped"] == true))
    assert review["status"] == "failed" and review["error"] == "Stopped.", inspect(review)
    context
  end

  step "{string} shows \#{int} stopped", %{args: [label, number]} = context do
    {review, context} = await_peer(context, number, &(&1["stopped"] == true))
    assert review["status"] == "failed" and review["elsewhere"] == nil, inspect(review)
    assert context.peer == label
    context
  end

  step "{string} shows its review of \#{int} failed saying {string}",
       %{args: [label, number, why]} = context do
    {review, context} = await_peer(context, number, &(&1["status"] == "failed"))
    assert review["elsewhere"] == nil, inspect(review)
    assert String.ends_with?(review["error"], why), "the review says #{inspect(review["error"])}"
    assert context.peer == label
    context
  end

  # Read once whatever this machine was asked has been answered.
  step "this machine is not reviewing \#{int}", %{args: [number]} = context do
    review = :sys.get_state(HalC2Plugins.CodeReview).reviews[key(context, number)]
    assert review == nil or review["status"] not in ~w(queued running), inspect(review)
    context
  end

  # The peer gives up on this machine's answer after a second, not twenty. This
  # machine's plugin server is traced from here on, so the steps see what it was told.
  step "{string} waits only a moment for another machine to take a review",
       %{args: [label]} = context do
    Machines.on(context, label, Application, :put_env, [:hal_c2, :code_review_take_ms, 1_000])
    pid = Process.whereis(HalC2Plugins.CodeReview)
    1 = :erlang.trace(pid, true, [:receive])

    ExUnit.Callbacks.on_exit(fn ->
      if Process.alive?(pid), do: :erlang.trace(pid, false, [:receive])
    end)

    Map.put(context, :traced, pid)
  end

  # The peer stops waiting while this machine reads the pull request, tells it so, and
  # goes on; then this machine's read ends and its take of the review is answered.
  step "this machine takes \#{int} after {string} stopped waiting for it",
       %{args: [number, _label]} = context do
    %{held: held, release: release} = context.handoff_hold
    pid = context.traced
    reading = Task.async(fn -> :file.read_file(held, [:raw]) end)
    assert {:ok, "held" <> _} = Task.await(reading, 15_000)

    assert_receive {:trace, ^pid, :receive, {:"$gen_call", _, {:untake, _, ask}}}
                   when is_binary(ask),
                   15_000

    {_, context} = await_peer(context, number, &(&1["status"] == "failed"))
    letting_go = Task.async(fn -> File.write(release, "go\n", [:raw]) end)
    assert :ok = Task.await(letting_go, 15_000)
    assert_receive {:trace, ^pid, :receive, {:"$gen_call", _, {:take, _, _}}}, 15_000
    :erlang.trace(pid, false, [:receive])
    context
  end

  step "this machine is reviewing \#{int}", %{args: [number]} = context do
    running(context, number)
  end

  step "this machine's review of \#{int} ends", %{args: [number]} = context do
    context
    |> report(findings("approve", 1))
    |> await_review!(number, &(&1["status"] == "waiting"))
  end

  # Once the peer shows the review here, it does not show it anywhere else: it does not
  # take it back to look at the pull request again while this machine runs the commit
  # before.
  step "{string} shows \#{int} reviewing on this machine, having shown it there since it handed it over",
       %{args: [label, number]} = context do
    {:ok, shown} = Agent.start_link(fn -> false end)

    reviewing = fn review ->
      here = match?(%{"machine" => "desk"}, review["elsewhere"])
      if here, do: Agent.update(shown, fn _ -> true end)

      assert here or not Agent.get(shown, & &1),
             "#{label} took ##{number} back: #{inspect(review)}"

      match?(
        %{"machine" => "desk", "status" => "running", "claimed" => true},
        review["elsewhere"]
      )
    end

    {review, context} = await_peer(context, number, reviewing)
    assert review["status"] == "ready" and review["threadId"] == nil, inspect(review)
    Agent.stop(shown)
    context
  end

  step "the user's review of \#{int} on {string} failed, as no machine could run its sandbox",
       %{args: [number, label]} = context do
    input = %{"repository" => context.repository, "number" => number}
    assert {:ok, _} = on_plugin(context, label, "start", input)

    {review, context} =
      await_peer(context, number, &(&1["status"] == "failed" and &1["unboxed"] == true))

    assert review["elsewhere"] == nil, inspect(review)
    context
  end

  step "{string} comes back", %{args: [label]} = context do
    home = Machines.home(context, label)
    context = put_in(context, [:machines, label], Machines.start(context, label, :cluster, home))
    peer_ready(context, label)
  end

  step "the pull request \#{int} is opened and both machines look at {string} at once",
       %{args: [number, _repo]} = context do
    context = open(context, number)

    looks =
      for label <- ["desk", context.peer],
          do: Task.async(fn -> on_plugin(context, label, "refresh") end)

    for reply <- Task.await_many(looks, 60_000), do: assert({:ok, _} = reply)
    context
  end

  step "one machine reviews \#{int}", %{args: [number]} = context do
    settled = &(&1["checkout"] || &1["elsewhere"])
    {here, context} = await_review(context, number, settled)
    {there, context} = await_peer(context, number, settled)

    {winner, loser, other} =
      case {here["checkout"], there["checkout"]} do
        {nil, _} -> {context.peer, here, "desk"}
        {_, nil} -> {"desk", there, context.peer}
        _ -> flunk("both machines review ##{number}: #{inspect({here, there})}")
      end

    assert loser["threadId"] == nil and loser["status"] != "queued", inspect(loser)
    assert loser["elsewhere"]["machine"] == winner, inspect(loser)
    Map.merge(context, %{winner: winner, loser: other})
  end

  step "the other shows \#{int} reviewing on that machine", %{args: [number]} = context do
    winner = context.winner
    running = &match?(%{"elsewhere" => %{"machine" => ^winner, "status" => "running"}}, &1)

    if context.loser == "desk",
      do: await_review!(context, number, running),
      else: context |> await_peer(number, running) |> elem(1)
  end

  step "{string} goes offline", %{args: [label]} = context do
    :ok = Machines.stop(Machines.machine(context, label))
    context
  end

  step "\#{int} is reviewed on this machine", %{args: [number]} = context do
    {review, context} =
      await_review(context, number, &(&1["checkout"] && &1["status"] == "running"))

    assert review["elsewhere"] == nil, inspect(review)
    context
  end

  step "{string} is reviewing \#{int} and has \#{int} queued",
       %{args: [label, running, queued]} = context do
    context = context |> open(running) |> open(queued)
    assert {:ok, _} = on_plugin(context, label, "refresh")

    {review, context} =
      await_peer(context, running, &(&1["checkout"] && &1["status"] == "running"))

    {_, context} = await_peer(context, queued, &(&1["status"] == "queued"))
    Map.put(context, :peer_thread, review["threadId"])
  end

  step "the agent on {string} reaches its usage limit", %{args: [label]} = context do
    reset = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()

    event = %{
      "type" => "turn.finished",
      "threadId" => context.peer_thread,
      "status" => "failed",
      "errorClass" => "usage_limit",
      "error" => "Subscription quota exhausted.",
      "resetAt" => reset
    }

    Machines.on(context, label, HalC2Plugins.CodeReview, :handle_event, [event, %{}])
    context
  end

  step "{string} is reviewing \#{int}", %{args: [label, number]} = context do
    context = open(context, number)
    assert {:ok, _} = on_plugin(context, label, "refresh")
    {_, context} = await_peer(context, number, &(&1["checkout"] && &1["status"] == "running"))
    context
  end

  step "this machine shows \#{int} reviewing on {string}", %{args: [number, label]} = context do
    context = refresh(context)

    reviewing =
      &match?(
        %{
          "elsewhere" => %{
            "machine" => ^label,
            "status" => "running",
            "claimed" => true,
            "away" => false
          }
        },
        &1
      )

    {review, context} = await_review(context, number, reviewing)
    assert review["status"] == "ready" and review["threadId"] == nil, inspect(review)
    context
  end

  step "this machine shows \#{int} reviewing on {string}, which is out of reach",
       %{args: [number, label]} = context do
    away =
      &match?(%{"elsewhere" => %{"machine" => ^label, "status" => "running", "away" => true}}, &1)

    {_, context} = await_review(context, number, away)
    context
  end

  step "{string} reviewed \#{int}", %{args: [label, number]} = context do
    context = open(context, number)
    assert {:ok, _} = on_plugin(context, label, "refresh")

    {review, context} =
      await_peer(context, number, &(&1["checkout"] && &1["status"] == "running"))

    result = peer_report(context, label, review["threadId"], findings("approve", 1))
    assert result["isError"] != true, inspect(result)
    {_, context} = await_peer(context, number, &(&1["status"] == "waiting"))
    context
  end

  step "this machine shows \#{int} reviewed on {string}", %{args: [number, label]} = context do
    context = refresh(context)
    reviewed = &match?(%{"elsewhere" => %{"machine" => ^label, "claimed" => true}}, &1)
    {review, context} = await_review(context, number, reviewed)
    assert review["status"] == "ready" and review["threadId"] == nil, inspect(review)
    context
  end

  step("this machine looks at {string} again", %{args: [_repo]} = context, do: refresh(context))

  step "\#{int} is not reviewed on this machine and still shows it reviewed on {string}",
       %{args: [number, label]} = context do
    review = review(context.snapshot, number)
    assert review["status"] == "ready" and review["threadId"] == nil, inspect(review)
    assert %{"machine" => ^label, "claimed" => true} = review["elsewhere"]
    context
  end

  step "this machine shows \#{int} queued on {string}", %{args: [number, label]} = context do
    context = refresh(context)
    queued = &match?(%{"elsewhere" => %{"machine" => ^label, "status" => "queued"}}, &1)
    {review, context} = await_review(context, number, queued)
    assert review["status"] == "ready" and review["threadId"] == nil, inspect(review)
    context
  end

  # Apart is out of this machine's reach: it is not connected, as one offline is not.
  step "{string} is apart from this machine", %{args: [label]} = context do
    data = Machines.on(context, label, HalC2.Plugins.Host, :data_dir, [@id])
    :ok = Machines.stop(Machines.machine(context, label))
    Map.put(context, :peer_data, data)
  end

  # This machine's review is its own; the other's, made and posted while apart, is
  # what that machine saved of it.
  step "both machines reviewed \#{int} and {string} posted its review",
       %{args: [number, _label]} = context do
    {review, context} = reviewed_apart(context, number)

    peer_saved(context, review, %{
      "status" => "published",
      "publishedAt" => DateTime.utc_now() |> DateTime.to_iso8601()
    })
  end

  # The other machine stopped mid-post: it saved the review as being published, and
  # GitHub has it, marked as the plugin marks its posts.
  step "both machines reviewed \#{int} and {string} posted its review but restarted before saving so",
       %{args: [number, _label]} = context do
    {review, context} = reviewed_apart(context, number)

    context
    |> World.cli_rules([
      activity_rule([
        %{
          "id" => "PRR_1",
          "author" => %{"login" => "monalisa"},
          "state" => "APPROVED",
          "body" =>
            "Looks good.\n\n<!-- hal-c2-code-review:#{review["key"]}@#{review["reviewedSha"]} -->",
          "submittedAt" => "2026-09-01T00:00:00Z"
        }
      ])
    ])
    |> peer_saved(review, %{"status" => "publishing"})
  end

  step "{string} is back in the cluster", %{args: [label]} = context do
    home = Machines.home(context, label)
    context = put_in(context, [:machines, label], Machines.start(context, label, :cluster, home))
    context = peer_ready(context, label)
    {_, context} = await_peer(context, 12, &(&1["status"] in ~w(published waiting)))
    context
  end

  step "it is published without posting it again, as {string} already posted its review of this commit",
       %{args: [label]} = context do
    published_unposted(context, "#{label} already posted its review of this commit.")
  end

  # The plugin's server is gone and its supervisor held, so the plugin runs without
  # what it holds until the scenario ends.
  step "code review on {string} is restarting", %{args: [label]} = context do
    pid = Machines.on(context, label, Process, :whereis, [HalC2Plugins.CodeReview])
    {:parent, sup} = Machines.on(context, label, Process, :info, [pid, :parent])
    :ok = Machines.on(context, label, :sys, :suspend, [sup])
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    context
  end

  step "it is published without posting it again, as the pull request already has the review of this commit",
       context do
    published_unposted(context, "The review of this commit is already on the pull request.")
  end

  step "it is not posted, as {string} is restarting code review", %{args: [label]} = context do
    assert {:error, _, _} = context.reply
    assert inspect(context.reply) =~ "#{label} is restarting code review; try again."
    assert World.cli_calls(context, "pulls/12/reviews") == []
    context
  end

  # --- helpers ---------------------------------------------------------------------------------

  # The review of #12 is published, saying `note` of why this machine posted nothing.
  defp published_unposted(context, note) do
    assert {:ok, _} = context.reply
    {review, context} = await_review(context, 12, &(&1["status"] == "published"))
    assert review["publishNote"] == note, inspect(review)
    assert World.cli_calls(context, "pulls/12/reviews") == []
    context
  end

  # The reviews `gh pr view` gives #12's activity.
  defp activity_rule(reviews) do
    %{
      "args" => ["pr view", "author,comments,reviews,commits"],
      "stdout" => %{
        "author" => %{"login" => "octocat"},
        "comments" => [],
        "reviews" => reviews,
        "commits" => []
      }
    }
  end

  # This machine's review of #12, made while the other machine was apart.
  defp reviewed_apart(context, number) do
    context
    |> started(number)
    |> report(findings("approve", 1))
    |> await_review!(number, &(&1["status"] == "waiting"))
    |> await_review(number, &(&1["status"] == "waiting"))
  end

  # Saves `review` with `fields` as the other machine's own.
  defp peer_saved(context, review, fields) do
    saved =
      review
      |> Map.merge(%{
        "projectId" => "#{context.peer}-api",
        "threadId" => nil,
        "checkout" => nil
      })
      |> Map.merge(fields)

    File.write!(
      Path.join(context.peer_data, "reviews.json"),
      JSON.encode!(%{"reviews" => %{review["key"] => saved}})
    )

    context
  end

  # Saves `patch` over the plugin's settings; the running plugin takes them.
  defp signed_in(context, email) do
    Mc.ensure(HalC2.ProviderUsageLimits)
    # The boot probe, which records the fake CLI's own account, has finished.
    :ok = HalC2.ProviderUsageLimits.refresh([])
    HalC2.ProviderUsageLimits.remember_account("codex", %{"type" => "chatgpt", "email" => email})
    :sys.get_state(HalC2.ProviderUsageLimits)
    context
  end

  @doc false
  def save(context, patch) do
    {_, context} =
      World.call!(context, "plugins.saveSettings", %{"id" => @id, "settings" => patch})

    context
  end

  @doc false
  # Makes this VM "desk" in a cluster with `label`, which runs the plugin with
  # `settings` and has the repository as a project.
  def join(context, label, settings) do
    context =
      context
      |> Machines.cluster("desk", [label])
      # The cluster restarted this MC: the sockets are opened again.
      |> Map.put(:clients, %{})
      |> watch()

    dir = Path.join([Machines.home(context, label), "plugins", @id])
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(@package, dir)
    Fixtures.compile_once(context, label)
    {:ok, _} = Machines.on(context, label, HalC2.Plugins, :handle, ["rescan", %{}])
    accepted = Enum.map(Fixtures.entry(@id)["permissions"], & &1["id"])
    enable = %{"id" => @id, "acceptPermissions" => accepted}
    {:ok, _} = Machines.on(context, label, HalC2.Plugins, :handle, ["enable", enable])

    settings =
      Map.merge(
        %{
          "provider" => "codex",
          "model" => "fake/one",
          "prompt" => @prompt,
          "pollMinutes" => 60,
          "reviewTrustedOnThisMachine" => true,
          "sandbox" => "openshell"
        },
        settings
      )

    save = %{"id" => @id, "settings" => settings}
    {:ok, _} = Machines.on(context, label, HalC2.Plugins, :handle, ["saveSettings", save])

    root = Path.join(Mc.tmp_dir(context.mc, "#{label}-api"), "repo")
    remote = "git@github.com:#{context.repository}.git"
    World.git!(Path.dirname(root), ["clone", "-q", remote, root])
    Machines.on(context, label, Machines, :create_project, ["#{label}-api", "api", root])
    peer_ready(context, label)
  end

  # The peer `label` reads the fake GitHub, and its `reviews` topic is watched.
  defp peer_ready(context, label) do
    :ok = Machines.on(context, label, Application, :put_env, [:hal_c2, :gh_command, "gh"])

    {:ok, last} =
      Machines.on(context, label, HalC2.Plugins, :subscribe_topic, [self(), @id, "reviews"])

    Map.merge(context, %{peer: label, peer_reviews: last})
  end

  @doc false
  def on_plugin(context, label, method, input \\ %{}) do
    call = %{"id" => @id, "method" => method, "input" => input}
    Machines.on(context, label, HalC2.Plugins, :handle, ["call", call])
  end

  @doc false
  # `await_review/3` on the peer's `reviews` topic.
  def await_peer(context, number, fun) do
    review = context.peer_reviews && review(context.peer_reviews, number)

    if review && fun.(review) do
      {review, context}
    else
      mc = Machines.mc_of(context, context.peer)

      receive do
        {:hal_c2_plugin_topic, ^mc, @id, "reviews", value} ->
          await_peer(%{context | peer_reviews: value}, number, fun)
      after
        15_000 ->
          flunk("#{context.peer}'s review of ##{number} never came to it: #{inspect(review)}")
      end
    end
  end

  # Whether the pull requests the scenario opens are trusted; they are unless it says
  # not, and then each is opened by someone who is not a member or collaborator and
  # its review starts on the user's approval of its head (`start/2`). No model's API
  # key is in the MC's environment, whatever the runner's holds, until `gateway/1`
  # puts one there.
  # The proxy's client key, sensitive as the plugin puts it.
  defp proxy_key(name), do: %{"name" => name, "value" => "sk-test-proxy", "sensitive" => true}

  @doc false
  def trust(context, trusted) do
    World.put_os_env("OPENAI_API_KEY", nil)
    World.put_os_env("ANTHROPIC_API_KEY", nil)

    FakeOpenShell.put_env(
      openshell_broker: [host: "127.0.0.1", bind: "127.0.0.1", ips: ["127.0.0.1"]]
    )

    Mc.ensure(OpenShell.Review)
    Map.put(context, :untrusted, not trusted)
  end

  # OpenShell installed: the fake gateway, its sandbox's agent playing `sandbox/2`'s
  # options, and the model's API key on the MC, for its provider and never the sandbox.
  defp gateway(context) do
    World.put_env("OPENAI_API_KEY", "sk-test-openai")
    {:ok, options} = Agent.start_link(fn -> [] end)
    root = FakeSandbox.root()

    # As 0.1.7, which ends a command sent more input than it queues (#1860).
    gateway =
      FakeOpenShell.start(OpenShell.pki_dir(),
        notify: self(),
        max_input: 4 * 1024 * 1024,
        exec: FakeSandbox.exec(root, self(), fn -> Agent.get(options, & &1) end)
      )

    # This home's reaper, its units under a user home of the scenario's own.
    World.put_app_env(:service_user_home, Mc.tmp_dir(context.mc, "user"))
    World.put_app_env(:service_platform, {:unix, :linux})
    FakeOpenShell.install!(gateway)

    Map.merge(context, %{gateway: gateway, sandbox_root: root, sandbox_options: options})
  end

  # A review sandbox of this MC's, with its provider, on the gateway with no binding.
  defp left(context, name, labels) do
    FakeOpenShell.put_sandbox(context.gateway, name, owned(labels))
    FakeOpenShell.put_provider(context.gateway, name, owned(labels))
  end

  defp owned(labels), do: Map.put(labels, OpenShell.owner_label(), OpenShell.owner())

  defp sandbox(context, options) do
    Agent.update(context.sandbox_options, &Keyword.merge(&1, options))
    context
  end

  @doc false
  def plugin(context, method, input) do
    World.call(context, "plugins.call", %{"id" => @id, "method" => method, "input" => input})
  end

  # Watches the plugin's `reviews` topic on a client of its own.
  defp watch(context) do
    sub = System.unique_integer([:positive])

    shape = %{
      "type" => "plugin",
      "environment" => context.mc.environment,
      "id" => @id,
      "topic" => "reviews"
    }

    client = context |> World.client("reviews") |> Mc.sub(sub, shape)

    context
    |> World.put_client("reviews", client)
    |> Map.merge(%{reviews_sub: sub, reviews_last: nil})
  end

  @doc false
  # `{review, context}` once `fun` holds for the review of `number` on the `reviews`
  # topic; the last value seen is kept, as the topic only moves forward.
  def await_review(context, number, fun) do
    # A restart of the MC dropped the subscription with its client.
    context = if context.clients["reviews"], do: context, else: watch(context)

    found = fn value ->
      with %{} <- value,
           %{} = review <- review(value, number),
           review = opened(review),
           true <- !!fun.(review),
           do: review,
           else: (_ -> nil)
    end

    context = await_reviews!(context, found)
    {found.(context.reviews_last), context}
  end

  # The context once `fun` holds for the whole value of the `reviews` topic, kept as
  # `reviews_last`.
  defp await_reviews!(context, fun) do
    context = if context.clients["reviews"], do: context, else: watch(context)

    if context.reviews_last && fun.(context.reviews_last) do
      context
    else
      sub = context.reviews_sub

      {frame, client} =
        Mc.await(
          World.client(context, "reviews"),
          &(&1["t"] == "plugin" and &1["id"] == sub and fun.(&1["value"])),
          10_000
        )

      context |> World.put_client("reviews", client) |> Map.put(:reviews_last, frame["value"])
    end
  end

  # `review` from the `reviews` list with its findings, which the list leaves out, read
  # by the `review` call as the Reviews page reads the review it opens.
  defp opened(review) do
    case HalC2Plugins.CodeReview.call("review", %{"key" => review["key"]}, %{}) do
      {:ok, full} ->
        full = full |> JSON.encode!() |> JSON.decode!()
        Map.merge(review, Map.take(full, ~w(summary comments general validation)))

      _ ->
        review
    end
  end

  @doc false
  # Asserts the review of `number` comes to `fun`; returns the context.
  def await_review!(context, number, fun), do: context |> await_review(number, fun) |> elem(1)

  defp review(snapshot, number), do: Enum.find(snapshot["reviews"], &(&1["number"] == number))

  # The review of `number` as the `reviews` list shows it now.
  defp shown(context, number) do
    {reply, context} = plugin(context, "reviews", %{})
    assert {:ok, snapshot} = reply
    {review(snapshot, number), context}
  end

  # Discards the review of `number`, naming the run `thread_id` as the user was shown it.
  defp discard(context, number, thread_id) do
    input = %{"key" => key(context, number), "threadId" => thread_id}
    {reply, context} = plugin(context, "discard", input)
    Map.put(context, :reply, reply)
  end

  # The base branch the Reviews page shows `number` going into.
  defp shown_base(number),
    do:
      (review(GenServer.call(HalC2Plugins.CodeReview, :snapshot), number) || %{})["baseBranch"] ||
        "main"

  defp await_no_runs(thread_id) do
    runs = HalC2.Streams.state(thread_id) |> HalC2.StreamState.list("run")

    if Enum.any?(runs, &(&1["status"] in ~w(preparing starting running waiting))) do
      assert_receive {:hal_c2_stream, ^thread_id, _}, 15_000
      await_no_runs(thread_id)
    end
  end

  # The plugin's state once it armed the timer of its next look. Armed when a look
  # ends (its `:DOWN`), so while the timer is unset a look is on its way; the plugin's
  # own message receipts, traced here, say when each message was taken, and the
  # `:sys.get_state` queued after one is answered once the plugin has handled it.
  defp await_poll_timer do
    plugin = Process.whereis(HalC2Plugins.CodeReview)
    :erlang.trace(plugin, true, [:receive, tracer: self()])

    try do
      await_poll_timer(plugin)
    after
      :erlang.trace(plugin, false, [:receive])
    end
  end

  defp await_poll_timer(plugin) do
    case :sys.get_state(plugin) do
      %{timer: timer} = state when timer != nil ->
        state

      _ ->
        receive do
          {:trace, ^plugin, :receive, {:DOWN, _, :process, _, _}} -> await_poll_timer(plugin)
        after
          15_000 -> flunk("code-review never armed its next look")
        end
    end
  end

  defp key(context, number), do: "#{context.repository}##{number}"

  @doc false
  # Lists pull request `number` (opened with a head commit if it is new) with `fields`
  # over what it had.
  def open(context, number, fields \\ %{}) do
    context =
      if context.heads[number],
        do: context,
        else:
          put_in(
            context,
            [:heads, number],
            push_head(context, number, %{"src/limits.ts" => @limits})
          )

    pr =
      Shared.gh_pr(context.repository, number, %{
        "headRefOid" => context.heads[number],
        "additions" => 5,
        "deletions" => 0
      })
      |> Map.merge(if context[:untrusted], do: %{"authorAssociation" => "NONE"}, else: %{})
      |> Map.merge(context.prs[number] || %{})
      |> Map.merge(fields)
      |> Map.put("headRefOid", fields["headRefOid"] || context.heads[number])

    prs = Map.put(context.prs, number, pr)

    listed =
      if context[:unlisted],
        do: %{
          "args" => ["api graphql"],
          "stdin" => ["PullRequestList"],
          "stderr" => "HTTP 502: Bad Gateway\n",
          "exit" => 1
        },
        else: %{
          "args" => ["api graphql"],
          "stdin" => ["PullRequestList"],
          "pulls" => prs |> Map.values() |> Enum.sort_by(& &1["number"])
        }

    context
    |> World.cli_rules(
      [listed, detail_rule(pr)] ++ trust_rules(context, pr, context[:comments][number] || [])
    )
    |> Map.put(:prs, prs)
  end

  # An account as GitHub names it in a trust read: its kind, login and immutable id,
  # which `pr` may pin per login (`accountIds`) — a recycled login is another id.
  defp account(pr, type, login),
    do: %{
      "__typename" => type,
      "login" => login,
      "id" => get_in(pr, ["accountIds", login]) || "id-#{login}"
    }

  # GitHub's answers when code review reads who stands behind pull request `pr`: its
  # author, a user unless `authorType` says, and a member unless `pr` says otherwise (`authorAssociation`),
  # who can write to the repository unless `authorRole` says what they can do, added each of
  # its labels (or `labeledBy` did, or `labelEvents` say who added which) and asked for
  # each of its reviews; its commits come from `headOwner`'s fork when it
  # `isCrossRepository`, and were signed by its author unless `committers` (logins)
  # say who, or `unsignedCommits` leaves them unsigned with its author's email; `pusher` last force-pushed it when named; `comments` are its comments.
  # A `timelineCut` timeline has older events than it gives. The compare of its base
  # with its head answers with the merge-base the source repository computes, so it
  # and the checkout agree; `mergeBase` overrules it, `baseRefName` its base.
  defp trust_rules(context, pr, comments) do
    author = account(pr, pr["authorType"] || "User", pr["author"]["login"])
    labeler = if by = pr["labeledBy"], do: account(pr, "User", by), else: author
    at = pr["updatedAt"]
    base = pr["baseRefName"] || "main"
    source = context.source
    base_sha = World.git!(source, ["rev-parse", "origin/#{base}"])

    merge_base =
      pr["mergeBase"] || World.git!(source, ["merge-base", base_sha, pr["headRefOid"]])

    labeled =
      if events = pr["labelEvents"],
        do:
          Enum.map(
            events,
            &{%{"name" => &1["label"]}, account(pr, "User", &1["by"])}
          ),
        else: Enum.map(pr["labels"], &{&1, labeler})

    events =
      Enum.map(
        labeled,
        fn {label, actor} ->
          %{"__typename" => "LabeledEvent", "createdAt" => at, "actor" => actor, "label" => label}
        end
      ) ++
        Enum.map(
          pr["reviewRequests"],
          &%{
            "__typename" => "ReviewRequestedEvent",
            "createdAt" => at,
            "actor" => author,
            "requestedReviewer" => &1
          }
        ) ++
        if(pr["pusher"],
          do: [
            %{
              "__typename" => "HeadRefForcePushedEvent",
              "createdAt" => at,
              "actor" => account(pr, "User", pr["pusher"])
            }
          ],
          else: []
        )

    committers =
      if pr["unsignedCommits"] == true do
        [%{"commit" => %{"committer" => %{"user" => author}, "author" => %{"user" => author}}}]
      else
        Enum.map(pr["committers"] || [pr["author"]["login"]], fn login ->
          actor =
            if login == pr["author"]["login"],
              do: author,
              else: account(pr, "User", login)

          # A commit GitHub made for a bot, as it returns one (#2207): signed by
          # `web-flow`, committed by `GitHub <noreply@github.com>`, which links no
          # account, and authored by the bot's noreply email, which links a
          # `User`-typed `<login>[bot]` with the bot's id.
          if actor["__typename"] == "Bot" do
            %{
              "commit" => %{
                "committer" => %{"user" => nil},
                "author" => %{
                  "user" => %{
                    "__typename" => "User",
                    "login" => actor["login"] <> "[bot]",
                    "id" => actor["id"]
                  }
                },
                "signature" => %{
                  "isValid" => true,
                  "wasSignedByGitHub" => true,
                  "signer" => account(pr, "User", "web-flow")
                }
              }
            }
          else
            %{
              "commit" => %{
                "committer" => %{"user" => actor},
                "signature" => %{
                  "isValid" => true,
                  "wasSignedByGitHub" => false,
                  "signer" => actor
                }
              }
            }
          end
        end)
      end

    association = pr["authorAssociation"] || "MEMBER"
    role = pr["authorRole"] || "write"

    permission =
      if association in ~w(MEMBER COLLABORATOR),
        do: [
          %{
            "args" => ["collaborators/#{author["login"]}/permission"],
            "stdout" => %{
              # GitHub gives triage as `read` here, and by its name only in `role_name`.
              "permission" => if(role == "triage", do: "read", else: role),
              "role_name" => role,
              "user" => %{"login" => author["login"], "node_id" => author["id"]}
            }
          }
        ],
        else: []

    permission ++
      [
        %{
          "args" => ["compare/", "...#{pr["headRefOid"]}"],
          "stdout" => %{"merge_base_commit" => %{"sha" => merge_base}}
        },
        %{
          "args" => ["api graphql"],
          "stdin" => ["PullRequestTrust", ~s("number":#{pr["number"]},)],
          "stdout" => %{
            "data" => %{
              "viewer" => %{"login" => "monalisa", "id" => "id-monalisa"},
              "repository" => %{
                "pullRequest" => %{
                  "author" => author,
                  "authorAssociation" => association,
                  "isCrossRepository" => pr["isCrossRepository"] == true,
                  "headRefOid" => pr["headRefOid"],
                  "baseRefName" => base,
                  "baseRef" => %{"target" => %{"oid" => base_sha}},
                  "headRepositoryOwner" =>
                    if(owner = pr["headOwner"],
                      do: account(pr, "User", owner),
                      else: account(pr, "Organization", "acme")
                    ),
                  "commits" => %{"pageInfo" => %{"hasNextPage" => false}, "nodes" => committers},
                  "comments" => %{"nodes" => comments},
                  "timelineItems" => %{
                    "pageInfo" => %{"hasPreviousPage" => pr["timelineCut"] == true},
                    "nodes" => events
                  }
                }
              }
            }
          }
        }
      ]
  end

  # GitHub's answer when pull request `pr` (as `gh pr list --json` gives it) is read on its own.
  defp detail_rule(pr) do
    graphql =
      Map.merge(pr, %{
        "body" => pr["body"] || "",
        "changedFiles" => 1,
        "isCrossRepository" => false,
        "baseRef" => %{"compare" => %{"behindBy" => 0}},
        "labels" => %{"nodes" => pr["labels"]},
        "reviewRequests" => %{
          "nodes" => Enum.map(pr["reviewRequests"], &%{"requestedReviewer" => &1})
        },
        "commits" => Shared.pr_commits([])
      })

    %{
      "args" => ["api graphql"],
      "stdin" => ["viewerCanUpdateBranch", "refs/pull/#{pr["number"]}/head"],
      "stdout" => %{
        "data" => %{"repository" => %{"viewerPermission" => "WRITE", "pullRequest" => graphql}}
      }
    }
  end

  # A commit off main with `files` at `refs/pull/<number>/head` of the fake GitHub.
  # The source checked out at the remote's main, to commit the base branch from.
  defp base_checkout(context) do
    source = context.source
    World.git!(source, ~w(fetch -q origin))
    World.git!(source, ~w(checkout -q --detach origin/main))
    source
  end

  # Commits `files` onto the remote's main, the base a pull request is reviewed against.
  defp push_base(context, files) do
    source = base_checkout(context)
    World.commit!(source, files, "Review rules")
    World.git!(source, ~w(push -q origin HEAD:refs/heads/main))
    context
  end

  @doc false
  def push_head(context, number, files) do
    source = context.source
    World.git!(source, ~w(fetch -q origin))
    World.git!(source, ~w(checkout -q --detach origin/main))
    head = World.commit!(source, files, "Pull request #{number}")
    World.git!(source, ["push", "-q", "--force", "origin", "HEAD:refs/pull/#{number}/head"])
    head
  end

  # Lists `number` as opened by `author`, whom GitHub calls neither a member nor a
  # collaborator of the repository.
  defp trusted_warning(context, login, what) do
    {{:ok, %{"trustedWarnings" => warnings}}, context} = plugin(context, "settings", %{})
    assert [%{"login" => ^login, "message" => message}] = warnings
    assert message =~ what
    context
  end

  defp holds(context, login),
    do:
      World.cli_rules(context, [
        %{
          "args" => ["users/#{login}"],
          "stdout" => %{"login" => login, "node_id" => "id-#{login}", "type" => "User"}
        }
      ])

  defp untrusted(context, number, author),
    do: open(context, number, %{"author" => %{"login" => author}, "authorAssociation" => "NONE"})

  # The user approves `number` at the head commit the Reviews page shows, into the
  # base it shows.
  defp approve!(context, number) do
    {reply, context} =
      plugin(context, "approve", %{
        "key" => key(context, number),
        "headSha" => context.heads[number],
        "baseBranch" => shown_base(number)
      })

    assert {:ok, snapshot} = reply
    Map.put(context, :snapshot, snapshot)
  end

  # Hubot, with the `association` GitHub gives them, comments `body` on `number`.
  defp said(body, association, at),
    do: %{
      "author" => %{"__typename" => "User", "login" => "hubot", "id" => "id-hubot"},
      "authorAssociation" => association,
      "body" => body,
      "createdAt" => at
    }

  defp comment(context, number, body, association) do
    comment = said(body, association, DateTime.utc_now() |> DateTime.to_iso8601())

    context
    |> Map.update(
      :comments,
      %{number => [comment]},
      &Map.update(&1, number, [comment], fn cs -> cs ++ [comment] end)
    )
    |> open(number, %{"updatedAt" => DateTime.utc_now() |> DateTime.to_iso8601()})
    |> refresh()
  end

  defp refresh(context) do
    {reply, context} = plugin(context, "refresh", %{})
    assert {:ok, snapshot} = reply
    Map.put(context, :snapshot, snapshot)
  end

  @doc false
  # A pull request nobody trusted starts on the user's approval of its head, once
  # asking for its review read it.
  def start(%{untrusted: true} = context, number) do
    {reply, context} =
      plugin(context, "start", %{"repository" => context.repository, "number" => number})

    assert {:error, message, _} = reply
    assert message =~ "Approve it on the Reviews page"
    approve!(context, number)
  end

  def start(context, number) do
    {reply, context} =
      plugin(context, "start", %{"repository" => context.repository, "number" => number})

    assert {:ok, snapshot} = reply
    Map.put(context, :snapshot, snapshot)
  end

  @doc false
  # The review of `number` has a thread; puts it in `context.thread`, the review in
  # `context.review`.
  def started(context, number) do
    {review, context} = await_review(context, number, &(&1["threadId"] && &1["checkout"]))
    World.await_row(review["threadId"], & &1)
    Map.merge(context, %{thread: review["threadId"], review: review})
  end

  @doc false
  # The review of `number` running, its thread working on the change.
  def running(context, number) do
    context = context |> open(number) |> start(number) |> started(number)
    assert context.review["status"] == "running"
    context
  end

  # The review of `number`, watched automatically, finished at its head and waiting
  # to be published; its thread is `context.thread`.
  defp reviewed(context, number) do
    context
    |> save(%{"repositories" => [context.repository], "activation" => "automatic"})
    |> open(number)
    |> refresh()
    |> started(number)
    |> report(findings("approve", 1))
    |> await_review!(number, &(&1["status"] == "waiting"))
  end

  # The review thread's agent's answer from HAL-C2's MCP server to `method`.
  defp review_mcp(context, method, params) do
    %{authorization: auth} = HalC2.Mcp.server(context.thread, "codex")
    body = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}
    {200, %{"result" => result}} = HalC2.Mcp.handle(auth, JSON.encode!(body))
    result
  end

  # GitHub says `login` can read the repository and no more.
  defp only_reads(context, login) do
    World.cli_rules(context, [
      %{
        "args" => ["collaborators/#{login}/permission"],
        "stdout" => %{
          "permission" => "read",
          "role_name" => "read",
          "user" => %{"login" => login, "node_id" => commenter(login)["id"]}
        }
      }
    ])
  end

  # Who wrote a review comment, as GitHub names them there: with the id a permission read
  # gives the same account.
  defp commenter(login), do: account(%{}, "User", login) |> Map.put("avatarUrl", nil)

  # GitHub's activity of pull request `number` with one more unresolved review thread,
  # opened by `login` with standing `association` in the repository.
  defp review_comment(context, number, login, association, body) do
    threads = Map.get(context[:review_threads] || %{}, number, [])
    n = length(threads) + 1

    thread = %{
      "id" => "T#{n}",
      "path" => "src/limits.ts",
      "line" => 1,
      "diffSide" => "RIGHT",
      "isResolved" => false,
      "isOutdated" => false,
      "comments" => %{
        "totalCount" => 1,
        "pageInfo" => %{"hasNextPage" => false},
        "nodes" => [
          %{
            "id" => "RC#{n}",
            "author" => commenter(login),
            "authorAssociation" => association,
            "body" => body,
            "createdAt" => "2026-09-03T12:00:00Z",
            "url" => "https://github.com/acme/api/pull/#{number}#discussion_r#{n}",
            "reactionGroups" => []
          }
        ]
      }
    }

    threads = threads ++ [thread]

    view = %{
      "author" => %{"login" => "octocat"},
      "comments" => [],
      "reviews" => [],
      "commits" => []
    }

    answer = %{
      "data" => %{
        "viewer" => %{"login" => "monalisa"},
        "repository" => %{
          "pullRequest" => %{
            "reviewThreads" => %{"pageInfo" => %{"hasNextPage" => false}, "nodes" => threads},
            "author" => %{"__typename" => "User", "login" => "octocat", "avatarUrl" => nil},
            "reactionGroups" => [],
            "comments" => %{"nodes" => []},
            "reviews" => %{"nodes" => []},
            "reviewRequests" => %{"nodes" => []},
            "latestReviews" => %{"nodes" => []},
            "reviewDismissals" => %{"nodes" => []},
            "commits" => %{"nodes" => []}
          }
        }
      }
    }

    context
    |> World.cli_rules([
      %{"args" => ["pr view #{number}", "author,comments,reviews,commits"], "stdout" => view},
      %{
        "args" => ["api graphql"],
        "stdin" => ["reviewThreads(first", "viewerDidAuthor", ~s("number":#{number},)],
        "stdout" => answer
      }
    ])
    |> Map.update(:review_threads, %{number => threads}, &Map.put(&1, number, threads))
  end

  # Appends a reply to the most recently added thread on #`number`, keeping its id,
  # so a scenario can exercise a thread rendered with more than one comment.
  defp review_reply(context, number, login, association, body) do
    threads = Map.get(context[:review_threads] || %{}, number, [])
    {leading, [thread]} = Enum.split(threads, length(threads) - 1)
    n = length(threads)

    reply = %{
      "id" => "RC#{n}R",
      "author" => commenter(login),
      "authorAssociation" => association,
      "body" => body,
      "createdAt" => "2026-09-03T12:30:00Z",
      "url" => "https://github.com/acme/api/pull/#{number}#discussion_r#{n}R",
      "reactionGroups" => []
    }

    thread =
      update_in(thread, ["comments", "nodes"], &(&1 ++ [reply]))
      |> update_in(["comments", "totalCount"], &(&1 + 1))

    threads = leading ++ [thread]

    view = %{
      "author" => %{"login" => "octocat"},
      "comments" => [],
      "reviews" => [],
      "commits" => []
    }

    answer = %{
      "data" => %{
        "viewer" => %{"login" => "monalisa"},
        "repository" => %{
          "pullRequest" => %{
            "reviewThreads" => %{"pageInfo" => %{"hasNextPage" => false}, "nodes" => threads},
            "author" => %{"__typename" => "User", "login" => "octocat", "avatarUrl" => nil},
            "reactionGroups" => [],
            "comments" => %{"nodes" => []},
            "reviews" => %{"nodes" => []},
            "reviewRequests" => %{"nodes" => []},
            "latestReviews" => %{"nodes" => []},
            "reviewDismissals" => %{"nodes" => []},
            "commits" => %{"nodes" => []}
          }
        }
      }
    }

    context
    |> World.cli_rules([
      %{"args" => ["pr view #{number}", "author,comments,reviews,commits"], "stdout" => view},
      %{
        "args" => ["api graphql"],
        "stdin" => ["reviewThreads(first", "viewerDidAuthor", ~s("number":#{number},)],
        "stdout" => answer
      }
    ])
    |> Map.update(:review_threads, %{number => threads}, &Map.put(&1, number, threads))
  end

  @doc false
  # The agent of the review's thread calls the report tool with `arguments`.
  def report(context, arguments) do
    result = call_report(context, arguments)
    assert result["isError"] != true, inspect(result)
    context
  end

  @doc false
  # The tool result the report tool gives for `arguments`.
  def call_report(context, arguments) do
    %{authorization: auth} = HalC2.Mcp.server(context.thread, "codex")

    {200, %{"result" => result}} =
      HalC2.Mcp.handle(
        auth,
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "code_review_report", "arguments" => arguments}
        })
      )

    result
  end

  # The tool result the report tool on machine `label` gives `thread`'s agent.
  defp peer_report(context, label, thread, arguments) do
    %{authorization: auth} = Machines.on(context, label, HalC2.Mcp, :server, [thread, "codex"])

    request =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "code_review_report", "arguments" => arguments}
      })

    {200, %{"result" => result}} =
      Machines.on(context, label, HalC2.Mcp, :handle, [auth, request])

    result
  end

  @doc false
  def findings(verdict, count) do
    %{
      "verdict" => verdict,
      "summary" => "Found #{count}.",
      "comments" =>
        for i <- 1..count//1 do
          %{"path" => "src/limits.ts", "line" => i, "body" => "Finding #{i}."}
        end
    }
  end

  # The review posted to `number`: its event and its body, without a verdict line a
  # verdict posted as a comment opens with.
  defp posted_review(context, number) do
    assert {:ok, _} = context.reply
    assert [call] = World.cli_calls(context, "pulls/#{number}/reviews")
    review = JSON.decode!(call["stdin"])

    [
      review["event"],
      String.replace(review["body"], ~r/\A\*\*(Approved|Changes requested)\*\*\n\n/, "")
    ]
  end

  defp publish(context, number) do
    {reply, context} = plugin(context, "publish", seen(context, number))
    Map.put(context, :reply, reply)
  end

  # What publishing the review of `number` would post, as the user is shown it.
  defp preview(context, number) do
    {reply, context} = plugin(context, "preview", %{"key" => key(context, number)})
    assert {:ok, preview} = reply
    assert [_ | _] = preview["comments"]
    Map.put(context, :preview, preview)
  end

  # The review of `number` as the user sees it, to publish: its key and its version.
  # The review as the user saw it before publishing: its findings' version and, read
  # when it waits to be published, the verdict its post goes with.
  defp seen(context, number) do
    review = review(GenServer.call(HalC2Plugins.CodeReview, :snapshot), number)
    shown = %{"key" => key(context, number), "version" => review["version"]}

    preview = %{"id" => @id, "method" => "preview", "input" => %{"key" => shown["key"]}}

    case HalC2.Plugins.handle("call", preview) do
      {:ok, %{"verdict" => verdict}} -> Map.put(shown, "verdict", verdict)
      _ -> shown
    end
  end

  defp take_reviews(context) do
    File.write!(context.github_gate, "")
    context
  end

  defp on_exit_gate(gate), do: ExUnit.Callbacks.on_exit(fn -> File.write(gate, "") end)

  # Ends the turn of the review's agent with `failure`, as its runtime does, while the
  # plugin's server is down; its supervisor, held meanwhile, then starts it again.
  defp turn_ends_away(context, failure) do
    thread_id = context.thread
    plugin = Process.whereis(HalC2Plugins.CodeReview)
    {:parent, supervisor} = Process.info(plugin, :parent)
    :sys.suspend(supervisor)
    ref = Process.monitor(plugin)
    Process.exit(plugin, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, 15_000

    runs = thread_id |> HalC2.Streams.state() |> HalC2.StreamState.list("run")
    assert [%{"id" => run_id}] = Enum.filter(runs, &HalC2.Orchestration.run_under_way?/1)
    :ok = HalC2.Orchestration.TurnWriter.abandon(thread_id, run_id, "failed", failure)

    for registry <- [HalC2.Codex.Registry, HalC2.Claude.Registry],
        {pid, _} <- Registry.lookup(registry, thread_id),
        do: GenServer.stop(pid, :normal, 15_000)

    :sys.resume(supervisor)
    :sys.get_state(supervisor)
    context
  end

  # Lets the fake Codex finish every turn held at the gate.
  # Ends every turn that waits on the gate, now and later: with an answer, or as failed
  # when it is "!fail".
  defp end_turns(context, answer) do
    gate = Path.join(context.mc.home, "gate")
    File.mkdir_p!(gate)
    File.write!(Path.join(gate, "answer"), answer)
    context
  end

  defp prompt(thread_id) do
    World.await_stream(thread_id, fn state ->
      state
      |> HalC2.StreamState.list("message")
      |> Enum.find_value(&(&1["role"] == "user" and &1["text"]))
    end)
  end

  defp checkout_state(root) do
    {World.git!(root, ~w(rev-parse HEAD)), World.git!(root, ~w(branch --list)),
     World.git!(root, ~w(status --porcelain)), World.git!(root, ~w(worktree list --porcelain)),
     World.git!(root, ~w(for-each-ref))}
  end

  defp thread(thread_id) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))
    HalC2.StreamState.get(state, "thread")[thread_id]
  end

  # --- shipped PR review flow (#2172) ------------------------------------------------------

  @shipped_flow_id "plugin:code-review:review"
  @flow_clock_start 1_767_225_600

  step "flows are running on the MC", context do
    ensure_review_flows(context)
  end

  step "the shipped review flow is turned off and wired to {string}",
       %{args: [node_type]} = context do
    flow = HalC2.Flows.get(@shipped_flow_id)
    assert flow["id"] == @shipped_flow_id
    assert flow["name"] == "Pull request review"
    assert flow["enabled"] == false
    assert flow["held"] == nil

    assert %{
             "type" => "plugin",
             "pluginId" => @id,
             "flowId" => "review"
           } = flow["owner"]

    graph = HalC2.Flows.graph(HalC2.Streams.state(HalC2.Flows.stream_id(@shipped_flow_id)))
    nodes = Map.values(graph.nodes)

    assert Enum.sort(Enum.map(nodes, &{&1["id"], &1["type"]})) == [
             {"lock", "lock"},
             {"review", node_type},
             {"trigger", "trigger.github"}
           ]

    trigger = graph.nodes["trigger"]
    assert trigger["config"]["events"] == ["opened", "pushed"]
    assert graph.nodes["lock"]["config"]["key"] == "code-review:{{repository}}\#{{number}}"

    edges =
      graph.edges
      |> Map.values()
      |> Enum.map(&{&1["from"]["nodeId"], &1["to"]["nodeId"]})
      |> Enum.sort()

    assert edges == [{"lock", "review"}, {"trigger", "lock"}]
    context
  end

  step "the node type {string} is registered with code review's permissions",
       %{args: [node_type]} = context do
    {%{"nodeTypes" => node_types}, context} = World.call!(context, "flow.nodeTypes", %{})
    spec = Enum.find(node_types, &(&1["type"] == node_type))
    assert spec != nil, "expected #{node_type} in flow.nodeTypes"

    expected_permissions =
      Fixtures.entry(@id)["permissions"]
      |> Enum.map(& &1["id"])
      |> Enum.sort()

    assert Enum.sort(spec["permissions"]) == expected_permissions
    context
  end

  step "the shipped review flow is enabled for {string}", %{args: [repo]} = context do
    context = ensure_review_flows(context)
    graph = HalC2.Flows.graph(HalC2.Streams.state(HalC2.Flows.stream_id(@shipped_flow_id)))
    trigger = graph.nodes["trigger"]

    {_, context} =
      World.call!(context, "flow.node.update", %{
        "flowId" => @shipped_flow_id,
        "nodeId" => "trigger",
        "config" => Map.put(trigger["config"], "repository", repo)
      })

    {_, context} =
      World.call!(context, "flow.setEnabled", %{
        "flowId" => @shipped_flow_id,
        "enabled" => true
      })

    :ok = HalC2.Flows.GitHubPoll.poll_now()
    context
  end

  step "the shipped review flow hears comments only", context do
    graph = HalC2.Flows.graph(HalC2.Streams.state(HalC2.Flows.stream_id(@shipped_flow_id)))

    {_, context} =
      World.call!(context, "flow.node.update", %{
        "flowId" => @shipped_flow_id,
        "nodeId" => "trigger",
        "config" => Map.put(graph.nodes["trigger"]["config"], "events", ["commented"])
      })

    :ok = HalC2.Flows.GitHubPoll.poll_now()
    context
  end

  step "GitHub delivers a comment {string} on \#{int} of {string} to the flow, by someone who is not a member or collaborator",
       %{args: [body, number, repo]} = context do
    now = advance_flow_clock(context, 60)
    said = said(body, "NONE", now)

    Agent.update(context.flow_github, fn world ->
      %{
        world
        | comments: [
            %{
              "id" => 1,
              "issue_url" => "https://api.github.com/repos/#{repo}/issues/#{number}",
              "html_url" => "https://github.com/#{repo}/pull/#{number}#issuecomment-1",
              "body" => body,
              "user" => %{"login" => said["author"]["login"]},
              "created_at" => now,
              "updated_at" => now
            }
          ]
      }
    end)

    context
    |> Map.put(:comments, %{number => [said]})
    |> open(number)
    |> deliver_flow_pr(repo, number)
  end

  step "GitHub delivers pull request \#{int} opened on {string} to the flow",
       %{args: [number, repo]} = context do
    context
    |> open(number)
    |> deliver_flow_pr(repo, number)
  end

  step "GitHub delivers pull request \#{int} from the fork of {string} opened on {string} to the flow",
       %{args: [number, owner, repo]} = context do
    context
    |> open(number, %{"isCrossRepository" => true, "headOwner" => owner})
    |> deliver_flow_pr(repo, number)
  end

  step "GitHub delivers issue \#{int} opened on {string} to the flow",
       %{args: [number, repo]} = context do
    prior = flow_run_count(@shipped_flow_id)
    now = advance_flow_clock(context, 60)

    issue = %{
      "number" => number,
      "title" => "Issue #{number}",
      "html_url" => "https://github.com/#{repo}/issues/#{number}",
      "state" => "open",
      "labels" => [],
      "user" => %{"login" => "octocat"},
      "created_at" => now,
      "updated_at" => now
    }

    Agent.update(context.flow_github, fn world ->
      %{world | issues: world.issues ++ [issue]}
    end)

    :ok = HalC2.Flows.GitHubPoll.poll_now()
    run = await_shipped_flow_run(prior + 1)
    {{:ok, snapshot}, context} = plugin(context, "reviews", %{})
    context |> Map.put(:flow_run, run) |> Map.put(:snapshot, snapshot)
  end

  step "the shipped review flow finishes with review status {string}",
       %{args: [expected]} = context do
    run = context.flow_run
    assert run["status"] == "completed", inspect(run)
    status = HalC2.Flows.State.output(@shipped_flow_id, run["id"], "review", "status")["value"]
    assert status == expected, inspect(run)

    if expected == "running" do
      review = HalC2.Flows.State.output(@shipped_flow_id, run["id"], "review", "review")["value"]
      assert review["trigger"] == "flow", inspect(review)
    end

    context
  end

  step "the shipped review flow has not run", context do
    flow = HalC2.Flows.get(@shipped_flow_id)
    assert flow["enabled"] == false
    assert flow_run_count(@shipped_flow_id) == 0
    context
  end

  defp ensure_review_flows(%{review_flows_ready: true} = context), do: context

  defp ensure_review_flows(context) do
    World.put_app_env(:flow_github_poll_ms, 3_600_000)

    clock =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({Agent, fn -> @flow_clock_start end}, id: :code_review_flow_clock)
      )

    github =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {Agent, fn -> %{issues: [], comments: [], pulls: %{}} end},
          id: :code_review_flow_github
        )
      )

    repo_name = context.repository

    World.put_app_env(:flow_github_clock, fn ->
      DateTime.from_unix!(Agent.get(clock, & &1))
    end)

    World.put_app_env(:flow_github_api, fn repo, endpoint, _etag ->
      if repo["owner"] <> "/" <> repo["name"] != repo_name do
        {:ok, []}
      else
        answer_flow_github(Agent.get(github, & &1), repo_name, endpoint)
      end
    end)

    Mc.ensure(HalC2.ScheduledTasks)
    Mc.ensure(HalC2.Flows.Supervisor)

    flows = Process.whereis(HalC2.Flows.Supervisor)

    case List.keyfind(Supervisor.which_children(flows), {HalC2.Flows.Boot, :start}, 0) do
      {_, start, _, _} when is_pid(start) -> :sys.get_state(start)
      _ -> :ok
    end

    HalC2.Flows.Shipped.refresh()

    context
    |> Map.put(:review_flows_ready, true)
    |> Map.put(:flow_clock, clock)
    |> Map.put(:flow_github, github)
  end

  defp deliver_flow_pr(context, repo, number) do
    prior = flow_run_count(@shipped_flow_id)
    now = advance_flow_clock(context, 60)
    sha = context.heads[number]

    pr_issue = %{
      "number" => number,
      "title" => "Pull request #{number}",
      "html_url" => "https://github.com/#{repo}/pull/#{number}",
      "state" => "open",
      "labels" => [],
      "user" => %{"login" => "octocat"},
      "pull_request" => %{"url" => "https://api.github.com/repos/#{repo}/pulls/#{number}"},
      "created_at" => now,
      "updated_at" => now
    }

    pr_detail = %{"number" => number, "head" => %{"sha" => sha}}

    Agent.update(context.flow_github, fn world ->
      %{
        world
        | issues: world.issues ++ [pr_issue],
          pulls: Map.put(world.pulls, number, pr_detail)
      }
    end)

    :ok = HalC2.Flows.GitHubPoll.poll_now()
    run = await_shipped_flow_run(prior + 1)
    {{:ok, snapshot}, context} = plugin(context, "reviews", %{})
    context |> Map.put(:flow_run, run) |> Map.put(:snapshot, snapshot)
  end

  defp advance_flow_clock(context, seconds) do
    Agent.get_and_update(context.flow_clock, fn unix ->
      next = unix + seconds
      {DateTime.from_unix!(next) |> DateTime.to_iso8601(), next}
    end)
  end

  defp flow_run_count(flow_id) do
    HalC2.Streams.state(HalC2.Flows.stream_id(flow_id))
    |> HalC2.StreamState.list("flowRun")
    |> length()
  end

  defp await_shipped_flow_run(expected_count) do
    stream = HalC2.Flows.stream_id(@shipped_flow_id)

    World.await_stream(stream, fn state ->
      runs =
        HalC2.StreamState.list(state, "flowRun")
        |> Enum.sort_by(& &1["startedAt"])

      case Enum.at(runs, expected_count - 1) do
        %{"status" => status} when status in ~w(completed failed cancelled) -> true
        _ -> false
      end
    end)

    HalC2.Streams.state(stream)
    |> HalC2.StreamState.list("flowRun")
    |> Enum.sort_by(& &1["startedAt"])
    |> Enum.at(expected_count - 1)
  end

  defp answer_flow_github(world, repo_name, endpoint) do
    [path | query] = String.split(endpoint, "?", parts: 2)
    query = URI.decode_query(List.first(query) || "")

    cond do
      Regex.match?(~r{^repos/[^/]+/[^/]+$}, path) ->
        {:ok, %{"full_name" => repo_name}}

      String.ends_with?(path, "/issues") ->
        since =
          case query["since"] do
            nil -> -1_000_000_000
            text -> DateTime.from_iso8601(text) |> elem(1) |> DateTime.to_unix()
          end

        rows =
          world.issues
          |> Enum.filter(fn row ->
            DateTime.from_iso8601(row["updated_at"]) |> elem(1) |> DateTime.to_unix() > since
          end)
          |> Enum.sort_by(&{&1["updated_at"], &1["number"]})

        {:ok, rows, "\"#{:erlang.phash2(rows)}\""}

      String.ends_with?(path, "/issues/comments") ->
        {:ok, world.comments, "\"#{:erlang.phash2(world.comments)}\""}

      match = Regex.run(~r{/pulls/(\d+)$}, path) ->
        number = String.to_integer(List.last(match))

        case Map.get(world.pulls, number) do
          nil -> {:error, "Not Found"}
          pr -> {:ok, pr}
        end

      true ->
        {:ok, []}
    end
  end
end
