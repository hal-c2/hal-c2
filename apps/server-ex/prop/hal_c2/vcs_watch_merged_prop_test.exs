defmodule HalC2.VcsWatchMergedPropTest do
  @moduledoc """
  The commits a watched checkout (`HalC2.Vcs.Watch`) shows as ahead of the base branch
  once its pull request was merged (upstream #28494). The watcher learns of commits and of
  the pull request apart, in any order: commits by a refresh, the pull request from a
  turn's lookup or a status read published, each possibly begun long before it lands.
  Whatever the order, what it shows once settled fits the pull request it holds: nothing
  ahead when that one was merged with the checkout's commit as its head, every commit
  since the base otherwise. The checkout is the one last read, or as it is now.

  Which pull request is held is `vcs_watch_prop_test.exs`'s.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  property "a merged pull request's commits are never shown as ahead",
    numtests: HalC2.Prop.numtests(60),
    max_size: 15 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            {_home, repo} = HalC2.Prop.scratch_repo("vcs-watch-merged")
            git(repo, ~w(remote set-head origin main))
            git(repo, ~w(checkout -q -b feat/tax))
            git(repo, ~w(commit -q --allow-empty -m 1))

            HalC2.Prop.start_services([
              {Registry, keys: :unique, name: HalC2.Vcs.Registry},
              {DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one}
            ])

            Process.put(:cwd, repo)
            HalC2.Vcs.Watch.subscribe(repo, self(), nil)
            HalC2.Test.VcsWatch.settle(watcher())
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

  # commits: how many the branch has since the base; read: how many it had when the
  # watcher last read it, at least; pr: the pull request held, nil, `:open` or the number
  # of commits it was merged with; lookups: those begun, `{pr, commits then}`; pr_rank and
  # rank order the reads of the pull request and of the checkout by when they began.
  def initial_state,
    do: %{commits: 1, read: 1, pr: nil, lookups: %{}, next: 0, pr_rank: 0, rank: 0}

  def command(s) do
    frequency(
      [
        {2, {:call, __MODULE__, :commit, []}},
        {2, {:call, __MODULE__, :refresh, []}},
        {4, {:call, __MODULE__, :begin_lookup, [s.next, oneof([nil, :open, :merged, :merged])]}}
      ] ++
        if(s.lookups == %{},
          do: [],
          else: [
            {4,
             {:call, __MODULE__, :answer,
              [oneof([s.next - 1 | Map.keys(s.lookups)]), oneof([:found, :publish])]}}
          ]
        )
    )
  end

  def precondition(s, {:call, _, :begin_lookup, [i, _]}), do: i == s.next
  def precondition(s, {:call, _, :answer, [i, _]}), do: is_map_key(s.lookups, i)
  def precondition(_s, _call), do: true

  def next_state(s, _res, {:call, _, :commit, _}), do: %{s | commits: s.commits + 1}

  def next_state(s, _res, {:call, _, :refresh, _}),
    do: %{s | read: s.commits, rank: 2 * s.next}

  def next_state(s, _res, {:call, _, :begin_lookup, [i, kind]}) do
    pr = if(kind == :merged, do: s.commits, else: kind)
    %{s | next: i + 1, lookups: Map.put(s.lookups, i, {pr, s.commits})}
  end

  # A published read moves the counts too, back to an older checkout at times.
  def next_state(s, _res, {:call, _, :answer, [i, kind]}) do
    {pr, commits} = s.lookups[i]
    at = 2 * i + 1
    s = if at > s.pr_rank, do: %{s | pr: pr, pr_rank: at}, else: s
    if kind == :publish and at > s.rank, do: %{s | read: commits, rank: at}, else: s
  end

  def postcondition(s, call, result) do
    s = next_state(s, nil, call)
    call_name = elem(call, 2)

    call_name in [:commit, :begin_lookup] or
      (result.held == s.pr and
         Enum.any?(s.read..s.commits, fn commits ->
           ahead = if(s.pr == commits, do: 0, else: commits)
           result.ahead == ahead and result.ahead_of_default == ahead
         end))
  end

  def commit, do: git(Process.get(:cwd), ~w(commit -q --allow-empty -m more))

  def refresh do
    :ok = HalC2.Vcs.Watch.refresh(Process.get(:cwd))
    shown()
  end

  # What the host says of the branch now, to be told to the watcher later, with the status
  # a client's read would publish beside it.
  def begin_lookup(i, kind) do
    cwd = Process.get(:cwd)
    read_at = HalC2.Vcs.Watch.stamp()
    pr = pull_request(i, kind, cwd)
    remote = HalC2.Vcs.remote_status(cwd, held: {"feat/tax", pr})
    Process.put({:lookup, i}, {read_at, HalC2.Vcs.local_status(cwd), remote})
  end

  def answer(i, kind) do
    {read_at, local, remote} = Process.get({:lookup, i})

    case kind do
      :found -> GenServer.cast(watcher(), {:pr_found, "feat/tax", remote, read_at})
      :publish -> HalC2.Vcs.Watch.publish(Process.get(:cwd), local, remote, read_at)
    end

    shown()
  end

  defp pull_request(_i, nil, _cwd), do: nil

  defp pull_request(i, kind, cwd) do
    {head, 0} = System.cmd("git", ~w(rev-parse HEAD), cd: cwd)

    %{
      "number" => i,
      "state" => to_string(kind),
      "baseRef" => "main",
      "headSha" => String.trim(head),
      "commits" => if(kind == :merged, do: commits(cwd), else: kind)
    }
  end

  defp commits(cwd) do
    {count, 0} = System.cmd("git", ~w(rev-list --count origin/main..HEAD), cd: cwd)
    count |> String.trim() |> String.to_integer()
  end

  defp shown do
    %{remote: remote} = HalC2.Test.VcsWatch.settle(watcher())

    %{
      held: remote["pr"]["commits"],
      ahead: remote["aheadCount"],
      ahead_of_default: remote["aheadOfDefaultCount"]
    }
  end

  defp watcher do
    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, Process.get(:cwd))
    pid
  end

  defp git(cwd, args), do: {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
end
