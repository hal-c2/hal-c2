defmodule HalC2.PiLateSteerTest do
  # hal-c2#3431, found by `prop/hal_c2/pi_steer_prop_test.exs` (`steer_late_stop`): a Stop
  # waits only `:pi_stop_wait_ms` for Pi to answer the steers out, so one whose input
  # handling took longer joined Pi's queue after the Stop's `clear_queue`, and the aborted
  # run went on to it.
  use ExUnit.Case, async: false
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @fake_pi Path.expand("../support/fake_pi_rpc.py", __DIR__)
  @wait 10_000

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :home, dir)

    # The fake answers a steer saying "late to queue" only once the abort reached it.
    pi = Path.join([dir, "bin", "pi"])
    File.mkdir_p!(Path.dirname(pi))
    File.write!(pi, "#!/bin/sh\nFAKE_DIR=#{sh(dir)} exec python3 -u #{sh(@fake_pi)} \"$@\"\n")
    File.chmod!(pi, 0o755)

    File.write!(
      Path.join(dir, "config.json"),
      JSON.encode!(%{
        "version" => "0.84.4",
        "turns" => [
          %{"match" => "work", "steps" => [%{"text" => "Working on it."}, %{"waitAbort" => true}]}
        ]
      })
    )

    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :pi_stop_wait_ms, 100)
    start_supervised!(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(settings, "providers", %{"pi" => %{"enabled" => true, "binaryPath" => pi}}),
        version
      )

    HalC2.Acp.forget("pi")

    on_exit(fn ->
      for key <- ~w(settings_check_ms pi_stop_wait_ms)a, do: Application.delete_env(:hal_c2, key)
      HalC2.Acp.forget("pi")
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Orchestration.TurnWatch)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    for registry <- [HalC2.Claude.Registry, HalC2.Acp.Registry, HalC2.Pi.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    %{work: work, dir: dir}
  end

  test "a steer Pi takes only after the Stop went out is cleared again and named", %{
    work: work,
    dir: dir
  } do
    thread_id = create_thread(work)
    text = "late to queue: use the staging database"
    {:ok, _} = dispatch(thread_id, "m1", "please work", %{"type" => "queue_after_active"})

    await(
      thread_id,
      &Enum.any?(StreamState.list(&1, "turn-item"), fn item ->
        item["type"] == "assistant_message"
      end)
    )

    # The Stop must follow the steer into the runtime, so Pi reads the steer first.
    [{runtime, _}] = Registry.lookup(HalC2.Pi.Registry, thread_id)
    :erlang.trace(runtime, true, [:receive])
    steered = Task.async(fn -> dispatch(thread_id, "m2", text, nil) end)

    assert_receive {:trace, ^runtime, :receive, {:"$gen_call", _, {:steer, _, _}}}, @wait
    :erlang.trace(runtime, false, [:receive])

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-stop",
        "threadId" => thread_id
      })

    assert {:ok, _} = Task.await(steered, @wait)

    state =
      await(thread_id, fn state ->
        Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "interrupted")) and
          Enum.any?(StreamState.list(state, "turn-item"), &notice?(&1, text))
      end)

    assert [%{"status" => "completed"}] =
             Enum.filter(StreamState.list(state, "turn-item"), &notice?(&1, text))

    log = Path.join(dir, "log.jsonl") |> File.read!() |> HalC2.Test.Jsonl.decode()

    assert ["clear_queue", "abort", "clear_queue"] =
             for(%{"recv" => %{"type" => type}} <- log, type in ~w(clear_queue abort), do: type)

    refute Enum.any?(log, &(&1["delivered"] == text))
  end

  # hal-c2#3480, found the same way (`steer_after_stop`): a stopped turn ends at Pi's
  # settle whatever steers are still out, and dropped them, so a steer Pi took only after
  # that went unnoticed and Pi ran it in the next turn. The fake answers a steer saying
  # "after the turn" only once the next prompt started a run.
  test "a steer Pi takes only after the stopped turn ended is cleared and named in that turn",
       %{work: work, dir: dir} do
    thread_id = create_thread(work)
    text = "after the turn: use the staging database"
    {:ok, _} = dispatch(thread_id, "m1", "please work", %{"type" => "queue_after_active"})
    await(thread_id, &working?(&1, 1))

    [{runtime, _}] = Registry.lookup(HalC2.Pi.Registry, thread_id)
    :erlang.trace(runtime, true, [:receive])
    steered = Task.async(fn -> dispatch(thread_id, "m2", text, nil) end)

    assert_receive {:trace, ^runtime, :receive, {:"$gen_call", _, {:steer, _, _}}}, @wait
    :erlang.trace(runtime, false, [:receive])
    stop(thread_id)
    assert {:ok, _} = Task.await(steered, @wait)

    state =
      await(
        thread_id,
        &Enum.any?(StreamState.list(&1, "run"), fn run -> run["status"] == "interrupted" end)
      )

    [%{"id" => stopped}] = StreamState.list(state, "run")

    {:ok, _} = dispatch(thread_id, "m3", "please work on", %{"type" => "queue_after_active"})

    state =
      await(thread_id, fn state ->
        working?(state, 2) and Enum.any?(StreamState.list(state, "turn-item"), &notice?(&1, text))
      end)

    assert [%{"status" => "completed", "runId" => ^stopped}] =
             Enum.filter(StreamState.list(state, "turn-item"), &notice?(&1, text))

    log = Path.join(dir, "log.jsonl") |> File.read!() |> HalC2.Test.Jsonl.decode()
    assert Enum.any?(log, &(&1["cleared"] == [text]))
    refute Enum.any?(log, &(&1["delivered"] == text))

    # The next turn works on, without the steer, until it is stopped too.
    stop(thread_id)

    await(
      thread_id,
      &Enum.all?(StreamState.list(&1, "run"), fn run -> run["status"] == "interrupted" end)
    )
  end

  defp working?(state, turns),
    do:
      Enum.count(StreamState.list(state, "turn-item"), &(&1["type"] == "assistant_message")) ==
        turns

  defp stop(thread_id) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-stop-#{System.unique_integer([:positive])}",
        "threadId" => thread_id
      })
  end

  defp notice?(item, text),
    do: item["type"] == "system_notice" and (item["message"] || "") =~ ~s("#{text}")

  defp create_thread(work) do
    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Late steer",
        "modelSelection" => %{"instanceId" => "pi", "model" => "default"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    thread_id
  end

  defp dispatch(thread_id, message_id, text, mode) do
    command = %{
      "type" => "message.dispatch",
      "commandId" => "cmd-#{message_id}",
      "threadId" => thread_id,
      "messageId" => message_id,
      "text" => text,
      "attachments" => []
    }

    command =
      if mode,
        do: Map.put(command, "dispatchMode", mode),
        else: Map.put(command, "deliveryIntent", "steer")

    Orchestration.dispatch(command)
  end

  # The thread's state once `done?` holds, read again on each of its stream's events.
  defp await(thread_id, done?) do
    state = HalC2.Streams.ensure(thread_id) |> HalC2.Streams.Server.state()

    if done?.(state) do
      state
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await(thread_id, done?)
      after
        @wait -> flunk("the thread never got there: #{inspect(StreamState.list(state, "run"))}")
      end
    end
  end
end
