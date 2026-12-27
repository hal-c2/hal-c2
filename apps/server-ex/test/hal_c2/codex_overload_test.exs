defmodule HalC2.CodexOverloadTest do
  # Review of hal-c2#2903: a Codex turn ended as overloaded waits, then is retried in its
  # conversation (`HalC2.Codex.ThreadRuntime`'s `hold_for_overload/2`). These are the
  # bugs the review found around that wait; `prop/hal_c2/codex_overload_prop_test.exs`
  # holds the model.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.TurnWatch

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @tid "thread-overload"
  @selection %{"instanceId" => "codex", "model" => "gpt-5.4"}

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    trace = Path.join(dir, "codex.log")
    System.put_env("FAKE_CODEX_TRACE", trace)
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    Application.put_env(:hal_c2, :unrecorded_retry_ms, 20)
    # The test fires the retry itself.
    Application.put_env(:hal_c2, :codex_overload_retry_ms, 3_600_000)

    on_exit(fn ->
      HalC2.Test.Machines.refuse_changes(nil)
      System.delete_env("FAKE_CODEX_TRACE")

      for key <- ~w(codex_command unrecorded_retry_ms codex_overload_retry_ms)a,
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(TurnWatch)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    for registry <- [HalC2.Claude.Registry, HalC2.Acp.Registry, HalC2.Pi.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    %{work: work, trace: trace}
  end

  # The store refuses every stream's changes, as a full disk does.
  def refuse_every(:append_change, _stream_id) do
    if self() == Process.whereis(HalC2.Store), do: raise("the disk is full"), else: :ok
  end

  def refuse_every(_stage, _stream_id), do: :ok

  # The store refusing the retry's provider turn replayed the retry dry, which sent
  # Codex a second `turn/start` while the first ran on.
  test "a retry the store refuses starts one Codex turn and fails the run",
       %{work: work, trace: trace} do
    {pid, runtime, run} = running_turn(work)
    overload(pid, runtime)
    %{overload: %{hold: hold}} = :sys.get_state(pid)

    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :refuse_every, []})
    send(pid, {:overload_retry, hold})
    assert {:unrecorded, _} = TurnWatch.attempted(run)

    HalC2.Test.Machines.refuse_changes(nil)
    await(fn -> match?([%{"id" => ^run, "status" => "failed"}], list("run")) end)

    # The message's turn, and one retry.
    assert length(turn_starts(trace)) == 2
  end

  # The overloaded end the store refused read as interrupted: the stop `Unrecorded`
  # makes of the failed turn ended a run waiting to retry, its provider turn with it.
  test "an overloaded end the store refuses records its provider turn as failed",
       %{work: work} do
    {pid, runtime, run} = running_turn(work)
    provider_turn = runtime.turn.ids.provider_turn

    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :refuse_every, []})
    overload(pid, runtime)
    assert {:unrecorded, _} = TurnWatch.attempted(run)

    HalC2.Test.Machines.refuse_changes(nil)
    await(fn -> match?([%{"status" => "failed"}], list("run")) end)

    assert %{"status" => "failed"} =
             Enum.find(list("provider-turn"), &(&1["id"] == provider_turn))
  end

  # hal-c2#2905: Codex's own retry notice in a turn the MC retried started a second
  # retry entry beside the run's, which stayed running once Codex recovered.
  test "Codex's own retry notice in a retried turn goes on with the run's retry entry",
       %{work: work} do
    {pid, runtime, _run} = running_turn(work)
    overload(pid, runtime)
    %{overload: %{hold: hold}} = :sys.get_state(pid)
    send(pid, {:overload_retry, hold})

    retried =
      await_state(
        pid,
        &match?(%{overload: %{hold: nil}, turn: %{native_turn_id: id}} when is_binary(id), &1)
      )

    notify(pid, retried, "error", %{
      "turnId" => retried.turn.native_turn_id,
      "error" => %{"message" => "Reconnecting... 1/5"},
      "willRetry" => true
    })

    GenServer.call(pid, :settle)
    assert [%{"status" => "running"}] = retry_entries()

    say(pid, retried)
    assert [%{"status" => "completed", "title" => "Provider recovered"}] = retry_entries()
  end

  # The turn Codex gave up on used tokens too: it keeps them, and the retry counts its own.
  test "a retried turn records only the tokens the retry used", %{work: work} do
    {pid, runtime, _run} = running_turn(work)
    report_total(pid, runtime, 900, 40)
    overload(pid, runtime)
    %{overload: %{hold: hold}} = :sys.get_state(pid)
    send(pid, {:overload_retry, hold})

    retried =
      await_state(
        pid,
        &match?(%{overload: %{hold: nil}, turn: %{native_turn_id: id}} when is_binary(id), &1)
      )

    report_total(pid, retried, 1500, 90)
    turn = %{"id" => retried.turn.native_turn_id, "status" => "completed"}
    notify(pid, retried, "turn/completed", %{"turn" => turn})
    GenServer.call(pid, :settle)

    assert [
             %{"usageStatus" => "partial", "inputTokens" => 900, "outputTokens" => 40},
             %{"usageStatus" => "complete", "inputTokens" => 600, "outputTokens" => 50}
           ] =
             "provider-turn"
             |> list()
             |> Enum.sort_by(& &1["ordinal"])
             |> Enum.map(& &1["turnTokenUsage"])
  end

  # A queued run that failed while waiting to retry read as one whose provider never
  # started ("Queued provider could not start"): its runtime names no provider turn then.
  test "a queued run the app-server leaves while it waits to retry keeps Codex's failure",
       %{work: work} do
    {pid, runtime, _first} = running_turn(work)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m2",
        "text" => "wait for me too",
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    await(fn -> match?([_, %{"status" => "queued"}], list("run")) end)

    notify(pid, runtime, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    queued =
      await_state(
        pid,
        &match?(
          %{turn: %{native_turn_id: id}} when is_binary(id) and id != runtime.turn.native_turn_id,
          &1
        )
      )

    assert %{"inputIntent" => "queued_turn"} =
             Enum.find(list("turn-item"), &(&1["messageId"] == "m2"))

    overload(pid, queued)
    %{overload: %{hold: hold}} = :sys.get_state(pid)
    assert hold != nil

    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(queued.conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    await(fn -> match?([_, %{"status" => "failed"}], runs()) end)

    refute Enum.any?(list("turn-item"), &(&1["title"] == "Queued provider could not start"))
    assert [_, %{"failure" => "Codex was terminated by SIGKILL. " <> _}] = runs()
  end

  defp running_turn(work) do
    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Overload",
        "modelSelection" => @selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m1",
        "text" => "wait for it",
        "attachments" => [],
        "modelSelection" => @selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, @tid) end)
    runtime = await_state(pid, &match?(%{turn: %{native_turn_id: id}} when is_binary(id), &1))
    {pid, runtime, runtime.turn.ids.run}
  end

  # Codex ends the running turn failed, its servers overloaded.
  defp overload(pid, runtime) do
    notify(pid, runtime, "turn/completed", %{
      "turn" => %{
        "id" => runtime.turn.native_turn_id,
        "status" => "failed",
        "error" => %{
          "message" => "Selected model is at capacity.",
          "codexErrorInfo" => "serverOverloaded"
        }
      }
    })

    GenServer.call(pid, :settle)
  end

  # Codex reports the conversation's running total in the running turn.
  defp report_total(pid, runtime, input, output) do
    total = %{"inputTokens" => input, "outputTokens" => output, "totalTokens" => input + output}

    notify(pid, runtime, "thread/tokenUsage/updated", %{
      "turnId" => runtime.turn.native_turn_id,
      "tokenUsage" => %{"total" => total, "last" => total}
    })
  end

  # Codex says something in the running turn.
  defp say(pid, runtime) do
    item = %{"type" => "agentMessage", "id" => "msg-said", "text" => ""}
    turn = runtime.turn.native_turn_id
    notify(pid, runtime, "item/started", %{"turnId" => turn, "item" => item})

    notify(pid, runtime, "item/completed", %{
      "turnId" => turn,
      "item" => %{item | "text" => "on it"}
    })

    GenServer.call(pid, :settle)
  end

  # As the app-server would send it.
  defp notify(pid, runtime, method, params) do
    params = Map.put_new(params, "threadId", runtime.native_thread_id)
    send(pid, {:json_rpc, runtime.conn, {:notification, method, params}})
  end

  defp retry_entries, do: for(%{"retry" => %{}} = item <- list("turn-item"), do: item)

  defp turn_starts(trace) do
    for line <- trace |> File.read!() |> String.split("\n", trim: true),
        %{"in" => %{"method" => "turn/start"}} <- [JSON.decode!(line)],
        do: line
  end

  defp runs, do: "run" |> list() |> Enum.sort_by(& &1["requestedAt"])

  defp list(kind),
    do: @tid |> HalC2.Streams.ensure() |> HalC2.Streams.Server.state() |> StreamState.list(kind)

  # Wakes on the thread's own commits.
  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    case fun.() do
      result when result in [nil, false, []] ->
        receive do
          {:hal_c2_stream, @tid, _} -> await(fun, deadline)
        after
          max(deadline - System.monotonic_time(:millisecond), 0) -> flunk("never happened")
        end

      result ->
        result
    end
  end

  defp await_state(pid, fun) do
    await(fn ->
      state = :sys.get_state(pid)
      if fun.(state), do: state
    end)
  end
end
