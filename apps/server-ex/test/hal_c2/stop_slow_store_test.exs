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
      Application.delete_env(:hal_c2, :effects_hook)
      Application.delete_env(:hal_c2, :runtime_stop_budget_ms)
      Application.delete_env(:hal_c2, :codex_interrupt_timeout_ms)
    end)

    # Each budget wait is seen as a call to `HalC2.RuntimeStop`'s wait, in this process
    # and the ones it spawns: the second call is the budget spent with the store busy.
    Code.ensure_loaded!(HalC2.RuntimeStop)
    :erlang.trace_pattern({HalC2.RuntimeStop, :await, 3}, true, [:local])
    :erlang.trace(self(), true, [:call, :set_on_spawn])

    on_exit(fn -> :erlang.trace_pattern({HalC2.RuntimeStop, :await, 3}, false, [:local]) end)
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

  # #2822: Effects gives a stop's try 30 s, then kills it and tries again, with the stop
  # sent. A stop behind a write the store holds longer answers before then.
  test "a stop behind a store write held past its try's limit answers held before it" do
    Application.put_env(:hal_c2, :runtime_stop_budget_ms, 50)
    stand_in(HalC2.Claude.Registry, "thread-claude")
    hold_store()

    stop =
      Task.async(fn ->
        within_try(fn -> HalC2.Claude.ThreadRuntime.interrupt("thread-claude", "run-1") end)
      end)

    store = held_write()
    budget_spent()
    assert :held = Task.await(stop, 5_000)
    release(store)
  end

  # Codex cancels the stop it gave up on before the try is given up, so a stop answered
  # as not delivered is not delivered once the store lets go.
  test "a Codex stop behind a store write held past its try's limit is cancelled, not left" do
    Application.put_env(:hal_c2, :codex_interrupt_timeout_ms, 50)
    stand_in(HalC2.Codex.Registry, "thread-codex")
    hold_store()

    stop =
      Task.async(fn ->
        within_try(fn -> HalC2.Codex.ThreadRuntime.interrupt("thread-codex", "run-1") end)
      end)

    assert_receive {:stop, {:interrupt, "run-1", id}}, 5_000
    store = held_write()
    budget_spent()
    assert {:error, "Codex did not start" <> _} = Task.await(stop, 5_000)
    assert Map.has_key?(:persistent_term.get({HalC2.Codex.ThreadRuntime, :cancelled_stops}), id)
    release(store)
  end

  # #2822: the try learns which runtime to stop from the stop, not from the thread's
  # stream, whose reads wait behind its writes: a write the store holds on that stream
  # once the try has started leaves the stop to answer held before the try is given up.
  test "a stop whose try starts behind a held write on its thread answers held before it" do
    start_supervised!(HalC2.Orchestration.Effects)
    Application.put_env(:hal_c2, :runtime_stop_budget_ms, 50)
    {thread_id, run_id} = recorded_run("claudeAgent")
    stand_in(HalC2.Claude.Registry, thread_id)
    Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :at_try, [self()]})

    stop =
      Task.async(fn ->
        Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
      end)

    assert_receive {:try, try, deadline}, 5_000
    :erlang.trace_pattern({Orchestration, :execute_effect, 3}, [{:_, [], [{:return_trace}]}], [])
    on_exit(fn -> :erlang.trace_pattern({Orchestration, :execute_effect, 3}, false, []) end)
    :erlang.trace(try, true, [:call])

    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :hold_write_on, [self(), thread_id]})
    # An entity of a kind nothing reads, so the thread is as it was.
    spawn(fn -> HalC2.Streams.commit(thread_id, :thread, [{"probe", "held", %{"s" => %{}}}]) end)
    store = held_write()
    send(try, :go)

    assert_receive {:trace, ^try, :return_from, {Orchestration, :execute_effect, 3},
                    {:ok, :held}},
                   5_000

    assert System.monotonic_time(:millisecond) < deadline
    assert_received {:stop, {:interrupt, nil}}
    release(store)

    assert {:ok, _} = Task.await(stop)
    assert run(thread_id, run_id)["status"] == "running"
  end

  # #2822: a try Effects gave up on may have stopped the turn before it was killed, so
  # the next try's runtime has no turn (it ended, or its end is not written yet). That
  # stop is done; a first try's "no running turn" is still a refusal.
  test "a retried stop whose runtime has no turn left answers done" do
    for status <- ["running", "interrupted"] do
      {thread_id, run_id} = recorded_run("claudeAgent")
      run = run(thread_id, run_id) |> Map.put("status", status)
      {:ok, _} = HalC2.Streams.commit(thread_id, :thread, [{"run", run_id, %{"s" => run}}])

      effect = fn attempts ->
        Orchestration.execute_effect(
          %{
            "type" => "provider-turn.interrupt",
            "threadId" => thread_id,
            "args" => %{"runId" => run_id},
            "attempts" => attempts
          },
          nil,
          true
        )
      end

      assert {:error, "no running turn"} = effect.(1), status
      assert :ok = effect.(2), status
    end
  end

  # Two reads of the clock's value either side of the time: a call ending between the
  # first read and the time is not counted past its end (it read 65, then 60).
  test "the busy time is not counted past a call that ends while it is read" do
    {:ok, values} = Agent.start_link(fn -> [50 - 100, 50 + 10, 50 + 10, 50 + 10] end)
    {:ok, clock} = Agent.start_link(fn -> [115, 116] end)
    next = fn agent -> fn -> Agent.get_and_update(agent, fn [x | rest] -> {x, rest} end) end end

    assert HalC2.Store.busy_reading(next.(values), next.(clock)) == 60
  end

  # A store restarting between the first read and the time counts the call it died in
  # up to the restart (112), not to the time it was read.
  test "the busy time is not counted past a restart while it is read" do
    {:ok, values} = Agent.start_link(fn -> [50 - 100, 50 + 12, 50 + 12, 50 + 12] end)
    {:ok, clock} = Agent.start_link(fn -> [115, 116] end)
    next = fn agent -> fn -> Agent.get_and_update(agent, fn [x | rest] -> {x, rest} end) end end

    assert HalC2.Store.busy_reading(next.(values), next.(clock)) == 62
  end

  # A call starting between the time and the read is counted from where it started.
  test "the busy time is not short of a call that starts while it is read" do
    {:ok, values} = Agent.start_link(fn -> [60, 60 - 120, 60 - 120, 60 - 120] end)
    {:ok, clock} = Agent.start_link(fn -> [119, 121] end)
    next = fn agent -> fn -> Agent.get_and_update(agent, fn [x | rest] -> {x, rest} end) end end

    assert HalC2.Store.busy_reading(next.(values), next.(clock)) == 61
  end

  # The store takes the time a call ends, then adds it to the clock: a reading between
  # the two counts the call to the reading's time, past the end the store took. A later
  # reading does not count less (#2822).
  test "the busy time does not go back when the store adds an end it took before a reading" do
    name = :"busy-#{System.unique_integer([:positive])}"
    busy = :atomics.new(2, signed: true)
    :persistent_term.put({HalC2.Store, :busy, name}, busy)
    on_exit(fn -> :persistent_term.erase({HalC2.Store, :busy, name}) end)

    # A call in hand since the clock's first millisecond; it ends at the second, which
    # the store took before the reading.
    :atomics.put(busy, 1, 0 - 1)
    first = HalC2.Store.busy_ms(name)
    assert first > 1
    :atomics.add(busy, 1, 2)

    assert HalC2.Store.busy_ms(name) >= first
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
            send(test, {:stop, request})
            {:ok, _} = HalC2.Store.append([{:thread, "slow-#{thread_id}", [change()]}])
            GenServer.reply(from, :ok)
        end
      end)

    assert_receive :registered
    on_exit(fn -> Process.exit(pid, :kill) end)
  end

  # Runs `fun` as a try of a stop that Effects gives up on 300 ms after the stop could
  # answer (`HalC2.RuntimeStop` keeps a second of it for the answer).
  defp within_try(fun) do
    Process.put(:hal_c2_effect_deadline, System.monotonic_time(:millisecond) + 1_300)
    fun.()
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

  @doc false
  def hold_write_on(test, stream, :append_change, stream),
    do: hold_write(test, :append_change, "slow-")

  def hold_write_on(_test, _stream, _stage, _stream_id), do: :ok

  # Pauses a stop's try as it starts, given up 300 ms after the stop could answer, as
  # `within_try/1` does.
  @doc false
  def at_try(test, :execute, %{"type" => "provider-turn.interrupt"}) do
    deadline = System.monotonic_time(:millisecond) + 1_300
    Process.put(:hal_c2_effect_deadline, deadline)
    send(test, {:try, self(), deadline})

    receive do
      :go -> :ok
    end
  end

  def at_try(_test, _stage, _record), do: :ok

  defp held_write do
    assert_receive {:appending, store}, 5_000
    store
  end

  # The first wait is the budget; the second starts once it ran out with the store busy.
  defp budget_spent do
    assert_receive {:trace, _, :call, {HalC2.RuntimeStop, :await, [_, _budget, _]}}, 5_000
    assert_receive {:trace, _, :call, {HalC2.RuntimeStop, :await, [_, store, _]}}, 5_000
    assert store > 0
  end

  defp release(store) do
    Application.delete_env(:hal_c2, :store_hook)
    send(store, :go)
  end
end
