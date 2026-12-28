# `memory.extract` reads a turn's answer through `Host.turn_answer/3`.
for file <- ~w(guard graph memory nodes),
    do: Code.require_file("../../../../plugins/memory/mc/#{file}.ex", __DIR__)

defmodule HalC2.PluginsTurnHooksTest do
  # The plugin hooks on turns (features/plugins/turn-hooks.feature): an extension that
  # hears turns (`observe/2`), one that shapes a new conversation (`shape_run/2`), and
  # the host calls that act on a turn (`Host.steer/4`, `notice/5`, `history/3`), on a
  # fake Claude. The extensions' feeds run as the plugin host runs them, without the
  # rest of the host: their permissions and settings are the settings document's, as the
  # host's are.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{TurnWatch, TurnWriter}
  alias HalC2.Plugins.{Feed, Host}

  @moduletag :tmp_dir
  @fake_claude Path.expand("../support/fake_claude.py", __DIR__)
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)

  # The settings an extension here declares.
  @fields [%{"key" => "mode", "default" => "a", "secret" => false}]

  defmodule Listener do
    @moduledoc false
    # Tells the test what it heard, by its `tag` when it has one, with the settings it
    # heard with; one told to `hold` waits for `:release` before each event. Shapes runs
    # with `shape`, or fails as `shape` says (`feed/4`).
    def observe(event, %{id: id, settings: settings}) do
      %{test: test, tag: tag, hold: hold} = probe(id)

      if hold do
        send(test, {:holding, self()})
        receive do: (:release -> :ok)
      end

      send(test, if(tag, do: {:observed_by, tag, event}, else: {:observed, event}))
      send(test, {:observed_mode, id, settings["mode"]})
    end

    def shape_run(run, %{id: id, settings: settings}) do
      %{test: test, shape: shape} = probe(id)
      send(test, {:shaping, run})

      case shape do
        :raise ->
          raise "no shape"

        # A process the extension linked to dies, and takes the asking process with it.
        :linked_exit ->
          spawn_link(fn -> exit(:boom) end)
          receive do: (:never -> nil)

        :not_json ->
          %{"context" => self()}

        :mode ->
          %{"context" => "mode " <> settings["mode"]}

        shape ->
          shape
      end
    end

    defp probe(id), do: :hal_c2 |> Application.fetch_env!(:turn_hooks_probes) |> Map.fetch!(id)
  end

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :home, dir)

    Application.put_env(:hal_c2, :claude_command, [
      "env",
      "FAKE_CLAUDE_PROMPT_LOG=#{Path.join(dir, "provider.log")}",
      "FAKE_CLAUDE_TRACE=#{Path.join(dir, "trace.log")}",
      "python3",
      "-u",
      @fake_claude
    ])

    Application.put_env(:hal_c2, :codex_command, [
      "env",
      "FAKE_CODEX_TRACE=#{Path.join(dir, "codex.log")}",
      "python3",
      "-u",
      @fake_codex
    ])

    File.write!(Path.join(dir, "config.json"), "{}")
    Application.put_env(:hal_c2, :settings_check_ms, nil)

    on_exit(fn ->
      for key <- ~w(claude_command codex_command settings_check_ms turn_hooks_probes)a,
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(TurnWatch)
    start_supervised!({Registry, keys: :unique, name: HalC2.Plugins.Hooks})
    start_supervised!({Task.Supervisor, name: HalC2.Plugins.Shapes})
    start_supervised!({Registry, keys: :unique, name: HalC2.Claude.Registry}, id: :claude)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry}, id: :codex)
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    %{thread_id: create_thread(work), work: work, dir: dir}
  end

  test "a conversation handed to Codex has the plugins' context and the thread as its history",
       %{thread_id: thread_id, dir: dir} do
    grant(%{"shaper" => ["runs:shape"]})
    feed("shaper", nil, %{"context" => "The shop sells hats."})
    log = Path.join(dir, "requests.log")
    [env | rest] = Application.fetch_env!(:hal_c2, :codex_command)
    Application.put_env(:hal_c2, :codex_command, [env, "FAKE_CODEX_LOG=" <> log | rest])

    {:ok, _} = send_message(thread_id, "m1", "repeat one")
    await_statuses(thread_id, ["completed"])

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "provider.switch",
        "threadId" => thread_id,
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
      })

    {:ok, _} = send_message(thread_id, "m2", "and now?")
    await_statuses(thread_id, ["completed", "completed"])

    asked =
      for line <- File.stream!(log),
          %{"method" => method, "params" => params} <- [JSON.decode!(line)],
          method in ["thread/inject_items", "turn/start"],
          do: params

    assert [%{"items" => items}, %{"input" => [%{"text" => "and now?"}]}] = asked

    assert ["The shop sells hats.", "<external_conversation><conversation_history>" <> _] =
             for(%{"role" => "user", "content" => [%{"text" => text}]} <- items, do: text)
  end

  test "a plugin that hears turns gets a turn's start, its tool call by Claude's name, and its end, in order",
       %{thread_id: thread_id} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")

    {:ok, _} = send_message(thread_id, "m1", "hello")

    assert_receive {:observed, %{"type" => "turn.started"} = started}, 5_000

    assert %{"threadId" => ^thread_id, "provider" => "claudeAgent", "newConversation" => true} =
             started

    run_id = started["runId"]

    assert_receive {:observed, %{"type" => "turn.item", "tool" => "Bash"} = item}, 5_000
    # Its thread's project, so a plugin that heard nothing of the turn knows whose it is.
    assert %{"runId" => ^run_id, "itemType" => "command_execution", "projectId" => "project-1"} =
             item

    assert_receive {:observed,
                    %{"type" => "turn.item", "itemType" => "assistant_message"} = said},
                   5_000

    assert %{"runId" => ^run_id, "text" => "Hello from claude"} = said
    # Each in its place in the thread, given as it started.
    assert is_integer(item["ordinal"]) and said["ordinal"] > item["ordinal"]

    assert_receive {:observed, %{"type" => "turn.finished", "runId" => ^run_id} = finished}, 5_000
    assert finished["status"] == "completed"
    assert is_integer(finished["ordinal"])
  end

  test "a plugin hears a Claude subagent's calls as its parent turn's, marked as a subagent's",
       %{thread_id: thread_id} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")

    {:ok, _} = send_message(thread_id, "m1", "subagent works on: Check the tests")

    assert_receive {:observed, %{"type" => "turn.started", "runId" => run_id}}, 5_000

    assert_receive {:observed, %{"type" => "turn.item", "tool" => "Bash"} = call}, 5_000
    assert %{"threadId" => ^thread_id, "runId" => ^run_id, "subagent" => true} = call
    assert call["projectId"] == "project-1"
    assert %{"itemType" => "command_execution", "input" => "mix test"} = call
    assert_receive {:observed, %{"type" => "turn.finished", "runId" => ^run_id}}, 5_000
    # What the subagent said is no call of its.
    refute_received {:observed, %{"type" => "turn.item", "subagent" => true, "tool" => nil}}
  end

  test "a plugin hears which file a file change wrote, and a long output's or answer's end" do
    item = %{
      "id" => "i1",
      "type" => "file_change",
      "providerToolName" => "Edit",
      "status" => "completed",
      "fileName" => "/r/lib/a.ex",
      "output" => String.duplicate("x", 5_000) <> "tail"
    }

    observed = Orchestration.TurnWriter.observed_item(item)
    assert %{"tool" => "Edit", "path" => "/r/lib/a.ex", "itemType" => "file_change"} = observed
    assert String.length(observed["output"]) == 4_000
    assert String.ends_with?(observed["output"], "tail")
    assert observed["text"] == nil

    said = %{"type" => "assistant_message", "text" => String.duplicate("y", 5_000) <> "end"}
    text = Orchestration.TurnWriter.observed_item(said)["text"]
    assert String.length(text) == 4_000
    assert String.ends_with?(text, "end")
  end

  # hal-c2#1754: a long structured input was its JSON's last 4,000 characters, no JSON.
  test "a plugin can read a long structured input: its long strings keep their start" do
    heard = fn input -> Orchestration.TurnWriter.observed_item(%{"input" => input}) end
    prompt = "Review the parser\n" <> String.duplicate("é and \"quotes\" ", 1_000)
    input = %{"title" => "Parser review", "prompt" => prompt, "n" => 3, "to" => ["a", "b"]}

    assert %{"input" => json, "inputCut" => true} = heard.(input)
    assert String.length(json) <= 4_000

    assert {:ok, %{"title" => "Parser review", "n" => 3, "to" => ["a", "b"]} = read} =
             JSON.decode(json)

    assert String.ends_with?(read["prompt"], "…")
    assert String.starts_with?(prompt, String.trim_trailing(read["prompt"], "…"))
    # It keeps all of the start that fits.
    assert String.length(json) > 3_900

    # Two long strings share what fits.
    json = heard.(%{"a" => prompt, "b" => prompt})["input"]
    assert String.length(json) in 3_900..4_000
    assert %{"a" => same, "b" => same} = JSON.decode!(json)

    short = %{"title" => "Parser review", "prompt" => "Look"}
    assert %{"input" => whole, "inputCut" => false} = heard.(short)
    assert whole == JSON.encode!(short)

    # A command keeps its end, and says it was cut.
    command = "cat > a.py <<'EOF'\n" <> String.duplicate("x = 1\n", 700) <> "EOF\npytest -q"
    assert %{"input" => cut, "inputCut" => true} = heard.(command)
    assert String.length(cut) == 4_000 and String.ends_with?(cut, "pytest -q")
    assert %{"input" => "ls", "inputCut" => false} = heard.("ls")

    # Keys alone past the bound: its JSON's start, still said to be cut.
    keys = Map.new(1..1_000, &{"key#{&1}", &1})
    assert %{"input" => start, "inputCut" => true} = heard.(keys)
    assert String.length(start) == 4_000
    assert String.starts_with?(JSON.encode!(keys), start)
  end

  test "a plugin not granted turns:observe hears nothing of a turn", %{thread_id: thread_id} do
    grant(%{"listener" => ["turns:observe"], "deaf" => []})
    feed("listener")
    deaf = feed("deaf", "deaf")

    {:ok, _} = send_message(thread_id, "m1", "hello")
    assert_receive {:observed, %{"type" => "turn.finished"}}, 5_000

    # Both feeds were sent every event at once; the second has handled them all once
    # it answers.
    :sys.get_state(deaf)
    refute_received {:observed_by, "deaf", _}
  end

  test "a plugin shaping runs puts its context ahead of a new conversation's first message and turns a Claude tool off for the conversation",
       %{thread_id: thread_id, dir: dir} do
    grant(%{"shaper" => ["runs:shape"]})
    feed("shaper", nil, %{"context" => "Keep answers short.", "deniedTools" => ["WebFetch"]})

    {:ok, _} = send_message(thread_id, "m1", "first")

    assert_receive {:shaping,
                    %{"message" => "first", "toolUnit" => "tool", "provider" => "claudeAgent"}},
                   5_000

    await_statuses(thread_id, ["completed"])

    {:ok, _} = send_message(thread_id, "m2", "second")
    await_statuses(thread_id, ["completed", "completed"])
    # Asked once, as the conversation started.
    refute_received {:shaping, _}

    [first, second] = prompts(dir)
    assert first =~ ~r/^Keep answers short\.\s+.*first/s
    refute second =~ "Keep answers short."

    for argv <- launches(dir), do: assert(denied(argv) =~ "WebFetch")
  end

  test "a Claude tool a plugin turned off does not tell Claude to keep to HAL-C2's workers" do
    mcp = %{url: "http://127.0.0.1:1/mcp", authorization: "Bearer t"}
    note = String.trim(HalC2.Mcp.workers_only_note())
    told? = &(HalC2.Claude.Protocol.cli_args(&1) |> Enum.any?(fn arg -> arg =~ note end))

    refute told?.(mcp: mcp, disallowed_tools: ["WebFetch"], workers_only: false)
    assert told?.(mcp: mcp, disallowed_tools: ["Agent", "WebFetch"], workers_only: true)
  end

  test "a plugin turning Codex's collaboration off starts the native thread without it",
       %{work: work, dir: dir} do
    grant(%{"shaper" => ["runs:shape"]})
    feed("shaper", nil, %{"deniedTools" => ["collaboration", "no-such-capability"]})
    thread_id = create_thread(work, "codex", "gpt-5.4")

    {:ok, _} = send_message(thread_id, "m1", "first")
    assert_receive {:shaping, %{"toolUnit" => "capability", "provider" => "codex"}}, 5_000
    await_statuses(thread_id, ["completed"])

    [start] =
      for line <- File.read!(Path.join(dir, "codex.log")) |> String.split("\n", trim: true),
          %{"in" => %{"method" => "thread/start", "params" => params}} <- [JSON.decode!(line)],
          do: params

    assert %{
             "features" => %{"multi_agent" => false, "multi_agent_v2" => false},
             "include_collaboration_mode_instructions" => false
           } = start["config"]
  end

  # The shape is asked for as the turn starts, before Codex finds the conversation gone.
  test "a conversation Codex starts afresh, because the one to resume was gone, runs with the kept shape without asking",
       %{work: work, dir: dir} do
    grant(%{"shaper" => ["runs:shape"]})
    shape = %{"context" => "Keep answers short.", "deniedTools" => ["collaboration"]}
    feed("shaper", nil, shape)
    thread_id = create_thread(work, "codex", "gpt-5.4")

    {:ok, _} = send_message(thread_id, "m1", "first")
    assert_receive {:shaping, _}, 5_000
    await_statuses(thread_id, ["completed"])

    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    :ok = GenServer.stop(runtime, :shutdown)
    System.put_env("FAKE_CODEX_RESUME_ERROR", "no rollout found for thread id gone")
    on_exit(fn -> System.delete_env("FAKE_CODEX_RESUME_ERROR") end)

    {:ok, _} = send_message(thread_id, "m2", "second")
    await_statuses(thread_id, ["completed", "completed"])
    refute_received {:shaping, _}

    log =
      for line <- File.read!(Path.join(dir, "codex.log")) |> String.split("\n", trim: true),
          do: JSON.decode!(line)

    starts = for %{"in" => %{"method" => "thread/start", "params" => p}} <- log, do: p
    texts = for %{"in" => %{"method" => "turn/start", "params" => p}} <- log, do: JSON.encode!(p)

    given =
      for %{"in" => %{"method" => "thread/inject_items", "params" => p}} <- log,
          do: JSON.encode!(p)

    assert [_, _] = starts
    assert Enum.all?(starts, &(&1["config"]["features"]["multi_agent"] == false))
    assert [first, second] = texts
    assert first =~ "Keep answers short."
    assert second =~ "second"
    # The new one has it in the history it is given ahead of the message.
    assert [history] = given
    assert history =~ "Keep answers short."
  end

  test "a plugin that fails while shaping leaves the conversation as it was",
       %{thread_id: thread_id, dir: dir} do
    grant(%{"shaper" => ["runs:shape"]})
    feed("shaper", nil, :raise)

    {:ok, _} = send_message(thread_id, "m1", "first")
    await_statuses(thread_id, ["completed"])

    assert [prompt] = prompts(dir)
    assert prompt =~ "first"
    for argv <- launches(dir), do: refute(denied(argv) =~ "WebFetch")
  end

  test "a plugin that dies with a process it linked, or answers what is not JSON, is left out of the shape, and the asker lives" do
    grant(%{"good" => ["runs:shape"], "linked" => ["runs:shape"], "bad" => ["runs:shape"]})
    feed("good", nil, %{"context" => "Keep answers short.", "deniedTools" => ["WebFetch"]})
    feed("linked", nil, :linked_exit)
    feed("bad", nil, :not_json)

    # As a turn asks, from a process that does not trap exits.
    {pid, ref} = spawn_monitor(fn -> exit({:shaped, HalC2.Plugins.shape_run(%{})}) end)

    assert_receive {:DOWN, ^ref, :process, ^pid, {:shaped, shape}}, 10_000

    assert %{"context" => "Keep answers short.", "deniedTools" => ["WebFetch"]} = shape
    assert shape["plugins"] == ["good"]
  end

  test "a plugin that missed events hears how many, and how many were still waiting then" do
    grant(%{"slow" => ["turns:observe"]})
    feed("slow", nil, nil, true)
    [{_, %{dropped: dropped}}] = Feed.lookup(:observe)

    HalC2.Plugins.observe(%{"type" => "turn.started", "n" => 1})
    assert_receive {:holding, busy}, 5_000
    HalC2.Plugins.observe(%{"type" => "turn.item", "n" => 2})
    HalC2.Plugins.observe(%{"type" => "turn.item", "n" => 3})
    # As a sender that found the queue full does.
    :counters.add(dropped, 1, 2)

    send(busy, :release)
    assert_receive {:observed, %{"n" => 1} = first}, 5_000
    refute Map.has_key?(first, "dropped")
    assert_receive {:holding, ^busy}, 5_000
    send(busy, :release)
    assert_receive {:observed, %{"n" => 2, "dropped" => 2, "waiting" => 1}}, 5_000
    assert_receive {:holding, ^busy}, 5_000
    send(busy, :release)
    assert_receive {:observed, %{"n" => 3} = last}, 5_000
    refute Map.has_key?(last, "dropped")
  end

  test "a conversation is left unshaped, and the asker lives, while the plugins' shapes cannot be asked" do
    grant(%{"good" => ["runs:shape"]})
    feed("good", nil, %{"context" => "Keep answers short."})
    # The supervisor shapes are asked under is restarting.
    :ok = stop_supervised(HalC2.Plugins.Shapes)

    {pid, ref} = spawn_monitor(fn -> exit({:shaped, HalC2.Plugins.shape_run(%{})}) end)

    assert_receive {:DOWN, ^ref, :process, ^pid, {:shaped, nil}}, 10_000
  end

  test "a plugin hears turns with the settings saved last, after its feed restarts, and is asked to shape with them while its feed is busy" do
    grant(%{"tuned" => ["turns:observe", "runs:shape"]}, %{"tuned" => %{"mode" => "b"}})
    feed("tuned", nil, :mode, true)
    assert %{"context" => "mode b"} = HalC2.Plugins.shape_run(%{})

    # The feed is busy with a turn's event as the user saves.
    HalC2.Plugins.observe(%{"type" => "turn.started"})
    assert_receive {:holding, busy}, 5_000
    grant(%{"tuned" => ["turns:observe", "runs:shape"]}, %{"tuned" => %{"mode" => "c"}})
    assert %{"context" => "mode c"} = HalC2.Plugins.shape_run(%{})
    send(busy, :release)
    assert_receive {:observed_mode, "tuned", "b"}, 5_000

    # Started again, as its supervisor restarts it, it hears with what was saved.
    :ok = stop_supervised({:feed, "tuned"})
    feed("tuned", nil, :mode, true)
    HalC2.Plugins.observe(%{"type" => "turn.started"})
    assert_receive {:holding, restarted}, 5_000
    send(restarted, :release)
    assert_receive {:observed_mode, "tuned", "c"}, 5_000
  end

  test "a conversation a provider started afresh, because the one to resume was gone, is a new one to plugins" do
    resumed = %{native_thread_id: "native-1", fork: nil, fresh: nil}
    refute Orchestration.TurnWriter.new_conversation?(resumed)

    {state, turn} = Orchestration.Handoff.fresh_start(%{fresh_start: true}, resumed)
    refute Map.has_key?(state, :fresh_start)
    assert Orchestration.TurnWriter.new_conversation?(turn)
  end

  test "a plugin hears how a call ended when its turn is stopped, or its runtime dies, before the turn ends",
       %{thread_id: thread_id, work: work} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")

    {:ok, _} = send_message(thread_id, "m1", "leave a tool pending")
    [running] = await_pending(thread_id)
    :ok = HalC2.Claude.ThreadRuntime.interrupt(thread_id, running["id"])

    assert_receive {:observed, %{"type" => "turn.item", "tool" => "Bash"} = stopped}, 5_000
    assert stopped["status"] == "interrupted"
    assert_receive {:observed, %{"type" => "turn.finished", "status" => "interrupted"}}, 5_000

    crashed = create_thread(work)
    {:ok, _} = send_message(crashed, "m1", "leave a tool pending")
    await_pending(crashed)
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, crashed)
    Process.exit(runtime, :kill)

    assert_receive {:observed, %{"type" => "turn.item", "threadId" => ^crashed} = ended}, 5_000
    assert %{"tool" => "Bash", "status" => "failed"} = ended
    assert_receive {:observed, %{"type" => "turn.finished", "threadId" => ^crashed}}, 5_000
  end

  test "a plugin hears a Codex file edit, and reads each Codex turn with the usage it ended with",
       %{work: work} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    thread_id = create_thread(work, "codex", "gpt-5.4")

    {:ok, _} = send_message(thread_id, "m1", "edit a.txt report usage 1000")

    assert_receive {:observed, %{"type" => "turn.item", "itemType" => "file_change"} = edit},
                   5_000

    assert %{"path" => "a.txt", "status" => "completed"} = edit
    assert edit["output"] =~ "+new"
    assert is_integer(edit["ordinal"])

    assert_receive {:observed, %{"type" => "turn.finished"} = finished}, 5_000
    assert %{"usedTokens" => 1000} = finished["tokenUsage"]
    await_statuses(thread_id, ["completed"])

    {:ok, _} = send_message(thread_id, "m2", "report usage 2000")
    await_statuses(thread_id, ["completed", "completed"])

    assert {:ok, [one, two]} = Host.history("listener", thread_id)
    assert one["provider"] == "codex"
    assert %{"usedTokens" => 1000} = one["tokenUsage"]
    assert %{"usedTokens" => 2000} = two["tokenUsage"]
    # A turn's usage carries its time, as the contract has it; Codex's report has none.
    assert is_binary(two["tokenUsage"]["updatedAt"])
    assert is_binary(finished["tokenUsage"]["updatedAt"])
    assert Enum.any?(one["items"], &(&1["itemType"] == "file_change"))
  end

  test "a Codex file edit takes its place in the thread as it starts, not as it ends",
       %{work: work} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    thread_id = create_thread(work, "codex", "gpt-5.4")

    {:ok, _} = send_message(thread_id, "m1", "edit-around a.txt")

    assert_receive {:observed, %{"type" => "turn.item", "itemType" => "command_execution"} = run},
                   5_000

    assert_receive {:observed, %{"type" => "turn.item", "itemType" => "file_change"} = edit},
                   5_000

    assert %{"path" => "a.txt", "status" => "completed"} = edit
    assert is_integer(edit["ordinal"]) and edit["ordinal"] < run["ordinal"]
    assert_receive {:observed, %{"type" => "turn.finished"}}, 5_000
  end

  test "a Codex turn that reports no usage ends with none, not the turn before's",
       %{work: work} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    thread_id = create_thread(work, "codex", "gpt-5.4")

    {:ok, _} = send_message(thread_id, "m1", "report usage 1000")
    assert_receive {:observed, %{"type" => "turn.finished"} = first}, 5_000
    assert %{"usedTokens" => 1000} = first["tokenUsage"]
    await_statuses(thread_id, ["completed"])

    {:ok, _} = send_message(thread_id, "m2", "say hello")
    assert_receive {:observed, %{"type" => "turn.finished"} = second}, 5_000
    assert second["tokenUsage"] == nil
    await_statuses(thread_id, ["completed", "completed"])

    assert {:ok, [one, two]} = Host.history("listener", thread_id)
    assert %{"usedTokens" => 1000} = one["tokenUsage"]
    assert two["tokenUsage"] == nil
  end

  test "an image a Codex subagent makes is a tool call of its own thread, heard as the subagent's",
       %{work: work} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    thread_id = create_thread(work, "codex", "gpt-5.4")
    {:ok, _} = send_message(thread_id, "m1", "spawn a subagent that draws")

    assert_receive {:observed,
                    %{"type" => "turn.item", "itemType" => "image_generation"} = image},
                   5_000

    assert %{"threadId" => ^thread_id, "subagent" => true, "status" => "completed"} = image
    await_statuses(thread_id, ["completed"])

    [%{"childThreadId" => child}] = thread_id |> state() |> StreamState.list("subagent")

    assert [%{"status" => "completed", "input" => %{"prompt" => "a fox"}, "output" => [shown]}] =
             for(
               item <- child |> state() |> StreamState.list("turn-item"),
               item["type"] == "dynamic_tool",
               do: item
             )

    assert %{"type" => "image", "path" => path} = shown
    assert Path.basename(path) == "child-drawing.png"
  end

  test "a plugin hears Codex use the tools no thread shows, its subagents' too, and the thread shows them no more than before",
       %{work: work} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    thread_id = create_thread(work, "codex", "gpt-5.4")

    {:ok, _} = send_message(thread_id, "m1", "use own tools")

    for {type, tool} <- [
          {"image_view", "view_image"},
          {"image_generation", "image_generation"},
          {"collab_tool_call", "wait"}
        ] do
      assert_receive {:observed, %{"type" => "turn.item", "itemType" => ^type} = item}, 5_000
      assert %{"tool" => ^tool, "threadId" => ^thread_id, "status" => "completed"} = item
    end

    assert_receive {:observed, %{"type" => "turn.finished"}}, 5_000
    await_statuses(thread_id, ["completed"])

    {:ok, _} = send_message(thread_id, "m2", "spawn a subagent that views an image")

    assert_receive {:observed, %{"type" => "turn.item", "itemType" => "image_view"} = image},
                   5_000

    assert %{"threadId" => ^thread_id, "subagent" => true, "tool" => "view_image"} = image

    assert_receive {:observed,
                    %{
                      "type" => "turn.item",
                      "itemType" => "collab_tool_call",
                      "tool" => "spawnAgent"
                    }},
                   5_000

    await_statuses(thread_id, ["completed", "completed"])

    shown = thread_id |> state() |> StreamState.list("turn-item") |> Enum.map(& &1["type"])
    assert Enum.all?(~w(image_view collab_tool_call), &(&1 not in shown))
  end

  test "a Codex subagent started before an update in place sets its goal without crashing its thread",
       %{work: work, tmp_dir: dir} do
    gates = Path.join(dir, "gates")
    File.mkdir_p!(gates)

    Application.put_env(:hal_c2, :codex_command, [
      "env",
      "FAKE_CODEX_GATE=#{gates}",
      "python3",
      "-u",
      @fake_codex
    ])

    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    thread_id = create_thread(work, "codex", "gpt-5.4")
    {:ok, _} = send_message(thread_id, "m1", "spawn a subagent that sets a goal")

    # The subagent runs; its handle is the one an MC from before this release made,
    # which had no run in it.
    assert_receive {:observed, %{"type" => "turn.item", "itemType" => "subagent"}}, 5_000
    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)

    :sys.replace_state(runtime, fn state ->
      update_in(state.subagents["native-child-1"].sub, &Map.delete(&1, :run))
    end)

    File.write!(Path.join(gates, "goal"), "")

    assert_receive {:observed, %{"type" => "turn.item", "itemType" => "goal"} = goal}, 5_000
    assert %{"threadId" => ^thread_id, "subagent" => true} = goal
    assert_receive {:observed, %{"type" => "turn.finished"}}, 5_000
    await_statuses(thread_id, ["completed"])
    assert [{^runtime, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
  end

  test "a plugin hears a Codex image that failed as failed",
       %{work: work} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    thread_id = create_thread(work, "codex", "gpt-5.4")

    {:ok, _} = send_message(thread_id, "m1", "make a failing image")

    assert_receive {:observed, %{"type" => "turn.item", "itemType" => "image_generation"} = gen},
                   5_000

    assert gen["status"] == "failed"
    assert_receive {:observed, %{"type" => "turn.finished"}}, 5_000
    await_statuses(thread_id, ["completed"])
  end

  test "a plugin hears a Codex image still generating as its turn ends before the turn ends",
       %{work: work, tmp_dir: dir} do
    gates = Path.join(dir, "gates")
    File.mkdir_p!(gates)

    Application.put_env(:hal_c2, :codex_command, [
      "env",
      "FAKE_CODEX_GATE=#{gates}",
      "python3",
      "-u",
      @fake_codex
    ])

    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    thread_id = create_thread(work, "codex", "gpt-5.4")
    {:ok, _} = send_message(thread_id, "m1", "draw slowly")

    # Its turn ends with the image still generating: its use is the turn's, heard first.
    assert_receive {:observed, %{"type" => "turn.item", "itemType" => "image_generation"} = gen},
                   5_000

    assert %{"threadId" => ^thread_id, "tool" => "image_generation", "status" => "inProgress"} =
             gen

    refute_received {:observed, %{"type" => "turn.finished"}}
    assert_receive {:observed, %{"type" => "turn.finished"}}, 5_000
    await_statuses(thread_id, ["completed"])
    File.write!(Path.join(gates, "image"), "")
  end

  test "a plugin hears no earlier Codex turn's agent call that ends late as this turn's",
       %{work: work} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    thread_id = create_thread(work, "codex", "gpt-5.4")

    # A wait call of an earlier turn ends as this one runs.
    {:ok, _} = send_message(thread_id, "m1", "late collab")
    assert_receive {:observed, %{"type" => "turn.finished"}}, 5_000
    refute_received {:observed, %{"type" => "turn.item", "itemType" => "collab_tool_call"}}
    await_statuses(thread_id, ["completed"])
  end

  test "a plugin hears a Codex collaboration call that failed as failed",
       %{work: work} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    thread_id = create_thread(work, "codex", "gpt-5.4")

    {:ok, _} = send_message(thread_id, "m1", "run a collab call that fails")

    assert_receive {:observed, %{"type" => "turn.item", "itemType" => "collab_tool_call"} = call},
                   5_000

    assert %{"tool" => "wait", "status" => "failed"} = call
    assert_receive {:observed, %{"type" => "turn.finished"}}, 5_000
    await_statuses(thread_id, ["completed"])
  end

  test "a plugin hears and reads the usage a Codex goal's run ended with between Codex's turns",
       %{work: work} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    # Codex does not go on with the goal, so the run ends after the goal's first turn,
    # once the grace is over, with no turn of its own.
    System.put_env("FAKE_CODEX_GOAL_STALL", "1")
    Application.put_env(:hal_c2, :codex_goal_grace_ms, 0)

    on_exit(fn ->
      System.delete_env("FAKE_CODEX_GOAL_STALL")
      Application.delete_env(:hal_c2, :codex_goal_grace_ms)
    end)

    thread_id = create_thread(work, "codex", "gpt-5.4")
    {:ok, _} = send_message(thread_id, "m1", "/goal report usage 1500")

    # Its goal's use, which no thread shows as a call.
    assert_receive {:observed, %{"type" => "turn.item", "itemType" => "goal"} = goal}, 5_000
    assert %{"tool" => "update_goal", "threadId" => ^thread_id} = goal
    assert_receive {:observed, %{"type" => "turn.finished"} = finished}, 5_000
    assert %{"usedTokens" => 1500, "updatedAt" => at} = finished["tokenUsage"]
    assert is_binary(at)
    await_statuses(thread_id, ["completed"])

    assert {:ok, [turn]} = Host.history("listener", thread_id)
    assert %{"usedTokens" => 1500} = turn["tokenUsage"]
  end

  # A background command can end after its turn did, stopped between turns here.
  test "a plugin hears a background command its turn left running end, in the run it ran in",
       %{thread_id: claude, work: work} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")

    codex = create_thread(work, "codex", "gpt-5.4")
    {:ok, _} = send_message(codex, "m1", "start the dev server in the background")
    [%{"id" => codex_run}] = await_statuses(codex, ["completed"])
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => codex})

    assert_receive {:observed,
                    %{"type" => "turn.item", "itemType" => "command_execution"} = stopped},
                   5_000

    assert %{
             "status" => "interrupted",
             "input" => "npm run dev",
             "runId" => ^codex_run,
             "provider" => "codex",
             "projectId" => "project-1"
           } = stopped

    {:ok, _} = send_message(claude, "m1", "background commands: build")
    [%{"id" => claude_run}] = await_statuses(claude, ["completed"])
    {:ok, _} = HalC2.Claude.ThreadRuntime.await_background(claude, ["task-build-1"], true)
    :ok = HalC2.Claude.ThreadRuntime.interrupt(claude, nil)

    assert_receive {:observed,
                    %{"type" => "turn.item", "threadId" => ^claude, "tool" => "Bash"} = ended},
                   5_000

    assert %{
             "status" => "interrupted",
             "runId" => ^claude_run,
             "provider" => "claudeAgent",
             "projectId" => "project-1"
           } = ended
  end

  test "a plugin hears what a Claude edit changed and what a web call searched for" do
    edit = %{"type" => "file_change", "fileName" => "a.ex", "diffStr" => "+new", "input" => nil}
    web = %{"type" => "web_search", "patterns" => ["elixir tasks"], "output" => nil}

    assert %{"output" => "+new", "path" => "a.ex"} = Orchestration.TurnWriter.observed_item(edit)

    # Without a diff it hears what the tool said, and of a failed edit why it failed.
    said = %{"type" => "file_change", "fileName" => "a.ex", "output" => "Updated."}
    failed = %{"type" => "file_change", "diffStr" => "+new", "failure" => "No such file"}
    assert %{"output" => "Updated."} = Orchestration.TurnWriter.observed_item(said)
    assert %{"output" => "No such file"} = Orchestration.TurnWriter.observed_item(failed)
    assert %{"input" => ~s(["elixir tasks"])} = Orchestration.TurnWriter.observed_item(web)
    assert %{"input" => nil} = Orchestration.TurnWriter.observed_item(%{web | "patterns" => []})
  end

  # ACP agents report a tool call's end again with more of its output.
  test "a plugin hears a call end once, though the provider reports its end twice",
       %{thread_id: thread_id} do
    grant(%{"listener" => ["turns:observe"]})
    listener = feed("listener")
    alias Orchestration.TurnWriter

    state =
      %{thread_id: thread_id, turn: %{ids: hook_ids(thread_id)}, items: %{}}
      |> TurnWriter.ensure_item("call-1", :tool, %{"toolName" => "read"})
      |> TurnWriter.finish_item("call-1", "completed", &Map.put(&1, "output", "one"))
      |> TurnWriter.finish_item("call-1", "completed", &Map.put(&1, "output", "one two"))

    assert_receive {:observed, %{"type" => "turn.item", "tool" => "read"} = heard}, 5_000
    assert heard["output"] == "one"
    :sys.get_state(listener)
    refute_received {:observed, %{"type" => "turn.item"}}

    # The thread keeps the later report.
    item_id = state.items["call-1"].id
    assert %{"output" => "one two"} = StreamState.get(state(thread_id), "turn-item")[item_id]
  end

  test "a call ends as the provider said once, for the thread and for the plugins that hear it",
       %{thread_id: thread_id} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    test = self()

    # Applied twice, the output would grow twice.
    grow = fn item ->
      send(test, :applied)
      Map.update!(item, "output", &(&1 <> "!"))
    end

    state =
      %{thread_id: thread_id, turn: %{ids: hook_ids(thread_id)}, items: %{}}
      |> Orchestration.TurnWriter.ensure_item("call-1", :tool, %{"output" => "done"})
      |> Orchestration.TurnWriter.finish_item("call-1", "completed", grow)

    assert_receive {:observed, %{"type" => "turn.item"} = heard}, 5_000
    assert heard["output"] == "done!"
    item_id = state.items["call-1"].id
    assert %{"output" => "done!"} = StreamState.get(state(thread_id), "turn-item")[item_id]
    assert_received :applied
    refute_received :applied
  end

  # Antigravity leaves a subagent batch its completed turn did not end "idle".
  test "a plugin hears and reads a subagent batch its completed turn left idle as completed",
       %{thread_id: thread_id} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    batch = %{"id" => "batch-1", "type" => "subagent", "status" => "idle"}
    state = %{thread_id: thread_id, turn: %{ids: %{run: "run:1"}}}

    :ok = Orchestration.TurnWriter.observe_item(state, "idle", batch)

    assert_receive {:observed, %{"type" => "turn.item", "itemId" => "batch-1"} = heard}, 5_000
    assert heard["status"] == "completed"
    assert Orchestration.TurnWriter.observed_item(batch)["status"] == "completed"
  end

  test "a plugin steers the run it names while it works, and a steer to an ended run is refused and kept nowhere",
       %{thread_id: thread_id, dir: dir} do
    grant(%{"steerer" => ["threads:steer"]})

    {:ok, _} = send_message(thread_id, "m1", "wait m1")
    [running] = await_statuses(thread_id, ["running"])

    assert {:ok, %{"ordinal" => last, "confirmed" => true}} =
             Host.steer("steerer", thread_id, running["id"], "use the cache")

    # The receipt's ordinal is the thread's last place once the provider took it: the
    # steered message's, or an item's after it.
    steered =
      HalC2.Streams.read(thread_id, &HalC2.StreamState.get(&1, "turn-item"))
      |> Map.values()
      |> Enum.find(&(&1["runId"] == running["id"] and &1["text"] == "use the cache"))

    assert steered["ordinal"] <= last
    # The fake answers a steer in the turn it cut short, which then ends.
    [ended] = await_statuses(thread_id, ["completed"])
    assert Enum.any?(prompts(dir), &(&1 =~ "use the cache"))

    assert {:error, _} = Host.steer("steerer", thread_id, ended["id"], "too late")
    missing = "Thread #{thread_id} has no run run:missing."
    assert {:error, ^missing} = Host.steer("steerer", thread_id, "run:missing", "nowhere")
    # Neither queued for a later turn nor kept as a message.
    assert ["completed"] = statuses(thread_id)
    refute Enum.any?(messages(thread_id), &(&1["text"] in ["too late", "nowhere"]))
  end

  test "a steer that names no run is refused, steering nothing and starting no turn",
       %{thread_id: thread_id} do
    grant(%{"steerer" => ["threads:steer"]})

    # Nothing runs: neither a turn started nor a message kept.
    # Refused as the orchestration refuses a steer only for its run that names none.
    for unnamed <- [nil, ""],
        do:
          assert(
            {:error, "A steer meant only for its run must name the run."} =
              Host.steer("steerer", thread_id, unnamed, "unnamed")
          )

    unnamed = %{
      "type" => "message.dispatch",
      "threadId" => thread_id,
      "text" => "unnamed",
      "attachments" => [],
      "createdBy" => "system",
      "creationSource" => "server",
      "deliveryIntent" => "steer",
      "dispatchMode" => %{"type" => "steer_active"},
      "steerOnly" => true
    }

    assert {:error, _} = Orchestration.dispatch(Map.put(unnamed, "commandId", "c1"))
    assert [] = statuses(thread_id)

    # A turn runs: it is not steered.
    {:ok, _} = send_message(thread_id, "m1", "wait m1")
    [_running] = await_statuses(thread_id, ["running"])
    assert {:error, _} = Orchestration.dispatch(Map.put(unnamed, "commandId", "c2"))
    empty = put_in(unnamed, ["dispatchMode", "targetRunId"], "")

    assert {:error, "A steer meant only for its run must name the run."} =
             Orchestration.dispatch(Map.put(empty, "commandId", "c3"))

    assert ["running"] = statuses(thread_id)
    refute Enum.any?(messages(thread_id), &(&1["text"] == "unnamed"))
  end

  test "steering a thread without threads:steer is refused", %{thread_id: thread_id} do
    grant(%{"steerer" => []})
    assert {:error, message} = Host.steer("steerer", thread_id, "run:any", "hi")
    assert message =~ "threads:steer"
  end

  test "a plugin's notice sits in the run it names, offering to stop it; a run the thread lacks is refused",
       %{thread_id: thread_id} do
    grant(%{"noticer" => ["threads:notice"]})
    {:ok, _} = send_message(thread_id, "m1", "wait m1")
    [running] = await_statuses(thread_id, ["running"])

    assert {:ok, item_id} =
             Host.notice("noticer", thread_id, running["id"], "The agent is repeating itself.",
               title: "Loop",
               interrupt: true
             )

    item = state(thread_id) |> StreamState.get("turn-item") |> Map.fetch!(item_id)

    assert %{
             "type" => "system_notice",
             "runId" => run_id,
             "title" => "Loop",
             "message" => "The agent is repeating itself.",
             "pluginId" => "noticer",
             "actions" => ["interrupt"]
           } = item

    assert run_id == running["id"]
    assert {:error, _} = Host.notice("noticer", thread_id, "run:none", "hi")
    :ok = HalC2.Claude.ThreadRuntime.interrupt(thread_id, running["id"])
    await_statuses(thread_id, ["interrupted"])
  end

  test "a plugin asks whether a run it heard start is under way: not once it ended, nor a run the thread lacks",
       %{thread_id: thread_id} do
    grant(%{"reader" => ["turns:observe"]})
    {:ok, _} = send_message(thread_id, "m1", "wait m1")
    [running] = await_statuses(thread_id, ["running"])

    assert Host.run_active?("reader", thread_id, running["id"])
    refute Host.run_active?("reader", thread_id, "run:missing")
    # Without turns:observe a plugin is told nothing of the thread's runs.
    refute Host.run_active?("stranger", thread_id, running["id"])

    :ok = HalC2.Claude.ThreadRuntime.interrupt(thread_id, running["id"])
    await_statuses(thread_id, ["interrupted"])
    refute Host.run_active?("reader", thread_id, running["id"])
  end

  describe "how the latest run of a plugin's own thread went" do
    setup %{thread_id: thread_id} do
      grant(%{"owner" => ["threads:organize"], "other" => ["threads:organize"], "bare" => []})

      # As `Host.launch_thread/4` marks a thread its plugin started.
      {:ok, _} =
        HalC2.Streams.transact(thread_id, :thread, fn state ->
          mark = &Map.put(&1, "plugin", %{"id" => "owner"})
          {[Orchestration.upsert(state, "thread", thread_id, mark)], {:ok, :marked}}
        end)

      :ok
    end

    test "is running until it ends, and told to its own plugin alone", %{thread_id: thread_id} do
      assert Host.thread_run("owner", thread_id) == nil

      {:ok, _} = send_message(thread_id, "m1", "wait m1")
      [run] = await_statuses(thread_id, ["running"])
      assert Host.thread_run("owner", thread_id) == :running
      assert Host.thread_running?("owner", thread_id)
      assert Host.thread_run("other", thread_id) == nil
      assert Host.thread_run("bare", thread_id) == nil

      :ok = HalC2.Claude.ThreadRuntime.interrupt(thread_id, run["id"])
      [%{"completedAt" => at}] = await_statuses(thread_id, ["interrupted"])

      assert {:ended, %{"status" => "interrupted", "endedAt" => ^at} = ended} =
               Host.thread_run("owner", thread_id)

      refute is_map_key(ended, "cutOffBy")
      refute Host.thread_running?("owner", thread_id)
      assert Host.thread_run("other", thread_id) == nil

      # The latest run's end, not an earlier one's.
      {:ok, _} = send_message(thread_id, "m2", "hello")
      await_statuses(thread_id, ["interrupted", "completed"])
      assert {:ended, %{"status" => "completed"} = ended} = Host.thread_run("owner", thread_id)
      assert ended["error"] == nil
    end

    test "has the failure's class, words and reset", %{thread_id: thread_id} do
      {:ok, _} = send_message(thread_id, "m1", "wait m1")
      [run] = await_statuses(thread_id, ["running"])
      reset = "2126-01-01T00:00:00.000Z"

      :ok =
        TurnWriter.abandon(thread_id, run["id"], "failed", %{
          "class" => "usage_limit",
          "message" => "Subscription quota exhausted.",
          "resetAt" => reset
        })

      assert {:ended,
              %{
                "status" => "failed",
                "errorClass" => "usage_limit",
                "error" => "Subscription quota exhausted.",
                "resetAt" => ^reset
              }} = Host.thread_run("owner", thread_id)
    end

    test "has the words of a failure that has no more", %{thread_id: thread_id} do
      {:ok, _} = send_message(thread_id, "m1", "wait m1")
      [run] = await_statuses(thread_id, ["running"])
      :ok = TurnWriter.abandon(thread_id, run["id"], "failed", "Your account is suspended.")

      assert {:ended, %{"status" => "failed", "error" => "Your account is suspended."}} =
               Host.thread_run("owner", thread_id)
    end

    test "has the failure of a run its provider never started", %{thread_id: thread_id} do
      {:ok, _} = send_message(thread_id, "m1", "wait m1")
      [run] = await_statuses(thread_id, ["running"])

      {:ok, _} =
        HalC2.Streams.transact(thread_id, :thread, fn state ->
          unstarted = &Map.merge(&1, %{"status" => "starting", "startedAt" => nil})
          {[Orchestration.upsert(state, "run", run["id"], unstarted)], {:ok, :unstarted}}
        end)

      assert Host.thread_run("owner", thread_id) == :running
      :ok = TurnWriter.abandon(thread_id, run["id"], "failed", "Not signed in.")
      assert %{"startedAt" => nil} = state(thread_id) |> StreamState.fetch("run", run["id"])

      assert {:ended, %{"status" => "failed", "error" => "Not signed in."}} =
               Host.thread_run("owner", thread_id)
    end

    test "says when the MC cut it off", %{thread_id: thread_id} do
      {:ok, _} = send_message(thread_id, "m1", "wait m1")
      await_statuses(thread_id, ["running"])
      Orchestration.Recovery.settle(thread_id)

      assert {:ended, %{"cutOffBy" => "restart"}} = Host.thread_run("owner", thread_id)
    end
  end

  test "a plugin reads the turns a thread ran, oldest first, each with its calls",
       %{thread_id: thread_id} do
    grant(%{"reader" => ["turns:observe"]})

    {:ok, _} = send_message(thread_id, "m1", "one")
    await_statuses(thread_id, ["completed"])
    {:ok, _} = send_message(thread_id, "m2", "two")
    [first, second] = await_statuses(thread_id, ["completed", "completed"])

    assert {:ok, [one, two]} = Host.history("reader", thread_id)
    assert one["runId"] == first["id"] and two["runId"] == second["id"]
    assert Enum.any?(one["items"], &(&1["tool"] == "Bash"))

    assert {:ok, [^two]} = Host.history("reader", thread_id, limit: 1)
    assert {:error, {:gone, _}} = Host.history("reader", "thread-none")

    # Moved to another MC, the thread may come back with its turns: it is away.
    moved = %{"mc" => "elsewhere@host", "label" => "Elsewhere", "at" => "2026-11-09T00:00:00Z"}

    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"thread", thread_id, %{"s" => %{"movedTo" => moved}}}
      ])

    assert {:error, {:away, _}} = Host.history("reader", thread_id)

    # A deleted thread runs no more turns: it is gone, not unreadable.
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => thread_id})
    assert {:error, {:gone, _}} = Host.history("reader", thread_id)
  end

  test "a plugin reads where a thread came from, kept once the thread is gone, and whether it runs",
       %{thread_id: thread_id} do
    grant(%{"reader" => ["turns:observe"], "stranger" => []})
    {:ok, _} = send_message(thread_id, "m1", "wait m1")
    [run] = await_statuses(thread_id, ["running"])

    top = %{
      "parent" => nil,
      "relationship" => nil,
      "at" => nil,
      "merged" => [],
      "imported" => false,
      "here" => true,
      "running" => true
    }

    assert Host.lineage("reader", thread_id) == {:ok, top}
    :ok = HalC2.Claude.ThreadRuntime.interrupt(thread_id, run["id"])
    await_statuses(thread_id, ["interrupted"])
    assert Host.lineage("reader", thread_id) == {:ok, %{top | "running" => false}}

    for relationship <- ["subagent", "fork"] do
      lineage = %{"parentThreadId" => thread_id, "relationshipToParent" => relationship}
      {:ok, _} = commit_thread(relationship, %{"id" => relationship, "lineage" => lineage})

      from =
        Map.merge(top, %{
          "parent" => thread_id,
          "relationship" => relationship,
          "running" => false
        })

      assert Host.lineage("reader", relationship) == {:ok, from}

      # The memory plugin's versions before `lineage/2` read this alone.
      assert Host.delegated_by("reader", relationship) ==
               {:ok, if(relationship == "subagent", do: thread_id)}

      gone =
        if relationship == "fork",
          do: %{"deletedAt" => "2026-12-26T00:00:00.000Z"},
          else: %{"movedTo" => %{"mc" => "elsewhere@host", "label" => "Elsewhere"}}

      {:ok, _} = commit_thread(relationship, gone)
      assert Host.lineage("reader", relationship) == {:ok, %{from | "here" => false}}
    end

    assert Host.lineage("reader", "thread-none") ==
             {:ok, %{top | "here" => false, "running" => false}}

    assert {:error, message} = Host.lineage("stranger", thread_id)
    assert message =~ "turns:observe"
  end

  test "a plugin reads the turns a rewind dropped apart, but for those a fork copied dropped",
       %{thread_id: thread_id} do
    grant(%{"reader" => ["turns:observe"]})
    {:ok, _} = send_message(thread_id, "m1", "one")
    await_statuses(thread_id, ["completed"])
    {:ok, _} = send_message(thread_id, "m2", "two")
    [first, second] = await_statuses(thread_id, ["completed", "completed"])
    assert {:ok, []} = Host.history("reader", thread_id, dropped: true)

    before = fork(thread_id, second["id"], thread_id <> "-before")
    rolled_back = Map.merge(second, %{"status" => "rolled_back"})

    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [{"run", second["id"], %{"s" => rolled_back}}])

    {:ok, _} = send_message(thread_id, "m3", "three")
    [_, _, third] = await_statuses(thread_id, ~w(completed rolled_back completed))

    ran = fn thread, opts ->
      {:ok, turns} = Host.history("reader", thread, opts)
      Enum.map(turns, & &1["runId"])
    end

    assert ran.(thread_id, []) == [first["id"], third["id"]]
    assert ran.(thread_id, dropped: true) == [second["id"]]

    # Which calls they made, without what the rewind took out of the conversation.
    assert {:ok, [%{"items" => [_ | _] = items}]} =
             Host.history("reader", thread_id, dropped: true)

    for item <- items,
        do: assert(Enum.sort(Map.keys(item)) == ~w(itemId itemType ordinal status tool))

    assert ran.(thread_id, dropped: true, before: second["id"]) == []

    # The fork taken before has it still; one taken since never did, nor has its own fork.
    assert ran.(before, []) == [first["id"], second["id"]]
    since = fork(thread_id, third["id"])

    for fork <- [before, since, fork(since, third["id"])],
        do: assert(ran.(fork, dropped: true) == [])
  end

  test "a plugin reads where a fork was taken, and which forks a thread's runs took back",
       %{thread_id: thread_id} do
    grant(%{"reader" => ["turns:observe"]})
    {:ok, _} = send_message(thread_id, "m1", "one")
    await_statuses(thread_id, ["completed"])
    {:ok, _} = send_message(thread_id, "m2", "two")
    [first, _second] = await_statuses(thread_id, ["completed", "completed"])

    fork = fork(thread_id, first["id"])
    assert {:ok, %{"at" => 1, "merged" => []}} = Host.lineage("reader", fork)
    {:ok, _} = send_message(fork, "m3", "three")
    await_statuses(fork, ["completed", "completed"])

    :ok =
      HalC2.Orchestration.Fork.merge_back(%{
        "commandId" => "merge-1",
        "sourceThreadId" => fork,
        "targetThreadId" => thread_id,
        "sourcePoint" => %{"type" => "latest_stable"}
      })

    # Until a run takes it, the thread has nothing of the fork.
    assert {:ok, %{"merged" => []}} = Host.lineage("reader", thread_id)
    {:ok, _} = send_message(thread_id, "m4", "four")
    third = thread_id |> await_statuses(~w(completed completed completed)) |> List.last()

    assert {:ok, %{"merged" => merged}} = Host.lineage("reader", thread_id)
    took = %{"thread" => fork, "runId" => third["id"], "ordinal" => 3, "dropped" => false}
    assert merged == [took]

    rolled_back = Map.merge(third, %{"status" => "rolled_back"})
    rewound = [{"run", third["id"], %{"s" => rolled_back}}]
    {:ok, _} = HalC2.Streams.commit(thread_id, :thread, rewound)
    assert {:ok, %{"merged" => merged}} = Host.lineage("reader", thread_id)
    assert merged == [%{took | "dropped" => true}]
  end

  test "a plugin hears that a conversation was handed the thread's earlier one, and that others were not",
       %{thread_id: thread_id} do
    grant(%{"listener" => ["turns:observe"]})
    feed("listener")
    codex = %{"instanceId" => "codex", "model" => "gpt-5.4"}

    {:ok, _} = send_message(thread_id, "m1", "one")
    assert %{"newConversation" => true, "handedHistory" => false} = observed_start(thread_id)
    [first] = await_statuses(thread_id, ["completed"])
    {:ok, _} = send_message(thread_id, "m2", "two")
    assert %{"newConversation" => false, "handedHistory" => false} = observed_start(thread_id)
    await_statuses(thread_id, ["completed", "completed"])

    # A fork, on a provider that did not run its source, so it cannot fork its conversation.
    fork = fork(thread_id, first["id"])
    {:ok, _} = send_message(fork, "m3", "three", codex)
    assert %{"newConversation" => true, "handedHistory" => true} = observed_start(fork)
    await_statuses(fork, ["completed", "completed"])
    {:ok, _} = send_message(fork, "m4", "four", codex)
    assert %{"newConversation" => false, "handedHistory" => false} = observed_start(fork)

    # The thread itself, on another provider than it ran on.
    {:ok, _} = send_message(thread_id, "m5", "five", codex)
    assert %{"newConversation" => true, "handedHistory" => true} = observed_start(thread_id)
    await_statuses(thread_id, ["completed", "completed", "completed"])
  end

  test "a turn whose provider could not open the conversation it was carried says what the new one was handed" do
    carried = %{carried: true, driver: "claudeAgent"}

    for {fallback, handed?} <- [{"The thread so far.", true}, {nil, false}] do
      turn = %{text: "next", native_thread_id: nil, fork: Map.put(carried, :fallback, fallback)}
      turn = Orchestration.Handoff.not_carried(turn)
      assert turn.handed_history == handed?
      assert Orchestration.TurnWriter.new_conversation?(turn)
      assert turn.text == if(handed?, do: "The thread so far.\n\nnext", else: "next")
    end

    # What it was handed may be a note about the move alone (`Handoff.plan/6` says so; a
    # turn planned before an upgrade of the MC in place does not).
    note = Map.merge(carried, %{fallback: "You were moved.", handed_history: false})
    turn = Orchestration.Handoff.not_carried(%{text: "next", native_thread_id: nil, fork: note})
    assert %{handed_history: false, text: "You were moved.\n\nnext"} = turn
  end

  test "a plugin reads a turn's answer, until its thread moves away or is deleted",
       %{thread_id: thread_id} do
    grant(%{"reader" => ["turns:observe"]})

    {:ok, _} = send_message(thread_id, "m1", "one")
    [run] = await_statuses(thread_id, ["completed"])

    assert {:ok, answer} = Host.turn_answer("reader", thread_id, run["id"])
    assert answer != ""
    assert {:ok, ""} = Host.turn_answer("reader", thread_id, "run:missing")
    assert {:error, {:gone, _}} = Host.turn_answer("reader", "thread-none", run["id"])

    moved = %{"mc" => "elsewhere@host", "label" => "Elsewhere", "at" => "2026-11-09T00:00:00Z"}

    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"thread", thread_id, %{"s" => %{"movedTo" => moved}}}
      ])

    assert {:error, {:away, _}} = Host.turn_answer("reader", thread_id, run["id"])

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => thread_id})
    assert {:error, {:gone, _}} = Host.turn_answer("reader", thread_id, run["id"])
  end

  # Regression (review of #3023): a thread deleted or moved between its turn and
  # `memory.extract` failed the run with "The node answered {:error, {:gone, ...}}".
  test "memory.extract skips a turn whose thread is gone before it reads the answer",
       %{thread_id: thread_id} do
    grant(%{"memory" => ["turns:observe"]})
    alias HalC2Plugins.Memory.Nodes.Extract

    {:ok, _} = send_message(thread_id, "m1", "one")
    [run] = await_statuses(thread_id, ["completed"])
    turn = %{"event" => %{"runId" => run["id"]}, "thread" => %{"threadId" => thread_id}}

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => thread_id})

    assert {:ok, %{"skipped" => %{"reason" => reason}}} = Extract.run(turn, %{}, %{})
    assert reason == "#{thread_id} was deleted."

    gone = put_in(turn, ["thread", "threadId"], "thread-none")

    assert {:ok, %{"skipped" => %{"reason" => "There is no thread thread-none."}}} =
             Extract.run(gone, %{}, %{})
  end

  # Regression (review of #3023): a turn event that carried its text skipped the thread
  # read, so a turn of a thread deleted or moved since was still extracted.
  test "memory.extract skips a turn that carries its text once its thread moved away or was deleted",
       %{thread_id: thread_id} do
    grant(%{"memory" => ["turns:observe"]})
    alias HalC2Plugins.Memory.Nodes.Extract

    {:ok, _} = send_message(thread_id, "m1", "one")
    [run] = await_statuses(thread_id, ["completed"])

    turn = %{
      "event" => %{"runId" => run["id"], "text" => "remember: the build uses mise"},
      "thread" => %{"threadId" => thread_id}
    }

    moved = %{"mc" => "elsewhere@host", "label" => "Elsewhere", "at" => "2026-11-09T00:00:00Z"}

    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"thread", thread_id, %{"s" => %{"movedTo" => moved}}}
      ])

    assert {:ok, %{"skipped" => %{"reason" => reason}}} = Extract.run(turn, %{}, %{})
    assert reason == "#{thread_id} is on another machine."

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => thread_id})

    assert {:ok, %{"skipped" => %{"reason" => reason}}} = Extract.run(turn, %{}, %{})
    assert reason == "#{thread_id} was deleted."
  end

  # Regression (review of #4119): the plugin goes on with a conversation it hears was
  # handed the thread's earlier one, so it still knew a run a rewind had dropped from it.
  test "a turn rewound since it ended has no answer to read, and memory.extract skips it",
       %{thread_id: thread_id} do
    grant(%{"reader" => ["turns:observe"], "memory" => ["turns:observe"]})
    alias HalC2Plugins.Memory.Nodes.Extract

    {:ok, _} = send_message(thread_id, "m1", "one")
    await_statuses(thread_id, ["completed"])
    {:ok, _} = send_message(thread_id, "m2", "two")
    [first, second] = await_statuses(thread_id, ["completed", "completed"])
    rewound = [{"run", second["id"], %{"s" => Map.put(second, "status", "rolled_back")}}]
    {:ok, _} = HalC2.Streams.commit(thread_id, :thread, rewound)

    assert {:ok, answer} = Host.turn_answer("reader", thread_id, first["id"])
    assert answer != ""

    assert Host.turn_answer("reader", thread_id, second["id"]) ==
             {:error, {:gone, "The turn was rewound."}}

    # Whether the event carried its text or the node reads it, as the turn ended completed.
    for text <- [%{}, %{"text" => "remember: the build uses mise"}] do
      event = Map.merge(%{"runId" => second["id"], "status" => "completed"}, text)
      turn = %{"event" => event, "thread" => %{"threadId" => thread_id}}

      assert {:ok, %{"skipped" => %{"reason" => "The turn was rewound."}}} =
               Extract.run(turn, %{}, %{})
    end
  end

  test "a plugin reads an older turn's calls after they went cold" do
    grant(%{"reader" => ["turns:observe"]})
    Application.put_env(:hal_c2, :stream_hot_items, 2)
    on_exit(fn -> Application.delete_env(:hal_c2, :stream_hot_items) end)

    {:ok, _} = HalC2.Streams.commit("th-cold", :thread, [{"thread", "th-cold", %{"s" => %{}}}])

    for i <- 1..6 do
      run = "r#{i}"

      item =
        &{"turn-item", "#{run}-i#{&1}",
         %{"s" => %{"runId" => run, "ordinal" => &1, "type" => "command_execution"}}}

      {:ok, _} =
        HalC2.Streams.commit("th-cold", :thread, [
          {"run", run, %{"s" => %{"id" => run, "ordinal" => i, "status" => "running"}}},
          item.(1),
          item.(2)
        ])

      {:ok, _} =
        HalC2.Streams.commit("th-cold", :thread, [
          {"run", run, %{"s" => %{"status" => "completed"}}}
        ])
    end

    stream = HalC2.Streams.state("th-cold")
    refute HalC2.StreamState.get(stream, "turn-item")["r1-i1"]

    assert {:ok, turns} = Host.history("reader", "th-cold")
    assert Enum.map(turns, &length(&1["items"])) == [2, 2, 2, 2, 2, 2]
    assert {:ok, [first]} = Host.history("reader", "th-cold", before: "r2")
    assert [%{"itemType" => "command_execution"}, _] = first["items"]
  end

  test "a plugin reads each turn with the provider it ran on, and the turns before one it heard of late",
       %{thread_id: thread_id} do
    grant(%{"reader" => ["turns:observe"]})

    {:ok, _} = send_message(thread_id, "m1", "one")
    await_statuses(thread_id, ["completed"])
    {:ok, _} = send_message(thread_id, "m2", "two")
    await_statuses(thread_id, ["completed", "completed"])
    {:ok, _} = send_message(thread_id, "m3", "wait m3")
    [first, second, working] = await_statuses(thread_id, ["completed", "completed", "running"])

    assert {:ok, [one, two]} = Host.history("reader", thread_id, before: working["id"])
    assert one["runId"] == first["id"] and two["runId"] == second["id"]
    assert one["provider"] == "claudeAgent" and two["provider"] == "claudeAgent"

    # The cutoff comes before the limit: the turn before `second`, not the newest.
    assert {:ok, [^one]} = Host.history("reader", thread_id, before: second["id"], limit: 1)
    assert {:ok, []} = Host.history("reader", thread_id, before: first["id"])
    assert {:ok, [^one, ^two]} = Host.history("reader", thread_id, before: "run:none")

    :ok = HalC2.Claude.ThreadRuntime.interrupt(thread_id, working["id"])
    await_statuses(thread_id, ["completed", "completed", "interrupted"])
  end

  test "a plugin reads a thread's turns forwards, a page after the last",
       %{thread_id: thread_id} do
    grant(%{"reader" => ["turns:observe"]})

    {:ok, _} = send_message(thread_id, "m1", "one")
    await_statuses(thread_id, ["completed"])
    {:ok, _} = send_message(thread_id, "m2", "two")
    await_statuses(thread_id, ["completed", "completed"])
    {:ok, _} = send_message(thread_id, "m3", "wait m3")
    [first, second, working] = await_statuses(thread_id, ["completed", "completed", "running"])

    assert {:ok, [one]} = Host.history("reader", thread_id, after: nil, limit: 1)
    assert one["runId"] == first["id"]
    # A turn under way is not among them, nor is it a cut.
    assert {:ok, [two]} = Host.history("reader", thread_id, after: first["id"], limit: 1)
    assert two["runId"] == second["id"]
    assert {:ok, []} = Host.history("reader", thread_id, after: second["id"])
    assert {:ok, [^one, ^two]} = Host.history("reader", thread_id, after: "run:none")

    :ok = HalC2.Claude.ThreadRuntime.interrupt(thread_id, working["id"])
    await_statuses(thread_id, ["completed", "completed", "interrupted"])
  end

  test "a plugin lists a project's threads on this MC, oldest first, those deleted left out",
       %{thread_id: first, work: work} do
    grant(%{"reader" => ["turns:observe"]})
    second = create_thread(work)
    deleted = create_thread(work)
    {:ok, _} = send_message(second, "m1", "hello")
    await_statuses(second, ["completed"])
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => deleted})
    for id <- [first, second, deleted], do: :ok = HalC2.Streams.flush_shell(id)

    assert {:ok, [one, two]} = Host.project_threads("reader", "project-1")
    assert one["id"] == first and two["id"] == second
    assert one["latestUserMessageAt"] == nil and is_binary(two["latestUserMessageAt"])
    assert {:ok, []} = Host.project_threads("reader", "project-none")
    assert {:error, _} = Host.project_threads("stranger", "project-1")
  end

  test "text generation for a plugin reports what the provider said it used, or an estimate" do
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-haiku-5-5"}

    reported = %{
      "inputTokens" => 120,
      "cachedInputTokens" => 100,
      "outputTokens" => 8,
      "costUsd" => 0.001
    }

    assert %{"estimated" => false, "inputTokens" => 120, "model" => "claude-haiku-5-5"} =
             HalC2.TextGeneration.usage(selection, "prompt", %{"a" => "b"}, reported)

    assert %{"estimated" => true, "inputTokens" => 2, "costUsd" => nil} =
             HalC2.TextGeneration.usage(selection, "12345678", %{"a" => "b"}, nil)
  end

  # --- helpers ------------------------------------------------------------------------

  # The ids of a turn that writes items through `Orchestration.TurnWriter` directly.
  defp hook_ids(thread_id) do
    %{
      thread: thread_id,
      run: "run:1",
      root_node: "node:root",
      provider_thread: "provider-thread:opencode:#{thread_id}",
      driver: "opencode"
    }
  end

  # Grants each extension its permissions, with the settings `saved` for it.
  defp grant(grants, saved \\ %{}) do
    {settings, version} = HalC2.Settings.get()

    plugins =
      Map.new(grants, fn {id, granted} ->
        {id, %{"enabled" => true, "granted" => granted, "settings" => saved[id] || %{}}}
      end)

    {:ok, _} = HalC2.Settings.put(Map.put(settings, "plugins", plugins), version, :host)
  end

  # A fork of the thread at `run`, its stream followed.
  defp fork(thread_id, run, fork \\ nil) do
    fork = fork || "#{thread_id}-fork"
    :ok = HalC2.Streams.subscribe(fork, self(), nil)

    :ok =
      HalC2.Orchestration.Fork.fork(%{
        "commandId" => "fork-" <> fork,
        "sourceThreadId" => thread_id,
        "targetThreadId" => fork,
        "sourcePoint" => %{"type" => "run", "runId" => run}
      })

    fork
  end

  # What the feed told of the thread's next turn as it started.
  defp observed_start(thread_id) do
    assert_receive {:observed, %{"type" => "turn.started", "threadId" => ^thread_id} = started},
                   5_000

    started
  end

  defp commit_thread(id, fields),
    do: HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => fields}}])

  # A feed for the extension `id`, as the plugin host starts one; it tells the test
  # process what it heard, by its `tag` when it has one, and shapes runs with `shape`
  # (`Listener`).
  defp feed(id, tag \\ nil, shape \\ nil, hold \\ false) do
    probes = Application.get_env(:hal_c2, :turn_hooks_probes, %{})
    probe = %{test: self(), tag: tag, shape: shape, hold: hold}
    Application.put_env(:hal_c2, :turn_hooks_probes, Map.put(probes, id, probe))
    start_supervised!({Feed, {id, Listener, @fields}}, id: {:feed, id})
  end

  defp create_thread(work, instance \\ "claudeAgent", model \\ "claude-sonnet-5-5") do
    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Hooks",
        "modelSelection" => %{"instanceId" => instance, "model" => model},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    thread_id
  end

  defp send_message(thread_id, message_id, text, selection \\ nil) do
    command = %{
      "type" => "message.dispatch",
      "threadId" => thread_id,
      "messageId" => message_id,
      "text" => text,
      "attachments" => [],
      "dispatchMode" => %{"type" => "queue_after_active"}
    }

    Orchestration.dispatch(
      if(selection, do: Map.put(command, "modelSelection", selection), else: command)
    )
  end

  # The text of each message the fake Claude was sent, steers included.
  defp prompts(dir) do
    for line <- File.read!(Path.join(dir, "provider.log")) |> String.split("\n", trim: true),
        do: JSON.decode!(line)
  end

  # The argv of each launch of the fake Claude.
  defp launches(dir) do
    for line <- File.read!(Path.join(dir, "trace.log")) |> String.split("\n", trim: true),
        %{"argv" => argv} <- [JSON.decode!(line)],
        do: argv
  end

  defp denied(argv) do
    case Enum.drop_while(argv, &(&1 != "--disallowedTools")) do
      [_, tools | _] -> tools
      _ -> ""
    end
  end

  defp state(thread_id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

  defp messages(thread_id), do: thread_id |> state() |> StreamState.list("message")

  defp statuses(thread_id) do
    thread_id
    |> state()
    |> StreamState.list("run")
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(& &1["status"])
  end

  # The thread's running run, once its Bash call is running.
  defp await_pending(thread_id) do
    pending? = fn ->
      thread_id
      |> state()
      |> StreamState.list("turn-item")
      |> Enum.any?(&(&1["providerToolName"] == "Bash" and &1["status"] == "running"))
    end

    if pending?.() do
      await_statuses(thread_id, ["running"])
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_pending(thread_id)
      after
        5_000 -> flunk("no Bash call ever ran in #{thread_id}")
      end
    end
  end

  defp await_statuses(thread_id, statuses) do
    runs = thread_id |> state() |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

    if Enum.map(runs, & &1["status"]) == statuses do
      runs
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_statuses(thread_id, statuses)
      after
        5_000 ->
          flunk("runs never reached #{inspect(statuses)}, at #{inspect(statuses(thread_id))}")
      end
    end
  end
end
