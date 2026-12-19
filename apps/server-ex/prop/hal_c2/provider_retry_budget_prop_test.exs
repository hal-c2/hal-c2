defmodule HalC2.ProviderRetryBudgetPropTest do
  @moduledoc """
  A state machine over one Codex thread (`HalC2.Codex.ThreadRuntime`) whose turns
  announce provider retries (`TurnWriter.retrying/2`): more retry notices, the reply
  starting, the retry budget running out (its `{:retry_deadline, token}` fired in place
  of its timer), a deadline that is not the open window's, the turn ending completed or
  failed, and the user stopping it.

  The promise: a turn's retries share one window, opened by the first notice and kept,
  deadline and all, by the later ones; the reply starting closes it and the retry reads
  "Provider recovered"; a deadline for the open window fails the turn with the retry's
  own failure, which a retry of the turn would not mend, while any other deadline
  changes nothing; and the turn's one retry entry says how its retrying ended. A turn
  whose latest notice was a 429 Too Many Requests fails at its deadline as a usage limit
  (upstream #33130); any other fails as the provider error it was.

  Turns run on the fake app-server in `test/support/fake_codex.py`, which leaves a
  turn saying "wait" open and ends it as interrupted when it is stopped.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @selection %{"instanceId" => "codex", "model" => "gpt-5.4"}

  property "a provider retry fails its turn only once its budget runs out unrecovered",
    numtests: HalC2.Prop.numtests(20),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            HalC2.Prop.restore_env()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("provider-retry-budget")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    HalC2.Prop.put_env(:codex_command, ["python3", "-u", @fake_codex])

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
  end

  # --- model ---------------------------------------------------------------------

  # running: whether a turn is open; window: whether its retry window is open; entry:
  # the latest turn's retry entry as {status, title}, nil before it retried; run: how
  # the latest run ended, nil while it runs; spent: whether its retry budget ended it;
  # limited: whether the latest retry notice was a 429.
  def initial_state,
    do: %{running: false, window: false, entry: nil, run: nil, spent: false, limited: false}

  def command(%{running: false}), do: {:call, __MODULE__, :turn, []}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :retry, [oneof([503, 429])]}},
      {2, {:call, __MODULE__, :reply, []}},
      {2, {:call, __MODULE__, :deadline, []}},
      {1, {:call, __MODULE__, :stale_deadline, []}},
      {1, {:call, __MODULE__, :end_turn, [oneof([:completed, :failed])]}},
      {1, {:call, __MODULE__, :stop, []}}
    ])
  end

  def precondition(state, {:call, _, :turn, []}), do: not state.running
  def precondition(state, {:call, _, _, _}), do: state.running

  def next_state(_state, _result, {:call, _, :turn, []}),
    do: initial_state() |> Map.put(:running, true)

  def next_state(state, _result, {:call, _, :retry, [status]}),
    do: %{state | window: true, entry: {"running", "Provider retry"}, limited: status == 429}

  def next_state(%{window: true} = state, _result, {:call, _, :reply, []}),
    do: %{state | window: false, entry: {"completed", "Provider recovered"}}

  def next_state(%{window: true} = state, _result, {:call, _, :deadline, []}) do
    title = if state.limited, do: "Usage limit reached", else: "Provider error"
    %{ended(state, "failed", {"failed", title}) | spent: true}
  end

  def next_state(state, _result, {:call, _, :end_turn, [:completed]}),
    do: ended(state, "completed", {"completed", "Provider recovered"})

  def next_state(state, _result, {:call, _, :end_turn, [:failed]}),
    do: ended(state, "failed", {"failed", "Provider error"})

  def next_state(state, _result, {:call, _, :stop, []}),
    do: ended(state, "interrupted", {"interrupted", "Provider retry stopped"})

  def next_state(state, _result, {:call, _, _, _}), do: state

  # A turn's end closes a retry still open as `open_end` says; a recovered one stays so.
  defp ended(state, run, open_end) do
    entry = if state.window, do: open_end, else: state.entry
    %{state | running: false, window: false, entry: entry, run: run}
  end

  def postcondition(_state, {:call, _, :turn, []}, seen), do: seen == :ok

  # The first notice opens a window; a later one keeps the open window's deadline.
  def postcondition(state, {:call, _, :retry, [_]} = call, {before, now, seen}) do
    kept = if state.window, do: before == now, else: before == nil and now != nil
    kept and seen == expected(next_state(state, nil, call))
  end

  def postcondition(state, call, seen), do: seen == expected(next_state(state, nil, call))

  # A spent budget fails the turn with the retry's own failure, never retryable: a
  # usage limit after a 429, the dropped stream's transport error after any other.
  defp expected(state),
    do: %{
      entry: state.entry,
      run: state.run,
      window: state.window,
      retryable: if(state.spent, do: false, else: :any),
      class:
        cond do
          not state.spent -> :any
          state.limited -> "usage_limit"
          true -> "transport_error"
        end
    }

  # --- commands ------------------------------------------------------------------

  def turn do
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

    await_until(
      fn -> match?({_, %{turn: %{native_turn_id: turn}}} when is_binary(turn), runtime()) end,
      "no Codex turn"
    )
  end

  # Codex says the stream dropped, answered `status`, and it will try again.
  def retry(status) do
    before = token()

    notify("error", %{
      "threadId" => elem(runtime(), 1).native_thread_id,
      "turnId" => elem(runtime(), 1).turn.native_turn_id,
      "willRetry" => true,
      "error" => %{
        "message" => "Reconnecting... 1/5",
        "codexErrorInfo" => %{"responseStreamDisconnected" => %{"httpStatusCode" => status}},
        "additionalDetails" => "stream disconnected before completion: #{status}"
      }
    })

    settle_runtime()
    {before, token(), observed()}
  end

  # The reply starts: a new message item.
  def reply do
    {_, runtime} = runtime()

    notify("item/started", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "item" => %{
        "type" => "agentMessage",
        "id" => "msg-#{System.unique_integer()}",
        "text" => ""
      }
    })

    settle_runtime()
    observed()
  end

  # The budget runs out: the open window's deadline fires now, in place of its timer.
  def deadline do
    case runtime() do
      {pid, %{turn: %{retry_window: %{token: token, timer: timer}}}} ->
        Process.cancel_timer(timer)
        send(pid, {:retry_deadline, token})
        await_end()

      {pid, _} ->
        send(pid, {:retry_deadline, make_ref()})
        settle_runtime()
    end

    observed()
  end

  # A deadline that is not the open window's: an earlier window's, or a late one.
  def stale_deadline do
    {pid, _} = runtime()
    send(pid, {:retry_deadline, make_ref()})
    settle_runtime()
    observed()
  end

  def end_turn(ended) do
    {_, runtime} = runtime()
    turn = %{"id" => runtime.turn.native_turn_id, "status" => "completed"}

    turn =
      if ended == :failed,
        do: %{turn | "status" => "failed"} |> Map.put("error", %{"message" => "gave up"}),
        else: turn

    notify("turn/completed", %{"threadId" => runtime.native_thread_id, "turn" => turn})
    await_end()
    observed()
  end

  def stop do
    {pid, _} = runtime()
    _ = GenServer.call(pid, :interrupt)
    await_end()
    observed()
  end

  # --- the real side ---------------------------------------------------------------

  defp observed do
    state = current()
    {_, runtime} = runtime()
    run_id = runtime.last_run || (runtime.turn && runtime.turn.ids.run)
    run = StreamState.get(state, "run")[run_id] || %{}

    entries =
      for %{"retry" => %{}, "runId" => ^run_id} = item <- StreamState.list(state, "turn-item"),
          do: item

    %{
      entry:
        case entries do
          [] -> nil
          [entry] -> {entry["status"], entry["title"]}
          more -> {:entries, length(more)}
        end,
      run: if(run["status"] in ["running", "waiting"], do: nil, else: run["status"]),
      window: token() != nil,
      retryable:
        case entries do
          [%{"failure" => %{"retryable" => false}}] -> false
          _ -> :any
        end,
      class:
        case entries do
          [%{"failure" => %{"retryable" => false, "class" => class}}] -> class
          _ -> :any
        end
    }
  end

  defp token do
    case runtime() do
      {_, %{turn: %{retry_window: %{token: token}}}} -> token
      _ -> nil
    end
  end

  defp await_end do
    :ok = await_until(fn -> match?({_, %{turn: nil}}, runtime()) end, "the turn never ended")
    settle_runtime()
  end

  defp notify(method, params) do
    {pid, runtime} = runtime()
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

  defp await_until(fun, what, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms

    if fun.() do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_until(fun, what, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> {:timeout, what}
      end
    end
  end

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end
