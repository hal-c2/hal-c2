defmodule HalC2.ClaudeWakeupTest do
  # What a Claude runtime keeps of its session's own state between turns: the wakeup it
  # scheduled for itself (upstream #23648) and the title it shares with the thread
  # (upstream #34775, #36879).
  use ExUnit.Case, async: false

  alias HalC2.Claude.ThreadRuntime
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Build"

  setup %{tmp_dir: dir} do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, System.system_time(:second))
    World.put_app_env(:claude_clock, fn -> :atomics.get(clock, 1) end)

    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    {:ok, context: context, clock: clock}
  end

  describe "a scheduled wakeup" do
    setup %{context: context} do
      World.post_message(context, @thread, "schedule a wakeup in 10 minutes")
      World.await_runs(context, @thread, ["completed", "completed"])
      assert held?(context)
      :ok
    end

    test "is held until the turn it starts ends", %{context: context, clock: clock} do
      :atomics.add(clock, 1, 600)
      wakes(context, result())
      refute held?(context)
    end

    test "that fires up to a minute early is over with its turn",
         %{context: context, clock: clock} do
      :atomics.add(clock, 1, 541)
      wakes(context, result())
      refute held?(context)
    end

    test "outlives a turn a task's end started just before it",
         %{context: context, clock: clock} do
      :atomics.add(clock, 1, 541)
      wakes(context, Map.put(result(), "origin", %{"kind" => "task-notification"}))
      assert held?(context)
    end

    test "outlives a turn long before it, and a subagent's own call",
         %{context: context} do
      wakes(context, Map.put(scheduled(0), "parent_tool_use_id", "agent-1"), result())
      assert held?(context)
    end

    test "is ended by Claude", %{context: context} do
      wakes(context, scheduled(0), result())
      refute held?(context)
    end

    test "is ended by the user's Stop, with Claude's process", %{context: context} do
      run = List.last(World.runs(context, @thread))["id"]
      assert :ok = ThreadRuntime.interrupt(World.thread_id(context, @thread), run)
      refute held?(context)
      assert :sys.get_state(runtime(context)).session == nil
    end

    test "refuses no switch of provider", %{context: context} do
      state = World.stream(context, @thread)
      [provider_thread] = StreamState.list(state, "provider-thread")
      refute HalC2.Orchestration.Handoff.background?(state, provider_thread, "run-next")
    end
  end

  describe "the session's title" do
    test "is sent once for each rename, and again after a failure", %{context: context} do
      fail = Path.join(context.mc.home, "rename-fails")
      World.put_os_env("FAKE_CLAUDE_RENAME_FAIL", fail)
      # The fake reads the variable from its own environment, so a new one must start.
      assert :ok = stop(context)
      send_on(context, 2)

      File.write!(fail, "")
      retitle(context, "Checkout")

      assert ExUnit.CaptureLog.capture_log(fn -> send_on(context, 3) end) =~ "not renamed"

      send_on(context, 4)
      send_on(context, 5)
      assert renames(context) == ["Checkout", "Checkout"]
    end

    test "is not the thread's when Claude refused the rename", %{context: context} do
      World.post_message(context, @thread, "/rename")
      World.await_runs(context, @thread, ["completed", "failed"])
      assert World.thread(context, @thread)["title"] == @thread
    end
  end

  test "a runtime of an older MC has no wakeup and names its session on the next turn" do
    {:ok, state} = ThreadRuntime.init("t-older")
    older = state |> Map.drop([:title, :session_title, :wakeup]) |> Map.put(:v, 16)
    assert {:ok, ^state} = ThreadRuntime.code_change(nil, older, nil)
  end

  # What a runtime's state had in its first version. All it gained since, an MC updating in
  # place gives the runtimes it has: a new field needs its `code_change`.
  @first ~w(v thread_id session session_id turn items buffer flush_timer blocks message_id
            interrupted requests steered)a

  test "a runtime of any older MC is upgraded to all a new one has" do
    {:ok, state} = ThreadRuntime.init("t-older")
    gained = Map.keys(state) -- @first
    upgraded = &(ThreadRuntime.code_change(nil, &1, nil) |> elem(1))

    # Each MC's had some of them.
    assert Enum.reject(gained, &(upgraded.(Map.delete(state, &1)) == state)) == []
    assert upgraded.(state |> Map.take(@first) |> Map.merge(%{v: 1, steered: false})) == state
    assert upgraded.(state) == state
  end

  defp scheduled(at),
    do: %{
      "type" => "user",
      "tool_use_result" => %{"scheduledFor" => at},
      "message" => %{
        "role" => "user",
        "content" => [
          %{"type" => "tool_result", "tool_use_id" => "wakeup-1", "content" => "Scheduled."}
        ]
      }
    }

  defp result,
    do: %{"type" => "result", "subtype" => "success", "is_error" => false, "num_turns" => 1}

  # The thread's stream lists the wakeup the runtime holds.
  defp held?(context) do
    [provider_thread] = StreamState.list(World.stream(context, @thread), "provider-thread")
    listed = (provider_thread["pendingBackgroundTasks"] || []) != []
    assert listed == (:sys.get_state(runtime(context)).wakeup != nil)
    listed
  end

  # Claude starts a turn by itself, and ends it with the last of `messages`.
  defp wakes(context, message \\ nil, result) do
    pid = runtime(context)
    session = :sys.get_state(pid).session
    runs = length(World.runs(context, @thread))

    for message <- [%{"type" => "system", "subtype" => "init"}, text(), message, result],
        message != nil,
        do: send(pid, {:claude, session, {:message, message}})

    World.await_runs(context, @thread, List.duplicate("completed", runs + 1))
  end

  defp text,
    do: %{
      "type" => "assistant",
      "message" => %{"id" => "m-woken", "content" => [%{"type" => "text", "text" => "Awake"}]}
    }

  defp stop(context) do
    pid = runtime(context)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    :ok
  end

  defp send_on(context, runs) do
    World.post_message(context, @thread, "and now?")
    World.await_runs(context, @thread, List.duplicate("completed", runs))
  end

  defp retitle(context, title) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => "cmd-title-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "title" => title
      })
  end

  defp renames(context) do
    for %{"in" => %{"request" => %{"subtype" => "rename_session"} = request}} <-
          World.provider_log(context, "claude"),
        do: request["title"]
  end

  defp runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    pid
  end
end
