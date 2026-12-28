defmodule HalC2.ClaudeLiveSelectionTest do
  # A running Claude session takes a change of model, effort or fast mode live
  # (`HalC2.Claude.LiveSettings`). Regressions found in review of hal-c2/hal-c2#2895.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Build"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    {:ok, context: context}
  end

  # A change that failed left the launch unsure, so an effort may be set that only a
  # new process drops. Sending the same effortless selection again restarted the
  # session and ended the background work: it is refused instead.
  test "an unsure session on a model without an effort keeps its background work",
       %{context: context} do
    gate = Path.join(context.mc.home, "flags-fail")
    World.put_os_env("FAKE_CLAUDE_FLAGS_FAIL", gate)

    # Neither model extends one in the manifest, so each runs by its name, without an
    # effort.
    context = launch(context, "survey in the background", "claude-nova-1", [])
    World.await_runs(context, @thread, ["completed"])
    pid = runtime(context)
    session = :sys.get_state(pid).session
    assert :sys.get_state(pid).launch.effort == nil
    assert background_running?(context)

    File.write!(gate, "")
    send_on(context, "claude-nova-2", ["completed", "failed"])
    assert :sys.get_state(pid).launch[:unsure] == true
    assert last_error(context) =~ "Claude could not take the change"

    send_on(context, "claude-nova-1", ["completed", "failed", "failed"])
    assert last_error(context) =~ "Claude may still run with options from a change"
    assert :sys.get_state(pid).session == session
    assert Process.alive?(session)
    assert background_running?(context)
  end

  # The queued message's pick lives on its run, which the promote never handed the
  # runtime: the running turn kept its model. The made-up Sonnet 5.9 is not in the
  # manifest and runs with Sonnet 5's options (`HalC2.Claude.Provider.launch/3`), at
  # high effort, which the pick keeps (a dropped effort needs a new process). Haiku 5.5
  # needs Claude Code 2.1.293.
  test "a queued message promoted into the running turn switches it to its model",
       %{context: context} do
    File.write!(Path.join(context.fakes.dir, "claude.version"), "2.1.293")
    World.put_os_env("FAKE_CLAUDE_VERSION", "2.1.293")
    World.reset_provider_caches()
    context = running_on(context, "claude-sonnet-5-9", [])
    [active] = World.runs(context, @thread)
    session = :sys.get_state(runtime(context)).session

    World.post_message(context, @thread, "what model are you?", %{
      "modelSelection" => %{
        "instanceId" => "claudeAgent",
        "model" => "claude-haiku-5-5",
        "options" => [%{"id" => "effort", "value" => "high"}]
      }
    })

    World.await_runs(context, @thread, ["running", "queued"])
    [_, queued] = World.runs(context, @thread)

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "queued-message.promote-to-steer",
               "threadId" => World.thread_id(context, @thread),
               "queuedRunId" => queued["id"],
               "targetRunId" => active["id"]
             })

    World.await_runs(context, @thread, ["completed", "cancelled"])
    assert "I am claude-haiku-5-5[1m]" in World.replies(context, @thread)
    assert flag_changes(context) == [%{"model" => "claude-haiku-5-5[1m]"}]
    assert :sys.get_state(runtime(context)).session == session
    # The timeline marks the change on the message it came with.
    assert %{"leave a tool pending" => nil, "what model are you?" => mark} = marks(context)
    assert mark =~ "Haiku 5.5"
  end

  # The marker compared the next message with what the run started on, so it stood above a
  # message that changed nothing (review of hal-c2#4365).
  test "a steer that changes the effort carries the mark, and the next message like it none",
       %{context: context} do
    context = running_on(context, "claude-sonnet-5", effort("high"))
    [%{"id" => run}] = World.runs(context, @thread)

    say(context, "steered", "low", %{
      "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run}
    })

    World.await_runs(context, @thread, ["completed"])
    assert flag_changes(context) == [%{"effortLevel" => "low"}]
    say(context, "the same again", "low")
    World.await_runs(context, @thread, ["completed", "completed"])
    say(context, "and back", "high")
    World.await_runs(context, @thread, ["completed", "completed", "completed"])

    assert marks(context) == %{
             "leave a tool pending" => nil,
             "steered" => "High → Low",
             "the same again" => nil,
             "and back" => "Low → High"
           }
  end

  # Claude Code has no `/goal pause`: the message fails before Claude has it, so the effort
  # it was sent at took no effect, and does with the next one (review of hal-c2#4365).
  test "a message refused before Claude has it leaves the mark to the next one",
       %{context: context} do
    context = launch(context, "hello", "claude-sonnet-5", effort("high"))
    World.await_runs(context, @thread, ["completed"])
    say(context, "/goal pause", "low")
    World.await_runs(context, @thread, ["completed", "failed"])
    say(context, "go on", "low")
    World.await_runs(context, @thread, ["completed", "failed", "completed"])

    assert marks(context) == %{"hello" => nil, "/goal pause" => nil, "go on" => "High → Low"}
  end

  # The fake's Claude Code 2.1.0 is older than Opus 4.8 needs (2.1.154): the running
  # turn is not switched to it, and the next turn says to upgrade.
  test "a running turn is not switched to a model the CLI is too old for",
       %{context: context} do
    context = running_on(context, "claude-sonnet-5", [%{"id" => "effort", "value" => "high"}])
    pid = runtime(context)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.model-selection.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => "claude-opus-4-8",
          "options" => [%{"id" => "effort", "value" => "high"}]
        }
      })

    # The runtime is told without waiting: reading its state waits for it.
    state = :sys.get_state(pid)
    assert flag_changes(context) == []
    refute state.turn.launch.model =~ "opus-4-8"

    # Nor by a steer, which marks no change then.
    [%{"id" => run}] = World.runs(context, @thread)

    World.post_message(context, @thread, "steered", %{
      "modelSelection" => %{
        "instanceId" => "claudeAgent",
        "model" => "claude-opus-4-8",
        "options" => effort("high")
      },
      "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run}
    })

    World.await_runs(context, @thread, ["completed"])
    assert flag_changes(context) == []
    assert marks(context) == %{"leave a tool pending" => nil, "steered" => nil}
    assert [run] = World.runs(context, @thread)
    refute is_map_key(run, "steeredSelection")
  end

  # Claude works in the folder its process started in: a thread moved to another one kept
  # working in the old.
  test "a thread moved to another folder goes on there, on the same conversation",
       %{context: context} do
    context = launch(context, "hello", "claude-nova-1", [])
    World.await_runs(context, @thread, ["completed"])
    before = :sys.get_state(runtime(context))
    [%{"nativeThreadRef" => native}] = provider_threads(context)

    folder = Path.join(context.mc.home, "moved")
    File.mkdir_p!(folder)
    assert {:ok, _} = move(context, folder)
    send_on(context, "claude-nova-1", ["completed", "completed"])

    moved = :sys.get_state(runtime(context))
    assert moved.cwd == folder
    assert moved.session != before.session
    refute Process.alive?(before.session)
    assert [%{"nativeThreadRef" => ^native}] = provider_threads(context)
  end

  test "a change that would end background work is refused and changes nothing",
       %{context: context} do
    high = [%{"id" => "effort", "value" => "high"}]
    context = launch(context, "survey in the background", "claude-nova-1", high)
    World.await_runs(context, @thread, ["completed"])
    pid = runtime(context)
    session = :sys.get_state(pid).session
    # All of the thread but its title, which may still be on its way.
    kept = fn -> context |> World.thread(@thread) |> Map.delete("title") end
    before = kept.()
    refusal = HalC2.Orchestration.Handoff.left_busy_refusal()["message"]

    # Only a new process drops an effort.
    assert {:error, ^refusal} = pick(context, "claude-nova-1", [])
    assert {:error, ^refusal} = move(context, context.mc.home)
    assert kept.() == before

    # Neither does the message that asks for it move the thread, or reach Claude.
    send_on(context, "claude-nova-1", ["completed", "failed"])
    assert World.thread(context, @thread)["modelSelection"]["options"] == high
    assert last_error(context) == refusal

    assert :sys.get_state(pid).session == session
    assert Process.alive?(session)
    assert background_running?(context)

    # One Claude takes as it runs goes through, and keeps the work.
    assert {:ok, _} = pick(context, "claude-nova-2", high)
    assert World.thread(context, @thread)["modelSelection"]["model"] == "claude-nova-2"
    assert :sys.get_state(pid).session == session
    assert background_running?(context)
  end

  # A change of trust needs a new process whatever is picked: refused for the work, the
  # message would leave the old one running under the trust the user took back.
  test "a project marked untrusted has its next message start Claude again, whatever it picks",
       %{context: context} do
    high = [%{"id" => "effort", "value" => "high"}]
    context = launch(context, "survey in the background", "claude-nova-1", high)
    World.await_runs(context, @thread, ["completed"])
    session = :sys.get_state(runtime(context)).session
    assert background_running?(context)
    refute deferred?(context)

    trust(context, false)
    folder = Path.join(context.mc.home, "moved")
    File.mkdir_p!(folder)

    # Only a new process drops an effort, or works in another folder.
    assert {:ok, _} = pick(context, "claude-nova-1", [])
    assert {:ok, _} = move(context, folder)
    send_on(context, "claude-nova-1", ["completed", "completed"])

    state = :sys.get_state(runtime(context))
    assert state.session != session
    refute Process.alive?(session)
    assert {state.launch.trusted, state.launch.effort, state.cwd} == {false, nil, folder}
    assert deferred?(context)
    refute background_running?(context)
  end

  # What the new process started under counts from then on.
  test "the work of a process started under the project's new trust is kept",
       %{context: context} do
    high = [%{"id" => "effort", "value" => "high"}]
    context = launch(context, "hello", "claude-nova-1", high)
    World.await_runs(context, @thread, ["completed"])
    trust(context, false)
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-nova-1", "options" => high}

    World.post_message(context, @thread, "survey in the background", %{
      "modelSelection" => selection
    })

    World.await_runs(context, @thread, ["completed", "completed"])
    assert background_running?(context)
    refusal = HalC2.Orchestration.Handoff.left_busy_refusal()["message"]
    assert {:error, ^refusal} = pick(context, "claude-nova-1", [])
    assert {:error, ^refusal} = move(context, context.mc.home)

    trust(context, true)
    assert {:ok, _} = pick(context, "claude-nova-1", [])
  end

  defp trust(context, trusted) do
    %{id: id} = World.project(context, "shop")

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => id,
        "trusted" => trusted
      })
  end

  # Whether the last Claude started without the repository's configuration.
  defp deferred?(context) do
    argv = for %{"argv" => argv} <- World.provider_log(context, "claude"), do: argv
    ["--setting-sources", "user"] in Enum.chunk_every(List.last(argv), 2, 1, :discard)
  end

  defp move(context, folder) do
    HalC2.Orchestration.dispatch(%{
      "type" => "thread.metadata.update",
      "commandId" => "cmd-#{System.unique_integer([:positive])}",
      "threadId" => World.thread_id(context, @thread),
      "worktreePath" => folder
    })
  end

  defp pick(context, model, options) do
    HalC2.Orchestration.dispatch(%{
      "type" => "thread.model-selection.set",
      "commandId" => "cmd-#{System.unique_integer([:positive])}",
      "threadId" => World.thread_id(context, @thread),
      "modelSelection" => %{
        "instanceId" => "claudeAgent",
        "model" => model,
        "options" => options
      }
    })
  end

  defp provider_threads(context),
    do: StreamState.list(World.stream(context, @thread), "provider-thread")

  defp launch(context, text, model, options) do
    World.launch_on(context, @thread, "claudeAgent", text, %{
      "model" => model,
      "modelSelection" => %{"instanceId" => "claudeAgent", "model" => model, "options" => options}
    })
  end

  # The fake's turn calls Bash and the call runs on.
  defp running_on(context, model, options) do
    context = launch(context, "leave a tool pending", model, options)

    World.await_state(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "command_execution" and &1["status"] == "running")
      )
    end)

    context
  end

  defp effort(level), do: [%{"id" => "effort", "value" => level}]

  defp say(context, text, level, extra \\ %{}) do
    selection = %{
      "instanceId" => "claudeAgent",
      "model" => "claude-sonnet-5",
      "options" => effort(level)
    }

    World.post_message(context, @thread, text, Map.put(extra, "modelSelection", selection))
  end

  # What the timeline marks as changed above each of the user's messages, or nil.
  defp marks(context) do
    for %{"type" => "user_message"} = item <-
          StreamState.list(World.stream(context, @thread), "turn-item"),
        into: %{},
        do: {item["text"], item["selectionChange"]}
  end

  defp send_on(context, model, statuses) do
    selection = %{"instanceId" => "claudeAgent", "model" => model, "options" => []}
    World.post_message(context, @thread, "and now?", %{"modelSelection" => selection})
    World.await_runs(context, @thread, statuses)
  end

  # The fake's background turn ends with a subagent and a command (bash-1) running.
  defp background_running?(context) do
    state = World.stream(context, @thread)

    match?([%{"status" => "running"}], StreamState.list(state, "subagent")) and
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "command_execution" and &1["nativeItemRef"]["nativeId"] == "bash-1" and
            &1["status"] == "running")
      )
  end

  defp last_error(context) do
    [session] = StreamState.list(World.stream(context, @thread), "provider-session")
    session["lastError"] || ""
  end

  defp flag_changes(context) do
    for %{"in" => %{"type" => "control_request", "request" => request}} <-
          World.provider_log(context, "claude"),
        request["subtype"] == "apply_flag_settings",
        do: request["settings"]
  end

  defp runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    pid
  end
end
