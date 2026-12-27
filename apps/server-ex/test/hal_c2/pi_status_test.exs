defmodule HalC2.PiStatusTest do
  # What Pi's extensions show with `setStatus` (upstream #23901), beyond the scenarios of
  # `features/providers/pi.feature`.
  use ExUnit.Case, async: false
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Recovery
  alias HalC2.Pi.ExtensionStatus

  @moduletag :tmp_dir
  @fake_pi Path.expand("../support/fake_pi_rpc.py", __DIR__)
  @wait 10_000

  describe "read/1" do
    test "keeps one line of plain text" do
      assert {"k", "red bold next"} =
               read("\e[31mred\e[0m \e]8;;http://x\e\\bold\e]8;;\a\nnext ")
    end

    test "clears a key set to nothing" do
      for text <- [nil, "", " \n ", "\e[0m"], do: assert({"k", nil} = read(text))
      assert {"k", nil} = ExtensionStatus.read(%{"statusKey" => "k"})
    end

    test "ignores what is no status" do
      for key <- [nil, "", "  ", 4, String.duplicate("k", 257)],
          do: assert(:ignore = ExtensionStatus.read(%{"statusKey" => key, "statusText" => "x"}))

      assert :ignore = read(%{"a" => 1})
    end

    test "cuts a long text as clients count it, never inside a character" do
      {"k", text} = read("a" <> String.duplicate("😀", 5_000))
      assert text == "a" <> String.duplicate("😀", 2_047)
    end
  end

  test "put/2 replaces in place, and takes no more keys than a client does" do
    full = ExtensionStatus.put([], for(n <- 1..33, do: {"k#{n}", "t"}))
    assert length(full) == 32
    refute Enum.any?(full, &(&1["key"] == "k33"))

    assert [%{"key" => "k1", "text" => "new"}, %{"key" => "k3"} | _] =
             ExtensionStatus.put(full, [{"k1", "new"}, {"k2", nil}, {"gone", nil}])
  end

  describe "in a thread" do
    setup %{tmp_dir: dir} do
      work = Path.join(dir, "work")
      File.mkdir_p!(work)
      {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
      Application.put_env(:hal_c2, :home, dir)

      pi = Path.join([dir, "bin", "pi"])
      File.mkdir_p!(Path.dirname(pi))
      File.write!(pi, "#!/bin/sh\nFAKE_DIR=#{sh(dir)} exec python3 -u #{sh(@fake_pi)} \"$@\"\n")
      File.chmod!(pi, 0o755)

      File.write!(
        Path.join(dir, "config.json"),
        JSON.encode!(%{
          "version" => "0.84.4",
          "turns" => [
            %{"match" => "exit", "steps" => [%{"exit" => 3}]},
            %{
              "match" => "spin",
              "steps" =>
                for n <- 1..200 do
                  %{"uiEmit" => status("spin", "Frame #{n}")}
                end ++ [%{"text" => "Spun."}]
            }
          ]
        })
      )

      Application.put_env(:hal_c2, :settings_check_ms, nil)
      start_supervised!(HalC2.Settings)
      {settings, version} = HalC2.Settings.get()

      {:ok, _} =
        HalC2.Settings.put(
          Map.put(settings, "providers", %{"pi" => %{"enabled" => true, "binaryPath" => pi}}),
          version
        )

      HalC2.Acp.forget("pi")

      on_exit(fn ->
        Application.delete_env(:hal_c2, :settings_check_ms)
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

      %{work: work}
    end

    test "an extension that redraws its status writes few of them, and the last one", %{
      work: work
    } do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "spin", %{"type" => "queue_after_active"})
      await(thread_id, &(shown(&1) == ["Frame 200"]))
      assert writes(thread_id) <= 5
    end

    test "a status is no activity of the thread", %{work: work} do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
      await(thread_id, &completed?/1)
      before = row(thread_id)
      emit(thread_id, "plan", "Planning")
      await(thread_id, &(shown(&1) == ["Planning"]))

      assert %{"extensionStatuses" => true} = after_status = row(thread_id)
      assert Map.delete(after_status, "extensionStatuses") == before
      emit(thread_id, "plan", nil)
      await(thread_id, &(shown(&1) == []))
      assert row(thread_id) == before
    end

    test "a status still waiting to be written goes with its Pi", %{work: work} do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
      await(thread_id, &completed?/1)
      emit(thread_id, "plan", "One")
      emit(thread_id, "plan", "Two")
      runtime = runtime(thread_id)
      assert %{statuses: [{"plan", "Two"}]} = :sys.get_state(runtime)
      Process.exit(:sys.get_state(runtime).conn, :kill)
      await(thread_id, &(shown(&1) == []))
      assert %{statuses: [], conn: nil} = :sys.get_state(runtime)
      send(runtime, :extension_statuses)
      assert %{status_due: false} = :sys.get_state(runtime)
      assert shown(state(thread_id)) == []
    end

    test "an MC that crashed leaves none for the next one", %{work: work} do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
      await(thread_id, &completed?/1)
      emit(thread_id, "plan", "Planning")
      await(thread_id, &(shown(&1) == ["Planning"]))
      runtime = runtime(thread_id)
      ref = Process.monitor(runtime)
      Process.exit(runtime, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}, @wait
      assert shown(state(thread_id)) == ["Planning"]
      assert %{"extensionStatuses" => true} = row(thread_id)
      Recovery.run()
      assert shown(state(thread_id)) == []
    end

    test "a state from before statuses still takes them", %{work: work} do
      thread_id = create_thread(work)
      {:ok, _} = dispatch(thread_id, "m1", "hello", %{"type" => "queue_after_active"})
      await(thread_id, &completed?/1)
      runtime = runtime(thread_id)
      :sys.suspend(runtime)

      :sys.replace_state(runtime, fn state ->
        state |> Map.drop([:statuses, :status_due]) |> Map.put(:v, 14)
      end)

      :ok = :sys.change_code(runtime, HalC2.Pi.ThreadRuntime, nil, [])
      :sys.resume(runtime)
      emit(thread_id, "plan", "Planning")
      await(thread_id, &(shown(&1) == ["Planning"]))
    end
  end

  defp read(text), do: ExtensionStatus.read(%{"statusKey" => "k", "statusText" => text})

  defp status(key, text),
    do: %{"method" => "setStatus", "statusKey" => key, "statusText" => text}

  # As the thread's Pi says it.
  defp emit(thread_id, key, text) do
    runtime = runtime(thread_id)
    %{conn: conn} = :sys.get_state(runtime)
    event = {:notification, "extension_ui_request", status(key, text)}
    send(runtime, {:json_rpc, conn, event})
  end

  defp runtime(thread_id) do
    [{runtime, _}] = Registry.lookup(HalC2.Pi.Registry, thread_id)
    runtime
  end

  defp completed?(state),
    do: Enum.map(StreamState.list(state, "run"), & &1["status"]) == ["completed"]

  defp shown(state) do
    for session <- StreamState.list(state, "provider-session"),
        %{"text" => text} <- session["extensionStatuses"] || [],
        do: text
  end

  defp state(thread_id), do: HalC2.Streams.state(thread_id)

  # How many of the stream's patches set the statuses.
  defp writes(thread_id) do
    receive do
      {:hal_c2_stream, ^thread_id, event} ->
        count = if inspect(event, limit: :infinity) =~ "extensionStatuses", do: 1, else: 0
        count + writes(thread_id)
    after
      0 -> 0
    end
  end

  # The stream puts its row after a debounce, which the flush skips.
  defp row(thread_id) do
    :ok = HalC2.Streams.flush_shell(thread_id)
    {_kind, row} = HalC2.Shell.row(node(), thread_id)
    row
  end

  defp create_thread(work) do
    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Statuses",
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
