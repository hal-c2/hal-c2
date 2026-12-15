defmodule HalC2.CodexOverloadRetryPropTest do
  @moduledoc """
  A state machine over one Codex thread (`HalC2.Codex.ThreadRuntime`) whose turns
  Codex may end because its servers are overloaded (upstream #25611): a turn may
  complete or end overloaded; an overloaded one waits for its retry, which the test
  fires (the runtime's timer is off), may fire again late with a hold already spent,
  or which the user stops; and Codex may stay overloaded, so that the retried turns
  end overloaded too, or recover.

  The promise: an overloaded turn's run keeps running while it waits, retried in the
  same Codex conversation without the message sent again, at most five times with a
  wait of 2 to 30 seconds before each, the thread's retry item counting the attempts;
  the sixth overload fails the run. A retry that comes due after the run was stopped,
  or retried already, starts nothing, and a stop while it waits ends the run
  interrupted without starting a turn.

  Turns run on the fake app-server in `test/support/fake_codex.py`, which leaves a
  turn saying "wait" open, completes one with no input at once, and ends every turn
  overloaded while the file FAKE_CODEX_OVERLOADED names exists.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-overload-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @selection %{"instanceId" => "codex", "model" => "gpt-5.4"}

  property "an overloaded Codex turn is retried in its run at most five times",
    numtests: HalC2.Prop.numtests(20),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        overloaded = start()
        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()
        HalC2.Prop.restore_env()
        File.rm(overloaded)

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("codex-overload")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    overloaded = Path.join(home, "codex-overloaded")
    HalC2.Prop.put_env(:codex_command, ["python3", "-u", @fake_codex])
    HalC2.Prop.put_env(:codex_overload_retry_timer, :manual)
    HalC2.Prop.put_system_env("FAKE_CODEX_OVERLOADED", overloaded)
    HalC2.Prop.put_system_env("FAKE_CODEX_TRACE", Path.join(home, "trace.jsonl"))
    Process.put(:trace, Path.join(home, "trace.jsonl"))
    Process.put(:overloaded_file, overloaded)
    Process.put(:spent_holds, [])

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

    overloaded
  end

  # --- model ---------------------------------------------------------------------

  # phase: :idle between runs, :running while a turn Codex has not ended is open,
  # :waiting while an overloaded turn waits for its retry; attempts: the retries the
  # latest run has waited for; overloaded: whether Codex ends every turn overloaded;
  # ended: how the latest run ended; spent: whether a retry hold has been used up.
  def initial_state,
    do: %{phase: :idle, attempts: 0, overloaded: false, ended: nil, spent: false}

  def command(state) do
    frequency(
      [
        {1, {:call, __MODULE__, :overload, [not state.overloaded]}},
        {1, {:call, __MODULE__, :stale_retry, []}}
      ] ++ phase_commands(state.phase, state.overloaded)
    )
  end

  defp phase_commands(:idle, overloaded),
    do: [{3, {:call, __MODULE__, :turn, [overloaded]}}]

  defp phase_commands(:running, _overloaded),
    do: [
      {3, {:call, __MODULE__, :end_overloaded, []}},
      {1, {:call, __MODULE__, :complete, []}}
    ]

  defp phase_commands(:waiting, overloaded),
    do: [{4, {:call, __MODULE__, :retry, [overloaded]}}, {1, {:call, __MODULE__, :stop, []}}]

  def precondition(state, {:call, _, :turn, [overloaded]}),
    do: state.phase == :idle and overloaded == state.overloaded

  def precondition(state, {:call, _, :end_overloaded, []}), do: state.phase == :running
  def precondition(state, {:call, _, :complete, []}), do: state.phase == :running

  def precondition(state, {:call, _, :retry, [overloaded]}),
    do: state.phase == :waiting and overloaded == state.overloaded

  def precondition(state, {:call, _, :stop, []}), do: state.phase == :waiting
  def precondition(state, {:call, _, :stale_retry, []}), do: state.spent
  def precondition(state, {:call, _, :overload, [on]}), do: on != state.overloaded

  def next_state(state, _result, {:call, _, :overload, [on]}), do: %{state | overloaded: on}

  # A turn Codex ends overloaded at once waits for its first retry.
  def next_state(state, _result, {:call, _, :turn, [_]}) do
    if state.overloaded,
      do: %{state | phase: :waiting, attempts: 1, ended: nil},
      else: %{state | phase: :running, attempts: 0, ended: nil}
  end

  def next_state(state, _result, {:call, _, :end_overloaded, []}),
    do: overloaded(state)

  def next_state(state, _result, {:call, _, :complete, []}),
    do: %{state | phase: :idle, ended: "completed"}

  # The retried turn has no input, which Codex completes, unless it is still
  # overloaded.
  def next_state(state, _result, {:call, _, :retry, [_]}) do
    state = %{state | spent: true}

    if state.overloaded,
      do: overloaded(state),
      else: %{state | phase: :idle, ended: "completed"}
  end

  def next_state(state, _result, {:call, _, :stop, []}),
    do: %{state | phase: :idle, ended: "interrupted", spent: true}

  def next_state(state, _result, {:call, _, :stale_retry, []}), do: state

  defp overloaded(%{attempts: attempts} = state) when attempts < 5,
    do: %{state | phase: :waiting, attempts: attempts + 1}

  defp overloaded(state), do: %{state | phase: :idle, ended: "failed"}

  def postcondition(_state, {:call, _, :overload, [_]}, seen), do: seen == :ok

  def postcondition(state, {:call, _, _, _} = call, seen),
    do: seen == expected(state, next_state(state, nil, call), call)

  # What the thread shows: the latest run's status, the retry item's attempt and its
  # wait while one is pending, and the turn/starts Codex was sent in the run.
  defp expected(before, after_, call) do
    %{
      status: status(after_),
      waiting: after_.phase == :waiting,
      attempt: if(after_.phase == :waiting, do: after_.attempts),
      delay_in_range: true,
      starts: starts(before, after_, call)
    }
  end

  defp status(%{phase: :idle, ended: ended}), do: ended
  defp status(_state), do: "running"

  # Each retry is one turn/start, the run's first one more; nothing else starts one.
  defp starts(_before, _after, {:call, _, :turn, [_]}), do: 1
  defp starts(_before, _after, {:call, _, :retry, [_]}), do: 1
  defp starts(_before, _after, _call), do: 0

  # --- commands ------------------------------------------------------------------

  def overload(true), do: File.write!(Process.get(:overloaded_file), "")
  def overload(false), do: File.rm!(Process.get(:overloaded_file))

  # Codex ends the turn overloaded at once when `overloaded`, else leaves it open.
  def turn(overloaded) do
    count = turn_starts()

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{System.unique_integer([:positive])}",
        "text" => "wait for it",
        "attachments" => [],
        "modelSelection" => @selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_until(fn -> turn_starts() > count end, "no turn/start")
    await_until(fn -> ended?(overloaded) end, "the turn never settled")
    observed(count)
  end

  def end_overloaded do
    count = turn_starts()
    {_, runtime} = runtime()

    notify("turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{
        "id" => runtime.turn.native_turn_id,
        "status" => "failed",
        "error" => %{
          "message" => "Our servers are overloaded.",
          "codexErrorInfo" => "serverOverloaded"
        }
      }
    })

    settle()
    observed(count)
  end

  def complete do
    count = turn_starts()
    {_, runtime} = runtime()

    notify("turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    settle()
    observed(count)
  end

  # The retried turn has no input: Codex completes it, or ends it overloaded again.
  def retry(overloaded) do
    count = turn_starts()
    {pid, %{overload: %{hold: hold}}} = runtime()
    Process.put(:spent_holds, [hold | Process.get(:spent_holds)])
    send(pid, {:overload_retry, hold})
    await_until(fn -> turn_starts() > count end, "the retry sent no turn/start")
    await_until(fn -> ended?(overloaded) end, "the retry never settled")
    observed(count)
  end

  def stop do
    count = turn_starts()
    {pid, %{overload: %{hold: hold}}} = runtime()
    Process.put(:spent_holds, [hold | Process.get(:spent_holds)])
    :ok = GenServer.call(pid, :interrupt)
    settle()
    observed(count)
  end

  # Every retry hold already used up comes due again.
  def stale_retry do
    count = turn_starts()
    {pid, _} = runtime()
    for hold <- Process.get(:spent_holds), do: send(pid, {:overload_retry, hold})
    settle()
    observed(count)
  end

  # --- the real side ---------------------------------------------------------------

  defp observed(count) do
    {_, runtime} = runtime()
    state = current()

    status =
      case runtime.turn do
        nil ->
          await_ended(runtime.last_run)

        %{ids: %{run: run}} ->
          state |> StreamState.get("run") |> get_in([run, "status"])
      end

    retry =
      with %{item: native} <- runtime.overload,
           %{id: id} <- runtime.items[native],
           do: StreamState.get(state, "turn-item")[id]["retry"]

    %{
      status: status,
      waiting: runtime.overload != nil and runtime.overload.hold != nil,
      attempt: retry && retry["attempt"],
      delay_in_range: retry == nil or retry["retryDelayMs"] in 2_000..30_000,
      starts: turn_starts() - count
    }
  end

  # A run that ended reads as it ended once the stream has it.
  defp await_ended(run) do
    read = fn -> current() |> StreamState.get("run") |> get_in([run, "status"]) end
    await_until(fn -> read.() not in [nil, "running", "starting"] end, "the run never ended")
    read.()
  end

  # Whether the turn Codex was sent has got as far as it goes: waiting for a retry
  # (or failed) when Codex is overloaded, else open (a "wait" turn) or ended.
  defp ended?(overloaded) do
    case runtime() do
      {_, %{turn: nil}} -> true
      {_, %{overload: %{hold: hold}}} when hold != nil -> overloaded
      {_, %{turn: %{native_turn_id: id}, overload: nil}} -> is_binary(id) and not overloaded
      _ -> false
    end
  end

  # The turn/starts the fake app-server has been sent, from its trace.
  defp turn_starts do
    case File.read(Process.get(:trace)) do
      {:ok, trace} -> trace |> String.split("\n") |> Enum.count(&(&1 =~ ~s("turn/start")))
      {:error, _} -> 0
    end
  end

  defp notify(method, params) do
    {pid, runtime} = runtime()
    send(pid, {:json_rpc, runtime.conn, {:notification, method, params}})
  end

  defp settle do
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

  defp await_until(fun, what, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms

    if fun.() do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_until(fun, what, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "timed out: #{what}"
      end
    end
  end

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end
