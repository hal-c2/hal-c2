defmodule HalC2.VcsWatchRemovedPropTest do
  @moduledoc """
  A state machine over the watch of one linked worktree (`HalC2.Vcs.Watch`) that is
  removed and made again at the same path, however that interleaves with subscriptions,
  refreshes, timer ticks and a status published late (upstream #34774). It is removed with
  git, or its folder is deleted, which leaves its git directory. After each command:

  - a watch that has looked (a subscription, a refresh or a tick) since the worktree was
    removed is closed: it shows no repository, has no timer, and has no read under way;
  - a look at a closed watch whose path is still empty runs no git;
  - one that has looked since the worktree was made again is open, with a timer and the
    branch the new worktree is on, whichever command looked first;
  - a status read before the removal never comes back to a closed watch.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Vcs.Watch

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @branches ~w(feature/a feature/b)

  property "the watch of a removed worktree closes, and opens again with a new one",
    numtests: HalC2.Prop.numtests(60),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("vcs-watch-removed")
            repo = Path.join(home, "repo")
            File.mkdir_p!(repo)
            git(repo, ~w(init -q -b main))

            git(
              repo,
              ~w(-c user.email=p@example.com -c user.name=P commit -q --allow-empty -m one)
            )

            for branch <- @branches, do: git(repo, ["branch", branch])

            HalC2.Prop.start_services([
              {Registry, keys: :unique, name: HalC2.Vcs.Registry},
              {DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one},
              HalC2.Vcs.Fetches
            ])

            Process.put(:repo, repo)
            Process.put(:cwd, Path.join(home, "worktree"))
            create(hd(@branches))
            Process.put(:stale, HalC2.Vcs.local_status(Process.get(:cwd)))
            Watch.subscribe(Process.get(:cwd), self())
            HalC2.Test.VcsWatch.settle(watcher())

            # Git that says it ran, for the looks that must run none.
            ran = Path.join(home, "git-ran")
            counted = Path.join(home, "git-counted")
            File.write!(counted, "#!/bin/sh\necho ran >> '#{ran}'\nexec git \"$@\"\n")
            File.chmod!(counted, 0o755)
            Process.put(:counted, {counted, ran})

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

  # there: the branch the worktree is on, nil while it is removed; shown: the branch the
  # watch shows, nil once it closed.
  def initial_state, do: %{there: hd(@branches), shown: hd(@branches)}

  def command(s) do
    frequency([
      if(s.there,
        do: {3, {:call, __MODULE__, :remove, [oneof([:git, :folder])]}},
        else: {3, {:call, __MODULE__, :create, [oneof(@branches)]}}
      ),
      {6, {:call, __MODULE__, :look, [oneof([:subscribe, :refresh, :switched, :tick])]}},
      {1, {:call, __MODULE__, :publish_stale, []}}
    ])
  end

  def precondition(s, {:call, _, :remove, _}), do: s.there != nil
  def precondition(s, {:call, _, :create, _}), do: s.there == nil
  # A status published to an open watch is what it shows (`vcs_watch_prop_test.exs`).
  def precondition(s, {:call, _, :publish_stale, _}), do: s.shown == nil
  def precondition(_s, _call), do: true

  def next_state(s, _res, {:call, _, :remove, _}), do: %{s | there: nil}
  def next_state(s, _res, {:call, _, :create, [branch]}), do: %{s | there: branch}

  # An open watch answers a subscription with what it holds, unless the worktree is gone.
  def next_state(s, _res, {:call, _, :look, [:subscribe]})
      when s.there != nil and s.shown != nil,
      do: s

  def next_state(s, _res, {:call, _, look, _}) when look in [:look, :publish_stale],
    do: %{s | shown: s.there}

  def postcondition(s, {:call, _, look, _} = call, {watch, ran?})
      when look in [:look, :publish_stale] do
    case next_state(s, nil, call).shown do
      nil ->
        watch == %{closed: true, timer?: false, reading?: false, repo?: false, branch: nil} and
          (s.shown != nil or not ran?)

      branch ->
        watch == %{closed: false, timer?: true, reading?: false, repo?: true, branch: branch}
    end
  end

  def postcondition(_s, _call, _result), do: true

  # --- the calls ----------------------------------------------------------------------

  def remove(:git), do: git(Process.get(:repo), ["worktree", "remove", Process.get(:cwd)])
  def remove(:folder), do: File.rm_rf!(Process.get(:cwd))

  # Forced, as git still lists a worktree whose folder was deleted.
  def create(branch),
    do: git(Process.get(:repo), ["worktree", "add", "-q", "-f", Process.get(:cwd), branch])

  def look(how) do
    cwd = Process.get(:cwd)

    counting(fn ->
      case how do
        :subscribe -> Watch.subscribe(cwd, self())
        :refresh -> Watch.refresh(cwd)
        :switched -> Watch.switched(cwd)
        :tick -> send(watcher(), :fetch)
      end
    end)
  end

  def publish_stale do
    counting(fn ->
      Watch.publish(Process.get(:cwd), Process.get(:stale), nil, Watch.stamp())
    end)
  end

  # What the watch holds after `fun`, and whether it ran any git.
  defp counting(fun) do
    {git, ran} = Process.get(:counted)
    File.rm(ran)
    HalC2.Prop.put_env(:git_command, git)
    fun.()
    state = HalC2.Test.VcsWatch.settle(watcher())
    Application.delete_env(:hal_c2, :git_command)

    {%{
       closed: state.closed,
       timer?: state.timer != nil,
       reading?: state.reading != nil,
       repo?: state.local["isRepo"],
       branch: state.local["refName"]
     }, File.exists?(ran)}
  end

  defp watcher do
    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, Process.get(:cwd))
    pid
  end

  defp git(cwd, args), do: {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
end
