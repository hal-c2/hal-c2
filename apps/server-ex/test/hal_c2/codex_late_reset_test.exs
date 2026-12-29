defmodule HalC2.CodexLateResetTest do
  # hal-c2#2964: a Codex turn that stopped on a usage limit before Codex named its reset
  # learns it from the windows Codex reports afterwards (`HalC2.Codex.ThreadRuntime`'s
  # `learn_reset/2`). One stopped at its retry deadline (`TurnWriter.retry_deadline/2`)
  # never did: the late reading looked at the turn's own failure, not the retry's it
  # ended with, so the thread kept no reset and could not resume on its own.
  # `prop/hal_c2/codex_plan_limits_prop_test.exs` holds the model, and
  # `prop/hal_c2/codex_delegated_limit_prop_test.exs` a delegated child's.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{Delegation, Entities, LimitRecovery, Recovery, TurnWatch}
  alias HalC2.Test.Mc.World

  # The plugin host with one usage limit source plugin, which has the test answer.
  defmodule HubPlugins do
    @moduledoc false
    use GenServer

    def start_link(test), do: GenServer.start_link(__MODULE__, test, name: HalC2.Plugins)
    def init(test), do: {:ok, test}

    def handle_call({:running, "usageLimitSource"}, _from, test),
      do: {:reply, [{"hub", __MODULE__, %{test: test}, nil}], test}

    def handle_call(_call, _from, test), do: {:reply, [], test}
    def handle_cast(_cast, test), do: {:noreply, test}
    def handle_info(_info, test), do: {:noreply, test}

    def limit_reset(request, %{test: test}) do
      send(test, {:asked, self(), request})

      receive do
        {:answer, answer} -> answer
      after
        30_000 -> nil
      end
    end
  end

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @tid "thread-late-reset"
  @selection %{"instanceId" => "codex", "model" => "gpt-5.4"}

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    World.put_app_env(:home, dir)
    World.put_app_env(:codex_command, ["python3", "-u", @fake_codex])

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(TurnWatch)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    for registry <- [HalC2.Claude.Registry, HalC2.Acp.Registry, HalC2.Pi.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    %{work: work}
  end

  test "a turn stopped on a usage limit at its retry deadline takes the reset reported after",
       %{work: work} do
    {pid, runtime} = running_turn(work)

    notify(pid, runtime, "error", %{
      "turnId" => runtime.turn.native_turn_id,
      "willRetry" => true,
      "error" => %{
        "message" => "Reconnecting... 1/5",
        "codexErrorInfo" => "usageLimitExceeded"
      }
    })

    %{turn: %{retry_window: %{token: token, timer: timer}}} =
      await_state(pid, &match?(%{turn: %{retry_window: %{}}}, &1))

    Process.cancel_timer(timer)
    send(pid, {:retry_deadline, token})
    await_state(pid, &match?(%{turn: nil}, &1))

    assert %{"class" => "usage_limit"} = failure = thread_error()
    assert failure["resetAt"] == nil

    reset = in_hours(2)
    windows(pid, runtime, reset)

    assert %{"lastErrorClass" => "usage_limit", "usageLimitResetAt" => at} = thread_error()
    assert unix(at) == reset

    # The thread's limit recovery arms for it, as for a reset known when it stopped.
    assert %{"limitRecovery" => %{"resetAt" => ^at}} =
             LimitRecovery.command(shell(), true, System.system_time(:millisecond))

    # Only the first reading names it: a later one does not move it.
    windows(pid, runtime, in_hours(9))
    assert %{"usageLimitResetAt" => ^at} = thread_error()
  end

  test "a limit the user stopped the turn on is not resumed on its own once its reset is known",
       %{work: work} do
    # The fake acknowledges the stop without ending the turn, so the turn ends only on
    # the `turn/completed` below, after the limit: on its own it could end the turn
    # first, with no limit to learn a reset for.
    System.put_env("FAKE_CODEX_IGNORE_INTERRUPT", "1")
    on_exit(fn -> System.delete_env("FAKE_CODEX_IGNORE_INTERRUPT") end)

    {pid, runtime} = running_turn(work)
    run = runtime.turn.ids.run

    {:ok, _} =
      Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid, "runId" => run})

    # Codex reports the limit before it acknowledges the stop (upstream #35948).
    notify(pid, runtime, "error", %{
      "turnId" => runtime.turn.native_turn_id,
      "willRetry" => false,
      "error" => %{
        "message" => "You've hit your usage limit.",
        "codexErrorInfo" => "usageLimitExceeded"
      }
    })

    notify(pid, runtime, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "interrupted"}
    })

    await_state(pid, &match?(%{turn: nil}, &1))
    assert %{"class" => "usage_limit"} = failure = thread_error()
    assert failure["resetAt"] == nil

    windows(pid, runtime, in_hours(2))

    assert %{"usageLimitResetAt" => at} = thread_error()
    assert is_binary(at)

    assert %{"limitRecovery" => %{"runId" => ^run, "resetAt" => ^at, "autoResume" => false}} =
             thread()
  end

  # Upstream #27791: the first request of a session can stop on a limit with no report of
  # its windows, only an empty snapshot of another allowance.
  test "a turn that stops on a limit Codex reported no windows of asks for its reset",
       %{work: work, tmp_dir: dir} do
    reset = in_hours(3)
    limits_file(dir, %{"limitId" => "codex", "primary" => used(100, 300, reset)})

    {pid, runtime} = running_turn(work)
    stop_on_limit(pid, runtime)

    assert %{"lastErrorClass" => "usage_limit", "usageLimitResetAt" => at} =
             await(&reset_known/0)

    assert unix(at) == reset
    GenServer.call(pid, :settle)
  end

  # Upstream #34243: the workspace gives its members no credits, which used up nothing.
  test "a zero credit cap's month is not the reset of a turn a plan window stopped",
       %{work: work, tmp_dir: dir} do
    cap = %{"remainingPercent" => 0, "resetsAt" => in_hours(600)}
    limits_file(dir, %{"limitId" => "codex", "individualLimit" => cap})

    {pid, runtime} = running_turn(work)
    session = in_hours(3)

    notify(pid, runtime, "account/rateLimits/updated", %{
      "rateLimits" => %{
        "limitId" => "codex",
        "primary" => used(100, 300, session),
        "secondary" => used(14, 10_080, in_hours(90)),
        "individualLimit" => cap
      }
    })

    stop_on_limit(pid, runtime)
    assert unix(await(&reset_known/0)["usageLimitResetAt"]) == session
  end

  # Upstream #26331: the service is this process, so what the session passes on arrives here.
  test "a session passes on a window again only once it reads something new", %{work: work} do
    Process.register(self(), HalC2.ProviderUsageLimits)
    {pid, runtime} = running_turn(work)
    week = used(20, 10_080, in_hours(90))

    report = fn primary ->
      notify(pid, runtime, "account/rateLimits/updated", %{
        "rateLimits" => %{"limitId" => "codex", "primary" => primary, "secondary" => week}
      })

      GenServer.call(pid, :settle)

      receive do
        {:"$gen_cast", {:update, "codex", windows}} ->
          for w <- windows, do: {w["id"], w["usedPercent"]}
      after
        0 -> []
      end
    end

    reset = in_hours(2)
    assert report.(used(40, 300, reset)) == [{"primary", 40}, {"secondary", 20}]
    assert report.(used(40, 300, reset)) == []
    # The same reading without its reset says nothing new either.
    assert report.(%{"usedPercent" => 40, "windowDurationMins" => 300}) == []
    assert report.(used(41, 300, reset)) == [{"primary", 41}]
    assert report.(used(41, 300, in_hours(7))) == [{"primary", 41}]
  end

  # Upstream #26234: new threads take the fallback model at once, so the end of a run tells the
  # usage service, once, what it says of the provider.
  test "a turn stopped at its usage limit has its provider's usage checked, once",
       %{work: work} do
    Process.register(self(), HalC2.ProviderUsageLimits)
    {pid, runtime} = running_turn(work)
    reset = in_hours(2)
    windows(pid, runtime, reset)
    stop_on_limit(pid, runtime)
    await_state(pid, &match?(%{turn: nil}, &1))

    assert_receive {:"$gen_cast", {:limit_reached, "codex", "gpt-5.4", at, _}}, 5_000
    assert unix(at) == reset
    refute_received {:"$gen_cast", {:limit_reached, _, _, _, _}}
  end

  test "a turn that completes says so only when one had stopped at the limit before",
       %{work: work} do
    Process.register(self(), HalC2.ProviderUsageLimits)
    :ets.new(HalC2.ProviderUsageLimits, [:named_table])

    window = %{"id" => "stopped", "usedPercent" => 100, "resetsAt" => "2099-01-01T00:00:00Z"}
    :ets.insert(HalC2.ProviderUsageLimits, {{:stopped, "codex", "gpt-5.5"}, window})
    {pid, runtime} = running_turn(work)
    complete(pid, runtime)
    refute_received {:"$gen_cast", {:turn_completed, _, _}}
  end

  test "a turn that completes on the model that stopped ends the stop", %{work: work} do
    Process.register(self(), HalC2.ProviderUsageLimits)
    :ets.new(HalC2.ProviderUsageLimits, [:named_table])
    window = %{"id" => "stopped", "usedPercent" => 100, "resetsAt" => "2099-01-01T00:00:00Z"}
    :ets.insert(HalC2.ProviderUsageLimits, {{:stopped, "codex", "gpt-5.4"}, window})
    {pid, runtime} = running_turn(work)
    complete(pid, runtime)
    assert_receive {:"$gen_cast", {:turn_completed, "codex", "gpt-5.4"}}, 5_000
  end

  # Upstream #36238: a hub names no reset with its limit, yet knows when its accounts are back.
  describe "a limit of a turn sent to a plugin's hub" do
    setup do
      start_supervised!(HalC2.Settings)

      {:ok, _} =
        HalC2.Settings.update(
          &Map.put(&1, "providerInstances", %{
            "codex" => %{
              "driver" => "codex",
              "environment" => [%{"name" => "OPENAI_BASE_URL", "value" => "http://hub.test/v1/"}]
            }
          })
        )

      start_supervised!({HubPlugins, self()})
      :ok
    end

    test "has the reset the plugin knows", %{work: work} do
      {pid, runtime} = running_turn(work)
      stop_on_limit(pid, runtime)

      assert_receive {:asked, asker, request}, 5_000

      assert request == %{
               "driver" => "codex",
               "endpoint" => "http://hub.test",
               "model" => "gpt-5.4"
             }

      reset = in_hours(1)
      send(asker, {:answer, {:ok, reset |> DateTime.from_unix!() |> DateTime.to_iso8601()}})

      assert %{"lastErrorClass" => "usage_limit", "usageLimitResetAt" => at} =
               await(&reset_known/0)

      assert unix(at) == reset
    end

    test "keeps the one its provider named meanwhile", %{work: work} do
      {pid, runtime} = running_turn(work)
      stop_on_limit(pid, runtime)
      assert_receive {:asked, asker, _}, 5_000
      reset = in_hours(2)
      windows(pid, runtime, reset)
      assert unix(thread_error()["usageLimitResetAt"]) == reset

      hubs = in_hours(1) |> DateTime.from_unix!() |> DateTime.to_iso8601()
      gone = Process.monitor(asker)
      send(asker, {:answer, {:ok, hubs}})
      assert_receive {:DOWN, ^gone, _, _, :normal}, 5_000
      assert unix(thread_error()["usageLimitResetAt"]) == reset
    end

    test "is not asked about when the plan is shared too much, which no window lifts",
         %{work: work} do
      {pid, runtime} = running_turn(work)

      notify(pid, runtime, "error", %{
        "turnId" => runtime.turn.native_turn_id,
        "willRetry" => false,
        "error" => %{
          "message" => "Codex could not continue.",
          "codexErrorInfo" => "other",
          "additionalDetails" => "subscription_sharing_usage_limit_exceeded"
        }
      })

      notify(pid, runtime, "turn/completed", %{
        "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "failed"}
      })

      await_state(pid, &match?(%{turn: nil}, &1))
      GenServer.call(pid, :settle)

      # What follows the turn's end has all been started by now: it is waited out.
      for task <- Task.Supervisor.children(HalC2.Streams.Tasks) do
        gone = Process.monitor(task)
        assert_receive {:DOWN, ^gone, _, _, _}, 5_000
      end

      assert %{"class" => "usage_limit", "resetAt" => nil} = thread_error()
      refute_received {:asked, _, _}
    end
  end

  # hal-c2#3188: a delegated task is reported from the moment its child's run ends. One
  # whose limit named no reset yet told its caller it failed, and the child resumed all the
  # same.
  test "a limit whose reset Codex names before the turn ends has it as the run ends",
       %{work: work} do
    {pid, runtime} = running_turn(work)

    notify(pid, runtime, "error", %{
      "turnId" => runtime.turn.native_turn_id,
      "willRetry" => false,
      "error" => %{
        "message" => "You've hit your usage limit.",
        "codexErrorInfo" => "usageLimitExceeded"
      }
    })

    reset = in_hours(2)
    windows(pid, runtime, reset)
    commits = relay_commits()

    notify(pid, runtime, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "failed"}
    })

    # The commit that ends the run is the one that first has its failure.
    assert_receive {:committed, ^commits, %{"class" => "usage_limit"} = failure}, 5_000
    assert is_binary(failure["resetAt"])
    assert unix(failure["resetAt"]) == reset
    assert failure["message"] =~ "weekly limit resets in"
  end

  # The same for Codex's own retries of a limit, stopped at their deadline.
  test "a retried limit whose reset Codex names before the deadline has it as the run ends",
       %{work: work} do
    {pid, runtime} = running_turn(work)

    notify(pid, runtime, "error", %{
      "turnId" => runtime.turn.native_turn_id,
      "willRetry" => true,
      "error" => %{
        "message" => "Reconnecting... 1/5",
        "codexErrorInfo" => "usageLimitExceeded"
      }
    })

    %{turn: %{retry_window: %{token: token, timer: timer}}} =
      await_state(pid, &match?(%{turn: %{retry_window: %{}}}, &1))

    reset = in_hours(2)
    windows(pid, runtime, reset)
    commits = relay_commits()

    Process.cancel_timer(timer)
    send(pid, {:retry_deadline, token})

    assert_receive {:committed, ^commits, %{"class" => "usage_limit"} = failure}, 5_000
    assert is_binary(failure["resetAt"])
    assert unix(failure["resetAt"]) == reset
  end

  # Upstream #27791 and hal-c2#3188 together: the reset is asked for as the child's turn
  # stops, and its run ends with the answer, or without one once Codex took too long.
  describe "a delegated child whose limit Codex named no reset of" do
    setup %{work: work, tmp_dir: dir} do
      start_supervised!(HalC2.Settings)

      start_supervised!({Registry, keys: :duplicate, name: Delegation.Waits},
        id: Delegation.Waits
      )

      {settings, version} = HalC2.Settings.get()
      on = Map.put(settings, "autoResumeLimitedThreads", true)
      {:ok, _} = HalC2.Settings.put(on, version)
      # Only what a test does ends the wait, never the time it takes.
      World.put_app_env(:codex_reset_answer_ms, 600_000)
      # The app-server reads the variable as it starts and the file as it is asked.
      limits_file(dir, "silence")
      {pid, runtime} = running_turn(work)
      delegated_by("p")
      %{pid: pid, runtime: runtime}
    end

    test "waits for the reset Codex answers with and is reported once, as its resumed run ends",
         %{pid: pid, runtime: runtime, tmp_dir: dir} do
      reset = in_hours(3)
      limits_file(dir, %{"limitId" => "codex", "primary" => used(100, 300, reset)})
      stop_on_limit(pid, runtime)
      waits_for_reset(reset)

      :ok = HalC2.Streams.flush_shell(@tid)
      assert [%{"threadId" => @tid}] = LimitRecovery.sweep((reset + 1) * 1000)

      assert %{"status" => "completed"} = await(&ended_task/0)
      assert [_] = told()
    end

    test "waits for the reset a report names before the answer",
         %{pid: pid, runtime: runtime} do
      stop_on_limit(pid, runtime)
      assert %{} = held(pid)
      reset = in_hours(2)
      windows(pid, runtime, reset)
      waits_for_reset(reset)
    end

    test "keeps waiting for the answer on a report that names no reset",
         %{pid: pid, runtime: runtime} do
      stop_on_limit(pid, runtime)

      notify(pid, runtime, "account/rateLimits/updated", %{
        "rateLimits" => %{"limitId" => "codex", "primary" => used(40, 300, in_hours(2))}
      })

      assert %{} = held(pid)
      assert told() == []
    end

    for {answer, given} <- [
          {"no reset", %{"limitId" => "codex"}},
          {"an error", "error"},
          {"the app-server's end", "exit"}
        ] do
      test "fails its task once when the answer is #{answer}",
           %{pid: pid, runtime: runtime, tmp_dir: dir} do
        limits_file(dir, unquote(Macro.escape(given)))
        stop_on_limit(pid, runtime)
        failed_once()
      end
    end

    test "fails its task once when Codex never answers", %{pid: pid, runtime: runtime} do
      World.put_app_env(:codex_reset_answer_ms, 0)
      stop_on_limit(pid, runtime)
      failed_once()
    end

    test "fails its task once when the store refuses the end of its wait",
         %{pid: pid, runtime: runtime} do
      World.put_app_env(:unrecorded_retry_ms, 20)
      on_exit(fn -> HalC2.Test.Machines.refuse_changes(nil) end)
      stop_on_limit(pid, runtime)
      %{hold: hold} = held(pid)

      HalC2.Test.Machines.refuse_changes(@tid)
      send(pid, {:reset_unanswered, hold})
      assert {:unrecorded, _} = TurnWatch.attempted(runtime.turn.ids.run)
      HalC2.Test.Machines.refuse_changes(nil)

      failed_once()
      assert ended_run?(runtime)
    end

    test "waits at its retry deadline too", %{pid: pid, runtime: runtime} do
      notify(pid, runtime, "error", %{
        "turnId" => runtime.turn.native_turn_id,
        "willRetry" => true,
        "error" => %{
          "message" => "Reconnecting... 1/5",
          "codexErrorInfo" => "usageLimitExceeded"
        }
      })

      %{turn: %{retry_window: %{token: token, timer: timer}}} =
        await_state(pid, &match?(%{turn: %{retry_window: %{}}}, &1))

      # The stop's end is the fake app-server's, and a held run commits nothing.
      :ok = :sys.install(pid, {&relay_end/3, self()})
      Process.cancel_timer(timer)
      send(pid, {:retry_deadline, token})
      assert_receive :turn_completed, 5_000
      assert %{} = held(pid)
      assert told() == []
      reset = in_hours(2)
      windows(pid, runtime, reset)
      waits_for_reset(reset)
    end

    # Its caller was told of the failure already: nobody waits for more of its work.
    test "leaves a reset named after its task failed to the user",
         %{pid: pid, runtime: runtime} do
      stop_on_limit(pid, runtime)
      %{hold: hold} = held(pid)
      run = runtime.turn.ids.run

      # The report is in the runtime's mailbox before the end that releases the session.
      :sys.suspend(pid)
      send(pid, {:reset_unanswered, hold})
      reset = in_hours(2)

      notify(pid, runtime, "account/rateLimits/updated", %{
        "rateLimits" => %{"limitId" => "codex", "primary" => used(100, 300, reset)}
      })

      :sys.resume(pid)
      assert %{"usageLimitResetAt" => at} = await(&reset_known/0)
      assert unix(at) == reset

      assert %{"runId" => ^run, "resetAt" => ^at, "autoResume" => false} =
               thread()["limitRecovery"]

      failed_once()
      :ok = HalC2.Streams.flush_shell(@tid)
      assert LimitRecovery.sweep((reset + 1) * 1000) == []
    end

    test "ends at once on a Stop, and a late answer resumes nothing",
         %{pid: pid, runtime: runtime} do
      stop_on_limit(pid, runtime)
      %{hold: hold} = held(pid)

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "threadId" => @tid,
          "runId" => runtime.turn.ids.run
        })

      assert ended_run?(runtime)
      answer(pid, runtime, hold, in_hours(2))
      assert %{"status" => "failed"} = await(&ended_task/0)
      assert [_] = told()
      refute resumes?()
    end

    test "ends at once on a cancel of its task, and a late answer resumes nothing",
         %{pid: pid, runtime: runtime} do
      stop_on_limit(pid, runtime)
      %{hold: hold} = held(pid)
      assert {:ok, _} = Delegation.cancel("p", "task")
      answer(pid, runtime, hold, in_hours(2))
      assert %{"status" => "cancelled"} = await(&ended_task/0)
      assert ended_run?(runtime)
      refute resumes?()
    end

    test "gives a message steered in a run of its own, and is reported once",
         %{pid: pid, runtime: runtime} do
      stop_on_limit(pid, runtime)
      %{hold: hold} = held(pid)

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "message.dispatch",
          "threadId" => @tid,
          "messageId" => "m2",
          "text" => "hello",
          "attachments" => [],
          "modelSelection" => @selection,
          "dispatchMode" => %{"type" => "steer_active", "targetRunId" => runtime.turn.ids.run}
        })

      await(fn -> ended_run?(runtime) end)
      answer(pid, runtime, hold, in_hours(2))
      refute resumes?()
      # The task ends with the limit or with the message's run, whichever its end saw.
      assert %{} = await(&ended_task/0)
      assert [_] = told()

      assert [%{"status" => "completed"}] =
               await(fn ->
                 for %{"userMessageId" => "m2", "completedAt" => at} = run when at != nil <-
                       StreamState.list(state(), "run"),
                     do: run
               end)
    end

    test "is not put away while it waits", %{pid: pid, runtime: runtime} do
      stop_on_limit(pid, runtime)

      for type <- ["thread.archive", "thread.settle"] do
        assert {:error, _} = Orchestration.dispatch(%{"type" => type, "threadId" => @tid})
      end

      assert %{} = held(pid)
      assert told() == []
    end

    # Continued after the restart, or not where the user turned that off.
    for {continued, status} <- [{true, "completed"}, {false, "interrupted"}] do
      test "ends its task once as #{status} when the MC restarts while it waits",
           %{pid: pid, runtime: runtime} do
        {settings, version} = HalC2.Settings.get()
        settings = Map.put(settings, "continueThreadsAfterServerUpdate", unquote(continued))
        {:ok, _} = HalC2.Settings.put(settings, version)

        stop_on_limit(pid, runtime)
        assert %{} = held(pid)

        # The MC goes with the runtime, so nothing settles the run before the next boot.
        stop_supervised!(TurnWatch)
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, _, _, _}, 5_000
        refute ended_run?(runtime)

        for id <- ["p", @tid], do: :ok = HalC2.Streams.flush_shell(id)
        Recovery.run()
        Recovery.continue()
        assert %{"status" => unquote(status)} = await(&ended_task/0)
        assert [_] = told()
        refute resumes?()
      end
    end
  end

  # Whose end nobody waits for, or whose limit has nothing to ask.
  describe "a run whose limit named no reset ends at once" do
    setup %{tmp_dir: dir} do
      start_supervised!(HalC2.Settings)

      start_supervised!({Registry, keys: :duplicate, name: Delegation.Waits},
        id: Delegation.Waits
      )

      World.put_app_env(:codex_reset_answer_ms, 600_000)
      limits_file(dir, "silence")
      :ok
    end

    test "in a thread nobody delegated", %{work: work} do
      {pid, runtime} = running_turn(work)
      stop_on_limit(pid, runtime)
      ends_at_once(pid, runtime)
    end

    test "in a delegated child whose task is over", %{work: work} do
      {pid, runtime} = running_turn(work)
      delegated_by("p", "completed")
      stop_on_limit(pid, runtime)
      ends_at_once(pid, runtime)
    end

    test "on a sharing limit, which has no reset", %{work: work} do
      {pid, runtime} = running_turn(work)
      delegated_by("p")

      notify(pid, runtime, "error", %{
        "turnId" => runtime.turn.native_turn_id,
        "willRetry" => false,
        "error" => %{
          "message" => "Codex could not continue.",
          "codexErrorInfo" => "other",
          "additionalDetails" => "subscription_sharing_usage_limit_exceeded"
        }
      })

      notify(pid, runtime, "turn/completed", %{
        "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "failed"}
      })

      failed_once()
    end

    # Codex would answer for the home's ChatGPT login.
    test "on an instance with another endpoint", %{work: work} do
      :ets.new(HalC2.ProviderUsageLimits, [:named_table])
      limits = %{"windows" => [], "unavailable" => %{"reason" => "unsupported"}}
      :ets.insert(HalC2.ProviderUsageLimits, {"codex", limits})

      {pid, runtime} = running_turn(work)
      delegated_by("p")
      stop_on_limit(pid, runtime)
      ends_at_once(pid, runtime)
    end

    test "with the reset Codex already named", %{work: work} do
      {pid, runtime} = running_turn(work)
      delegated_by("p")
      windows(pid, runtime, in_hours(2))
      stop_on_limit(pid, runtime)
      ends_at_once(pid, runtime)
    end

    test "as its app-server is gone", %{work: work} do
      {pid, runtime} = running_turn(work)
      delegated_by("p")

      notify(pid, runtime, "error", %{
        "turnId" => runtime.turn.native_turn_id,
        "willRetry" => false,
        "error" => %{
          "message" => "You've hit your usage limit.",
          "codexErrorInfo" => "usageLimitExceeded"
        }
      })

      send(pid, {:EXIT, runtime.conn, :normal})
      failed_once()
    end
  end

  # The runtime is asked right after the turn's end, with no other message to end the run.
  defp ends_at_once(pid, runtime) do
    assert %{turn: nil} = :sys.get_state(pid)
    assert ended_run?(runtime)
  end

  # A `:sys` hook that tells `test` of each turn Codex reports ended.
  defp relay_end(
         test,
         {:in, {:json_rpc, _, {:notification, "turn/completed", _}}},
         _process
       ) do
    send(test, :turn_completed)
    test
  end

  defp relay_end(test, _event, _process), do: test

  # The hold of a run whose turn stopped, once the runtime took everything sent to it.
  defp held(pid) do
    GenServer.call(pid, :settle)
    :sys.get_state(pid).reset_hold
  end

  # Codex's answer to the read `hold` waited for, as the connection passes it on.
  defp answer(pid, runtime, hold, reset) do
    windows = %{"rateLimits" => %{"limitId" => "codex", "primary" => used(100, 300, reset)}}
    send(pid, {:json_rpc, runtime.conn, {:reply, {:limits_read, hold}, {:ok, windows}}})
    GenServer.call(pid, :settle)
  catch
    # The task's end released the session.
    :exit, _ -> :ok
  end

  defp waits_for_reset(reset) do
    # The run's end is decided once: the child is armed, or its caller is told.
    await(fn -> thread()["limitRecovery"] || told() != [] end)
    assert {:ok, status} = Delegation.task_status("p", "task")
    assert %{"status" => "running", "workState" => "waiting_for_usage_limit"} = status
    assert unix(status["resumesAt"]) == reset
    assert told() == []
  end

  defp failed_once do
    assert %{"status" => "failed"} = await(&ended_task/0)
    assert [_] = told()
    refute resumes?()
  end

  defp ended_task do
    task = StreamState.get(HalC2.Streams.state("p"), "subagent")["task"]
    if task["status"] != "running" and task["completedAt"], do: task
  end

  defp ended_run?(runtime),
    do: StreamState.get(state(), "run")[runtime.turn.ids.run]["completedAt"] != nil

  defp resumes?, do: thread()["limitRecovery"]["autoResume"] == true

  # Caller "p", its turn running, has a task whose child is the test's thread.
  defp delegated_by(caller, status \\ "running") do
    :ok = HalC2.Streams.subscribe(caller, self(), nil)
    at = Entities.now()
    task = %{"id" => "task", "status" => status}

    {:ok, _} =
      HalC2.Streams.commit(caller, :thread, [
        {"thread", caller,
         %{
           "s" => %{
             "id" => caller,
             "title" => caller,
             "runtimeMode" => "full-access",
             "interactionMode" => "default",
             "createdAt" => at,
             "updatedAt" => at
           }
         }},
        {"run", "caller-run",
         %{
           "s" => %{
             "id" => "caller-run",
             "ordinal" => 1,
             "status" => "running",
             "requestedAt" => at
           }
         }},
        {"subagent", "task",
         %{
           "s" =>
             Map.merge(task, %{
               "origin" => "app_owned",
               "childThreadId" => @tid,
               "completionWake" => "always",
               "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
               "runId" => "caller-run",
               "startedAt" => at
             })
         }},
        {"node", "task", %{"s" => Map.put(task, "kind", "subagent")}},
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

    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => caller}

    {:ok, _} =
      HalC2.Streams.commit(@tid, :thread, [{"thread", @tid, %{"s" => %{"lineage" => lineage}}}])

    # Arming reads whether the caller was put away from its sidebar row.
    :ok = HalC2.Streams.flush_shell(caller)
  end

  # The results the caller was told, in order.
  defp told do
    for {"message:delegate-result:" <> _, message} <-
          StreamState.get(HalC2.Streams.state("p"), "message"),
        do: message["text"]
  end

  # Sends this test each failure the thread's commits write from here on.
  defp relay_commits do
    test = self()

    relay =
      start_supervised!(
        {Task,
         fn ->
           :ok = HalC2.Streams.subscribe(@tid, self(), nil)
           send(test, {:relaying, self()})
           relay(test)
         end}
      )

    assert_receive {:relaying, ^relay}, 5_000
    relay
  end

  defp relay(test) do
    receive do
      {:hal_c2_stream, @tid, {:events, events}} ->
        for %{kind: "turn-item", patch: %{"s" => %{"failure" => %{} = failure}}} <- events,
            do: send(test, {:committed, self(), failure})

      _ ->
        :ok
    end

    relay(test)
  end

  defp used(percent, minutes, reset),
    do: %{"usedPercent" => percent, "windowDurationMins" => minutes, "resetsAt" => reset}

  # What the fake Codex answers `account/rateLimits/read` with.
  defp limits_file(dir, snapshot) do
    path = Path.join(dir, "limits.json")
    File.write!(path, JSON.encode!(snapshot))
    World.put_env("FAKE_CODEX_LIMITS_FILE", path)
  end

  defp stop_on_limit(pid, runtime) do
    notify(pid, runtime, "error", %{
      "turnId" => runtime.turn.native_turn_id,
      "willRetry" => false,
      "error" => %{
        "message" => "You've hit your usage limit.",
        "codexErrorInfo" => "usageLimitExceeded"
      }
    })

    notify(pid, runtime, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "failed"}
    })
  end

  defp complete(pid, runtime) do
    notify(pid, runtime, "turn/completed", %{
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    await_state(pid, &match?(%{turn: nil}, &1))
    GenServer.call(pid, :settle)
  end

  defp reset_known do
    error = thread_error()
    if error["usageLimitResetAt"], do: error
  end

  defp running_turn(work) do
    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Late reset",
        "modelSelection" => @selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m1",
        "text" => "wait for it",
        "attachments" => [],
        "modelSelection" => @selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, @tid) end)
    {pid, await_state(pid, &match?(%{turn: %{native_turn_id: id}} when is_binary(id), &1))}
  end

  # Codex reports a used-up weekly window resetting at `reset` (unix seconds).
  defp windows(pid, runtime, reset) do
    notify(pid, runtime, "account/rateLimits/updated", %{
      "rateLimits" => %{
        "limitId" => "codex",
        "primary" => %{"usedPercent" => 40, "windowDurationMins" => 300},
        "secondary" => %{
          "usedPercent" => 100,
          "windowDurationMins" => 10_080,
          "resetsAt" => reset
        }
      }
    })

    GenServer.call(pid, :settle)
  end

  # As the app-server would send it.
  defp notify(pid, runtime, method, params) do
    params = Map.put_new(params, "threadId", runtime.native_thread_id)
    send(pid, {:json_rpc, runtime.conn, {:notification, method, params}})
  end

  defp in_hours(hours), do: DateTime.utc_now() |> DateTime.add(hours * 3600) |> DateTime.to_unix()

  defp unix(iso) do
    {:ok, at, _} = DateTime.from_iso8601(iso)
    DateTime.to_unix(at)
  end

  # The thread's shell, as `LimitRecovery` decides on it.
  defp shell, do: HalC2.Projection.Shell.thread_shell(state())

  # The shell's error fields with the latest run's failure (`class`, `resetAt`).
  defp thread_error do
    state = state()
    shell = HalC2.Projection.Shell.thread_shell(state)
    run = StreamState.get(state, "run")[shell["latestRunId"]]

    failure =
      HalC2.Projection.ThreadError.latest_root_provider_failure(
        run,
        StreamState.list(state, "turn-item")
      )

    Map.merge(failure || %{}, Map.take(shell, ["usageLimitResetAt", "lastErrorClass"]))
  end

  defp thread, do: StreamState.get(state(), "thread")[@tid]

  defp state, do: @tid |> HalC2.Streams.ensure() |> HalC2.Streams.Server.state()

  # Wakes on the commits of the thread, and of the caller that delegated it.
  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    case fun.() do
      result when result in [nil, false, []] ->
        receive do
          {:hal_c2_stream, _, _} -> await(fun, deadline)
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
