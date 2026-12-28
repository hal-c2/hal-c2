defmodule HalC2.Steps.Timeline.ClaudeSubagents do
  @moduledoc """
  Steps for the scenarios of `features/timeline/plans-and-subagents.feature` about the
  subagents Claude runs itself and the workflows it launches: what a thread's lineage
  says of them, and what a stop of one ends.

  A turn of the fake Claude stays open, and the steps play Claude's side of it. The
  lineage is read as a client reads it, from a snapshot of the thread's stream.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Claude thread"
  @working ~w(pending queued running waiting)
  # When Claude queued the workflow's agents, in its milliseconds.
  @queued 1_790_000_000_000
  @minute 60_000

  # --- a workflow in the lineage -----------------------------------------------------------

  step "Claude runs a workflow with two phases", context do
    context = workflow(context)

    progress(
      context,
      [
        %{"type" => "workflow_phase", "index" => 0, "title" => "Read"},
        %{"type" => "workflow_phase", "index" => 1, "title" => "Write"},
        agent(0, "researcher", %{
          "phaseIndex" => 0,
          "promptPreview" => "Look it up",
          "startedAt" => @queued + @minute,
          "tokens" => 1_200,
          "toolCalls" => 3,
          "durationMs" => 5_000
        }),
        agent(1, "writer", %{
          "phaseIndex" => 1,
          "promptPreview" => "Write it down",
          "state" => "queued"
        })
      ],
      %{"total_tokens" => 1_500, "tool_uses" => 4, "duration_ms" => 65_000}
    )

    context
  end

  step "the user opens the thread's lineage", context do
    Map.put(context, :lineage, lineage(context))
  end

  step "the workflow shows each phase with its members, their status, counts and elapsed time",
       context do
    assert %{"status" => "running", "workflow" => record} = context.lineage
    assert %{"totalTokens" => 1_500, "toolCalls" => 4, "durationMs" => 65_000} = record

    assert [{"Read", [researcher]}, {"Write", [writer]}] =
             for(
               phase <- record["phases"],
               do:
                 {phase["title"],
                  Enum.filter(record["agents"], &(&1["phaseIndex"] == phase["index"]))}
             )

    assert %{
             "label" => "researcher",
             "state" => "running",
             "totalTokens" => 1_200,
             "toolCalls" => 3,
             "durationMs" => 5_000
           } = researcher

    assert researcher["startedAt"] == @queued + @minute
    assert %{"label" => "writer", "state" => "queued"} = writer
    context
  end

  step "a queued member stays pending and its timer starts only when it starts running",
       context do
    assert %{"status" => "pending", "startedAt" => nil} = member(context, "writer")
    refute Map.has_key?(recorded(context, "writer"), "startedAt")

    started = @queued + 2 * @minute
    progress(context, [agent(1, "writer", %{"startedAt" => started})])

    assert %{"status" => "running"} = writer = member(context, "writer")
    assert ms(writer["startedAt"]) == started
    assert %{"state" => "running", "startedAt" => ^started} = recorded(context, "writer")
    context
  end

  step "opening a member shows its original prompt and its final answer", context do
    writes(context, 0, [reply("r1", "It is in notes.md")])
    progress(context, [agent(0, "researcher", %{"state" => "done"})])
    await_member(context, "researcher", "completed")

    assert [{"user_message", "Look it up"}, {"assistant_message", "It is in notes.md"}] =
             opened(context, "researcher")

    context
  end

  step "Claude ran a workflow whose members have finished", context do
    context = workflow(context)

    ran = [
      agent(0, "researcher", %{"model" => "claude-haiku-4-5"}),
      agent(1, "writer", %{"model" => "claude-opus-4-6"})
    ]

    progress(context, ran)
    writes(context, 0, [reply("r1", "Found it", %{"effort" => "low"}, %{"speed" => "standard"})])
    writes(context, 1, [reply("w1", "Wrote it", %{"effort" => "max"}, %{"speed" => "fast"})])
    progress(context, Enum.map(ran, &Map.put(&1, "state", "done")))
    says(context, notice("task-flow-1", "completed"))
    for title <- ~w(researcher writer), do: await_member(context, title, "completed")
    assert %{"status" => "completed"} = lineage(context)
    context
  end

  step "the user opens the workflow's members", context do
    Map.put(context, :members, lineage(context)["workflow"]["agents"])
  end

  step "each member shows the model, effort and speed it ran with", context do
    assert [
             {"researcher", "completed", "claude-haiku-4-5", "low", "standard"},
             {"writer", "completed", "claude-opus-4-6", "max", "fast"}
           ] =
             for(
               member <- context.members,
               do:
                 {member["label"], member["state"], member["model"], member["effort"],
                  member["speed"]}
             )

    context
  end

  # --- a member's answer so far ------------------------------------------------------------

  step "Claude runs a workflow with a member still running", context do
    context = workflow(context)
    progress(context, [agent(0, "researcher", %{"promptPreview" => "Look it up"})])
    context
  end

  step "the member has written part of its answer", context do
    writes(context, 0, [reply("r1", "It is in notes.md")])
    context
  end

  step "the member's thread shows the answer so far after its prompt", context do
    await_opened(context, "researcher", [
      {"user_message", "Look it up"},
      {"assistant_message", "It is in notes.md"}
    ])

    assert %{"status" => "running"} = member(context, "researcher")
    context
  end

  step "the answer so far grows as the member writes more", context do
    writes(context, 0, [reply("r2", "Checking the date")])

    await_opened(context, "researcher", [
      {"user_message", "Look it up"},
      {"assistant_message", "It is in notes.md"},
      {"assistant_message", "Checking the date"}
    ])

    context
  end

  step "when the member finishes, its final answer takes the place of the answer so far",
       context do
    writes(context, 0, [reply("r3", "In notes.md, since May")])

    done = %{"state" => "done", "resultPreview" => "In notes.md"}
    progress(context, [agent(0, "researcher", done)])
    await_member(context, "researcher", "completed")

    assert member(context, "researcher")["result"] == "In notes.md, since May"
    # Its last word is that answer, and the start of it Claude reported is not shown too.
    shown = opened(context, "researcher")
    assert List.last(shown) == {"assistant_message", "In notes.md, since May"}
    assert length(shown) == 4
    context
  end

  # --- when a member finished --------------------------------------------------------------

  step "a Claude workflow member waited 2 minutes to start and then worked for 1 minute",
       context do
    context = workflow(context)
    progress(context, [agent(0, "researcher", %{"state" => "queued"})])
    progress(context, [agent(0, "researcher", %{"startedAt" => @queued + 2 * @minute})])
    context
  end

  step "the member finishes", context do
    progress(context, [
      agent(0, "researcher", %{
        "state" => "done",
        "startedAt" => @queued + 2 * @minute,
        "lastProgressAt" => @queued + 3 * @minute
      })
    ])

    await_member(context, "researcher", "completed")
    context
  end

  step "the lineage shows it finished 3 minutes after it was queued, when it last reported progress",
       context do
    record = recorded(context, "researcher")
    assert record["completedAt"] - record["queuedAt"] == 3 * @minute
    assert record["startedAt"] - record["queuedAt"] == 2 * @minute
    member = member(context, "researcher")
    assert ms(member["completedAt"]) == @queued + 3 * @minute
    assert ms(member["startedAt"]) == @queued + 2 * @minute
    context
  end

  step "a member that is retried does not keep its first attempt's finish time", context do
    again = %{"attempt" => 2, "queuedAt" => @queued + 4 * @minute}
    progress(context, [agent(0, "researcher", again)])

    assert %{"state" => "running", "attempt" => 2} = record = recorded(context, "researcher")
    refute Map.has_key?(record, "completedAt")
    assert %{"status" => "running", "completedAt" => nil} = member(context, "researcher")

    done = %{"state" => "done", "lastProgressAt" => @queued + 6 * @minute}
    progress(context, [agent(0, "researcher", Map.merge(again, done))])
    await_member(context, "researcher", "completed")
    assert ms(member(context, "researcher")["completedAt"]) == @queued + 6 * @minute
    context
  end

  # --- a workflow that ends early ----------------------------------------------------------

  step "Claude runs a workflow with members still running", context do
    context |> workflow() |> with_members()
  end

  step "the user stops the workflow from the thread's lineage", context do
    ends(context, %{"task-flow-1" => %{"status" => "stopped", "summary" => "Stopped"}})
    {reply, context} = stop(context, lineage(context))
    assert {:ok, %{"sequence" => _}} = reply
    assert stops_asked(context) == ["task-flow-1"]
    context
  end

  step "every member and its thread read as stopped", context do
    assert %{"status" => "cancelled", "workflow" => %{"agents" => agents}} = lineage(context)
    assert Enum.map(agents, & &1["state"]) == ["cancelled", "cancelled", "cancelled"]

    for title <- ~w(researcher writer reviewer) do
      await_member(context, title, "cancelled")
      %{"childThreadId" => child} = member(context, title)
      assert at_work(child) == []
      # The call it was in the middle of is no longer running either.
      if title == "researcher",
        do:
          assert(
            [%{"status" => "interrupted"}] = entities(child, "turn-item", "command_execution")
          )
    end

    assert at_work(lineage(context)["childThreadId"]) == []
    context
  end

  step "a user who may not operate the thread sees the workflow's timers but no stop",
       context do
    context = context |> workflow("Another Claude thread") |> with_members()
    client = Mc.connect_as(context.mc, Mc.pair(["orchestration:read"], "Reader"))
    workflow = lineage(context, client)
    assert %{"status" => "running", "startedAt" => <<_::binary>>} = workflow
    assert Enum.any?(workflow["workflow"]["agents"], &is_integer(&1["startedAt"]))

    client = Mc.connect_as(context.mc, Mc.pair(["orchestration:read"], "Reader"))
    {reply, context} = context |> World.put_client("reader", client) |> stop(workflow, "reader")
    assert {:error, _, _} = reply
    refute "task-flow-1" in List.delete(stops_asked(context), "task-flow-1")
    assert %{"status" => "running"} = lineage(context)
    context
  end

  step "the workflow's coordinator fails, the Claude process exits or the MC restarts",
       context do
    says(context, notice("task-flow-1", "failed"))

    exits = context |> workflow("The process exits") |> with_members()
    Process.exit(:sys.get_state(runtime(exits)).session, :kill)
    World.await_runs(exits, exits.current, ["failed"])

    restarts = exits |> workflow("The MC restarts") |> with_members()
    # What the first two left is settled before this one's restart could do it.
    for ended <- [context, exits], do: assert_settled(ended)
    Mc.restart(context.mc)
    Map.put(context, :ended_early, [context, exits, restarts])
  end

  step "no member or member thread is left reading as running", context do
    for ended <- context.ended_early, do: assert_settled(ended)
    context
  end

  # --- one subagent of several -------------------------------------------------------------

  step "a Claude run has two of its own subagents running", context do
    context = turn(context)
    for id <- ~w(survey audit), do: launch(context, id)
    {{:ok, _}, context} = World.send_message(context, @thread, "And then this")
    assert %{"status" => "queued"} = queued(context)
    context
  end

  step "the user stops one of them from the thread's lineage", context do
    ends(context, %{"task-survey" => %{"status" => "stopped", "summary" => "Stopped"}})
    {reply, context} = stop(context, subagent(context, "survey"))
    assert {:ok, %{"sequence" => _}} = reply
    context
  end

  step "that subagent reads as stopped", context do
    assert %{"status" => "cancelled", "completedAt" => <<_::binary>>, "childThreadId" => child} =
             subagent(context, "survey")

    assert at_work(child) == []
    assert %{"status" => "cancelled"} = card(context, "survey")
    context
  end

  step "the Claude run, the other subagent and the thread's queued work keep going", context do
    assert stops_asked(context) == ["task-survey"]
    assert [%{"status" => "running"}, %{"status" => "queued"}] = World.runs(context, @thread)
    refute queued(context)["queueHeld"]
    assert %{"status" => "running", "childThreadId" => child} = subagent(context, "audit")
    # What the other goes on to say is still shown.
    says(context, side("audit", "a1", "Halfway"))
    assert {"assistant_message", "Halfway"} in shown(child)
    says(context, notice("task-audit", "completed"))
    assert %{"status" => "completed"} = subagent(context, "audit")
    context
  end

  step "a Claude subagent finished without HAL-C2 hearing of it", context do
    context = turn(context)
    launch(context, "survey")
    says(context, side("survey", "s1", "All surveyed"))
    # Its parent is done too: nothing but the subagent is left on the thread.
    says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    assert %{"status" => "running"} = subagent(context, "survey")
    context
  end

  step "the user stops it from the thread's lineage", context do
    ends(context, %{"task-survey" => %{"status" => "completed", "summary" => "Surveyed"}})
    {reply, context} = stop(context, subagent(context, "survey"))
    assert {:ok, %{"sequence" => _}} = reply
    context
  end

  step "its card and thread read as finished with Claude's own outcome", context do
    # What Claude says it did, and in its thread its own answer.
    assert %{"status" => "completed", "result" => "Surveyed", "childThreadId" => child} =
             subagent(context, "survey")

    assert %{"status" => "completed", "result" => "Surveyed"} = card(context, "survey")
    assert at_work(child) == []
    assert List.last(shown(child)) == {"assistant_message", "All surveyed"}
    context
  end

  step "a stop Claude does not confirm is not shown as cancelled", context do
    World.put_app_env(:claude_stop_outcome_ms, 100)
    context = turn(context, "Another Claude thread")
    launch(context, "survey")
    ends(context, %{})
    {reply, context} = stop(context, subagent(context, "survey"))

    assert {:error, "Claude subagent Stop was not confirmed by a native outcome.", _} = reply
    assert stops_asked(context) == ["task-survey", "task-survey"]
    assert %{"status" => "running", "completedAt" => nil} = subagent(context, "survey")
    assert %{"status" => "running"} = card(context, "survey")
    context
  end

  # --- the effort a subagent runs at --------------------------------------------------------

  step "a Claude thread runs at high effort", context do
    turn(context)
  end

  step "Claude starts a subagent on a model alias such as {string}",
       %{args: [alias]} = context do
    launch(context, "survey", %{"model" => alias})
    assert effort(context) == nil

    # As the subagent's first reply is on disk, before Claude tells of it.
    transcript = Path.join(context.sessions, "subagents/agent-task-survey.jsonl")
    File.mkdir_p!(Path.dirname(transcript))
    line = reply("s1", "On it", %{"effort" => "high", "isSidechain" => true})
    File.write!(transcript, [JSON.encode!(line), "\n"])
    says(context, side("survey", "s1", "On it"))
    context
  end

  step "the subagent's details show the effort {string}, not the model's default",
       %{args: [effort]} = context do
    # It shows while the subagent works, not only once it ended.
    assert %{"status" => "running"} = subagent(context, "survey")
    assert effort(context) == String.downcase(effort)
    context
  end

  step "the effort stays when the subagent later reports its model under another name",
       context do
    said = put_in(side("survey", "s2", "Done")["message"]["model"], "claude-opus-4-6")
    says(context, said)
    says(context, notice("task-survey", "completed"))
    assert %{"status" => "completed"} = subagent(context, "survey")
    assert effort(context) == "high"

    # Its thread's model under the name Claude reports.
    %{"id" => id, "childThreadId" => child} = subagent(context, "survey")
    sub = %{id: id, child: child, thread: World.thread_id(context, @thread)}
    HalC2.Orchestration.NativeSubagent.reported(sub, %{"model" => "claude-opus-4-6"})
    assert %{"model" => "claude-opus-4-6"} = selection(context)
    assert effort(context) == "high"
    context
  end

  # --- Claude's side ----------------------------------------------------------------------

  # --- the model a subagent runs on ----------------------------------------------------------

  step "a subagent started without a known model", context do
    context = turn(context)
    launch(context, "survey")
    assert subagent(context, "survey")["model"] == nil
    context
  end

  # Each of Claude's replies names the model it came from.
  step "its provider later reports the model it runs on", context do
    says(
      context,
      put_in(side("survey", "s1", "On it")["message"]["model"], "claude-haiku-4-5")
    )

    context
  end

  step "the subagent shows that model instead of {string}", context do
    assert subagent(context, "survey")["model"] == "claude-haiku-4-5"
    assert selection(context)["model"] == "claude-haiku-4-5"
    context
  end

  step "a known model is kept when a later update leaves the model out", context do
    says(context, side("survey", "s2", "Still on it"))
    says(context, notice("task-survey", "completed"))
    assert %{"status" => "completed", "model" => "claude-haiku-4-5"} = subagent(context, "survey")
    assert selection(context)["model"] == "claude-haiku-4-5"
    context
  end

  # A turn of Claude's the steps play, on a thread at high effort.
  defp turn(context, title \\ @thread) do
    dir = context[:claude_config] || Mc.tmp_dir(context.mc, "claude-config")
    stops = Path.join(context.mc.home, "stops")
    World.put_os_env("CLAUDE_CONFIG_DIR", dir)
    World.put_env("FAKE_CLAUDE_STOP_TASKS", stops)
    World.put_app_env(:claude_members_poll_ms, 20)
    World.put_app_env(:claude_transcript_flush_ms, 20)

    context =
      context
      |> World.fake_providers(claude_version: "999.0.0")
      |> World.launch_on(title, "claudeAgent", "wait for the survey", %{
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => "claude-opus-4-6",
          "options" => [%{"id" => "effort", "value" => "high"}]
        }
      })
      |> Map.merge(%{current: title, claude_config: dir, stops: stops})

    World.await_running(context, title)

    # The session it names, which its transcripts are under.
    World.await_value(context, title, fn state ->
      Enum.any?(StreamState.list(state, "provider-thread"), & &1["nativeThreadRef"])
    end)

    session = :sys.get_state(runtime(context)).session_id
    Map.put(context, :sessions, Path.join([dir, "projects", "-work-shop", session]))
  end

  defp workflow(context, title \\ @thread) do
    context = turn(context, title)
    folder = Path.join(context.sessions, "subagents/workflows/wf-1")
    File.mkdir_p!(folder)
    says(context, calls("flow-1", "Workflow", %{}))

    says(
      context,
      Map.merge(task("task_started", "flow-1"), %{
        "task_type" => "local_workflow",
        "workflow_name" => "review-all",
        "description" => "Review every module",
        "is_backgrounded" => true
      })
    )

    ack = %{
      "type" => "tool_result",
      "tool_use_id" => "flow-1",
      "content" => "Workflow launched in background. Task ID: task-flow-1"
    }

    says(context, %{
      "type" => "user",
      "message" => %{"role" => "user", "content" => [ack]},
      "tool_use_result" => %{
        "taskType" => "local_workflow",
        "runId" => "wf-1",
        "transcriptDir" => folder
      }
    })

    Map.put(context, :folder, folder)
  end

  # Two members at work, one of them in the middle of a call, and one still queued.
  defp with_members(context) do
    progress(context, [
      agent(0, "researcher", %{"startedAt" => @queued}),
      agent(1, "writer", %{"startedAt" => @queued}),
      agent(2, "reviewer", %{"state" => "queued"})
    ])

    call = %{
      "type" => "tool_use",
      "id" => "call-1",
      "name" => "Bash",
      "input" => %{"command" => "ls"}
    }

    writes(context, 0, [put_in(reply("r1", "")["message"]["content"], [call])])
    child = member(context, "researcher")["childThreadId"]
    World.await_stream(child, &(at_work_in(&1, ["turn-item"]) != []))
    context
  end

  defp progress(context, agents, usage \\ nil) do
    said = %{"workflow_progress" => agents, "usage" => usage}
    says(context, Map.merge(task("task_progress", "flow-1"), said))
  end

  defp agent(index, label, fields) do
    Map.merge(
      %{
        "type" => "workflow_agent",
        "index" => index,
        "label" => label,
        "state" => "progress",
        "agentId" => "a#{index}",
        "attempt" => 1,
        "queuedAt" => @queued
      },
      fields
    )
  end

  defp launch(context, id, input \\ %{}) do
    input = Map.merge(%{"prompt" => "Do the #{id}", "run_in_background" => true}, input)
    says(context, calls(id, "Agent", input))

    says(
      context,
      Map.merge(task("task_started", id), %{
        "prompt" => "Do the #{id}",
        "task_type" => "local_agent",
        "is_backgrounded" => true
      })
    )
  end

  defp calls(id, name, input) do
    call = %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}
    %{"type" => "assistant", "message" => %{"id" => "m-#{id}", "content" => [call]}}
  end

  # What subagent `id` says, as Claude tells it in the parent's session.
  defp side(id, message, text),
    do: Map.put(reply(message, text), "parent_tool_use_id", id)

  defp reply(id, text, fields \\ %{}, usage \\ %{}) do
    content = [%{"type" => "text", "text" => text}]
    message = %{"id" => id, "role" => "assistant", "content" => content, "usage" => usage}
    Map.merge(%{"type" => "assistant", "uuid" => id, "message" => message}, fields)
  end

  defp task(subtype, id) do
    %{
      "type" => "system",
      "subtype" => subtype,
      "task_id" => "task-#{id}",
      "tool_use_id" => id
    }
  end

  defp notice(task, status) do
    %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => task,
      "status" => status,
      "summary" => "Over"
    }
  end

  # Member `index`'s transcript goes on.
  defp writes(context, index, lines) do
    lines = Enum.map(lines, &[JSON.encode!(&1), "\n"])
    File.write!(Path.join(context.folder, "agent-a#{index}.jsonl"), lines, [:append])
  end

  # Handled once this returns.
  defp says(context, message) do
    pid = runtime(context)
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
    :sys.get_state(pid)
  end

  defp runtime(context) do
    id = World.thread_id(context, context.current)
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, id)
    pid
  end

  # --- the user's stop ---------------------------------------------------------------------

  # What Claude says each task it is asked to stop ended as.
  defp ends(context, ends), do: File.write!(context.stops <> ".ends", JSON.encode!(ends))

  defp stop(context, subagent, client \\ "default") do
    World.dispatch(
      context,
      %{
        "type" => "subagent.stop",
        "threadId" => World.thread_id(context, context.current),
        "runId" => subagent["runId"],
        "subagentId" => subagent["id"]
      },
      client
    )
  end

  defp stops_asked(context),
    do: context.stops |> File.read!() |> String.split("\n", trim: true)

  # --- the threads -------------------------------------------------------------------------

  # The thread's one workflow.
  defp lineage(context, client \\ nil) do
    [workflow] =
      for ["subagent", _, %{"nativeTaskId" => "task-flow-1"} = subagent] <-
            read(context, World.thread_id(context, context.current), client),
          do: subagent

    workflow
  end

  defp recorded(context, title),
    do: Enum.find(lineage(context)["workflow"]["agents"], &(&1["label"] == title))

  defp member(context, title) do
    [member] =
      for ["subagent", _, %{"title" => ^title} = subagent] <-
            read(context, lineage(context)["childThreadId"]),
          do: subagent

    member
  end

  defp await_member(context, title, status) do
    World.await_stream(lineage(context)["childThreadId"], fn state ->
      Enum.any?(
        StreamState.list(state, "subagent"),
        &(&1["title"] == title and &1["status"] == status)
      )
    end)
  end

  defp opened(context, title), do: shown(member(context, title)["childThreadId"])

  defp await_opened(context, title, items) do
    World.await_stream(member(context, title)["childThreadId"], &(shown_in(&1) == items))
  end

  defp shown(child), do: child |> HalC2.Streams.state() |> shown_in()

  defp shown_in(state) do
    for item <- Enum.sort_by(StreamState.list(state, "turn-item"), & &1["ordinal"]),
        do: {item["type"], item["text"]}
  end

  defp subagent(context, id) do
    context
    |> World.entities(context.current, "subagent")
    |> Enum.find(&(&1["nativeTaskId"] == "task-#{id}"))
  end

  # The subagent's card in its parent's timeline.
  defp card(context, id) do
    %{"id" => subagent} = subagent(context, id)

    context
    |> World.entities(context.current, "turn-item")
    |> Enum.find(&(&1["type"] == "subagent" and &1["subagentId"] == subagent))
  end

  defp queued(context),
    do: Enum.find(World.runs(context, context.current), &(&1["status"] == "queued"))

  defp selection(context) do
    [thread] = entities(subagent(context, "survey")["childThreadId"], "thread")
    thread["modelSelection"]
  end

  defp effort(context) do
    options = selection(context)["options"] || []
    Enum.find_value(options, &(&1["id"] == "effort" && &1["value"]))
  end

  defp entities(thread, kind), do: StreamState.list(HalC2.Streams.state(thread), kind)

  defp entities(thread, kind, type),
    do: Enum.filter(entities(thread, kind), &(&1["type"] == type))

  # What of a thread still reads as being worked on.
  defp at_work(thread), do: at_work_in(HalC2.Streams.state(thread))

  defp at_work_in(state, kinds \\ ~w(run node subagent turn-item)) do
    for kind <- kinds,
        entity <- StreamState.list(state, kind),
        entity["status"] in @working,
        do: {kind, entity["id"]}
  end

  # The workflow ended, and so did each member, in its record and in its thread.
  defp assert_settled(context) do
    thread = World.thread_id(context, context.current)
    ended? = &(at_work_in(&1, ["subagent"]) == [])
    World.await_stream(thread, ended?)
    [%{"childThreadId" => child} = workflow] = entities(thread, "subagent")
    refute Enum.any?(workflow["workflow"]["agents"], &(&1["state"] in @working))
    assert %{"status" => status} = card_of(thread, workflow["id"])
    refute status in @working
    World.await_stream(child, &(at_work_in(&1) == []))
    members = entities(child, "subagent")
    assert length(members) == 3

    for member <- members,
        do: World.await_stream(member["childThreadId"], &(at_work_in(&1) == []))
  end

  defp card_of(thread, subagent),
    do: Enum.find(entities(thread, "turn-item", "subagent"), &(&1["subagentId"] == subagent))

  # A thread as a client that opens it reads it: the snapshot of its stream.
  defp read(context, thread, client \\ nil) do
    shape = %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => thread}
    (client || Mc.connect(context.mc)) |> Mc.sub(1, shape) |> snapshot([])
  end

  defp snapshot(client, rows) do
    {frame, client} = Mc.await(client, &(&1["id"] == 1 and &1["t"] == "snapshot"))
    rows = rows ++ frame["rows"]
    if frame["done"], do: rows, else: snapshot(client, rows)
  end

  defp ms(at) do
    {:ok, at, _} = DateTime.from_iso8601(at)
    DateTime.to_unix(at, :millisecond)
  end
end
