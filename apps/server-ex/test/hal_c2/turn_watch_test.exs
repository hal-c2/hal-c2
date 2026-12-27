defmodule HalC2.TurnWatchTest do
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.{Effects, TurnWatch}
  alias HalC2.StreamState
  alias HalC2.Test.{Env, Machines}

  @moduletag :tmp_dir
  @at "2026-09-23T10:00:00.000Z"
  @stop "turn-item:run:run-1:signal:interrupt-request"

  setup %{tmp_dir: dir} do
    # Before the watch, so it stops before them: a try of its own never reaches the next
    # test's thread.
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    # Keeps the watch's tables while it is down, as in the MC.
    start_supervised!(HalC2.Heir)
    watch = start_supervised!(TurnWatch)
    on_exit(fn -> await_tries(watch) end)
    :ok
  end

  # A claim that waits behind a long queue returns only once the watch holds it: one
  # that gave up after 5 s went on as if held, and a stop or crash in between did not
  # end its run (#3526).
  test "a claim the watch answers late returns once it is held" do
    watch = Process.whereis(TurnWatch)
    :ok = :sys.suspend(watch)
    :erlang.trace(watch, true, [:receive])
    test = self()

    runtime =
      spawn_link(fn ->
        send(test, {:claimed, TurnWatch.claim("thread", "run")})
        receive do: (:stop -> :ok)
      end)

    assert_receive {:trace, ^watch, :receive,
                    {:"$gen_call", {^runtime, _},
                     {:posted, _, {:claim, ^runtime, "thread", "run"}}}}

    :erlang.trace(watch, false, [:receive])
    # Past the 5 s the call used to give up after, the claim still waits on the watch.
    refute_receive {:claimed, _}, 5_500
    :ok = :sys.resume(watch)

    assert_receive {:claimed, :ok}
    assert TurnWatch.drivers() == [{"run", "thread", runtime}]
    send(runtime, :stop)
  end

  # #1370: the ends the store refused, the claims, the left-over turns and the times of
  # Stops were gone with a watch that crashed, though the runtimes and the streams went on.
  describe "a watch that crashes" do
    setup do
      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"thread", "p", %{"s" => %{"id" => "p", "title" => "p"}}},
          {"run", "run-1", %{"s" => run("run-1", 1)}},
          {"provider-turn", "turn-1", %{"s" => %{"id" => "turn-1", "status" => "running"}}},
          {"turn-item", @stop, %{"s" => stop_request()}}
        ])

      HalC2.Streams.subscribe("p", self(), nil)
      :ok
    end

    test "still records an end the store refused, with its first failure and time" do
      refuse()
      hand_over("run-1", "The disk was full")
      assert {:unrecorded, @at} = TurnWatch.attempted("run-1")
      # What the runtime says after changes neither.
      TurnWatch.unrecorded("p", "run-1", %{
        at: "2026-09-24T10:00:00.000Z",
        failure: "Later",
        provider_turn: nil
      })

      restart_watch()
      Machines.refuse_changes(nil)

      assert %{"completedAt" => @at, "failure" => "The disk was full"} =
               await_run("run-1", "failed")
    end

    test "records the end a runtime handed over while it was down" do
      restart_watch(fn -> hand_over("run-1", "The disk was full") end)
      assert %{"completedAt" => @at} = await_run("run-1", "failed")
    end

    test "records the end it had not come to" do
      watch = Process.whereis(TurnWatch)
      :ok = :sys.suspend(watch)
      hand_over("run-1", "The disk was full")
      restart_watch()
      assert %{"completedAt" => @at} = await_run("run-1", "failed")
    end

    test "still ends the run of a runtime that crashes after" do
      runtime = claimed("run-1")
      restart_watch()
      assert TurnWatch.drivers() == [{"run-1", "p", runtime}]
      Process.exit(runtime, :crash)
      await_run("run-1", "failed")
    end

    test "ends the run of a runtime that went while it was down" do
      runtime = claimed("run-1")
      restart_watch(fn -> stop(runtime, :crash) end)
      await_run("run-1", "failed")
    end

    test "holds the claim made while it was down, and not one given up then" do
      other = claimed("run-0")

      restart_watch(fn ->
        send(self(), {:runtime, claimed("run-1")})
        TurnWatch.release("run-0")
      end)

      assert_received {:runtime, runtime}
      assert TurnWatch.drivers() == [{"run-1", "p", runtime}]
      stop(other, :crash)
      stop(runtime, :crash)
      await_run("run-1", "failed")
    end

    test "says why the plugin it was stopping failed the run" do
      sup = start_supervised!({Task.Supervisor, []})
      test = self()

      {:ok, runtime} =
        Task.Supervisor.start_child(sup, fn ->
          TurnWatch.claim("p", "run-1")
          send(test, :claimed)
          Process.sleep(:infinity)
        end)

      assert_receive :claimed
      :ok = TurnWatch.stopping(sup, "The plugin was turned off")
      restart_watch()
      stop(runtime, :shutdown)
      assert %{"failure" => "The plugin was turned off"} = await_run("run-1", "failed")
    end

    test "still marks a Stop nothing answered, at the time it was due" do
      :ok = TurnWatch.watch_stop("p", "run-1", 600)
      asked = System.monotonic_time(:millisecond)
      restart_watch()
      await_item(@stop, & &1["unresponsiveAt"])
      assert (System.monotonic_time(:millisecond) - asked) in 595..5_000
    end

    test "marks a Stop whose time was up while it was down, or that came then" do
      restart_watch(fn -> assert :ok = TurnWatch.watch_stop("p", "run-1", 0) end)
      await_item(@stop, & &1["unresponsiveAt"])
    end

    test "still ends a left-over turn whose runtime crashes after, or while it is down" do
      for between <- [false, true] do
        id = "left-#{between}"

        {:ok, _} =
          HalC2.Streams.commit("p", :thread, [
            {"provider-turn", id, %{"s" => %{"id" => id, "status" => "running"}}}
          ])

        runtime = runtime(fn -> TurnWatch.watch_leftover("p", id) end)
        restart_watch(fn -> if between, do: stop(runtime, :crash) end)
        unless between, do: stop(runtime, :crash)
        await("provider-turn", id, &(&1["status"] == "interrupted"))
      end
    end

    test "still records a left-over turn's end the store refused" do
      runtime(fn -> TurnWatch.watch_leftover("p", "turn-1") end)
      refuse()
      # No try but the first, so the store takes none the crashed watch started.
      Env.put_app(:unrecorded_retry_ms, 60_000)
      watch = Process.whereis(TurnWatch)
      :erlang.trace(watch, true, [:receive])
      TurnWatch.leftover_ended("p", "turn-1", "completed")
      assert_receive {:trace, ^watch, :receive, {:leftover_attempted, _, {:error, _}}}, 5_000
      restart_watch(fn -> Machines.refuse_changes(nil) end)
      await("provider-turn", "turn-1", &(&1["status"] == "completed"))
    end

    # What crashes the watch once would at every start, until its supervisor gave up.
    @tag :capture_log
    test "drops a request it cannot handle, and handles the rest" do
      watch = Process.whereis(TurnWatch)
      ref = Process.monitor(watch)
      :ok = TurnWatch.watch_stop("p", "run-1", -1)
      assert_receive {:DOWN, ^ref, :process, ^watch, _}
      hand_over("run-1", "The disk was full")
      await_run("run-1", "failed")
    end

    @tag :capture_log
    test "drops what it cannot take up of what it held, and takes up the rest" do
      runtime = claimed("run-1")

      restart_watch(fn ->
        [{_, kept}] = :ets.lookup(TurnWatch.Kept, :state)

        :ets.insert(
          TurnWatch.Kept,
          {:state,
           %{
             kept
             | claims: Map.put(kept.claims, "bad", :claim),
               pending: %{"bad" => %{thread: "p"}},
               leftovers: :none
           }}
        )
      end)

      assert TurnWatch.drivers() == [{"run-1", "p", runtime}]
      stop(runtime, :crash)
      await_run("run-1", "failed")
    end

    test "waits longer before each try of an end whose tries crash it" do
      Env.put_app(:unrecorded_retry_ms, 100)
      Env.put_app(:streams_hook, {__MODULE__, :crash_watch, [self()]})
      hand_over("run-1", "The disk was full")

      # The first try, the one after the first restart, and two that waited.
      [_, second, _, fourth] =
        for _ <- 1..4 do
          assert_receive {:tried, at}, 5_000
          at
        end

      assert fourth - second >= 300
      Application.delete_env(:hal_c2, :streams_hook)
      await_run("run-1", "failed")
    end

    # As main's version kept it: no times of Stops, no processes of left-over turns, no
    # table of its state, and an endings' table with no heir.
    test "upgraded in place, goes on with what the version before held, and keeps it" do
      runtime = runtime(fn -> :ok end)
      left = runtime(fn -> :ok end)
      :ets.insert(TurnWatch.Endings, {"run-1", {"failed", "The first end", @at}})
      :ok = :sys.suspend(TurnWatch)

      :sys.replace_state(TurnWatch, fn _ ->
        :ets.setopts(TurnWatch.Endings, {:heir, :none})
        :ets.delete(TurnWatch.Kept)

        %{
          claims: %{"run-1" => {Process.monitor(runtime), runtime, "p"}},
          pending: %{},
          waiters: %{},
          leftovers: %{
            {"p", "turn-1"} => %{
              ref: Process.monitor(left),
              status: nil,
              failures: 0,
              trying: false
            }
          },
          stopping: %{}
        }
      end)

      :ok = :sys.change_code(TurnWatch, TurnWatch, nil, [])
      :ok = :sys.resume(TurnWatch)

      stop(left, :crash)
      await("provider-turn", "turn-1", &(&1["status"] == "interrupted"))

      restart_watch()
      assert TurnWatch.drivers() == [{"run-1", "p", runtime}]
      stop(runtime, :crash)
      assert %{"failure" => "The first end"} = await_run("run-1", "failed")
    end

    test "upgraded in place from a version that held claims alone" do
      runtime = runtime(fn -> :ok end)
      :ok = :sys.suspend(TurnWatch)

      :sys.replace_state(TurnWatch, fn _ ->
        %{"run-1" => {Process.monitor(runtime), runtime, "p"}}
      end)

      :ok = :sys.change_code(TurnWatch, TurnWatch, nil, [])
      :ok = :sys.resume(TurnWatch)
      stop(runtime, :crash)
      await_run("run-1", "failed")
    end
  end

  # hal-c2#4225: a turn's start waits and runs in the effects worker, and went with one
  # that crashed: nothing ended the turn, which read "starting" for good.
  describe "a start in an effects worker that crashes" do
    setup do
      start_supervised!(Effects)

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"thread", "p", %{"s" => %{"id" => "p", "title" => "p"}}}
          | starting("run-1", 1) ++ starting("run-2", 2)
        ])

      HalC2.Streams.subscribe("p", self(), nil)
      :ok = TurnWatch.starting("p", "run-1")
    end

    test "fails the turn no runtime took, and drives nothing meanwhile" do
      refute TurnWatch.driven?("run-1")
      assert TurnWatch.drivers() == []
      crash_worker()

      assert %{"startedAt" => nil, "failure" => "The turn could not start" <> _} =
               await_run("run-1", "failed")

      assert %{"status" => "starting"} = run_now("run-2")
    end

    test "leaves a turn a runtime claimed first to that runtime" do
      runtime = claimed("run-1")
      lose_another()
      assert %{"status" => "starting"} = run_now("run-1")
      assert TurnWatch.drivers() == [{"run-1", "p", runtime}]

      start("run-1")
      stop(runtime, :crash)
      assert %{"failure" => failure} = await_run("run-1", "failed")
      refute failure =~ "could not start"
    end

    test "leaves a turn that started before its end came" do
      watch = Process.whereis(TurnWatch)
      :ok = :sys.suspend(watch)
      hear_crash(watch)
      start("run-1")
      tried = :gen_server.send_request(watch, {:attempted, "run-1"})
      :ok = :sys.resume(watch)
      assert {:reply, {:recorded, _}} = :gen_server.receive_response(tried, 5_000)
      assert %{"status" => "running"} = run_now("run-1")
    end

    test "is not tried again once a runtime claims the turn" do
      refuse()
      crash_worker()
      assert {:unrecorded, _} = TurnWatch.attempted("run-1")
      claimed("run-1")
      # One on its way as the claim came may still find the store open.
      await_tries(Process.whereis(TurnWatch))
      Machines.refuse_changes(nil)
      lose_another()
      assert %{"status" => "starting"} = run_now("run-1")
      refute is_map_key(:sys.get_state(TurnWatch).pending, "run-1")
    end

    test "ends nothing once its worker answered" do
      TurnWatch.start_answered("run-1")
      lose_another()
      assert %{"status" => "starting"} = run_now("run-1")
    end

    test "fails the turn once, whatever the next worker does" do
      crash_worker()
      failed = await_run("run-1", "failed")
      start("run-2")
      another = starting("run-3", 3)
      {:ok, _} = HalC2.Streams.commit("p", :thread, another)
      lose_another("run-3")
      assert run_now("run-1") == failed
      assert %{"status" => "running"} = run_now("run-2")
    end

    test "is interrupted when the user had asked to stop the turn" do
      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [{"turn-item", @stop, %{"s" => stop_request()}}])

      crash_worker()
      refute await_run("run-1", "interrupted")["failure"]
    end

    test "fails the turn though the watch crashed too, before, after or meanwhile" do
      restart_watch()
      crash_worker()
      await_run("run-1", "failed")

      restart_watch(fn ->
        TurnWatch.starting("p", "run-2")
        crash_worker()
      end)

      await_run("run-2", "failed")
    end

    test "fails the turn once the store takes it, though the watch crashed holding it" do
      refuse()
      crash_worker()
      assert {:unrecorded, at} = TurnWatch.attempted("run-1")
      restart_watch()
      Machines.refuse_changes(nil)
      assert %{"completedAt" => ^at, "startedAt" => nil} = await_run("run-1", "failed")
    end

    test "leaves the turn to the next boot when the worker was stopped" do
      {:ok, sup} = ExUnit.fetch_test_supervisor()
      :ok = Supervisor.terminate_child(sup, Effects)
      {:ok, _} = Supervisor.restart_child(sup, Effects)
      lose_another()
      assert %{"status" => "starting"} = run_now("run-1")
    end

    test "keeps the end handed over before the worker went" do
      refuse()
      hand_over("run-1", "The state could not be read")
      assert {:unrecorded, @at} = TurnWatch.attempted("run-1")
      hear_crash(Process.whereis(TurnWatch))
      _ = :sys.get_state(TurnWatch)
      Machines.refuse_changes(nil)
      assert %{"failure" => "The state could not be read"} = await_run("run-1", "failed")
    end

    # The start failed on its own and the store refused that end, which waits here: the
    # worker that goes meanwhile is no runtime, so what an earlier turn left running stays.
    test "leaves what an earlier turn has running, its end handed over first" do
      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"run", "run-0", %{"s" => %{run("run-0", 0) | "status" => "completed"}}},
          {"turn-item", "earlier",
           %{
             "s" => %{
               "id" => "earlier",
               "runId" => "run-0",
               "type" => "command_execution",
               "status" => "running",
               "ordinal" => 1
             }
           }}
        ])

      refuse()
      hand_over("run-1", "The state could not be read")
      assert {:unrecorded, @at} = TurnWatch.attempted("run-1")
      # The next try begins with the worker gone and its going not heard.
      watch = Process.whereis(TurnWatch)
      :ok = :sys.suspend(watch)
      await_tries(watch)
      Machines.refuse_changes(nil)
      send(watch, {:retry, "run-1"})
      crash_worker()
      :ok = :sys.resume(watch)

      assert %{"failure" => "The state could not be read"} = await_run("run-1", "failed")
      assert %{"status" => "running"} = StreamState.get(state(), "turn-item")["earlier"]
    end
  end

  # #1444: a command an earlier run left running had gone to disk with the rest of its run,
  # and the end of the runtime that kept it, which looks in memory, left it running.
  test "a lost runtime takes the work an earlier run left open, though that run went cold" do
    Env.put_app(:stream_hot_items, 1)

    command = fn run, id ->
      [
        {"turn-item", id,
         %{
           "s" => %{
             "id" => id,
             "runId" => run,
             "type" => "command_execution",
             "status" => "running",
             "nodeId" => "node-#{id}"
           }
         }},
        {"node", "node-#{id}",
         %{"s" => %{"id" => "node-#{id}", "runId" => run, "status" => "running"}}}
      ]
    end

    said = fn run, ordinal ->
      for i <- 1..3 do
        id = "#{run}-said-#{i}"

        {"turn-item", id,
         %{
           "s" => %{
             "id" => id,
             "runId" => run,
             "type" => "assistant_message",
             "status" => "completed",
             "ordinal" => 10 * ordinal + i
           }
         }}
      end
    end

    {:ok, _} =
      HalC2.Streams.commit(
        "p",
        :thread,
        [
          {"thread", "p", %{"s" => %{"id" => "p", "title" => "p"}}},
          {"run", "run-1", %{"s" => %{run("run-1", 1) | "status" => "completed"}}}
        ] ++ command.("run-1", "earlier") ++ said.("run-1", 1)
      )

    HalC2.Streams.subscribe("p", self(), nil)
    runtime = claimed("run-2")

    {:ok, _} =
      HalC2.Streams.commit(
        "p",
        :thread,
        [
          {"run", "run-2", %{"s" => run("run-2", 2)}},
          {"run", "run-3", %{"s" => run("run-3", 3)}}
        ] ++ said.("run-2", 2) ++ command.("run-3", "later") ++ said.("run-3", 3)
      )

    nodes = StreamState.get(HalC2.Streams.state("p"), "node")
    refute is_map_key(nodes, "node-earlier"), "the earlier run is still in memory"

    stop(runtime, :crash)
    await_run("run-2", "failed")

    all =
      &HalC2.Streams.read("p", fn state ->
        Map.new(StreamState.all(state, &1), fn e -> {e["id"], e} end)
      end)

    items = all.("turn-item")
    nodes = all.("node")
    assert %{"status" => "failed"} = items["earlier"]
    assert %{"status" => "failed"} = nodes["node-earlier"]
    assert %{"status" => "running"} = items["later"]
    assert %{"status" => "running"} = nodes["node-later"]
  end

  @doc false
  # Kills the watch as the try it started reaches the thread's stream.
  def crash_watch(test, :ensured, "p") do
    if self() != test do
      send(test, {:tried, System.monotonic_time(:millisecond)})
      watch = Process.whereis(TurnWatch)
      ref = watch && Process.monitor(watch)
      if watch, do: Process.exit(watch, :kill)
      if ref, do: receive(do: ({:DOWN, ^ref, :process, _, _} -> :ok))
      exit(:crashed)
    end

    :ok
  end

  def crash_watch(_test, _stage, _stream), do: :ok

  defp run(id, ordinal),
    do: %{
      "id" => id,
      "threadId" => "p",
      "status" => "running",
      "ordinal" => ordinal,
      "providerInstanceId" => "codex",
      "rootNodeId" => "node-#{ordinal}"
    }

  # A run accepted and handed to the effects worker, its attempt not at the provider yet.
  defp starting(id, ordinal) do
    run =
      Map.merge(run(id, ordinal), %{
        "status" => "starting",
        "startedAt" => nil,
        "activeAttemptId" => "attempt-#{id}"
      })

    attempt = %{"id" => "attempt-#{id}", "runId" => id, "status" => "pending"}
    [{"run", id, %{"s" => run}}, {"run-attempt", attempt["id"], %{"s" => attempt}}]
  end

  # The provider took the turn, as its runtime records it.
  defp start(id) do
    {:ok, _} =
      HalC2.Streams.commit("p", :thread, [
        {"run", id, %{"s" => %{"status" => "running", "startedAt" => @at}}}
      ])
  end

  # The worker goes as at a crash, and its supervisor has started another.
  defp crash_worker do
    worker = Process.whereis(Effects)
    stop(worker, :kill, :killed)
    {:ok, sup} = ExUnit.fetch_test_supervisor()
    next_worker(sup, worker)
  end

  # The supervisor answers between restarts, so each look is after more of its work.
  defp next_worker(sup, gone) do
    case List.keyfind(Supervisor.which_children(sup), Effects, 0) do
      {_, pid, _, _} when is_pid(pid) and pid != gone -> :ok
      _ -> next_worker(sup, gone)
    end
  end

  # Crashes the worker, its going waiting in the suspended `watch`'s mailbox.
  defp hear_crash(watch) do
    worker = Process.whereis(Effects)
    :erlang.trace(watch, true, [:receive])
    crash_worker()
    assert_receive {:trace, ^watch, :receive, {:DOWN, _, :process, ^worker, :killed}}
    :erlang.trace(watch, false, [:receive])
  end

  # A worker crash the watch has heard: it failed the turn of another start it held.
  defp lose_another(id \\ "run-2") do
    TurnWatch.starting("p", id)
    crash_worker()
    await_run(id, "failed")
  end

  defp state, do: HalC2.Streams.state("p")
  defp run_now(id), do: StreamState.get(state(), "run")[id]

  defp stop_request,
    do: %{
      "id" => @stop,
      "runId" => "run-1",
      "type" => "run_interrupt_request",
      "status" => "completed",
      "ordinal" => 1
    }

  defp refuse do
    Env.put_app(:unrecorded_retry_ms, 10)
    on_exit(fn -> Machines.refuse_changes(nil) end)
    Machines.refuse_changes("p")
  end

  defp hand_over(run, failure),
    do: TurnWatch.unrecorded("p", run, %{at: @at, failure: failure, provider_turn: nil})

  # The watch goes with nothing said, as at a crash, and its supervisor starts it again,
  # `between` done while it is down.
  defp restart_watch(between \\ fn -> :ok end) do
    {:ok, sup} = ExUnit.fetch_test_supervisor()
    watch = Process.whereis(TurnWatch)
    :ok = Supervisor.terminate_child(sup, TurnWatch)
    await_tries(watch)
    between.()
    {:ok, watch} = Supervisor.restart_child(sup, TurnWatch)
    on_exit(fn -> await_tries(watch) end)
  end

  # Until the tries at recording an end that `watch`, gone now, had running are over: one
  # still running would record what the test says the next watch does, or end a run of the
  # next test.
  defp await_tries(watch) do
    for pid <- Process.list(), Process.info(pid, :parent) == {:parent, watch} do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    end
  end

  defp claimed(run), do: runtime(fn -> TurnWatch.claim("p", run) end)

  # A runtime that has done `fun` and lives on.
  defp runtime(fun) do
    test = self()

    pid =
      spawn(fn ->
        fun.()
        send(test, {:done, self()})
        Process.sleep(:infinity)
      end)

    assert_receive {:done, ^pid}
    pid
  end

  defp stop(pid, reason, down \\ nil) do
    down = down || reason
    ref = Process.monitor(pid)
    Process.exit(pid, reason)
    assert_receive {:DOWN, ^ref, :process, ^pid, ^down}
  end

  defp await_run(id, status), do: await("run", id, &(&1["status"] == status))
  defp await_item(id, done?), do: await("turn-item", id, done?)

  defp await(kind, id, done?) do
    entity = StreamState.get(HalC2.Streams.state("p"), kind)[id]

    if done?.(entity) do
      entity
    else
      receive do
        {:hal_c2_stream, "p", _} -> await(kind, id, done?)
      after
        5_000 -> flunk("#{kind} #{id} still reads #{inspect(entity)}")
      end
    end
  end
end
