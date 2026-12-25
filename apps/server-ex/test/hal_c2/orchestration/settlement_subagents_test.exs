defmodule HalC2.Orchestration.SettlementSubagentsTest do
  # A subagent's thread follows its parent (upstream #19665).
  use ExUnit.Case, async: false

  alias HalC2.Orchestration
  alias HalC2.Orchestration.Settlement

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok
  end

  defp create(id, parent \\ nil) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => id,
        "projectId" => "project-1",
        "title" => id,
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    if parent do
      lineage = %{
        "parentThreadId" => parent,
        "relationshipToParent" => "subagent",
        "rootThreadId" => parent
      }

      commit(id, %{"lineage" => lineage})
    end
  end

  defp commit(id, fields) do
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => fields}}])
    sync(id)
  end

  defp put(id, kind, entity) do
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{kind, entity["id"], %{"s" => entity}}])
    sync(id)
  end

  defp sync(id) do
    :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
  end

  defp settled?(id) do
    sync(id)
    {"thread", row} = HalC2.Shell.row(node(), id)
    row["settledOverride"] == "settled"
  end

  # The service has the rows, then does the check they had it send itself.
  defp judged do
    _ = :sys.get_state(Settlement)
    _ = :sys.get_state(Settlement)
  end

  # Until thread `id`, whose stream this process follows, has its one run ended.
  defp run_over(id) do
    [run] = HalC2.StreamState.list(HalC2.Streams.state(id), "run")

    if run["completedAt"] == nil do
      assert_receive {:hal_c2_stream, ^id, _}, 5_000
      run_over(id)
    end
  end

  test "a sweep settles the subagents a parent that ended before it left, at any depth" do
    create("parent")
    create("child", "parent")
    create("grandchild", "child")
    create("busy", "parent")
    commit("busy", %{"pinnedAt" => "2026-01-01T00:00:00.000Z"})
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => "parent"})
    sync("parent")

    # Ended while the service was down.
    start_supervised!({Settlement, interval: nil})
    :ok = Settlement.sweep()
    assert settled?("child")
    :ok = Settlement.sweep()
    assert settled?("grandchild")
    refute settled?("busy")
  end

  # Its thread has a prompt and never a run, so the prompt waits for none; the work it did
  # in its parent's session ends as the parent settles.
  test "a subagent the provider runs settles with its parent, its work ended" do
    create("parent")
    create("native", "parent")
    commit("native", %{"creationSource" => "provider"})
    now = DateTime.to_iso8601(DateTime.utc_now())

    prompt = %{"id" => "m", "role" => "user", "text" => "Look", "createdBy" => "agent"}
    put("native", "message", Map.merge(prompt, %{"createdAt" => now, "updatedAt" => now}))

    put("parent", "run", %{"id" => "run", "ordinal" => 1, "status" => "completed"})
    task = %{"id" => "task", "threadId" => "parent", "runId" => "run", "type" => "subagent"}
    put("parent", "turn-item", Map.put(task, "status", "running"))
    start_supervised!({Settlement, interval: nil})
    :ok = Settlement.sweep()
    refute settled?("native")

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => "parent"})
    sync("parent")
    assert HalC2.Streams.get("parent", "turn-item", "task")["status"] == "interrupted"
    :ok = Settlement.sweep()
    assert settled?("native")
  end

  # The sidebar has a thread's row a moment after its stream has the change.
  test "a subagent that changed as its parent settled settles once its row is in" do
    create("parent")
    create("child", "parent")
    start_supervised!({Settlement, interval: nil})
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => "parent"})

    {:ok, _} =
      HalC2.Streams.commit("child", :thread, [{"thread", "child", %{"s" => %{"title" => "New"}}}])

    sync("parent")
    judged()
    sync("child")
    judged()
    assert settled?("child")
  end

  # What `thread_send` does for the parent's agent.
  test "a message takes a settled subagent up again, and it settles once it has done it" do
    create("parent")
    create("child", "parent")
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => "parent"})
    sync("parent")
    start_supervised!({Settlement, interval: nil})
    :ok = Settlement.sweep()
    assert settled?("child")
    :ok = stop_supervised(Settlement)
    :ok = HalC2.Streams.subscribe("child", self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => "child",
        "messageId" => "follow-up",
        "text" => "One more thing",
        "attachments" => [],
        "createdBy" => "agent",
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    assert HalC2.Streams.get("child", "thread", "child")["settledOverride"] == nil

    # No provider is there to run it, so its run fails.
    run_over("child")
    sync("child")
    start_supervised!({Settlement, interval: nil})
    :ok = Settlement.sweep()
    assert settled?("child")
  end

  test "a subagent whose parent this MC does not have is judged as any other thread" do
    create("orphan", "elsewhere")
    start_supervised!({Settlement, interval: nil})
    :ok = Settlement.sweep()
    refute settled?("orphan")

    commit("orphan", %{"createdAt" => "2026-01-01T00:00:00.000Z"})
    :ok = Settlement.sweep()
    assert settled?("orphan")
  end

  test "a fork of a settled thread stays as it is" do
    create("parent")

    create("fork", "parent")
    commit("fork", %{"lineage" => %{"relationshipToParent" => "fork"}})
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => "parent"})
    sync("parent")
    start_supervised!({Settlement, interval: nil})
    :ok = Settlement.sweep()
    refute settled?("fork")
  end

  test "a service upgraded from before the rechecks takes one" do
    old = %{interval: nil, settings: nil, seen: %{"t" => {:old, :shape}}, pending: MapSet.new()}
    {:ok, state} = Settlement.code_change(nil, old, [])
    assert {:noreply, state, _} = Settlement.handle_cast({:recheck, "t", 5}, state)
    assert state.recheck == %{"t" => 5}
    assert {:ok, ^state} = Settlement.code_change(nil, state, [])
  end
end
