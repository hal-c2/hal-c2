defmodule HalC2.OrchestrationModeCapTest do
  # What starts on a thread, and what waits, when the machine's policy allows less than the
  # thread's permission mode. `prop/hal_c2/managed_policy_limits_prop_test.exs` models a
  # thread under a cap over many commands.
  use ExUnit.Case, async: false

  alias HalC2.{ManagedPolicy, Orchestration, StreamState}
  alias HalC2.Test.Policy

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @limits "Acme limits threads to Supervised."
  @switch_down @limits <> " Switch this thread's mode to continue."

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :home, dir)
    # A cap puts the instance's own command aside, not the test's stand-in for the binary.
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    on_exit(fn -> Application.delete_env(:hal_c2, :codex_command) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)
    {:ok, _} = create(thread_id, "full-access", work)
    %{thread_id: thread_id, work: work, dir: dir}
  end

  test "no thread is made or launched above the cap", %{dir: dir, work: work} do
    cap(dir)
    assert create("above", "auto-accept-edits", work) == {:error, @limits}
    assert Orchestration.launch_thread(launch("launched", "full-access")) == {:error, @limits}

    assert {:error, @limits} =
             "asked"
             |> launch("full-access")
             |> Map.put("initialMessage", %{"messageId" => "m", "text" => "wait"})
             |> Orchestration.launch_thread()

    for id <- ~w(above launched asked), do: assert(StreamState.list(current(id), "thread") == [])
    assert {:ok, _} = create("within", "approval-required", work)
  end

  test "a message to a thread above the cap is refused, and goes once the user switches down",
       %{thread_id: thread_id, dir: dir} do
    cap(dir)

    for mode <- ~w(queue_after_active start_immediately steer_active restart_active),
        do: assert({:error, @switch_down} = send_message(thread_id, "m-#{mode}", mode))

    assert runs(current(thread_id)) == []
    assert mode(thread_id) == "full-access"

    assert {:error, @limits} = switch(thread_id, "auto")
    # The mode it has is no more than the user left it with.
    assert {:ok, _} = switch(thread_id, "full-access")
    assert {:ok, _} = switch(thread_id, "approval-required")
    assert {:error, @limits} = switch(thread_id, "full-access")

    assert {:ok, _} = send_message(thread_id, "m")
    await_statuses(thread_id, ["running"])
  end

  test "the queue of a thread above the cap waits, and goes on when the user switches down",
       %{thread_id: thread_id, dir: dir} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    [_, queued] = await_statuses(thread_id, ["running", "queued"])
    cap(dir)

    assert {:error, @switch_down} =
             Orchestration.dispatch(%{
               "type" => "queued-message.promote-to-steer",
               "threadId" => thread_id,
               "queuedRunId" => queued["id"],
               "targetRunId" => running["id"]
             })

    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
    await_statuses(thread_id, ["interrupted", "queued"])

    assert {:error, @switch_down} =
             Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => thread_id})

    start = %{"type" => "queued-run.start", "threadId" => thread_id, "runId" => queued["id"]}
    assert Orchestration.dispatch(start) == {:error, @switch_down}
    assert ["interrupted", "queued"] = Enum.map(runs(current(thread_id)), & &1["status"])

    assert {:ok, _} = switch(thread_id, "approval-required")
    assert {:ok, _} = Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => thread_id})
    await_statuses(thread_id, ["interrupted", "running"])
  end

  test "a queue nobody held goes on by itself when the user switches down",
       %{thread_id: thread_id, dir: dir} do
    {:ok, _} = send_message(thread_id, "m1", "queue_after_active", "hello")
    await_statuses(thread_id, ["completed"])
    # As a message left by a turn that ended under the cap.
    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["completed", "running"])
    {:ok, _} = send_message(thread_id, "m3")
    [_, running, _] = await_statuses(thread_id, ["completed", "running", "queued"])
    cap(dir)

    HalC2.Streams.transact(thread_id, :thread, fn state ->
      run = StreamState.get(state, "run")[running["id"]]
      done = Map.merge(run, %{"status" => "completed", "completedAt" => run["startedAt"]})
      {[{"run", run["id"], HalC2.Patch.diff(run, done)}], :ok}
    end)

    Orchestration.start_next(thread_id)
    assert List.last(runs(current(thread_id)))["status"] == "queued"
    assert {:ok, _} = switch(thread_id, "approval-required")
    await_statuses(thread_id, ["completed", "completed", "running"])
  end

  test "a turn that reaches its start above the cap fails without its agent",
       %{thread_id: thread_id, dir: dir} do
    cap(dir)

    # A delegated task's result is recorded whatever the mode, and only its run is not made.
    command = message(thread_id, "m1") |> Map.put("delegatedCompletion", %{"taskId" => "t"})
    assert {:ok, _} = Orchestration.dispatch(command)
    assert [%{"failure" => @switch_down}] = await_statuses(thread_id, ["failed"])
    assert Registry.lookup(HalC2.Codex.Registry, thread_id) == []
  end

  defp cap(dir) do
    limits = %{"maxRuntimeMode" => "approval-required"}
    Policy.deploy(dir, Policy.document(%{}, %{"limits" => limits}))
    assert ManagedPolicy.load() == :ok
  end

  defp create(thread_id, mode, work) do
    Orchestration.dispatch(%{
      "type" => "thread.create",
      "threadId" => thread_id,
      "projectId" => "project-1",
      "title" => "Capped",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => mode,
      "interactionMode" => "default",
      "worktreePath" => work
    })
  end

  defp launch(thread_id, mode) do
    %{
      "commandId" => "launch-#{thread_id}",
      "threadId" => thread_id,
      "projectId" => "project-1",
      "title" => "Capped",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => mode,
      "interactionMode" => "default",
      "workspaceStrategy" => %{"type" => "root"}
    }
  end

  defp switch(thread_id, mode) do
    Orchestration.dispatch(%{
      "type" => "thread.runtime-mode.set",
      "threadId" => thread_id,
      "runtimeMode" => mode
    })
  end

  defp send_message(thread_id, message_id, mode \\ "queue_after_active", text \\ nil),
    do: Orchestration.dispatch(message(thread_id, message_id, mode, text))

  defp message(thread_id, message_id, mode \\ "queue_after_active", text \\ nil) do
    %{
      "type" => "message.dispatch",
      "threadId" => thread_id,
      "messageId" => message_id,
      "text" => text || "wait #{message_id}",
      "attachments" => [],
      "dispatchMode" => %{"type" => mode}
    }
  end

  defp current(thread_id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

  defp mode(thread_id),
    do: StreamState.get(current(thread_id), "thread")[thread_id]["runtimeMode"]

  defp runs(state), do: state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

  # Waits until the thread's runs, in order, have these statuses; returns the runs.
  defp await_statuses(thread_id, statuses) do
    runs = runs(current(thread_id))

    if Enum.map(runs, & &1["status"]) == statuses do
      runs
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_statuses(thread_id, statuses)
      after
        5_000 -> flunk("runs never reached #{inspect(statuses)}: #{inspect(runs)}")
      end
    end
  end
end
