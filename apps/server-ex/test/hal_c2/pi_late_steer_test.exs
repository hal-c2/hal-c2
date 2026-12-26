defmodule HalC2.PiLateSteerTest do
  # hal-c2#3431, found by `prop/hal_c2/pi_steer_prop_test.exs` (`steer_late_stop`): a Stop
  # waits only `:pi_stop_wait_ms` for Pi to answer the steers out, so one whose input
  # handling took longer joined Pi's queue after the Stop's `clear_queue`, and the aborted
  # run went on to it.
  use ExUnit.Case, async: false
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Recovery
  alias HalC2.Pi.ThreadRuntime
  alias HalC2.Subprocess.Durable

  @moduletag :tmp_dir
  @fake_pi Path.expand("../support/fake_pi_rpc.py", __DIR__)
  @wait 10_000
  @png <<137, 80, 78, 71, 13, 10, 26, 10>>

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
          %{
            "match" => "after the stop",
            "steps" => [%{"text" => "Using staging."}, %{"waitAbort" => true}]
          },
          %{"match" => "compact after", "compactAfter" => 600, "steps" => [%{"text" => "Done."}]},
          %{"match" => "work", "steps" => [%{"text" => "Working on it."}, %{"waitAbort" => true}]}
        ],
        "rejectWhileCompacting" => true,
        "rejectPrompts" => ["no model for this"]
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
      for key <- ~w(settings_check_ms pi_stop_wait_ms pi_steer_answer_ms)a,
          do: Application.delete_env(:hal_c2, key)

      HalC2.Acp.forget("pi")
      Recovery.leaving(false)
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

  # hal-c2#3502 (1): Pi answered the stopped turn's steer only once it settled, idle, so
  # the steer started a run of its own, shown as Pi waking by itself. The fake takes a
  # steer saying "after the stop" so. Pi stops that run as it starts, and the stopped
  # turn names the steer, as one the clear takes is.
  test "a steer Pi takes idle after the stopped turn ended is stopped and named in that turn",
       %{work: work, dir: dir} do
    thread_id = create_thread(work)
    text = "after the stop: use the staging database"
    stopped = steer_and_stop(thread_id, text)

    state =
      await(
        thread_id,
        &Enum.any?(StreamState.list(&1, "turn-item"), fn item ->
          notice?(item, text) and item["status"] == "completed"
        end)
      )

    assert [%{"status" => "completed", "runId" => ^stopped}] =
             Enum.filter(StreamState.list(state, "turn-item"), &notice?(&1, text))

    # The steer's run is over: the next message is a turn of its own, and Pi's run of
    # the steer showed nowhere.
    {:ok, _} = dispatch(thread_id, "m3", "please work on", %{"type" => "queue_after_active"})
    state = await(thread_id, &working?(&1, 2))

    assert [%{"id" => ^stopped}, %{"status" => "running"}] = StreamState.list(state, "run")
    refute Enum.any?(StreamState.list(state, "turn-item"), &(&1["text"] == "Using staging."))
    refute Enum.any?(StreamState.list(state, "message"), &(&1["text"] =~ "continued on its own"))

    log = Path.join(dir, "log.jsonl") |> File.read!() |> HalC2.Test.Jsonl.decode()
    assert Enum.any?(log, &(&1["accepted"] == text and &1["idle"]))
    assert 2 == Enum.count(log, &match?(%{"recv" => %{"type" => "abort"}}, &1))

    stop(thread_id)
  end

  # hal-c2#3502 (2): what a late steer's clear took of the running turn's steers went
  # back to Pi as text only. The fake queues a steer saying "after a steer" right
  # behind the next steer it queues, so the clear takes both.
  test "a running turn's steer a late steer's clear took goes back to Pi with its images",
       %{work: work, dir: dir} do
    thread_id = create_thread(work)
    late = "after a steer: use the staging database"
    stopped = steer_and_stop(thread_id, late)
    {:ok, _} = dispatch(thread_id, "m3", "please work on", %{"type" => "queue_after_active"})
    await(thread_id, &working?(&1, 2))

    text = "queue it: look at this"
    {:ok, _} = dispatch(thread_id, "m4", text, nil, [upload_png()])

    state =
      await(
        thread_id,
        &Enum.any?(StreamState.list(&1, "turn-item"), fn item -> notice?(item, late) end)
      )

    assert [%{"runId" => ^stopped}] =
             Enum.filter(StreamState.list(state, "turn-item"), &notice?(&1, late))

    # Stopping the turn finds the steer back in Pi's queue, after its requeue. Pi has it
    # with the line naming where its image is saved.
    stop(thread_id)
    named? = &(&1["type"] == "system_notice" and (&1["message"] || "") =~ ~s("#{text}\n))
    state = await(thread_id, &Enum.any?(StreamState.list(&1, "turn-item"), named?))
    assert [%{"runId" => running}] = Enum.filter(StreamState.list(state, "turn-item"), named?)
    assert running != stopped
    log = Path.join(dir, "log.jsonl") |> File.read!() |> HalC2.Test.Jsonl.decode()

    assert [sent, requeued] =
             for(
               %{"recv" => %{"message" => message} = prompt} <- log,
               String.starts_with?(message, text),
               do: prompt
             )

    assert [%{"type" => "image", "mimeType" => "image/png", "data" => data}] = sent["images"]
    assert data == Base.encode64(@png)
    assert requeued["images"] == sent["images"]
    assert requeued["streamingBehavior"] == "steer"
  end

  # hal-c2#3502 (3): a steer Pi did not answer in its budget was dropped, so Pi's late
  # answer went unnoticed and it ran in the next turn.
  test "a steer whose answer timed out and that Pi takes after the stopped turn ended is cleared and named",
       %{work: work, dir: dir} do
    Application.put_env(:hal_c2, :pi_steer_answer_ms, 200)
    thread_id = create_thread(work)
    text = "after the turn: use the staging database"
    {:ok, _} = dispatch(thread_id, "m1", "please work", %{"type" => "queue_after_active"})
    await(thread_id, &working?(&1, 1))

    # The steer's caller hears `:held` once its budget is over, before the Stop.
    assert {:ok, _} = dispatch(thread_id, "m2", text, nil)
    stop(thread_id)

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

    assert [%{"runId" => ^stopped}] =
             Enum.filter(StreamState.list(state, "turn-item"), &notice?(&1, text))

    log = Path.join(dir, "log.jsonl") |> File.read!() |> HalC2.Test.Jsonl.decode()
    assert Enum.any?(log, &(&1["cleared"] == [text]))
    refute Enum.any?(log, &(&1["delivered"] == text))
    stop(thread_id)
  end

  # hal-c2#3502 (4): an adopt forgot the stopped turn's late steers, so Pi's answer to
  # one after an MC restart went unnoticed, and Pi ran it in the next turn.
  test "a stopped turn's late steer Pi takes after an MC restart is cleared and named",
       %{work: work, dir: dir} do
    durable_programs()
    thread_id = create_thread(work)
    text = "after the turn: use the staging database"
    stopped = steer_and_stop(thread_id, text)
    restart(thread_id)
    {:ok, _} = dispatch(thread_id, "m3", "please work on", %{"type" => "queue_after_active"})

    state =
      await(thread_id, fn state ->
        working?(state, 2) and Enum.any?(StreamState.list(state, "turn-item"), &notice?(&1, text))
      end)

    assert [%{"runId" => ^stopped}] =
             Enum.filter(StreamState.list(state, "turn-item"), &notice?(&1, text))

    log = Path.join(dir, "log.jsonl") |> File.read!() |> HalC2.Test.Jsonl.decode()
    assert Enum.any?(log, &(&1["cleared"] == [text]))
    refute Enum.any?(log, &(&1["delivered"] == text))
    stop(thread_id)
  end

  # hal-c2#4060: Pi compacts after a turn, so the next prompt waits in the runtime, and a
  # stop finds it there.
  test "a turn stopped while its prompt waits for Pi's compaction says Pi never got it",
       %{work: work, dir: dir} do
    thread_id = create_thread(work)
    queue = %{"type" => "queue_after_active"}
    {:ok, _} = dispatch(thread_id, "m1", "compact after this", queue)
    ended = &Enum.map(StreamState.list(&1, "run"), fn run -> run["status"] end)
    await(thread_id, &(ended.(&1) == ["completed"]))

    {:ok, _} = dispatch(thread_id, "m2", "please work", queue)
    await(thread_id, &(ended.(&1) == ["completed", "running"]))
    [{runtime, _}] = Registry.lookup(HalC2.Pi.Registry, thread_id)
    assert :sys.get_state(runtime).prompt_held == :unsent

    stop(thread_id)
    state = await(thread_id, &(ended.(&1) == ["completed", "interrupted"]))
    assert [nil, true] = Enum.map(StreamState.list(state, "run"), & &1["unsent"])

    log = Path.join(dir, "log.jsonl") |> File.read!() |> HalC2.Test.Jsonl.decode()
    refute Enum.any?(log, &match?(%{"recv" => %{"message" => "please work" <> _}}, &1))
  end

  # hal-c2#4185: the turn fails, and Pi still never took its message.
  for {how, text} <- [
        {"Pi rejects", "no model for this"},
        {"Pi ends before it takes", "please work"},
        {"Pi could not start for", "please work"}
      ] do
    test "a message #{how} goes along with the next one, once", %{work: work, dir: dir} do
      thread_id = create_thread(work)
      first = if unquote(how) =~ "ends", do: "compact after this", else: "say done"
      {:ok, _} = dispatch(thread_id, "m1", first, %{"type" => "queue_after_active"})
      await(thread_id, &(ended(&1) == ["completed"]))
      [{runtime, _}] = Registry.lookup(HalC2.Pi.Registry, thread_id)
      pi = Path.join([dir, "bin", "pi"])

      if unquote(how) =~ "start" do
        :ok = GenServer.call(runtime, :release)
        File.rename!(pi, pi <> "-gone")
      end

      {:ok, _} = dispatch(thread_id, "m2", unquote(text), %{"type" => "queue_after_active"})

      if unquote(how) =~ "ends" do
        await(thread_id, &(ended(&1) == ["completed", "running"]))
        assert %{prompt_held: :unsent, conn: conn} = :sys.get_state(runtime)
        Process.exit(conn, :kill)
      end

      state = await(thread_id, &(ended(&1) == ["completed", "failed"]))
      assert [nil, true] = Enum.map(StreamState.list(state, "run"), & &1["unsent"])
      if unquote(how) =~ "start", do: File.rename!(pi <> "-gone", pi)

      for {id, n} <- [{"m3", 3}, {"m4", 4}] do
        {:ok, _} = dispatch(thread_id, id, "say done", %{"type" => "queue_after_active"})
        await(thread_id, &(length(ended(&1)) == n and List.last(ended(&1)) == "completed"))
      end

      taken = for %{"accepted" => prompt} <- log(dir), do: prompt
      assert [_first, told, _after] = taken
      assert [_, _] = String.split(told, "User: " <> unquote(text))
      refute List.last(taken) =~ unquote(text)
    end
  end

  defp ended(state), do: Enum.map(StreamState.list(state, "run"), & &1["status"])

  defp log(dir), do: Path.join(dir, "log.jsonl") |> File.read!() |> HalC2.Test.Jsonl.decode()

  # Pi outlives its runtime, as across an MC restart, and its watcher looks once a second,
  # so it does not outlive the test by long.
  defp durable_programs do
    Application.put_env(:hal_c2, :durable_programs, true)
    Application.put_env(:hal_c2, :durable_look_seconds, 1)

    on_exit(fn ->
      Application.put_env(:hal_c2, :durable_programs, false)
      Application.delete_env(:hal_c2, :durable_look_seconds)
    end)
  end

  # The MC goes down, leaving Pi running, and the next one adopts it from its checkpoint.
  defp restart(thread_id) do
    [{runtime, _}] = Registry.lookup(HalC2.Pi.Registry, thread_id)
    %{conn: conn} = :sys.get_state(runtime)
    ref = Process.monitor(conn)
    Recovery.leaving(true)
    GenServer.stop(runtime, :shutdown)
    assert_receive {:DOWN, ^ref, :process, _, _}, @wait
    Recovery.leaving(false)
    :ok = ThreadRuntime.adopt(thread_id, Map.fetch!(Durable.survivors_peek(), thread_id))
  end

  # Steers `text` into a new working turn, then stops the turn while Pi has not answered
  # the steer. Returns the stopped run's id once it ended.
  defp steer_and_stop(thread_id, text) do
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
    stopped
  end

  defp upload_png do
    {:ok, %{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}} =
      HalC2.Attachments.create_upload_url(%{
        "name" => "a.png",
        "mimeType" => "image/png",
        "sizeBytes" => byte_size(@png)
      })

    :ok = HalC2.Attachments.store(token, @png)

    %{
      "type" => "image",
      "id" => id,
      "name" => "a.png",
      "mimeType" => "image/png",
      "sizeBytes" => byte_size(@png)
    }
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

  defp dispatch(thread_id, message_id, text, mode, attachments \\ []) do
    command = %{
      "type" => "message.dispatch",
      "commandId" => "cmd-#{message_id}",
      "threadId" => thread_id,
      "messageId" => message_id,
      "text" => text,
      "attachments" => attachments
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
