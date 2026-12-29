defmodule HalC2.EffectsRestartStartTest do
  # hal-c2#4225: the effects worker crashed and was started again while a turn's start
  # waited or ran in it. Whoever waited on that start exited with it, and the start was
  # recorded as cancelled, but nothing ended the turn: it read "starting" for good, with
  # everything sent after it queued behind it.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration
  alias HalC2.Orchestration.Effects
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.StateWait

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("demo")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.providers()
      |> World.launch_titled("t1", nil, "hello")

    World.await_runs(context, "t1", ["completed"])
    {:ok, context: context, thread: World.thread_id(context, "t1")}
  end

  @doc false
  # Holds each effect of a type in `types`, saying so to `test`, until told to go on.
  def hold(test, types, :execute, %{"type" => type} = record) do
    if type in types do
      send(test, {:held, type, record["args"]["runId"], self()})

      receive do
        :go -> :ok
      end
    end
  end

  def hold(_test, _types, _stage, _record), do: :ok

  # Sent as a client's request is: by a process of its own, which goes as it will.
  defp send_message(thread, text) do
    spawn(fn ->
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => "cmd-#{text}",
        "threadId" => thread,
        "messageId" => "msg-#{text}",
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      })
    end)
  end

  defp run_of(state, text) do
    state
    |> StreamState.list("run")
    |> Enum.find(&(&1["userMessageId"] == "msg-#{text}"))
  end

  # A turn reads "starting" before its start reaches the worker. A worker that goes in
  # between loses nothing: the next one runs the start.
  defp await_waiting_start do
    StateWait.until(
      Effects,
      fn %{effects: effects} ->
        Enum.any?(effects, fn {_id, effect} ->
          effect.record["type"] == "provider-turn.start" and effect.record["status"] == "pending"
        end)
      end,
      HalC2.Test.Wait.ms()
    )
  end

  defp crash_worker do
    worker = Process.whereis(Effects)
    ref = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}
  end

  test "a start the crashed worker was running fails, and the queue goes on",
       %{context: context, thread: thread} do
    World.put_app_env(:effects_hook, {__MODULE__, :hold, [self(), ["provider-turn.start"]]})
    send_message(thread, "second")
    assert_receive {:held, "provider-turn.start", run_id, _}, 30_000
    send_message(thread, "third")
    World.await_runs(context, "t1", ["completed", "starting", "queued"])

    Application.delete_env(:hal_c2, :effects_hook)
    crash_worker()
    state = World.await_runs(context, "t1", ["completed", "failed", "completed"])

    assert %{"id" => ^run_id, "startedAt" => nil, "failure" => failure} = run_of(state, "second")
    assert failure =~ "its start was lost before the provider got it"
  end

  test "a start waiting in the crashed worker fails", %{context: context, thread: thread} do
    World.put_app_env(:effects_hook, {__MODULE__, :hold, [self(), ["thread-title.generate"]]})
    {:ok, _} = Effects.enqueue(thread, "thread-title.generate", %{})
    assert_receive {:held, "thread-title.generate", _, _}, 30_000
    send_message(thread, "second")
    World.await_runs(context, "t1", ["completed", "starting"])
    await_waiting_start()

    Application.delete_env(:hal_c2, :effects_hook)
    crash_worker()
    World.await_runs(context, "t1", ["completed", "failed"])
  end

  # A Stop cancels the start first, then asks the provider: the worker that goes in
  # between used to leave a turn nothing would start, or end.
  test "a stopped start ends though the worker crashes with the stop",
       %{context: context, thread: thread} do
    types = ["provider-turn.start", "provider-turn.interrupt"]
    World.put_app_env(:effects_hook, {__MODULE__, :hold, [self(), types]})
    send_message(thread, "second")
    assert_receive {:held, "provider-turn.start", run_id, _}, 30_000

    spawn(fn ->
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-stop",
        "threadId" => thread,
        "runId" => run_id
      })
    end)

    assert_receive {:held, "provider-turn.interrupt", ^run_id, _}, 30_000
    World.await_runs(context, "t1", ["completed", "starting"])

    Application.delete_env(:hal_c2, :effects_hook)
    crash_worker()
    World.await_runs(context, "t1", ["completed", "interrupted"])
  end

  test "an MC restarted right after ends nothing twice, nor a later turn",
       %{context: context, thread: thread} do
    World.put_app_env(:effects_hook, {__MODULE__, :hold, [self(), ["provider-turn.start"]]})
    send_message(thread, "second")
    assert_receive {:held, "provider-turn.start", _, _}, 30_000
    Application.delete_env(:hal_c2, :effects_hook)
    crash_worker()
    lost = context |> World.await_runs("t1", ["completed", "failed"]) |> run_of("second")

    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    send_message(thread, "third")
    state = World.await_runs(context, "t1", ["completed", "failed", "completed"])
    assert run_of(state, "second") == lost
  end
end
