defmodule HalC2.ThreadDeleteWhileStartingTest do
  # hal-c2#612: a run whose runtime was still starting when its thread was deleted
  # went on to send its prompt to the provider, and a stop naming the run was answered
  # as if it had stopped a running turn.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Survey"

  test "a turn still starting when its thread is deleted never reaches the provider",
       %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "hello")

    World.await_runs(context, @thread, ["completed"])

    # Released, as an idle thread is, so the next turn opens the Codex thread again,
    # which the fake holds until the test lets it go.
    {runtime, _} = World.codex_runtime(context, @thread)
    :ok = GenServer.call(runtime, :release)

    hold = Path.join(dir, "hold-open")
    File.write!(hold, "")
    World.put_env("FAKE_CODEX_HOLD_OPEN", hold)
    trace = System.fetch_env!("FAKE_CODEX_TRACE")
    File.write!(trace, "")

    HalC2.Test.CallTrace.calls(
      {HalC2.JsonRpc.Connection, :call, 3},
      [[:_, "thread/resume", :_], [:_, "thread/start", :_]]
    )

    sending = Task.async(fn -> World.post_message(context, @thread, "never sent") end)
    assert_receive {:trace, _, :call, {_, :call, [_, "thread/" <> _, _]}}, 10_000

    thread_id = World.thread_id(context, @thread)
    [_, %{"id" => run_id}] = World.runs(context, @thread)

    deleting =
      Task.async(fn ->
        HalC2.Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => thread_id})
      end)

    # The delete ends the run in the commit that deletes the thread.
    World.await_state(context, @thread, fn state ->
      StreamState.get(state, "thread")[thread_id]["deletedAt"] != nil
    end)

    assert Enum.map(World.runs(context, @thread), & &1["status"]) == ["completed", "cancelled"]

    File.rm!(hold)
    Task.await(sending, 10_000)
    assert {:ok, _} = Task.await(deleting, 10_000)

    methods =
      for line <- String.split(File.read!(trace), "\n", trim: true),
          do: get_in(JSON.decode!(line), ["in", "method"])

    refute "turn/start" in methods
    assert Enum.map(World.runs(context, @thread), & &1["status"]) == ["completed", "cancelled"]
    assert Registry.lookup(HalC2.Codex.Registry, thread_id) == []

    # Nothing runs on the deleted thread, so a stop naming its run has nothing to stop.
    assert HalC2.Orchestration.dispatch(%{
             "type" => "run.interrupt",
             "threadId" => thread_id,
             "runId" => run_id
           }) == {:error, "no running turn"}
  end

  # The shrunk counterexample of #612: the delete found no runtime to stop, because the
  # turn's runtime had not started yet. It started after the delete, ran the turn and
  # took the stop for it.
  test "a runtime that starts after its thread was deleted stops without running the turn",
       %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "hello")

    World.await_runs(context, @thread, ["completed"])
    thread_id = World.thread_id(context, @thread)

    {runtime, _} = World.codex_runtime(context, @thread)
    :ok = GenServer.call(runtime, :release)

    trace = System.fetch_env!("FAKE_CODEX_TRACE")
    File.write!(trace, "")

    # The next turn's runtime starts under the Codex plugin's sessions supervisor, which
    # waits until the test lets it go.
    sessions = HalC2.Plugins.sessions("codex")

    HalC2.Test.CallTrace.calls(
      {DynamicSupervisor, :start_child, 2},
      [[sessions, {HalC2.Codex.ThreadRuntime, thread_id}]]
    )

    :ok = :sys.suspend(sessions)

    on_exit(fn ->
      try do
        :sys.resume(sessions)
      catch
        :exit, _ -> :ok
      end
    end)

    sending = Task.async(fn -> World.post_message(context, @thread, "never sent") end)
    assert_receive {:trace, _, :call, {DynamicSupervisor, :start_child, _}}, 10_000
    [_, %{"id" => run_id}] = World.runs(context, @thread)

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => thread_id})

    assert Enum.map(World.runs(context, @thread), & &1["status"]) == ["completed", "cancelled"]

    :ok = :sys.resume(sessions)
    Task.await(sending, 10_000)

    methods =
      for line <- String.split(File.read!(trace), "\n", trim: true),
          do: get_in(JSON.decode!(line), ["in", "method"])

    refute "turn/start" in methods
    assert Enum.map(World.runs(context, @thread), & &1["status"]) == ["completed", "cancelled"]
    assert Registry.lookup(HalC2.Codex.Registry, thread_id) == []

    assert HalC2.Orchestration.dispatch(%{
             "type" => "run.interrupt",
             "threadId" => thread_id,
             "runId" => run_id
           }) == {:error, "no running turn"}
  end
end
