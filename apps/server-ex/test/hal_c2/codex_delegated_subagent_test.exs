defmodule HalC2.CodexDelegatedSubagentTest do
  # hal-c2#2988: a delegated Codex child's turn completed while a subagent it spawned
  # still ran. The subagent then finished, which Codex reports only in the subagent's
  # own thread (its `turn/completed`): no wait of the child's asked after it again. The
  # subagent stayed running, so the task waited on its children forever, kept its
  # worktree, and never woke its caller.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @parent "thread-caller"
  @tid "thread-delegated"
  @task "node:subagent:task"

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    on_exit(fn -> Application.delete_env(:hal_c2, :codex_command) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)

    start_supervised!(
      {Registry, keys: :duplicate, name: HalC2.Orchestration.Delegation.Waits},
      id: :waits
    )

    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Orchestration.TurnWatch)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    for registry <- [HalC2.Claude.Registry, HalC2.Acp.Registry, HalC2.Pi.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    %{work: work}
  end

  test "a subagent a delegated child's turn left running settles the task when it ends",
       %{work: work} do
    {pid, runtime} = waiting_on_subagent(work)

    # The subagent answers in its own thread and ends its turn there.
    child = %{"threadId" => "native-child-1", "turnId" => "native-child-turn-1"}
    said = %{"type" => "agentMessage", "id" => "child-msg", "text" => "lib has three modules"}
    notify(pid, runtime, "item/completed", Map.put(child, "item", said))

    notify(
      pid,
      runtime,
      "turn/completed",
      Map.put(child, "turn", %{"id" => child["turnId"], "status" => "completed"})
    )

    assert_settled(pid)
  end

  # Codex can say which model runs a subagent only once it has started it.
  test "a subagent spawned without a model shows the one a later report names", %{work: work} do
    delegated(work)
    {pid, runtime} = running_turn()
    native = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}

    reports = fn event, item ->
      notify(pid, runtime, "item/#{event}", Map.put(native, "item", item))
      _ = :sys.get_state(pid)
    end

    models = fn ->
      [%{"childThreadId" => child} = subagent] = list(@tid, "subagent")
      [thread] = list(child, "thread")
      {subagent["model"], thread["modelSelection"]["model"]}
    end

    reports.("started", collab())
    assert {nil, _} = models.()

    reports.("completed", Map.put(collab(), "model", "gpt-5.5"))
    assert models.() == {"gpt-5.5", "gpt-5.5"}

    # One that leaves it out, or a later one, changes nothing.
    reports.("completed", collab())
    reports.("completed", Map.put(collab(), "model", "gpt-5.4"))
    assert models.() == {"gpt-5.5", "gpt-5.5"}
  end

  # The MC was updated while the subagent ran: what the runtime kept of it does not say
  # whether its model is still to come (review of hal-c2#4365).
  test "a subagent of an older MC's takes the model a later report names, unless it has one",
       %{work: work} do
    delegated(work)
    {pid, runtime} = running_turn()
    native = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}

    reports = fn event, item ->
      notify(pid, runtime, "item/#{event}", Map.put(native, "item", item))
      _ = :sys.get_state(pid)
    end

    named = Map.merge(collab(), %{"id" => "collab-2", "receiverThreadIds" => ["native-child-2"]})
    named = Map.merge(named, %{"model" => "gpt-5.4", "agentsStates" => %{}})
    reports.("started", collab())
    reports.("started", named)

    :sys.replace_state(pid, fn runtime ->
      update_in(runtime.subagents, fn subagents ->
        Map.new(subagents, fn {id, entry} -> {id, Map.delete(entry, :model_unknown)} end)
      end)
    end)

    reports.("completed", Map.put(collab(), "model", "gpt-5.5"))
    reports.("completed", Map.put(named, "model", "gpt-5.5"))

    models =
      for %{"childThreadId" => child} = subagent <- list(@tid, "subagent"), into: %{} do
        [thread] = list(child, "thread")

        {subagent["nativeTaskRef"]["nativeId"],
         {subagent["model"], thread["modelSelection"]["model"]}}
      end

    assert Map.values(models) |> Enum.sort() == [{"gpt-5.4", "gpt-5.4"}, {"gpt-5.5", "gpt-5.5"}]
  end

  test "a subagent shows the model Codex names once the turn that spawned it ended",
       %{work: work} do
    {pid, runtime} = waiting_on_subagent(work)
    native = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn_id}
    item = Map.put(collab(), "model", "gpt-5.5")
    notify(pid, runtime, "item/completed", Map.put(native, "item", item))
    :ok = GenServer.call(pid, :settle)

    assert [%{"childThreadId" => child, "model" => "gpt-5.5", "status" => "running"}] =
             list(@tid, "subagent")

    assert [%{"modelSelection" => %{"model" => "gpt-5.5"}}] = list(child, "thread")
  end

  # Codex telling of the subagent's end in a report of its agents' states, between the
  # child's turns: no turn of the child's reports the end, so the runtime does.
  test "a subagent Codex reports ended between a delegated child's turns settles the task",
       %{work: work} do
    {pid, runtime} = waiting_on_subagent(work)
    native = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn_id}
    ended = %{"status" => "completed", "message" => "lib has three modules"}
    item = %{collab() | "agentsStates" => %{"native-child-1" => ended}}
    notify(pid, runtime, "item/completed", Map.put(native, "item", item))

    assert_settled(pid)
  end

  # hal-c2#3831: the subagent goes with the process that ran it, and no turn follows.
  test "a subagent cut off as Codex exits between a delegated child's turns interrupts the task",
       %{work: work} do
    {pid, runtime} = waiting_on_subagent(work)
    Process.exit(runtime.conn, :kill)
    await(fn -> task()["status"] != "running" end, @parent)
    assert task()["status"] == "interrupted"
    assert [%{"status" => status}] = list(@tid, "subagent")
    assert status != "running"
    assert Process.alive?(pid)
  end

  for {how, end_work} <- [
        {"the user stops the thread", :stop},
        {"Codex closes its thread", :closed},
        {"its session is released", :released}
      ] do
    test "a command cut off as #{how} between a delegated child's turns interrupts the task",
         %{work: work} do
      delegated(work)
      pid = start_turn("in the background")
      await(fn -> match?([%{"status" => "completed"}], list(@tid, "run")) end)
      :ok = GenServer.call(pid, :settle)
      runtime = :sys.get_state(pid)
      assert %{"status" => "running"} = task()

      case unquote(end_work) do
        :stop ->
          :ok = GenServer.call(pid, :interrupt)

        :closed ->
          notify(pid, runtime, "thread/closed", %{"threadId" => runtime.native_thread_id})

        :released ->
          Orchestration.release_session(@tid, "Released.")
      end

      await(fn -> task()["status"] != "running" end, @parent)
      assert task()["status"] == "interrupted"
      refute Enum.any?(list(@tid, "turn-item"), &(&1["status"] == "running"))
    end
  end

  # Upstream #36525: Codex counted a delegated child among the threads the user started.
  test "a delegated child's Codex thread starts as a subagent's, a user's does not",
       %{work: work, tmp_dir: dir} do
    log = Path.join(dir, "codex-requests.log")
    System.put_env("FAKE_CODEX_LOG", log)
    on_exit(fn -> System.delete_env("FAKE_CODEX_LOG") end)
    delegated(work)
    running_turn()

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => "thread-user",
        "projectId" => "project-1",
        "title" => "Mine",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe("thread-user", self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => "thread-user",
        "messageId" => "message-user",
        "text" => "wait for it",
        "attachments" => []
      })

    await(fn -> match?([%{"status" => "running"}], list("thread-user", "run")) end, "thread-user")

    assert ["subagent", nil] =
             for(
               line <- File.stream!(log),
               %{"method" => "thread/start", "params" => params} <- [JSON.decode!(line)],
               do: params["threadSource"]
             )
  end

  # Upstream #34829: a finished child's conversation piled up among Codex's recent ones.
  describe "a finished child's idle session" do
    setup %{tmp_dir: dir} do
      flag = Path.join(dir, "archived")
      log = Path.join(dir, "codex-requests.log")
      HalC2.Test.Env.put_system("FAKE_CODEX_ARCHIVED_FILE", flag)
      HalC2.Test.Env.put_system("FAKE_CODEX_LOG", log)
      HalC2.Test.Env.put_app(:session_idle_ms, 0)
      HalC2.Test.Env.put_app(:idle_session_check_ms, nil)
      start_supervised!(Orchestration.IdleSessions)
      %{flag: flag, log: log}
    end

    test "is archived as it is unloaded, and a follow-up brings it back",
         %{work: work, flag: flag, log: log} do
      finished(work)
      assert [@tid] = Orchestration.IdleSessions.check()
      assert File.exists?(flag)

      follow_up()
      refute File.exists?(flag)

      assert ["thread/archive", "thread/resume", "thread/unarchive", "thread/resume"] =
               asked(log) -- ["thread/start"]
    end

    test "answers a message that comes between its archiving and its end",
         %{work: work, flag: flag} do
      pid = finished(work)
      :ok = HalC2.Codex.ThreadRuntime.archive(@tid)
      assert File.exists?(flag)

      follow_up()
      refute File.exists?(flag)
      assert [{^pid, _}] = Registry.lookup(HalC2.Codex.Registry, @tid)
    end

    test "is unloaded all the same by a Codex that archives nothing",
         %{work: work, flag: flag, log: log} do
      HalC2.Test.Env.put_system("FAKE_CODEX_NO_ARCHIVE", "1")
      finished(work)
      assert [@tid] = Orchestration.IdleSessions.check()
      refute File.exists?(flag)
      follow_up()
      assert ["thread/archive", "thread/resume"] = asked(log) -- ["thread/start"]
    end

    test "is not archived when it ends for another reason", %{work: work, log: log} do
      finished(work)
      :ok = Orchestration.release_session(@tid, "Its settings changed.")
      assert asked(log) == ["thread/start"]
    end

    # The caller has the child's result and its turn is over.
    defp finished(work) do
      delegated(work)
      pid = start_turn("say done")
      commit(@tid, [{"message", "m1", %{"senderThreadId" => @parent}}])
      await(fn -> task()["completionDelivery"]["state"] == "delivered" end, @parent)

      commit(
        @parent,
        for(run <- list(@parent, "run"), do: {"run", run["id"], %{"status" => "completed"}})
      )

      for id <- [@tid, @parent], do: :ok = HalC2.Streams.flush_shell(id)
      pid
    end

    defp follow_up do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "message.dispatch",
          "threadId" => @tid,
          "messageId" => "m2",
          "text" => "say again",
          "attachments" => []
        })

      await(fn -> match?([_, %{"completedAt" => at}] when is_binary(at), list(@tid, "run")) end)

      assert %{"status" => "completed"} =
               Enum.find(list(@tid, "run"), &(&1["userMessageId"] == "m2"))
    end

    defp asked(log) do
      for line <- File.stream!(log),
          %{"method" => "thread/" <> _ = method} <- [JSON.decode!(line)],
          method in ~w(thread/start thread/resume thread/archive thread/unarchive),
          do: method
    end
  end

  # The child's turn completed, a subagent it spawned still running: the task waits on it.
  defp waiting_on_subagent(work) do
    delegated(work)
    {pid, runtime} = running_turn()
    native = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}

    notify(pid, runtime, "item/started", Map.put(native, "item", collab()))
    await(fn -> list(@tid, "subagent") != [] end)

    answer = %{"type" => "agentMessage", "id" => "msg-1", "text" => "Waiting on a subagent."}
    notify(pid, runtime, "item/started", Map.put(native, "item", %{answer | "text" => ""}))
    notify(pid, runtime, "item/completed", Map.put(native, "item", answer))
    completed = Map.put(native, "turn", %{"id" => native["turnId"], "status" => "completed"})
    notify(pid, runtime, "turn/completed", completed)
    await(fn -> match?([%{"status" => "completed"}], list(@tid, "run")) end)
    :ok = GenServer.call(pid, :settle)

    assert %{"status" => "running"} = task()
    assert {:ok, %{"workState" => "waiting_for_children"}} = status()
    {pid, Map.put(runtime, :turn_id, native["turnId"])}
  end

  # The subagent ended with its answer, and the task with it; a delegated child is not
  # woken for its subagent, its caller is told instead.
  defp assert_settled(pid) do
    :ok = GenServer.call(pid, :settle)

    assert [%{"status" => "completed", "result" => "lib has three modules"}] =
             list(@tid, "subagent")

    await(fn -> match?(%{"status" => "completed"}, task()) end, @parent)
    assert {:ok, %{"workState" => "result_available"}} = status()
    assert [%{"status" => "completed"}] = list(@tid, "run")
  end

  # The caller has a turn running and a task delegated to `@tid`, as `delegate_task`
  # leaves them.
  defp delegated(work) do
    selection = %{"instanceId" => "codex", "model" => "gpt-5.4"}

    for {id, title, path} <- [{@parent, "Caller", nil}, {@tid, "Task", work}] do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => id,
          "projectId" => "project-1",
          "title" => title,
          "modelSelection" => selection,
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "worktreePath" => path
        })
    end

    open = %{"status" => "running", "completedAt" => nil}

    commit(@parent, [
      {"run", "parent-run", %{"id" => "parent-run", "ordinal" => 1, "status" => "running"}},
      {"subagent", @task,
       Map.merge(open, %{
         "id" => @task,
         "origin" => "app_owned",
         "runId" => "parent-run",
         "childThreadId" => @tid,
         "title" => "Task",
         "completionWake" => "always",
         "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
       })},
      {"node", @task, Map.put(open, "id", @task)},
      {"turn-item", "turn-item:subagent:#{@task}",
       Map.merge(open, %{
         "id" => "turn-item:subagent:#{@task}",
         "type" => "subagent",
         "runId" => "parent-run",
         "nodeId" => @task,
         "ordinal" => 0
       })}
    ])

    commit(@tid, [
      {"thread", @tid,
       %{"lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => @parent}}}
    ])
  end

  defp running_turn do
    pid = start_turn("wait for it")
    runtime = await_state(pid, &match?(%{turn: %{native_turn_id: id}} when is_binary(id), &1))
    {pid, runtime}
  end

  defp start_turn(text) do
    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    :ok = HalC2.Streams.subscribe(@parent, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m1",
        "text" => text,
        "attachments" => [],
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, @tid) end)
    pid
  end

  defp collab do
    %{
      "type" => "collabAgentToolCall",
      "id" => "collab-1",
      "tool" => "spawnAgent",
      "prompt" => "List the modules in lib",
      "receiverThreadIds" => ["native-child-1"],
      "status" => "completed",
      "agentsStates" => %{"native-child-1" => %{"status" => "running"}}
    }
  end

  defp task, do: StreamState.get(stream(@parent), "subagent")[@task]

  defp status, do: Orchestration.Delegation.task_status(@parent, @task)

  # As the app-server would send it.
  defp notify(pid, runtime, method, params),
    do: send(pid, {:json_rpc, runtime.conn, {:notification, method, params}})

  defp commit(id, entities) do
    {:ok, _} =
      HalC2.Streams.commit(
        id,
        :thread,
        for({kind, eid, s} <- entities, do: {kind, eid, %{"s" => s}})
      )
  end

  defp list(thread_id, kind), do: StreamState.list(stream(thread_id), kind)

  defp stream(id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))

  # Wakes on the threads' own commits; on a busy machine a turn's git checkpoint alone can
  # take 5 seconds.
  defp await(fun, thread \\ @tid, deadline \\ System.monotonic_time(:millisecond) + 30_000) do
    case fun.() do
      result when result in [nil, false, []] ->
        receive do
          {:hal_c2_stream, ^thread, _} -> await(fun, thread, deadline)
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
