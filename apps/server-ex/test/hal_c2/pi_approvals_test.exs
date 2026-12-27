defmodule HalC2.PiApprovalsTest do
  # What Pi's approval dialogs do in the thread's runtime, one case at a time;
  # `prop/hal_c2/pi_approvals_prop_test.exs` holds them over any order.
  use ExUnit.Case, async: false
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Recovery
  alias HalC2.Pi.ThreadRuntime
  alias HalC2.Subprocess.Durable
  alias HalC2.Test.Env

  @moduletag :tmp_dir
  @fake_pi Path.expand("../support/fake_pi_rpc.py", __DIR__)
  @wait 10_000

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :home, dir)

    turn = %{"match" => "work", "steps" => [%{"text" => "Working."}, %{"waitAbort" => true}]}
    File.write!(Path.join(dir, "config.json"), JSON.encode!(%{"turns" => [turn]}))
    pi = Path.join([dir, "bin", "pi"])
    File.mkdir_p!(Path.dirname(pi))
    File.write!(pi, "#!/bin/sh\nFAKE_DIR=#{sh(dir)} exec python3 -u #{sh(@fake_pi)} \"$@\"\n")
    File.chmod!(pi, 0o755)

    Env.put_app(:settings_check_ms, nil)
    # Pi outlives the MC that started it, though not the test by long.
    Env.put_app(:durable_programs, true)
    Env.put_app(:durable_look_seconds, 1)

    start_supervised!(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()
    providers = %{"pi" => %{"enabled" => true, "binaryPath" => pi}}
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "providers", providers), version)
    HalC2.Acp.forget("pi")

    on_exit(fn ->
      HalC2.Acp.forget("pi")
      Recovery.leaving(false)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Orchestration.TurnWatch)

    for registry <- [
          HalC2.Codex.Registry,
          HalC2.Claude.Registry,
          HalC2.Acp.Registry,
          HalC2.Pi.Registry
        ],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    %{thread: start_turn(work)}
  end

  # A Pi that outlived an MC update may still run the extension of the earlier HAL-C2,
  # which cut a call to 4,000 characters: two calls it asks alike may differ.
  test "a call an earlier HAL-C2's extension cut is asked every time", %{thread: thread} do
    for {length, statuses} <- [{4_000, ["resolved", "pending"]}, {3_999, ["resolved"]}] do
      message = String.duplicate("a", length)
      confirm(thread, "first-#{length}", %{"message" => message})
      assert :ok = answer(thread, "first-#{length}", "acceptForSession")
      confirm(thread, "second-#{length}", %{"message" => message})
      assert statuses(thread, "-#{length}") == statuses
    end

    # JavaScript counts UTF-16 units: 2,000 emoji are 4,000 of them.
    emoji = %{"message" => String.duplicate("😀", 2_000)}
    confirm(thread, "first-emoji", emoji)
    assert :ok = answer(thread, "first-emoji", "acceptForSession")
    confirm(thread, "second-emoji", emoji)
    assert statuses(thread, "-emoji") == ["resolved", "pending"]
  end

  test "a dialog's title and message do not run into each other", %{thread: thread} do
    confirm(thread, "a", %{"title" => "Run ab", "message" => "c"})
    assert :ok = answer(thread, "a", "acceptForSession")
    confirm(thread, "b", %{"title" => "Run a", "message" => "bc"})
    assert statuses(thread, "") == ["resolved", "pending"]
  end

  test "a dialog past its time limit is closed, and an answer to it is neither taken nor remembered",
       %{thread: thread} do
    confirm(thread, "timed", %{"timeout" => 50})
    await(thread, &(statuses(&1, "timed") == ["expired"]))

    assert {:error, "No pending Pi extension request " <> _} =
             answer(thread, "timed", "acceptForSession")

    confirm(thread, "again")
    assert statuses(thread, "again") == ["pending"]
  end

  test "an answered dialog stays answered when its time limit passes", %{thread: thread} do
    confirm(thread, "timed", %{"timeout" => 100})
    assert :ok = answer(thread, "timed", "accept")
    assert :sys.get_state(runtime(thread)).expiries == %{}
    # The next dialog's limit passes after the first one's.
    confirm(thread, "later", %{"timeout" => 101})
    await(thread, &(statuses(&1, "later") == ["expired"]))
    assert statuses(thread, "timed") == ["resolved"]
  end

  # Pi's own word for when it ends is not taken, nor a limit no timer has.
  test "a dialog without a time limit HAL-C2 can keep waits", %{thread: thread} do
    past = System.system_time(:millisecond) - 1_000
    confirm(thread, "claims", %{"expiresAt" => past})

    for ms <- [0, -1, "5", 1.5, 2_147_483_648],
        do: confirm(thread, "odd-#{ms}", %{"timeout" => ms})

    assert Enum.uniq(statuses(thread, "")) == ["pending"]
    assert :sys.get_state(runtime(thread)).expiries == %{}
  end

  test "a time limit holds in the MC that takes Pi over", %{thread: thread} do
    confirm(thread, "timed", %{"timeout" => 3_000})
    confirm(thread, "open")
    restart(thread)
    assert statuses(thread, "timed") == ["pending"]
    await(thread, &(statuses(&1, "timed") == ["expired"]))
    assert statuses(thread, "open") == ["pending"]
  end

  # --- helpers ----------------------------------------------------------------------

  # A thread whose turn runs until it is stopped.
  defp start_turn(work) do
    thread = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread,
        "projectId" => "project-1",
        "title" => "Approvals",
        "modelSelection" => %{"instanceId" => "pi", "model" => "default"},
        "runtimeMode" => "approval-required",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread,
        "messageId" => "m1",
        "text" => "please work",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await(thread, fn _ ->
      Enum.any?(
        StreamState.list(current(thread), "turn-item"),
        &(&1["type"] == "assistant_message")
      )
    end)

    thread
  end

  # Pi asks the user, as the runtime hears it.
  defp confirm(thread, id, fields \\ %{}) do
    request = %{"id" => id, "method" => "confirm", "title" => "Deploy?", "message" => "Now?"}
    pid = runtime(thread)
    %{conn: conn} = :sys.get_state(pid)
    event = {:notification, "extension_ui_request", Map.merge(request, fields)}
    send(pid, {:json_rpc, conn, event})
    :sys.get_state(pid)
  end

  defp answer(thread, id, decision) do
    [%{"id" => run}] = StreamState.list(current(thread), "run")
    request = "runtime-request:pi:#{run}:ui:#{id}"
    ThreadRuntime.respond(thread, request, %{"decision" => decision})
  end

  # The statuses of the dialogs whose id ends in `suffix`, in the order they were asked.
  defp statuses(thread, suffix) do
    for request <- StreamState.list(current(thread), "runtime-request"),
        String.ends_with?(request["id"], suffix),
        do: request["status"]
  end

  # The MC goes down, leaving Pi running, and the next one adopts it from its checkpoint.
  defp restart(thread) do
    pid = runtime(thread)
    %{conn: conn} = :sys.get_state(pid)
    ref = Process.monitor(conn)
    Recovery.leaving(true)
    GenServer.stop(pid, :shutdown)
    assert_receive {:DOWN, ^ref, :process, _, _}, @wait
    Recovery.leaving(false)
    :ok = ThreadRuntime.adopt(thread, Map.fetch!(Durable.survivors_peek(), thread))
  end

  defp runtime(thread) do
    [{pid, _}] = Registry.lookup(HalC2.Pi.Registry, thread)
    pid
  end

  defp current(thread), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread))

  defp await(thread, done?) do
    if !done?.(thread) do
      assert_receive {:hal_c2_stream, ^thread, _}, @wait
      await(thread, done?)
    end
  end
end
