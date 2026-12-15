defmodule HalC2.CodexBackgroundStopPropTest do
  @moduledoc """
  A state machine over the commands one Codex turn (`HalC2.Codex.ThreadRuntime`)
  leaves running in the background (Upstream #36501): the turn ends with three
  servers running, and then, in any order, the user (or HAL-C2) stops one on purpose
  (`HalC2.Codex.ThreadRuntime.stopping/2`, before the signal), even one already
  stopped or ended, and Codex reports one ended, with an exit code or none, even
  twice.

  The promise: Codex is woken once for each command that ended without being
  stopped on purpose, and never for one that was, nor twice for one command; every
  command that ended shows as ended.

  The turn runs on the fake app-server in `test/support/fake_codex.py`, which leaves
  a turn saying "wait" open; the test plays Codex's side itself.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-background-stop-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @commands ~w(srv-1 srv-2 srv-3)

  property "Codex is woken for a background command that ended, never one stopped on purpose",
    numtests: HalC2.Prop.numtests(20),
    max_size: 12 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        start()
        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()
        Application.delete_env(:hal_c2, :codex_command)

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  # A turn that leaves the three commands running in the background.
  defp start do
    home = HalC2.Prop.scratch_home("codex-background-stop")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Orchestration.Wake,
      HalC2.Mcp,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
        id: :pi_registry
      ),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings
    ])

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    selection = %{"instanceId" => "codex", "model" => "gpt-5.4"}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Codex",
        "modelSelection" => selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m1",
        "text" => "wait",
        "attachments" => [],
        "modelSelection" => selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    :ok =
      await_until(fn ->
        match?({_, %{turn: %{native_turn_id: id}}} when is_binary(id), runtime())
      end)

    {_, %{native_thread_id: thread, turn: %{native_turn_id: turn}}} = runtime()
    Process.put(:native_thread, thread)

    for {command, n} <- Enum.with_index(@commands) do
      notify("item/started", %{
        "turnId" => turn,
        "item" => %{
          "type" => "commandExecution",
          "id" => command,
          "command" => command,
          "processId" => "#{9000 + n}",
          "source" => "unifiedExecStartup",
          "status" => "inProgress"
        }
      })
    end

    notify("turn/completed", %{"turn" => %{"id" => turn, "status" => "completed"}})
    :ok = await_until(fn -> map_size(elem(runtime(), 1).background) == length(@commands) end)
  end

  # --- model ---------------------------------------------------------------------

  # Each command: :running, :stopping (stopped on purpose, not ended yet) or :ended.
  # woken: the commands Codex was told ended.
  def initial_state, do: %{commands: Map.new(@commands, &{&1, :running}), woken: []}

  def command(_state) do
    oneof([
      {:call, __MODULE__, :stop, [oneof(@commands)]},
      {:call, __MODULE__, :ended, [oneof(@commands), oneof([0, 1, 130, nil])]}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :stop, [command]}) do
    if state.commands[command] == :running,
      do: put_in(state.commands[command], :stopping),
      else: state
  end

  def next_state(state, _result, {:call, _, :ended, [command, _code]}) do
    case state.commands[command] do
      :running -> %{put_in(state.commands[command], :ended) | woken: state.woken ++ [command]}
      :stopping -> put_in(state.commands[command], :ended)
      :ended -> state
    end
  end

  def postcondition(state, call, observed) do
    after_state = next_state(state, nil, call)

    ended =
      for {command, :ended} <- after_state.commands, into: MapSet.new(), do: command

    observed.woken == Enum.sort(after_state.woken) and
      MapSet.subset?(ended, observed.ended)
  end

  # --- commands ------------------------------------------------------------------

  def stop(command) do
    :ok = HalC2.Codex.ThreadRuntime.stopping(@tid, command)
    observed()
  end

  def ended(command, code) do
    notify("item/completed", %{
      "item" => %{
        "type" => "commandExecution",
        "id" => command,
        "command" => command,
        "status" => if(code == 0, do: "completed", else: "failed"),
        "exitCode" => code,
        "aggregatedOutput" => ""
      }
    })

    settle_runtime()
    observed()
  end

  # --- observing -----------------------------------------------------------------

  # The commands Codex was woken for (by its wake's notification detail), and the
  # commands whose rows ended.
  defp observed do
    settle_runtime()
    HalC2.Orchestration.Wake.drain()
    state = current(@tid)

    woken =
      for %{"notification" => %{"source" => %{"kind" => "background_command"}} = n} <-
            StreamState.list(state, "message"),
          do: n["detail"]

    ended =
      for %{"nativeItemRef" => %{"nativeId" => command}, "status" => status} <-
            StreamState.list(state, "turn-item"),
          command in @commands,
          status != "running",
          into: MapSet.new(),
          do: command

    %{woken: Enum.sort(woken), ended: ended}
  end

  defp notify(method, params) do
    {pid, runtime} = runtime()
    params = Map.put_new(params, "threadId", Process.get(:native_thread))
    send(pid, {:json_rpc, runtime.conn, {:notification, method, params}})
  end

  defp settle_runtime do
    case runtime() do
      {pid, _} -> GenServer.call(pid, :settle)
      nil -> :ok
    end
  end

  defp runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] -> {pid, :sys.get_state(pid)}
      [] -> nil
    end
  end

  defp await_until(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms

    if fun.() do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_until(fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
      end
    end
  end

  defp current(tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))
end
