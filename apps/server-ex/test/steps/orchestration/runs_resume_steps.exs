defmodule HalC2.Steps.Orchestration.RunsResume do
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @request "Draft the release notes"

  # --- a turn start the store cannot record (Upstream #14424, #36635) ---------------

  # The first try at starting the turn waits for the test (`hold_start/2`): it queues
  # "Next" behind it and closes the store to the thread, then lets every try run.
  step "the MC exhausted its attempts to start a turn while storage was unavailable",
       context do
    context = context |> World.providers() |> Map.put(:thread, "t1")
    id = World.thread_id(context, "t1")
    World.put_app_env(:effect_retry_ms, 1)
    World.put_app_env(:unrecorded_retry_ms, 20)
    ExUnit.Callbacks.on_exit(fn -> HalC2.Test.Machines.refuse_changes(nil) end)
    gate = hold_start(id, [1])

    first = Task.async(fn -> World.dispatch_message(context, "t1", "Hi").reply end)
    try_ = await_try(gate)

    context = World.dispatch_message(context, "t1", "Next")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    assert ["starting", "queued"] = context |> runs() |> Enum.map(& &1["status"])

    HalC2.Test.Machines.refuse_changes(id)
    send(try_, :go)
    Task.await(first, 10_000)

    # Every try failed and none could say so: the run's end waits for the store.
    [run, _] = runs(context)
    assert {:unrecorded, _} = HalC2.Orchestration.TurnWatch.attempted(run["id"])
    assert run["status"] == "starting"
    Map.put(context, :starting, run["id"])
  end

  step "storage recovers", context do
    HalC2.Test.Machines.refuse_changes(nil)
    context
  end

  step "the thread shows {string} once", %{args: [title]} = context do
    World.await_state(context, "t1", fn state ->
      StreamState.get(state, "run")[context.starting]["status"] == "failed"
    end)

    items = World.entities(context, "t1", "turn-item")
    errors = Enum.filter(items, &(&1["type"] == "error" and &1["title"] == title))

    assert [%{"runId" => run}] = errors,
           "#{inspect(runs(context))}\n#{inspect(Enum.map(items, &Map.take(&1, ~w(kind title failure runId))))}"

    assert run == context.starting
    context
  end

  step "the next queued message can run", context do
    World.await_runs(context, "t1", ["failed", "completed"])
    context
  end

  # The provider cannot open its session, and the store refuses the thread's writes
  # until the lock clears: the first try's failure goes unrecorded, and the next try
  # waits for the test (`hold_start/2`).
  step "a database lock prevented recording the outcome of a failed turn start", context do
    context = context |> World.providers() |> Map.put(:thread, "t1")
    id = World.thread_id(context, "t1")
    World.put_app_env(:effect_retry_ms, 1)
    ExUnit.Callbacks.on_exit(fn -> HalC2.Test.Machines.refuse_changes(nil) end)
    sessions = HalC2.Plugins.sessions("codex")
    limit = :sys.get_state(sessions).max_children
    :sys.replace_state(sessions, &%{&1 | max_children: 0})

    # The app may be gone by the time the test exits.
    ExUnit.Callbacks.on_exit(fn ->
      if GenServer.whereis(sessions),
        do: :sys.replace_state(sessions, &%{&1 | max_children: limit})
    end)

    gate = hold_start(id, [1, 2])
    first = Task.async(fn -> World.dispatch_message(context, "t1", "Hi").reply end)
    # The store closes once the run is decided, before its start is tried.
    try_ = await_try(gate, fn -> HalC2.Test.Machines.refuse_changes(id) end)
    send(try_, :go)
    try_ = await_try(gate)

    assert [%{"status" => "starting"}] = runs(context)
    context |> Map.put(:dispatch, first) |> Map.put(:next_try, try_)
  end

  step "the lock clears", context do
    HalC2.Test.Machines.refuse_changes(nil)
    send(context.next_try, :go)
    Task.await(context.dispatch, 10_000)
    context
  end

  step "the MC can retry or report failure and the thread leaves {string}",
       %{args: [status]} = context do
    run = World.await_latest_run(context, "t1", "failed")
    refute run["status"] == status
    context
  end

  # --- Resume on a stopped run (Upstream #36526) --------------------------------------

  # A turn the provider took (its provider turn began), then stopped. Grok's: Claude, Codex
  # and OpenCode 1 go on with theirs (`HalC2.Orchestration.Entities.resumes?/2`).
  step "a stopped thread has no unsent request and its provider lacks native resume", context do
    # The scripted agent, not the plain fake this feature's MC gives Grok.
    commands = Application.get_env(:hal_c2, :acp_commands, %{})
    World.put_app_env(:acp_commands, Map.delete(commands, "grok"))
    turns = [%{"match" => @request, "steps" => [%{"waitCancel" => true}]}]

    context =
      context
      |> HalC2.Test.FakeAcp.install("grok", %{"turns" => turns}, enabled: true)
      |> World.dispatch_message("t1", @request, %{
        "modelSelection" => %{"instanceId" => "grok", "model" => "fake/one"}
      })

    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_runs(context, "t1", ["running"])
    context = stop(context)
    assert [%{"status" => "interrupted"}] = World.entities(context, "t1", "run")
    assert [_] = World.entities(context, "t1", "provider-turn")
    context
  end

  # The start waits (`hold_start/2`) while the user stops the run: no provider turn began.
  step "a provider never accepted the request before the user stopped the turn", context do
    context = context |> World.providers() |> Map.put(:thread, "t1")
    gate = hold_start(World.thread_id(context, "t1"), [1])
    first = Task.async(fn -> World.dispatch_message(context, "t1", @request).reply end)
    try_ = await_try(gate)
    context = stop(context)
    send(try_, :go)
    Task.await(first, 10_000)
    World.put_app_env(:effects_hook, nil)

    assert [%{"status" => "interrupted"}] = World.entities(context, "t1", "run")
    assert [] = World.entities(context, "t1", "provider-turn")
    context
  end

  step "the user chooses Resume", context do
    [run] = World.entities(context, "t1", "run")
    before = %{messages: messages(context), runs: [run]}

    context
    |> Map.put(:before_resume, before)
    |> World.dispatch_message("t1", "", %{"manualContinuationOfRunId" => run["id"]})
  end

  step "the user sees why resume is unavailable and no message is added", context do
    assert {:error, message, _} = context.reply

    assert message ==
             "This provider cannot resume without a new message. Send a message to continue."

    assert messages(context) == context.before_resume.messages
    assert World.entities(context, "t1", "run") == context.before_resume.runs
    context
  end

  step "the composer retains the original request and the provider receives it", context do
    assert {:ok, _} = context.reply, "Resume failed: #{inspect(context.reply)}"
    World.await_runs(context, "t1", ["interrupted", "completed"])

    # The thread shows it resumed, not a new message from the user, and the
    # provider got the request it never took.
    [resumed] = messages(context) -- context.before_resume.messages
    assert resumed["text"] == @request
    [stopped] = context.before_resume.runs
    assert resumed["resumedRunId"] == stopped["id"]

    assert Enum.any?(
             World.entities(context, "t1", "turn-item"),
             &(&1["type"] == "notification" and &1["summary"] == "Resumed thread")
           )

    assert [%{"input" => [%{"text" => text} | _]}] = World.codex_requests(context, "turn/start")
    assert text =~ @request
    context
  end

  # --- a steer restarting a turn (Upstream #31640) -------------------------------------

  step "a run started five minutes ago", context do
    context = World.running_turn(context, "t1")
    started = World.iso_from_now(-5 * 60_000)

    World.put_entity(context, "t1", "run", context.running, %{"s" => %{"startedAt" => started}})
    Map.put(context, :started, started)
  end

  step "a steer starts a replacement attempt", context do
    context =
      World.dispatch_message(context, "t1", "Check the tests too", %{
        "deliveryIntent" => "restart"
      })

    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"

    World.await_state(context, "t1", fn state ->
      Enum.any?(
        StreamState.list(state, "run"),
        &(&1["id"] != context.running and &1["startedAt"] != nil)
      )
    end)

    context
  end

  step "every client counts those five minutes in the run's elapsed time", context do
    replacement =
      context
      |> World.entities("t1", "run")
      |> Enum.find(&(&1["id"] != context.running))

    steered = Enum.find(World.entities(context, "t1", "run"), &(&1["id"] == context.running))
    assert steered["steeredByRunId"] == replacement["id"]
    # Clients count a run's time from its `startedAt` (`latestRunStartedAt` on its row).
    assert replacement["startedAt"] == context.started
    assert World.latest_run(context, "t1")["startedAt"] == context.started
    context
  end

  # --- helpers ------------------------------------------------------------------------

  defp messages(context),
    do: context |> World.entities("t1", "message") |> Enum.filter(&(&1["role"] == "user"))

  defp stop(context) do
    context =
      World.command(context, %{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "t1")
      })

    assert {:ok, _} = context.reply, "stop failed: #{inspect(context.reply)}"
    World.await_runs(context, "t1", ["interrupted"])
    context
  end

  defp runs(context),
    do: context |> World.entities("t1", "run") |> Enum.sort_by(& &1["ordinal"])

  # The tries numbered in `holds` at starting a turn of `thread_id` wait for the test:
  # each says it is there (`await_try/2`) and goes on when told `:go`.
  defp hold_start(thread_id, holds) do
    gate = %{test: self(), tries: :counters.new(1, []), holds: holds}
    World.put_app_env(:effects_hook, {__MODULE__, :held_start, [gate, thread_id]})
    gate
  end

  def held_start(gate, id, :execute, %{"type" => "provider-turn.start", "threadId" => id}) do
    :counters.add(gate.tries, 1, 1)

    if :counters.get(gate.tries, 1) in gate.holds do
      send(gate.test, {:start_try, self()})

      receive do
        :go -> :ok
      after
        10_000 -> raise "the test never let the start go on"
      end
    end

    :ok
  end

  def held_start(_gate, _id, _stage, _record), do: :ok

  defp await_try(_gate, before \\ fn -> :ok end) do
    receive do
      {:start_try, pid} ->
        before.()
        pid
    after
      10_000 -> flunk("the turn's start was never tried")
    end
  end
end
