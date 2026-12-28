defmodule HalC2.MuseOwnTurnsTest do
  import HalC2.Test.Shell, only: [sh: 1]
  # hal-c2#1684, hal-c2#1413: Muse goes on by itself after its run completed, when a
  # workflow or a background command it started ends. That turn is a run on the thread:
  # shown, stopped and answered like any other. Driven through the fake `muse serve`,
  # which starts a turn of its own after the run ("ownTurn"), at once or on SIGCONT.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Muse.ThreadRuntime
  alias HalC2.Orchestration.{Delegation, Recovery, Wake}
  alias HalC2.Subprocess.Durable

  @moduletag :tmp_dir
  @tid "muse-own-thread"
  @parent "muse-own-parent"
  @fake Path.expand("../support/fake_muse_msp.py", __DIR__)

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :wake_hook)
      Application.delete_env(:hal_c2, :wake_pause)
      HalC2.Acp.forget("muse")
      if previous, do: Application.put_env(:hal_c2, :home, previous)
    end)

    work = Path.join(dir, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Orchestration.TurnWatch)
    start_supervised!({Registry, keys: :unique, name: HalC2.Muse.Registry})

    for {name, id} <- [
          {HalC2.Codex.Registry, :codex},
          {HalC2.Claude.Registry, :claude},
          {HalC2.Acp.Registry, :acp},
          {HalC2.Pi.Registry, :pi}
        ],
        do: start_supervised!({Registry, keys: :unique, name: name}, id: id)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    start_supervised!(Wake)

    start_supervised!({Registry, keys: :duplicate, name: Delegation.Waits}, id: Delegation.Waits)

    start_supervised!(HalC2.Settings)
    HalC2.Acp.forget("muse")

    {:ok, %{work: work, fake: Path.join(dir, "fake-muse")}}
  end

  test "a turn Muse starts by itself is a run with its messages, tools and usage", context do
    own = [
      %{"shell" => "mix test"},
      %{"usage" => %{"inputTokens" => 70, "outputTokens" => 7}},
      %{"text" => "The tests passed."},
      %{"contextAfter" => %{"usedTokens" => 4321, "windowTokens" => 200_000}}
    ]

    start_thread(context, [%{"text" => "Tests are running."}, own_turn("own-1", own)])
    send_message("m1", "start the tests")

    state =
      await(fn state ->
        match?([_, %{"status" => "completed"}], runs(state)) and
          usage(state, List.last(runs(state)))["usedTokens"] == 4321
      end)

    assert [first, own_run] = runs(state)
    assert first["status"] == "completed"
    assert texts(state, first) == ["Tests are running."]
    assert texts(state, own_run) == ["The tests passed."]
    assert [%{"status" => "completed", "input" => "mix test"}] = commands(state, own_run)
    assert %{"inputTokens" => 70, "outputTokens" => 7} = usage(state, own_run)
    refute usage(state, first)["usedTokens"]

    # Nothing was sent to Muse for it, and the message that stands for it is the agent's.
    assert [_] = received(context, "turn/start")
    message = StreamState.fetch(state, "message", own_run["userMessageId"])
    assert %{"createdBy" => "agent", "text" => "Muse Code continued on its own."} = message

    # The next message is a turn like any other.
    send_message("m2", "and now?")
    state = await_runs(["completed", "completed", "completed"])
    assert ["Reply to and now? after [start the tests]"] = texts(state, List.last(runs(state)))
  end

  # The Muse property: Muse sends a turn's usage as it starts the next one, and one it
  # refused to start came between.
  test "usage Muse sends late stays with its turn, though the next one was refused", context do
    context_after = %{"usedTokens" => 4321, "windowTokens" => 200_000}

    steps = [
      %{"text" => "Started."},
      %{"contextAfter" => context_after, "late" => true}
    ]

    start_thread(context, steps)
    send_message("m1", "start the tests")
    await_runs(["completed"])

    path = Path.join(context.fake, "config.json")
    config = File.read!(path)
    refusing = Map.put(JSON.decode!(config), "refuseStart", %{"message" => "Busy."})
    File.write!(path, JSON.encode!(refusing))
    send_message("m2", "and now?")
    await_runs(["completed", "failed"])

    File.write!(path, config)
    send_message("m3", "try again")
    state = await_runs(["completed", "failed", "completed"])
    assert [first, refused, _last] = runs(state)
    assert usage(state, first)["usedTokens"] == 4321
    refute usage(state, refused)["usedTokens"]
  end

  test "a turn of Muse's own is at work until Muse ends it, and ends as Muse ended it",
       context do
    own = [%{"text" => "Reading the results."}, %{"waitInterrupt" => true}]
    start_thread(context, [%{"text" => "Started."}, own_turn("own-1", own, held: true)])
    send_message("m1", "start the tests")
    await_runs(["completed"])

    signal(context, "CONT")
    state = await_text("Reading the results.")
    assert [_, %{"status" => "running"} = own_run] = runs(state)
    assert Orchestration.release_session(@tid) == :busy

    signal(context, "USR1")
    state = await_runs(["completed", "failed"])
    assert texts(state, own_run) == ["Reading the results."]

    assert "Something went wrong." in failures(state, own_run)

    assert Orchestration.release_session(@tid) == :ok
  end

  test "Stop reaches a turn Muse started by itself", context do
    waiting(context)
    [_, own_run] = runs(state())
    interrupt(own_run["id"])
    await_runs(["completed", "interrupted"])
    assert [%{"turnId" => "own-1"}] = received(context, "turn/interrupt")

    # What Muse still says of it starts nothing.
    late(["own-1"])
    assert Enum.map(runs(state()), & &1["status"]) == ["completed", "interrupted"]

    send_message("m2", "go on")
    await_runs(["completed", "interrupted", "completed"])
  end

  test "a steer reaches a turn Muse started by itself", context do
    waiting(context)
    send_message("m2", "only the unit tests", "steer_active")
    state = await_runs(["completed", "completed"])
    assert "steered: only the unit tests" in texts(state, List.last(runs(state)))
    assert [%{"expectedTurnId" => "own-1"}] = received(context, "turn/steer")
    assert [_] = received(context, "turn/start")
  end

  test "a message queued behind a turn of Muse's own runs once that ends", context do
    waiting(context)
    send_message("m2", "what next?")
    await_runs(["completed", "running", "queued"])
    assert [_] = received(context, "turn/start")

    signal(context, "USR1")
    state = await(&match?([_, _, %{"status" => "completed"}], runs(&1)))
    assert [_, %{"status" => "failed"}, last] = runs(state)
    # The failed turn may be missing from what Muse kept, so the message brings it along.
    assert [reply] = texts(state, last)
    assert reply =~ "what next? after [start the tests]"
    assert [_, _] = received(context, "turn/start")
  end

  # The user's message gets to the thread before the run of Muse's own turn does: its run
  # shows that turn, then its own, and the run that comes after has nothing to show.
  test "a message that crosses the start of Muse's own turn loses nothing", context do
    hold_wakes()
    own = [%{"text" => "Half of them passed."}, %{"waitInterrupt" => true}]
    start_thread(context, [%{"text" => "Started."}, own_turn("own-1", own)])
    send_message("m1", "start the tests")
    assert_receive {:wake_held, task}, 5_000
    await_runs(["completed"])
    # Muse's turn has no run, but the runtime is not idle.
    assert Orchestration.release_session(@tid) == :busy

    send_message("m2", "what next?")
    state = await_text("Half of them passed.")
    assert [_, %{"status" => "running"} = users] = runs(state)
    send(task, {:go, :ok})
    :ok = Wake.drain()

    signal(context, "USR1")
    state = await_runs(["completed", "completed", "completed"])
    [_, _, wakes] = runs(state)

    assert texts(state, users) == [
             "Half of them passed.",
             "Reply to what next? after [start the tests]"
           ]

    assert texts(state, wakes) == []
    assert [_, _] = received(context, "turn/start")
    assert Orchestration.release_session(@tid) == :ok
  end

  test "late word of turns that ended starts no run", context do
    start_thread(context, [%{"text" => "Started."}, own_turn("own-1", [%{"text" => "Done."}])])
    send_message("m1", "start the tests")
    await_runs(["completed", "completed"])
    [%{"commandId" => first}] = received(context, "turn/start")
    late([first, "own-1"])
    assert [_, _] = runs(state())
    assert Orchestration.release_session(@tid) == :ok
  end

  test "Muse is stopped at a turn of its own no run comes for", context do
    HalC2.Test.Env.put_app(:wake_hook, {__MODULE__, :refuse_wake, []})
    HalC2.Test.Env.put_app(:wake_pause, {__MODULE__, :no_pause, []})

    start_thread(context, [
      %{"text" => "Started."},
      own_turn("own-1", [%{"waitInterrupt" => true}])
    ])

    send_message("m1", "start the tests")
    await_runs(["completed"])
    await_received(context, "turn/interrupt")
    :ok = Wake.drain()
    assert [%{"turnId" => "own-1"}] = received(context, "turn/interrupt")
    assert %{wakes: []} = :sys.get_state(runtime())
    assert Orchestration.release_session(@tid) == :ok
  end

  test "Muse is stopped at a turn of its own whose queued run was cancelled", context do
    hold_wakes()

    start_thread(context, [
      %{"text" => "Started."},
      own_turn("own-1", [%{"waitInterrupt" => true}])
    ])

    send_message("m1", "start the tests")
    assert_receive {:wake_held, task}, 5_000
    %{wakes: [%{message: id}]} = :sys.get_state(runtime())
    # Another message's is not its own.
    ThreadRuntime.queued_run_cancelled(@tid, "m1")
    assert %{wakes: [_]} = :sys.get_state(runtime())
    ThreadRuntime.queued_run_cancelled(@tid, id)
    assert %{wakes: []} = :sys.get_state(runtime())
    assert [%{"turnId" => "own-1"}] = received(context, "turn/interrupt")
    send(task, {:go, :ok})
    :ok = Wake.drain()
    await_runs(["completed", "completed"])
  end

  test "Muse exiting at a turn of its own before its run came fails that run", context do
    hold_wakes()
    own = [%{"text" => "Half of them passed."}, %{"waitInterrupt" => true}]
    start_thread(context, [%{"text" => "Started."}, own_turn("own-1", own)])
    send_message("m1", "start the tests")
    assert_receive {:wake_held, task}, 5_000
    await_wake(&(length(&1.buffer) >= 4))
    signal(context, "KILL")
    await_wake(&(&1.open == false))

    send(task, {:go, :ok})
    state = await_runs(["completed", "failed"])
    assert texts(state, List.last(runs(state))) == ["Half of them passed."]
    send_message("m2", "go on")
    await_runs(["completed", "failed", "completed"])
  end

  test "Muse losing events at a turn of its own before its run came fails that run", context do
    hold_wakes()
    own = [%{"text" => "Half of them passed."}, %{"waitInterrupt" => true}]
    start_thread(context, [%{"text" => "Started."}, own_turn("own-1", own)])
    send_message("m1", "start the tests")
    assert_receive {:wake_held, task}, 5_000
    await_wake(&(length(&1.buffer) >= 4))
    %{conn: conn, session: session} = :sys.get_state(runtime())
    gap = {:notification, "view/gap", %{"sessionId" => session}}
    send(runtime(), {:json_rpc, conn, gap})
    assert %{conn: nil, wakes: [%{open: false}]} = :sys.get_state(runtime())

    send(task, {:go, :ok})
    state = await_runs(["completed", "failed"])
    own_run = List.last(runs(state))
    assert texts(state, own_run) == ["Half of them passed."]
    assert own_run["failure"] =~ "Muse Code lost session events."
  end

  test "an access mode set between turns holds for the turn Muse starts next", context do
    start_thread(context, [
      %{"text" => "Started."},
      own_turn("own-1", [%{"shell" => "rm x"}], held: true)
    ])

    send_message("m1", "start the tests")
    await_runs(["completed"])

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => @tid,
        "runtimeMode" => "approval-required"
      })

    assert %{turn: nil} = :sys.get_state(runtime())

    assert %{"mode" => "promptUnmatched"} =
             List.last(received(context, "session/setApprovalMode"))

    signal(context, "CONT")

    await(
      &Enum.any?(StreamState.list(&1, "runtime-request"), fn r -> r["status"] == "pending" end)
    )

    interrupt(List.last(runs(state()))["id"])
    await_runs(["completed", "interrupted"])
  end

  test "the MC that takes Muse over in a turn of its own goes on with it", context do
    durable_programs()
    waiting(context)
    leave(runtime())
    assert Recovery.run() == []
    Recovery.start_reattach()
    :ok = Wake.drain()
    assert %{turn: %{}, native: "own-1"} = :sys.get_state(runtime())
    send_message("m2", "only the unit tests", "steer_active")
    state = await_runs(["completed", "completed"])

    assert texts(state, List.last(runs(state))) == [
             "Reading the results.",
             "steered: only the unit tests"
           ]

    stop_durable(runtime())
  end

  test "a turn of Muse's own still without a run when the MC stopped gets one from the next",
       context do
    durable_programs()
    hold_wakes()
    own = [%{"text" => "Reading the results."}, %{"waitInterrupt" => true}]
    start_thread(context, [%{"text" => "Started."}, own_turn("own-1", own)])
    send_message("m1", "start the tests")
    assert_receive {:wake_held, task}, 5_000
    await_wake(&(length(&1.buffer) >= 4))
    leave(runtime())
    Process.exit(task, :kill)
    Application.delete_env(:hal_c2, :wake_hook)

    assert :ok = ThreadRuntime.adopt(@tid, Durable.survivors_peek()[@tid])
    state = await_text("Reading the results.")
    assert [%{"status" => "completed"}, %{"status" => "running"} = own_run] = runs(state)
    interrupt(own_run["id"])
    await_runs(["completed", "interrupted"])
    stop_durable(runtime())
  end

  describe "a delegated child" do
    # hal-c2#1413: the first run ends with word of what the child waits for, and the
    # answer comes in the turn Muse starts once that is done.
    test "answers its caller with what Muse finds in a turn of its own, once", context do
      own = [%{"text" => "All 12 tests passed."}]

      start_child(context, [
        %{"text" => "Waiting for the tests."},
        own_turn("own-1", own, held: true)
      ])

      send_message("m1", "start the tests")
      await(@parent, &match?([_], results(&1)))
      signal(context, "CONT")

      state = await(@parent, &match?([_, _], results(&1)))
      assert [first, second] = results(state)
      assert first["text"] =~ "Waiting for the tests."
      assert second["text"] =~ "All 12 tests passed."
      refute second["text"] =~ "Waiting for the tests."

      assert [%{"id" => "task"}, %{"status" => "completed", "result" => "All 12 tests passed."}] =
               tasks(state)

      await_runs(["completed", "completed"])
      :ok = Wake.drain()
      assert [_, _] = results(state(@parent))
    end

    # Its run ended with the subagent still running, and nothing follows the subagent.
    test "whose subagent ends after its run tells its caller", context do
      HalC2.Test.Env.put_app(:muse_follow_up_ms, 0)
      start_child(context, going_on())
      send_message("m1", "start the tests")
      await(&match?([%{"status" => "running"}], subagents(&1)))
      await_runs(["completed"])
      assert [] = results(state(@parent))

      signal(context, "CONT")
      state = await(@parent, &match?([_], results(&1)))
      assert [%{"text" => text}] = results(state)
      assert text =~ "Started."
      assert [%{"id" => "task", "status" => "completed"}] = tasks(state)
    end

    test "whose subagent Muse goes on after answers with that turn alone", context do
      # Longer than the test: only the turn of Muse's own reports.
      HalC2.Test.Env.put_app(:muse_follow_up_ms, 600_000)
      start_child(context, going_on())
      send_message("m1", "start the tests")
      await_runs(["completed"])
      signal(context, "CONT")
      await(&match?([%{"status" => "completed"}], subagents(&1)))
      assert [] = results(state(@parent))

      # The time for that turn to start runs out once it has.
      heard("turn/started", %{"turnId" => "own-1"})
      await_runs(["completed", "running"])
      %{children: %{ended: [%{key: child}]}} = :sys.get_state(runtime())
      send(runtime(), {:child_ended, child})
      assert %{turn: %{}} = :sys.get_state(runtime())
      assert [] = results(state(@parent))

      heard("turn/completed", %{"turnId" => "own-1", "terminal" => "completed"})
      state = await(@parent, &match?([_], results(&1)))
      assert [%{"id" => "task", "status" => "completed"}] = tasks(state)
    end

    test "is cancelled by its caller at a turn Muse started by itself", context do
      own = [%{"text" => "Reading the results."}, %{"waitInterrupt" => true}]

      start_child(context, [
        %{"text" => "Waiting for the tests."},
        own_turn("own-1", own, held: true)
      ])

      send_message("m1", "start the tests")
      await(@parent, &match?([_], results(&1)))
      signal(context, "CONT")
      await_text("Reading the results.")

      assert [_, %{"status" => "running", "id" => task_id}] = tasks(state(@parent))
      assert {:ok, _} = Delegation.cancel(@parent, task_id)
      await_runs(["completed", "interrupted"])
      assert [%{"turnId" => "own-1"}] = received(context, "turn/interrupt")
      assert [_, %{"status" => "cancelled"}] = tasks(state(@parent))
      assert [_] = results(state(@parent))
    end

    test "whose turn of Muse's own gets no run ends that task as failed", context do
      own = own_turn("own-1", [%{"waitInterrupt" => true}], held: true)
      start_child(context, [%{"text" => "Waiting for the tests."}, own])
      send_message("m1", "start the tests")
      await(@parent, &match?([_], results(&1)))

      # Only the child's wake: the caller's own result is a message as well.
      HalC2.Test.Env.put_app(:wake_hook, {__MODULE__, :refuse_wake, []})
      HalC2.Test.Env.put_app(:wake_pause, {__MODULE__, :no_pause, []})
      signal(context, "CONT")

      state = await(@parent, &match?([_, %{"status" => "failed"}], tasks(&1)))
      assert List.last(tasks(state))["result"] =~ "The follow-up was not sent"
      await_received(context, "turn/interrupt")
      :ok = Wake.drain()
      assert [_, _] = tasks(state(@parent))
      assert [%{"status" => "completed"}] = runs(state())
    end
  end

  # What a completed turn leaves running (`HalC2.Muse.Children`).
  describe "a subagent that goes on after its turn" do
    @started %{"kind" => "subagent", "subagentId" => "sub-1", "objective" => "Check the tests"}

    test "is stopped between turns with Muse, once", context do
      left_running(context)
      [run] = runs(state())
      interrupt(run["id"])
      assert [%{"status" => "cancelled", "result" => nil}] = subagents(state())
      assert %{conn: nil} = :sys.get_state(runtime())
      # The run it came from ended before, and stays as it did.
      assert [^run] = runs(state())

      stopped = subagents(state())
      interrupt(run["id"])
      send_message("m2", "go on")
      await_runs(["completed", "completed"])
      assert subagents(state()) == stopped
    end

    test "ends with a runtime the thread no longer needs", context do
      left_running(context)
      assert Orchestration.release_session(@tid) == :ok
      state = await(&match?([%{"status" => "interrupted"}], subagents(&1)))
      assert [%{"status" => "completed"}] = runs(state)
    end

    test "answers the MC that takes Muse over", context do
      durable_programs()
      left_running(context)
      leave(runtime())
      assert Recovery.run() == []
      Recovery.start_reattach()
      :ok = Wake.drain()
      assert [%{"status" => "running"}] = subagents(state())

      signal(context, "CONT")
      state = await(&match?([%{"status" => "completed"}], subagents(&1)))
      assert [%{"result" => "All 12 passed."}] = subagents(state)
      stop_durable(runtime())
    end

    test "is not asked for again once its request is answered", context do
      left_running(context)
      request = asked("approval-1", %{"agentId" => "sub-1"})
      heard("approval/requested", request)
      assert [%{"approvalId" => "approval-1"}] = received(context, "approval/decide")

      heard("approval/updated", request)
      heard("approval/resolved", %{"approvalId" => "approval-1", "decision" => "approved"})
      heard("approval/requested", request)
      assert [_] = received(context, "approval/decide")
      assert StreamState.list(state(), "runtime-request") == []

      # A further requirement of an approval in Muse is a question of its own.
      left = asked("approval-2", %{"agentId" => "sub-1"})
      heard("approval/requested", left)
      heard("approval/updated", %{left | "currentRequirementId" => "req-2"})

      assert [
               %{"approvalId" => "approval-1"},
               %{"approvalId" => "approval-2", "requirementId" => "req-1"},
               %{"approvalId" => "approval-2", "requirementId" => "req-2"}
             ] = received(context, "approval/decide")
    end

    test "takes its open request with it as Muse dies", context do
      left_running(context, "approval-required")
      heard("approval/requested", asked("approval-1", %{"agentId" => "sub-1"}))
      assert ["pending"] = requests(state())
      signal(context, "KILL")
      state = await(&(requests(&1) != ["pending"]))

      # Nothing waits on it: its item is not left asking either.
      assert [{"expired", "Provider session failed" <> _}] = ends(state)

      assert ["cancelled"] =
               for(
                 %{"type" => "approval_request"} = item <- StreamState.list(state, "turn-item"),
                 do: item["status"]
               )
    end

    test "has its open request closed with a session the thread no longer needs", context do
      left_running(context, "approval-required")
      heard("approval/requested", asked("approval-1", %{"agentId" => "sub-1"}))
      assert Orchestration.release_session(@tid) == :ok
      state = await(&(requests(&1) != ["pending"]))
      assert [{"cancelled", "Provider session was closed" <> _}] = ends(state)
    end

    test "has the request of an earlier run closed as a later one is lost with Muse", context do
      left_running(context, "approval-required")
      send_message("m2", "wait")
      await_text("Waiting.")
      heard("approval/requested", asked("approval-1", %{"agentId" => "sub-1"}))
      signal(context, "KILL")
      state = await_runs(["completed", "failed"])
      assert [{"expired", "Provider session failed" <> _}] = ends(state)
    end

    test "whose runtime died has its open request closed as the session is", context do
      left_running(context, "approval-required")
      heard("approval/requested", asked("approval-1", %{"agentId" => "sub-1"}))
      runtime = runtime()
      ref = Process.monitor(runtime)
      Process.exit(runtime, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}
      assert ["pending"] = requests(state())

      [session] = StreamState.list(state(), "provider-session")

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "provider-session.detach",
          "threadId" => @tid,
          "providerSessionId" => session["id"]
        })

      assert [{"cancelled", "Provider session was closed" <> _}] = ends(state())
    end

    test "keeps running as a later turn stops, which takes its own requests", context do
      left_running(context, "approval-required")
      send_message("m2", "wait")
      await_text("Waiting.")
      %{native: native} = :sys.get_state(runtime())

      # An agent Muse has not named before asks for the turn, the subagent for itself.
      unknown = Map.put(asked("approval-1", %{"agentId" => "other"}), "turnId", native)
      heard("approval/requested", unknown)
      heard("approval/requested", asked("approval-2", %{"agentId" => "sub-1"}))
      assert ["pending", "pending"] = requests(state())

      interrupt(List.last(runs(state()))["id"])
      state = await_runs(["completed", "interrupted"])
      assert ["cancelled", "pending"] = requests(state)
      assert [%{"status" => "running"}] = subagents(state)

      signal(context, "CONT")
      state = await(&(requests(&1) == ["cancelled", "cancelled"]))
      assert [%{"status" => "completed"}] = subagents(state)
      assert received(context, "approval/decide") == []
    end
  end

  # A thread whose first turn is over and left a subagent running, which answers on SIGCONT.
  defp left_running(context, mode \\ "full-access") do
    steps = going_on()
    wait = %{"match" => "wait", "steps" => [%{"text" => "Waiting."}, %{"waitInterrupt" => true}]}
    start_thread(context, steps, %{"turns" => [wait]})

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => @tid,
        "runtimeMode" => mode
      })

    send_message("m1", "start the tests")
    state = await_runs(["completed"])
    assert [%{"status" => "running"}] = subagents(state)
  end

  # A turn that starts a subagent and is over before the subagent answers, on SIGCONT.
  defp going_on do
    answer = %{"as" => "look", "status" => "completed", "result" => %{"text" => "All 12 passed."}}

    [
      %{"item" => Map.put(@started, "as", "look")},
      %{"text" => "Started."},
      %{"after" => [[%{"item" => answer}]]}
    ]
  end

  defp asked(id, origin) do
    %{
      "approvalId" => id,
      "currentRequirementId" => "req-1",
      "subject" => %{"kind" => "shell", "command" => "npm test"},
      "availableChoices" => [%{"choiceId" => "once", "decision" => "approved", "scope" => "once"}],
      "subagentOrigin" => origin
    }
  end

  # The runtime takes in what Muse says before this returns.
  defp heard(method, params) do
    %{conn: conn, session: session} = :sys.get_state(runtime())
    params = Map.put(params, "sessionId", session)
    send(runtime(), {:json_rpc, conn, {:notification, method, params}})
    %{conn: ^conn} = :sys.get_state(runtime())
  end

  defp subagents(state), do: StreamState.list(state, "subagent")

  defp requests(state) do
    state
    |> StreamState.list("runtime-request")
    |> Enum.sort_by(& &1["id"])
    |> Enum.map(& &1["status"])
  end

  # How each request ended: its status and what it says of its session.
  defp ends(state) do
    state
    |> StreamState.list("runtime-request")
    |> Enum.sort_by(& &1["id"])
    |> Enum.map(&{&1["status"], &1["responseCapability"]["reason"]})
  end

  # A thread at a turn Muse started by itself, which waits for a steer, a stop or SIGUSR1.
  defp waiting(context) do
    own = [%{"text" => "Reading the results."}, %{"waitInterrupt" => true}]
    start_thread(context, [%{"text" => "Started."}, own_turn("own-1", own)])
    send_message("m1", "start the tests")
    state = await_text("Reading the results.")
    assert [%{"status" => "completed"}, %{"status" => "running"}] = runs(state)
  end

  defp interrupt(run_id) do
    {:ok, _} =
      Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid, "runId" => run_id})
  end

  # What Muse may still say of `turns` once they are over.
  defp late(turns) do
    runtime = runtime()
    %{conn: conn, session: session} = :sys.get_state(runtime)

    for turn <- turns,
        {method, params} <- [
          {"turn/started", %{"turnId" => turn}},
          {"item/completed", %{"item" => late_item(turn)}},
          {"session/tokenUsage", %{"turnId" => turn, "usage" => %{"inputTokens" => 1}}},
          {"turn/completed", %{"turnId" => turn, "terminal" => "completed"}}
        ],
        do:
          send(
            runtime,
            {:json_rpc, conn, {:notification, method, Map.put(params, "sessionId", session)}}
          )

    assert %{turn: nil, wakes: []} = :sys.get_state(runtime)
    :ok = Wake.drain()
  end

  defp late_item(turn),
    do: %{
      "itemId" => "late-" <> turn,
      "turnId" => turn,
      "kind" => "agentMessage",
      "status" => "completed",
      "revision" => 1,
      "text" => "Late."
    }

  # The thread takes a wake's run once the test lets it go (`{:go, :ok}`).
  defp hold_wakes, do: HalC2.Test.Env.put_app(:wake_hook, {__MODULE__, :hold_wake, [self()]})

  def hold_wake(test, _command) do
    ref = Process.monitor(test)
    send(test, {:wake_held, self()})

    receive do
      {:go, result} -> result
      {:DOWN, ^ref, _, _, _} -> {:error, "the test ended"}
    after
      60_000 -> {:error, "never let go"}
    end
  end

  def refuse_wake(_command), do: {:error, "refused"}
  def no_pause(_attempt), do: 0

  defp runtime do
    [{pid, _}] = Registry.lookup(HalC2.Muse.Registry, @tid)
    pid
  end

  # The runtime's only wake, once `done?`: no event of the thread tells of it.
  defp await_wake(done?) do
    %{wakes: [wake]} = :sys.get_state(runtime())

    unless done?.(wake) do
      Process.sleep(20)
      await_wake(done?)
    end
  end

  # Muse outlives its runtime, as across an MC restart.
  defp durable_programs do
    HalC2.Test.Env.put_app(:durable_programs, true)
    HalC2.Test.Env.put_app(:durable_look_seconds, 1)
    on_exit(fn -> Recovery.leaving(false) end)
  end

  # The MC stops: the runtime goes, and Muse stays.
  defp leave(runtime) do
    ref = Process.monitor(:sys.get_state(runtime).conn)
    Recovery.leaving(true)
    GenServer.stop(runtime, :shutdown)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    Recovery.leaving(false)
  end

  defp stop_durable(runtime) do
    ref = Process.monitor(:sys.get_state(runtime).conn)
    GenServer.stop(runtime, :shutdown)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
  end

  # Signals the thread's fake Muse, the first that started as a host.
  defp signal(context, name) do
    [pid | _] =
      for %{"start" => %{"argv" => argv, "pid" => pid}} <- log(context),
          "--disable-write" not in argv,
          do: pid

    {_, 0} = System.cmd("kill", ["-#{name}", "#{pid}"])
  end

  defp log(context) do
    context.fake
    |> Path.join("log.jsonl")
    |> File.stream!()
    |> Enum.map(&JSON.decode!/1)
  end

  defp received(context, method),
    do: for(%{"recv" => %{"method" => ^method, "params" => params}} <- log(context), do: params)

  # The fake writes down what it gets before it answers, and no event of the thread tells.
  defp await_received(context, method, tries \\ 250) do
    cond do
      received(context, method) != [] ->
        :ok

      tries == 0 ->
        flunk("Muse never got #{method}")

      true ->
        Process.sleep(20)
        await_received(context, method, tries - 1)
    end
  end

  # The steps after which Muse starts a turn of its own; "held" keeps it for SIGCONT.
  defp own_turn(id, steps, opts \\ []),
    do: %{"ownTurn" => %{"id" => id, "steps" => steps, "held" => opts[:held] == true}}

  defp start_thread(context, steps, config \\ %{}) do
    fake = context.fake
    File.mkdir_p!(Path.join(fake, "bin"))
    turns = [%{"match" => "start the tests", "steps" => steps}]

    File.write!(
      Path.join(fake, "config.json"),
      JSON.encode!(Map.update(config, "turns", turns, &(turns ++ &1)))
    )

    bin = Path.join([fake, "bin", "muse"])

    File.write!(
      bin,
      "#!/bin/sh\nexport FAKE_DIR=#{sh(fake)}\nexec python3 -u #{sh(@fake)} \"$@\"\n"
    )

    File.chmod!(bin, 0o755)

    {:ok, _} =
      HalC2.Settings.put(
        %{"providers" => %{"muse" => %{"enabled" => true, "binaryPath" => bin}}},
        elem(HalC2.Settings.get(), 1)
      )

    create_thread(@tid, context)
  end

  defp create_thread(id, context) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => id,
        "projectId" => "project-1",
        "title" => "Muse",
        "modelSelection" => %{"instanceId" => "muse", "model" => "fake/one"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => context.work
      })

    :ok = HalC2.Streams.subscribe(id, self(), nil)
  end

  # The thread as the child of a task its caller gave it, whose own turn is over.
  defp start_child(context, steps) do
    start_thread(context, steps)
    create_thread(@parent, context)
    at = "2026-12-01T10:00:00.000Z"

    run = %{
      "id" => "parent-run",
      "threadId" => @parent,
      "ordinal" => 1,
      "status" => "completed",
      "requestedAt" => at,
      "startedAt" => at,
      "completedAt" => at,
      "modelSelection" => %{"instanceId" => "muse", "model" => "fake/one"}
    }

    task = %{
      "id" => "task",
      "threadId" => @parent,
      "runId" => "parent-run",
      "origin" => "app_owned",
      "childThreadId" => @tid,
      "title" => "Test the change",
      "completionWake" => "always",
      "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
      "status" => "running",
      "startedAt" => at
    }

    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => @parent}

    {:ok, _} =
      HalC2.Streams.commit(@parent, :thread, [
        {"run", "parent-run", %{"s" => run}},
        {"subagent", "task", %{"s" => task}},
        {"node", "task",
         %{"s" => %{"id" => "task", "kind" => "subagent", "status" => "running"}}},
        {"turn-item", "turn-item:subagent:task",
         %{
           "s" => %{
             "id" => "turn-item:subagent:task",
             "nodeId" => "task",
             "ordinal" => 1,
             "type" => "subagent",
             "status" => "running"
           }
         }}
      ])

    {:ok, _} =
      HalC2.Streams.commit(@tid, :thread, [{"thread", @tid, %{"s" => %{"lineage" => lineage}}}])
  end

  defp tasks(state), do: state |> StreamState.list("subagent") |> Enum.sort_by(& &1["startedAt"])

  # The messages that brought the caller a task's result.
  defp results(state) do
    for %{"text" => text} = m <- StreamState.list(state, "message"),
        m["role"] == "user" and text =~ "<delegated_task_result",
        do: m
  end

  defp send_message(id, text, mode \\ "queue_after_active") do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => id,
        "text" => text,
        "attachments" => [],
        "modelSelection" => %{"instanceId" => "muse", "model" => "fake/one"},
        "dispatchMode" => %{"type" => mode},
        "deliveryIntent" => "auto"
      })
  end

  defp await_runs(statuses),
    do: await(&(Enum.map(runs(&1), fn run -> run["status"] end) == statuses))

  defp runs(state), do: state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

  defp texts(state, run) do
    for %{"role" => "assistant"} = m <- StreamState.list(state, "message"),
        m["runId"] == run["id"],
        do: m["text"]
  end

  defp commands(state, run) do
    for %{"type" => "command_execution"} = item <- StreamState.list(state, "turn-item"),
        item["runId"] == run["id"],
        do: item
  end

  defp failures(state, run) do
    for %{"failure" => %{"message" => why}} = item <- StreamState.list(state, "turn-item"),
        item["runId"] == run["id"],
        do: why
  end

  # The run's token usage, on its provider turn.
  defp usage(_state, nil), do: %{}

  defp usage(state, run) do
    turns = StreamState.list(state, "provider-turn")
    id = "provider-turn:muse:" <> run["id"]
    Enum.find_value(turns, %{}, &(&1["id"] == id && &1["tokenUsage"])) || %{}
  end

  defp await_text(text) do
    await(fn state -> Enum.any?(StreamState.list(state, "message"), &(&1["text"] == text)) end)
  end

  defp state(id \\ @tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))

  defp await(id \\ @tid, done?) do
    state = state(id)

    if done?.(state) do
      state
    else
      receive do
        {:hal_c2_stream, ^id, _} -> await(id, done?)
      after
        5_000 ->
          flunk("#{id} never got there: #{inspect(runs(state), limit: :infinity)}")
      end
    end
  end
end
