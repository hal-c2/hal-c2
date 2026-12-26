defmodule HalC2.ThreadMoveTest do
  # Regressions `prop/hal_c2/thread_move_prop_test.exs` found.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.{Effects, Entities}
  alias HalC2.StreamState
  alias HalC2.Test.{Env, FakeBwrap, Machines, Mc}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  setup %{tmp_dir: dir} do
    {:ok, context: %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}}
  end

  # #1039: `read/3` serves only what a move in flight carries, so a cluster
  # member cannot turn it into a read of any file on this machine.
  test "a file no move in flight carries cannot be read through a move", %{tmp_dir: dir} do
    Mc.ensure(HalC2.ThreadMove)
    secret = Path.join(dir, "secret.txt")
    File.write!(secret, "s3cret")

    assert_raise ArgumentError, fn -> HalC2.ThreadMove.read(secret, 0, 6) end
    assert_raise ArgumentError, fn -> HalC2.ThreadMove.read("/etc/hostname", 0, 4) end
  end

  # A mover killed mid-transfer skips its `after`, which took its offers back: the
  # files it offered stayed readable through `read/3` with no move in flight.
  test "a killed mover's files can no longer be read through a move", %{tmp_dir: dir} do
    carried = Path.join(dir, "carried.txt")
    other = Path.join(dir, "other.txt")
    for path <- [carried, other], do: File.write!(path, "files")

    # As `transfer/6` offers what its archive carries, for this move and another.
    test = self()

    mover =
      spawn(fn ->
        {:ok, _} = Registry.register(HalC2.ThreadMove.Offers, carried, "move-1")
        send(test, :offered)
        Process.sleep(:infinity)
      end)

    {:ok, _} = Registry.register(HalC2.ThreadMove.Offers, other, "move-2")
    assert_receive :offered
    assert {:ok, "files"} = HalC2.ThreadMove.read(carried, 0, 5)

    ref = Process.monitor(mover)
    Process.exit(mover, :kill)
    assert_receive {:DOWN, ^ref, :process, ^mover, :killed}

    assert_raise ArgumentError, fn -> HalC2.ThreadMove.read(carried, 0, 5) end
    assert {:ok, "files"} = HalC2.ThreadMove.read(other, 0, 5)
  end

  # A restart of `HalC2.ThreadMove` alone used to empty incoming-moves and the archive
  # scratch, taking the files of moves still staging or sending. Its offers went with
  # its table too, so a sending move's destination could no longer read them (#2149).
  test "a restart of ThreadMove keeps the files of moves in flight" do
    Mc.ensure(HalC2.ThreadMove)
    staged = Path.join([HalC2.Paths.data_dir(), "incoming-moves", "move-1", "attachment"])
    bundle = Path.join([HalC2.Paths.cache_dir(), "thread-bundles", "bundle"])

    for path <- [staged, bundle] do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "x")
    end

    # As `transfer/6` offers what its archive carries; this process is the mover.
    {:ok, _} = Registry.register(HalC2.ThreadMove.Offers, bundle, "move-2")

    stop_supervised!(HalC2.ThreadMove)
    Mc.ensure(HalC2.ThreadMove)

    assert File.exists?(staged)
    assert File.exists?(bundle)
    assert {:ok, "x"} = HalC2.ThreadMove.read(bundle, 0, 1)
  end

  # The process moving a thread used to leave it `moving`, read-only, when it died
  # mid-transfer while the destination stayed up.
  test "a thread whose mover dies mid-transfer is no longer moving", %{context: context} do
    {context, id, mover} = hold_move(context)
    assert World.thread(context, "Plan")["moving"]

    Process.exit(mover, :kill)

    World.await_stream(id, &(HalC2.StreamState.get(&1, "thread")[id]["moving"] == nil))
    refute_received {:moved, _}
  end

  # Review of hal-c2#3718: a moving thread refuses the result of a task it delegated, and
  # nothing brought it that result again.
  test "a thread whose move is called off hears the task that ended meanwhile", %{
    context: context
  } do
    {_context, id, mover} = hold_move(context)
    owe_result(id)
    HalC2.Orchestration.Delegation.flush_pending(id)
    refute told?(HalC2.Streams.state(id))

    Process.exit(mover, :kill)
    World.await_stream(id, &told?/1)
  end

  # An MC from before hal-c2#3758 lets a thread leave with either.
  test "a thread that arrives hears the task that ended before it left", %{context: context} do
    {context, id} = plan(context, ["desktop"])
    owe_result(id)
    move_from_older(context, id)
    :ok = Machines.on(context, "desktop", HalC2.Streams, :subscribe, [id, self(), nil])
    await_told(context, "desktop", id)
  end

  test "a thread that arrives with a task going on elsewhere is told its result is lost", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])
    delegate(context, id, "look", "Look")
    move_from_older(context, id)
    assert await_heard_on(context, "desktop", id, "look")

    assert %{
             "status" => "failed",
             "result" => "The subagent's thread is not on this machine" <> _
           } =
             Machines.on(context, "desktop", HalC2.Streams, :get, [id, "subagent", "look"])
  end

  # What a message told is started where the thread is, not left queued: the turn ended as
  # it was sent, and a moving thread starts nothing.
  test "a thread that arrives starts what its queue holds", %{context: context} do
    {context, id} = plan(context, ["desktop"])
    queue_wake(id, "first")
    assert {:ok, %{"status" => "moved"}} = HalC2.ThreadMove.move(id, "desktop", confirmed: true)

    :ok = Machines.on(context, "desktop", HalC2.Streams, :subscribe, [id, self(), nil])
    await_wake_started(context, id)
  end

  # hal-c2#3758: the child's end is told in the caller's stream on the machine it was
  # started on, so a caller that left before it never heard of it.
  test "a thread does not move while a task it delegated goes on", %{context: context} do
    {context, id} = plan(context, ["desktop"])
    child = delegate(context, id, "look", "Look")

    assert {:error, %{"code" => "thread_not_movable", "message" => message}} =
             HalC2.ThreadMove.move(id, "desktop", confirmed: true)

    assert message ==
             "Plan waits for the task \"Look\" it delegated. Stop it or wait for it before moving Plan."

    # It hears the result here, as before.
    end_task(child)
    assert heard?(HalC2.Streams.state(id), "look")
    assert holders(context, id) == ["laptop"]
  end

  test "an agent, a client and the thread's own agent are refused the same way", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])
    context = World.create_thread(context, "Boss", "shop")
    World.add_run(context, "Boss", "running")
    delegate(context, id, "look", "Look")
    delegate(context, id, "read", "Read")

    message =
      "Plan waits for the tasks \"Look\" and \"Read\" it delegated. Stop them or wait for them before moving Plan."

    to = %{"machine" => "desktop"}

    assert {:error, "thread_not_movable", ^message} =
             World.mcp_tool(context, "Boss", "hal_c2_thread_move", Map.put(to, "threadId", id))

    assert {:error, %{"code" => "thread_not_movable", "message" => ^message}} =
             HalC2.Rpc.handle("hal-c2.moveThread", Map.put(to, "threadId", id))

    World.add_run(context, "Plan", "running", nil, %{"id" => "asked"})

    assert {:error, "thread_not_movable", ^message} =
             World.mcp_tool(context, "Plan", "hal_c2_thread_move", to)
  end

  test "a thread does not move before it heard the result of a task it delegated", %{
    context: context
  } do
    {_context, id} = plan(context, ["desktop"])
    owe_result(id)

    message =
      "Plan has not heard the result of the task \"Child\" it delegated yet. Move Plan once the result has arrived."

    for refused <- [
          HalC2.ThreadMove.move(id, "desktop", confirmed: true),
          HalC2.ThreadMove.after_turn(id, "desktop")
        ],
        do: assert({:error, %{"message" => ^message}} = refused)

    HalC2.Orchestration.Delegation.flush_pending(id)
    assert told?(HalC2.Streams.state(id))
  end

  test "a task that starts as its caller is marked keeps the caller here", %{context: context} do
    {context, id} = plan(context, ["desktop"])
    moved = move_until(id, :marking, fn -> delegate(context, id, "look", "Look") end)
    assert {:error, %{"message" => "Plan waits for the task \"Look\" it delegated." <> _}} = moved
    refute World.thread(context, "Plan")["moving"]
  end

  test "a task that starts and ends as its caller is marked is told where the caller lives", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])

    moved =
      move_until(id, :marking, fn -> end_task(delegate(context, id, "look", "Look")) end)

    assert_heard(context, id, "look", moved)
  end

  # Its result would come back to a thread that is not here any more.
  test "a thread that is moving is given no new task", %{context: context} do
    {context, id} = plan(context, ["desktop"])
    child = delegate(context, id, "look", "Look")
    World.add_run(context, "Plan", "completed", nil, %{"id" => "asked"})
    end_task(child)
    World.await_stream(id, &idle?/1)
    test = self()

    follow_up = fn ->
      sent =
        HalC2.Orchestration.Delegation.follow_up(nil, child, "more", "More.", fn -> :sent end)

      send(test, {:followed_up, sent})
    end

    assert {:ok, %{"status" => "moved"}} = move_until(id, :sending, follow_up)
    assert_received {:followed_up, {:sent, nil}}

    assert [%{"id" => "look"}] =
             Machines.on(context, "desktop", Machines, :entities, [id, "subagent"])
  end

  # The user went on with it: that turn is no task of the thread's.
  test "a subagent that works on after its task ended does not keep its caller", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])
    child = delegate(context, id, "look", "Look")
    end_task(child)
    by_hand = %{"id" => "by hand", "threadId" => child, "ordinal" => 2, "status" => "running"}
    {:ok, _} = HalC2.Streams.commit(child, :thread, [{"run", "by hand", %{"s" => by_hand}}])
    World.await_stream(id, &idle?/1)
    assert {:ok, %{"status" => "moved"}} = HalC2.ThreadMove.move(id, "desktop", confirmed: true)
  end

  test "a task whose subagent is gone does not keep its caller", %{context: context} do
    {context, id} = plan(context, ["desktop"])
    ended = %{"status" => "interrupted", "completedAt" => Entities.now()}

    for {task, gone} <- [
          {"deleted", %{"deletedAt" => Entities.now()}},
          {"left", %{"movedTo" => %{"label" => "desktop", "at" => Entities.now()}}}
        ] do
      child = delegate(context, id, task, task)

      {:ok, _} =
        HalC2.Streams.commit(child, :thread, [
          {"run", "run:" <> child, %{"s" => ended}},
          {"thread", child, %{"s" => gone}}
        ])
    end

    assert {:ok, %{"status" => "moved"}} = HalC2.ThreadMove.move(id, "desktop", confirmed: true)

    assert ["failed", "failed"] =
             for(
               task <- Machines.on(context, "desktop", Machines, :entities, [id, "subagent"]),
               do: task["status"]
             )
  end

  # Stop and move is one step in the clients: the move follows as soon as the turn is over.
  test "a thread the user stopped moves, and the tasks it delegated are stopped", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])
    Mc.ensure(HalC2.Orchestration.TurnWatch)
    World.add_run(context, "Plan", "running", nil, %{"id" => "asked"})
    child = delegate(context, id, "look", "Look")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => id,
        "runId" => "asked",
        "stopDelegated" => true
      })

    World.await_stream(id, &idle?/1)
    assert {:ok, %{"status" => "moved"}} = HalC2.ThreadMove.move(id, "desktop", confirmed: true)

    assert %{"status" => "cancelled"} =
             Machines.on(context, "desktop", HalC2.Streams, :get, [id, "subagent", "look"])

    World.await_stream(child, &idle?/1)
  end

  # The Stop marks its tasks at once and cancels each in a process of its own, which may
  # not have come to it when the move does.
  test "a move finishes the Stop that marked a task", %{context: context} do
    {context, id} = plan(context, ["desktop"])
    Mc.ensure(HalC2.Orchestration.TurnWatch)
    child = delegate(context, id, "look", "Look", %{"stopRequestedAt" => Entities.now()})
    assert {:ok, %{"status" => "moved"}} = HalC2.ThreadMove.move(id, "desktop", confirmed: true)
    World.await_stream(child, &idle?/1)

    assert %{"status" => "cancelled"} =
             Machines.on(context, "desktop", HalC2.Streams, :get, [id, "subagent", "look"])
  end

  # The agent was told its thread moves when the turn ends, then delegated a task.
  test "a thread that stays after its turn, for a task started since, says why", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])
    World.add_run(context, "Plan", "running", nil, %{"id" => "asked"})
    assert {:ok, %{"status" => "scheduled"}} = HalC2.ThreadMove.after_turn(id, "desktop")
    delegate(context, id, "look", "Look")
    ended = %{"status" => "completed", "completedAt" => Entities.now()}
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"run", "asked", %{"s" => ended}}])

    World.await_stream(id, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "system_notice" and &1["runId"] == "asked" and
            &1["title"] == "Thread not moved" and
            &1["message"] =~ "Plan waits for the task \"Look\" it delegated.")
      )
    end)

    assert holders(context, id) == ["laptop"]
  end

  # hal-c2#3824: a move that was refused said so, and one that crashed did not.
  test "a thread whose move after its turn dies says so, without the details", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])
    here = HalC2.ThreadArchive.label()

    for {stage, ways} <- [
          marking: [raises: fn -> File.read!("/secret/place") end],
          sending: [
            raises: fn -> raise "secret" end,
            exits: fn -> exit(:secret) end,
            killed: fn -> Process.exit(self(), :kill) end
          ]
        ],
        {way, fail} <- ways do
      run = "#{stage}-#{way}"
      mover = after_turn(context, id, run, stage)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(mover, {:fail, fail})
          World.await_stream(id, &not_moved(&1, run))
        end)

      assert not_moved(HalC2.Streams.state(id), run) ==
               "The move of Plan to desktop did not finish. Plan is still on #{here} and can be moved again."

      assert log =~ "the move of thread #{id} to desktop after its turn crashed"
      assert log =~ if(way == :killed, do: "killed", else: "secret")
      refute World.thread(context, "Plan")["moving"]
    end

    assert holders(context, id) == ["laptop"]
  end

  # The destination was taking it, so nobody could say yet whether it had it.
  test "a thread whose move after its turn was cut off says so once it is settled", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])

    Machines.on(context, "desktop", Application, :put_env, [
      :hal_c2,
      :thread_move_hook,
      {Machines, :hold_move, [self(), :taking]}
    ])

    schedule(context, id, "asked")
    assert_receive {:move_held, destination, :taking, ^id}, 30_000
    Process.exit(destination, :kill)
    World.await_stream(id, &not_moved(&1, "asked"))

    assert not_moved(HalC2.Streams.state(id), "asked") =~
             "The move of Plan to desktop did not finish. Plan is still on "

    refute World.thread(context, "Plan")["moving"]
    assert holders(context, id) == ["laptop"]
  end

  @tag :capture_log
  test "a thread that arrived is not said to have stayed when its move dies after", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])
    mover = after_turn(context, id, "asked", :letting_go)
    Application.delete_env(:hal_c2, :thread_move_hook)
    send(mover, {:fail, fn -> raise "too late" end})
    World.await_stream(id, &(StreamState.get(&1, "thread")[id]["movedTo"] != nil))
    # Settled is what it heard of the move first; told is what it hears of it here.
    assert %{unsaid: unsaid, running: running} = :sys.get_state(HalC2.ThreadMove)
    assert {unsaid, running} == {%{}, %{}}
    refute not_moved(HalC2.Streams.state(id), "asked")
    assert holders(context, id) == ["desktop"]
  end

  # A move may wait for its turn while the MC is upgraded in place.
  @tag :capture_log
  test "a move asked of the version before is watched by this one", %{context: context} do
    {context, id} = plan(context, ["desktop"])
    World.add_run(context, "Plan", "running", nil, %{"id" => "asked"})
    {:ok, _} = HalC2.ThreadMove.after_turn(id, "desktop")

    :sys.suspend(HalC2.ThreadMove)

    :sys.replace_state(HalC2.ThreadMove, fn state ->
      state
      |> Map.drop([:running, :unsaid])
      |> Map.put(:after_turn, %{id => {"desktop", []}})
    end)

    :ok = :sys.change_code(HalC2.ThreadMove, HalC2.ThreadMove, "1", [])
    :sys.resume(HalC2.ThreadMove)

    Env.put_app(:thread_move_hook, {Machines, :hold_move, [self(), :sending]})
    end_run(id, "asked")
    assert_receive {:move_held, mover, :sending, ^id}, 30_000
    Process.exit(mover, :kill)
    World.await_stream(id, &not_moved(&1, "asked"))
  end

  # hal-c2#3758: the end came after the archive was built, and went with what the thread
  # left behind.
  test "a task that ends as its caller would be sent is told where the caller lives", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])
    child = delegate(context, id, "look", "Look")
    moved = move_until(id, :sending, fn -> end_task(child) end)
    assert_heard(context, id, "look", moved)
  end

  # hal-c2#3758: the result joined the queued message of the copy left behind.
  test "a result that joins a queued one as its caller would be sent is told", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])
    queue_wake(id, "first")
    child = delegate(context, id, "look", "Look")
    moved = move_until(id, :sending, fn -> end_task(child) end)
    assert_heard(context, id, "look", moved)
  end

  # hal-c2#3188: its caller waits for it to go on at the reset, and would hear of its end
  # from no machine once it moved.
  test "a subagent whose task waits for its usage limit to reset stays until it is stopped", %{
    context: context
  } do
    Mc.ensure(HalC2.ThreadMove)
    root = Path.join(context.mc.home, "shop")
    Machines.shop_checkout(root)
    context = World.create_project(context, "shop", %{"workspaceRoot" => root})
    context = World.create_thread(context, "Plan", "shop")
    context = World.create_thread(context, "Look", "shop")
    [caller, id] = Enum.map(["Plan", "Look"], &World.thread_id(context, &1))
    limited_child(caller, id)

    assert {:error, %{"message" => message}} = HalC2.ThreadMove.move(id, "desktop")
    assert message =~ "Look goes on with its task once its usage limit resets."
    assert {:error, %{"message" => message}} = HalC2.ThreadMove.move(caller, "desktop")
    assert message =~ "Plan waits for the task"

    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => id})
    assert {:error, %{"message" => message}} = HalC2.ThreadMove.move(id, "desktop")
    assert message =~ "no machine desktop"
  end

  # As one that waits for a reset does: HAL-C2 tries its refused continuation again.
  test "a subagent whose continuation is tried again stays until it is stopped", %{
    context: context
  } do
    Mc.ensure(HalC2.ThreadMove)
    root = Path.join(context.mc.home, "shop")
    Machines.shop_checkout(root)
    context = World.create_project(context, "shop", %{"workspaceRoot" => root})
    context = World.create_thread(context, "Plan", "shop")
    context = World.create_thread(context, "Look", "shop")
    [caller, id] = Enum.map(["Plan", "Look"], &World.thread_id(context, &1))
    limited_child(caller, id, nil)
    # Its latest run is the continuation, and no limit stopped that one.
    wait = %{"runId" => "again", "dueAt" => "2099-01-01T07:00:00.000Z", "hint" => "Later."}
    again = %{"id" => "again", "ordinal" => 2, "status" => "failed", "rootNodeId" => "again"}

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"run", "again", %{"s" => again}},
        {"thread", id, %{"s" => %{"continuationRetry" => wait}}}
      ])

    assert {:error, %{"message" => message}} = HalC2.ThreadMove.move(id, "desktop")
    assert message =~ "Look goes on with its task when HAL-C2 continues it again."
    assert {:error, %{"message" => message}} = HalC2.ThreadMove.move(caller, "desktop")
    assert message =~ "Plan waits for the task"

    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => id})
    assert {:error, %{"message" => message}} = HalC2.ThreadMove.move(id, "desktop")
    assert message =~ "no machine desktop"
  end

  # Review of #3842: until the next sweep arms it, a child that just stopped reads as one
  # nothing resumes.
  test "a subagent stays from the moment its limit ends its run, when the settings resume it",
       %{context: context} do
    Mc.ensure(HalC2.ThreadMove)
    Mc.ensure(HalC2.Settings)
    root = Path.join(context.mc.home, "shop")
    Machines.shop_checkout(root)
    context = World.create_project(context, "shop", %{"workspaceRoot" => root})
    context = World.create_thread(context, "Plan", "shop")
    context = World.create_thread(context, "Look", "shop")
    [caller, id] = Enum.map(["Plan", "Look"], &World.thread_id(context, &1))
    limited_child(caller, id, nil)

    for {resume, snooze, answer} <- [
          {false, true, "no machine desktop"},
          {true, false, "Look goes on with its task once its usage limit resets."}
        ] do
      resume_limited(resume, snooze)
      assert {:error, %{"message" => message}} = HalC2.ThreadMove.move(id, "desktop")
      assert message =~ answer
    end

    # A resume the user gave up stays given up, and a task that ended waits for nothing.
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => id})
    assert {:error, %{"message" => message}} = HalC2.ThreadMove.move(id, "desktop")
    assert message =~ "no machine desktop"
  end

  test "a subagent the settings come to resume as it is taken away stays", %{context: context} do
    {context, id} = plan(context, ["desktop"])
    Mc.ensure(HalC2.Settings)
    context = World.create_thread(context, "Boss", "shop")
    caller = World.thread_id(context, "Boss")
    limited_child(caller, id, nil)
    # Past the first check, which let the thread go, and before it is marked.
    Env.put_app(:streams_hook, {__MODULE__, :resume_when_marking, [self(), caller]})

    assert {:error, %{"message" => message}} =
             HalC2.ThreadMove.move(id, "desktop", confirmed: true)

    assert message =~ "Plan goes on with its task once its usage limit resets."
    refute StreamState.get(HalC2.Streams.state(id), "thread")[id]["moving"]
  end

  # A `:streams_hook`: turns the setting on as the mover reads the caller a second time.
  def resume_when_marking(test, caller, :ensured, caller) when test == self() do
    reads = Process.get(:caller_reads, 0) + 1
    Process.put(:caller_reads, reads)
    if reads == 2, do: resume_limited(true, false)
  end

  def resume_when_marking(_test, _caller, _stage, _id), do: :ok

  defp resume_limited(resume, snooze) do
    {settings, version} = HalC2.Settings.get()
    change = %{"autoResumeLimitedThreads" => resume, "snoozeLimitedThreads" => snooze}
    {:ok, _} = HalC2.Settings.put(Map.merge(settings, change), version)
  end

  @armed %{
    "runId" => "run",
    "resetAt" => "2099-01-01T07:00:00.000Z",
    "autoResume" => true,
    "snooze" => false
  }

  # `id` works on a task of `caller`, stopped on a usage limit it has `recovery` for: by
  # default it resumes.
  defp limited_child(caller, id, recovery \\ @armed) do
    at = Entities.now()
    reset = @armed["resetAt"]
    limit = %{"class" => "usage_limit", "message" => "Limit", "resetAt" => reset}

    task = %{
      "id" => "task",
      "origin" => "app_owned",
      "childThreadId" => id,
      "status" => "running",
      "completionWake" => "always",
      "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
      "startedAt" => at
    }

    {:ok, _} = HalC2.Streams.commit(caller, :thread, [{"subagent", "task", %{"s" => task}}])

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"thread", id,
         %{
           "s" => %{
             "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => caller},
             "limitRecovery" => recovery
           }
         }},
        {"run", "run",
         %{
           "s" => %{
             "id" => "run",
             "ordinal" => 1,
             "status" => "failed",
             "rootNodeId" => "root",
             "requestedAt" => at,
             "completedAt" => at
           }
         }},
        {"turn-item", "limit",
         %{
           "s" => %{
             "id" => "limit",
             "runId" => "run",
             "nodeId" => "root",
             "ordinal" => 1,
             "type" => "error",
             "status" => "failed",
             "failure" => limit
           }
         }}
      ])
  end

  # Gives the thread `caller` the open task `task` for a new thread `title`, whose first
  # turn runs. Returns the child's id.
  defp delegate(context, caller, task, title, fields \\ %{}) do
    context = World.create_thread(context, title, "shop")
    child = World.thread_id(context, title)

    open = %{
      "id" => task,
      "origin" => "app_owned",
      "childThreadId" => child,
      "title" => title,
      "status" => "running",
      "runId" => "asked",
      "completionWake" => "always",
      "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
      "startedAt" => Entities.now()
    }

    {:ok, _} =
      HalC2.Streams.commit(caller, :thread, [
        {"subagent", task, %{"s" => Map.merge(open, fields)}},
        {"node", task, %{"s" => %{"id" => task, "kind" => "subagent", "status" => "running"}}}
      ])

    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => caller}

    {:ok, _} =
      HalC2.Streams.commit(child, :thread, [{"thread", child, %{"s" => %{"lineage" => lineage}}}])

    World.add_run(context, title, "running", nil, %{"id" => "run:" <> child})
    child
  end

  # The child's turn ends, and with it its task, as its provider reports it.
  defp end_task(child) do
    ended = %{"status" => "completed", "completedAt" => Entities.now()}
    {:ok, _} = HalC2.Streams.commit(child, :thread, [{"run", "run:" <> child, %{"s" => ended}}])
    HalC2.Orchestration.Delegation.finished(child, "run:" <> child, "completed")
  end

  # The result of the ended task `task` waits in the queue of `id`.
  defp queue_wake(id, task) do
    message = "message:delegate-result:" <> task

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"message", message,
         %{
           "s" => %{
             "id" => message,
             "threadId" => id,
             "role" => "user",
             "text" => "Done.",
             "runId" => "wake",
             "delegatedCompletion" => %{"parentRunId" => "asked", "taskIds" => [task]}
           }
         }},
        {"run", "wake",
         %{
           "s" => %{
             "id" => "wake",
             "threadId" => id,
             "ordinal" => 1,
             "status" => "queued",
             "queuePosition" => 1,
             "userMessageId" => message,
             "requestedAt" => Entities.now()
           }
         }}
      ])
  end

  # Has the thread move to "desktop" once its turn `run` ends, and ends it.
  defp schedule(context, id, run) do
    World.add_run(context, "Plan", "running", nil, %{"id" => run})
    assert {:ok, %{"status" => "scheduled"}} = HalC2.ThreadMove.after_turn(id, "desktop")
    end_run(id, run)
  end

  # The process of such a move, held at `stage`.
  defp after_turn(context, id, run, stage) do
    Env.put_app(:thread_move_hook, {Machines, :hold_move, [self(), stage]})
    schedule(context, id, run)
    assert_receive {:move_held, mover, ^stage, ^id}, 30_000
    mover
  end

  defp end_run(id, run) do
    ended = %{"status" => "completed", "completedAt" => Entities.now()}
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"run", run, %{"s" => ended}}])
  end

  # What the thread says on `run` of a move that did not happen.
  defp not_moved(state, run) do
    Enum.find_value(
      StreamState.list(state, "turn-item"),
      &(&1["type"] == "system_notice" and &1["runId"] == run and
          &1["title"] == "Thread not moved" and &1["message"])
    )
  end

  # Moves `id` to "desktop" and runs `meanwhile` once the move is at `stage`, or was
  # refused before it. Returns how the move ended.
  defp move_until(id, stage, meanwhile) do
    Env.put_app(:thread_move_hook, {Machines, :hold_move, [self(), stage]})
    test = self()
    spawn(fn -> send(test, {:moved, HalC2.ThreadMove.move(id, "desktop", confirmed: true)}) end)

    receive do
      {:move_held, mover, ^stage, ^id} ->
        meanwhile.()
        send(mover, :release)
        assert_receive {:moved, moved}, 30_000
        moved

      {:moved, moved} ->
        meanwhile.()
        moved
    after
      30_000 -> flunk("the move neither reached #{stage} nor ended")
    end
  end

  # Moves `id` to "desktop" as an MC that looks at no task does: marked, sent and taken.
  defp move_from_older(context, id) do
    moving = %{"id" => "older", "label" => "desktop", "at" => Entities.now()}

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => %{"moving" => moving}}}])

    {:ok, archive} = HalC2.ThreadArchive.build(id, session: false)
    data = HalC2.ThreadArchive.encode(archive)
    opts = [project: "shop", move: "older"]
    {:ok, _} = Machines.on(context, "desktop", HalC2.ThreadMove, :accept, [data, node(), opts])
  end

  defp idle?(state),
    do: not Enum.any?(StreamState.list(state, "run"), &(&1["status"] in ~w(starting running)))

  # The queue's wake is a turn on "desktop", however that ended there.
  defp await_wake_started(context, id) do
    if Machines.on(context, "desktop", HalC2.Streams, :get, [id, "run", "wake"])["status"] in [
         nil,
         "queued"
       ] do
      assert_receive {:hal_c2_stream, ^id, _}, 30_000
      await_wake_started(context, id)
    end
  end

  # The one machine that holds `id` has, or gets, a message with the result of `task`.
  defp assert_heard(context, id, task, moved) do
    assert [machine] = holders(context, id)

    assert await_heard_on(context, machine, id, task),
           "#{task} was not told on #{machine}, where the thread is after #{inspect(moved)}"
  end

  defp await_heard_on(context, machine, id, task) do
    :ok = Machines.on(context, machine, HalC2.Streams, :subscribe, [id, self(), nil])
    await_heard(context, machine, id, task)
  end

  defp await_heard(context, machine, id, task) do
    if heard?(Machines.on(context, machine, HalC2.Streams, :state, [id]), task) do
      true
    else
      receive do
        {:hal_c2_stream, ^id, _} -> await_heard(context, machine, id, task)
      after
        5_000 -> false
      end
    end
  end

  # Whether the result of `task` is in a message of the thread.
  defp heard?(state, task) do
    Enum.any?(
      StreamState.list(state, "message"),
      &(task in (get_in(&1, ["delegatedCompletion", "taskIds"]) || []))
    )
  end

  # A task of the thread that ended while the thread took no message.
  defp owe_result(id) do
    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"subagent", "task",
         %{
           "s" => %{
             "id" => "task",
             "origin" => "app_owned",
             "childThreadId" => "child",
             "title" => "Child",
             "status" => "completed",
             "result" => "Done.",
             "runId" => "gone",
             "completionWake" => "always",
             "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
           }
         }}
      ])
  end

  defp await_told(context, machine, id) do
    if not told?(Machines.on(context, machine, HalC2.Streams, :state, [id])) do
      assert_receive {:hal_c2_stream, ^id, _}, 30_000
      await_told(context, machine, id)
    end
  end

  defp told?(state) do
    HalC2.StreamState.get(state, "subagent")["task"]["completionDelivery"]["state"] ==
      "delivered" and
      Map.has_key?(HalC2.StreamState.get(state, "message"), "message:delegate-result:task")
  end

  # A device stays on its machine, so a thread that left must not keep it from the others.
  test "a thread that moves away releases its devices, and only its own", %{context: context} do
    {_context, id, mover} = hold_move(context, :sending, ["desktop"], fn _id -> :ok end)
    Mc.ensure(HalC2.WorkspaceLease)
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.Devices)
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "enableDeviceSupport", true), version)
    # Subscribing after the settings were sent also waits for them to be read.
    {:ok, _} = HalC2.Devices.subscribe(self())

    for thread <- [id, "stays"] do
      {:ok, _} =
        GenServer.call(
          HalC2.Devices,
          {:open,
           %{
             "threadId" => thread,
             "hostId" => "local",
             "deviceId" => "phone-" <> thread,
             "platform" => "android",
             "openedAt" => Entities.now()
           }}
        )
    end

    send(mover, :release)
    assert_receive {:moved, {:ok, %{"status" => "moved"}}}, 30_000

    assert_receive {:hal_c2_devices, _, %{"sessions" => [%{"threadId" => "stays"}]}}, 5_000
  end

  # A rename while the thread was moving used to be taken, and lost on the destination.
  test "a moving thread refuses to be renamed", %{context: context} do
    {context, id, mover} = hold_move(context)

    assert {:error, "Plan is moving to desktop. Try again once it has arrived."} =
             HalC2.Orchestration.dispatch(%{
               "type" => "thread.metadata.update",
               "threadId" => id,
               "title" => "Renamed"
             })

    assert World.thread(context, "Plan")["title"] == "Plan"
    Process.exit(mover, :kill)
  end

  # Queue changes skipped the moving guard: a resume or cancel was taken on the source
  # after the move had read it, and lost on the destination.
  test "a moving thread refuses changes to its queue", %{context: context} do
    {_context, id, mover} = hold_move(context)

    for command <- [
          %{"type" => "queue.resume", "threadId" => id},
          %{"type" => "queued-run.cancel", "threadId" => id, "runId" => "run-1"}
        ] do
      assert {:error, "Plan is moving to desktop. Try again once it has arrived."} =
               HalC2.Orchestration.dispatch(command)
    end

    Process.exit(mover, :kill)
  end

  # A rename of the record a moved thread left behind used to be taken, and lost: the
  # thread lives on where it moved.
  test "a thread's forwarding record refuses to be renamed, but goes with its project", %{
    context: context
  } do
    root = Path.join(context.mc.home, "shop")
    File.mkdir_p!(root)
    context = World.create_project(context, "shop", %{"workspaceRoot" => root})
    context = World.create_thread(context, "Plan", "shop")
    id = World.thread_id(context, "Plan")
    moved = %{"mc" => "desktop@127.0.0.1", "label" => "desktop", "at" => Entities.now()}

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => %{"movedTo" => moved}}}])

    rename = %{"type" => "thread.metadata.update", "threadId" => id, "title" => "Renamed"}
    assert {:error, "Plan has moved to desktop."} = HalC2.Orchestration.dispatch(rename)
    assert World.thread(context, "Plan")["title"] == "Plan"

    assert {:error, "Plan has moved to desktop."} =
             HalC2.Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => id})

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => id})
  end

  # Settling a cut-off move waited on the destination inside ThreadMove, up to 30 seconds
  # for each thread: its calls timed out and its watchers and movers' exits queued.
  test "ThreadMove keeps answering while a settle waits on its destination", %{context: context} do
    {context, id, mover} = hold_move(context)

    Machines.on(context, "desktop", Application, :put_env, [
      :hal_c2,
      :thread_move_hook,
      {Machines, :hold_move, [self(), :arrived]}
    ])

    Process.exit(mover, :kill)
    assert_receive {:move_held, destination, :arrived, ^id}, 30_000

    # The settle is waiting on `destination`, which has not answered.
    assert %{} = :sys.get_state(HalC2.ThreadMove, 1_000)
    assert World.thread(context, "Plan")["moving"]

    send(destination, :release)
    World.await_stream(id, &(HalC2.StreamState.get(&1, "thread")[id]["moving"] == nil))
  end

  # A settle asked the destination whether it held the thread, not whether the move
  # had arrived. "desktop" took "Plan" and began moving it back before "laptop" had let
  # go; desktop's settle heard "laptop" holds it and let go, and so did "laptop".
  # Found by proof/hal_c2/thread_move_proof_test.exs.
  test "a move back settled before the first move let go keeps the thread", %{context: context} do
    {context, id, mover} = hold_move(context, :accepted)
    test = self()

    Machines.on(context, "desktop", Application, :put_env, [
      :hal_c2,
      :thread_move_hook,
      {Machines, :hold_move, [test, :sending]}
    ])

    spawn(fn ->
      back =
        Machines.on(context, "desktop", HalC2.ThreadMove, :move, [id, "laptop", [confirmed: true]])

      send(test, {:moved_back, back})
    end)

    assert_receive {:move_held, back, :sending, ^id}, 30_000
    moving = Machines.on(context, "desktop", HalC2.ThreadArchive, :local_thread, [id])["moving"]
    Machines.on(context, "desktop", HalC2.ThreadMove, :settle, [id])

    # Its mover lives: the move back is neither let go nor called off.
    assert Machines.on(context, "desktop", HalC2.ThreadArchive, :local_thread, [id])["moving"] ==
             moving

    send(mover, :release)
    assert_receive {:moved, {:ok, %{"status" => "moved"}}}, 30_000
    send(back, :release)
    assert_receive {:moved_back, {:ok, %{"status" => "moved"}}}, 30_000

    assert holders(context, id) == ["laptop"]
  end

  # A settle while a move was still on its way released it, and the destination, asking
  # to take the thread, heard the move was called off. A settle timer an earlier move of
  # the thread left behind fired while the thread moved again.
  # Found by prop/hal_c2/thread_move_prop_test.exs.
  test "a settle leaves a move whose mover is still sending it", %{context: context} do
    {context, id, mover} = hold_move(context)

    assert HalC2.ThreadMove.settle(id) == []
    assert World.thread(context, "Plan")["moving"]

    send(mover, :release)
    assert_receive {:moved, {:ok, %{"status" => "moved"}}}, 30_000
    assert holders(context, id) == ["desktop"]
  end

  # The same question let a thread live on two machines. "desktop" took "Plan" and moved
  # it on to "server" before "laptop" let go; laptop's settle heard "desktop" does not
  # hold it and released it, and its mover died before it could let go.
  # Found by proof/hal_c2/thread_move_proof_test.exs.
  test "a move settled after the thread moved on is let go", %{context: context} do
    {context, id, mover} = hold_move(context, :accepted, ["desktop", "server"])

    assert {:ok, %{"status" => "moved"}} =
             Machines.on(context, "desktop", HalC2.ThreadMove, :move, [
               id,
               "server",
               [confirmed: true]
             ])

    HalC2.ThreadMove.settle(id)
    Process.exit(mover, :kill)

    assert holders(context, id) == ["server"]
  end

  # The mover let go of a thread without asking whether it was still in its move. A
  # settle on "laptop" had let go already, and "desktop" moved the thread back, so the
  # mover's let-go turned the thread that came back into a forwarding record.
  # Found by proof/hal_c2/thread_move_proof_test.exs.
  test "a thread that came back before its mover let go stays", %{context: context} do
    {context, id, mover} = hold_move(context, :accepted)
    HalC2.ThreadMove.settle(id)

    assert {:ok, %{"status" => "moved"}} =
             Machines.on(context, "desktop", HalC2.ThreadMove, :move, [
               id,
               "laptop",
               [confirmed: true]
             ])

    send(mover, :release)
    assert_receive {:moved, {:ok, %{"status" => "moved"}}}, 30_000

    assert holders(context, id) == ["laptop"]
  end

  # The mover checked the thread was still in its move, then stopped its session, with
  # nothing between: a settle let go meanwhile, "desktop" moved the thread back, and the
  # mover stopped the session of the thread that came back. One lets go at a time now.
  # Found by proof/hal_c2/thread_move_proof_test.exs.
  test "a settle waits for the mover letting go, so a thread that comes back keeps its session",
       %{context: context} do
    {context, id, mover} = hold_move(context, :letting_go)
    Application.delete_env(:hal_c2, :thread_move_hook)

    assert HalC2.ThreadMove.settle(id) == [id]

    assert {:error, _} =
             Machines.on(context, "desktop", HalC2.ThreadMove, :move, [
               id,
               "laptop",
               [confirmed: true]
             ])

    send(mover, :release)
    assert_receive {:moved, {:ok, %{"status" => "moved"}}}, 30_000

    assert HalC2.ThreadMove.settle(id) == []
    assert holders(context, id) == ["desktop"]
  end

  # The thread kept every move that ever brought it anywhere, and carried them all in
  # each archive. The last move from each machine is all `arrived?/2` needs.
  test "a thread moved back and forth keeps the last move from each machine", %{
    context: context
  } do
    {context, id, mover} = hold_move(context)
    Application.delete_env(:hal_c2, :thread_move_hook)
    send(mover, :release)
    assert_receive {:moved, {:ok, %{"status" => "moved"}}}, 30_000

    assert {:ok, %{"status" => "moved"}} =
             Machines.on(context, "desktop", HalC2.ThreadMove, :move, [
               id,
               "laptop",
               [confirmed: true]
             ])

    assert {:ok, %{"status" => "moved"}} =
             HalC2.ThreadMove.move(id, "desktop", confirmed: true)

    moves = Machines.on(context, "desktop", HalC2.ThreadArchive, :local_thread, [id])["moves"]
    assert map_size(moves) == 2
    assert holders(context, id) == ["desktop"]
  end

  # #3738: what is left to record of a rewind is noted on this machine, so a thread that
  # moved with its later turns still showing would never have them taken back.
  test "a rewind still to record is recorded before the thread leaves", %{context: context} do
    context = Machines.cluster(context, "laptop", ["desktop"])
    Mc.ensure(HalC2.ThreadMove)
    root = Path.join(context.mc.home, "shop")
    Machines.shop_checkout(root)
    context = World.create_project(context, "shop", %{"workspaceRoot" => root})
    peer_root = Path.join(Machines.home(context, "desktop"), "shop")
    Machines.on(context, "desktop", Machines, :shop_checkout, [peer_root])
    Machines.on(context, "desktop", Machines, :create_project, ["shop", "shop", peer_root])
    context = World.create_thread(context, "Plan", "shop")
    id = World.thread_id(context, "Plan")

    provider = %{
      "id" => "provider-thread-1",
      "threadId" => id,
      "driver" => "codex",
      "providerInstanceId" => "codex",
      "nativeThreadRef" => nil,
      "status" => "idle"
    }

    in_provider = %{"providerThreadId" => provider["id"]}

    context =
      context
      |> World.put_entity("Plan", "provider-thread", provider["id"], %{"s" => provider})
      |> World.add_run("Plan", "completed", nil, in_provider)
      |> World.add_run("Plan", "completed", nil, in_provider)

    [_, later] = runs(Machines.on(context, "laptop", HalC2.Streams, :state, [id]))
    leave_rewind(id, later, root)

    assert {:ok, %{"status" => "moved"}} =
             HalC2.ThreadMove.move(id, "desktop", confirmed: true)

    assert [%{"status" => "completed"}, %{"status" => "rolled_back"}] =
             runs(Machines.on(context, "desktop", HalC2.Streams, :state, [id]))
  end

  # A restart of the destination's plugin host left it with no providers until its
  # first scan finished, so a move arriving in that window was refused as if the
  # machine had no Codex. Found by prop/hal_c2/thread_move_prop_test.exs
  # (`restart(:c, :plugins)`, `create("t2", :b)`, `hold("t2", :b, :c, :letting_go)`).
  test "a move to a machine whose plugin host just restarted reaches letting go", %{
    context: context
  } do
    context = Machines.cluster(context, "laptop", ["desktop"])
    Mc.ensure(HalC2.ThreadMove)
    root = Path.join(context.mc.home, "shop")
    Machines.shop_checkout(root)
    context = World.create_project(context, "shop", %{"workspaceRoot" => root})
    peer_root = Path.join(Machines.home(context, "desktop"), "shop")
    Machines.on(context, "desktop", Machines, :shop_checkout, [peer_root])
    Machines.on(context, "desktop", Machines, :create_project, ["shop", "shop", peer_root])
    context = World.create_thread(context, "Plan", "shop")
    id = World.thread_id(context, "Plan")

    # The destination's plugin host has scanned once (a call to it answers only
    # after its first scan), so it has Codex.
    {:ok, _} = Machines.on(context, "desktop", HalC2.Plugins, :handle, ["list", %{}])
    assert Machines.on(context, "desktop", HalC2.ThreadMove, :agent, ["codex"]) == :ok

    # The destination's plugin host starts again, as after a crash. While it
    # rescans, the destination still has Codex, so the move is not refused.
    :ok =
      Machines.on(context, "desktop", Supervisor, :terminate_child, [
        HalC2.Supervisor,
        HalC2.Plugins
      ])

    {:ok, _} =
      Machines.on(context, "desktop", Supervisor, :restart_child, [
        HalC2.Supervisor,
        HalC2.Plugins
      ])

    assert Machines.on(context, "desktop", HalC2.ThreadMove, :agent, ["codex"]) == :ok

    Application.put_env(:hal_c2, :thread_move_hook, {Machines, :hold_move, [self(), :letting_go]})
    on_exit(fn -> Application.delete_env(:hal_c2, :thread_move_hook) end)
    test = self()
    spawn(fn -> send(test, {:moved, HalC2.ThreadMove.move(id, "desktop", confirmed: true)}) end)

    receive do
      {:move_held, mover, :letting_go, ^id} ->
        send(mover, :release)
        assert_receive {:moved, {:ok, %{"status" => "moved"}}}, 30_000
        assert holders(context, id) == ["desktop"]

      {:moved, result} ->
        flunk("the move ended before letting go: #{inspect(result)}")
    after
      30_000 -> flunk("the move never reached letting go")
    end
  end

  # `fit/1` read the destination's agents from the plugin host's table, which a
  # restart leaves empty until its scan re-registers the bundled providers: a move
  # in that window was refused as if Codex were not installed there.
  # Found by prop/hal_c2/thread_move_prop_test.exs.
  test "a move waits for a destination whose plugin host is still scanning", %{
    context: context
  } do
    context = Machines.cluster(context, "laptop", ["desktop", "server"])
    Mc.ensure(HalC2.ThreadMove)
    root = Path.join(context.mc.home, "shop")
    Machines.shop_checkout(root)
    context = World.create_project(context, "shop", %{"workspaceRoot" => root})

    for label <- ["desktop", "server"] do
      peer_root = Path.join(Machines.home(context, label), "shop")
      Machines.on(context, label, Machines, :shop_checkout, [peer_root])
      Machines.on(context, label, Machines, :create_project, ["shop", "shop", peer_root])
    end

    context = World.create_thread(context, "Plan", "shop")
    id = World.thread_id(context, "Plan")

    assert {:ok, %{"status" => "moved"}} =
             HalC2.ThreadMove.move(id, "server", confirmed: true)

    # A plugin file on "desktop" whose compile waits for this test, so the scan a
    # restart of its plugin host runs stays open until the test lets it through.
    gate = :"hal_c2_tm_gate#{System.unique_integer([:positive])}"
    :yes = :global.register_name(gate, self())
    on_exit(fn -> :global.unregister_name(gate) end)

    dir =
      context
      |> Machines.on("desktop", HalC2.Paths, :data_dir, [])
      |> Path.join("plugins")

    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "gate.ex"), """
    :global.send(#{inspect(gate)}, {:compiling, self()})

    receive do
      :go -> :ok
    end

    defmodule HalC2.Test.GatePlugin do
      @behaviour HalC2.Plugins.Extension

      @impl true
      def manifest,
        do: %{id: "gate", name: "Gate", version: "1.0.0", api_version: 1, permissions: []}

      @impl true
      def call(_method, _input, _context), do: {:error, "nothing to call"}
    end
    """)

    :ok =
      Machines.on(context, "desktop", Supervisor, :terminate_child, [
        HalC2.Supervisor,
        HalC2.Plugins
      ])

    {:ok, _} =
      Machines.on(context, "desktop", Supervisor, :restart_child, [
        HalC2.Supervisor,
        HalC2.Plugins
      ])

    assert_receive {:compiling, compiling}, 30_000

    test = self()

    spawn(fn ->
      moved =
        Machines.on(context, "server", HalC2.ThreadMove, :move, [
          id,
          "desktop",
          [confirmed: true]
        ])

      send(test, {:moved, moved})
    end)

    # The move does not answer while the scan is held: it waits for the agents it
    # would otherwise report missing.
    refute_receive {:moved, _}, 1_000
    send(compiling, :go)

    assert_receive {:moved, {:ok, %{"status" => "moved"}}}, 30_000
    assert holders(context, id) == ["desktop"]
  end

  # The user is told their changes stay behind. The MC's own files, when it keeps them in
  # the project's repository, are not theirs (hal-c2#3163).
  test "a move asks about the user's uncommitted changes and not the MC's own files", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])
    root = World.project(context, "shop").root
    home = Path.join(root, "mc-home")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "access-token"), "secret\n")
    World.put_app_env(:home, home)
    mine = Path.join(root, "mine.txt")
    File.write!(mine, "mine\n")

    assert {:ok, %{"status" => "confirm", "notes" => [note]}} =
             HalC2.ThreadMove.move(id, "desktop")

    assert note =~ "The uncommitted changes in shop stay on laptop"
    refute note =~ "mc-home"

    # With nothing of the user's to tell them about, it moves without asking: neither for
    # the MC's own files nor for a submodule they are in (hal-c2#3841).
    File.rm!(mine)
    assert World.git!(root, ~w(status --porcelain)) =~ "mc-home/"
    sub = Path.join(root, "lib")
    File.mkdir_p!(sub)
    World.git!(sub, ~w(init -q))
    World.commit!(sub, %{"lib.txt" => "lib\n"}, "lib")
    World.git!(root, ~w(-c advice.addEmbeddedRepo=false add lib))
    World.git!(root, ~w(commit -q -m lib))
    File.rename!(home, Path.join(sub, "mc-home"))
    World.put_app_env(:home, Path.join(sub, "mc-home"))
    assert World.git!(root, ~w(status --porcelain)) =~ "lib"
    assert {:ok, %{"status" => "moved", "notes" => []}} = HalC2.ThreadMove.move(id, "desktop")
  end

  # What an import could not put back was thrown away: the thread went on over its branch's
  # files as if they were its own.
  test "a move says that the thread's files could not be put back", %{context: context} do
    {context, id} = plan(context, ["desktop"])
    root = World.project(context, "shop").root
    World.commit!(root, %{"way/file.txt" => "the branch's\n"}, "way")
    work = Path.join(context.mc.home, "work")
    World.git!(root, ["worktree", "add", "-q", "-b", "feature", work])
    File.rm_rf!(Path.join(work, "way"))
    File.write!(Path.join(work, "way"), "the thread's\n")
    ref = "refs/hal-c2/orchestration-v2/checkpoints/#{id}/ordinal/1"
    :ok = HalC2.Checkpoint.capture(work, ref)
    checkpoint = %{"id" => "c1", "ref" => ref, "status" => "ready", "appRunOrdinal" => 1}

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"thread", id, %{"s" => %{"worktreePath" => work, "branch" => "feature"}}},
        {"checkpoint", "c1", %{"s" => checkpoint}}
      ])

    limit = [:hal_c2, :checkpoint_look_timeout_ms, 0]
    Machines.on(context, "desktop", Application, :put_env, limit)

    assert {:ok, %{"status" => "moved", "notes" => notes}} =
             HalC2.ThreadMove.move(id, "desktop", confirmed: true)

    assert [note] = Enum.filter(notes, &(&1 =~ "are not all as at its last checkpoint"))
    assert note =~ "It is saved in git as #{ref}. "

    [path] =
      Regex.run(~r/The files in the worktree of Plan at (\S+) on /, note, capture: :all_but_first)

    show = ["show", "#{ref}:way"]
    assert Machines.on(context, "desktop", World, :git!, [path, show]) == "the thread's"
  end

  # The refusal used to be in the source machine's log alone.
  test "a move says why the sandbox kept OpenCode's session from being read", %{
    context: context
  } do
    {context, id} = plan(context, ["desktop"])
    log = Path.join(context.mc.home, "starts")
    Env.put_app(:acp_commands, %{"opencode" => FakeBwrap.logged(["false"], log)})

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"thread", id, %{"s" => %{"activeProviderThreadId" => "pt"}}},
        {"provider-thread", "pt",
         %{
           "s" => %{
             "id" => "pt",
             "appThreadId" => id,
             "driver" => "opencode",
             "nativeThreadRef" => %{"nativeId" => "ses_4afffffffffeABCDEFGHIJKLMN"}
           }
         }}
      ])

    Mc.ensure(HalC2.Settings)
    FakeBwrap.sandbox(context.mc.home, "shop")
    note = "OpenCode's session could not be read on laptop. #{FakeBwrap.missing()}"

    assert {:ok, %{"status" => "confirm", "notes" => [^note, handoff]}} =
             HalC2.ThreadMove.move(id, "desktop")

    assert handoff =~ "on desktop will get a summary of the conversation"

    # The thread moves all the same.
    assert {:ok, %{"status" => "moved", "notes" => [^note, ^handoff]}} =
             HalC2.ThreadMove.move(id, "desktop", confirmed: true)

    assert %{} = Machines.on(context, "desktop", HalC2.ThreadArchive, :local_thread, [id])
    assert FakeBwrap.starts(log, World.project(context, "shop").root) == []
  end

  # Starts moving a thread "Plan" from "laptop" to "desktop" and holds it at `stage`.
  # Each of `others` joins the cluster with a project "shop"; `prepare` is given the
  # thread before the move begins.
  defp hold_move(
         context,
         stage \\ :sending,
         others \\ ["desktop"],
         prepare \\ fn _id -> :ok end
       ) do
    {context, id} = plan(context, others)
    prepare.(id)

    Application.put_env(:hal_c2, :thread_move_hook, {Machines, :hold_move, [self(), stage]})
    on_exit(fn -> Application.delete_env(:hal_c2, :thread_move_hook) end)
    test = self()
    spawn(fn -> send(test, {:moved, HalC2.ThreadMove.move(id, "desktop", confirmed: true)}) end)
    assert_receive {:move_held, mover, ^stage, ^id}, 30_000
    {context, id, mover}
  end

  # A thread "Plan" in the project "shop" of "laptop", which each of `others` has too.
  defp plan(context, others) do
    context = Machines.cluster(context, "laptop", others)
    Mc.ensure(HalC2.ThreadMove)
    root = Path.join(context.mc.home, "shop")
    Machines.shop_checkout(root)
    context = World.create_project(context, "shop", %{"workspaceRoot" => root})

    for label <- others do
      peer_root = Path.join(Machines.home(context, label), "shop")
      Machines.on(context, label, Machines, :shop_checkout, [peer_root])
      Machines.on(context, label, Machines, :create_project, ["shop", "shop", peer_root])
    end

    context = World.create_thread(context, "Plan", "shop")
    {context, World.thread_id(context, "Plan")}
  end

  defp runs(state), do: state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

  # A rewind over `run` which its provider made and the store then refused to record.
  defp leave_rewind(id, run, cwd) do
    effect = %{
      "id" => "effect:rewind",
      "threadId" => id,
      "type" => "provider-thread.rollback",
      "lane" => "provider",
      "status" => "failed",
      "attempts" => 5,
      "delays" => [],
      "error" => "the disk is full",
      "args" => %{"command" => %{"threadId" => id, "restoreFiles" => false}},
      "progress" => %{
        "providerThreadId" => run["providerThreadId"],
        "target" => run["ordinal"] - 1,
        "runs" => [Map.take(run, ~w(id rootNodeId))],
        "stale" => [],
        "carried" => false,
        "patch" => %{},
        "undo" => nil,
        "cwd" => cwd
      },
      "createdAt" => Entities.now(),
      "order" => 0,
      "updatedAt" => Entities.now()
    }

    Application.put_env(:hal_c2, :effect_retry_ms, 0)
    on_exit(fn -> Application.delete_env(:hal_c2, :effect_retry_ms) end)
    on_exit(fn -> Machines.refuse_changes(nil) end)
    HalC2.Store.put_meta("effect:#{id}:effect:rewind", JSON.encode!(effect))
    Machines.refuse_changes(id)
    Mc.ensure(Effects)
    :ok = Effects.drain(id)
    Machines.refuse_changes(nil)
    assert [_] = Effects.unfinished(id)
  end

  # The machines that hold the thread, not a forwarding record.
  defp holders(context, id) do
    for {label, _} <- context.machines,
        thread = Machines.on(context, label, HalC2.ThreadArchive, :local_thread, [id]),
        thread["movedTo"] == nil,
        do: label
  end
end
