defmodule HalC2.CodexForceStopPropTest do
  @moduledoc """
  A state machine over the user's Stop and Force stop of a Codex turn
  (`HalC2.Codex.ThreadRuntime`, `run.force-stop`, upstream #36331): the user stops the
  running turn, which Codex ends, or acknowledges and keeps running; past the stop's
  deadline the stop is marked unanswered (`unresponsiveAt`), which offers Force stop.
  Codex may still end the turn late, or the user forces it. The user may queue a message
  meanwhile.

  The promise: a stopped turn stays running, its run not reported stopped, until Codex
  ends it or the user forces it; it is marked unanswered only once its deadline passes
  with Codex silent. Either end is the run's interrupted end, said once: "Stopped by
  user" when Codex ended it, "Force stopped by user" when forced. A Force stop takes the
  thread's app-server with it, so the next message runs on a fresh one; after Codex's
  own end the next message runs on the same. A message queued while the turn was stopping
  runs by itself once Codex ends it; a Force stop holds it, as any stop holds what is
  queued, until the user's next message has had its turn.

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
  @wait_ms HalC2.Test.Wait.ms()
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
    # The runtime's own deadline passes before the stop is marked unanswered, as by default.
    HalC2.Prop.put_env(:codex_interrupt_deadline_ms, 50)
    HalC2.Prop.put_env(:stop_unanswered_ms, 250)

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

    Process.delete(:waiting)
    Process.put(:messages, 0)
    send_message(nil)
  end

  # --- model ---------------------------------------------------------------------

  # phase: :running, :stopping (stopped, Codex silent, deadline not yet seen),
  # :unanswered (the deadline passed), :ended (Codex ended it), :forced. queued: a message
  # that waits for the running turn (`:waiting`), or that a stop holds (`:held`), or nil.
  def initial_state, do: %{phase: :running, queued: nil}

  def command(%{phase: :running}),
    do: {:call, __MODULE__, :stop, [frequency([{1, :honoured}, {3, :ignored}])]}

  def command(%{phase: phase}) when phase in [:ended, :forced],
    do: {:call, __MODULE__, :next_message, []}

  def command(state) do
    ends = [
      {2, {:call, __MODULE__, :late_end, [oneof([:completed, :interrupted])]}},
      {2, {:call, __MODULE__, :force_stop, []}}
    ]

    deadline =
      if state.phase == :stopping, do: [{3, {:call, __MODULE__, :deadline, []}}], else: []

    queue = if state.queued, do: [], else: [{3, {:call, __MODULE__, :queue, []}}]
    frequency(ends ++ deadline ++ queue)
  end

  def precondition(state, {:call, _, :stop, _}), do: state.phase == :running
  def precondition(state, {:call, _, :deadline, []}), do: state.phase == :stopping

  def precondition(state, {:call, _, :queue, []}),
    do: state.phase in [:stopping, :unanswered] and state.queued == nil

  def precondition(state, {:call, _, fun, _}) when fun in [:late_end, :force_stop],
    do: state.phase in [:stopping, :unanswered]

  def precondition(state, {:call, _, :next_message, []}), do: state.phase in [:ended, :forced]

  def next_state(state, _result, {:call, _, :stop, [how]}),
    do: hold(%{state | phase: if(how == :honoured, do: :ended, else: :stopping)})

  def next_state(state, _result, {:call, _, :deadline, []}), do: %{state | phase: :unanswered}
  def next_state(state, _result, {:call, _, :queue, []}), do: %{state | queued: :waiting}

  # The message that waited runs.
  def next_state(%{queued: :waiting}, _result, {:call, _, :late_end, _}), do: initial_state()
  def next_state(state, _result, {:call, _, :late_end, _}), do: %{state | phase: :ended}
  def next_state(state, _result, {:call, _, :force_stop, []}), do: hold(%{state | phase: :forced})

  # Releases a held message, which waits behind this one.
  def next_state(state, _result, {:call, _, :next_message, []}),
    do: %{state | phase: :running, queued: state.queued && :waiting}

  defp hold(state), do: %{state | queued: state.queued && :held}

  def postcondition(state, call, seen) do
    now = next_state(state, seen, call)

    seen.queued == if(now.queued, do: 1, else: 0) and shown?(call, state, seen)
  end

  defp shown?({:call, _, :stop, [:honoured]}, _state, seen), do: ended?(seen, "Stopped by user")

  # Codex silent: the run still runs.
  defp shown?({:call, _, :stop, [:ignored]}, _state, seen), do: runs_on?(seen)
  defp shown?({:call, _, :deadline, []}, _state, seen), do: runs_on?(seen) and seen.unanswered
  defp shown?({:call, _, :queue, []}, _state, seen), do: runs_on?(seen)

  defp shown?({:call, _, :late_end, _}, state, seen) do
    next = if state.queued == :waiting, do: {"running", false}
    ended?(seen, "Stopped by user") and seen.runtime? and seen.next == next
  end

  defp shown?({:call, _, :force_stop, []}, _state, seen),
    do: ended?(seen, "Force stopped by user") and not seen.runtime?

  defp shown?({:call, _, :next_message, []}, state, seen),
    do: runs_on?(seen) and not seen.unanswered and seen.fresh == (state.phase == :forced)

  defp runs_on?(seen), do: seen.run == "running" and seen.results == [] and seen.runtime?
  defp ended?(seen, said), do: seen.run == "interrupted" and seen.results == [said]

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

  # The user queues a message behind the stopping turn.
  def queue do
    dispatch_message("queue_after_active")
    Process.put(:waiting, true)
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
    ended = observed()

    # The message that waited for this end runs by itself (`next`).
    if Process.delete(:waiting) do
      await_running(runtime, Process.get(:run))
      now = observed()
      %{ended | next: {now.run, now.fresh}, queued: now.queued}
    else
      ended
    end
  end

  def force_stop do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "run.force-stop",
        "threadId" => @tid,
        "runId" => Process.get(:run)
      })

    # What waited is held now.
    Process.delete(:waiting)
    observed()
  end

  def next_message do
    File.rm(Process.get(:ignore_interrupt))
    send_message(Process.get(:run))
    observed()
  end

  # A message that opens a turn and leaves it running.
  defp send_message(previous) do
    before = with {_, state} <- runtime(), do: state
    dispatch_message("start_immediately")
    await_running(before, previous)
  end

  defp dispatch_message(mode) do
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
        "dispatchMode" => %{"type" => mode}
      })
  end

  # Waits for a turn of another run than `previous`. `fresh` in what is observed after says
  # whether it runs on another app-server than `before`, the runtime's state then.
  defp await_running(before, previous) do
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
    Process.put(:fresh, before == nil or before.conn != conn)
  end

  # --- observation -------------------------------------------------------------------

  defp observed do
    state = current()
    run = StreamState.get(state, "run")[Process.get(:run)]

    request =
      StreamState.get(state, "turn-item")["turn-item:run:#{run["id"]}:signal:interrupt-request"]

    results =
      for item <- StreamState.list(state, "turn-item"),
          item["runId"] == run["id"] and item["type"] == "run_interrupt_result",
          do: item["message"]

    %{
      run: run["status"],
      unanswered: request["unresponsiveAt"] != nil,
      results: results,
      queued: state |> StreamState.list("run") |> Enum.count(&(&1["status"] == "queued")),
      runtime?: runtime() != nil,
      fresh: Process.get(:fresh),
      next: nil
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
