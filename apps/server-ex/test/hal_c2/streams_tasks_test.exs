defmodule HalC2.Streams.TasksTest do
  @moduledoc """
  Regression tests for stream-bound background work and provider runtime teardown
  (hal-c2/hal-c2#2123, hal-c2/hal-c2#2113).
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.Orchestration.Delegation
  alias HalC2.Space.PageAgent
  alias HalC2.Streams.Tasks

  @moduletag :tmp_dir

  test "stopping HalC2.Streams stops running report tasks before the registry goes down", %{
    tmp_dir: dir
  } do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)

    parent = self()

    {:ok, pid} =
      Tasks.start(fn ->
        send(parent, :started)
        Process.sleep(:infinity)
      end)

    assert_receive :started
    ref = Process.monitor(pid)

    assert :ok = stop_supervised(HalC2.Streams)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    assert Tasks.start(fn -> flunk("must not run after streams stopped") end) == :stopped
  end

  test "Delegation.report/5 stops immediately without warning when streams are down" do
    refute Tasks.streams_running?()

    log =
      capture_log(fn ->
        assert Delegation.report("thread-gone", "run-1", "completed", 3, 5_000) == false
      end)

    assert log == ""
  end

  test "PageAgent.report/1 stops immediately without warning when streams are down" do
    refute Tasks.streams_running?()

    log =
      capture_log(fn ->
        assert PageAgent.report("thread-gone") == :ok
      end)

    assert log == ""
  end

  # hal-c2/hal-c2#2113: a Codex thread runtime started under the codex provider
  # plugin must terminate when HalC2.Plugins stops, before HalC2.Streams stops.
  test "stopping HalC2.Plugins stops Codex thread runtimes before HalC2.Streams goes down", %{
    tmp_dir: dir
  } do
    previous_home = Application.get_env(:hal_c2, :home)
    previous_check = Application.get_env(:hal_c2, :settings_check_ms)

    on_exit(fn ->
      if is_nil(previous_home),
        do: Application.delete_env(:hal_c2, :home),
        else: Application.put_env(:hal_c2, :home, previous_home)

      if is_nil(previous_check),
        do: Application.delete_env(:hal_c2, :settings_check_ms),
        else: Application.put_env(:hal_c2, :settings_check_ms, previous_check)
    end)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :settings_check_ms, nil)

    for child <- [
          {HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")},
          HalC2.Settings,
          HalC2.Streams,
          {Registry, keys: :unique, name: HalC2.Codex.Registry},
          {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
          HalC2.Plugins
        ],
        do: start_supervised!(child)

    _ = :sys.get_state(HalC2.Plugins)
    sessions = HalC2.Plugins.sessions("codex")
    assert is_pid(sessions)

    {:ok, runtime} =
      DynamicSupervisor.start_child(sessions, {HalC2.Codex.ThreadRuntime, "thread-2113"})

    ref = Process.monitor(runtime)

    assert :ok = stop_supervised(HalC2.Plugins)
    assert_receive {:DOWN, ^ref, :process, ^runtime, _reason}
    # HalC2.Streams and its registry are still up when the runtime finishes stopping.
    assert is_pid(Process.whereis(HalC2.Streams.Registry))
  end
end
