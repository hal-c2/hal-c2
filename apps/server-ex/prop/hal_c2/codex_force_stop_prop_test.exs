defmodule HalC2.CodexForceStopPropTest do
  @moduledoc """
  A state machine over the user's Stop and Force stop of a Codex turn
  (`HalC2.Codex.ThreadRuntime`, `run.force-stop`, upstream #36331): the user stops the
  running turn, which Codex ends, or acknowledges and keeps running; past the stop's
  deadline the run says the stop went unanswered (`stopUnansweredAt`), which offers
  Force stop. Codex may still end the turn late, or the user forces it.

  The promise: a stopped turn stays running, its run not reported stopped, until Codex
  ends it or the user forces it; it is marked unanswered only once its deadline passes
  with Codex silent. Either end is the run's interrupted end, said once: "Stopped by
  user" when Codex ended it, "Force stopped by user" when forced. A Force stop takes the
  thread's app-server with it, so the next message runs on a fresh one; after Codex's
  own end the next message runs on the same.

  The turn runs on the fake app-server in `test/support/fake_codex.py`, which leaves a
  turn saying "wait" open and, while a file exists, acknowledges a stop and keeps the
  turn.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-force-stop"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @selection %{"instanceId" => "codex", "model" => "gpt-5.4"}

  property "a stopped Codex turn ends only as Codex or the user's Force stop ends it",
    numtests: HalC2.Prop.numtests(20),
    max_size: 10 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        {history, state, result} =
          try do
            start()
            run_commands(__MODULE__, cmds)
          after
            HalC2.Prop.stop_services()
          end

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("codex-force-stop")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    ignore = Path.join(home, "ignore-interrupt")
    Process.put(:ignore_interrupt, ignore)
    codex = Path.join(home, "codex")

    File.write!(codex, """
    #!/bin/sh
    FAKE_CODEX_IGNORE_INTERRUPT_FILE=#{ignore} exec python3 -u #{@fake_codex} "$@"
    """)

    File.chmod!(codex, 0o755)
    HalC2.Prop.put_env(:codex_command, [codex])
    HalC2.Prop.put_env(:codex_interrupt_deadline_ms, 100)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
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

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Codex",
        "modelSelection" => @selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    Process.put(:messages, 0)
    send_message(nil)
  end

  # --- model ---------------------------------------------------------------------

  # phase: :running, :stopping (stopped, Codex silent, deadline not yet seen),
  # :unanswered (the deadline passed), :ended (Codex ended it), :forced.
  def initial_state, do: %{phase: :running}

  def command(%{phase: :running}),
    do: {:call, __MODULE__, :stop, [oneof([:honoured, :ignored])]}

  def command(%{phase: :stopping}),
    do:
      frequency([
        {3, {:call, __MODULE__, :deadline, []}},
        {1, {:call, __MODULE__, :late_end, [oneof([:completed, :interrupted])]}},
        {1, {:call, __MODULE__, :force_stop, []}}
      ])

  def command(%{phase: :unanswered}),
    do:
      oneof([
        {:call, __MODULE__, :late_end, [oneof([:completed, :interrupted])]},
        {:call, __MODULE__, :force_stop, []}
      ])

  def command(%{phase: phase}) when phase in [:ended, :forced],
    do: {:call, __MODULE__, :next_message, []}

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :stop, [:honoured]}), do: %{state | phase: :ended}
  def next_state(state, _result, {:call, _, :stop, [:ignored]}), do: %{state | phase: :stopping}
  def next_state(state, _result, {:call, _, :deadline, []}), do: %{state | phase: :unanswered}
  def next_state(state, _result, {:call, _, :late_end, _}), do: %{state | phase: :ended}
  def next_state(state, _result, {:call, _, :force_stop, []}), do: %{state | phase: :forced}
  def next_state(state, _result, {:call, _, :next_message, []}), do: %{state | phase: :running}

  def postcondition(_state, {:call, _, :stop, [:honoured]}, seen),
    do: ended?(seen, "Stopped by user")

  # Codex silent: the run still runs, and is not said to be unanswered before its
  # deadline has had time to pass.
  def postcondition(_state, {:call, _, :stop, [:ignored]}, seen),
    do: seen.run == "running" and seen.results == [] and seen.runtime?

  def postcondition(_state, {:call, _, :deadline, []}, seen),
    do: seen.run == "running" and seen.unanswered and seen.results == [] and seen.runtime?

  def postcondition(_state, {:call, _, :late_end, _}, seen),
    do: ended?(seen, "Stopped by user") and seen.runtime?

  def postcondition(_state, {:call, _, :force_stop, []}, seen),
    do: ended?(seen, "Force stopped by user") and not seen.runtime?

  def postcondition(state, {:call, _, :next_message, []}, seen),
    do:
      seen.run == "running" and not seen.unanswered and
        seen.fresh == (state.phase == :forced)

  defp ended?(seen, said),
    do: seen.run == "interrupted" and not seen.unanswered and seen.results == [said]

  # --- commands --------------------------------------------------------------------

  def stop(how) do
    ignore = Process.get(:ignore_interrupt)
    if how == :ignored, do: File.write!(ignore, ""), else: File.rm(ignore)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => @tid,
        "runId" => Process.get(:run)
      })

    if how == :honoured,
      do: await_until(fn -> observed().run != "running" end),
      else: settle_runtime()

    observed()
  end

  def deadline do
    await_until(fn -> observed().unanswered end)
    observed()
  end

  # Codex ends the stopped turn after all, as it says.
  def late_end(kind) do
    {pid, runtime} = runtime()

    send(
      pid,
      {:json_rpc, runtime.conn,
       {:notification, "turn/completed",
        %{"turn" => %{"id" => Process.get(:native_turn), "status" => Atom.to_string(kind)}}}}
    )

    await_until(fn -> observed().run != "running" end)
    settle_runtime()
    observed()
  end

  def force_stop do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "run.force-stop",
        "threadId" => @tid,
        "runId" => Process.get(:run)
      })

    observed()
  end

  def next_message do
    File.rm(Process.get(:ignore_interrupt))
    send_message(Process.get(:run))
    observed()
  end

  # A message that opens a turn and leaves it running; `fresh` in what is observed
  # after says whether it runs on another app-server than the turn before.
  defp send_message(previous) do
    before = runtime()
    n = Process.get(:messages) + 1
    Process.put(:messages, n)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => "wait for it",
        "attachments" => [],
        "modelSelection" => @selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_until(fn ->
      case runtime() do
        {_, %{turn: %{native_turn_id: turn, ids: %{run: run}}}}
        when is_binary(turn) and run != previous ->
          Process.put(:native_turn, turn)
          Process.put(:run, run)
          observed().run == "running"

        _ ->
          false
      end
    end)

    {_, %{conn: conn}} = runtime()
    Process.put(:fresh, before == nil or elem(before, 1).conn != conn)
  end

  # --- observation -------------------------------------------------------------------

  defp observed do
    state = current()
    run = StreamState.get(state, "run")[Process.get(:run)]

    results =
      for item <- StreamState.list(state, "turn-item"),
          item["runId"] == run["id"] and item["type"] == "run_interrupt_result",
          do: item["message"]

    %{
      run: run["status"],
      unanswered: HalC2.Projection.Shell.thread_shell(state)["stopUnansweredAt"] != nil,
      results: results,
      runtime?: runtime() != nil,
      fresh: Process.get(:fresh)
    }
  end

  defp settle_runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] -> GenServer.call(pid, :settle)
      [] -> :ok
    end
  catch
    :exit, _ -> :ok
  end

  defp runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] -> {pid, :sys.get_state(pid)}
      [] -> nil
    end
  catch
    :exit, _ -> nil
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

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end
