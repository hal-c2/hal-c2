defmodule HalC2.ScheduledTasksDestinationsTest do
  use ExUnit.Case, async: false

  alias HalC2.ScheduledTasks

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    File.write!(Path.join(dir, "config.json"), "{}")
    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(ScheduledTasks)
    start_supervised!(HalC2.Flows.Supervisor)
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => "elsewhere",
        "projectId" => "p2",
        "title" => "Elsewhere",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"elsewhere", {"thread", _}}]}}, 5_000
    :ok
  end

  defp save(input) do
    ScheduledTasks.upsert(
      Map.merge(
        %{
          "id" => "t1",
          "title" => "t1",
          "prompt" => "go",
          "enabled" => true,
          "schedule" => %{"type" => "interval", "everyMs" => 60_000},
          "projectId" => "p1"
        },
        input
      )
    )
  end

  defp message({:error, %{"message" => message}}), do: message

  test "a task cannot send its runs to a thread in another project" do
    assert message(save(%{"threadMode" => "continue", "threadId" => "elsewhere"})) ==
             "That thread is in another project. Pick a thread in the task's project."

    assert {:ok, _} =
             save(%{"projectId" => "p2", "threadMode" => "continue", "threadId" => "elsewhere"})
  end

  # hal-c2#3971
  test "a task runs in the checkout whose name ends in a space, not the one beside it",
       %{tmp_dir: dir} do
    beside = Path.join(dir, "checkout")
    spaced = beside <> " "
    for folder <- [beside, spaced], do: File.mkdir_p!(folder)

    in_checkout = fn path ->
      strategy = %{"type" => "existing_worktree", "worktreePath" => path}
      assert {:ok, _} = save(%{"workspaceStrategy" => strategy})
      {:ok, %{"tasks" => [task]}} = ScheduledTasks.list()
      task["workspaceStrategy"]["worktreePath"]
    end

    assert in_checkout.(beside <> "  ") == beside
    assert in_checkout.(spaced) == spaced

    # Saved again with its folder gone, the task does not move next door.
    File.rmdir!(spaced)
    assert in_checkout.(spaced) == spaced
  end

  test "a task refuses a thread mode it does not know, and keeps what it had" do
    assert {:ok, _} = save(%{})
    assert message(save(%{"threadMode" => "sideways"})) == "The thread mode is not valid."
    {:ok, %{"tasks" => [task]}} = ScheduledTasks.list()
    assert task["threadMode"] == "new_thread"
  end

  # Upstream #22070: a task went on firing into the thread its user had deleted.
  describe "a task bound to a thread" do
    setup do
      start_supervised!(HalC2.Orchestration.Effects)
      test = self()

      Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ ->
        send(test, {:running, self()})
        Process.sleep(:infinity)
      end)

      on_exit(fn ->
        Application.delete_env(:hal_c2, :scheduled_tasks_fire)
        Application.delete_env(:hal_c2, :effects_hook)
      end)

      bound = %{"projectId" => "p2", "threadMode" => "continue", "threadId" => "elsewhere"}
      {:ok, _} = save(Map.merge(bound, %{"id" => "hook", "schedule" => %{"type" => "webhook"}}))
      {:ok, _} = save(Map.put(bound, "id", "paused") |> Map.put("enabled", false))
      {:ok, _} = save(%{"id" => "other", "projectId" => "p2"})
      :ok
    end

    test "is deleted with it: its run ends, and its URL and secret go" do
      {:ok, %{"path" => path}} = ScheduledTasks.webhook_url(%{"id" => "hook"})
      token = path |> String.split("/") |> List.last()
      request = ScheduledTasks.Webhook.request([], "", "{}")
      assert {:accepted, _} = ScheduledTasks.deliver("hook", token, request)
      assert_receive {:running, run}, 5_000
      ref = Process.monitor(run)

      delete_thread()

      assert_receive {:DOWN, ^ref, _, _, :killed}, 5_000
      assert ids() == ["other"]
      assert HalC2.Secrets.get("scheduled-task-webhook-hook") == nil
      refute match?({:accepted, _}, ScheduledTasks.deliver("hook", token, request))
    end

    test "is deleted with it when the MC stopped before it got to" do
      Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :hold, [self()]})
      {:ok, _} = HalC2.Orchestration.dispatch(thread("thread.delete"))
      assert_receive :holding, 5_000
      stop_supervised!(HalC2.Orchestration.Effects)
      assert ids() == ["hook", "other", "paused"]

      Application.delete_env(:hal_c2, :effects_hook)
      start_supervised!(HalC2.Orchestration.Effects)
      :ok = HalC2.Orchestration.Effects.drain("elsewhere")
      assert ids() == ["other"]
    end

    test "stays when the thread is archived" do
      {:ok, _} = HalC2.Orchestration.dispatch(thread("thread.archive"))
      :ok = HalC2.Orchestration.Effects.drain("elsewhere")
      assert ids() == ["hook", "other", "paused"]
      assert :ok = ScheduledTasks.delete_bound("elsewhere")
      assert ids() == ["hook", "other", "paused"]
    end

    # The thread goes on on the other MC; what is deleted is the record it left here.
    test "stays when the thread moved to another MC and its record here is deleted" do
      moved = %{"mc" => "desktop@127.0.0.1", "label" => "desktop", "at" => "2026-06-01T00:00:00Z"}
      change = {"thread", "elsewhere", %{"s" => %{"movedTo" => moved}}}
      {:ok, _} = HalC2.Streams.commit("elsewhere", :thread, [change])
      delete_thread()
      assert ids() == ["hook", "other", "paused"]
    end

    defp thread(type), do: %{"type" => type, "threadId" => "elsewhere"}

    defp delete_thread do
      {:ok, _} = HalC2.Orchestration.dispatch(thread("thread.delete"))
      :ok = HalC2.Orchestration.Effects.drain("elsewhere")
    end

    defp ids do
      {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
      tasks |> Enum.map(& &1["id"]) |> Enum.sort()
    end
  end

  # An effects hook that holds a deleted thread's task clean-up until its worker stops.
  def hold(test, :execute, %{"type" => "scheduled-tasks.cleanup"}) do
    send(test, :holding)
    Process.sleep(60_000)
  end

  def hold(_test, _stage, _effect), do: :ok
end
