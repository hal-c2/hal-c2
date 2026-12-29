defmodule HalC2.ClaudeCompactFirstTest do
  # A long idle Claude thread compacts before the user's next message, when they left that
  # on (`compactFirst`): what the MC decides as the message arrives (upstream #16631).
  use ExUnit.Case, async: false

  alias HalC2.Claude.IdleCompaction
  alias HalC2.Orchestration.Compact
  alias HalC2.Projection.JS
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Long idle"
  @hour 3_600_000

  setup %{tmp_dir: dir} do
    World.put_env("FAKE_CLAUDE_COMPACT_FILE", Path.join(dir, "compact"))

    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.providers()
      |> World.launch_on(@thread, "claudeAgent", "hello cache 1h")

    World.await_runs(context, @thread, ["completed"])
    {:ok, context: context, how: Path.join(dir, "compact")}
  end

  test "the compaction starts and the message waits behind it, as one decision",
       %{context: context, how: how} do
    File.write!(how, "hold")
    context = idle(context, 2 * @hour)
    state = World.state(context, @thread)
    command = %{"messageId" => "m1", "text" => "Carry on", "compactFirst" => true}

    decided =
      HalC2.Orchestration.decide_dispatch(state, World.thread_id(context, @thread), command)

    assert {changes, {:ok, %{text: "/compact"}}} = decided

    assert ["Carry on", "/compact"] =
             for({"message", _, %{"s" => %{"text" => text}}} <- changes, do: text)

    send_message(context, "Carry on")

    assert [_, compaction, message] = World.runs(context, @thread)
    assert Compact.idle?(compaction["userMessageId"])
    assert %{"status" => "queued", "queuePosition" => 1} = message
    refute message["queueHeld"]

    assert %{
             "text" => "/compact",
             "createdBy" => "system",
             "idleCompaction" => "onReturn"
           } = message(context, compaction["userMessageId"])

    # The user sent something, so the thread works, on the message they sent.
    assert %{"activityRunStatus" => status, "latestRunId" => latest} = row(context)
    assert status in ~w(starting running)
    assert latest == message["id"]
  end

  # Steered or not, it neither joins the compaction nor stops it, nor passes the message
  # the compaction was made for.
  test "what is sent while it compacts waits behind the message it was made for",
       %{context: context, how: how} do
    File.write!(how, "hold")
    context = idle(context, 2 * @hour)
    send_message(context, "Carry on")
    send_message(context, "And lint", %{"deliveryIntent" => "steer"})
    send_message(context, "And test", %{"deliveryIntent" => "auto"})

    assert [_, compaction | _] = World.runs(context, @thread)
    assert Compact.idle?(compaction["userMessageId"])
    assert compaction["status"] in ~w(starting running)
    assert compaction["steeredByRunId"] == nil

    assert ["Carry on", "And lint", "And test"] =
             for({text, _run} <- World.queued(context, @thread), do: text)
  end

  test "asked again, the message is the one the MC has", %{context: context} do
    context = idle(context, 2 * @hour)
    command = send_message(context, "Carry on")
    assert {:ok, _} = HalC2.Orchestration.dispatch(command)
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    assert ["/compact", "Carry on"] = later_prompts(context)
  end

  test "a compaction that fails leaves its failure, and the message goes with the full history",
       %{context: context, how: how} do
    File.write!(how, "fail")
    context = idle(context, 2 * @hour)
    send_message(context, "Carry on")
    World.await_runs(context, @thread, ["completed", "failed", "completed"])
    assert ["/compact", "Carry on"] = later_prompts(context)

    assert %{"failure" => %{"message" => "Prompt is too long", "code" => "compaction_failed"}} =
             Enum.find(World.entities(context, @thread, "turn-item"), &(&1["type"] == "error"))
  end

  test "nothing is compacted that the user did not leave on, or that the MC finds is not to be",
       %{context: context} do
    context = idle(context, 2 * @hour)
    state = World.state(context, @thread)
    now = System.system_time(:millisecond)
    asked = %{"messageId" => "m1", "compactFirst" => true, "text" => "Carry on"}

    decided =
      &IdleCompaction.before_message(state, Map.merge(asked, &1), &2[:on] || "claudeAgent", now)

    assert %{"messageId" => "idle-compact:return:m1"} = decided.(%{}, [])
    assert decided.(%{"text" => "/compactor is slow"}, []) != nil

    # An older client says nothing of it.
    assert decided.(%{"compactFirst" => nil}, []) == nil
    assert decided.(%{"text" => "/compact"}, []) == nil
    assert decided.(%{"text" => "/compact keep the API notes"}, []) == nil
    assert decided.(%{"freshSession" => true}, []) == nil
    # Handed to another provider, or another account.
    assert decided.(%{}, on: "codex") == nil

    World.update_settings(context, %{"idleCompaction" => "off"})
    assert decided.(%{}, []) == nil
  end

  test "ten minutes are not idle, and a short conversation is not worth it",
       %{context: context} do
    context = idle(context, 10 * 60_000)
    send_message(context, "Carry on, cache 5m")
    World.await_runs(context, @thread, ["completed", "completed"])

    # A cache of minutes says nothing of whether the user is back from a break.
    now = System.system_time(:millisecond)
    assert %{tokens: 140_000, from: from} = IdleCompaction.offer(World.state(context, @thread))
    assert_in_delta from, now + 70 * 60_000, 60_000

    World.finish_turn(context, @thread, "hello")
    assert IdleCompaction.offer(World.state(context, @thread)) == nil
    refute "/compact" in later_prompts(context)
  end

  test "a message that joins a held queue waits there, and nothing is compacted",
       %{context: context} do
    context = idle(context, 2 * @hour)
    # Held since a stop, and passed over by the runs since.
    World.add_message(context, @thread, "user", "Then this", nil, %{"id" => "held"})

    World.add_run(context, @thread, "queued", nil, %{
      "userMessageId" => "held",
      "queueHeld" => true,
      "queuePosition" => 1,
      "startedAt" => nil
    })

    assert IdleCompaction.offer(World.state(context, @thread)) == nil
    send_message(context, "Carry on", %{"dispatchMode" => %{"type" => "queue_after_active"}})
    refute Enum.any?(World.runs(context, @thread), &Compact.idle?(&1["userMessageId"]))
  end

  # Stands in for the plugin host with one notification channel, which tells the test.
  defmodule Channel do
    use GenServer

    def start_link(test), do: GenServer.start_link(__MODULE__, test, name: HalC2.Plugins)
    def init(test), do: {:ok, test}

    def handle_call({:running, "notificationChannel"}, _from, test),
      do: {:reply, [{"channel", __MODULE__, %{test: test}, nil}], test}

    def handle_call(_other, _from, test), do: {:reply, [], test}
    def notify(notification, %{test: test}), do: send(test, {:told, notification}) && :ok
  end

  test "a notification channel is told of the message's turn alone, and of a compaction that failed",
       %{context: context, how: how} do
    for {first, statuses, told} <- [
          {"", ["completed"], ["completed"]},
          {"fail", ["failed"], ["completed", "failed"]}
        ] do
      context = idle(context, 2 * @hour)
      before = Enum.map(World.runs(context, @thread), & &1["status"])
      File.write!(how, first)
      host = start_supervised!({Channel, self()}, id: first)
      send_message(context, "Carry on, cache 1h")
      World.await_runs(context, @thread, before ++ statuses ++ ["completed"])
      turn_told(context)
      assert Enum.sort(heard()) == told
      ref = Process.monitor(host)
      stop_supervised!(first)
      assert_receive {:DOWN, ^ref, :process, _, _}
    end
  end

  test "a client cannot send a compaction as the MC's own", %{context: context} do
    command = fn fields ->
      Map.merge(
        %{
          "type" => "message.dispatch",
          "commandId" => "c-#{System.unique_integer([:positive])}",
          "threadId" => World.thread_id(context, @thread),
          "messageId" => "m-own",
          "text" => "/compact",
          "attachments" => [],
          "dispatchMode" => %{"type" => "start_immediately"}
        },
        fields
      )
    end

    {{:error, error, _}, context} =
      World.dispatch(context, command.(%{"messageId" => Compact.on_return_id("m1")}))

    assert error =~ "only the MC writes"

    {{:ok, _}, context} =
      World.dispatch(context, command.(%{"idleCompaction" => "beforeCacheExpires"}))

    refute Map.has_key?(message(context, "m-own"), "idleCompaction")
    World.await_runs(context, @thread, ["completed", "completed"])
  end

  test "the row says what can be compacted from when, and the account whether to offer it",
       %{context: context} do
    context = idle(context, 2 * @hour)

    assert %{"tokens" => 140_000, "from" => from, "providerInstanceId" => "claudeAgent"} =
             row(context)["compactOffer"]

    assert JS.epoch_ms(from) < System.system_time(:millisecond)
    assert World.provider(context, "claudeAgent")["idleCompaction"] == "onReturn"
    refute Map.has_key?(World.provider(context, "codex"), "idleCompaction")

    World.update_settings(context, %{"idleCompaction" => "off"})
    assert World.provider(context, "claudeAgent")["idleCompaction"] == "off"
  end

  # --- helpers ---------------------------------------------------------------------------

  # As if the thread had done nothing for `ms`: its turn, and the cache it wrote, are older.
  defp idle(context, ms) do
    context = World.backdate_thread(context, @thread, ms)

    for %{"id" => id, "tokenUsage" => %{"promptCacheExpiresAt" => at} = usage} <-
          World.entities(context, @thread, "provider-turn") do
      usage = Map.put(usage, "promptCacheExpiresAt", JS.iso(JS.epoch_ms(at) - ms))
      World.put_entity(context, @thread, "provider-turn", id, %{"s" => %{"tokenUsage" => usage}})
    end

    context
  end

  # As a client sends it, the offer left on; answers the command.
  defp send_message(context, text, fields \\ %{}) do
    id = World.thread_id(context, @thread)
    :ok = HalC2.Streams.subscribe(id, self(), nil)

    command =
      Map.merge(
        %{
          "type" => "message.dispatch",
          "commandId" => "c-#{System.unique_integer([:positive])}",
          "threadId" => id,
          "messageId" => "m-#{System.unique_integer([:positive])}",
          "text" => text,
          "attachments" => [],
          "compactFirst" => true,
          "dispatchMode" => %{"type" => "start_immediately"}
        },
        fields
      )

    assert {:ok, _} = HalC2.Orchestration.dispatch(command)
    command
  end

  defp message(context, id),
    do: Enum.find(World.entities(context, @thread, "message"), &(&1["id"] == id))

  defp row(context) do
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, @thread))
    :ok = HalC2.Shell.sync()
    World.row(context, @thread)
  end

  # What follows a turn's end runs in tasks the runtime starts once the end is recorded,
  # each of which may start another.
  defp turn_told(context) do
    [{runtime, _}] =
      Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))

    :sys.get_state(runtime)
    tasks_done()
  end

  defp tasks_done do
    case Task.Supervisor.children(HalC2.Streams.Tasks) do
      [] ->
        :ok

      pids ->
        for pid <- pids do
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, _, _}, HalC2.Test.Wait.ms()
        end

        tasks_done()
    end
  end

  defp heard do
    receive do
      {:told, %{"type" => "turn.finished", "status" => status}} -> [status | heard()]
    after
      0 -> []
    end
  end

  # What Claude got after the thread's first message.
  defp later_prompts(context) do
    context
    |> World.provider_prompts("claudeAgent")
    |> Enum.map(&String.trim(to_string(if(is_map(&1), do: &1["text"], else: &1))))
    |> Enum.drop(1)
  end
end
