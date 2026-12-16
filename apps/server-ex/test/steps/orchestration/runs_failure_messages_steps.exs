defmodule HalC2.Steps.Orchestration.RunsFailureMessages do
  @moduledoc """
  What a failed run tells the user (`HalC2.Orchestration.UserFacingErrors.turn_failure/1`):
  each cause is set going against the fake Codex or Claude, the way it happens.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Orchestration.Runs
  alias HalC2.Test.Mc.World

  @internal "prepare blew up: secret internals"

  # --- refusals the MC knows ---------------------------------------------------------

  step "the provider refuses to start the turn of {string} because an attached file could not be read",
       %{args: [thread]} = context do
    context = context |> World.providers() |> Map.put(:thread, thread)

    # An image whose upload is gone by the time its turn starts.
    image = %{
      "type" => "image",
      "id" => "shot-gone",
      "name" => "shot.png",
      "mimeType" => "image/png",
      "sizeBytes" => 4
    }

    context = World.dispatch_message(context, thread, "Look", %{"attachments" => [image]})
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    context
  end

  step "the provider refuses to start the turn of {string} because it is still running the previous turn",
       %{args: [thread]} = context do
    context =
      context
      |> World.running_turn(thread)
      |> Runs.unstoppable()
      |> Runs.refuse(1)
      |> Runs.deliver(:item)
      |> Runs.await_unrecorded_end()

    context = World.dispatch_message(context, thread, "Next")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_runs(context, thread, ["failed", "failed"])
    context
  end

  step "the provider's own details are not shown as the message", context do
    run = World.latest_run(context, context.thread)
    refute run["failure"] =~ "could not start:"
    refute run["failure"] =~ "%{"
    context
  end

  # --- failed turns ------------------------------------------------------------------

  step "a turn of {string} fails because the provider's session could not be opened",
       %{args: [thread]} = context do
    context = context |> World.providers() |> Map.put(:current, thread)
    sessions = HalC2.Plugins.sessions("codex")
    :sys.replace_state(sessions, &%{&1 | max_children: 0})
    context = World.dispatch_message(context, thread, "Hi")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_latest_run(context, thread, "failed")
    :sys.replace_state(sessions, &%{&1 | max_children: :infinity})
    context
  end

  step "a turn of {string} fails because the provider's conversation could not be resumed",
       %{args: [thread]} = context do
    context = context |> Runs.completed_run(thread, "Hi") |> Map.put(:current, thread)
    # The next app-server cannot resume the conversation, and gives no reason.
    World.put_os_env("FAKE_CODEX_RESUME_SILENT", "1")
    Runs.kill_app_server(context)
    send_failing(context, thread, "Again")
  end

  step "a turn of {string} fails because the provider could not start the turn",
       %{args: [thread]} = context do
    context = context |> World.providers() |> Map.put(:current, thread)
    send_failing(context, thread, "refuse to start without a reason")
  end

  step "a turn of {string} fails because the provider's event stream closed mid-turn",
       %{args: [thread]} = context do
    context = context |> World.providers() |> Map.put(:current, thread)

    context =
      World.dispatch_message(context, thread, "wait", %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-haiku"}
      })

    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_latest_run(context, thread, "running")

    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, thread))
    Process.exit(:sys.get_state(runtime).session, :kill)
    context
  end

  step "a turn of {string} fails because the MC cannot write its database while recording it",
       %{args: [thread]} = context do
    context
    |> World.running_turn(thread)
    |> Map.put(:current, thread)
    |> Runs.refuse(1)
    |> Runs.deliver(:item)
  end

  step "a turn of {string} fails because of an internal error the provider did not explain",
       %{args: [thread]} = context do
    context = context |> World.running_turn(thread) |> Map.put(:current, thread)
    turn = %{"id" => Runs.native_turn(context), "status" => "failed", "error" => nil}
    World.codex_notify(context, thread, "turn/completed", %{"turn" => turn})
    context
  end

  # --- preparing a run ---------------------------------------------------------------

  step "the MC hits an internal error while getting the run of {string} ready",
       %{args: [thread]} = context do
    World.put_app_env(:prepare_hook, {__MODULE__, :fail_preparation, []})
    context |> World.providers() |> Map.put(:current, thread) |> Map.put(:thread, thread)
  end

  step "the internal error text is not shown on the run", context do
    run = World.latest_run(context, context.thread)
    refute inspect(run) =~ "secret internals"
    context
  end

  # --- interrupting -----------------------------------------------------------------

  step "{string} has a run that never reached a provider conversation",
       %{args: [thread]} = context do
    context = context |> World.providers() |> Map.put(:thread, thread)
    sessions = HalC2.Plugins.sessions("codex")
    :sys.replace_state(sessions, &%{&1 | max_children: 0})
    context = World.dispatch_message(context, thread, "Hi")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    run = World.await_latest_run(context, thread, "failed")
    :sys.replace_state(sessions, &%{&1 | max_children: :infinity})
    assert World.entities(context, thread, "provider-turn") == []
    Map.put(context, :failed_run, run["id"])
  end

  step "the user interrupts that run", context do
    World.command(context, %{
      "type" => "run.interrupt",
      "threadId" => World.thread_id(context, context.thread),
      "runId" => context.failed_run
    })
  end

  step "the command fails saying the run is not interruptible", context do
    assert {:error, message, _} = context.reply
    assert message =~ "not interruptible"
    context
  end

  # --- invalid provider events -------------------------------------------------------

  step "a provider emits an event that fails schema validation", context do
    context = World.running_turn(context, "t1")
    Map.put(context, :invalid_event, {"turn/completed", %{"turn" => "not a turn"}})
  end

  step "the MC handles that invalid provider event", context do
    {method, params} = context.invalid_event
    {pid, _} = World.codex_runtime(context, context.thread)
    context = World.capture_log(context)
    World.codex_notify(context, context.thread, method, params)
    :sys.get_state(pid)
    context |> Map.put(:logged, World.logged(context)) |> Map.put(:runtime, pid)
  end

  step "it reports the event type and original validation error without raising a secondary schema failure",
       context do
    assert context.logged =~ ~s(codex sent an invalid "turn/completed" notification)
    # The original error, by name.
    assert context.logged =~ ~r/\*\* \(\w+Error\)/
    # Reported once, and the turn goes on.
    assert length(String.split(context.logged, "invalid")) == 2
    assert Process.alive?(context.runtime)
    assert World.latest_run(context, context.thread)["status"] == "running"
    context
  end

  @doc false
  def fail_preparation(_thread_id), do: raise(@internal)

  defp send_failing(context, thread, text) do
    context = World.dispatch_message(context, thread, text)
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    context
  end
end
