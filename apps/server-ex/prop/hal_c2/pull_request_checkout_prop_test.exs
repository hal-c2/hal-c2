defmodule HalC2.PullRequestCheckoutPropTest do
  @moduledoc """
  Pull requests opened in worktrees (`HalC2.PullRequests.Checkout.prepare/1`), one or
  several at once, from the project's checkout and from another worktree of it, over real
  git repositories: three pull requests of three repositories whose heads want the same
  branch name, or one git cannot put beside it. Between them the pull requests are pushed
  to, the user makes a branch of one of those names with a commit of their own, and a
  worktree and its branch are removed. However they interleave:

  - each is opened, and is said to be on its pull request's head exactly when its worktree
    is there, which it is unless the branch is the user's own with commits of theirs;
  - two pull requests never get one worktree or one branch, and one asked for twice gets
    the same both times;
  - the branch is recorded for its own pull request and no other;
  - the user's commits stay on the user's branches.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PullRequests.Checkout
  alias HalC2.Vcs.CheckoutLock

  @moduletag timeout: :infinity
  @fake Path.expand("../../test/support/fake_gh.py", __DIR__)

  # The checkout is of acme/shop. `ref` is what the client opens.
  @pulls %{
    own: %{repo: "shop", number: 5, head: "feature", ref: "5"},
    other: %{
      repo: "other",
      number: 5,
      head: "feature",
      ref: "https://github.com/acme/other/pull/5"
    },
    third: %{
      repo: "third",
      number: 5,
      head: "feature/tax",
      ref: "https://github.com/acme/third/pull/5"
    }
  }

  property "pull requests opened at once each get a worktree on their own head",
    numtests: HalC2.Prop.numtests(20),
    max_size: 12 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            hosts!(HalC2.Prop.scratch_home("pull-request-checkout"))
            HalC2.Prop.start_services([CheckoutLock])
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp hosts!(home) do
    HalC2.Prop.put_system_env("GIT_CONFIG_GLOBAL", "/dev/null")
    HalC2.Prop.put_system_env("FAKE_GH_RULES", Path.join(home, "rules.json"))
    HalC2.Prop.put_system_env("FAKE_GH_LOG", Path.join(home, "calls.log"))
    HalC2.Prop.put_env(:gh_command, @fake)
    for {key, _} <- Process.get(), key in [:heads, :mine], do: Process.delete(key)

    # Each repository on the host: `main`, a head branch, and a clone to push from.
    for {_, %{repo: repo, head: head}} <- @pulls do
      git!(home, ["init", "-q", "--bare", "-b", "main", bare(home, repo)])
      seed = Path.join(home, "seed-#{repo}")
      git!(home, ["init", "-q", "-b", "main", seed])
      commit!(seed, repo)
      git!(seed, ["push", "-q", bare(home, repo), "main"])
      git!(seed, ["checkout", "-q", "-b", head])
    end

    work = Path.join(home, "work")
    git!(home, ["clone", "-q", bare(home, "shop"), work])

    for repo <- ~w(shop other third) do
      url = "https://github.com/acme/#{repo}.git"
      git!(work, ["config", "url.#{bare(home, repo)}.insteadOf", url])
    end

    # Any other address is nowhere, never the real host.
    for prefix <- ["https://", "git@"],
        do: git!(work, ["config", "--add", "url.#{home}/nowhere/.insteadOf", prefix])

    git!(work, ["remote", "set-url", "origin", "https://github.com/acme/shop.git"])
    git!(work, ["worktree", "add", "-q", "--detach", Path.join(home, "beside")])
    Process.put(:home_dir, home)
    Process.put(:mine, %{})
    Process.put(:heads, %{})
    for name <- Map.keys(@pulls), do: push(name)
  end

  # --- the calls --------------------------------------------------------------------

  # Opens every `{pull request, checkout}` of `asked` at once. What each was told, beside
  # what is there once all are done.
  def open(asked) do
    home = Process.get(:home_dir)

    asked
    |> Enum.map(fn {name, from} ->
      input = %{
        "cwd" => Path.join(home, from),
        "reference" => @pulls[name].ref,
        "mode" => "worktree"
      }

      {name, Task.async(fn -> Checkout.prepare(input) end)}
    end)
    |> Enum.map(fn {name, task} -> {name, Task.await(task, :infinity)} end)
    |> Enum.map(fn
      {name, {:ok, %{"branch" => branch, "worktreePath" => path} = told}} ->
        %{
          name: name,
          branch: branch,
          path: path,
          told: told["isOnPullRequestHead"],
          there: rev!(path, "HEAD") == Process.get(:heads)[name],
          on: String.trim(git!(path, ~w(branch --show-current))),
          recorded: for({other, _} <- @pulls, recorded?(path, branch, other), do: other),
          mine: Map.has_key?(Process.get(:mine), branch)
        }

      {name, failure} ->
        {name, failure}
    end)
  end

  defp recorded?(path, branch, name), do: Checkout.checked_out?(path, branch, url(name))

  # A commit more on the pull request, on the host.
  def push(name) do
    home = Process.get(:home_dir)
    %{repo: repo, number: number, head: head} = @pulls[name]
    seed = Path.join(home, "seed-#{repo}")
    sha = commit!(seed, "more")
    git!(seed, ["push", "-q", bare(home, repo), head, "#{head}:refs/pull/#{number}/head"])
    Process.put(:heads, Map.put(Process.get(:heads), name, sha))
    rules(home)
    :ok
  end

  # The user's own branch, with a commit no one else has, where git lets there be one.
  def mine(branch) do
    work = Path.join(Process.get(:home_dir), "work")

    with {_, 0} <- git(work, ["branch", "--no-track", "--", branch, "main"]) do
      tree = String.trim(git!(work, ["rev-parse", "main^{tree}"]))
      sha = git!(work, author() ++ ["commit-tree", "-p", "main", "-m", "mine", tree])
      git!(work, ["update-ref", "refs/heads/#{branch}", String.trim(sha)])
      Process.put(:mine, Map.put(Process.get(:mine), branch, String.trim(sha)))
    end

    :ok
  end

  # The worktree and branch the pull request was opened on go, unless the user's.
  def remove(name) do
    work = Path.join(Process.get(:home_dir), "work")

    for {branch, path} <- branches(work),
        recorded?(work, branch, name),
        not Map.has_key?(Process.get(:mine), branch) do
      if path != "", do: git!(work, ["worktree", "remove", "--force", path])
      git!(work, ["branch", "-q", "-D", "--", branch])
    end

    :ok
  end

  # Whether every commit of the user's is still on the branch they put it on.
  defp kept? do
    work = Path.join(Process.get(:home_dir), "work")

    Enum.all?(Process.get(:mine), fn {branch, sha} ->
      match?({_, 0}, git(work, ["merge-base", "--is-ancestor", sha, "refs/heads/#{branch}"]))
    end)
  end

  # --- model ------------------------------------------------------------------------

  # What is where is read from git: the promises hold of any state it is in.
  def initial_state, do: %{}

  def command(_state) do
    name = elements(Map.keys(@pulls))
    asked = {name, elements(["work", "beside"])}

    frequency([
      {6, {:call, __MODULE__, :open, [let(n <- integer(1, 4), do: vector(n, asked))]}},
      {2, {:call, __MODULE__, :push, [name]}},
      {1, {:call, __MODULE__, :mine, [elements(["feature", "feature/tax"])]}},
      {3, {:call, __MODULE__, :remove, [name]}}
    ])
  end

  def precondition(_state, _call), do: true
  def next_state(state, _result, _call), do: state

  def postcondition(_state, {:call, _, :open, _}, opened) do
    Enum.all?(opened, fn
      %{} = one ->
        one.told == one.there and (one.there or one.mine) and one.on == one.branch and
          one.recorded == [one.name]

      _failure ->
        false
    end) and apart?(opened, :path) and apart?(opened, :branch) and kept?()
  end

  def postcondition(_state, _call, _result), do: kept?()

  # One `field` for each pull request, and no two of them with the same.
  defp apart?(opened, field) do
    pairs = opened |> Enum.map(&{&1.name, &1[field]}) |> Enum.uniq()
    names = Enum.uniq_by(pairs, &elem(&1, 0))
    length(pairs) == length(names) and length(Enum.uniq_by(pairs, &elem(&1, 1))) == length(pairs)
  end

  # --- git and gh -------------------------------------------------------------------

  defp rules(home) do
    views =
      for {name, sha} <- Process.get(:heads),
          %{number: number, head: head, ref: ref} = @pulls[name] do
        %{
          "args" => ["pr view #{ref}"],
          "stdout" => %{
            "number" => number,
            "title" => "Feature",
            "url" => url(name),
            "baseRefName" => "main",
            "headRefName" => head,
            "state" => "OPEN",
            "isCrossRepository" => false,
            "headRefOid" => sha
          }
        }
      end

    shop = %{
      "nameWithOwner" => "acme/shop",
      "url" => "https://github.com/acme/shop",
      "sshUrl" => "git@github.com:acme/shop.git"
    }

    rules = views ++ [%{"args" => ["repo view", "acme/shop"], "stdout" => shop}]
    File.write!(Path.join(home, "rules.json"), JSON.encode!(rules))
  end

  defp url(name), do: "https://github.com/acme/#{@pulls[name].repo}/pull/#{@pulls[name].number}"
  defp bare(home, repo), do: Path.join(home, "#{repo}.git")

  defp branches(work) do
    format = "--format=%(refname:lstrip=2)%09%(worktreepath)"

    for line <- String.split(git!(work, ["for-each-ref", format, "refs/heads"]), "\n", trim: true),
        do: line |> String.split("\t") |> List.to_tuple()
  end

  defp author, do: ~w(-c user.name=t -c user.email=t@t)

  defp commit!(dir, message) do
    git!(dir, author() ++ ["commit", "-q", "--allow-empty", "-m", message])
    rev!(dir, "HEAD")
  end

  defp rev!(dir, rev), do: dir |> git!(["rev-parse", rev]) |> String.trim()

  defp git!(dir, args) do
    {out, 0} = git(dir, args)
    out
  end

  defp git(dir, args), do: System.cmd("git", args, cd: dir, stderr_to_stdout: true)
end
