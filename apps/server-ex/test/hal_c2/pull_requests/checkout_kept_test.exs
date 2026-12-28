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
  alias HalC2.Test.FakeHttp
  alias HalC2.Vcs.CheckoutLock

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

  # Git keeps branches as files: `fix` and `fix/tax` cannot both be here.
  for mode <- ["local", "worktree"],
      {mine, head_ref} <- [{"fix", "fix/tax"}, {"fix/tax", "fix"}] do
    test "a pull request's #{head_ref} is opened beside a branch #{mine} here (#{mode})",
         %{dir: dir, origin: origin, seed: seed, work: work, head: head} do
      git!(seed, ["push", "-q", origin, "feature:refs/pull/5/head"])
      git!(seed, ["push", "-q", origin, "feature:refs/heads/#{unquote(head_ref)}"])
      pr = %{gh_pr(head) | "headRefName" => unquote(head_ref)}
      rules!(dir, [%{"args" => ["pr view 5"], "stdout" => pr}])
      git!(work, ["branch", "-q", "--no-track", unquote(mine), "origin/main"])
      name = "hal-c2/pr-5/#{unquote(head_ref)}"

      for _again <- 1..2 do
        assert {:ok, %{"branch" => ^name, "isOnPullRequestHead" => true} = prepared} =
                 prepare(work, "5", unquote(mode))

        assert rev!(prepared["worktreePath"] || work, "HEAD") == head
      end

      assert rev!(work, "refs/heads/#{unquote(mine)}") == rev!(work, "origin/main")
    end
  end

  test "Azure DevOps opens a pull request beside a branch on its branch's path",
       %{dir: dir, work: work, head: head} do
    azure!(dir, work, az_pr(head))
    git!(work, ~w(branch -q --no-track feature/mine origin/main))

    assert {:ok, %{"branch" => "hal-c2/pr-42/feature", "isOnPullRequestHead" => true}} =
             prepare(work, "42", "local")

    assert rev!(work, "HEAD") == head
  end

  # --- two at once, and a branch made meanwhile ----------------------------------------------

  # Both heads are named `feature`, and no branch here is: whoever picks it has to have made
  # and recorded it before the other looks, from another worktree of the repository too.
  test "two pull requests opened at once onto one absent name are each put on their own head",
       %{dir: dir, work: work, head: head} do
    start_supervised!(CheckoutLock)
    theirs = other!(dir, work)
    link = other_pr!(dir, theirs)
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => gh_pr(head)}])
    beside = Path.join(dir, "beside")
    git!(work, ["worktree", "add", "-q", "--detach", beside])
    release = held_fetch!(dir, work)

    first = Task.async(fn -> prepare(work, "5", "worktree") end)
    release.(:entered)

    # The second is let go as far as it gets: to its turn in the queue, or all the way.
    test = self()

    second =
      Task.async(fn ->
        me = self()
        id = "queued-#{inspect(me)}"

        :ok =
          :telemetry.attach(
            id,
            CheckoutLock.event(),
            fn _, _, step, _ -> if step.pid == me, do: send(test, {:second, step.event}) end,
            nil
          )

        result = prepare(beside, link, "worktree")
        :telemetry.detach(id)
        send(test, {:second, :done})
        result
      end)

    receive do: ({:second, step} when step in [:queued, :done] -> :ok)
    release.(:go)

    assert {:ok, %{"branch" => "feature", "isOnPullRequestHead" => true} = mine} =
             Task.await(first, :infinity)

    assert {:ok, %{"branch" => "hal-c2/pr-5/feature", "isOnPullRequestHead" => true} = other} =
             Task.await(second, :infinity)

    assert rev!(mine["worktreePath"], "HEAD") == head
    assert rev!(other["worktreePath"], "HEAD") == theirs
    assert Checkout.checked_out?(work, "feature", gh_pr(head)["url"])
    assert Checkout.checked_out?(work, "hal-c2/pr-5/feature", link)
  end

  # The user's own git takes no turn: here it makes the branch while the head is fetched.
  test "a branch made while the pull request is fetched keeps its commits",
       %{dir: dir, origin: origin, seed: seed, work: work, head: head} do
    git!(seed, ["push", "-q", origin, "feature:refs/pull/5/head"])
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => gh_pr(head)}])
    git!(work, ~w(checkout -q -b mine))
    mine = commit!(work, "mine.txt", "unpushed\n")
    git!(work, ~w(checkout -q main))
    release = held_fetch!(dir, work)

    prepared = Task.async(fn -> prepare(work, "5", "worktree") end)
    release.(:entered)
    git!(work, ~w(branch -q --no-track feature mine))
    release.(:go)

    assert {:error, %{"detail" => _}} = Task.await(prepared, :infinity)
    assert rev!(work, "refs/heads/feature") == mine

    # Asked again, it is a branch that was here: its worktree, and not said to be the head.
    assert {:ok, %{"worktreePath" => path, "isOnPullRequestHead" => false}} =
             prepare(work, "5", "worktree")

    assert rev!(path, "HEAD") == mine
  end

  test "a new branch past the pull request's head is not said to be on it",
       %{dir: dir, origin: origin, seed: seed, work: work, head: head} do
    # The host's own ref still names the head, and the branch has moved on.
    git!(seed, ["push", "-q", origin, "feature:refs/pull/5/head"])
    later = commit!(seed, "later.txt", "l\n")
    git!(seed, ["push", "-q", origin, "feature"])
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => gh_pr(head)}])

    assert {:ok, %{"worktreePath" => path, "isOnPullRequestHead" => false}} =
             prepare(work, "5", "worktree")

    assert rev!(path, "HEAD") == later
  end

  # --- a remote's fetch rules -------------------------------------------------------------

  # Upstream #27853: git sets no upstream that the remote's fetch rules leave out.
  test "a branch the remote's fetch rules leave out is followed, and is the one rule added",
       %{dir: dir, origin: origin, work: work, head: head} do
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => gh_pr(head)}])
    main = "+refs/heads/main:refs/remotes/origin/main"
    release = "+refs/heads/release/*:refs/remotes/origin/release/*"
    git!(work, ["config", "remote.origin.fetch", main])
    git!(work, ["config", "--add", "remote.origin.fetch", release])

    assert {:ok, %{"branch" => "feature", "worktreePath" => path}} =
             prepare(work, "5", "worktree")

    assert git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == "origin/feature\n"
    followed = "#{main}\n#{release}\n+refs/h*eads/feature:refs/remotes/origin/feat*ure\n"
    assert git!(work, ~w(config --get-all remote.origin.fetch)) == followed

    assert {:ok, %{"worktreePath" => ^path}} = prepare(work, "5", "worktree")
    assert git!(work, ~w(config --get-all remote.origin.fetch)) == followed

    # Other branches stay out, and the remote is still fetched once the branch is gone from it.
    git!(origin, ~w(branch feature-2 feature))
    git!(origin, ~w(branch -D feature))
    git!(work, ~w(fetch --prune origin))
    remote = git!(work, ["for-each-ref", "--format=%(refname)", "refs/remotes/origin"])
    assert remote == "refs/remotes/origin/HEAD\nrefs/remotes/origin/main\n"
  end

  # CodeRabbit on #4256: git rewrites a rule on a rename only where its target is spelled
  # `refs/remotes/<remote>/`.
  test "the rule added for a branch goes along when the remote is renamed",
       %{dir: dir, work: work, head: head} do
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => gh_pr(head)}])
    git!(work, ~w(config remote.origin.fetch +refs/heads/main:refs/remotes/origin/main))
    assert {:ok, %{"worktreePath" => path}} = prepare(work, "5", "worktree")

    git!(work, ~w(remote rename origin upstream))
    git!(work, ~w(fetch -q --prune upstream))
    assert git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == "upstream/feature\n"
    assert rev!(path, "@{upstream}") == head
  end

  # CodeRabbit on #4256: `*` stood inside the `refs/` of the target, so a branch named to
  # fill it out moved any ref of the clone, the user's own branches among them.
  test "the rule added for a branch fetches no other, and moves no ref of the user's",
       %{dir: dir, origin: origin, work: work, head: head} do
    git!(origin, ~w(branch fix-1 feature))

    rules!(dir, [
      %{"args" => ["pr view 5"], "stdout" => %{gh_pr(head) | "headRefName" => "fix-1"}}
    ])

    git!(work, ~w(config remote.origin.fetch +refs/heads/main:refs/remotes/origin/main))
    git!(work, ~w(update-ref -d refs/remotes/origin/feature))
    assert {:ok, %{"branch" => "fix-1"}} = prepare(work, "5", "worktree")

    # Spelled around the branch, as the target `r*efs` took it for `refs/heads/x/refs/…`, and
    # as the rule's own `h*eads` does.
    others = ~w(fix-2-1 fix/a-1 fixefs/heads/x/r-1 x/heads/fix-1)
    for other <- others, do: git!(origin, ["branch", other, "main"])
    heads = git!(work, ~w(for-each-ref refs/heads))
    git!(origin, ~w(branch -f fix-1 main))
    git!(work, ~w(fetch -q origin))

    fetched = git!(work, ["for-each-ref", "--format=%(refname)", "refs/remotes"])

    assert String.split(fetched) -- ["refs/remotes/origin/fixeads/x/h-1"] ==
             for(name <- ~w(HEAD fix-1 main), do: "refs/remotes/origin/#{name}")

    assert rev!(work, "refs/remotes/origin/fix-1") == rev!(work, "origin/main")
    assert git!(work, ~w(for-each-ref refs/heads)) == heads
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

  # The branch here of the head's name is checked out in a worktree of its own.
  test "a link to another repository is not opened in the worktree of a branch here of its name",
       %{dir: dir, work: work, head: head} do
    theirs = other!(dir, work)
    mine = Path.join(dir, "mine")
    git!(work, ["worktree", "add", "-q", "--no-track", "-b", "feature", mine, "origin/feature"])
    link = other_pr!(dir, theirs)

    assert {:ok, %{"branch" => "hal-c2/pr-5/feature", "worktreePath" => path} = prepared} =
             prepare(work, link, "worktree")

    assert prepared["isOnPullRequestHead"]
    assert path != mine
    assert git!(path, ~w(branch --show-current)) == "hal-c2/pr-5/feature\n"
    assert rev!(path, "HEAD") == theirs
    assert rev!(mine, "HEAD") == head
    assert Checkout.checked_out?(work, "hal-c2/pr-5/feature", link)
  end

  test "a link to another repository leaves a branch here of its name to this one, in place",
       %{dir: dir, work: work, head: head} do
    other!(dir, work)
    git!(work, ~w(branch -q --track feature origin/feature))
    # Its head descends from the branch here: nothing in the history tells them apart.
    git!(work, ~w(checkout -q --detach feature))
    theirs = commit!(work, "theirs.txt", "t\n")
    bare = Path.join(dir, "other.git")
    git!(work, ["push", "-q", "-f", bare, "HEAD:refs/heads/feature", "HEAD:refs/pull/5/head"])
    git!(work, ~w(checkout -q main))
    link = other_pr!(dir, theirs)

    for _again <- 1..2 do
      assert {:ok, %{"branch" => "hal-c2/pr-5/feature", "isOnPullRequestHead" => true}} =
               prepare(work, link, "local")

      assert git!(work, ~w(branch --show-current)) == "hal-c2/pr-5/feature\n"
      assert rev!(work, "HEAD") == theirs
      assert git!(work, ~w(rev-parse --abbrev-ref @{upstream})) == "acme/feature\n"
    end

    assert rev!(work, "refs/heads/feature") == head
    assert git!(work, ~w(rev-parse --abbrev-ref feature@{upstream})) == "origin/feature\n"
    refute Checkout.checked_out?(work, "feature", link)
  end

  test "a Forgejo link to another repository leaves a branch here named after its number alone",
       %{dir: dir, work: work} do
    theirs = other!(dir, work)
    origin = Path.join(dir, "origin.git")
    # Real addresses, which git is sent elsewhere for (`other!/2`).
    git!(work, ~w(remote set-url origin https://codeberg.org/acme/shop.git))

    git!(work, [
      "config",
      "--add",
      "url.#{origin}.insteadOf",
      "https://codeberg.org/acme/shop.git"
    ])

    git!(work, [
      "config",
      "--add",
      "url.#{Path.join(dir, "other.git")}.insteadOf",
      "https://codeberg.org/acme/other.git"
    ])

    git!(work, ~w(checkout -q -b pulls/5))
    mine = commit!(work, "mine.txt", "unpushed\n")
    git!(work, ~w(checkout -q main))
    link = "https://codeberg.org/acme/other/pulls/5"
    repo = %{"full_name" => "acme/other", "owner" => %{"login" => "acme"}}

    {base, _} =
      FakeHttp.start(%{
        "/api/v1/user" => {200, %{"login" => "octo"}},
        "/api/v1/repos/acme/shop" => {200, %{"full_name" => "acme/shop"}},
        "/api/v1/repos/acme/other/pulls/5" =>
          {200,
           %{
             "number" => 5,
             "title" => "Tax",
             "url" => link,
             "html_url" => link,
             "state" => "open",
             "merged" => false,
             "head" => %{"ref" => "feature", "sha" => theirs, "repo" => repo},
             "base" => %{"ref" => "main", "repo" => repo},
             "user" => %{"login" => "acme"}
           }}
      })

    keys = Path.join(dir, "keys.json")
    login = %{"type" => "Application", "token" => "not-a-secret"}
    File.write!(keys, JSON.encode!(%{"hosts" => %{"codeberg.org" => login}, "aliases" => %{}}))
    fj = Path.join([dir, "bin", "fj"])
    File.ln_s!(@fake, fj)
    put_app(:fj_command, fj)
    put_app(:fj_keys_paths, [keys])
    put_env("HAL_C2_FORGEJO_API_BASE_URL", base)

    rules!(dir, [
      %{"cmd" => "fj", "args" => ["version"], "stdout" => "fj v0.6.0"},
      %{"cmd" => "fj", "args" => ["whoami"], "stdout" => "octo"}
    ])

    for _again <- 1..2 do
      assert {:ok, %{"branch" => "hal-c2/pr-5/feature"}} = prepare(work, link, "local")
      assert git!(work, ~w(branch --show-current)) == "hal-c2/pr-5/feature\n"
      assert rev!(work, "HEAD") == theirs
      assert rev!(work, "refs/heads/pulls/5") == mine
    end
  end

  test "a Bitbucket link to another repository leaves a branch here of its name to this one",
       %{dir: dir, work: work} do
    theirs = other!(dir, work)
    git!(work, ~w(remote set-url origin git@bitbucket.org:acme/shop.git))

    for {name, url} <- [{"origin", "acme/shop"}, {"other", "acme/other"}] do
      at = "url.#{Path.join(dir, name <> ".git")}.insteadOf"
      git!(work, ["config", "--add", at, "git@bitbucket.org:#{url}.git"])
    end

    git!(work, ~w(checkout -q -b feature origin/feature))
    mine = commit!(work, "mine.txt", "unpushed\n")
    git!(work, ~w(checkout -q main))
    link = "https://bitbucket.org/acme/other/pull-requests/5"

    repo = fn name ->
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

    side = &%{"branch" => %{"name" => &1}, "repository" => %{"full_name" => "acme/other"}}

    {base, _} =
      FakeHttp.start(%{
        "/2.0/repositories/acme/shop" => {200, repo.("acme/shop")},
        "/2.0/repositories/acme/other" => {200, repo.("acme/other")},
        "/2.0/repositories/acme/other/pullrequests/5" =>
          {200,
           %{
             "id" => 5,
             "title" => "Tax",
             "state" => "OPEN",
             "links" => %{"html" => %{"href" => link}},
             "source" => Map.put(side.("feature"), "commit", %{"hash" => theirs}),
             "destination" => side.("main")
           }}
      })

    put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "not-a-secret")

    assert {:ok, %{"branch" => "hal-c2/pr-5/feature"}} = prepare(work, link, "local")
    assert rev!(work, "HEAD") == theirs
    assert rev!(work, "refs/heads/feature") == mine
    assert git!(work, ~w(rev-parse --abbrev-ref feature@{upstream})) == "origin/feature\n"
  end

  for {mode, unset} <- [{"worktree", []}, {"local", []}, {"worktree", ["--unset"]}] do
    test "a link to another repository does not take a pull request branch of this one (#{mode}#{unset})",
         %{dir: dir, origin: origin, seed: seed, work: work, head: head} do
      theirs = other!(dir, work)
      git!(seed, ["push", "-q", origin, "feature:refs/pull/5/head"])
      git!(work, ~w(branch -q --no-track feature origin/feature))
      fork = Map.put(gh_pr(head), "isCrossRepository", true)
      rules!(dir, [%{"args" => ["pr view 5"], "stdout" => fork}])

      assert {:ok, %{"branch" => "hal-c2/pr-5/feature", "worktreePath" => mine}} =
               prepare(work, "5", "worktree")

      # One made before pull requests were recorded.
      for flag <- unquote(unset),
          do: git!(work, ["config", flag, "branch.hal-c2/pr-5/feature.hal-c2-pull-request"])

      link = other_pr!(dir, theirs)

      assert {:ok, %{"branch" => "hal-c2-pr-5/feature"} = prepared} =
               prepare(work, link, unquote(mode))

      path = prepared["worktreePath"] || work
      assert path != mine
      assert rev!(path, "HEAD") == theirs
      assert rev!(mine, "HEAD") == head

      # Each is found again by its own pull request.
      assert {:ok, %{"branch" => "hal-c2/pr-5/feature", "worktreePath" => ^mine}} =
               prepare(work, "5", "worktree")
    end
  end

  for mode <- ["local", "worktree"] do
    test "a pull request of this repository does not take a branch another's is on (#{mode})",
         %{dir: dir, origin: origin, seed: seed, work: work, head: head} do
      theirs = other!(dir, work)
      git!(seed, ["push", "-q", origin, "feature:refs/pull/5/head"])
      link = other_pr!(dir, theirs)

      assert {:ok, %{"branch" => "feature", "worktreePath" => path}} =
               prepare(work, link, "worktree")

      url = "https://github.com/acme/shop/pull/5"
      rules!(dir, [%{"args" => ["pr view 5"], "stdout" => %{gh_pr(head) | "url" => url}}])

      assert {:ok, %{"branch" => "hal-c2/pr-5/feature"} = prepared} =
               prepare(work, "5", unquote(mode))

      assert rev!(prepared["worktreePath"] || work, "HEAD") == head
      assert rev!(path, "HEAD") == theirs
      assert git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == "acme/feature\n"
      assert Checkout.checked_out?(work, "feature", link)
    end
  end

  test "a branch of this repository stays its own under the repository's new name",
       %{dir: dir, work: work, head: head} do
    old = "https://github.com/acme/shop/pull/5"
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => %{gh_pr(head) | "url" => old}}])

    assert {:ok, %{"branch" => "feature", "worktreePath" => path}} =
             prepare(work, "5", "worktree")

    new = "https://github.com/acme/renamed/pull/5"
    rules!(dir, [%{"args" => ["pr view 5"], "stdout" => %{gh_pr(head) | "url" => new}}])

    assert {:ok, %{"branch" => "feature", "worktreePath" => ^path}} =
             prepare(work, "5", "worktree")
  end

  test "the checkout's repository is looked up on its own GitHub server",
       %{dir: dir, work: work, head: head} do
    other!(dir, work)
    origin = Path.join(dir, "origin.git")
    # `github-work` is a `Host` alias of ssh_config, which `ssh -G` resolves.
    bin = Path.join(dir, "bin")
    ssh = Path.join(bin, "ssh")
    File.write!(ssh, "#!/bin/sh\necho hostname github.acme.test\n")
    File.chmod!(ssh, 0o755)
    # gh is signed in there.
    File.write!(Path.join(bin, "hosts.yml"), "github.acme.test:\n    user: octo\n")
    put_env("GH_CONFIG_DIR", bin)
    put_env("PATH", bin <> ":" <> System.get_env("PATH"))

    for remote <- ["https://github.acme.test/acme/shop.git", "git@github-work:acme/shop.git"] do
      git!(work, ["remote", "set-url", "origin", remote])
      git!(work, ["config", "--add", "url.#{origin}.insteadOf", remote])
      link = "https://github.acme.test/acme/renamed/pull/5"

      rules!(dir, [
        %{"args" => ["pr view #{link}"], "stdout" => %{gh_pr(head) | "url" => link}},
        %{
          "args" => ["repo view github.acme.test/acme/shop"],
          "stdout" => gh_repo("acme/renamed")
        },
        # What gh answers of the name alone, from the host it goes to by default.
        %{"args" => ["repo view acme/shop"], "stderr" => "not found", "exit" => 1}
      ])

      assert {:ok, %{"branch" => "feature"}} = prepare(work, link, "worktree")
      assert git!(work, ~w(remote)) == "origin\n"
    end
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

  # The first fetch from the checkout's `origin` stops as the host is asked. The function
  # returned waits until it is there (`:entered`), then lets it on (`:go`).
  defp held_fetch!(dir, work) do
    [entered, go] = for name <- ~w(entered go), do: Path.join(dir, name)
    for fifo <- [entered, go], do: {_, 0} = System.cmd("mkfifo", [fifo])
    script = Path.join(dir, "upload-pack")

    File.write!(script, """
    #!/bin/sh
    if mkdir '#{dir}/held' 2>/dev/null; then
      echo here > '#{entered}'
      cat '#{go}' > /dev/null
    fi
    exec git upload-pack "$@"
    """)

    File.chmod!(script, 0o755)
    git!(work, ["config", "remote.origin.uploadpack", script])

    fn
      :entered -> {"here\n", 0} = System.cmd("cat", [entered])
      :go -> {_, 0} = System.cmd("sh", ["-c", ~S(echo go > "$1"), "sh", go])
    end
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

  defp put_env(name, value) do
    was = System.get_env(name)
    on_exit(fn -> if was, do: System.put_env(name, was), else: System.delete_env(name) end)
    System.put_env(name, value)
  end

  defp put_app(key, value) do
    was = Application.get_env(:hal_c2, key)

    on_exit(fn ->
      if was,
        do: Application.put_env(:hal_c2, key, was),
        else: Application.delete_env(:hal_c2, key)
    end)

    Application.put_env(:hal_c2, key, value)
  end

  # Pull request 5 of acme/other, whose head is `head`, as gh answers it; its link.
  defp other_pr!(dir, head) do
    link = "https://github.com/acme/other/pull/5"

    rules!(dir, [
      %{"args" => ["pr view #{link}"], "stdout" => %{gh_pr(head) | "url" => link}},
      %{"args" => ["repo view", "acme/shop"], "stdout" => gh_repo("acme/shop")}
    ])

    link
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
