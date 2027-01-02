defmodule HalC2.GitChildrenPropTest do
  @moduledoc """
  `HalC2.Git.run/3` with `:stop_children` against a model of callers running git at
  once: each git starts a program of its own that outlives git unless something stops
  it. A run that finishes leaves nothing behind and answers; a caller that exits mid-run
  for any reason (killed outright, stopped by its supervisor, taken down by a linked
  process's crash) never answers, also from a catch around the run, a catch-all or one
  of exits beside a rescue, that checks `Git.exit_if_stopped/0` before taking the stop
  for git's failure (hal-c2/hal-c2#2579, hal-c2/hal-c2#2940); one not killed outright runs the cleanups around the run on its
  way out; and what its git started is gone with it (hal-c2/hal-c2#1714), while the
  other runs, its key's included, carry on.
  A run past its limit is stopped like that, and its answer has what git had printed.
  `stop_children/1` stops every run's git under the key, the rest carry on, and it
  stops nothing when no run has the key. Runs draw their keys from a small pool, so
  several are often in progress under one key. Throughout, `state/git` holds one file for each run in progress and
  nothing for a run that has ended and whose caller is gone.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Git

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  # A git that starts a program, says it is running, and ends (taking the program with
  # it) once a line arrives on its fifo.
  @git """
  #!/bin/sh
  sleep 60 &
  echo $! > "$RUN_DIR/child"
  echo ready >&2
  read l < "$RUN_DIR/go"
  kill $!
  wait
  exit 0
  """

  property "a caller's git takes what it started with it however the caller ends",
    numtests: HalC2.Prop.numtests(30),
    max_size: 12 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("git-children")
            git = Path.join(home, "fake-git")
            File.write!(git, @git)
            File.chmod!(git, 0o755)
            HalC2.Prop.put_env(:git_command, git)
            Process.put({__MODULE__, :home}, home)
            Process.put({__MODULE__, :live}, %{})

            {history, state, result} = run_commands(__MODULE__, cmds)

            {survivors, left} =
              try do
                {cleanup(state), files()}
              after
                HalC2.Prop.restore_env()
              end

            (result == :ok and survivors == [] and left == 0)
            |> when_fail(
              IO.puts([
                HalC2.Prop.report(cmds, history, state, result),
                "\nsurvivors: #{inspect(survivors)}, files left: #{left}"
              ])
            )
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # `running`: `id => key` for the callers whose git is running.
  def initial_state, do: %{next: 0, running: %{}}

  # Two keys, so runs share one often and a stop under a key may find none.
  defp key, do: oneof([:a, :b])

  def command(state) do
    starts =
      if map_size(state.running) < 3,
        do: [{3, {:call, __MODULE__, :start, [state.next, key(), catching()]}}],
        else: []

    ends =
      case Map.keys(state.running) do
        [] ->
          []

        ids ->
          [
            {2, {:call, __MODULE__, :finish, [oneof(ids)]}},
            {2, {:call, __MODULE__, :overdue, [oneof(ids)]}},
            {3, {:call, __MODULE__, :exit_caller, [oneof(ids), oneof([:kill, :shutdown, :boom])]}}
          ]
      end

    frequency([{2, {:call, __MODULE__, :stop, [key()]}} | starts ++ ends])
  end

  # How a caller wraps its git: not at all, in a catch-all (an orchestration's
  # `start_turn_now`, code review's sweep), or in a catch of exits beside a rescue (a
  # flow's `Run.safely/1`, a worktree setup's cleanup).
  defp catching, do: oneof([:none, :catch_all, :catch_exit])

  def precondition(state, {:call, _, :start, [id, _key, _catching]}), do: id == state.next
  def precondition(_state, {:call, _, :stop, [_key]}), do: true
  def precondition(state, {:call, _, _, [id | _]}), do: Map.has_key?(state.running, id)

  def next_state(state, _result, {:call, _, :start, [id, key, _catching]}),
    do: %{state | next: id + 1, running: Map.put(state.running, id, key)}

  def next_state(state, _result, {:call, _, :stop, [key]}),
    do: %{state | running: Map.reject(state.running, fn {_id, k} -> k == key end)}

  def next_state(state, _result, {:call, _, _, [id | _]}),
    do: %{state | running: Map.delete(state.running, id)}

  def postcondition(state, {:call, _, :start, _}, result),
    do: result == {:running, map_size(state.running) + 1}

  def postcondition(state, {:call, _, :finish, _}, result),
    do: result == {:answered, 0, :gone, map_size(state.running) - 1, true}

  def postcondition(state, {:call, _, :overdue, _}, result) do
    said = "git fetch timed out after 60000 ms. It had printed:\nready"
    result == {:answered, {:error, said}, :gone, map_size(state.running) - 1, true}
  end

  def postcondition(state, {:call, _, :exit_caller, [_id, reason]}, result),
    do: result == {:silent, reason != :kill, :gone, map_size(state.running) - 1, true}

  # Every git under the key, killed mid-run, answers with whatever its status was.
  def postcondition(state, {:call, _, :stop, [key]}, result) do
    stopped = for {id, ^key} <- Enum.sort(state.running), do: {id, :answered, :gone}
    result == {stopped, map_size(state.running) - length(stopped), true}
  end

  # A caller running git in a directory of its own, back once git said it is running.
  # Its cleanup says it ran. A caller `catching` answers what it caught, as the catches
  # around git do, once its check let it go on.
  def start(id, key, catching) do
    test = self()
    dir = Path.join(Process.get({__MODULE__, :home}), "run-#{id}")
    File.mkdir_p!(dir)
    {_, 0} = System.cmd("mkfifo", [Path.join(dir, "go")])

    # The home keeps one case's keys apart from the next's.
    key = {__MODULE__, Process.get({__MODULE__, :home}), key}

    {caller, ref} =
      spawn_monitor(fn ->
        run = fn ->
          Git.run(dir, ["fetch"],
            env: [{"RUN_DIR", dir}],
            on_stderr: fn _chunk -> send(test, {:ready, id}) end,
            timeout: 60_000,
            stop_children: key
          )
        end

        result =
          try do
            caught(catching, run)
          after
            send(test, {:cleaned, id})
          end

        send(test, {:answered, id, result})
      end)

    Process.put({__MODULE__, id}, {caller, ref, dir})
    Process.put({__MODULE__, :live}, Map.put(live(), id, key))

    receive do
      {:ready, ^id} -> {:running, files()}
    after
      10_000 -> :never_ready
    end
  end

  defp caught(:none, run), do: run.()

  defp caught(:catch_all, run) do
    run.()
  catch
    kind, reason ->
      Git.exit_if_stopped()
      {:caught, kind, reason}
  end

  defp caught(:catch_exit, run) do
    run.()
  rescue
    error -> {:rescued, error}
  catch
    :exit, reason ->
      Git.exit_if_stopped()
      {:caught, :exit, reason}
  end

  # What a cancel does (code review's, a worktree setup's): `stop_children/1` from
  # another process, under a key some runs in progress may have, or none (a cancel that
  # came after its run ended).
  def stop(key) do
    key = {__MODULE__, Process.get({__MODULE__, :home}), key}
    ids = for {id, ^key} <- Enum.sort(live()), do: id
    :ok = Git.stop_children(key)
    others = untouched(Map.drop(live(), ids))

    stopped =
      for id <- ids do
        {caller, ref, dir} = Process.get({__MODULE__, id})
        gone = gone(dir)

        answered =
          receive do
            {:answered, ^id, _} -> :answered
          after
            10_000 -> :no_answer
          end

        ended(ref, caller)

        ended(id)
        {id, answered, gone}
      end

    {stopped, files(), others}
  end

  defp live, do: Process.get({__MODULE__, :live}, %{})
  defp ended(id), do: Process.put({__MODULE__, :live}, Map.delete(live(), id))

  defp ended(ref, caller) do
    receive do
      {:DOWN, ^ref, :process, ^caller, _} -> :ok
    after
      30_000 -> raise "the caller never ended"
    end
  end

  # Whether the programs of the runs still in progress all live: what ended one run, or
  # one key's, left the others alone. The run's own end waits until what it stopped is
  # gone, so one stopped by mistake is already dead here.
  defp untouched(runs) do
    Enum.all?(runs, fn {id, _key} ->
      {_caller, _ref, dir} = Process.get({__MODULE__, id})
      pid = dir |> Path.join("child") |> File.read!() |> String.trim()
      match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
    end)
  end

  # The files under `state/git`: one per run in progress.
  defp files do
    case File.ls(Path.join(HalC2.Paths.state_dir(), "git")) do
      {:ok, names} -> length(names)
      {:error, :enoent} -> 0
    end
  end

  # Git's fifo gets its line: git stops its program and exits 0.
  def finish(id) do
    {_caller, _ref, dir} = Process.get({__MODULE__, id})
    {_, 0} = System.cmd("sh", ["-c", ~s(echo > "$1"), "sh", Path.join(dir, "go")])
    answered(id)
  end

  # The run's time limit passes, which only the test decides.
  def overdue(id) do
    {caller, _ref, _dir} = Process.get({__MODULE__, id})
    send(caller, {Git, :overdue})
    answered(id)
  end

  defp answered(id) do
    {caller, ref, dir} = Process.get({__MODULE__, id})

    answer =
      receive do
        {:answered, ^id, {:ok, %{status: status}}} -> status
        {:answered, ^id, other} -> other
      after
        10_000 -> :no_answer
      end

    ended(ref, caller)

    ended(id)
    {:answered, answer, gone(dir), files(), untouched(live())}
  end

  # `:boom` is what a linked process's crash sends a caller that does not trap exits.
  # A killed caller's guard stops what it left after the caller is gone; the files are
  # counted once the processes watching the caller (the guard) are done.
  def exit_caller(id, reason) do
    {caller, ref, dir} = Process.get({__MODULE__, id})
    {:monitored_by, watchers} = Process.info(caller, :monitored_by)
    watching = for pid <- watchers, is_pid(pid), pid != self(), do: Process.monitor(pid)
    Process.exit(caller, reason)

    ended(ref, caller)

    for watch <- watching do
      receive do
        {:DOWN, ^watch, :process, _, _} -> :ok
      after
        30_000 -> raise "what watched the caller never ended"
      end
    end

    ended(id)
    others = untouched(live())

    # Sent before the caller ended, so here before its `:DOWN`.
    cleaned =
      receive do
        {:cleaned, ^id} -> true
      after
        0 -> false
      end

    receive do
      {:answered, ^id, _} -> {:answered, cleaned, gone(dir), files(), others}
    after
      0 -> {:silent, cleaned, gone(dir), files(), others}
    end
  end

  # Waits on the program's exit; `timeout` gives up on one that lives on.
  defp gone(dir) do
    pid = dir |> Path.join("child") |> File.read!() |> String.trim()

    case System.cmd("timeout", ["10", "tail", "--pid=#{pid}", "-s", "0.05", "-f", "/dev/null"]) do
      {_, 0} -> :gone
      _ -> {:alive, pid}
    end
  end

  # Kills what a case left running and says which programs outlived their caller. A
  # failed postcondition leaves the state from before its command, so a caller that
  # command already ended is still listed: its program only has to be gone.
  defp cleanup(state) do
    survivors =
      for id <- Map.keys(state.running),
          {caller, _ref, dir} = Process.get({__MODULE__, id}),
          ended = if(Process.alive?(caller), do: exit_caller(id, :kill), else: gone(dir)),
          not match?({:silent, _, :gone, _, _}, ended) and ended != :gone,
          do: id

    flush()
    survivors
  end

  defp flush do
    receive do
      {kind, _, _} when kind in [:ready, :answered] -> flush()
      {kind, _} when kind in [:ready, :cleaned] -> flush()
      {:DOWN, _, :process, _, _} -> flush()
    after
      0 -> :ok
    end
  end
end
