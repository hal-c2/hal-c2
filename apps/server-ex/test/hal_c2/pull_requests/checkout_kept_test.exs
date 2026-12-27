defmodule HalC2.PullRequests.CheckoutKeptTest do
  @moduledoc """
  `HalC2.PullRequests.Checkout` keeps what a checkout already holds and opens only the
  pull request it was pointed at: an existing local branch is never reset onto the
  head, an Azure DevOps pull request is matched to its repository by name as Azure
  spells it, a link is bound to the repository it names, and a reused worktree is said
  to be on the head only when that head was fetched just now. `az` and `gh` are the
  fake CLI (`test/support/fake_gh.py`).
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Checkout
  alias HalC2.SourceControl.AzureDefaultBranch

  @moduletag :tmp_dir
  @fake Path.expand("../../support/fake_gh.py", __DIR__)
  @ssh "git@ssh.dev.azure.com:v3/acme/shop/web"
  @web "https://dev.azure.com/acme/shop/_git/web"

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.ln_s!(@fake, Path.join(bin, "az"))

    previous =
      for key <- [:home, :gh_command, :az_command, :glab_command],
          into: %{},
          do: {key, Application.get_env(:hal_c2, key)}

    env = for name <- ~w(FAKE_GH_RULES FAKE_GH_LOG), into: %{}, do: {name, System.get_env(name)}

    on_exit(fn ->
      for {key, value} <- previous do
        if value,
          do: Application.put_env(:hal_c2, key, value),
          else: Application.delete_env(:hal_c2, key)
      end

      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :gh_command, @fake)
    Application.put_env(:hal_c2, :az_command, Path.join(bin, "az"))
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "calls.log"))
    rules!(dir, [])

    # A bare repository with `main` and the pull request's head on `feature`, cloned.
    origin = Path.join(dir, "origin.git")
    seed = Path.join(dir, "seed")
    git!(dir, ["init", "-q", "--bare", "-b", "main", origin])
    git!(dir, ["init", "-q", "-b", "main", seed])
    commit!(seed, "a.txt", "a\n")
    git!(seed, ~w(checkout -q -b feature))
    head = commit!(seed, "feature.txt", "f\n")
    git!(seed, ["push", "-q", origin, "main", "feature"])
    work = Path.join(dir, "work")
    git!(dir, ["clone", "-q", origin, work])

    %{dir: dir, origin: origin, seed: seed, work: work, head: head}
  end

  # --- an existing local branch ------------------------------------------------------------

  test "a worktree for a pull request whose branch is already here keeps its commits",
       %{dir: dir, work: work, head: head} do
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => gh_pr(head)}])

    # The user's own branch of that name, behind the head and with a commit of its own.
    git!(work, ~w(branch -q feature origin/main))
    git!(work, ~w(checkout -q feature))
    mine = commit!(work, "mine.txt", "unpushed\n")
    git!(work, ~w(checkout -q main))

    assert {:ok, %{"branch" => "feature", "worktreePath" => path, "isOnPullRequestHead" => false}} =
             prepare(work, "5", "worktree")

    assert rev!(work, "refs/heads/feature") == mine
    assert rev!(path, "HEAD") == mine
  end

  test "a worktree for a pull request whose branch is here and behind moves it onto the head",
       %{dir: dir, work: work, head: head} do
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => gh_pr(head)}])
    git!(work, ~w(branch -q feature origin/main))

    assert {:ok, %{"worktreePath" => path, "isOnPullRequestHead" => true}} =
             prepare(work, "5", "worktree")

    assert rev!(path, "HEAD") == head
  end

  test "a branch says which pull request was checked out onto it, and no other",
       %{dir: dir, work: work, head: head} do
    pr = gh_pr(head)
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => pr}])
    refute Checkout.checked_out?(work, "feature", pr["url"])

    assert {:ok, %{"branch" => "feature", "worktreePath" => path}} =
             prepare(work, "5", "worktree")

    # From the project folder and from the worktree alike.
    for cwd <- [work, path], do: assert(Checkout.checked_out?(cwd, "feature", pr["url"]))
    refute Checkout.checked_out?(work, "feature", pr["url"] <> "0")
    refute Checkout.checked_out?(work, "main", pr["url"])

    # It goes with the branch: one made again under the name was not checked out.
    git!(work, ["worktree", "remove", "--force", path])
    git!(work, ~w(branch -q -D feature))
    git!(work, ~w(branch -q feature origin/main))
    refute Checkout.checked_out?(work, "feature", pr["url"])
  end

  test "a pull request that could not be checked out is not said to be", %{dir: dir, work: work} do
    rules!(dir, [%{"args" => ["pr view 5"], "stderr" => "not found", "exit" => 1}])
    assert {:error, _} = prepare(work, "5", "worktree")
    assert {_, 1} = System.cmd("git", ~w(config --get-regexp hal-c2-pull-request), cd: work)
  end

  test "a fork's branch keeps the plain letters of its accented name",
       %{dir: dir, origin: origin, seed: seed, work: work, head: head} do
    git!(seed, ["push", "-q", origin, "feature:refs/pull/5/head"])

    fork =
      Map.merge(gh_pr(head), %{"headRefName" => "fix/Añadir-café", "isCrossRepository" => true})

    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => fork}])

    assert {:ok, %{"branch" => "hal-c2/pr-5/fix/anadir-cafe", "worktreePath" => path}} =
             prepare(work, "5", "worktree")

    assert rev!(path, "HEAD") == head
  end

  test "a worktree for a pull request whose branch follows another upstream is not reset onto it",
       %{dir: dir, origin: origin, seed: seed, work: work, head: head} do
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => gh_pr(head)}])

    # The user's "feature" follows "origin/topic", holds just what that has, and is off
    # the head's line: that upstream says nothing of the pull request's branch.
    git!(seed, ~w(checkout -q -b topic main))
    topic = commit!(seed, "topic.txt", "t\n")
    git!(seed, ["push", "-q", origin, "topic"])
    git!(work, ~w(fetch -q origin))
    git!(work, ~w(branch -q --track feature origin/topic))

    assert {:ok, %{"branch" => "feature", "worktreePath" => path, "isOnPullRequestHead" => false}} =
             prepare(work, "5", "worktree")

    assert rev!(work, "refs/heads/feature") == topic
    assert rev!(path, "HEAD") == topic
  end

  test "Azure DevOps checks out in place without resetting a branch that has commits of its own",
       %{dir: dir, work: work, head: head} do
    azure!(dir, work, az_pr(head))
    git!(work, ~w(branch -q feature origin/main))
    git!(work, ~w(checkout -q feature))
    mine = commit!(work, "mine.txt", "unpushed\n")
    git!(work, ~w(checkout -q main))

    assert {:ok, %{"branch" => "feature", "isOnPullRequestHead" => false}} =
             prepare(work, "42", "local")

    assert rev!(work, "HEAD") == mine
  end

  test "Azure DevOps fetches the head branch, not a tag of the same name",
       %{dir: dir, origin: origin, seed: seed, work: work, head: head} do
    # Off the head's line, so a later fast-forward onto the head cannot hide it.
    git!(seed, ~w(checkout -q --detach main))
    commit!(seed, "tagged.txt", "t\n")
    git!(seed, ["tag", "feature"])
    git!(seed, ["push", "-q", origin, "refs/tags/feature"])
    azure!(dir, work, az_pr(head))

    assert {:ok, %{"branch" => "feature", "isOnPullRequestHead" => true}} =
             prepare(work, "42", "local")

    assert rev!(work, "HEAD") == head
  end

  # --- what a refusal names ----------------------------------------------------------------

  test "a refused checkout of a GitLab merge request names it with !", %{dir: dir, work: work} do
    glab = Path.join([dir, "bin", "glab"])
    File.ln_s!(@fake, glab)
    Application.put_env(:hal_c2, :glab_command, glab)
    git!(work, ~w(remote set-url origin https://gitlab.com/acme/shop.git))

    mr = %{
      "iid" => 12,
      "title" => "Feature",
      "web_url" => "https://gitlab.com/acme/shop/-/merge_requests/12",
      "source_branch" => "feature",
      "target_branch" => "main",
      "state" => "opened"
    }

    rules!(dir, [%{"cmd" => "glab", "args" => ["mr view 12"], "stdout" => mr}])
    File.write!(Path.join(work, "a.txt"), "edited\n")

    assert {:error, %{"detail" => detail}} = prepare(work, "12", "local")
    assert detail =~ "before checking out pull request !12 here"
  end

  # --- which repository ------------------------------------------------------------------

  test "an Azure DevOps repository named with .git is not the one named without",
       %{dir: dir, work: work, head: head} do
    azure!(dir, work, az_pr(head), "#{@web}.git")

    assert {:error, %{"detail" => detail}} = prepare(work, "42", "local")
    assert detail == "Pull request 42 of acme is in shop/web, not shop/web.git."
  end

  test "a mistyped Azure DevOps pull request number is simply not found",
       %{dir: dir, work: work, head: head} do
    azure!(dir, work, az_pr(head))

    rules!(dir, [
      %{
        "cmd" => "az",
        "args" => ["repos pr show --id 43"],
        "stderr" => "ERROR: TF401180: The requested pull request was not found.\n",
        "exit" => 1
      }
    ])

    assert {:error, %{"detail" => detail}} = prepare(work, "43", "local")
    assert detail == "Pull request not found. Check the PR number or URL and try again."
  end

  test "an Azure DevOps repository with a space is the same over SSH and the web",
       %{dir: dir, work: work, head: head} do
    pr =
      az_pr(head)
      |> put_in(["repository", "webUrl"], "https://dev.azure.com/acme/shop/_git/My%20Repo")
      |> put_in(["repository", "name"], "My Repo")

    azure!(dir, work, pr, "git@ssh.dev.azure.com:v3/acme/shop/My Repo")

    assert {:ok, %{"isOnPullRequestHead" => true}} = prepare(work, "42", "local")
    assert rev!(work, "HEAD") == head
  end

  test "an Azure DevOps link to another repository does not open this one's pull request",
       %{dir: dir, work: work, head: head} do
    # Over HTTPS, so the link's host is the checkout's without asking ssh.
    azure!(dir, work, az_pr(head), @web)
    link = "https://dev.azure.com/acme/shop/_git/other/pullrequest/42"

    assert {:error, %{"detail" => detail}} =
             Checkout.resolve(%{"cwd" => work, "reference" => link})

    assert detail =~ "not in the repository the link names"
    assert {:error, _} = prepare(work, link, "worktree")
    assert {:ok, _} = Checkout.resolve(%{"cwd" => work, "reference" => "#{@web}/pullrequest/42"})
  end

  # --- a fork's branch name --------------------------------------------------------------

  # Upstream #35768: a worktree could not be made while a local branch had the prefix's name.
  test "a fork's branch gets a name no branch here is in the way of, the same one again",
       %{dir: dir, origin: origin, seed: seed, work: work, head: head} do
    git!(seed, ["push", "-q", origin, "feature:refs/pull/5/head"])

    fork =
      Map.merge(gh_pr(head), %{"headRefName" => "fix/feature", "isCrossRepository" => true})

    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => fork}])

    for {taken, name} <- [
          {"hal-c2/pr-5", "hal-c2-pr-5/fix/feature"},
          {"hal-c2-pr-5", "hal-c2-pr-5-fix-feature"},
          {"hal-c2-pr-5-fix-feature/mine", "hal-c2-pr-5-fix-feature-2"}
        ] do
      git!(work, ["branch", "-q", taken, "origin/main"])

      assert {:ok, %{"branch" => ^name, "worktreePath" => path, "isOnPullRequestHead" => true}} =
               prepare(work, "5", "worktree")

      assert {:ok, %{"branch" => ^name, "worktreePath" => ^path}} = prepare(work, "5", "worktree")
      assert rev!(path, "HEAD") == head
      assert rev!(work, "refs/heads/#{taken}") == rev!(work, "origin/main")
      git!(work, ["worktree", "remove", "--force", path])
      git!(work, ["branch", "-q", "-D", name])
    end
  end

  # --- a remote's fetch rules -------------------------------------------------------------

  # Upstream #27853: git sets no upstream that the remote's fetch rules leave out.
  test "a branch the remote's fetch rules leave out is followed, and is the one rule added",
       %{dir: dir, work: work, head: head} do
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => gh_pr(head)}])
    main = "+refs/heads/main:refs/remotes/origin/main"
    release = "+refs/heads/release/*:refs/remotes/origin/release/*"
    git!(work, ["config", "remote.origin.fetch", main])
    git!(work, ["config", "--add", "remote.origin.fetch", release])

    assert {:ok, %{"branch" => "feature", "worktreePath" => path}} =
             prepare(work, "5", "worktree")

    assert git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == "origin/feature\n"
    followed = "#{main}\n#{release}\n+refs/heads/feature:refs/remotes/origin/feature\n"
    assert git!(work, ~w(config --get-all remote.origin.fetch)) == followed

    assert {:ok, %{"worktreePath" => ^path}} = prepare(work, "5", "worktree")
    assert git!(work, ~w(config --get-all remote.origin.fetch)) == followed
  end

  test "a branch the remote's fetch rules keep out is checked out without a rule for it",
       %{dir: dir, origin: origin, seed: seed, work: work, head: head} do
    git!(seed, ["push", "-q", origin, "feature:refs/pull/5/head"])
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => gh_pr(head)}])
    git!(work, ["config", "--add", "remote.origin.fetch", "^refs/heads/feat*"])
    rules = git!(work, ~w(config --get-all remote.origin.fetch))

    assert {:ok, %{"worktreePath" => path}} = prepare(work, "5", "worktree")
    assert rev!(path, "HEAD") == head
    assert git!(work, ~w(config --get-all remote.origin.fetch)) == rules
  end

  # --- another repository on the checkout's host ----------------------------------------------

  # Upstream #25052: a link was looked up by its number in the checkout's repository.
  for mode <- ["local", "worktree"] do
    test "a link to another repository is opened from there (#{mode}), apart from a branch here of its name",
         %{dir: dir, work: work, head: head} do
      theirs = other!(dir, work)
      git!(work, ~w(branch -q --no-track feature origin/feature))
      if unquote(mode) == "local", do: git!(work, ~w(branch -q -D feature))
      link = "https://github.com/acme/other/pull/5"
      pr = %{gh_pr(theirs) | "url" => link}
      shop = gh_repo("acme/shop")

      rules!(dir, [
        %{"args" => ["pr view #{link}"], "stdout" => pr},
        %{"args" => ["repo view", "acme/shop"], "stdout" => shop}
      ])

      name = if unquote(mode) == "local", do: "feature", else: "hal-c2/pr-5/feature"
      assert {:ok, %{"branch" => ^name} = prepared} = prepare(work, link, unquote(mode))
      path = prepared["worktreePath"] || work
      assert rev!(path, "HEAD") == theirs
      assert git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == "acme/feature\n"
      assert git!(work, ~w(config remote.acme.url)) == "https://sam@github.com/acme/other.git\n"
      if unquote(mode) == "worktree", do: assert(rev!(work, "refs/heads/feature") == head)
    end
  end

  test "a link naming the checkout's repository by its new name is the checkout's",
       %{dir: dir, work: work, head: head} do
    other!(dir, work)
    link = "https://github.com/acme/renamed/pull/5"

    rules!(dir, [
      %{"args" => ["pr view #{link}"], "stdout" => %{gh_pr(head) | "url" => link}},
      %{"args" => ["repo view", "acme/shop"], "stdout" => gh_repo("Acme/Renamed")}
    ])

    assert {:ok, %{"branch" => "feature", "worktreePath" => path}} =
             prepare(work, link, "worktree")

    assert git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == "origin/feature\n"
    assert git!(work, ~w(remote)) == "origin\n"
  end

  # --- a reused worktree -----------------------------------------------------------------

  test "a worktree already on an Azure DevOps branch is not reused once the pull request closed",
       %{dir: dir, work: work, head: head} do
    azure!(dir, work, az_pr(head))
    assert {:ok, %{"isOnPullRequestHead" => true}} = prepare(work, "42", "worktree")

    rules!(dir, [
      %{"cmd" => "az", "args" => ["repos pr show"], "stdout" => az_pr(head, "abandoned")}
    ])

    assert {:error, %{"detail" => detail}} = prepare(work, "42", "worktree")
    assert detail =~ "not an open branch of this repository"
  end

  test "a reused worktree whose head branch could not be fetched is not said to be on the head",
       %{dir: dir, origin: origin, work: work, head: head} do
    azure!(dir, work, az_pr(head))
    assert {:ok, %{"worktreePath" => path}} = prepare(work, "42", "worktree")

    git!(origin, ~w(update-ref -d refs/heads/feature))

    assert {:ok, %{"worktreePath" => ^path, "isOnPullRequestHead" => false}} =
             prepare(work, "42", "worktree")
  end

  # --- the default branch ------------------------------------------------------------------

  test "the default branch is asked of the remote's organization, and not waited on past the wait",
       %{dir: dir, work: work} do
    rules!(dir, [
      %{
        "cmd" => "az",
        "args" => ["repos show", "--organization=https://dev.azure.com/acme", "--repository=slow"],
        "sleep" => 5,
        "stdout" => %{"defaultBranch" => "refs/heads/trunk"}
      },
      %{
        "cmd" => "az",
        "args" => ["repos show", "--organization=https://dev.azure.com/acme", "--project=shop"],
        "stdout" => %{"defaultBranch" => "refs/heads/trunk"}
      }
    ])

    started = System.monotonic_time(:millisecond)

    assert AzureDefaultBranch.lookup(work, "https://dev.azure.com/acme/shop/_git/slow", 200) ==
             nil

    assert System.monotonic_time(:millisecond) - started < 2_000

    assert AzureDefaultBranch.lookup(work, "git@ssh.dev.azure.com:v3/acme/shop/fast", 5_000) ==
             "trunk"
  end

  test "a default branch already asked is answered without waiting at all",
       %{dir: dir, work: work} do
    rules!(dir, [
      %{
        "cmd" => "az",
        "args" => ["repos show", "--repository=held"],
        "stdout" => %{"defaultBranch" => "refs/heads/trunk"}
      }
    ])

    remote = "https://dev.azure.com/acme/shop/_git/held"
    assert AzureDefaultBranch.lookup(work, remote, 5_000) == "trunk"
    assert AzureDefaultBranch.lookup(work, remote, 0) == "trunk"
  end

  test "branch status does not wait out a slow host for the default branch",
       %{dir: dir, origin: origin, work: work} do
    rules!(dir, [
      %{
        "cmd" => "az",
        "args" => ["repos show", "--repository=slower"],
        "sleep" => 8,
        "stdout" => %{"defaultBranch" => "refs/heads/trunk"}
      }
    ])

    remote = "https://dev.azure.com/acme/shop/_git/slower"
    git!(work, ["remote", "set-url", "origin", remote])
    git!(work, ["config", "url.#{origin}.insteadOf", remote])
    git!(work, ~w(symbolic-ref --delete refs/remotes/origin/HEAD))
    started = System.monotonic_time(:millisecond)

    assert %{} = HalC2.Vcs.remote_status(work)
    assert System.monotonic_time(:millisecond) - started < 5_000
  end

  test "a worktree is not restored from a default branch the checkout has not fetched",
       %{dir: dir, work: work} do
    rules!(dir, [
      %{
        "cmd" => "az",
        "args" => ["repos show"],
        "stdout" => %{"defaultBranch" => "refs/heads/trunk"}
      }
    ])

    git!(work, ["remote", "set-url", "origin", "https://dev.azure.com/acme/shop/_git/restored"])
    git!(work, ~w(symbolic-ref --delete refs/remotes/origin/HEAD))
    git!(work, ~w(checkout -q --detach))
    path = Path.join(dir, "restored")

    assert {:ok, %{"worktree" => %{"path" => ^path}}} =
             HalC2.Vcs.restore_worktree(work, "gone", path)

    assert rev!(path, "HEAD") == rev!(work, "HEAD")
  end

  # --- helpers ---------------------------------------------------------------------------

  defp prepare(cwd, reference, mode),
    do: Checkout.prepare(%{"cwd" => cwd, "reference" => reference, "mode" => mode})

  defp gh_pr(head),
    do: %{
      "number" => 5,
      "title" => "Feature",
      "url" => "https://github.com/acme/widgets/pull/5",
      "baseRefName" => "main",
      "headRefName" => "feature",
      "state" => "OPEN",
      "isCrossRepository" => false,
      "headRefOid" => head
    }

  defp az_pr(head, status \\ "active"),
    do: %{
      "pullRequestId" => 42,
      "title" => "Feature",
      "status" => status,
      "sourceRefName" => "refs/heads/feature",
      "targetRefName" => "refs/heads/main",
      "creationDate" => "2026-07-01T09:00:00Z",
      "lastMergeSourceCommit" => %{"commitId" => head},
      "repository" => %{"name" => "web", "webUrl" => @web, "project" => %{"name" => "shop"}}
    }

  # The checkout's remote is on Azure DevOps (`remote`, as configured) and reaches the
  # bare repository through `insteadOf`; `az repos pr show` answers `pr`.
  defp azure!(dir, work, pr, remote \\ @ssh) do
    origin = Path.join(dir, "origin.git")
    git!(work, ["remote", "set-url", "origin", remote])
    git!(work, ["config", "url.#{origin}.insteadOf", remote])
    rules!(dir, [%{"cmd" => "az", "args" => ["repos pr show"], "stdout" => pr}])
  end

  # The checkout is acme/shop on GitHub, over HTTPS with a password in the remote, and
  # acme/other is there beside it with a `feature` of its own, whose commit is answered.
  defp other!(dir, work) do
    origin = Path.join(dir, "origin.git")
    shop = "https://sam:not-a-secret@github.com/acme/shop.git"
    git!(work, ["remote", "set-url", "origin", shop])
    git!(work, ["config", "url.#{origin}.insteadOf", shop])

    bare = Path.join(dir, "other.git")
    seed = Path.join(dir, "other")
    git!(dir, ["init", "-q", "--bare", bare])
    git!(dir, ["init", "-q", "-b", "feature", seed])
    head = commit!(seed, "other.txt", "o\n")
    git!(seed, ["push", "-q", bare, "feature", "feature:refs/pull/5/head"])
    git!(work, ["config", "url.#{bare}.insteadOf", "https://sam@github.com/acme/other.git"])
    # Any other address is nowhere, never the real host.
    for prefix <- ["https://", "git@"],
        do: git!(work, ["config", "--add", "url.#{dir}/nowhere/.insteadOf", prefix])

    head
  end

  defp gh_repo(name),
    do: %{
      "nameWithOwner" => name,
      "url" => "https://github.com/#{name}",
      "sshUrl" => "git@github.com:#{name}.git"
    }

  defp rules!(dir, rules) do
    path = Path.join(dir, "rules.json")
    existing = if File.exists?(path), do: path |> File.read!() |> JSON.decode!(), else: []
    File.write!(path, JSON.encode!(rules ++ existing))
  end

  defp commit!(dir, file, text) do
    File.write!(Path.join(dir, file), text)
    git!(dir, ["add", file])
    git!(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m) ++ [file])
    rev!(dir, "HEAD")
  end

  defp rev!(dir, rev), do: dir |> git!(["rev-parse", rev]) |> String.trim()

  # Without this machine's global git settings, which CI does not have.
  defp git!(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
    {out, 0} = System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)
    out
  end

  test "a checkout names the pull request only to the thread it was made for", %{tmp_dir: dir} do
    repo = Path.join(dir, "started")
    {_, 0} = System.cmd("git", ["init", "-q", repo])
    url = "https://github.com/acme/shop/pull/42"
    config = fn key, value -> {_, 0} = System.cmd("git", ["-C", repo, "config", key, value]) end
    config.("branch.feature/tax.hal-c2-pull-request", url)
    assert HalC2.PullRequests.Checkout.started_for(repo, "feature/tax", "t1") == nil

    config.("branch.feature/tax.hal-c2-pull-request-thread", "t1")
    assert HalC2.PullRequests.Checkout.started_for(repo, "feature/tax", "t1") == url
    assert HalC2.PullRequests.Checkout.started_for(repo, "feature/tax", "t2") == nil
  end
end
