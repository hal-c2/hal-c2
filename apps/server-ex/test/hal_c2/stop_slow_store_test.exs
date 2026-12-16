defmodule HalC2.StopSlowStoreTest do
  # #648: a stop's budget is the provider's, not the store's. A runtime that answers a
  # stop only after a store write is held is still answered as stopping, never as
  # "no running turn", however long the store holds it.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!({Registry, keys: :unique, name: HalC2.Claude.Registry}, id: :claude)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry}, id: :codex)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :store_hook)
      Application.delete_env(:hal_c2, :runtime_stop_budget_ms)
      Application.delete_env(:hal_c2, :codex_interrupt_timeout_ms)
    end)

    # Each budget wait is seen as a call to `HalC2.RuntimeStop`'s wait, in this process
    # and the ones it spawns: the second call is the budget spent with the store busy.
    Code.ensure_loaded!(HalC2.RuntimeStop)
    :erlang.trace_pattern({HalC2.RuntimeStop, :await, 2}, true, [:local])
    :erlang.trace(self(), true, [:call, :set_on_spawn])

    on_exit(fn -> :erlang.trace_pattern({HalC2.RuntimeStop, :await, 2}, false, [:local]) end)
    :ok
  end

  test "a stop behind a held store write answers stopping once the store lets go" do
    Application.put_env(:hal_c2, :runtime_stop_budget_ms, 50)
    {thread_id, run_id} = recorded_run("claudeAgent")
    stand_in(HalC2.Claude.Registry, thread_id)
    hold_store()

    stop =
      Task.async(fn ->
        Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
      end)

    store = held_write()
    budget_spent()
    refute_received {ref, _} when ref == stop.ref, "the stop answered while the store held"
    release(store)

    assert {:ok, _} = Task.await(stop)
    assert run(thread_id, run_id)["status"] == "running"
  end

  # Codex fails a stop it could not deliver within its budget, and cancels it; a stop
  # that only waited on the store is delivered.
  test "a Codex stop behind a held store write is delivered, not failed as queued" do
    codex_stop_behind_held_write()
  end

  # A release upgrade runs `code_change/3` on the running store instead of `init/1`.
  test "a store upgraded in place from before the busy clock still times its writes" do
    store = Process.whereis(HalC2.Store)

    :sys.replace_state(store, fn state ->
      Process.delete(:busy_clock)
      state
    end)

    :ok = :sys.suspend(store)
    :ok = :sys.change_code(store, HalC2.Store, :old, nil)
    :ok = :sys.resume(store)

    codex_stop_behind_held_write()
  end

  defp codex_stop_behind_held_write do
    Application.put_env(:hal_c2, :codex_interrupt_timeout_ms, 50)
    stand_in(HalC2.Codex.Registry, "thread-codex")
    hold_store()

    stop = Task.async(fn -> HalC2.Codex.ThreadRuntime.interrupt("thread-codex", "run-1") end)

    store = held_write()
    budget_spent()
    release(store)

    assert :ok = Task.await(stop)
  end

  test "a runtime that does not answer in its budget, with the store idle, holds the stop" do
    pid = spawn_link(fn -> Process.sleep(:infinity) end)
    assert :held = HalC2.RuntimeStop.call(pid, {:interrupt, "run-1"}, 0)
  end

  test "a runtime that is gone exits as a call to it would" do
    pid = spawn(fn -> :ok end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, _, _, _}

    assert {:noproc, {GenServer, :call, [^pid, {:interrupt, "run-1"}, 5_000]}} =
             catch_exit(HalC2.RuntimeStop.call(pid, {:interrupt, "run-1"}, 5_000))
  end

  defp recorded_run(instance) do
    thread_id = "thread-#{System.unique_integer([:positive])}"
    selection = %{"instanceId" => instance, "model" => "claude-opus-4-6"}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Stop me",
        "modelSelection" => selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    run_id = "run-#{System.unique_integer([:positive])}"

    ids = %{
      thread: thread_id,
      run: run_id,
      root_node: "node-#{run_id}",
      provider_thread: "provider-thread:#{instance}:#{thread_id}",
      message: "m1",
      attempt: "attempt-#{run_id}",
      instance: instance,
      driver: instance
    }

    run =
      ids
      |> HalC2.Orchestration.Entities.run(1, selection, HalC2.Orchestration.Entities.now())
      |> Map.put("status", "running")

    {:ok, _} = HalC2.Streams.commit(thread_id, :thread, [{"run", run_id, %{"s" => run}}])
    {thread_id, run_id}
  end

  defp run(thread_id, run_id),
    do: HalC2.StreamState.get(HalC2.Streams.state(thread_id), "run")[run_id]

  # Stands in for the thread's runtime: it takes the stop, writes to the store as a
  # runtime records a turn's progress, and answers once the write is done.
  defp stand_in(registry, thread_id) do
    test = self()

    pid =
      spawn(fn ->
        {:ok, _} = Registry.register(registry, thread_id, nil)
        send(test, :registered)

        receive do
          {:"$gen_call", from, request} when elem(request, 0) == :interrupt ->
            {:ok, _} = HalC2.Store.append([{:thread, "slow-#{thread_id}", [change()]}])
            GenServer.reply(from, :ok)
        end
      end)

    assert_receive :registered
    on_exit(fn -> Process.exit(pid, :kill) end)
  end

  defp change, do: {"turn-item", "progress", %{"s" => %{"n" => 1}}}

  defp hold_store,
    do: Application.put_env(:hal_c2, :store_hook, {__MODULE__, :hold_write, [self()]})

  @doc false
  def hold_write(test, :append_change, "slow-" <> _) do
    send(test, {:appending, self()})

    receive do
      :go -> :ok
    end
  end

  def hold_write(_test, _stage, _stream), do: :ok

  defp held_write do
    assert_receive {:appending, store}, 5_000
    store
  end

  # The first wait is the budget; the second starts once it ran out with the store busy.
  defp budget_spent do
    assert_receive {:trace, _, :call, {HalC2.RuntimeStop, :await, [_, _budget]}}, 5_000
    assert_receive {:trace, _, :call, {HalC2.RuntimeStop, :await, [_, store]}}, 5_000
    assert store > 0
  end

  defp release(store) do
    Application.delete_env(:hal_c2, :store_hook)
    send(store, :go)
  end
end
