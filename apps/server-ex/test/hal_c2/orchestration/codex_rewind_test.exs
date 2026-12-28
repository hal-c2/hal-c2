defmodule HalC2.Orchestration.CodexRewindTest do
  # What a rewind asks Codex to drop: the turns after the target that are in the
  # conversation the next message goes to, and no other. A Codex with `thread/revert` is
  # named the first of them, an older one is told how many, which it counts in the user's
  # messages from the end.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Effects

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @fake_codex Path.expand("../../support/fake_codex.py", __DIR__)
  @by_count ["FAKE_CODEX_LEGACY=1", "FAKE_CODEX_NO_REVERT=1"]

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    for folder <- [work, Path.join(dir, "codex")], do: File.mkdir_p!(folder)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_overload_retry_ms, 0)

    on_exit(fn ->
      for key <- [:codex_command, :codex_overload_retry_ms],
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(Effects)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    start_supervised!({Registry, keys: :unique, name: HalC2.Claude.Registry},
      id: :claude_registry
    )

    start_supervised!({Registry, keys: :unique, name: HalC2.Acp.Registry}, id: :acp_registry)
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    %{work: work, log: Path.join(dir, "codex.log"), dir: dir}
  end

  describe "a rewind to the start of a thread that went on in a new conversation" do
    test "cuts the conversation it is in now before its own first turn", context do
      id = thread(context, [])
      send_message(id, "one", %{})
      send_message(id, "two", %{"freshSession" => true})
      send_message(id, "three", %{})
      [first, second, _third] = native_turns(id)
      assert first.thread != second.thread

      assert {:ok, _} = rewind(id, 0)

      assert asked(context, "thread/revert") == [
               %{"threadId" => second.thread, "beforeTurnId" => second.turn}
             ]

      assert held(id) == {second.thread, []}
    end

    test "drops only the turns that conversation has, on a Codex that counts", context do
      id = thread(context, @by_count)
      send_message(id, "one", %{})
      send_message(id, "two", %{"freshSession" => true})
      send_message(id, "three", %{})
      [_first, second, _third] = native_turns(id)

      assert {:ok, _} = rewind(id, 0)

      assert asked(context, "thread/rollback") == [
               %{"threadId" => second.thread, "numTurns" => 2}
             ]

      assert held(id) == {second.thread, []}
    end
  end

  # Codex may count a rewound conversation from an earlier total: what the total rose by
  # since the last one the MC saw is not what the next turn used.
  test "the turn after a rewind is not counted from the total before it", context do
    id = thread(context, [])
    send_message(id, "one", %{})
    [first] = native_turns(id)
    report_total(id, first, 9_000)
    assert %{"usageStatus" => "complete", "inputTokens" => 9_000} = usage(id, first)

    assert {:ok, _} = rewind(id, 0)
    send_message(id, "two", %{})
    turn = List.last(native_turns(id))
    report_total(id, turn, 11_000)
    assert %{"usageStatus" => "unavailable"} = usage(id, turn)

    report_total(id, turn, 11_400)
    assert %{"usageStatus" => "partial", "inputTokens" => 400} = usage(id, turn)
  end

  describe "a Codex that drops turns by count" do
    test "is not told to drop again what an earlier rewind took back", context do
      id = thread(context, @by_count)
      for text <- ~w(one two three), do: send_message(id, text, %{})
      assert {:ok, _} = rewind(id, 2)
      send_message(id, "four", %{})

      assert {:ok, _} = rewind(id, 1)

      assert statuses(id) == ~w(completed rolled_back rolled_back rolled_back)
      assert [1, 2] = for(%{"numTurns" => n} <- asked(context, "thread/rollback"), do: n)
      assert {_thread, ["one"]} = held(id)
    end

    test "drops a message it was overloaded on once, however often that was retried", context do
      id = thread(context, @by_count)
      send_message(id, "one", %{})
      send_message(id, "overloaded", %{})
      assert [_first, _second, _retry | _] = native_turns(id)

      assert {:ok, _} = rewind(id, 1)

      assert [%{"numTurns" => 1}] = asked(context, "thread/rollback")
      assert {_thread, ["one"]} = held(id)
    end

    test "drops a message with what the user steered it to", context do
      id = thread(context, @by_count)
      send_message(id, "one", %{})
      run = dispatch(id, "wait", %{})
      await_status(id, run, ["running"])
      steer(id, run, "go left")
      await_status(id, run, ["completed"])
      :ok = Effects.drain(id)

      assert {:ok, _} = rewind(id, 1)

      assert [%{"numTurns" => 2}] = asked(context, "thread/rollback")
      assert {_thread, ["one"]} = held(id)
    end

    test "drops nothing for a turn that only had it go on with its goal", context do
      goal = JSON.encode!(%{"objective" => "ship it", "status" => "paused"})
      id = thread(context, ["FAKE_CODEX_GOAL=" <> goal | @by_count])
      send_message(id, "one", %{})
      send_message(id, "/goal resume", %{})
      assert [_first, _goal | _] = native_turns(id)

      assert {:ok, _} = rewind(id, 1)

      assert asked(context, "thread/rollback") == []
      assert {_thread, ["one"]} = held(id)
    end

    test "drops a stopped message once when the user had Codex go on with it", context do
      id = thread(context, @by_count)
      send_message(id, "one", %{})
      run = stopped(id)
      send_message(id, "", %{"resumedRunId" => run})
      assert statuses(id) == ~w(completed interrupted completed)

      assert {:ok, _} = rewind(id, 1)

      assert [%{"numTurns" => 1}] = asked(context, "thread/rollback")
      assert {_thread, ["one"]} = held(id)
    end

    # Codex lost the conversation, so going on with the turn hands it the thread, which is
    # a message as any other.
    test "drops the message that handed it the thread when it had to go on in a new one",
         context do
      id = thread(context, @by_count)
      send_message(id, "one", %{})
      run = stopped(id)
      lose_conversations(context, id)
      send_message(id, "", %{"resumedRunId" => run})
      assert [%{thread: old}, %{thread: old}, %{thread: new}] = native_turns(id)
      assert new != old
      refute is_map_key(List.last(provider_turns(id)), "noInput")
      send_message(id, "two", %{})

      assert {:ok, _} = rewind(id, 0)

      assert [%{"numTurns" => 2}] = asked(context, "thread/rollback")
      assert {^new, []} = held(id)
    end

    # An MC from before `noInput` counts the resumed turn's message, which would drop one
    # the user kept: `givenHistory`, which it knows, has it leave the conversation instead.
    test "marks a turn it was sent nothing for so that an older MC does not count it",
         context do
      id = thread(context, @by_count)
      run = stopped(id)
      send_message(id, "", %{"resumedRunId" => run})
      send_message(id, "two", %{})

      assert [first, %{"givenHistory" => true, "noInput" => true}, last] = provider_turns(id)

      for turn <- [first, last],
          key <- ~w(givenHistory noInput),
          do: refute(is_map_key(turn, key))
    end
  end

  # The app-server stops and Codex's saved conversations are gone.
  defp lose_conversations(%{dir: dir}, id) do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, id)
    ref = Process.monitor(pid)
    :ok = DynamicSupervisor.terminate_child(HalC2.Codex.Supervisor, pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    File.rm_rf!(Path.join([dir, "codex", "sessions"]))
  end

  defp provider_turns(id),
    do: id |> current() |> StreamState.list("provider-turn") |> Enum.sort_by(& &1["ordinal"])

  # The run of a message Codex was working on when the user pressed Stop.
  defp stopped(id) do
    run = dispatch(id, "wait", %{})
    await_status(id, run, ["running"])

    {:ok, _} =
      Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => id, "runId" => run})

    await_status(id, run, ["interrupted"])
    :ok = Effects.drain(id)
    run
  end

  # An idle thread on a fake Codex started with `env`, which names each native thread and
  # turn once.
  defp thread(%{work: work, dir: dir, log: log}, env) do
    env =
      [
        "FAKE_CODEX_LOG=" <> log,
        "CODEX_HOME=" <> Path.join(dir, "codex"),
        "FAKE_SESSIONS=1",
        "FAKE_CODEX_IN_PLACE=1",
        "FAKE_CODEX_PROCESS_TURN_IDS=1"
      ] ++ env

    Application.put_env(:hal_c2, :codex_command, ["env" | env] ++ ["python3", "-u", @fake_codex])
    id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => id,
        "projectId" => "project-1",
        "title" => "Rewind",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    id
  end

  # Sends `text` and waits for its run to end, its checkpoint taken.
  defp send_message(id, text, extra) do
    run = dispatch(id, text, extra)
    await_status(id, run, ["completed", "failed"])
    :ok = Effects.drain(id)
  end

  defp dispatch(id, text, extra) do
    message = "message-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Orchestration.dispatch(
        Map.merge(
          %{
            "type" => "message.dispatch",
            "threadId" => id,
            "messageId" => message,
            "text" => text,
            "attachments" => [],
            "dispatchMode" => %{"type" => "queue_after_active"}
          },
          extra
        )
      )

    Enum.find(runs(id), &(&1["userMessageId"] == message))["id"]
  end

  defp steer(id, run, text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => id,
        "messageId" => "steer-#{System.unique_integer([:positive])}",
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run}
      })
  end

  defp rewind(id, ordinal) do
    scope = HalC2.Checkpoint.scope_id(id)

    Orchestration.dispatch(%{
      "type" => "checkpoint.rollback",
      "threadId" => id,
      "scopeId" => scope,
      "checkpointId" => HalC2.Checkpoint.checkpoint_id(scope, ordinal)
    })
  end

  # The native thread the next message goes to and what that thread holds by then.
  defp held(id) do
    send_message(id, "where are we", %{})

    [_, thread, earlier] =
      id
      |> current()
      |> StreamState.list("turn-item")
      |> Enum.find_value(
        &Regex.run(~r/^on (\S+) history False merged False earlier \[(.*)\]$/s, &1["text"] || "")
      )

    {thread, String.split(earlier, " | ", trim: true)}
  end

  defp current(id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
  defp runs(id), do: id |> current() |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
  defp statuses(id), do: Enum.map(runs(id), & &1["status"])

  # Codex reports the running total of the conversation `turn` ran in, naming it.
  defp report_total(id, turn, input) do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, id)
    total = %{"inputTokens" => input, "outputTokens" => 5, "totalTokens" => input + 5}

    params = %{
      "threadId" => turn.thread,
      "turnId" => turn.turn,
      "tokenUsage" => %{"total" => total, "last" => total}
    }

    message = {:notification, "thread/tokenUsage/updated", params}
    send(pid, {:json_rpc, :sys.get_state(pid).conn, message})
    :ok = GenServer.call(pid, :settle)
  end

  defp usage(id, %{turn: native}),
    do:
      StreamState.get(current(id), "provider-turn")["provider-turn:codex:#{native}"][
        "turnTokenUsage"
      ]

  # The turns Codex ran, oldest first, each with the native thread it ran in.
  defp native_turns(id) do
    for turn <- StreamState.list(current(id), "provider-turn"),
        do: %{
          turn: turn["nativeTurnRef"]["nativeId"],
          thread: turn["nativeThreadRef"]["nativeId"]
        }
  end

  defp await_status(id, run, wanted) do
    status = Enum.find(runs(id), &(&1["id"] == run))["status"]

    unless status in wanted do
      receive do
        {:hal_c2_stream, ^id, _} -> await_status(id, run, wanted)
      after
        15_000 -> flunk("the run is #{status}, not #{inspect(wanted)}")
      end
    end
  end

  # What Codex was asked with `method`, in order.
  defp asked(%{log: log}, method) do
    for line <- File.stream!(log),
        %{"method" => ^method, "params" => params} <- [JSON.decode!(line)],
        do: params
  end
end
