defmodule HalC2.GoalCommandTest do
  # A `/goal` command sent into a running turn (`HalC2.Orchestration.GoalCommand`): which
  # turn it stops, what runs next, and what holds while the stop is on its way.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Recovery

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @fake_claude Path.expand("../support/fake_claude.py", __DIR__)

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    HalC2.Test.Env.put_app(:home, dir)
    log = Path.join(dir, "codex.log")
    HalC2.Test.Env.put_system("FAKE_CODEX_LOG", log)
    HalC2.Test.Env.put_system("FAKE_CODEX_GOAL_STALL", "1")
    HalC2.Test.Env.put_system("FAKE_CODEX_HOLD_INTERRUPT", Path.join(dir, "hold-interrupt"))
    HalC2.Test.Env.put_app(:codex_command, ["python3", "-u", @fake_codex])
    HalC2.Test.Env.put_app(:claude_command, ["python3", "-u", @fake_claude])

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.Orchestration.TurnWatch)

    for registry <- [
          HalC2.Codex.Registry,
          HalC2.Claude.Registry,
          HalC2.Acp.Registry,
          HalC2.Pi.Registry
        ],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    %{work: work, log: log, hold: Path.join(dir, "hold-interrupt")}
  end

  test "a goal goes ahead of a held queue, which stays held behind a promoted one", context do
    tid = thread(context)
    send_message(tid, "wait for it")
    await_runs(tid, ["running"])
    for text <- ["later", "/goal wait to ship"], do: send_message(tid, text, queued())
    hold_queue(tid)

    assert {:ok, _} = promote(tid, "/goal wait to ship")
    await_runs(tid, ["interrupted", "running", "queued"])
    assert [{"wait for it", stopped}, {"/goal wait to ship", goal}, {"later", later}] = runs(tid)
    assert stopped["steeredByRunId"] == goal["id"]
    assert later["queueHeld"] == true
    refute "turn/steer" in asked(context)
  end

  test "goal commands sent while the stop is on its way act in the order sent", context do
    tid = thread(context)
    send_message(tid, "wait for it")
    await_runs(tid, ["running"])
    send_message(tid, "later", queued())
    # Codex has yet to answer the stop.
    File.touch!(context.hold)
    send_message(tid, "/goal wait to ship")
    send_message(tid, "/goal wait to test")
    send_message(tid, "/goal clear")
    assert queue(tid) == ["/goal wait to ship", "/goal wait to test", "/goal clear", "later"]

    File.rm!(context.hold)

    await_runs(tid, ~w(interrupted interrupted interrupted completed completed))
    assert Enum.map(runs(tid), &elem(&1, 0)) |> List.last() == "later"
    assert goal(tid) == nil
    refute "turn/steer" in asked(context)
  end

  test "a promoted goal waits its turn behind one already taking over", context do
    tid = thread(context)
    send_message(tid, "wait for it")
    await_runs(tid, ["running"])
    for text <- ["later", "/goal clear"], do: send_message(tid, text, queued())
    File.touch!(context.hold)
    send_message(tid, "/goal wait to ship")
    assert {:ok, _} = promote(tid, "/goal clear")
    assert queue(tid) == ["/goal wait to ship", "/goal clear", "later"]
    File.rm!(context.hold)
    await_runs(tid, ~w(interrupted interrupted completed completed))
    assert goal(tid) == nil
  end

  test "a clear or a pause leaves the user's own turn working, on every way in", context do
    tid = thread(context)
    HalC2.Test.Env.put_system("FAKE_CODEX_GOAL", ~s({"objective": "ship", "status": "paused"}))
    send_message(tid, "wait for it")
    await_runs(tid, ["running"])
    send_message(tid, "later", queued())
    send_message(tid, "/goal pause")
    send_message(tid, "/goal")
    send_message(tid, "/goal clear", queued())
    assert queue(tid) == ["later", "/goal pause", "/goal", "/goal clear"]

    # Steered with, it goes first, as the turn ends.
    assert {:ok, _} = promote(tid, "/goal clear")
    assert queue(tid) == ["/goal clear", "later", "/goal pause", "/goal"]
    assert [{_, %{"status" => "running"} = run} | _] = runs(tid)
    refute Map.has_key?(run, "steeredByRunId")
    refute "turn/interrupt" in asked(context)
    refute "turn/steer" in asked(context)
  end

  test "only a user or a tool caller stops the turn", context do
    tid = thread(context)
    send_message(tid, "wait for it")
    [run] = await_runs(tid, ["running"])

    for {text, fields} <- [
          {"/goal scheduled", %{"scheduledTaskId" => "task-1"}},
          {"/goal from the MC", %{"createdBy" => "system", "creationSource" => "server"}}
        ],
        do: send_message(tid, text, fields)

    assert queue(tid) == ["/goal scheduled", "/goal from the MC"]
    assert [{_, %{"status" => "running"}} | _] = runs(tid)

    # A plugin's steer is meant for the turn, which a goal command never joins.
    assert {:error, why} =
             dispatch(tid, "/goal plugin", %{
               "steerOnly" => true,
               "deliveryIntent" => "steer",
               "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run["id"]}
             })

    assert why =~ "cannot join another"
    refute "turn/steer" in asked(context)

    # A tool is told to send it again, once it has recorded the task it starts.
    tool = %{"createdBy" => "agent", "creationSource" => "mcp"}

    assert {:error, %{"code" => "takes_over"}} =
             dispatch(tid, "/goal wait to ship", Map.put(tool, "joinOnly", true))

    assert {:error, %{"code" => "not_joined"}} =
             dispatch(tid, "/goal clear", Map.put(tool, "joinOnly", true))

    send_message(tid, "/goal wait to ship", tool)
    await_runs(tid, ["interrupted", "running", "queued", "queued"])
  end

  # Codex would refuse it only once the turn was stopped and its goal paused.
  test "a goal Codex would refuse as too long stops nothing, on every way in", context do
    tid = thread(context)
    send_message(tid, "/goal wait to ship")
    await(tid, fn _ -> goal(tid)["status"] == "active" end)
    long = "/goal " <> String.duplicate("é", 4_001)

    assert {:error, "The goal objective has 4,001 characters" <> _} = dispatch(tid, long)
    send_message(tid, long, queued())
    assert {:error, "The goal objective has 4,001 characters" <> _} = promote(tid, long)

    assert [{_, %{"status" => "running"} = run}, {^long, _}] = runs(tid)
    refute Map.has_key?(run, "steeredByRunId")
    assert %{"objective" => "wait to ship", "status" => "active"} = goal(tid)

    send_message(tid, "/goal wait" <> String.duplicate("é", 3_996))
    await_runs(tid, ["interrupted", "running", "queued"])
  end

  describe "goal commands waiting for a turn that has not started" do
    setup context do
      tid = thread(context)
      run_id = preparing(tid, "wait for it")
      send_message(tid, "later", queued())
      for n <- 1..3, do: send_message(tid, "/goal wait #{n}")
      assert queue(tid) == ["/goal wait 1", "/goal wait 2", "/goal wait 3", "later"]
      %{tid: tid, run_id: run_id}
    end

    test "act in the order sent when one is removed", %{tid: tid, run_id: run_id} do
      for n <- 1..2, do: change(tid, "queued-run.cancel", "/goal wait #{n}")
      send_message(tid, "/goal wait 4")
      assert queue(tid) == ["/goal wait 3", "/goal wait 4", "later"]
      assert_last_stands(tid, run_id, "/goal wait 4")
    end

    test "act in the order sent when one becomes an ordinary message",
         %{tid: tid, run_id: run_id} do
      change(tid, "queued-run.edit", "/goal wait 1", %{"text" => "tidy up"})
      send_message(tid, "/goal wait 4")

      assert queue(tid) == ["/goal wait 2", "/goal wait 3", "/goal wait 4", "tidy up", "later"]
      assert_last_stands(tid, run_id, "/goal wait 4")
    end

    test "act in the order the user puts them in", %{tid: tid, run_id: run_id} do
      change(tid, "queued-run.reorder", "/goal wait 3", %{
        "beforeRunId" => queued_run(tid, "/goal wait 1")["id"]
      })

      send_message(tid, "/goal wait 4")

      assert queue(tid) ==
               ["/goal wait 3", "/goal wait 1", "/goal wait 2", "/goal wait 4", "later"]

      assert_last_stands(tid, run_id, "/goal wait 4")
    end

    test "act in the order sent when one is sent now from the queue",
         %{tid: tid, run_id: run_id} do
      assert {:ok, _} = promote(tid, "/goal wait 2", run_id)
      send_message(tid, "/goal wait 4")
      assert ["/goal wait 1", "/goal wait 2", "/goal wait 3", "/goal wait 4", _] = queue(tid)
      assert_last_stands(tid, run_id, "/goal wait 4")
    end
  end

  # The next one is asked for in its own right, so it too fails if nothing answers.
  test "removing the goal a turn is being stopped for stops it for the next", context do
    tid = thread(context)
    send_message(tid, "wait for it")
    [run] = await_runs(tid, ["running"])
    File.touch!(context.hold)
    for n <- 1..2, do: send_message(tid, "/goal wait #{n}")
    change(tid, "queued-run.cancel", "/goal wait 1")
    second = queued_run(tid, "/goal wait 2")["id"]
    assert StreamState.get(state(tid), "run")[run["id"]]["steeredByRunId"] == second
    send_message(tid, "/goal wait 3")
    assert queue(tid) == ["/goal wait 2", "/goal wait 3"]
    File.rm!(context.hold)
    await(tid, fn state -> provider(state)["goal"]["objective"] == "wait 3" end)
    assert {"/goal wait 3", %{"status" => "running"}} = List.last(runs(tid))
  end

  test "goals behind one whose stop is never answered fail in turn", context do
    HalC2.Test.Env.put_app(:restart_end_ms, 200)
    File.touch!(Path.join(context.work, "interrupt-unanswered"))
    tid = thread(context)
    send_message(tid, "wait for it")
    await_runs(tid, ["running"])
    for n <- 1..2, do: send_message(tid, "/goal wait #{n}")
    await_runs(tid, ["running", "failed", "failed"])
  end

  # As any message does (upstream #20184, #25837): one sent waits, one sent now from the queue
  # stops the compaction.
  test "a goal waits for a compaction unless it is sent now from the queue", context do
    tid = thread(context)
    send_message(tid, "wait for it")
    [run] = await_runs(tid, ["running"])

    HalC2.Streams.transact(tid, :thread, fn state ->
      compact = &Map.put(&1, "text", "/compact")
      {[Orchestration.upsert(state, "message", run["userMessageId"], compact)], :ok}
    end)

    send_message(tid, "/goal wait to ship")
    send_message(tid, "/goal wait to test", %{"freshSession" => true})
    # A fresh session starts ahead of what was queued before it.
    assert queue(tid) == ["/goal wait to test", "/goal wait to ship"]
    assert {:ok, _} = promote(tid, "/goal wait to ship")
    await_runs(tid, ["interrupted", "running", "queued"])
  end

  test "a goal sent before the turn has started stops it once it starts", context do
    tid = thread(context)
    run_id = preparing(tid, "wait for it")
    send_message(tid, "later", queued())
    send_message(tid, "/goal wait to ship")
    assert queue(tid) == ["/goal wait to ship", "later"]
    :ok = Orchestration.release_prepared(tid, run_id)
    await_runs(tid, ["interrupted", "running", "queued"])
    assert [_, {"/goal wait to ship", _}, {"later", _}] = runs(tid)
  end

  # No second turn starts beside the first: the goal fails, to be sent again, and the turn
  # works on with the queue behind it.
  test "a stop the provider never answers fails the goal and leaves the turn", context do
    HalC2.Test.Env.put_app(:restart_end_ms, 200)
    File.touch!(Path.join(context.work, "interrupt-unanswered"))
    tid = thread(context)
    send_message(tid, "wait for it")
    await_runs(tid, ["running"])
    for text <- ["later", "/goal wait to test"], do: send_message(tid, text, queued())
    send_message(tid, "/goal wait to ship")
    await_runs(tid, ["running", "failed", "queued", "queued"])
    assert queue(tid) == ["later", "/goal wait to test"]

    assert {:ok, _} = promote(tid, "/goal wait to test")
    await_runs(tid, ["running", "failed", "failed", "queued"])
    assert queue(tid) == ["later"]
  end

  # The MC goes between the stop and the goal's start: the user's turn is over and not
  # continued, and the goal waits first in the held queue.
  test "a restart before the goal starts leaves it first in the held queue", context do
    tid = thread(context)
    send_message(tid, "wait for it")
    [run] = await_runs(tid, ["running"])
    send_message(tid, "later", queued())
    File.touch!(context.hold)
    send_message(tid, "/goal wait to ship")
    send_message(tid, "/goal clear")

    for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, tid),
        do: :ok = DynamicSupervisor.terminate_child(HalC2.Codex.Supervisor, pid)

    File.rm!(context.hold)
    {_, _} = Recovery.settle(tid)

    assert queue(tid) == ["/goal wait to ship", "/goal clear", "later"]
    assert [{_, %{"status" => "interrupted", "id" => id}} | queued] = runs(tid)
    assert id == run["id"]
    assert Enum.all?(queued, fn {_, run} -> run["queueHeld"] end)

    {:ok, _} = Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => tid})
    await_runs(tid, ~w(interrupted interrupted completed completed))
    assert goal(tid) == nil
  end

  describe "on Claude" do
    test "a turn the user started is its own until a check sends Claude back to the goal",
         context do
      tid = thread(context, "claudeAgent")
      send_message(tid, "/goal make the tests pass")
      [first] = await_runs(tid, ["running"])
      await(tid, fn state -> provider(state)["goal"]["checks"] == 1 end)
      {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid})
      await_runs(tid, ["interrupted"])
      assert %{"goalRunId" => goal_run, "goal" => %{"status" => "active"}} = provider(state(tid))
      assert goal_run == first["id"]

      send_message(tid, "wait for me")
      [_, mine] = await_runs(tid, ["interrupted", "running"])
      send_message(tid, "/goal clear")
      assert queue(tid) == ["/goal clear"]

      claude_checks(tid, "make the tests pass")
      await(tid, fn state -> provider(state)["goalRunId"] == mine["id"] end)
      assert {:ok, _} = promote(tid, "/goal clear")
      await_runs(tid, ~w(interrupted interrupted completed))
      assert goal(tid) == nil
    end

    # Set before the runtime recorded the run it works toward a goal in.
    test "a goal without that record leaves the user's turn its own", context do
      tid = thread(context, "claudeAgent")
      send_message(tid, "/goal make the tests pass")
      await(tid, fn state -> provider(state)["goal"]["checks"] == 1 end)
      {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => tid})
      await_runs(tid, ["interrupted"])

      HalC2.Streams.transact(tid, :thread, fn state ->
        id = provider(state)["id"]
        {[Orchestration.upsert(state, "provider-thread", id, &Map.delete(&1, "goalRunId"))], :ok}
      end)

      send_message(tid, "wait for me")
      await_runs(tid, ["interrupted", "running"])
      send_message(tid, "/goal clear")
      assert [_, {_, mine}, {"/goal clear", %{"status" => "queued"}}] = runs(tid)
      refute Map.has_key?(mine, "steeredByRunId")
    end

    test "a pause or a resume is refused and the turn keeps working", context do
      tid = thread(context, "claudeAgent")
      send_message(tid, "wait for it")
      await_runs(tid, ["running"])

      for command <- ["/goal pause", "/goal resume"] do
        assert {:error, "Claude goals cannot be paused or resumed." <> _} = dispatch(tid, command)
        send_message(tid, command, queued())

        assert {:error, "Claude goals cannot be paused or resumed." <> _} =
                 promote(tid, command)
      end

      assert [{_, %{"status" => "running"}} | _] = runs(tid)
    end
  end

  # The MC compacts a long idle Claude thread before the user's message, which waits for it.
  describe "on a long idle Claude thread" do
    setup %{tmp_dir: dir} = context do
      how = Path.join(dir, "compact")
      HalC2.Test.Env.put_system("FAKE_CLAUDE_COMPACT_FILE", how)
      HalC2.Test.Env.put_system("FAKE_CLAUDE_PROMPT_LOG", Path.join(dir, "prompts.log"))
      tid = thread(context, "claudeAgent")
      send_message(tid, "hello cache 1h")
      await_runs(tid, ["completed"])
      idle(tid)
      File.write!(how, "hold")
      %{tid: tid, prompts: Path.join(dir, "prompts.log")}
    end

    test "goals sent while it compacts wait for the user's message, and the last one stands",
         %{tid: tid} = context do
      send_message(tid, "Carry on", %{"compactFirst" => true})
      [_, compaction, _] = await_runs(tid, ["completed", "running", "queued"])
      assert HalC2.Orchestration.Compact.idle?(compaction["userMessageId"])

      goals = ["/goal make it build", "/goal clear", "/goal make the tests pass"]
      for text <- goals, do: send_message(tid, text)
      assert queue(tid) == ["Carry on" | goals]
      assert %{"status" => "running"} = running = runs(tid) |> Enum.at(1) |> elem(1)
      refute Map.has_key?(running, "steeredByRunId")

      compacted(tid)
      await(tid, fn _ -> goal(tid)["objective"] == "make the tests pass" end)

      # The clear may be over before the goal after it takes its turn.
      assert [_, {"/compact", compacted}, {"Carry on", carried}, {_, built}, {_, _}, {last, _}] =
               runs(tid)

      assert {"completed", "completed", "interrupted", "/goal make the tests pass"} ==
               {compacted["status"], carried["status"], built["status"], last}

      assert Enum.count(prompts(context), &(&1 == "Carry on")) == 1
    end

    test "a goal sent now from the queue stops the compaction and keeps the user's message",
         %{tid: tid} = context do
      send_message(tid, "Carry on", %{"compactFirst" => true})
      await_runs(tid, ["completed", "running", "queued"])

      send_message(tid, "/goal make the tests pass")
      assert {:ok, _} = promote(tid, "/goal make the tests pass")
      await_runs(tid, ~w(completed interrupted running queued))
      assert {"Carry on", waits} = List.last(runs(tid))
      refute waits["queueHeld"]

      send_message(tid, "/goal clear")
      await_runs(tid, ~w(completed interrupted interrupted completed completed))
      assert Enum.count(prompts(context), &(&1 == "Carry on")) == 1
    end

    test "a new goal has it compacted first, as a message does", %{tid: tid} do
      send_message(tid, "/goal make the tests pass", %{"compactFirst" => true})
      [_, compaction, _] = await_runs(tid, ["completed", "running", "queued"])
      assert HalC2.Orchestration.Compact.idle?(compaction["userMessageId"])
      compacted(tid)
      await_runs(tid, ["completed", "completed", "running"])
      await(tid, fn _ -> goal(tid)["objective"] == "make the tests pass" end)
    end

    # Claude reads nothing of the history for them.
    test "looking at a goal or clearing it is answered at once", %{tid: tid} do
      for text <- ["/goal", "/goal clear"] do
        idle(tid)
        send_message(tid, text, %{"compactFirst" => true})
        before = length(runs(tid)) - 1
        await_runs(tid, List.duplicate("completed", before + 1))
      end

      assert ["hello cache 1h", "/goal", "/goal clear"] = Enum.map(runs(tid), &elem(&1, 0))
    end
  end

  # --- helpers ----------------------------------------------------------------------

  defp thread(%{work: work}, instance \\ "codex") do
    tid = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => tid,
        "projectId" => "project-1",
        "title" => "Goals",
        "modelSelection" => %{"instanceId" => instance, "model" => "model"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    tid
  end

  defp queued, do: %{"dispatchMode" => %{"type" => "queue_after_active"}, "deliveryIntent" => nil}

  # As the composer sends: the MC decides the delivery.
  defp dispatch(tid, text, fields \\ %{}) do
    Orchestration.dispatch(
      Map.merge(
        %{
          "type" => "message.dispatch",
          "threadId" => tid,
          "messageId" => "message-#{System.unique_integer([:positive])}",
          "text" => text,
          "attachments" => [],
          "dispatchMode" => %{"type" => "start_immediately"},
          "deliveryIntent" => "auto"
        },
        fields
      )
      |> Map.reject(fn {_, value} -> value == nil end)
    )
  end

  defp send_message(tid, text, fields \\ %{}), do: assert({:ok, _} = dispatch(tid, text, fields))

  defp queued_run(tid, text) do
    {_, run} = Enum.find(runs(tid), &(elem(&1, 0) == text and elem(&1, 1)["status"] == "queued"))
    run
  end

  defp change(tid, type, text, fields \\ %{}) do
    run = queued_run(tid, text)
    command = Map.merge(%{"type" => type, "threadId" => tid, "runId" => run["id"]}, fields)
    assert {:ok, _} = Orchestration.dispatch(command)
  end

  # Once the prepared turn starts, each goal takes over from the one before it.
  defp assert_last_stands(tid, run_id, text) do
    :ok = Orchestration.release_prepared(tid, run_id)
    "/goal " <> objective = text
    await(tid, fn state -> provider(state)["goal"]["objective"] == objective end)
    await(tid, fn _ -> Enum.any?(runs(tid), &match?({^text, %{"status" => "running"}}, &1)) end)
    refute Enum.any?(queue(tid), &String.starts_with?(&1, "/goal"))
  end

  defp promote(tid, text, target \\ nil) do
    run = queued_run(tid, text)

    active =
      target || Enum.find_value(runs(tid), fn {_, r} -> r["status"] == "running" && r["id"] end)

    Orchestration.dispatch(%{
      "type" => "queued-message.promote-to-steer",
      "threadId" => tid,
      "queuedRunId" => run["id"],
      "targetRunId" => active
    })
  end

  defp hold_queue(tid) do
    HalC2.Streams.transact(tid, :thread, fn state ->
      {for(
         %{"status" => "queued", "id" => id} <- StreamState.list(state, "run"),
         do: Orchestration.upsert(state, "run", id, &Map.put(&1, "queueHeld", true))
       ), :ok}
    end)
  end

  # A run that waits for its workspace, as a launch's first message does.
  defp preparing(tid, text) do
    command = %{
      "threadId" => tid,
      "messageId" => "message-prepared",
      "text" => text,
      "dispatchMode" => %{"type" => "defer_start"}
    }

    {:ok, _} =
      HalC2.Streams.transact(tid, :thread, &Orchestration.decide_dispatch(&1, tid, command))

    [{_, %{"status" => "preparing", "id" => id}}] = runs(tid)
    id
  end

  # As if the thread had done nothing for two hours.
  defp idle(tid) do
    ago = HalC2.Projection.JS.iso(System.system_time(:millisecond) - 2 * 3_600_000)

    HalC2.Streams.transact(tid, :thread, fn state ->
      runs =
        for %{"id" => id} <- StreamState.list(state, "run"),
            do: Orchestration.upsert(state, "run", id, &Map.put(&1, "completedAt", ago))

      turns =
        for %{"id" => id, "tokenUsage" => %{}} <- StreamState.list(state, "provider-turn") do
          Orchestration.upsert(
            state,
            "provider-turn",
            id,
            &put_in(&1, ["tokenUsage", "promptCacheExpiresAt"], ago)
          )
        end

      {Enum.reject(runs ++ turns, &is_nil/1), :ok}
    end)
  end

  # Claude ends the compaction it was held at.
  defp compacted(tid) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, tid)
    %{session: session} = :sys.get_state(pid)
    result = %{"type" => "result", "subtype" => "success", "is_error" => false, "result" => ""}
    send(pid, {:claude, session, {:message, Map.put(result, "local_command", "compact")}})
  end

  defp prompts(%{prompts: log}) do
    for line <- log |> File.read!() |> String.split("\n", trim: true), do: String.trim(line, "\"")
  end

  # Claude's Stop hook finds the goal unmet in the running turn, and Claude goes on.
  defp claude_checks(tid, objective) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, tid)
    %{session: session} = :sys.get_state(pid)

    send(
      pid,
      {:claude, session,
       {:message,
        %{
          "type" => "user",
          "isSynthetic" => true,
          "message" => %{
            "content" => "Stop hook feedback:\n[#{objective}]: the tests still fail"
          }
        }}}
    )
  end

  defp state(tid), do: HalC2.Streams.state(tid)
  defp provider(state), do: state |> StreamState.list("provider-thread") |> List.first() || %{}
  defp goal(tid), do: provider(state(tid))["goal"]

  # The thread's runs with their messages' texts: those begun in order, then the queue.
  defp runs(tid) do
    state = state(tid)
    messages = StreamState.get(state, "message")

    state
    |> StreamState.list("run")
    |> Enum.sort_by(&{&1["status"] == "queued", &1["queuePosition"], &1["ordinal"]})
    |> Enum.map(&{messages[&1["userMessageId"]]["text"], &1})
  end

  defp queue(tid), do: for({text, %{"status" => "queued"}} <- runs(tid), do: text)

  defp await_runs(tid, statuses) do
    await(tid, fn _ -> Enum.map(runs(tid), &elem(&1, 1)["status"]) == statuses end)
    Enum.map(runs(tid), &elem(&1, 1))
  end

  defp await(tid, fun) do
    unless fun.(state(tid)) do
      receive do
        {:hal_c2_stream, ^tid, _} -> await(tid, fun)
      after
        15_000 ->
          flunk("still #{inspect(for {text, run} <- runs(tid), do: {text, run["status"]})}")
      end
    end
  end

  # What the MC asked Codex, by method.
  defp asked(%{log: log}) do
    case File.read(log) do
      {:ok, text} ->
        for line <- String.split(text, "\n", trim: true), do: JSON.decode!(line)["method"]

      _ ->
        []
    end
  end
end
