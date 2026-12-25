defmodule HalC2.CodexLateResetTest do
  # hal-c2#2964: a Codex turn that stopped on a usage limit before Codex named its reset
  # learns it from the windows Codex reports afterwards (`HalC2.Codex.ThreadRuntime`'s
  # `learn_reset/2`). One stopped at its retry deadline (`TurnWriter.retry_deadline/2`)
  # never did: the late reading looked at the turn's own failure, not the retry's it
  # ended with, so the thread kept no reset and could not resume on its own.
  # `prop/hal_c2/codex_plan_limits_prop_test.exs` holds the model.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{LimitRecovery, TurnWatch}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @tid "thread-late-reset"
  @selection %{"instanceId" => "codex", "model" => "gpt-5.4"}

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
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

  # Wakes on the thread's own commits.
  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    case fun.() do
      result when result in [nil, false, []] ->
        receive do
          {:hal_c2_stream, @tid, _} -> await(fun, deadline)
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
