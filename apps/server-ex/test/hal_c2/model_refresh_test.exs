defmodule HalC2.ModelRefreshTest do
  # When the provider model lists are read again (`HalC2.ModelRefresh.schedule/4`).
  use ExUnit.Case, async: true

  alias HalC2.ModelRefresh

  @state %{interval: 900, retry: 60, full_at: 900, backoff: 60}

  test "with nothing failing, the next tick is the next full read" do
    assert {900, %{full_at: 900}} = ModelRefresh.schedule(@state, 0, :retry, false)
    assert {900, %{full_at: 1800}} = ModelRefresh.schedule(@state, 900, :full, false)
  end

  test "a failing check is retried sooner, backing off to the interval" do
    {delays, _} =
      Enum.map_reduce(1..6, {@state, 0}, fn _, {state, now} ->
        action = if now >= state.full_at, do: :full, else: :retry
        {delay, state} = ModelRefresh.schedule(state, now, action, true)
        {delay, {state, now + delay}}
      end)

    # The fourth retry lands on the full read, and full reads keep the interval.
    assert delays == [60, 120, 240, 480, 900, 900]
  end

  test "once the check passes, the backoff starts over" do
    {_, state} = ModelRefresh.schedule(%{@state | backoff: 480}, 0, :retry, false)
    assert state.backoff == 60
  end

  test "a failure held back is checked again in 30 seconds, whatever the backoff" do
    state = %{interval: 900_000, retry: 60_000, full_at: 900_000, backoff: 480_000}

    assert {30_000, %{full_at: 1_800_000, backoff: 480_000}} =
             ModelRefresh.schedule(state, 900_000, :full, :held)

    # Not past the next full read.
    assert {10_000, ^state} = ModelRefresh.schedule(state, 890_000, :retry, :held)
  end

  test "only what the last tick held back is checked again, once" do
    test = self()
    handler = "model-refresh-held-#{inspect(test)}"

    :telemetry.attach(
      handler,
      [:hal_c2, :model_refresh, :read],
      fn _, %{next_ms: next}, read, _ -> send(test, {:read, next, read.action}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    read = fn action, held ->
      send(test, {:asked, action, held})
      %{acp: [], held: if(action == :retry, do: ["one"], else: []), failing: held != []}
    end

    pid = start_supervised!({ModelRefresh, interval: 900_000, retry: 60_000, read: read})

    for {action, held, next} <- [{:retry, [], 30_000}, {:recheck, ["one"], 60_000}] do
      send(pid, :tick)
      assert_receive {:asked, ^action, ^held}, 5_000
      assert_receive {:read, ^next, ^action}, 5_000
    end

    send(pid, :tick)
    assert_receive {:asked, :retry, []}, 5_000
  end

  @tag :capture_log
  test "a read that crashes is retried on the short clock, not the end of the refresh" do
    test = self()
    handler = "model-refresh-crash-#{inspect(test)}"

    :telemetry.attach(
      handler,
      [:hal_c2, :model_refresh, :read],
      fn _, _, read, _ -> send(test, {:read, read}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    read = fn _action, _held -> raise "the provider list exploded" end
    pid = start_supervised!({ModelRefresh, interval: 60_000, retry: 10, read: read})

    # Two crashed retries in a row, from the same process.
    for _ <- 1..2,
        do: assert_receive({:read, %{action: :retry, acp: [], failing: true}}, 5_000)

    assert Process.alive?(pid)
    assert pid == Process.whereis(ModelRefresh)
  end

  @tag :capture_log
  test "settings applied check the signed-out providers, once more if applied meanwhile" do
    test = self()

    check = fn ->
      send(test, {:checking, self()})
      assert_receive :end_check, 5_000
    end

    pid =
      start_supervised!({ModelRefresh, interval: 900_000, retry: 60_000, sign_ins: check})

    apply_settings = fn ->
      send(pid, {:hal_c2_settings, node(), %{}})
      :sys.get_state(pid)
    end

    apply_settings.()
    assert_receive {:checking, first}, 5_000
    for _ <- 1..3, do: apply_settings.()
    refute_received {:checking, _}

    # The one that ran may have read a login from before: one more follows, also a crash.
    Process.exit(first, :kill)
    assert_receive {:checking, second}, 5_000
    send(second, :end_check)

    apply_settings.()
    assert_receive {:checking, _}, 5_000
  end

  test "the model manifest is asked for as it comes round, apart from the process" do
    test = self()

    keep = fn ->
      send(test, {:keeping, self()})
      assert_receive :end_keep, 5_000
    end

    pid = start_supervised!({ModelRefresh, interval: 900_000, retry: 60_000, manifest: keep})
    send(pid, :manifest)
    assert_receive {:keeping, task}, 5_000
    # Free for an upgrade meanwhile.
    assert %{manifest: ^keep} = :sys.get_state(pid)
    send(task, :end_keep)
  end

  test "a process from before the manifest was kept starts keeping it, once" do
    keep = &HalC2.Environment.keep_manifest/0
    old = %{task: nil, sign_ins: %{task: nil}, retry: 1}
    assert {:ok, %{manifest: ^keep} = state} = ModelRefresh.code_change("0", old, nil)
    assert Map.delete(state, :manifest) == old
    assert_received :manifest
    refute_received :watch_settings
    assert {:ok, ^state} = ModelRefresh.code_change("0", state, nil)
    refute_received :manifest
  end

  test "a process from before settings were watched runs on after an upgrade" do
    old = %{interval: 900, retry: 1, full_at: 900, backoff: 60, tasks: self(), task: nil}

    assert {:ok, %{held: [], sign_ins: %{task: nil}} = state} =
             ModelRefresh.code_change("0", old, nil)

    assert_received :watch_settings
    assert {:ok, ^state} = ModelRefresh.code_change("0", state, nil)
    refute_received :watch_settings

    # The read it had running answers in the old shape: it is let go and asked again.
    assert {:ok, %{task: nil}} =
             ModelRefresh.code_change("0", %{old | task: {make_ref(), :full}}, nil)

    assert_receive :tick, 5_000
  end

  test "an upgrade replaces read and check funs of the old code with the defaults" do
    old = %{
      read: fn _, _ -> :ok end,
      sign_ins: %{check: fn -> :ok end, task: nil},
      manifest: nil
    }

    assert {:ok, %{read: nil, sign_ins: %{check: nil}}} =
             ModelRefresh.code_change(nil, old, [])
  end
end
