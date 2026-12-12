defmodule HalC2.GitChildrenPropTest do
  @moduledoc """
  `HalC2.Git.run/3` with `:stop_children` against a model of callers running git at
  once: each git starts a program of its own that outlives git unless something stops
  it. A run that finishes leaves nothing behind and answers; a caller that exits mid-run
  for any reason (killed outright, stopped by its supervisor, taken down by a linked
  process's crash) never answers, and what its git started is gone with it
  (hal-c2/hal-c2#1714).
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
        home = HalC2.Prop.scratch_home("git-children")
        git = Path.join(home, "fake-git")
        File.write!(git, @git)
        File.chmod!(git, 0o755)
        HalC2.Prop.put_env(:git_command, git)
        Process.put({__MODULE__, :home}, home)

        {history, state, result} = run_commands(__MODULE__, cmds)
        survivors = cleanup(state)
        HalC2.Prop.restore_env()

        (result == :ok and survivors == [])
        |> when_fail(
          IO.puts([
            HalC2.Prop.report(cmds, history, state, result),
            "\nsurvivors: #{inspect(survivors)}"
          ])
        )
        |> aggregate(command_names(cmds))
      end
    end
  end

  # `running`: the ids of callers whose git is running.
  def initial_state, do: %{next: 0, running: []}

  def command(state) do
    starts =
      if length(state.running) < 3,
        do: [{3, {:call, __MODULE__, :start, [state.next]}}],
        else: []

    ends =
      case state.running do
        [] ->
          []

        ids ->
          [
            {2, {:call, __MODULE__, :finish, [oneof(ids)]}},
            {3, {:call, __MODULE__, :exit_caller, [oneof(ids), oneof([:kill, :shutdown, :boom])]}}
          ]
      end

    frequency(starts ++ ends)
  end

  def precondition(state, {:call, _, :start, [id]}), do: id == state.next
  def precondition(state, {:call, _, _, [id | _]}), do: id in state.running

  def next_state(state, _result, {:call, _, :start, [id]}),
    do: %{state | next: id + 1, running: [id | state.running]}

  def next_state(state, _result, {:call, _, _, [id | _]}),
    do: %{state | running: List.delete(state.running, id)}

  def postcondition(_state, {:call, _, :start, _}, result), do: result == :running
  def postcondition(_state, {:call, _, :finish, _}, result), do: result == {:answered, 0, :gone}
  def postcondition(_state, {:call, _, :exit_caller, _}, result), do: result == {:silent, :gone}

  # A caller running git in a directory of its own, back once git said it is running.
  def start(id) do
    test = self()
    dir = Path.join(Process.get({__MODULE__, :home}), "run-#{id}")
    File.mkdir_p!(dir)
    {_, 0} = System.cmd("mkfifo", [Path.join(dir, "go")])

    {caller, ref} =
      spawn_monitor(fn ->
        result =
          Git.run(dir, ["fetch"],
            env: [{"RUN_DIR", dir}],
            on_stderr: fn _chunk -> send(test, {:ready, id}) end,
            timeout: 60_000,
            stop_children: {__MODULE__, id, System.unique_integer()}
          )

        send(test, {:answered, id, result})
      end)

    Process.put({__MODULE__, id}, {caller, ref, dir})

    receive do
      {:ready, ^id} -> :running
    after
      10_000 -> :never_ready
    end
  end

  # Git's fifo gets its line: git stops its program and exits 0.
  def finish(id) do
    {caller, ref, dir} = Process.get({__MODULE__, id})
    {_, 0} = System.cmd("sh", ["-c", ~s(echo > "$1"), "sh", Path.join(dir, "go")])

    answer =
      receive do
        {:answered, ^id, {:ok, %{status: status}}} -> status
        {:answered, ^id, other} -> other
      after
        10_000 -> :no_answer
      end

    receive do
      {:DOWN, ^ref, :process, ^caller, _} -> :ok
    end

    {:answered, answer, gone(dir)}
  end

  # `:boom` is what a linked process's crash sends a caller that does not trap exits.
  def exit_caller(id, reason) do
    {caller, ref, dir} = Process.get({__MODULE__, id})
    Process.exit(caller, reason)

    receive do
      {:DOWN, ^ref, :process, ^caller, _} -> :ok
    end

    receive do
      {:answered, ^id, _} -> {:answered, gone(dir)}
    after
      0 -> {:silent, gone(dir)}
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

  # Kills what a case left running and says which programs outlived their caller.
  defp cleanup(state) do
    survivors =
      for id <- state.running,
          match?({:silent, :gone}, exit_caller(id, :kill)) == false,
          do: id

    flush()
    survivors
  end

  defp flush do
    receive do
      {kind, _, _} when kind in [:ready, :answered] -> flush()
      {:ready, _} -> flush()
      {:DOWN, _, :process, _, _} -> flush()
    after
      0 -> :ok
    end
  end
end
