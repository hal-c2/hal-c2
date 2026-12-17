defmodule HalC2.ScheduledTasksModelSelectionTest do
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, ScheduledTasks, StreamState}

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @fake_claude Path.expand("../support/fake_claude.py", __DIR__)

  @codex %{"instanceId" => "codex", "model" => "gpt-5.4"}
  @codex_alt %{"instanceId" => "codex", "model" => "gpt-5.5"}
  @claude %{"instanceId" => "claudeAgent", "model" => "claude-haiku"}
  @wait 10_000

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    {_, 0} = System.cmd("git", ~w(config user.email hal-c2@example.com), cd: work)
    {_, 0} = System.cmd("git", ~w(config user.name HAL-C2), cd: work)
    File.write!(Path.join(work, "README.md"), "# demo\n")
    {_, 0} = System.cmd("git", ~w(add README.md), cd: work)
    {_, 0} = System.cmd("git", ~w(commit -q -m init), cd: work)

    previous_cwd = File.cwd!()
    File.cd!(work)
    on_exit(fn -> File.cd!(previous_cwd) end)

    Application.put_env(:hal_c2, :home, dir)
    File.write!(Path.join(dir, "config.json"), "{}")
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    Application.put_env(:hal_c2, :claude_command, ["python3", "-u", @fake_claude])

    on_exit(fn ->
      Application.delete_env(:hal_c2, :codex_command)
      Application.delete_env(:hal_c2, :claude_command)
    end)

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    start_supervised!({Registry, keys: :unique, name: HalC2.Claude.Registry},
      id: :claude_registry
    )

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    start_supervised!(ScheduledTasks)
    start_supervised!(HalC2.Flows.Supervisor)

    :ok = HalC2.Shell.subscribe(self())
    {:ok, _} = ScheduledTasks.subscribe(self())

    project_id = "p1"

    {:ok, _} =
      HalC2.Projects.mutate(
        %{
          "type" => "project.create",
          "projectId" => project_id,
          "title" => "Demo",
          "workspaceRoot" => work
        },
        trusted: true
      )

    :ok = HalC2.Streams.flush_shell(project_id)

    %{work: work, project_id: project_id}
  end

  defp create_thread(project_id, thread_id, selection) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => project_id,
        "title" => "Thread #{thread_id}",
        "modelSelection" => selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    :ok = HalC2.Streams.flush_shell(thread_id)
    thread_id
  end

  defp switch_thread(thread_id, selection) do
    assert {:ok, _} =
             Orchestration.dispatch(%{
               "type" => "provider.switch",
               "threadId" => thread_id,
               "modelSelection" => selection
             })
  end

  defp save_task(project_id, fields) do
    attrs =
      Map.merge(
        %{
          "id" => "task-#{System.unique_integer([:positive])}",
          "title" => "Check CI",
          "prompt" => "Check CI status",
          "enabled" => true,
          "schedule" => %{"type" => "interval", "everyMs" => 3_600_000},
          "projectId" => project_id,
          "workspaceStrategy" => %{"type" => "root"},
          "modelSelection" => @codex,
          "runtimeMode" => "full-access",
          "interactionMode" => "default"
        },
        fields
      )

    assert {:ok, %{"task" => task}} = ScheduledTasks.upsert(attrs)
    task
  end

  defp run_task_now(task_id) do
    assert {:ok, %{"task" => task}} = ScheduledTasks.run_now(%{"id" => task_id})
    task
  end

  defp task_by_id(task_id) do
    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
    Enum.find(tasks, &(&1["id"] == task_id))
  end

  defp await_stream(thread_id, fun) do
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)
    check_stream(thread_id, fun, System.monotonic_time(:millisecond) + @wait)
  end

  defp check_stream(thread_id, fun, deadline) do
    state = HalC2.Streams.state(thread_id)

    case fun.(state) do
      val when val in [nil, false] ->
        receive do
          {:hal_c2_stream, ^thread_id, _} -> check_stream(thread_id, fun, deadline)
        after
          max(deadline - System.monotonic_time(:millisecond), 0) ->
            flunk("thread #{thread_id} never reached expected state: #{inspect(state)}")
        end

      val ->
        val
    end
  end

  defp scheduled_runs(thread_id, task_id) do
    state = HalC2.Streams.state(thread_id)
    messages = StreamState.get(state, "message")

    state
    |> StreamState.list("run")
    |> Enum.filter(&(get_in(messages, [&1["userMessageId"], "scheduledTaskId"]) == task_id))
    |> Enum.sort_by(& &1["ordinal"])
  end

  defp complete_codex_turn(thread_id) do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    runtime = :sys.get_state(pid)

    send(
      pid,
      {:json_rpc, runtime.conn,
       {:notification, "turn/completed",
        %{"turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}}}}
    )
  end

  defp threads_in_project(project_id) do
    for {{_, id}, {"thread", row}} <- HalC2.Shell.rows(),
        row["projectId"] == project_id,
        do: id
  end

  defp await_launched_thread(project_id, before) do
    case Enum.reject(threads_in_project(project_id), &MapSet.member?(before, &1)) do
      [id] ->
        id

      [] ->
        receive do
          {:hal_c2_shell, _} -> await_launched_thread(project_id, before)
        after
          @wait -> flunk("no launched thread appeared in shell")
        end
    end
  end

  test "bound continue task runs on the thread's current provider/model after switch and does not switch back",
       %{project_id: project_id} do
    thread_id = create_thread(project_id, "t-continue", @codex)

    task =
      save_task(project_id, %{
        "threadId" => thread_id,
        "threadMode" => "continue",
        "modelSelection" => @codex
      })

    switch_thread(thread_id, @claude)

    run_task_now(task["id"])

    [run] = scheduled_runs(thread_id, task["id"])
    run_id = run["id"]

    await_stream(thread_id, fn state ->
      StreamState.get(state, "run")[run_id]["status"] == "completed"
    end)

    state = HalC2.Streams.state(thread_id)
    completed = StreamState.get(state, "run")[run_id]
    thread = StreamState.get(state, "thread")[thread_id]

    assert completed["providerInstanceId"] == "claudeAgent"
    assert completed["modelSelection"] == @claude
    assert thread["providerInstanceId"] == "claudeAgent"
    assert thread["modelSelection"] == @claude
    assert task_by_id(task["id"])["modelSelection"] == @codex
  end

  test "bound fresh_session task runs on the thread's current provider/model after switch and does not switch back",
       %{project_id: project_id} do
    thread_id = create_thread(project_id, "t-fresh", @codex)

    task =
      save_task(project_id, %{
        "threadId" => thread_id,
        "threadMode" => "fresh_session",
        "modelSelection" => @codex
      })

    switch_thread(thread_id, @claude)

    run_task_now(task["id"])

    [run] = scheduled_runs(thread_id, task["id"])
    run_id = run["id"]

    await_stream(thread_id, fn state ->
      StreamState.get(state, "run")[run_id]["status"] == "completed"
    end)

    state = HalC2.Streams.state(thread_id)
    completed = StreamState.get(state, "run")[run_id]
    message = StreamState.get(state, "message")[completed["userMessageId"]]
    thread = StreamState.get(state, "thread")[thread_id]

    assert message["freshSession"] == true
    assert completed["providerInstanceId"] == "claudeAgent"
    assert completed["modelSelection"] == @claude
    assert thread["providerInstanceId"] == "claudeAgent"
    assert thread["modelSelection"] == @claude
    assert task_by_id(task["id"])["modelSelection"] == @codex
  end

  test "queued bound scheduled run follows a provider/model switch before dequeue and does not switch back",
       %{project_id: project_id} do
    thread_id = create_thread(project_id, "t-queued", @codex)

    assert {:ok, _} =
             Orchestration.dispatch(%{
               "type" => "message.dispatch",
               "threadId" => thread_id,
               "messageId" => "m-busy",
               "text" => "wait here",
               "attachments" => [],
               "modelSelection" => @codex
             })

    await_stream(thread_id, fn state ->
      Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "running"))
    end)

    task =
      save_task(project_id, %{
        "threadId" => thread_id,
        "threadMode" => "continue",
        "modelSelection" => @codex
      })

    run_task_now(task["id"])

    [queued] = scheduled_runs(thread_id, task["id"])
    queued_id = queued["id"]
    assert queued["status"] == "queued"
    assert queued["providerInstanceId"] == "codex"
    assert queued["modelSelection"] == @codex
    assert queued["selectionPicked"] == false

    # Switch model on same provider first, then switch provider altogether.
    switch_thread(thread_id, @codex_alt)
    after_model_switch = StreamState.get(HalC2.Streams.state(thread_id), "run")[queued_id]
    assert after_model_switch["status"] == "queued"
    assert after_model_switch["modelSelection"] == @codex_alt
    assert after_model_switch["selectionPicked"] == false

    switch_thread(thread_id, @claude)
    after_provider_switch = StreamState.get(HalC2.Streams.state(thread_id), "run")[queued_id]
    assert after_provider_switch["status"] == "queued"
    assert after_provider_switch["providerInstanceId"] == "claudeAgent"
    assert after_provider_switch["modelSelection"] == @claude
    assert after_provider_switch["selectionPicked"] == false

    # Finish the active Codex turn so the queued scheduled run starts.
    complete_codex_turn(thread_id)

    await_stream(thread_id, fn state ->
      StreamState.get(state, "run")[queued_id]["status"] == "completed"
    end)

    state = HalC2.Streams.state(thread_id)
    completed = StreamState.get(state, "run")[queued_id]
    thread = StreamState.get(state, "thread")[thread_id]

    assert completed["providerInstanceId"] == "claudeAgent"
    assert completed["modelSelection"] == @claude
    assert thread["providerInstanceId"] == "claudeAgent"
    assert thread["modelSelection"] == @claude
  end

  test "unbound new_thread task launches with its configured modelSelection",
       %{project_id: project_id} do
    task =
      save_task(project_id, %{
        "threadId" => nil,
        "threadMode" => "new_thread",
        "modelSelection" => @claude
      })

    before = MapSet.new(threads_in_project(project_id))
    run_task_now(task["id"])

    launched_id = await_launched_thread(project_id, before)

    [run] = scheduled_runs(launched_id, task["id"])
    run_id = run["id"]

    await_stream(launched_id, fn state ->
      StreamState.get(state, "run")[run_id]["status"] == "completed"
    end)

    state = HalC2.Streams.state(launched_id)
    thread = StreamState.get(state, "thread")[launched_id]
    completed = StreamState.get(state, "run")[run_id]

    assert thread["providerInstanceId"] == "claudeAgent"
    assert thread["modelSelection"] == @claude
    assert completed["providerInstanceId"] == "claudeAgent"
    assert completed["modelSelection"] == @claude
    assert task_by_id(task["id"])["threadId"] == nil
  end

  test "unbound continue task launches first thread with its modelSelection, binds it, and subsequent runs follow switches",
       %{project_id: project_id} do
    task =
      save_task(project_id, %{
        "threadId" => nil,
        "threadMode" => "continue",
        "modelSelection" => @codex
      })

    run_task_now(task["id"])

    bound_id = task_by_id(task["id"])["threadId"]
    assert is_binary(bound_id)

    [first] = scheduled_runs(bound_id, task["id"])
    first_id = first["id"]

    await_stream(bound_id, fn state ->
      StreamState.get(state, "run")[first_id]["status"] == "completed"
    end)

    first_state = HalC2.Streams.state(bound_id)
    assert StreamState.get(first_state, "thread")[bound_id]["modelSelection"] == @codex
    assert StreamState.get(first_state, "run")[first_id]["modelSelection"] == @codex

    # User switches the bound thread to Claude; the second scheduled run follows it.
    switch_thread(bound_id, @claude)

    run_task_now(task["id"])

    [_first, second] = scheduled_runs(bound_id, task["id"])
    second_id = second["id"]

    await_stream(bound_id, fn state ->
      StreamState.get(state, "run")[second_id]["status"] == "completed"
    end)

    second_state = HalC2.Streams.state(bound_id)
    completed_second = StreamState.get(second_state, "run")[second_id]
    thread = StreamState.get(second_state, "thread")[bound_id]

    assert completed_second["providerInstanceId"] == "claudeAgent"
    assert completed_second["modelSelection"] == @claude
    assert thread["providerInstanceId"] == "claudeAgent"
    assert thread["modelSelection"] == @claude
    assert task_by_id(task["id"])["modelSelection"] == @codex
  end

  test "non-scheduled agent.send with explicit modelSelection still applies it on an existing thread",
       %{project_id: project_id} do
    thread_id = create_thread(project_id, "t-ordinary-flow", @codex)

    assert {:ok, %{"thread" => %{"threadId" => ^thread_id}}} =
             HalC2.Flows.Nodes.AgentSend.run(
               %{},
               %{
                 "threadId" => thread_id,
                 "prompt" => "Run with explicit model",
                 "modelSelection" => @claude
               },
               %{flow_id: "flow-ordinary", run_id: "run-1", node_id: "node-1"}
             )

    [run] = StreamState.list(HalC2.Streams.state(thread_id), "run")
    run_id = run["id"]

    await_stream(thread_id, fn state ->
      StreamState.get(state, "run")[run_id]["status"] == "completed"
    end)

    state = HalC2.Streams.state(thread_id)
    completed = StreamState.get(state, "run")[run_id]
    message = StreamState.get(state, "message")[completed["userMessageId"]]
    thread = StreamState.get(state, "thread")[thread_id]

    assert message["scheduledTaskId"] == nil
    assert completed["providerInstanceId"] == "claudeAgent"
    assert completed["modelSelection"] == @claude
    assert thread["providerInstanceId"] == "claudeAgent"
    assert thread["modelSelection"] == @claude
  end
end
