defmodule HalC2.Steps.SourceControl.PullRequestThreads do
  @moduledoc """
  Steps for `features/source-control/pull-request-threads.feature`: opening a pull
  request in a thread (`git.resolvePullRequest`, `git.preparePullRequestThread`) and
  the links a thread keeps (`thread.pull-request.link`, `HalC2.PullRequests.Discovery`,
  `HalC2.PullRequests.Sync`, `pullRequests.linkedThreads`).

  Pull request 42 of "acme/shop" has a real head: a commit pushed to the fake
  GitHub's `refs/pull/42/head` (and to its branch, unless it comes from a fork).
  Links are made on the thread "Tax work" unless a step names another.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.PullRequests
  alias HalC2.SourceControl.ChangeRequests
  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.{FakeHttp, Mc}
  alias HalC2.Test.Mc.World

  @repository "acme/shop"
  @url "https://github.com/acme/shop/pull/42"
  @open_list_failure "HTTP 502: Bad Gateway\n"

  # --- resolving and preparing ---------------------------------------------------------

  step ~r/^the user asks to work on the pull request "?(?<reference>[^"\s]+)"?$/,
       %{args: [reference]} = context do
    context = if context[:elsewhere], do: context, else: answer_view(context)
    root = World.project(context, @repository).root

    {reply, context} =
      World.call(context, "git.resolvePullRequest", %{"cwd" => root, "reference" => reference})

    Map.put(context, :reply, reply)
  end

  step "pull request {int} of {string} is resolved with its title, branches and state",
       %{args: [number, repository]} = context do
    assert {:ok, %{"pullRequest" => pr}} = context.reply

    assert pr == %{
             "number" => number,
             "title" => "Charge tax at checkout",
             "url" => "https://github.com/#{repository}/pull/#{number}",
             "baseBranch" => "main",
             "headBranch" => "feature/tax",
             "state" => "open"
           }

    context
  end

  # Pull request 42 of "acme/shop" and one of "acme/other", each with a head of its own.
  step ~r/^the project's checkout is the Bitbucket repository "acme\/shop"$/, context do
    context = push_head(context, %{"isCrossRepository" => false, "headRefName" => "feature/tax"})
    root = context.cwd
    World.git!(root, ~w(checkout -q -b other-source))
    head = World.commit!(root, %{"refund.txt" => "refund\n"}, "Refund an order")
    World.git!(root, ["init", "-q", "--bare", bare("acme/other")])
    World.git!(root, ["push", "-q", bare("acme/other"), "HEAD:refs/heads/feature/refund"])
    World.git!(root, ~w(checkout -q main))
    World.git!(root, ~w(branch -q -D other-source))
    World.git!(root, ~w(remote set-url origin git@bitbucket.org:acme/shop.git))

    repository = fn name ->
      %{
        "full_name" => name,
        "links" => %{
          "html" => %{"href" => "https://bitbucket.org/#{name}"},
          "clone" => [
            %{"name" => "https", "href" => "https://bitbucket.org/#{name}.git"},
            %{"name" => "ssh", "href" => "git@bitbucket.org:#{name}.git"}
          ]
        }
      }
    end

    pull = fn name, title, branch, head ->
      %{
        "id" => 42,
        "title" => title,
        "state" => "OPEN",
        "links" => %{
          "html" => %{"href" => "https://bitbucket.org/#{name}/pull-requests/42"}
        },
        "source" => %{
          "branch" => %{"name" => branch},
          "repository" => %{"full_name" => name},
          "commit" => %{"hash" => head}
        },
        "destination" => %{
          "branch" => %{"name" => "main"},
          "repository" => %{"full_name" => name}
        }
      }
    end

    {base, _log} =
      FakeHttp.start(%{
        "/2.0/repositories/acme/shop" => {200, repository.("acme/shop")},
        "/2.0/repositories/acme/other" => {200, repository.("acme/other")},
        "/2.0/repositories/acme/shop/pullrequests/42" =>
          {200, pull.("acme/shop", "Charge tax at checkout", "feature/tax", context.pr_head)},
        "/2.0/repositories/acme/other/pullrequests/42" =>
          {200, pull.("acme/other", "Refund an order", "feature/refund", head)}
      })

    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    Shared.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "bitbucket-token")
    Map.put(context, :elsewhere, head)
  end

  step "pull request {int} of {string} is resolved, not pull request {int} of {string}",
       %{args: [number, "acme/other", number, "acme/shop"]} = context do
    assert {:ok, %{"pullRequest" => pr}} = context.reply

    assert pr == %{
             "number" => number,
             "title" => "Refund an order",
             "url" => "https://bitbucket.org/acme/other/pull-requests/#{number}",
             "baseBranch" => "main",
             "headBranch" => "feature/refund",
             "state" => "open"
           }

    context
  end

  step "checking it out fetches it from {string}", %{args: [repository]} = context do
    link = "https://bitbucket.org/acme/other/pull-requests/42"

    for mode <- ["local", "worktree"] do
      # Not left on the branch the worktree is to have.
      World.git!(context.cwd, ~w(checkout -q main))
      assert %{reply: {:ok, prepared}} = prepare(context, mode, link)
      assert %{"branch" => "feature/refund", "isOnPullRequestHead" => true} = prepared
      path = prepared["worktreePath"] || context.cwd
      assert World.git!(path, ~w(branch --show-current)) == "feature/refund"
      assert World.git!(path, ~w(rev-parse HEAD)) == context.elsewhere
      assert World.git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == "acme/feature/refund"

      assert World.git!(path, ~w(config remote.acme.url)) ==
               "git@bitbucket.org:#{repository}.git"
    end

    context
  end

  step "the user is told the pull request was not found", context do
    assert {:error, _, %{"detail" => detail}} = context.reply
    assert detail == "Pull request not found. Check the PR number or URL and try again."
    context
  end

  step "pull request {int} comes from the fork branch {string}",
       %{args: [42, branch]} = context do
    answer_view(context, %{"headRefName" => branch, "isCrossRepository" => true})
  end

  step "a worktree for pull request {int} exists with local commits", %{args: [42]} = context do
    context = context |> answer_view() |> prepare("worktree")
    assert {:ok, %{"worktreePath" => path, "isOnPullRequestHead" => true}} = context.reply
    World.commit!(path, %{"local.txt" => "mine\n"}, "Local work")
    Map.put(context, :existing_worktree, path)
  end

  step "the main checkout is on pull request {int}'s branch", %{args: [42]} = context do
    context = answer_view(context)
    World.git!(context.cwd, ~w(checkout -q feature/tax))
    context
  end

  step "{string} has a setup script for new worktrees", %{args: [repository]} = context do
    project = World.project(context, repository)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => project.id,
        "scripts" => [
          %{
            "id" => "setup",
            "name" => "Setup",
            "command" => "echo ran > setup-ran.txt",
            "icon" => "configure",
            "runOnWorktreeCreate" => true,
            "async" => false
          }
        ]
      })

    World.await_row(project.id, &match?([_], &1["scripts"]))
    context
  end

  step ~r/^the user starts a thread on pull request 42 in (?<mode>the local checkout|a new worktree)$/,
       %{args: [mode]} = context do
    if context[:az_pr],
      do: HalC2.Steps.SourceControl.AzureListStatus.start_thread(context, mode_of(mode)),
      else: context |> answer_view() |> start(mode_of(mode))
  end

  step "a pull request's local branch already exists with unpushed commits and is not checked out in any worktree",
       context do
    context = answer_view(context)
    root = context.cwd
    World.git!(root, ~w(checkout -q -b feature/tax main))
    mine = World.commit!(root, %{"mine.txt" => "unpushed\n"}, "Unpushed work")
    World.git!(root, ~w(checkout -q main))
    Map.put(context, :unpushed, mine)
  end

  step "the user opens that pull request in a new worktree", context do
    start(context, "worktree")
  end

  step "a local branch already owns the prefix intended for a fork pull request", context do
    context = fork(context, "sam/shop", "tax", false)

    # Its name, then the one taken in its place.
    owned =
      for branch <- ["hal-c2/pr-42", "hal-c2-pr-42"], into: %{} do
        World.git!(context.cwd, ["checkout", "-q", "-b", branch, "main"])
        {branch, World.commit!(context.cwd, %{"mine.txt" => "mine\n"}, "Work on #{branch}")}
      end

    World.git!(context.cwd, ~w(checkout -q main))
    Map.put(context, :owned, owned)
  end

  step "the user opens the pull request in a worktree", context do
    start(context, "worktree")
  end

  step "the worktree uses a free branch name and preserves the existing branch", context do
    assert %{"branch" => branch, "worktreePath" => path, "isOnPullRequestHead" => true} =
             context.prepared

    refute Map.has_key?(context.owned, branch)
    assert World.git!(path, ~w(branch --show-current)) == branch
    assert World.git!(path, ~w(rev-parse HEAD)) == context.pr_head

    for {owned, head} <- context.owned,
        do: assert(World.git!(context.cwd, ["rev-parse", "refs/heads/#{owned}"]) == head)

    context
  end

  step "a GitHub remote fetches only selected branches excluding the pull request branch",
       context do
    context = answer_view(context)

    rules = [
      "+refs/heads/main:refs/remotes/origin/main",
      "+refs/heads/release/*:refs/remotes/origin/release/*"
    ]

    World.git!(context.cwd, ~w(config --unset-all remote.origin.fetch))

    for rule <- rules,
        do: World.git!(context.cwd, ["config", "--add", "remote.origin.fetch", rule])

    World.git!(context.cwd, ~w(update-ref -d refs/remotes/origin/feature/tax))
    Map.put(context, :fetch_rules, rules)
  end

  step "the user checks out that pull request", context do
    context = prepare(context, "local")
    assert {:ok, prepared} = context.reply
    Map.put(context, :prepared, prepared)
  end

  step "the new local branch tracks its remote branch", context do
    assert %{"branch" => "feature/tax", "isOnPullRequestHead" => true} = context.prepared
    root = context.cwd
    assert World.git!(root, ~w(branch --show-current)) == "feature/tax"
    assert World.git!(root, ~w(rev-parse --abbrev-ref @{upstream})) == "origin/feature/tax"
    assert World.git!(root, ~w(rev-parse @{upstream})) == context.pr_head
    context
  end

  step "only that branch is added to the existing fetch mappings", context do
    rules =
      context.cwd
      |> World.git!(~w(config --get-all remote.origin.fetch))
      |> String.split("\n", trim: true)

    assert rules ==
             context.fetch_rules ++
               ["+refs/heads/featur*e/tax:r*efs/remotes/origin/feature/tax"]

    context
  end

  step "the MC keeps the branch's local commits instead of force-resetting it to the pull request head",
       context do
    assert %{"branch" => "feature/tax", "worktreePath" => path} = context.prepared
    assert World.git!(context.cwd, ~w(rev-parse refs/heads/feature/tax)) == context.unpushed
    assert World.git!(path, ~w(rev-parse HEAD)) == context.unpushed
    context
  end

  step "the thread warns that the checkout is not confirmed on the latest pull request commit",
       context do
    assert %{"isOnPullRequestHead" => false} = context.prepared
    context
  end

  step "the project's checkout switches to the pull request's branch", context do
    assert %{"branch" => "feature/tax", "worktreePath" => nil, "isOnPullRequestHead" => true} =
             context.prepared

    assert World.git!(context.cwd, ~w(branch --show-current)) == "feature/tax"
    assert World.git!(context.cwd, ~w(rev-parse HEAD)) == context.pr_head
    context
  end

  step "the new thread is linked to pull request {int}", %{args: [number]} = context do
    :ok = HalC2.PullRequests.Discovery.sweep()
    row = World.await_row(World.thread_id(context, "PR 42"), &(&1["branchPullRequest"] != nil))
    assert %{"number" => ^number, "url" => @url} = row["branchPullRequest"]
    context
  end

  step "the pull request's head is fetched into a worktree of its own", context do
    %{"worktreePath" => path, "branch" => "feature/tax"} = context.prepared
    assert path != context.cwd and File.dir?(path)
    assert World.git!(path, ~w(rev-parse HEAD)) == context.pr_head
    assert World.git!(path, ~w(branch --show-current)) == "feature/tax"
    assert World.git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == "origin/feature/tax"
    # The main checkout stays where it was.
    assert World.git!(context.cwd, ~w(branch --show-current)) == "main"
    context
  end

  step "the new thread works in that worktree", context do
    row = World.await_row(World.thread_id(context, "PR 42"), & &1)
    assert row["worktreePath"] == context.prepared["worktreePath"]
    assert row["branch"] == "feature/tax"
    context
  end

  step "the worktree is on the branch {string} with no upstream", %{args: [branch]} = context do
    assert %{"branch" => ^branch, "worktreePath" => path} = context.prepared
    assert World.git!(path, ~w(branch --show-current)) == branch
    assert World.git!(path, ~w(rev-parse HEAD)) == context.pr_head

    assert {_, status} =
             System.cmd("git", ~w(rev-parse --abbrev-ref @{upstream}),
               cd: path,
               stderr_to_stdout: true
             )

    assert status != 0
    context
  end

  step "the existing worktree is reused", context do
    assert %{"worktreePath" => path} = context.prepared
    assert path == context.existing_worktree
    assert World.git!(path, ~w(log -1 --format=%s)) == "Local work"
    context
  end

  step "the user is told the checkout is not on the pull request's head", context do
    assert context.prepared["isOnPullRequestHead"] == false
    context
  end

  step "the user is told to use the local checkout or switch the main checkout off that branch",
       context do
    assert World.failure(context) ==
             "This PR branch is already checked out in the main repo. Use Local, or switch the main repo off that branch before creating a worktree thread."

    context
  end

  step "the setup script does not run", context do
    assert %{"worktreePath" => path} = context.prepared
    assert File.dir?(path)
    refute File.exists?(Path.join(path, "setup-ran.txt"))
    refute File.exists?(Path.join(context.cwd, "setup-ran.txt"))
    context
  end

  # --- reused worktrees ----------------------------------------------------------------

  step "a worktree for pull request {int} exists with no changes or commits of its own",
       %{args: [42]} = context do
    existing_worktree(context)
  end

  step ~r/^a worktree for pull request 42 exists and (?<state>.+)$/, %{args: [state]} = context do
    context = existing_worktree(context)
    path = context.existing_worktree

    case state do
      "it has uncommitted changes and the pull request has new commits" ->
        File.write!(Path.join(path, "tax.txt"), "edited\n")
        push_pr(context, context.pr_head, "More tax")

      "it has commits of its own and the pull request was rewritten" ->
        World.commit!(path, %{"local.txt" => "mine\n"}, "Local work")
        push_pr(context, "main", "Charge tax, rebased")

      "the host cannot say what the pull request's head is and the branch was cut from another branch" ->
        bare = bare(@repository)
        World.git!(bare, ~w(update-ref -d refs/pull/42/head))
        World.git!(bare, ~w(update-ref -d refs/heads/feature/tax))
        World.git!(path, ~w(branch -q --set-upstream-to=origin/main))
        context
    end
    |> then(fn context ->
      Map.put(context, :before, %{
        head: World.git!(path, ~w(rev-parse HEAD)),
        status: World.git!(path, ~w(status --porcelain))
      })
    end)
  end

  step "the pull request has since received new commits", context do
    push_pr(context, context.pr_head, "More tax")
  end

  step "the pull request's author has since rebased it and pushed over the old commits",
       context do
    push_pr(context, "main", "Charge tax, rebased")
  end

  step ~r/^the existing worktree is moved onto the (pull request's newest commit|rewritten head)$/,
       context do
    assert %{"worktreePath" => path} = context.prepared
    assert path == context.existing_worktree
    assert World.git!(path, ~w(rev-parse HEAD)) == context.new_head
    context
  end

  step "the user is not told the checkout is behind", context do
    assert context.prepared["isOnPullRequestHead"] == true
    context
  end

  step "the commit it was on can still be found afterwards", context do
    assert World.git!(
             context.existing_worktree,
             ~w(rev-parse refs/worktree/hal-c2/pre-refresh)
           ) == context.pr_head

    context
  end

  step "the existing worktree is handed back unchanged", context do
    assert %{"worktreePath" => path} = context.prepared
    assert path == context.existing_worktree
    assert World.git!(path, ~w(rev-parse HEAD)) == context.before.head
    assert World.git!(path, ~w(status --porcelain)) == context.before.status
    context
  end

  step ~r/^the user's own "(?<branch>[^"]+)" is checked out in another worktree$/,
       %{args: [branch]} = context do
    path = Path.join(Mc.tmp_dir(context.mc, "own-worktree"), branch)
    World.git!(context.cwd, ~w(checkout -q --detach))
    World.git!(context.cwd, ["worktree", "add", "-q", path, branch])

    Map.put(context, :own_worktree, %{
      path: path,
      head: World.git!(path, ~w(rev-parse HEAD)),
      upstream: World.git!(path, ~w(rev-parse --abbrev-ref @{upstream}))
    })
  end

  step ~r/^the user's "(?<branch>[^"]+)" worktree is not changed$/, %{args: [branch]} = context do
    %{path: path, head: head, upstream: upstream} = context.own_worktree
    assert World.git!(path, ~w(branch --show-current)) == branch
    assert World.git!(path, ~w(rev-parse HEAD)) == head
    assert World.git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == upstream
    assert World.git!(path, ~w(status --porcelain)) == ""
    context
  end

  step "the thread is told the checkout is not on the pull request's head", context do
    assert %{"isOnPullRequestHead" => false} = context.prepared
    context
  end

  # --- fork remotes --------------------------------------------------------------------

  step ~r/^pull request 42 comes from the fork "(?<fork>[^"]+)"(?: branch "(?<branch>[^"]+)")?(?<unfetchable> and the fork cannot be fetched from)?$/,
       %{args: [fork | rest]} = context do
    [branch, unfetchable] = Enum.take(rest ++ [nil, nil], 2)
    branch = if branch in [nil, ""], do: "tax", else: branch
    fork(context, fork, branch, unfetchable not in [nil, ""])
  end

  step ~r/^the user starts a thread on pull request 42 from "(?<fork>[^"]+)" in a new worktree$/,
       %{args: [fork]} = context do
    context = fork(context, fork, "tax", false)
    start(context, "worktree")
  end

  step ~r/^the project's "origin" is reached over (?<protocol>ssh|https)$/,
       %{args: [protocol]} = context do
    if protocol == "https" do
      World.git!(context.cwd, ~w(remote set-url origin https://github.com/acme/shop.git))
      remotes = System.get_env("HAL_C2_FAKE_REMOTES")
      World.git!(context.cwd, ["config", "url.#{remotes}/.insteadOf", "https://github.com/"])
    end

    context
  end

  step "the checkout gets a remote for {string} named after its owner",
       %{args: [repository]} = context do
    [owner, _] = String.split(repository, "/")

    assert World.git!(context.cwd, ["config", "remote.#{owner}.url"]) ==
             "git@github.com:#{repository}.git"

    Map.put(context, :fork_remote, owner)
  end

  step "the branch follows {string} on that remote", %{args: [branch]} = context do
    assert_follows(context, "#{context.fork_remote}/#{branch}")
  end

  step ~r/^the fork's remote is added with its (?<protocol>ssh|https) address$/,
       %{args: [protocol]} = context do
    url =
      if protocol == "ssh", do: "git@github.com:sam/shop.git", else: "https://github.com/sam/shop"

    assert World.git!(context.cwd, ~w(config remote.sam.url)) == url
    assert_follows(context, "sam/tax")
  end

  step ~r/^the checkout already has a remote "(?<name>[^"]+)" for the address of "(?<repository>[^"]+)"$/,
       %{args: [name, repository]} = context do
    World.git!(context.cwd, ["remote", "add", name, "git@github.com:#{repository}.git"])
    context
  end

  step ~r/^the checkout has a remote "(?<name>[^"]+)" that points at another repository$/,
       %{args: [name]} = context do
    World.git!(context.cwd, ["remote", "add", name, "git@github.com:#{name}/other.git"])
    Map.put(context, :other_remote, {name, "git@github.com:#{name}/other.git"})
  end

  step "{string} is used", %{args: [name]} = context do
    assert_follows(context, "#{name}/tax")
  end

  step "no further remote is added", context do
    assert World.git!(context.cwd, ~w(remote)) |> String.split("\n") |> Enum.sort() ==
             ["origin", "sam-fork"]

    context
  end

  step "the fork is added as the remote {string}", %{args: [name]} = context do
    assert World.git!(context.cwd, ["config", "remote.#{name}.url"]) ==
             "git@github.com:sam/shop.git"

    assert_follows(context, "#{name}/tax")
  end

  step "the existing {string} remote is not changed", %{args: [name]} = context do
    {^name, url} = context.other_remote
    assert World.git!(context.cwd, ["config", "remote.#{name}.url"]) == url
    context
  end

  step "the pull request's head is fetched from the host's own pull request ref instead",
       context do
    assert %{"branch" => "hal-c2/pr-42/tax", "worktreePath" => path} = context.prepared
    assert World.git!(path, ~w(rev-parse HEAD)) == context.pr_head
    context
  end

  step "the thread starts in a worktree on it", context do
    row = World.await_row(World.thread_id(context, "PR 42"), & &1)
    assert row["worktreePath"] == context.prepared["worktreePath"]
    assert row["branch"] == "hal-c2/pr-42/tax"
    context
  end

  step "neither the fork nor the host's pull request ref can be fetched", context do
    File.rm_rf!(bare("sam/shop"))
    World.git!(bare(@repository), ~w(update-ref -d refs/pull/42/head))
    context
  end

  step "the thread is not prepared", context do
    assert {:error, _, _} = context.reply
    refute context[:prepared]
    context
  end

  step "the user is told that both fetches failed for pull request {int}",
       %{args: [number]} = context do
    assert World.failure(context) =~
             "Repository-head and pull-request-ref fetches both failed for pull request ##{number}"

    context
  end

  step "the remote cannot be reached when the branch is about to be set to follow it",
       context do
    context
    |> answer_view()
    |> World.cli_rules(%{
      "args" => ["pr checkout 42"],
      "run" =>
        "git fetch -q origin +refs/pull/42/head:refs/heads/feature/tax && " <>
          "git checkout -q feature/tax && " <>
          "git remote set-url origin git@github.com:acme/gone.git"
    })
  end

  step "the checkout is on the pull request's branch", context do
    assert %{"branch" => "feature/tax", "worktreePath" => nil} = context.prepared
    assert World.git!(context.cwd, ~w(branch --show-current)) == "feature/tax"
    assert World.git!(context.cwd, ~w(rev-parse HEAD)) == context.pr_head
    context
  end

  step "the thread is prepared without an upstream", context do
    assert {_, status} =
             System.cmd("git", ~w(rev-parse --abbrev-ref @{upstream}),
               cd: context.cwd,
               stderr_to_stdout: true
             )

    assert status != 0
    context
  end

  # --- other hosts ---------------------------------------------------------------------

  step ~r/^a pull request on (?<host>GitHub|GitLab|Bitbucket|Forgejo) where (?<given>.+)$/,
       %{args: [host, given]} = context do
    {cross?, answer} = detection(host, given)
    context = push_head(context, %{"isCrossRepository" => cross?, "headRefName" => "feature/tax"})

    if cross? do
      World.git!(context.cwd, ["init", "-q", "--bare", bare("sam/shop")])

      World.git!(context.cwd, [
        "push",
        "-q",
        bare("sam/shop"),
        "#{context.pr_head}:refs/heads/feature/tax"
      ])
    end

    answer_host(context, host, answer)
  end

  step "the user starts a thread on it", context do
    start(context, "worktree")
  end

  step ~r/^it is treated as from (?<repository>another|the same) repository$/,
       %{args: [repository]} = context do
    branch = if repository == "another", do: "hal-c2/pr-42/feature/tax", else: "feature/tax"
    assert %{"branch" => ^branch, "worktreePath" => path} = context.prepared
    assert World.git!(path, ~w(rev-parse HEAD)) == context.pr_head
    context
  end

  step "the GitHub CLI answers with the source repository's name and its owner's login but no full name",
       context do
    context =
      answer_view(context, %{
        "headRefName" => "tax",
        "isCrossRepository" => true,
        "headRepository" => %{"name" => "name"},
        "headRepositoryOwner" => %{"login" => "owner"}
      })

    World.git!(context.cwd, ["init", "-q", "--bare", bare("owner/name")])

    World.git!(context.cwd, [
      "push",
      "-q",
      bare("owner/name"),
      "#{context.pr_head}:refs/heads/tax"
    ])

    Shared.answer_lookup(context, "github", "owner/name")
  end

  step "the user starts a thread on a pull request from that repository", context do
    start(context, "worktree")
  end

  step "the source repository is taken as {string}", %{args: [repository]} = context do
    assert World.cli_calls(context, "repo view #{repository}") != []

    assert World.git!(context.cwd, ~w(config remote.owner.url)) ==
             "git@github.com:#{repository}.git"

    assert_follows(context, "owner/tax")
  end

  # --- Forgejo -------------------------------------------------------------------------

  step ~r/^the Forgejo CLI is signed in and the checkout's remote is reached over (?<protocol>HTTPS|SSH)$/,
       %{args: [protocol]} = context do
    forgejo_checkout(context, protocol)
  end

  step ~r/^the checkout has no "pulls\/42"$/, context do
    context
  end

  step ~r/^the checkout has a "pulls\/42"$/, context do
    World.git!(context.cwd, ~w(branch pulls/42 main))
    context
  end

  step ~r/^the user starts a thread on Forgejo pull request 42 in the local checkout(?: forcing the update)?$/,
       context do
    start(context, "local")
  end

  # Only that address holds the pull request ref (`forgejo_checkout/2`).
  step ~r/^pull request 42's head is fetched from the repository's (?<protocol>HTTPS|SSH) address$/,
       context do
    assert World.git!(context.cwd, ~w(rev-parse pulls/42)) == context.pr_head
    context
  end

  step ~r/^the checkout is on (?<which>a new|the existing) branch "pulls\/42"(?: at the fetched head)?$/,
       %{args: [which]} = context do
    assert %{"branch" => "pulls/42", "worktreePath" => nil} = context.prepared
    assert World.git!(context.cwd, ~w(branch --show-current)) == "pulls/42"
    assert World.git!(context.cwd, ~w(rev-parse HEAD)) == context.pr_head
    # The reflog's first entry says where the branch was made from.
    created =
      World.git!(context.cwd, ~w(reflog show --format=%gs pulls/42))
      |> String.split("\n")
      |> List.last()

    if which == "a new",
      do: assert(created =~ "FETCH_HEAD"),
      else: refute(created =~ "FETCH_HEAD")

    context
  end

  step ~r/^the checkout has a branch "pulls\/42" behind pull request 42's head and an uncommitted file$/,
       context do
    context = forgejo_checkout(context, "SSH")
    World.git!(context.cwd, ~w(branch pulls/42 main))
    File.write!(Path.join(context.cwd, "notes.txt"), "draft\n")
    context
  end

  step "Forgejo reports pull request 42's head SHA as {string}", %{args: [sha]} = context do
    Map.put(context, :forgejo_head_sha, sha)
  end

  step "the branch is at pull request 42's head", context do
    assert World.git!(context.cwd, ~w(rev-parse pulls/42)) == context.pr_head
    context
  end

  step "the uncommitted file is still there", context do
    assert File.read!(Path.join(context.cwd, "notes.txt")) == "draft\n"
    context
  end

  step "the user is told the Forgejo pull request head SHA is invalid", context do
    assert World.failure(context) =~
             "The Forgejo server returned an invalid pull request head SHA; expected 40 or 64 hexadecimal characters."

    context
  end

  step "the user starts a thread on the Forgejo reference {string}",
       %{args: [reference]} = context do
    context |> forgejo_checkout("SSH") |> prepare("local", reference)
  end

  step "the user is told to specify a pull request number or Forgejo pull request URL", context do
    assert World.failure(context) =~ "Specify a pull request number or Forgejo pull request URL."
    context
  end

  step "the branch {string} has pull requests on Forgejo among 120 others",
       %{args: ["feature/tax"]} = context do
    # Five of the branch's, spread over the first three pages of 50.
    pulls =
      for n <- 1..125 do
        head = if rem(n, 25) == 3, do: "feature/tax", else: "other-#{n}"
        forgejo_pull(n, head, "open")
      end

    forgejo_listing(context, fn _state -> pulls end)
  end

  step "the branch {string} has one merged and one closed pull request on Forgejo",
       %{args: ["feature/tax"]} = context do
    closed = [
      forgejo_pull(7, "feature/tax", "closed", true),
      forgejo_pull(8, "other", "closed"),
      forgejo_pull(9, "feature/tax", "closed")
    ]

    forgejo_listing(context, fn
      "closed" -> closed
      _ -> []
    end)
  end

  step ~r/^the MC lists the (?:(?<state>merged|closed) )?pull requests of "(?<branch>[^"]+)"(?: asking for none in particular)?$/,
       %{args: args} = context do
    {state, branch} =
      case args do
        [branch] -> {nil, branch}
        ["", branch] -> {nil, branch}
        [state, branch] -> {state, branch}
      end

    remote = PullRequests.parse_remote("git@codeberg.org:acme/shop.git")
    opts = if state, do: [state: state], else: []
    listed = ChangeRequests.forgejo_list(context.cwd, remote, branch, opts)
    Map.put(context, :listed, listed)
  end

  step "pull requests are read 50 at a time, the most recently updated first", context do
    for request <- forgejo_listings(context) do
      assert request["query"] =~ "state=all&sort=recentupdate&limit=50&page="
    end

    context
  end

  step "only those whose head is {string} are kept, up to 20", %{args: [branch]} = context do
    assert Enum.map(context.listed, & &1["number"]) == [3, 28, 53, 78, 103]
    assert Enum.all?(context.listed, &(&1["headRef"] == branch))
    context
  end

  step "reading stops when a page comes back empty", context do
    pages = for r <- forgejo_listings(context), do: URI.decode_query(r["query"])["page"]
    assert pages == ~w(1 2 3 4)
    context
  end

  step ~r/^only the (?<state>merged|closed) pull request is returned$/,
       %{args: [state]} = context do
    number = if state == "merged", do: 7, else: 9
    assert [%{"number" => ^number, "state" => ^state}] = context.listed
    assert Enum.all?(forgejo_listings(context), &(&1["query"] =~ "state=closed&"))
    context
  end

  step ~r/^"(?<fork>[^"]+)" has an open pull request from its own branch "(?<branch>[^"]+)"$/,
       %{args: [fork, branch]} = context do
    pull =
      forgejo_pull(41, branch, "open")
      |> put_in(["head", "repo"], %{"full_name" => fork})

    Map.update(context, :other_forks, [pull], &[pull | &1])
  end

  step ~r/^the branch "(?<branch>[^"]+)" lives in the fork "(?<fork>[^"]+)" of "acme\/shop"$/,
       %{args: [branch, fork]} = context do
    [owner, _] = String.split(fork, "/")
    root = context.cwd
    World.git!(root, ~w(remote set-url origin git@codeberg.org:acme/shop.git))
    World.git!(root, ["init", "-q", "--bare", bare(fork)])
    World.git!(root, ["remote", "add", owner, "git@codeberg.org:#{fork}.git"])
    World.git!(root, ["checkout", "-q", "-b", branch])
    World.commit!(root, %{"tax.txt" => "10%\n"}, "Charge tax")
    World.git!(root, ["push", "-q", "-u", owner, branch])

    created = %{
      "number" => 43,
      "html_url" => "https://codeberg.org/acme/shop/pulls/43",
      "title" => "Charge tax"
    }

    context
    |> Shared.answering_writer()
    |> forgejo_api(%{
      "/api/v1/repos/acme/shop/pulls" => fn
        %{method: "POST"} ->
          {201, created}

        conn ->
          {200, if(conn.query_string =~ "page=1", do: context[:other_forks] || [], else: [])}
      end
    })
    |> World.create_thread("Tax work", @repository, %{"branch" => branch})
  end

  step "the user opens a pull request from it on Forgejo", context do
    id = World.thread_id(context, "Tax work")
    {events, context} = World.git_action(context, context.cwd, "create_pr", %{"threadId" => id})
    last = List.last(events)
    assert last["kind"] == "action_finished", "the action failed: #{inspect(last)}"
    assert %{"status" => "created", "number" => 43} = last["result"]["pr"]
    context
  end

  step ~r/^the pull request is created in "(?<repository>[^"]+)" with the head "(?<head>[^"]+)"$/,
       %{args: [repository, head]} = context do
    path = "/api/v1/repos/#{repository}/pulls"

    assert [request] =
             for(r <- FakeHttp.requests(context.forgejo), r["method"] == "POST", do: r)

    assert request["path"] == path
    assert %{"head" => ^head, "base" => "main"} = JSON.decode!(request["body"])
    context
  end

  # --- linking -------------------------------------------------------------------------

  step "the thread {string} has no linked pull request", %{args: [title]} = context do
    context = thread(context, title)
    row = World.await_row(World.thread_id(context, title), & &1)
    assert (row["pullRequests"] || []) == [] and row["branchPullRequest"] == nil
    context
  end

  step "the user links pull request {int} to {string}", %{args: [number, title]} = context do
    link(context, @repository, number, title)
  end

  step "{string} lists pull request {int} with its current state",
       %{args: [title, number]} = context do
    link = await_link(context, title, number, &(&1["snapshot"] != nil))
    assert %{"state" => "open", "title" => "Pull request 42"} = link["snapshot"]
    assert link["source"] == "manual"
    context
  end

  step "pull request {int} is linked to {string}", %{args: [number, title]} = context do
    context = link(context, @repository, number, title)
    await_link(context, title, number, &(&1["snapshot"] != nil))
    Map.merge(context, %{pr_thread: title, repository: @repository})
  end

  step "{string} no longer lists pull request {int}", %{args: [title, number]} = context do
    row = World.await_row(World.thread_id(context, title), & &1)
    refute Enum.any?(row["pullRequests"] || [], &(&1["number"] == number))
    context
  end

  step "the user links {string} pull request {int} and {string} pull request {int} to {string}",
       %{args: [repo_a, a, repo_b, b, title]} = context do
    context
    |> link(repo_a, a, title)
    |> link(repo_b, b, title)
    |> Map.put(:linked, [{repo_a, a}, {repo_b, b}])
  end

  step "{string} lists both pull requests", %{args: [title]} = context do
    wanted = context.linked

    row =
      World.await_row(World.thread_id(context, title), fn row ->
        Enum.all?(wanted, fn {repo, n} ->
          Enum.any?(row["pullRequests"] || [], &(&1["repository"] == repo and &1["number"] == n))
        end)
      end)

    assert length(row["pullRequests"]) == 2

    for link <- row["pullRequests"],
        do:
          assert(link["url"] == "https://github.com/#{link["repository"]}/pull/#{link["number"]}")

    context
  end

  step ~r/^"(?<title>[^"]+)" is not in a project$/, %{args: [title]} = context do
    World.create_thread(context, title, nil, %{"projectId" => nil})
  end

  step ~r/^the project of "(?<title>[^"]+)" has the remote "(?<url>[^"]+)"$/,
       %{args: [title, url]} = context do
    project = World.project(context, @repository)
    World.git!(project.root, ["remote", "set-url", "origin", url])
    repository = url |> URI.parse() |> Map.fetch!(:path) |> Path.rootname(".git")

    context
    |> thread(title)
    |> Map.put(:remote_repository, String.trim_leading(repository, "/"))
  end

  step ~r/^no project in this environment is checked out from (?<host>\S+)$/,
       %{args: [host]} = context do
    # The background's project is on github.com until it has no remote.
    if host == "github.com",
      do: World.git!(World.project(context, @repository).root, ~w(remote remove origin))

    refute Enum.any?(PullRequests.projects(), &(&1.host == host))
    Map.put(context, :host, host)
  end

  step "the host's command line tool can read pull request {int} of {string}",
       %{args: [number, repository]} = context do
    {:ok, pull} = Agent.start_link(fn -> %{title: "Raise the curtain", state: "open"} end)

    context
    |> Map.put(:elsewhere, %{number: number, repository: repository, pull: pull})
    |> serve_elsewhere()
  end

  # A client makes the link of an address itself; a number is made one by the MC, for the
  # agent that links it in its thread's project.
  step ~r/^the user links "(?<reference>[^"]+)" to "(?<title>[^"]+)"$/,
       %{args: [reference, title]} = context do
    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})

    case Regex.run(
           ~r{^https://([^/]+)/([^/]+/[^/]+)/(?:pull|pulls|pull-requests)/(\d+)$},
           reference
         ) do
      [url, host, repository, number] ->
        command = %{
          "type" => "thread.pull-request.link",
          "threadId" => World.thread_id(context, title),
          "host" => host,
          "repository" => repository,
          "number" => String.to_integer(number),
          "url" => url,
          "source" => "manual"
        }

        {{:ok, _}, context} = World.dispatch(context, command)
        Map.put(context, :linked, {title, String.to_integer(number)})

      nil ->
        "#" <> number = reference
        number = String.to_integer(number)
        Mc.ensure(HalC2.Mcp)

        assert {:ok, %{"alreadyLinked" => false}} =
                 World.mcp_tool(context, title, "link_pull_request", %{
                   "repository" => context.remote_repository,
                   "number" => number
                 })

        Map.put(context, :linked, {title, number})
    end
  end

  step "the link points at {string}", %{args: [url]} = context do
    {title, number} = context.linked
    assert await_link(context, title, number, & &1)["url"] == url
    context
  end

  step "{string} shows pull request {int} with its title and state",
       %{args: [title, number]} = context do
    :ok = HalC2.PullRequests.Sync.sweep()
    link = await_link(context, title, number, &(&1["snapshot"] != nil))
    assert %{"title" => "Raise the curtain", "state" => "open"} = link["snapshot"]
    context
  end

  step "watching the pull request keeps it current", context do
    {title, number} = context.linked
    url = await_link(context, title, number, & &1)["url"]
    Mc.ensure(HalC2.Mcp)

    assert {:ok, %{"events" => [_ | _]}} =
             World.mcp_tool(context, title, "subscribe_pull_request", %{"url" => url})

    Agent.update(context.elsewhere.pull, fn _ ->
      %{title: "Lower the curtain", state: "merged"}
    end)

    context = serve_elsewhere(context)
    :ok = HalC2.PullRequests.Sync.sweep()
    link = await_link(context, title, number, &(&1["snapshot"]["state"] == "merged"))
    assert link["snapshot"]["title"] == "Lower the curtain"
    assert link["accessRefused"] == nil
    context
  end

  step "the agent in {string} opens pull request {int} and links it with its tool",
       %{args: [title, number]} = context do
    Mc.ensure(HalC2.Mcp)
    context = thread(context, title)
    %{authorization: auth} = HalC2.Mcp.server(World.thread_id(context, title), "codex")

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{
          "name" => "link_pull_request",
          "arguments" => %{"url" => "https://github.com/acme/shop/pull/#{number}"}
        }
      })

    assert {200, %{"result" => %{"structuredContent" => linked}}} = HalC2.Mcp.handle(auth, body)
    assert %{"number" => ^number, "alreadyLinked" => false} = linked
    Map.put(context, :expected_source, "agent")
  end

  step "{string} lists pull request {int}", %{args: [title, number]} = context do
    link = await_link(context, title, number, & &1)
    assert link["source"] == context.expected_source
    assert link["url"] == "https://github.com/acme/shop/pull/#{number}"
    context
  end

  step "the user creates a pull request from {string}", %{args: [title]} = context do
    context =
      context
      |> Shared.answering_writer()
      |> World.cli_rules([
        %{"args" => ["pr list"], "stdout" => []},
        %{"args" => ["pr create"], "stdout" => "https://github.com/acme/shop/pull/43\n"}
      ])

    World.git!(context.cwd, ~w(checkout -q -b feature/tax))
    World.commit!(context.cwd, %{"tax.txt" => "10%\n"}, "Charge tax")
    context = World.create_thread(context, title, @repository, %{"branch" => "feature/tax"})
    id = World.thread_id(context, title)
    {events, context} = World.git_action(context, context.cwd, "create_pr", %{"threadId" => id})
    last = List.last(events)
    assert last["kind"] == "action_finished", "the action failed: #{inspect(last)}"
    assert %{"status" => "created", "number" => 43} = last["result"]["pr"]
    Map.merge(context, %{expected_source: "created", created_pr: 43})
  end

  step "{string} lists the new pull request", %{args: [title]} = context do
    link = await_link(context, title, context.created_pr, & &1)
    assert link["source"] == "created"
    assert link["url"] == "https://github.com/acme/shop/pull/43"
    context
  end

  # The fake Codex reports `command` as a finished command item that printed the pull
  # request's address on a line of its own, as `gh pr create` does.
  step "the agent in {string} runs {string} and it prints pull request {int}",
       %{args: [title, command, number]} = context do
    url = "https://github.com/acme/shop/pull/#{number}"
    output = "\nCreating pull request for feature/tax into main in acme/shop\n\n#{url}\n"
    run = JSON.encode!(%{"command" => command, "output" => output})

    context
    |> thread(title)
    |> World.run_turn(title, "run command #{run}")
    |> Map.merge(%{expected_source: "created", command: command})
  end

  step "{string} still has no linked pull request", %{args: [title]} = context do
    items = HalC2.StreamState.list(World.state(context, title), "turn-item")
    assert Enum.any?(items, &(&1["input"] == context.command and &1["output"] =~ "/pull/"))
    assert (World.thread(context, title)["pullRequests"] || []) == []
    context
  end

  # --- a GitLab branch's own merge request ---------------------------------------------

  step "a GitLab project has an open merge request for branch {string}",
       %{args: [branch]} = context do
    root = context.cwd
    World.git!(root, ~w(remote set-url origin git@gitlab.com:acme/shop.git))
    World.git!(root, ["checkout", "-q", "-b", branch])
    # Published, as a branch with a merge request is.
    World.git!(root, ["update-ref", "refs/remotes/origin/#{branch}", "HEAD"])

    context
    |> World.fake_cli(["glab"])
    |> Map.merge(%{branch: branch, merge_requests: [merge_request(5, branch, 1)]})
  end

  step "a fork opened a newer merge request from its own branch also named {string}",
       %{args: [branch]} = context do
    # GitLab lists the newest first.
    merge_requests = [merge_request(9, branch, 2) | context.merge_requests]

    World.cli_rules(context, %{
      "cmd" => "glab",
      "args" => ["api projects/:fullpath/merge_requests?source_branch=#{branch}&"],
      "stdout" => merge_requests
    })
  end

  step "the MC checks the GitLab merge request for the local {string} branch",
       %{args: [branch]} = context do
    assert World.git!(context.cwd, ~w(branch --show-current)) == branch
    {{:ok, status}, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    Map.put(context, :status, status)
  end

  step "it fetches a full page of candidates, matches by owner and finds the project's own merge request",
       context do
    assert %{
             "number" => 5,
             "title" => "Merge request 5",
             "state" => "open",
             "url" => "https://gitlab.com/acme/shop/-/merge_requests/5"
           } = context.status["pr"]

    assert [_ | _] = reads = World.cli_calls(context, "merge_requests?")
    for %{"args" => args} <- reads, do: assert(Enum.join(args, " ") =~ "per_page=100")
    context
  end

  # --- discovery -----------------------------------------------------------------------

  step "{string} works in a worktree of its own on the branch {string}",
       %{args: [title, branch]} = context do
    context
    |> World.worktree_thread(title, @repository, %{"branch" => branch})
    |> Map.put(:branch, branch)
  end

  step "{string} works detached in a worktree of its own and shows pull request {int} as its branch's",
       %{args: [title, number]} = context do
    context = World.worktree_thread(context, title, @repository, %{"branch" => nil})
    project = World.project(context, @repository)

    # What an earlier discovery wrote, before the worktree's HEAD came off its branch.
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.pull-request.sync",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, title),
        "projectId" => project.id,
        "expected" => %{
          "workspaceRoot" => project.root,
          "branch" => nil,
          "worktreePath" => context.worktree.path,
          "linkedPullRequest" => nil,
          "branchPullRequest" => nil
        },
        "branchPullRequest" => %{
          "projectId" => project.id,
          "repository" => @repository,
          "number" => number,
          "url" => "https://github.com/acme/shop/pull/#{number}"
        }
      })

    # Discovery reads the sidebar row, which a stream puts after a debounce.
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, title))
    :ok = GenServer.call(HalC2.Shell, :sync)
    Map.put(context, :branch, nil)
  end

  step "its own commit was pushed as the open pull request {int} from the branch {string}",
       %{args: [number, head_branch]} = context do
    World.commit!(context.worktree.path, %{"tax.txt" => "10%\n"}, "Charge tax")
    head_answer(context, number, head_branch)
  end

  step "the commit it started from heads the open pull request {int} from the branch {string}",
       %{args: [number, head_branch]} = context do
    head_answer(context, number, head_branch)
  end

  step "it fast-forwarded to a newer commit that heads the open pull request {int} from the branch {string}",
       %{args: [number, head_branch]} = context do
    path = context.worktree.path
    newer = World.git!(path, ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "Parent work"])
    World.git!(path, ~w(merge --ff-only #{newer}))
    head_answer(context, number, head_branch)
  end

  step "the thread's pull requests are looked for", context do
    context = discovery(context)
    :ok = HalC2.PullRequests.Discovery.sweep()
    if context.branch, do: assert(World.cli_calls(context, "--head #{context.branch}") != [])
    context
  end

  step "{string} links no pull request", %{args: [title]} = context do
    assert (World.thread(context, title)["pullRequests"] || []) == []
    context
  end

  step "{string} shows no pull request as its branch's", %{args: [title]} = context do
    assert World.thread(context, title)["branchPullRequest"] == nil
    context
  end

  step "{string} is on the branch {string} with no linked pull request",
       %{args: [title, branch]} = context do
    context = World.create_thread(context, title, @repository, %{"branch" => branch})
    row = World.await_row(World.thread_id(context, title), & &1)
    assert row["branchPullRequest"] == nil and (row["pullRequests"] || []) == []
    Map.put(context, :branch, branch)
  end

  step "someone opens a pull request for {string} on GitHub", %{args: [branch]} = context do
    branch_answer(context, branch, 42, "OPEN")
  end

  step "{string} opens a pull request from their fork's branch {string}",
       %{args: [owner, branch]} = context do
    pull = %{
      "number" => 46,
      "url" => "https://github.com/acme/shop/pull/46",
      "state" => "OPEN",
      "headRefName" => branch,
      "isCrossRepository" => true,
      "headRepositoryOwner" => %{"login" => owner}
    }

    World.cli_rules(context, [
      %{"args" => ["pr list", "--head #{branch}"], "stdout" => [pull]},
      %{"repository" => "acme/shop", "stdin" => ["PullRequestListOpen"], "pulls" => [pull]}
    ])
  end

  step "GitHub fails to list the repository's open pull requests", context do
    World.cli_rules(context, %{
      "args" => ["graphql"],
      "stdin" => ["PullRequestListOpen"],
      "stderr" => @open_list_failure,
      "exit" => 1
    })
  end

  # The failure's wait has passed: the rule is gone and nothing is held.
  step "GitHub lists the repository's open pull requests again", context do
    rules = context.cli.rules |> File.read!() |> JSON.decode!()
    kept = Enum.reject(rules, &(&1["stderr"] == @open_list_failure))
    File.write!(context.cli.rules, JSON.encode!(kept))
    :ok = HalC2.PullRequests.Branches.forget()
    context
  end

  step "{string} still shows pull request {int} as its branch's",
       %{args: [title, number]} = context do
    assert %{"number" => ^number} = World.thread(context, title)["branchPullRequest"]
    context
  end

  # The MC sweeps unsettled threads every minute (`Discovery`'s timer); the sweep is
  # run here rather than waited for.
  step "within a minute {string} shows that pull request as its branch's",
       %{args: [title]} = context do
    context = discovery(context)
    :ok = HalC2.PullRequests.Discovery.sweep()
    row = World.await_row(World.thread_id(context, title), &(&1["branchPullRequest"] != nil))

    assert %{"number" => 42, "url" => @url, "repository" => @repository} =
             row["branchPullRequest"]

    context
  end

  step "{string} shows pull request {int} which has merged", %{args: [title, number]} = context do
    context = World.create_thread(context, title, @repository, %{"branch" => "feature/tax"})
    id = World.thread_id(context, title)
    project = World.project(context, @repository)

    # What an earlier discovery wrote.
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.pull-request.sync",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => id,
        "projectId" => project.id,
        "expected" => %{
          "workspaceRoot" => project.root,
          "branch" => "feature/tax",
          "worktreePath" => nil,
          "linkedPullRequest" => nil,
          "branchPullRequest" => nil
        },
        "branchPullRequest" => %{
          "projectId" => project.id,
          "repository" => @repository,
          "number" => number,
          "url" => "https://github.com/acme/shop/pull/#{number}"
        }
      })

    World.await_row(id, &(&1["branchPullRequest"]["number"] == number))

    context
    |> summaries(%{"state" => "MERGED", "mergedAt" => "2026-09-20T00:00:00Z"})
    |> Map.put(:pr_thread, title)
  end

  step "{string} now has the open pull request {int}", %{args: [branch, number]} = context do
    branch_answer(context, branch, number, "OPEN")
  end

  step "the thread's pull requests are checked again", context do
    context = discovery(context)
    :ok = HalC2.PullRequests.Discovery.sweep()

    assert World.cli_calls(context, "--head feature/tax") != [] or
             World.cli_calls(context, "graphql") != []

    context
  end

  step "{string} shows pull request {int}", %{args: [title, number]} = context do
    row =
      World.await_row(
        World.thread_id(context, title),
        &(&1["branchPullRequest"]["number"] == number)
      )

    assert row["branchPullRequest"]["url"] == "https://github.com/acme/shop/pull/#{number}"
    context
  end

  # --- sync ----------------------------------------------------------------------------

  step "a review is submitted on pull request {int} on GitHub", %{args: [42]} = context do
    summaries(context, %{
      "reviewDecision" => "APPROVED",
      "updatedAt" => "2026-09-03T00:00:00Z",
      "latestReviews" => %{
        "nodes" => [%{"state" => "APPROVED", "author" => %{"login" => "hubot"}}]
      }
    })
  end

  step "{string} shows the new review state after the next sync", %{args: [title]} = context do
    :ok = HalC2.PullRequests.Sync.sweep()
    link = await_link(context, title, 42, &(&1["snapshot"]["reviewDecision"] == "approved"))
    assert link["snapshot"]["updatedAt"] == "2026-09-03T00:00:00Z"
    context
  end

  step "pull request {int} is linked to {string} and has merged",
       %{args: [number, title]} = context do
    context =
      context
      |> summaries(%{"state" => "MERGED", "mergedAt" => "2026-09-20T00:00:00Z"})
      |> link(@repository, number, title)

    await_link(context, title, number, &(&1["snapshot"]["state"] == "merged"))
    context
  end

  step "the sync sweep runs", context do
    if String.contains?(context[:file] || "", "pull-request-links") do
      # Those steps start the sweep and count its reads their own way.
      HalC2.Steps.Orchestration.PullRequestLinks.sync_sweep_now(context)
    else
      reads = summary_reads(context)
      :ok = HalC2.PullRequests.Sync.sweep()
      Map.put(context, :reads_before, reads)
    end
  end

  step "pull request {int} is not read again", %{args: [42]} = context do
    assert context.reads_before >= 1
    assert summary_reads(context) == context.reads_before
    context
  end

  step "pull request {int} is linked to {string} and to the archived thread {string}",
       %{args: [number, title, archived]} = context do
    context = context |> link(@repository, number, title) |> link(@repository, number, archived)
    id = World.thread_id(context, archived)
    {{:ok, _}, context} = World.dispatch(context, %{"type" => "thread.archive", "threadId" => id})
    World.await_row(id, &(&1["archivedAt"] != nil))
    Map.put(context, :pr_number, number)
  end

  step "the user asks which threads are linked to pull request {int}",
       %{args: [number]} = context do
    {reply, context} =
      World.call(context, "pullRequests.linkedThreads", %{
        "projectId" => World.project(context, @repository).id,
        "repository" => @repository,
        "number" => number
      })

    listing =
      case reply do
        {:ok, %{"threads" => threads}} -> Enum.map(threads, & &1["title"])
        _ -> []
      end

    context |> Map.put(:reply, reply) |> Map.put(:listing, listing)
  end

  step "both {string} and {string} are listed", %{args: [a, b]} = context do
    assert {:ok, %{"threads" => threads}} = context.reply
    assert threads |> Enum.map(& &1["title"]) |> Enum.sort() == Enum.sort([a, b])
    archived = Enum.find(threads, &(&1["title"] == b))
    assert archived["archivedAt"] != nil
    assert Enum.find(threads, &(&1["title"] == a))["archivedAt"] == nil
    context
  end

  # Each link arrives with its merged snapshot, as a handed-over link does, so no
  # host is read; pull request 1 is linked and merged first.
  step "{string} has linked {int} pull requests that have merged, pull request 1 first",
       %{args: [title, count]} = context do
    context = thread(context, title)
    id = World.thread_id(context, title)

    for number <- 1..count do
      at = "2026-09-01T00:00:#{String.pad_leading("#{number}", 2, "0")}Z"

      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.pull-request.link",
          "commandId" => "command:merged-link:#{id}:#{number}",
          "threadId" => id,
          "host" => "github.com",
          "repository" => @repository,
          "number" => number,
          "url" => "https://github.com/#{@repository}/pull/#{number}",
          "source" => "manual",
          "automatic" => true,
          "snapshot" => %{"state" => "merged", "mergedAt" => at, "closedAt" => at}
        })
    end

    World.await_row(id, &(&1["pullRequestsOmitted"] == count - 20))
    Map.put(context, :merged_count, count)
  end

  step "the sidebar row of {string} carries the {int} latest of them",
       %{args: [title, kept]} = context do
    {"thread", row} = HalC2.Shell.row(node(), World.thread_id(context, title))
    numbers = Enum.map(row["pullRequests"], & &1["number"])

    assert Enum.sort(numbers) ==
             Enum.to_list((context.merged_count - kept + 1)..context.merged_count)

    context
  end

  # --- helpers -------------------------------------------------------------------------

  # A merge request of "acme/shop" (project 1) from `branch` of the project `source`.
  defp merge_request(number, branch, source),
    do: %{
      "iid" => number,
      "title" => "Merge request #{number}",
      "web_url" => "https://gitlab.com/acme/shop/-/merge_requests/#{number}",
      "source_branch" => branch,
      "target_branch" => "main",
      "source_project_id" => source,
      "target_project_id" => 1,
      "state" => "opened",
      "draft" => false,
      "updated_at" => "2026-09-20T10:00:00Z"
    }

  # The pull request `:elsewhere` as its host answers for it now, to the tool that is
  # signed in there.
  defp serve_elsewhere(%{host: "github.com", elsewhere: elsewhere} = context) do
    %{title: title, state: state} = Agent.get(elsewhere.pull, & &1)

    World.cli_rules(context, [
      %{"args" => ["stacks?pull_request="], "stdout" => []},
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "summaries" => %{
          "#{elsewhere.repository}##{elsewhere.number}" => %{
            "number" => elsewhere.number,
            "title" => title,
            "url" => "https://github.com/#{elsewhere.repository}/pull/#{elsewhere.number}",
            "state" => String.upcase(state),
            "isDraft" => false,
            "headRefName" => "curtain",
            "baseRefName" => "main",
            "updatedAt" => "2026-09-02T00:00:00Z",
            "mergedAt" => if(state == "merged", do: "2026-09-03T00:00:00Z"),
            "author" => %{"login" => "octocat"}
          }
        }
      }
    ])
  end

  defp serve_elsewhere(%{serving: true} = context), do: context

  defp serve_elsewhere(%{host: "bitbucket.org", elsewhere: elsewhere} = context) do
    %{repository: repository, number: number, pull: pull} = elsewhere

    {base, _log} =
      FakeHttp.start(%{
        "/2.0/repositories/#{repository}/pullrequests/#{number}" => fn _conn ->
          %{title: title, state: state} = Agent.get(pull, & &1)

          {200,
           %{
             "id" => number,
             "title" => title,
             "state" => String.upcase(state),
             "closed_on" => if(state == "merged", do: "2026-09-03T00:00:00Z"),
             "links" => %{
               "html" => %{
                 "href" => "https://bitbucket.org/#{repository}/pull-requests/#{number}"
               }
             },
             "source" => %{
               "branch" => %{"name" => "curtain"},
               "commit" => %{"hash" => "abc123"}
             },
             "destination" => %{"branch" => %{"name" => "main"}}
           }}
        end
      })

    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    Shared.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "bitbucket-token")
    Map.put(context, :serving, true)
  end

  defp serve_elsewhere(%{host: "codeberg.org", elsewhere: elsewhere} = context) do
    %{repository: repository, number: number, pull: pull} = elsewhere
    base = "/api/v1/repos/#{repository}"

    context
    |> forgejo_api(%{
      "/api/v1/user" => {200, %{"login" => "octocat"}},
      "#{base}/collaborators" => {200, []},
      "#{base}/pulls/#{number}" => fn _conn ->
        %{title: title, state: state} = Agent.get(pull, & &1)

        {200,
         %{
           "number" => number,
           "title" => title,
           "html_url" => "https://codeberg.org/#{repository}/pulls/#{number}",
           "state" => if(state == "merged", do: "closed", else: state),
           "merged" => state == "merged",
           "merged_at" => if(state == "merged", do: "2026-09-03T00:00:00Z"),
           "head" => %{"ref" => "curtain", "sha" => "abc123"},
           "base" => %{"ref" => "main"}
         }}
      end,
      "#{base}/pulls/#{number}/reviews" => {200, []},
      "#{base}/issues/#{number}/comments" => {200, []},
      "#{base}/commits/abc123/status" =>
        {200, %{"state" => "success", "total_count" => 0, "statuses" => []}}
    })
    |> Map.put(:serving, true)
  end

  # As the pull request dialog does: the pull request is prepared, then the thread is
  # made on the branch and worktree it was prepared in.
  defp start(context, mode) do
    context =
      if mode == "local" and context[:pr_view]["headRefName"] == "feature/tax",
        do: context |> discovery() |> branch_answer("feature/tax", 42, "OPEN"),
        else: context

    context = prepare(context, mode)

    case context.reply do
      {:ok, prepared} ->
        context
        |> World.create_thread("PR 42", @repository, %{
          "branch" => prepared["branch"],
          "worktreePath" => prepared["worktreePath"]
        })
        |> Map.put(:prepared, prepared)

      _refused ->
        context
    end
  end

  # Pull request 42 prepared in a worktree of its own, as a thread before this one did.
  defp existing_worktree(context) do
    context = context |> answer_view() |> prepare("worktree")
    assert {:ok, %{"worktreePath" => path, "isOnPullRequestHead" => true}} = context.reply
    Map.put(context, :existing_worktree, path)
  end

  # A new head for pull request 42 on top of `base` (its head, or main for a rewrite),
  # force-pushed to its ref and branch on the fake GitHub by its author.
  defp push_pr(context, base, message) do
    root = context.cwd
    World.git!(root, ["checkout", "-q", "--detach", base])
    head = World.commit!(root, %{"tax.txt" => message <> "\n"}, message)
    # Straight to the bare repository, as the author's own push: the checkout's
    # remote-tracking branches stay where they were.
    World.git!(root, [
      "push",
      "-q",
      "-f",
      bare(@repository),
      "HEAD:refs/pull/42/head",
      "HEAD:refs/heads/feature/tax"
    ])

    World.git!(root, ~w(checkout -q main))
    Map.put(context, :new_head, head)
  end

  # A repository's bare repository on the fake host (`World.github_remote/3`).
  defp bare(repository),
    do: Path.join(System.get_env("HAL_C2_FAKE_REMOTES"), "#{repository}.git")

  # Pull request 42 from `branch` of the fork `repository`, which holds its head unless
  # `unfetchable`; `gh repo view` knows the fork's addresses.
  defp fork(context, repository, branch, unfetchable?) do
    [owner, name] = String.split(repository, "/")

    context =
      answer_view(context, %{
        "headRefName" => branch,
        "isCrossRepository" => true,
        "headRepository" => %{"id" => "R_fork", "name" => name, "nameWithOwner" => repository},
        "headRepositoryOwner" => %{"login" => owner}
      })

    unless unfetchable? do
      fork = bare(repository)
      World.git!(context.cwd, ["init", "-q", "--bare", fork])
      World.git!(context.cwd, ["push", "-q", fork, "#{context.pr_head}:refs/heads/#{branch}"])
    end

    Shared.answer_lookup(context, "github", repository)
  end

  # Whether a row of the detection outline is from another repository, and what its
  # host says about the source and target repositories.
  defp detection("GitHub", "the host says it comes from another repository"), do: {true, %{}}

  defp detection("GitLab", "the source and target projects have different ids"),
    do:
      {true,
       gitlab_projects("sam/shop", "acme/shop", %{
         "source_project_id" => 2,
         "target_project_id" => 1
       })}

  defp detection(
         "GitLab",
         "no ids are given and the source and target paths differ only in case"
       ),
       do: {false, gitlab_projects("ACME/shop", "acme/shop")}

  defp detection("GitLab", "no ids are given and the source and target paths differ"),
    do: {true, gitlab_projects("sam/shop", "acme/shop")}

  defp detection(
         "Bitbucket",
         "the source and destination repositories have different full names"
       ),
       do: {true, %{"full_name" => "sam/shop"}}

  defp detection("Bitbucket", "the source repository was deleted"), do: {false, nil}

  defp detection("Forgejo", "the head and base repositories have different full names"),
    do: {true, %{"full_name" => "sam/shop", "owner" => %{"login" => "sam"}}}

  defp detection("Forgejo", "the source repository was deleted"), do: {false, nil}

  defp gitlab_projects(source, target, ids \\ %{}),
    do:
      Map.merge(ids, %{
        "source_project" => %{"path_with_namespace" => source},
        "target_project" => %{"path_with_namespace" => target}
      })

  # Pull request 42 from "feature/tax" as each host answers for it; `source` is what it
  # says of the repository the head comes from ("sam/shop" when that is a fork).
  defp answer_host(context, "GitHub", _source) do
    context
    |> answer_view(%{
      "isCrossRepository" => true,
      "headRepository" => %{"id" => "R_fork", "name" => "shop", "nameWithOwner" => "sam/shop"},
      "headRepositoryOwner" => %{"login" => "sam"}
    })
    |> Shared.answer_lookup("github", "sam/shop")
  end

  defp answer_host(context, "GitLab", projects) do
    World.git!(context.cwd, ~w(remote set-url origin git@gitlab.com:acme/shop.git))

    mr =
      Map.merge(projects, %{
        "iid" => 42,
        "title" => "Charge tax at checkout",
        "web_url" => "https://gitlab.com/acme/shop/-/merge_requests/42",
        "target_branch" => "main",
        "source_branch" => "feature/tax",
        "state" => "opened",
        "sha" => context.pr_head
      })

    context
    |> World.fake_cli(["glab"])
    |> World.cli_rules(%{"cmd" => "glab", "args" => ["mr view 42 "], "stdout" => mr})
    |> Shared.answer_lookup("gitlab", "sam/shop")
  end

  defp answer_host(context, "Bitbucket", source) do
    World.git!(context.cwd, ~w(remote set-url origin git@bitbucket.org:acme/shop.git))

    pr = %{
      "id" => 42,
      "title" => "Charge tax at checkout",
      "state" => "OPEN",
      "links" => %{"html" => %{"href" => "https://bitbucket.org/acme/shop/pull-requests/42"}},
      "source" => %{
        "branch" => %{"name" => "feature/tax"},
        "commit" => %{"hash" => context.pr_head},
        "repository" => source
      },
      "destination" => %{
        "branch" => %{"name" => "main"},
        "repository" => %{"full_name" => "acme/shop"}
      }
    }

    fork = %{
      "full_name" => "sam/shop",
      "links" => %{
        "clone" => [
          %{"name" => "https", "href" => "https://bitbucket.org/sam/shop.git"},
          %{"name" => "ssh", "href" => "git@bitbucket.org:sam/shop.git"}
        ]
      }
    }

    {base, _log} =
      FakeHttp.start(%{
        "/2.0/repositories/acme/shop/pullrequests/42" => {200, pr},
        "/2.0/repositories/sam/shop" => {200, fork}
      })

    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    Shared.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "bitbucket-token")
    context
  end

  defp answer_host(context, "Forgejo", source) do
    World.git!(context.cwd, ~w(remote set-url origin git@codeberg.org:acme/shop.git))

    pr = %{
      "number" => 42,
      "title" => "Charge tax at checkout",
      "html_url" => "https://codeberg.org/acme/shop/pulls/42",
      "state" => "open",
      "merged" => false,
      "base" => %{"ref" => "main", "repo" => %{"full_name" => "acme/shop"}},
      "head" => %{"ref" => "feature/tax", "sha" => context.pr_head, "repo" => source}
    }

    forgejo_api(context, %{
      "/api/v1/repos/acme/shop/pulls/42" => {200, pr},
      "/api/v1/repos/sam/shop" => {200, forgejo_repository("sam/shop")}
    })
  end

  defp forgejo_repository(repository),
    do: %{
      "full_name" => repository,
      "clone_url" => "https://codeberg.org/#{repository}.git",
      "ssh_url" => "git@codeberg.org:#{repository}.git"
    }

  defp forgejo_api(context, routes), do: Shared.forgejo_api(context, routes)

  # Pull request 42 of "acme/shop" on codeberg.org, its head at the server's
  # `refs/pull/42/head`, the checkout's origin reached over `protocol`. Over HTTPS the
  # repository is a mirror under `https/` of the fake remotes, and only it holds the
  # pull request ref; over SSH no HTTPS address resolves.
  defp forgejo_checkout(context, protocol) do
    context = push_head(context, %{"isCrossRepository" => true, "headRefName" => "feature/tax"})
    root = context.cwd

    if protocol == "HTTPS" do
      remotes = System.get_env("HAL_C2_FAKE_REMOTES")

      World.git!(root, [
        "clone",
        "-q",
        "--mirror",
        bare(@repository),
        Path.join(remotes, "https/acme/shop.git")
      ])

      World.git!(root, ~w(remote set-url origin https://codeberg.org/acme/shop.git))
      World.git!(root, ["config", "url.#{remotes}/https/.insteadOf", "https://codeberg.org/"])
      # The SSH address no longer has the head, so only an HTTPS fetch finds it.
      World.git!(bare(@repository), ~w(update-ref -d refs/pull/42/head))
    else
      World.git!(root, ~w(remote set-url origin git@codeberg.org:acme/shop.git))
    end

    pr = %{
      "number" => 42,
      "title" => "Charge tax at checkout",
      "html_url" => "https://codeberg.org/acme/shop/pulls/42",
      "state" => "open",
      "merged" => false,
      "base" => %{"ref" => "main", "repo" => %{"full_name" => "acme/shop"}},
      "head" => %{
        "ref" => "feature/tax",
        "sha" => context[:forgejo_head_sha] || context.pr_head,
        "repo" => %{"full_name" => "acme/shop"}
      }
    }

    forgejo_api(context, %{
      "/api/v1/repos/acme/shop/pulls/42" => {200, pr},
      "/api/v1/repos/acme/shop" => {200, forgejo_repository(@repository)}
    })
  end

  defp forgejo_pull(number, head, state, merged? \\ false),
    do: %{
      "number" => number,
      "title" => "Change #{number}",
      "html_url" => "https://codeberg.org/acme/shop/pulls/#{number}",
      "state" => state,
      "merged" => merged?,
      "base" => %{"ref" => "main"},
      "head" => %{"ref" => head}
    }

  # "acme/shop" on codeberg.org listing `pulls_of.(state)` 50 to a page, as Forgejo
  # pages `GET /repos/{repo}/pulls`.
  defp forgejo_listing(context, pulls_of) do
    World.git!(context.cwd, ~w(remote set-url origin git@codeberg.org:acme/shop.git))

    forgejo_api(context, %{
      "/api/v1/repos/acme/shop/pulls" => fn conn ->
        query = URI.decode_query(conn.query_string)
        page = String.to_integer(query["page"] || "1")
        {200, query["state"] |> pulls_of.() |> Enum.slice((page - 1) * 50, 50)}
      end
    })
  end

  defp forgejo_listings(context),
    do:
      for(
        r <- FakeHttp.requests(context.forgejo),
        r["path"] == "/api/v1/repos/acme/shop/pulls",
        do: r
      )

  defp assert_follows(context, upstream) do
    assert %{"worktreePath" => path} = context.prepared
    assert World.git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == upstream
    assert World.git!(path, ~w(rev-parse HEAD)) == context.pr_head
    context
  end

  defp mode_of("the local checkout"), do: "local"
  defp mode_of("a new worktree"), do: "worktree"

  @doc """
  Pull request 42's head on the fake GitHub, and `gh pr view` answering for it (by
  number and by URL) with `fields` over the defaults; `gh pr checkout` checks it out
  without forcing, switching to its branch (made from the head when missing) but not
  moving it, as some hosts' CLIs do. Once per scenario, unless `fields` change.
  """
  def answer_view(context, fields \\ %{}) do
    if context[:pr_view] && fields == %{} do
      context
    else
      pr =
        Map.merge(
          %{
            "number" => 42,
            "title" => "Charge tax at checkout",
            "url" => @url,
            "baseRefName" => "main",
            "headRefName" => "feature/tax",
            "state" => "OPEN",
            "isCrossRepository" => false
          },
          fields
        )

      context = push_head(context, pr)
      pr = Map.put_new(pr, "headRefOid", context.pr_head)
      branch = pr["headRefName"]

      context
      |> World.cli_rules([
        %{"args" => ["pr view 42 "], "stdout" => pr},
        %{"args" => ["pr view #{@url} "], "stdout" => pr},
        %{
          "args" => ["pr view 9999 "],
          "stderr" =>
            "GraphQL: Could not resolve to a PullRequest with the number of 9999. (repository.pullRequest)\n",
          "exit" => 1
        },
        %{
          "args" => ["pr checkout 42"],
          "run" =>
            "git fetch -q origin +refs/pull/42/head:refs/remotes/origin/pr/42 && " <>
              "{ git checkout -q #{branch} 2>/dev/null || " <>
              "git checkout -q -b #{branch} refs/remotes/origin/pr/42; } && " <>
              "git merge -q --ff-only refs/remotes/origin/pr/42"
        }
      ])
      |> Map.put(:pr_view, pr)
    end
  end

  # A commit only the pull request has, at `refs/pull/42/head` on the fake GitHub, and
  # on its branch there unless it comes from a fork. The checkout stays on main.
  defp push_head(%{pr_head: _} = context, _pr), do: context

  defp push_head(context, pr) do
    root = context.cwd
    World.git!(root, ~w(checkout -q -b pr-head-source))
    head = World.commit!(root, %{"tax.txt" => "tax\n"}, "Charge tax")
    World.git!(root, ~w(push -q origin HEAD:refs/pull/42/head))

    unless pr["isCrossRepository"],
      do: World.git!(root, ["push", "-q", "origin", "HEAD:refs/heads/#{pr["headRefName"]}"])

    World.git!(root, ~w(checkout -q main))
    World.git!(root, ~w(branch -q -D pr-head-source))
    if not pr["isCrossRepository"], do: World.git!(root, ["fetch", "-q", "origin"])
    Map.put(context, :pr_head, head)
  end

  defp prepare(context, mode, reference \\ "42") do
    {reply, context} =
      World.call(context, "git.preparePullRequestThread", %{
        "cwd" => World.project(context, @repository).root,
        "reference" => reference,
        "mode" => mode
      })

    Map.put(context, :reply, reply)
  end

  defp discovery(context) do
    Mc.ensure(HalC2.PullRequests.Branches)
    Mc.ensure({HalC2.PullRequests.Discovery, interval: nil})
    context
  end

  # `gh pr list --head <branch>`: the branch's latest pull request.
  # `gh pr list --head` gives the branch's pull request, and the repository's open pull
  # requests (the read a sweep shares) have it while it is open.
  defp branch_answer(context, branch, number, state) do
    pull = %{
      "number" => number,
      "url" => "https://github.com/acme/shop/pull/#{number}",
      "state" => state,
      "mergedAt" => nil,
      "closedAt" => nil,
      "headRefName" => branch
    }

    World.cli_rules(context, [
      %{"args" => ["pr list", "--head #{branch}"], "stdout" => [pull]},
      %{
        "repository" => "acme/shop",
        "stdin" => ["PullRequestListOpen"],
        "pulls" => if(state == "OPEN", do: [pull], else: [])
      }
    ])
  end

  # `gh pr list --head` finds nothing for the thread's branch; the repository's open
  # pull requests have `number` from `head_branch`, headed by the worktree's commit.
  defp head_answer(context, number, head_branch) do
    sha = World.git!(context.worktree.path, ~w(rev-parse HEAD))

    context
    |> World.cli_rules([
      %{"args" => ["pr list", "--head #{context.branch}"], "stdout" => []},
      %{
        "repository" => "acme/shop",
        "stdin" => ["PullRequestListOpen"],
        "pulls" => [
          %{
            "number" => number,
            "url" => "https://github.com/acme/shop/pull/#{number}",
            "state" => "OPEN",
            "headRefName" => head_branch,
            "headRefOid" => sha
          }
        ]
      }
    ])
    |> Map.put(:expected_source, "created")
  end

  defp thread(context, title) do
    if (context[:threads] || %{})[title],
      do: context,
      else: World.create_thread(context, title, @repository)
  end

  @doc """
  Links the thread `title`, made when the scenario has none, to pull request `number`,
  as the link dialog does, synced by a `HalC2.PullRequests.Sync` with no timer.
  """
  def link(context, repository, number, title) do
    context = context |> thread(title) |> sync()
    id = World.thread_id(context, title)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.pull-request.link",
        "threadId" => id,
        "host" => "github.com",
        "repository" => repository,
        "number" => number,
        "url" => "https://github.com/#{repository}/pull/#{number}",
        "source" => "manual"
      })

    World.await_row(id, fn row ->
      Enum.any?(
        row["pullRequests"] || [],
        &(&1["repository"] == repository and &1["number"] == number)
      )
    end)

    context
  end

  defp sync(context) do
    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    context = World.cli_rules(context, %{"args" => ["stacks?pull_request="], "stdout" => []})
    if context[:summaries], do: context, else: summaries(context, %{})
  end

  # GitHub's summary of every pull request asked about, as `fields` over an open one.
  defp summaries(context, fields) do
    pr =
      Map.merge(
        %{
          "title" => "Pull request 42",
          "url" => @url,
          "state" => "OPEN",
          "isDraft" => false,
          "headRefName" => "feature/tax",
          "baseRefName" => "main",
          "reviewDecision" => "REVIEW_REQUIRED",
          "updatedAt" => "2026-09-02T00:00:00Z",
          "mergedAt" => nil,
          "author" => %{"login" => "octocat"}
        },
        fields
      )

    context
    |> World.cli_rules(%{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestSummaries"],
      "stdout" => %{"data" => Map.new(0..3, &{"s#{&1}", %{"pullRequest" => pr}})}
    })
    |> Map.put(:summaries, pr)
  end

  defp summary_reads(context),
    do:
      context
      |> World.cli_calls("graphql")
      |> Enum.count(&(&1["stdin"] =~ "PullRequestSummaries"))

  defp await_link(context, title, number, fun) do
    row =
      World.await_row(World.thread_id(context, title), fn row ->
        Enum.any?(row["pullRequests"] || [], &(&1["number"] == number and fun.(&1)))
      end)

    Enum.find(row["pullRequests"], &(&1["number"] == number and fun.(&1)))
  end
end
