defmodule HalC2.SettleActionPropTest do
  @moduledoc """
  A state machine over `HalC2.Orchestration.SettleAction`
  (`features/files/project-scripts-and-actions.feature`): one thread in a worktree of its
  own, its terminals, and the settles, by the user or said again by whatever else.

  The model keeps whether the thread is settled, how often its settle action has run, and
  which terminals run for an action that stops on settle. Then:

  - the action runs once each time the thread settles, and never for a settle said again,
    several at once or after the MC restarted;
  - a settle ends exactly the terminals opened for an action that stops then. One the user
    opened, restarted, or uses for something else since stays;
  - no terminal of the action's own is left, so storage cleanup may take the worktree.

  Real shells run, so there are few cases.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration
  alias HalC2.Terminal

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "settle-prop"
  @terminals ~w(one two)

  property "a settle runs the action once and stops only what was opened to stop then",
    numtests: HalC2.Prop.numtests(20),
    max_size: 16 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("settle-action")
            HalC2.Prop.put_system_env("SHELL", "/bin/sh")
            # A shell is never idle for long enough to be closed as one.
            HalC2.Prop.put_env(:terminal_quiet_ms, 3_600_000)
            HalC2.Prop.put_env(:local_servers_stop_ms, 200)

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Settings,
              HalC2.WorkspaceLease,
              HalC2.Streams,
              HalC2.Shell,
              registry(HalC2.Codex.Registry),
              registry(HalC2.Claude.Registry),
              registry(HalC2.Acp.Registry),
              registry(HalC2.Vcs.Registry),
              registry(Terminal.Registry),
              {DynamicSupervisor, name: Terminal.Supervisor, strategy: :one_for_one},
              Terminal.Hub
            ])

            world(home)
            {history, state, result} = run_commands(__MODULE__, cmds)
            Terminal.close(%{"threadId" => @thread})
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

  # --- model ----------------------------------------------------------------------

  # open: each running terminal, and whether it stops when the thread settles.
  def initial_state, do: %{settled: false, runs: 0, open: %{}}

  def command(state) do
    frequency(
      [
        {4, {:call, __MODULE__, :open, [elements(@terminals), boolean()]}},
        {2, {:call, __MODULE__, :say_again, [integer(1, 3)]}},
        {1, {:call, __MODULE__, :mc_restarts, []}},
        {4, {:call, __MODULE__, if(state.settled, do: :unsettle, else: :settle), []}}
      ] ++
        if(state.open == %{},
          do: [],
          else: [
            {1, {:call, __MODULE__, :restart, [elements(Map.keys(state.open))]}},
            {1, {:call, __MODULE__, :use_for_else, [elements(Map.keys(state.open))]}}
          ]
        )
    )
  end

  def precondition(state, {:call, _, :open, [id, _]}), do: not is_map_key(state.open, id)
  def precondition(state, {:call, _, :settle, []}), do: not state.settled
  def precondition(state, {:call, _, :unsettle, []}), do: state.settled

  def precondition(state, {:call, _, name, [id]}) when name in [:restart, :use_for_else],
    do: is_map_key(state.open, id)

  def precondition(_state, _call), do: true

  def next_state(state, _, {:call, _, :open, [id, stops?]}), do: put_in(state.open[id], stops?)

  def next_state(state, _, {:call, _, name, [id]}) when name in [:restart, :use_for_else],
    do: put_in(state.open[id], false)

  def next_state(state, _, {:call, _, :settle, []}),
    do: stopped(%{state | settled: true, runs: state.runs + 1})

  def next_state(state, _, {:call, _, :unsettle, []}), do: %{state | settled: false}
  def next_state(state, _, {:call, _, :mc_restarts, []}), do: %{state | open: %{}}

  # Said of a settled thread, it still stops what was opened to stop then.
  def next_state(%{settled: true} = state, _, {:call, _, :say_again, _}), do: stopped(state)
  def next_state(state, _, _call), do: state

  defp stopped(state),
    do: %{state | open: Map.reject(state.open, fn {_id, stops?} -> stops? end)}

  def postcondition(state, call, {runs, open}) do
    after_ = next_state(state, nil, call)
    runs == after_.runs and open == Enum.sort(Map.keys(after_.open))
  end

  # --- commands: each answers with how often the action ran and what is open ---------

  def open(id, stops?) do
    input = if stops?, do: %{"stopOnSettle" => true}, else: %{}
    {:ok, %{"status" => "running"}} = Terminal.open(Map.merge(terminal(id), input))
    seen()
  end

  def restart(id) do
    {:ok, %{"status" => "running"}} = Terminal.restart(terminal(id))
    seen()
  end

  def use_for_else(id) do
    {:ok, _} = Terminal.open(Map.put(terminal(id), "stopOnSettle", false))
    seen()
  end

  def settle, do: organize("thread.settle")
  def unsettle, do: organize("thread.unsettle")

  def say_again(times) do
    for _ <- 1..times, do: :ok = Orchestration.thread_settled(@thread)
    seen()
  end

  def mc_restarts do
    HalC2.Prop.restart_service(Terminal.Supervisor)
    seen()
  end

  defp organize(type) do
    {:ok, _} = Orchestration.dispatch(%{"type" => type, "threadId" => @thread})
    seen()
  end

  defp seen do
    drain()

    open =
      Registry.select(Terminal.Registry, [{{{@thread, :"$1"}, :_, :_}, [], [:"$1"]}])

    runs =
      case File.read(Path.join(Application.fetch_env!(:hal_c2, :home), "ran")) do
        {:ok, text} -> length(String.split(text, "\n", trim: true))
        {:error, :enoent} -> 0
      end

    {runs, Enum.sort(open)}
  end

  # What follows a settle runs under `HalC2.Streams.Tasks`, started as the settle answers.
  defp drain do
    case Task.Supervisor.children(HalC2.Streams.Tasks) do
      [] ->
        :ok

      tasks ->
        for ref <- Enum.map(tasks, &Process.monitor/1),
            do: assert_receive({:DOWN, ^ref, _, _, _}, 60_000)

        drain()
    end
  end

  defp terminal(id) do
    cwd = Path.join(Application.fetch_env!(:hal_c2, :home), "worktree")
    %{"threadId" => @thread, "terminalId" => id, "cwd" => cwd, "worktreePath" => cwd}
  end

  defp registry(name), do: Supervisor.child_spec({Registry, keys: :unique, name: name}, id: name)

  defp world(home) do
    repo = Path.join(home, "repo")
    worktree = Path.join(home, "worktree")
    File.mkdir_p!(repo)
    git(repo, ~w(init -q -b main))
    git(repo, ~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m init))
    git(repo, ["worktree", "add", "-q", "-b", "work", worktree])

    create = %{"type" => "project.create", "projectId" => "p1", "workspaceRoot" => repo}
    {:ok, _} = HalC2.Projects.mutate(create, trusted: true)

    action = %{
      "id" => "teardown",
      "name" => "Teardown",
      "command" => "echo ran >> '#{Path.join(home, "ran")}'",
      "icon" => "play",
      "runOnWorktreeCreate" => false,
      "runOnSettle" => true
    }

    update = %{"type" => "project.update", "projectId" => "p1", "scripts" => [action]}
    {:ok, _} = HalC2.Projects.mutate(update)

    thread = %{
      "id" => @thread,
      "projectId" => "p1",
      "title" => "Settles",
      "worktreePath" => worktree,
      "createdAt" => "2026-01-01T00:00:00.000Z"
    }

    {:ok, _} = HalC2.Streams.commit(@thread, :thread, [{"thread", @thread, %{"s" => thread}}])
    for id <- ["p1", @thread], do: :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
  end

  defp git(cwd, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true, env: env)
  end
end
