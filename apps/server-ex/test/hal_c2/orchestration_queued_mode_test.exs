defmodule HalC2.OrchestrationQueuedModeTest do
  # A message runs in the interaction mode it was sent in, whatever the thread's became
  # while it waited and however it came up from the queue (hal-c2#4315).
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{LimitRecovery, Recovery}

  @moduletag :tmp_dir
  @moduletag timeout: 20_000
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :home, dir)
    log = Path.join(dir, "codex.log")
    reject = Path.join(dir, "reject-steer")

    Application.put_env(:hal_c2, :codex_command, [
      "env",
      "FAKE_CODEX_LOG=#{log}",
      "FAKE_CODEX_REJECT_STEER=#{reject}",
      "python3",
      "-u",
      @fake_codex
    ])

    on_exit(fn -> Application.delete_env(:hal_c2, :codex_command) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(id, self(), nil)

    ok(%{
      "type" => "thread.create",
      "threadId" => id,
      "projectId" => "project-1",
      "title" => "Modes",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => "full-access",
      "interactionMode" => "default",
      "worktreePath" => work
    })

    %{id: id, log: log, reject: reject}
  end

  # A turn runs "m1" and "m2" waits, sent to plan; then the user goes on in Build.
  defp plan_waits(%{id: id}) do
    send_message(id, "m1")
    await(id, ["running"])
    send_message(id, "m2", %{"interactionMode" => "plan"})
    await(id, ["running", "queued"])
  end

  test "a waiting message keeps its mode, and leaves the thread's to the user", context do
    %{id: id} = context
    mode(id, "plan")
    send_message(id, "m1", %{"interactionMode" => "plan"})
    await(id, ["running"])
    send_message(id, "m2", %{"interactionMode" => "plan"})
    mode(id, "default")
    send_message(id, "m3", %{"interactionMode" => "default"})
    mode(id, "plan")
    mode(id, "default")
    stop(id)
    ok(%{"type" => "queue.resume", "threadId" => id})
    await(id, ["interrupted", "running", "queued"])
    stop(id)
    ok(%{"type" => "queue.resume", "threadId" => id})
    await(id, ["interrupted", "interrupted", "running"])

    assert told(context) == [{"m1", "plan"}, {"m2", "plan"}, {"m3", "default"}]
    assert modes(id) == ["plan", "plan", "default"]
    assert thread(id)["interactionMode"] == "default"
  end

  test "one that names no mode follows the thread's, as an older client's does", context do
    %{id: id} = context
    send_message(id, "m1")
    await(id, ["running"])
    send_message(id, "m2")
    mode(id, "plan")
    stop(id)
    ok(%{"type" => "queue.resume", "threadId" => id})
    await(id, ["interrupted", "running"])

    assert told(context) == [{"m1", "default"}, {"m2", "plan"}]
    assert modes(id) == ["default", "plan"]
  end

  test "a turn whose message named no mode keeps the one it began in", context do
    %{id: id} = context
    mode(id, "plan")
    send_message(id, "m1")
    await(id, ["running"])
    send_message(id, "m2")
    assert modes(id) == ["plan", nil]

    # The user goes on in Build; the agent still plans, and what continues it does too.
    mode(id, "default")
    assert %{"interactionMode" => "plan"} = HalC2.Mcp.Tools.in_turn(thread(id))
    stop(id)
    ok(%{"type" => "queued-run.cancel", "threadId" => id, "runId" => run(id, "m2")})
    send_message(id, "m3", %{"resumedRunId" => run(id, "m1")})
    await(id, ["interrupted", "cancelled", "running"])
    assert told(context) == [{"m1", "plan"}, {"m3", "plan"}]
  end

  test "a mode picked after a turn that named none ended goes for what continues it", context do
    %{id: id} = context
    mode(id, "plan")
    send_message(id, "m1")
    await(id, ["running"])
    stop(id)
    mode(id, "default")
    assert %{"interactionMode" => "default"} = HalC2.Mcp.Tools.in_turn(thread(id))
    send_message(id, "m2", %{"resumedRunId" => run(id, "m1")})
    await(id, ["interrupted", "running"])
    assert told(context) == [{"m1", "plan"}, {"m2", "default"}]
  end

  test "queued again as never sent, it follows the thread unless its message named one",
       context do
    %{id: id} = context

    for {message, named, expected} <- [
          {"m1", %{}, "plan"},
          {"m2", %{"interactionMode" => "default"}, "default"}
        ] do
      mode(id, "default")
      send_message(id, message, named)
      %{"id" => run} = Enum.find(runs(id), &(&1["status"] == "running"))
      unsent(id, run)
      restart(id)
      mode(id, "plan")
      ok(%{"type" => "queue.resume", "threadId" => id})
      assert %{"status" => "running"} = StreamState.get(state(id), "run")[run]
      assert List.last(modes(id)) == expected
      assert {^message, ^expected} = List.last(told(context))
      stop(id)
    end
  end

  test "an access mode set while it waits still applies to it", context do
    %{id: id, log: log} = context
    plan_waits(context)

    ok(%{
      "type" => "thread.runtime-mode.set",
      "threadId" => id,
      "runtimeMode" => "approval-required"
    })

    stop(id)
    ok(%{"type" => "queue.resume", "threadId" => id})
    await(id, ["interrupted", "running"])

    assert [%{"approvalPolicy" => "never"}, %{"approvalPolicy" => policy}] = starts(log)
    assert policy != "never"
    assert {"m2", "plan"} in told(context)
  end

  test "an edit and a move in the queue leave it", context do
    %{id: id} = context
    plan_waits(context)
    send_message(id, "m3", %{"interactionMode" => "default"})

    ok(%{
      "type" => "queued-run.edit",
      "threadId" => id,
      "runId" => run(id, "m2"),
      "text" => "wait again m2"
    })

    ok(%{
      "type" => "queued-run.reorder",
      "threadId" => id,
      "runId" => run(id, "m3"),
      "beforeRunId" => run(id, "m2")
    })

    stop(id)
    ok(%{"type" => "queue.resume", "threadId" => id})
    await(id, ["interrupted", "running", "queued"])
    stop(id)
    ok(%{"type" => "queue.resume", "threadId" => id})
    await(id, ["interrupted", "interrupted", "running"])
    assert told(context) == [{"m1", "default"}, {"m3", "default"}, {"m2", "plan"}]
  end

  test "sent now, it joins the running turn in that turn's mode", context do
    %{id: id, log: log} = context
    plan_waits(context)

    send_now(id, "m2")

    await(id, ["completed", "cancelled"])
    assert told(context) == [{"m1", "default"}]
    assert "turn/steer" in Enum.map(logged(log), & &1["method"])
  end

  test "sent now to a turn that refuses it, it runs next in its own mode", context do
    %{id: id, reject: reject} = context
    plan_waits(context)
    File.write!(reject, "")

    send_now(id, "m2")

    await(id, ["interrupted", "running"])
    assert told(context) == [{"m1", "default"}, {"m2", "plan"}]
  end

  test "meant as a steer and queued instead, it keeps its mode", context do
    %{id: id, reject: reject} = context
    send_message(id, "m1")
    await(id, ["running"])
    File.write!(reject, "")

    send_message(id, "m2", %{
      "interactionMode" => "plan",
      "dispatchMode" => %{"type" => "start_immediately"},
      "deliveryIntent" => "auto"
    })

    await(id, ["running", "queued"])
    stop(id)
    ok(%{"type" => "queue.resume", "threadId" => id})
    await(id, ["interrupted", "running"])
    assert told(context) == [{"m1", "default"}, {"m2", "plan"}]
  end

  test "a restart runs in the mode of its message", context do
    %{id: id} = context
    send_message(id, "m1")
    await(id, ["running"])

    send_message(id, "m2", %{
      "interactionMode" => "plan",
      "dispatchMode" => %{"type" => "start_immediately"},
      "deliveryIntent" => "restart"
    })

    await(id, ["interrupted", "running"])
    assert told(context) == [{"m1", "default"}, {"m2", "plan"}]
  end

  test "held through a restart of the MC, it runs in its mode once resumed", context do
    %{id: id} = context
    plan_waits(context)
    restart(id)
    await(id, ["interrupted", "queued"])
    ok(%{"type" => "queue.resume", "threadId" => id})
    await(id, ["interrupted", "running"])
    assert told(context) == [{"m1", "default"}, {"m2", "plan"}]
  end

  test "held behind a usage limit, it runs in its mode at the reset", context do
    %{id: id} = context
    plan_waits(context)
    restart(id)
    limit(id, %{})
    await(id, ["interrupted", "failed", "queued"])
    recover(id)
    sweep(id)
    await(id, ["interrupted", "failed", "running"])
    assert told(context) == [{"m1", "default"}, {"limited", "default"}, {"m2", "plan"}]
  end

  test "a limited turn goes on at the reset in the mode its message named", context do
    %{id: id} = context
    limit(id, %{"interactionMode" => "plan"})
    await(id, ["failed"])
    recover(id)
    sweep(id)
    await(id, ["failed", "completed"])
    assert ["plan", "plan"] = Enum.map(starts(context.log), & &1["collaborationMode"]["mode"])
  end

  test "a mode picked after a turn stopped is the one it goes on in", context do
    %{id: id} = context
    mode(id, "plan")
    limit(id, %{"interactionMode" => "plan"})
    await(id, ["failed"])
    mode(id, "default")
    recover(id)
    sweep(id)
    await(id, ["failed", "completed"])
    assert ["plan", "default"] = Enum.map(starts(context.log), & &1["collaborationMode"]["mode"])
  end

  test "a user's Resume goes on in the stopped turn's mode, unless it names one", context do
    %{id: id} = context
    send_message(id, "m1", %{"interactionMode" => "plan"})
    await(id, ["running"])
    stop(id)

    send_message(id, "m2", %{"text" => "wait m2", "resumedRunId" => run(id, "m1")})
    await(id, ["interrupted", "running"])
    stop(id)

    send_message(id, "m3", %{"resumedRunId" => run(id, "m2"), "interactionMode" => "default"})
    await(id, ["interrupted", "interrupted", "running"])
    assert modes(id) == ["plan", "plan", "default"]
    assert told(context) == [{"m1", "plan"}, {"m2", "plan"}, {"m3", "default"}]
  end

  test "a fork's copy of it is cancelled, and it still runs in its mode here", context do
    %{id: id} = context
    send_message(id, "m1", %{"text" => "say m1"})
    await(id, ["completed"])
    send_message(id, "m2")
    await(id, ["completed", "running"])
    send_message(id, "m3", %{"interactionMode" => "plan"})
    await(id, ["completed", "running", "queued"])

    ok(%{
      "type" => "thread.fork",
      "commandId" => "fork-#{id}",
      "createdBy" => "user",
      "creationSource" => "web",
      "sourceThreadId" => id,
      "targetThreadId" => "fork-#{id}",
      "title" => "Fork",
      "sourcePoint" => %{"type" => "run", "threadId" => id, "runId" => run(id, "m1")}
    })

    refute Enum.any?(runs("fork-#{id}"), &(&1["status"] == "queued"))
    stop(id)
    ok(%{"type" => "queue.resume", "threadId" => id})
    await(id, ["completed", "interrupted", "running"])
    assert {"m3", "plan"} in told(context)
  end

  test "a mode no client knows is refused, and nothing is stored", %{id: id} do
    assert {:error, "\"yolo\" is not an interaction mode."} =
             Orchestration.dispatch(message(id, "m1", %{"interactionMode" => "yolo"}))

    assert runs(id) == []
  end

  test "a message sent against an older view of the thread is not stale for its mode", context do
    %{id: id} = context
    mode(id, "plan")
    assert %{"selectionRevision" => 1} = thread(id)

    # The TUI names the model a message that waited was sent on, which did not move.
    send_message(id, "m1", %{
      "interactionMode" => "default",
      "modelSelection" => thread(id)["modelSelection"],
      "selectionBase" => 0
    })

    await(id, ["running"])
    assert told(context) == [{"m1", "default"}]
    assert thread(id)["interactionMode"] == "plan"
  end

  test "a launch's first message runs in the mode the launch named", context do
    %{id: id, log: log} = context
    launched = "launched-#{id}"
    :ok = HalC2.Streams.subscribe(launched, self(), nil)

    {:ok, _} =
      Orchestration.launch_thread(%{
        "threadId" => launched,
        "projectId" => "project-1",
        "title" => "Launched",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "plan",
        "workspaceStrategy" => %{"type" => "root"},
        "initialMessage" => %{"messageId" => "first", "text" => "wait first", "attachments" => []}
      })

    await(launched, ["running"])
    assert modes(launched) == ["plan"]
    assert [%{"collaborationMode" => %{"mode" => "plan"}}] = starts(log)
  end

  # --- helpers ----------------------------------------------------------------------

  defp ok(command), do: assert({:ok, _} = Orchestration.dispatch(command))

  defp send_message(id, message, extra \\ %{}), do: ok(message(id, message, extra))

  defp message(id, message, extra) do
    Map.merge(
      %{
        "type" => "message.dispatch",
        "threadId" => id,
        "messageId" => message,
        "text" => "wait #{message}",
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      },
      extra
    )
  end

  # A message that stops on its agent's usage limit, sent ahead of what is held.
  defp limit(id, extra) do
    send_message(
      id,
      "limited",
      Map.merge(
        %{"text" => "usage limit limited", "dispatchMode" => %{"type" => "start_immediately"}},
        extra
      )
    )
  end

  defp recover(id) do
    shell = HalC2.Projection.Shell.thread_shell(state(id))

    ok(%{
      "type" => "thread.metadata.update",
      "threadId" => id,
      "limitRecovery" => %{
        "runId" => shell["latestRunId"],
        "resetAt" => shell["usageLimitResetAt"],
        "autoResume" => true
      }
    })
  end

  # The recovery sweep a week on, past every reset the fake reports.
  defp sweep(id) do
    HalC2.Streams.flush_shell(id)
    LimitRecovery.sweep(System.system_time(:millisecond) + 7 * 86_400_000)
  end

  defp mode(id, mode),
    do:
      ok(%{"type" => "thread.interaction-mode.set", "threadId" => id, "interactionMode" => mode})

  defp stop(id) do
    %{"id" => run} = Enum.find(runs(id), &(&1["status"] == "running"))
    ok(%{"type" => "run.interrupt", "threadId" => id, "runId" => run})
    await_run(id, run)
  end

  defp send_now(id, message) do
    ok(%{
      "type" => "queued-message.promote-to-steer",
      "threadId" => id,
      "queuedRunId" => run(id, message),
      "targetRunId" => Enum.find(runs(id), &(&1["status"] == "running"))["id"]
    })
  end

  defp await_run(id, run) do
    if StreamState.get(state(id), "run")[run]["status"] == "running" do
      receive(do: ({:hal_c2_stream, ^id, _} -> await_run(id, run)))
    end
  end

  # What a restart does to one thread: its provider process goes with the MC, and boot
  # recovery ends what ran and holds the queue.
  defp restart(id) do
    for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, id),
        do: :ok = DynamicSupervisor.terminate_child(HalC2.Codex.Supervisor, pid)

    Recovery.settle(id)
  end

  # As a stop of the MC leaves a run whose message the provider never took.
  defp unsent(id, run) do
    attempt = StreamState.get(state(id), "run")[run]["activeAttemptId"]

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"run", run, %{"s" => %{"status" => "starting", "startedAt" => nil}}},
        {"run-attempt", attempt, %{"s" => %{"status" => "pending", "providerTurnId" => nil}}}
      ])
  end

  defp state(id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
  defp thread(id), do: StreamState.get(state(id), "thread")[id]
  defp runs(id), do: id |> state() |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
  defp run(id, message), do: Enum.find(runs(id), &(&1["userMessageId"] == message))["id"]
  defp modes(id), do: Enum.map(runs(id), & &1["interactionMode"])

  # Waits until the thread's runs, in order, have these statuses.
  defp await(id, statuses) do
    if Enum.map(runs(id), & &1["status"]) != statuses do
      receive(do: ({:hal_c2_stream, ^id, _} -> await(id, statuses)))
    end
  end

  defp logged(log), do: log |> File.stream!() |> Enum.map(&JSON.decode!/1)
  defp starts(log), do: for(%{"method" => "turn/start"} = line <- logged(log), do: line["params"])

  # The message each turn Codex was asked to start was for, and the mode it was told.
  defp told(%{log: log}) do
    for start <- starts(log) do
      [_, message] = Regex.run(~r/(\w+)\z/, hd(start["input"])["text"])
      {message, start["collaborationMode"]["mode"]}
    end
  end
end
