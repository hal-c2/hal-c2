defmodule HalC2.CommandTurnsTest do
  use ExUnit.Case, async: false

  alias HalC2.CommandTurns
  alias HalC2.Git

  setup context do
    start_supervised!({CommandTurns, Map.to_list(Map.take(context, [:overdue]))})
    :ok
  end

  # A command that says it runs, and ends when told to.
  defp command(name, kind \\ :git, wrap \\ & &1.()) do
    test = self()

    pid =
      spawn(fn ->
        wrap.(fn ->
          CommandTurns.run(kind, fn ->
            send(test, {:runs, name})
            receive(do: (:end -> :ok))
          end)

          send(test, {:ended, name})
        end)
      end)

    in_line(pid)
    Process.put(:commands, Process.get(:commands, []) ++ [{name, pid}])
    pid
  end

  defp background(name, kind \\ :git), do: command(name, kind, &CommandTurns.background/1)

  # Until `pid` has a turn or a place in line.
  defp in_line(pid) do
    HalC2.Test.StateWait.until(
      CommandTurns,
      fn _ ->
        {:monitored_by, by} = Process.info(pid, :monitored_by) || {:monitored_by, [:gone]}
        by != [] and (by == [:gone] or Process.whereis(CommandTurns) in by)
      end,
      5_000
    )
  end

  defp stop(pid, how) do
    ref = Process.monitor(pid)
    if how == :end, do: send(pid, :end), else: Process.exit(pid, how)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    _ = lanes()
  end

  # Those that began to run since this was last asked: every command that is not in line.
  defp running do
    waiting = for {_, lane} <- lanes(), entry <- lane.waiting, do: entry.caller
    {waiting, ready} = Enum.split_with(Process.get(:commands, []), &(elem(&1, 1) in waiting))
    Process.put(:commands, waiting)

    for {name, pid} <- ready, Process.alive?(pid) do
      assert_receive {:runs, ^name}, 5_000
      name
    end
  end

  defp lanes, do: :sys.get_state(CommandTurns).kinds

  defp idle?,
    do: Enum.all?(lanes(), fn {_, lane} -> lane.running == %{} and lane.waiting == [] end)

  test "8 git and 4 gh commands run at once, and the rest go in the order they came" do
    gits = for n <- 1..10, do: command(n)
    assert running() == Enum.to_list(1..8)
    for n <- 1..5, do: command({:gh, n}, :gh)
    assert running() == for(n <- 1..4, do: {:gh, n})

    stop(Enum.at(gits, 3), :end)
    assert running() == [9]
    stop(Enum.at(gits, 0), :end)
    assert running() == [10]
  end

  test "background commands get two turns, after those somebody waits on" do
    [first | _] = for n <- 1..3, do: background({:back, n})
    assert running() == [back: 1, back: 2]
    [front | _] = for n <- 1..7, do: command(n)
    assert running() == Enum.to_list(1..6)

    stop(first, :end)
    assert running() == [7]
    stop(front, :end)
    assert running() == [back: 3]
  end

  test "a background command is not passed over for good" do
    held = for n <- 1..8, do: command(n)
    background(:back)
    waiting = for n <- 9..40, do: command(n)
    assert running() == Enum.to_list(1..8)

    order =
      Enum.reduce_while(held ++ waiting, [], fn pid, order ->
        stop(pid, :end)
        order = order ++ running()
        if :back in order, do: {:halt, order}, else: {:cont, order}
      end)

    assert order == Enum.to_list(9..24) ++ [:back]
  end

  test "a killed caller gives back its turn, or its place in line" do
    [first, second | _] = for n <- 1..8, do: command(n)
    [ninth, _tenth] = for n <- 9..10, do: command(n)
    running()
    stop(ninth, :kill)
    assert running() == []
    stop(first, :kill)
    assert running() == [10]
    stop(second, :kill)
    assert running() == []
    assert map_size(lanes().git.running) == 7
  end

  test "a caller stopped while it waits cleans up and leaves the line" do
    held = for n <- 1..8, do: command(n)
    test = self()

    # As a git action's process is stopped: the `after` up its stack puts things back.
    waiting =
      command(:stopped, :git, fn run ->
        try do
          run.()
        after
          send(test, {:cleaned_up, lanes().git.waiting})
        end
      end)

    # It waits in its task by now, where a stop finds it.
    HalC2.Test.StateWait.until(
      CommandTurns,
      &match?([%{from: from}] when from != nil, &1.kinds.git.waiting),
      5_000
    )

    stop(waiting, :shutdown)
    # What puts things back may run for a while: the place in line is gone by then.
    assert_received {:cleaned_up, []}
    stop(hd(held), :end)
    assert :stopped not in running()
  end

  test "a caller whose own limit runs out leaves the line" do
    for n <- 1..8, do: command(n)
    assert Git.within(50, fn -> CommandTurns.run(:git, fn -> :ran end) end) == :timeout
    assert lanes().git.waiting == []
  end

  @tag overdue: 600_000, timeout: 10_000
  test "a command run inside another, or by a task of it, shares its turn" do
    for n <- 1..7, do: command(n)

    assert CommandTurns.run(:git, fn ->
             command(:waits)

             task =
               Task.async(fn ->
                 CommandTurns.run(:git, fn -> CommandTurns.run(:git, fn -> 1 end) end)
               end)

             {CommandTurns.run(:git, fn -> 1 end), Task.await(task)}
           end) == {1, 1}

    assert :waits in running()
  end

  test "a command that raises gives its turn back" do
    assert_raise RuntimeError, fn -> CommandTurns.run(:git, fn -> raise "no" end) end
    assert catch_throw(CommandTurns.run(:gh, fn -> throw(:out) end)) == :out
    assert idle?()
  end

  @tag overdue: 0
  test "commands that hang stop counting" do
    test = self()
    hangs = fn n -> fn -> send(test, {:runs, n}) && Process.sleep(:infinity) end end

    for n <- 1..20,
        do: start_supervised!({Task, fn -> CommandTurns.run(:git, hangs.(n)) end}, id: n)

    for n <- 1..20, do: assert_receive({:runs, ^n}, 5_000)
  end

  test "those waiting run when the server goes away" do
    for n <- 1..9, do: command(n)
    assert 9 not in running()
    stop_supervised!(CommandTurns)
    assert_receive {:runs, 9}, 5_000
    assert CommandTurns.run(:git, fn -> :ran end) == :ran
  end

  test "a task a background sweep starts is background, and the mark ends with the sweep" do
    refute CommandTurns.background?()

    assert CommandTurns.background(fn ->
             CommandTurns.background(fn -> :nested end)
             Task.await(Task.async(&CommandTurns.background?/0))
           end)

    refute CommandTurns.background?()
  end

  test "commands that talk to a remote or run hooks take no turn" do
    for args <- [~w(fetch origin), ~w(-c a=b push), ~w(submodule update), ~w(-c a=b commit)],
        do: refute(Git.takes_turn?(args))

    for args <- [~w(status), ~w(-c a=b diff), ~w(--work-tree /x status), ~w(submodule status)],
        do: assert(Git.takes_turn?(args))
  end

  @tag :tmp_dir
  test "git and gh wait for a turn, and only then does their time limit start",
       %{tmp_dir: dir} do
    gh = Path.join(dir, "gh")
    File.write!(gh, "#!/bin/sh\necho out\n")
    File.chmod!(gh, 0o755)
    previous = Application.get_env(:hal_c2, :gh_command)
    Application.put_env(:hal_c2, :gh_command, gh)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :gh_command, previous),
        else: Application.delete_env(:hal_c2, :gh_command)
    end)

    gits = for n <- 1..8, do: command(n)
    ghs = for n <- 1..4, do: command({:gh, n}, :gh)

    # `version` needs no repository. Neither may take as long as it waits here.
    git = Task.async(fn -> Git.run(dir, ["version"], timeout: 10_000) end)

    asked =
      Task.async(fn ->
        HalC2.GitHub.gh(dir, ["--version"], host: "github.com", timeout: 10_000)
      end)

    # Fetches and commits go ahead meanwhile (this folder is no repository).
    assert {:ok, %{status: 128}} = Git.run(dir, ~w(commit -m x), env: [{"GIT_DIR", dir}])

    HalC2.Test.StateWait.until(
      CommandTurns,
      &(length(&1.kinds.git.waiting) == 1 and length(&1.kinds.gh.waiting) == 1),
      5_000
    )

    assert Task.yield(git, 0) == nil
    stop(hd(gits), :end)
    assert {:ok, %{status: 0, out: "git version" <> _}} = Task.await(git, 15_000)
    stop(hd(ghs), :end)
    assert {:ok, "out\n"} = Task.await(asked, 15_000)
  end
end
