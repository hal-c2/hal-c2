defmodule HalC2.ClaudeWorkflowMembersTest do
  # The agents of a Claude workflow, as the thread's runtime follows them: Claude names
  # them in its progress reports, and the launch's result names the folder of their
  # transcripts. The runtime's timers never fire here; a test sends their messages.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.Recovery
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Review"
  @flow "flow-1"

  setup %{tmp_dir: dir} = tags do
    World.put_os_env("CLAUDE_CONFIG_DIR", dir)
    World.put_env("FAKE_CLAUDE_STOP_TASKS", Path.join(dir, "stops"))
    World.put_app_env(:claude_members_poll_ms, 3_600_000)
    World.put_app_env(:claude_transcript_flush_ms, 3_600_000)

    if tags[:durable] do
      World.put_app_env(:durable_programs, true)
      World.put_app_env(:durable_look_seconds, 1)
      on_exit(fn -> Recovery.leaving(false) end)
    end

    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait for the review")

    World.await_running(context, @thread)
    # The fake's own init has landed.
    World.await_value(context, @thread, fn state ->
      Enum.find(StreamState.list(state, "provider-thread"), & &1["nativeThreadRef"])
    end)

    folder = Path.join([dir, "projects", "-work", "s", "subagents", "workflows", "wf-1"])
    File.mkdir_p!(folder)
    {:ok, context: context, folder: folder}
  end

  test "each member has a thread under the workflow's, which its transcript fills",
       %{context: context, folder: folder} do
    launch(context, folder)

    progress(context, [
      agent(0, "researcher", %{"model" => "claude-haiku-4-5", "promptPreview" => "Look it up"}),
      agent(1, "writer", %{"state" => "start"})
    ])

    # The workflow outlives the turn that launched it.
    claude_says(context, %{"type" => "result", "subtype" => "success"})
    World.await_runs(context, @thread, ["completed"])

    assert %{"status" => "running", "childThreadId" => child} = member(context, "researcher")
    assert %{"status" => "pending"} = member(context, "writer")

    write(folder, 0, [
      %{"type" => "user", "uuid" => "u0", "message" => %{"content" => "Look it up, at length"}},
      line("assistant", "u1", [%{"type" => "thinking", "thinking" => "Where?"}]),
      line("assistant", "u2", [bash("call-1", "ls")])
    ])

    send_and_wait(context, :look_at_members)

    assert shown(child) == [
             {"user_message", "Look it up", "completed"},
             {"reasoning", "Where?", "completed"},
             {"command_execution", "", "running"}
           ]

    write(folder, 0, [
      line("user", "u3", [
        %{"type" => "tool_result", "tool_use_id" => "call-1", "content" => "notes.md"}
      ]),
      line("assistant", "u4", [%{"type" => "text", "text" => "It is in notes.md"}])
    ])

    send_and_wait(context, :look_at_members)

    assert [_, _, {_, "notes.md", "completed"}, {_, "It is in notes.md", "completed"}] =
             shown(child)

    progress(context, [agent(0, "researcher", %{"state" => "done"})])
    # Not before its last words had time to reach the disk.
    assert %{"status" => "running"} = member(context, "researcher")
    write(folder, 0, [line("assistant", "u5", [%{"type" => "text", "text" => "Done"}])])
    send_and_wait(context, {:settle_member, @flow, 0, 1})

    assert %{"status" => "completed", "result" => "Done"} = member(context, "researcher")
    assert List.last(shown(child)) == {"assistant_message", "Done", "completed"}
  end

  test "a transcript outside Claude's own folder is not read, nor one a link leads out to",
       %{context: context, folder: folder, tmp_dir: dir} do
    outside = Path.join(dir, "elsewhere")
    File.mkdir_p!(outside)
    write(outside, 0, [line("assistant", "u1", [%{"type" => "text", "text" => "Private"}])])
    link = Path.join(Path.dirname(folder), "wf-2")
    File.ln_s!(outside, link)

    for {named, n} <- Enum.with_index([outside, link, Path.join(folder, "../../../../../..")]) do
      flow = "flow-#{n}"
      launch(context, named, flow)
      progress(context, [agent(0, "researcher")], nil, flow)
      send_and_wait(context, :look_at_members)
      %{"childThreadId" => child} = member(context, "researcher", flow)
      assert [{"user_message", _, _}] = shown(child)
    end
  end

  test "a member the workflow's end left at work ends with it, after what it said last",
       %{context: context, folder: folder} do
    launch(context, folder)
    progress(context, [agent(0, "researcher")])
    write(folder, 0, [line("assistant", "u1", [bash("call-1", "sleep 60")])])
    send_and_wait(context, :look_at_members)

    notify(context, "stopped")
    assert %{"status" => "cancelled"} = workflow(context)
    assert %{"status" => "running", "childThreadId" => child} = member(context, "researcher")

    write(folder, 0, [line("assistant", "u2", [%{"type" => "text", "text" => "Stopping"}])])
    send_and_wait(context, {:settle_member, @flow, 0, 1})

    assert %{"status" => "cancelled", "result" => "Stopping"} = member(context, "researcher")

    assert [_, {"command_execution", _, "interrupted"}, {_, "Stopping", "completed"}] =
             shown(child)

    # Nothing is kept of a workflow all of whose members ended.
    assert :sys.get_state(runtime(context)).workflows == %{}
  end

  test "a member with no transcript answers with what Claude reported of it",
       %{context: context, folder: folder} do
    launch(context, folder)
    said = %{"state" => "done", "resultPreview" => "Three files"}
    progress(context, [agent(0, "researcher", said)])
    send_and_wait(context, {:settle_member, @flow, 0, 1})

    assert %{"status" => "completed", "result" => result} = member(context, "researcher")
    assert result == "Partial answer from workflow progress:\n\nThree files"
  end

  test "members end at once with the process that ran them", %{context: context, folder: folder} do
    launch(context, folder)
    progress(context, [agent(0, "researcher"), agent(1, "writer")])
    write(folder, 0, [line("assistant", "u1", [bash("call-1", "sleep 60")])])

    Process.exit(:sys.get_state(runtime(context)).session, :kill)
    World.await_runs(context, @thread, ["failed"])

    %{"childThreadId" => child} = workflow(context)

    World.await_stream(child, fn state ->
      Enum.all?(StreamState.list(state, "subagent"), &(&1["status"] not in ~w(pending running)))
    end)

    %{"childThreadId" => child} = member(context, "researcher")
    assert [_, {"command_execution", _, "interrupted"}] = shown(child)
  end

  @tag :durable
  test "members are followed on after the MC restarts, and one that had ended is settled",
       %{context: context, folder: folder} do
    launch(context, folder)
    progress(context, [agent(0, "researcher"), agent(1, "writer", %{"startedAt" => 5})])
    first = line("assistant", "u1", [%{"type" => "text", "text" => "Before"}])
    write(folder, 0, [first])
    send_and_wait(context, :look_at_members)
    progress(context, [agent(1, "writer", %{"state" => "done"})])

    # The old MC's timer went with it: the new one asks again.
    World.put_app_env(:claude_transcript_flush_ms, 0)
    restart(context)
    child = workflow(context)["childThreadId"]
    ended? = &(&1["title"] == "writer" and &1["status"] == "completed")

    World.await_stream(child, fn state ->
      Enum.any?(StreamState.list(state, "subagent"), ended?)
    end)

    write(folder, 0, [line("assistant", "u2", [%{"type" => "text", "text" => "After"}])])
    send_and_wait(context, :look_at_members)

    assert %{"status" => "running", "childThreadId" => child} = member(context, "researcher")
    assert [_, {_, "Before", _}, {_, "After", _}] = shown(child)
  end

  test "the workflow records its phases and members, with their counts, times and what they ran on",
       %{context: context, folder: folder} do
    launch(context, folder)

    progress(
      context,
      [
        %{"type" => "workflow_phase", "index" => 1, "title" => "Write"},
        %{"type" => "workflow_phase", "index" => 0, "title" => "Read"},
        # Scheduled, it has a start only once it names the time.
        agent(1, "writer", %{"state" => "start", "phaseIndex" => 1, "queuedAt" => 1_000}),
        agent(0, "researcher", %{
          "model" => "claude-haiku-4-5",
          "phaseIndex" => 0,
          "phaseTitle" => "Read",
          "queuedAt" => 1_000,
          "startedAt" => 121_000,
          "tokens" => 1_200,
          "toolCalls" => 3,
          # Neither a count nor a time.
          "durationMs" => -1,
          "lastProgressAt" => 130_000
        })
      ],
      %{"total_tokens" => 1_200, "tool_uses" => 3, "duration_ms" => "long"}
    )

    write(folder, 0, [
      reply("m1", %{"effort" => "high"}, %{"speed" => "fast"}),
      # The same reply goes on, and names neither again.
      reply("m1", %{}, %{}),
      reply("m2", %{"effort" => "low", "isApiErrorMessage" => true}, %{})
    ])

    send_and_wait(context, :look_at_members)

    assert %{"name" => "review-all", "totalTokens" => 1_200, "toolCalls" => 3} =
             record = workflow(context)["workflow"]

    refute Map.has_key?(record, "durationMs")
    assert record["runHandles"] == %{"runId" => "wf-1", "transcriptDir" => folder}
    assert Enum.map(record["phases"], & &1["title"]) == ["Read", "Write"]
    researcher = member(context, "researcher")
    writer = member(context, "writer")

    assert record["agents"] == [
             %{
               "index" => 0,
               "label" => "researcher",
               "agentId" => "a0",
               "childThreadId" => researcher["childThreadId"],
               "state" => "running",
               "phaseIndex" => 0,
               "phaseTitle" => "Read",
               "model" => researcher["model"],
               "effort" => "high",
               "speed" => "fast",
               "attempt" => 1,
               "totalTokens" => 1_200,
               "toolCalls" => 3,
               "queuedAt" => 1_000,
               "startedAt" => 121_000
             },
             %{
               "index" => 1,
               "label" => "writer",
               "agentId" => "a1",
               "childThreadId" => writer["childThreadId"],
               "state" => "queued",
               "phaseIndex" => 1,
               "attempt" => 1,
               "queuedAt" => 1_000
             }
           ]

    assert researcher["startedAt"] == "1970-01-01T00:02:01.000Z"
    assert writer["startedAt"] == nil
    progress(context, [agent(1, "writer", %{"startedAt" => 125_000})])
    assert %{"startedAt" => "1970-01-01T00:02:05.000Z"} = member(context, "writer")
  end

  test "a member ended when it last got further, or after the time it took, and a retry has not",
       %{context: context, folder: folder} do
    launch(context, folder)
    ran = %{"startedAt" => 120_000, "tokens" => 9}
    done = Map.merge(ran, %{"state" => "done", "lastProgressAt" => 180_000})
    took = Map.merge(ran, %{"state" => "error", "durationMs" => 50_000})
    progress(context, [agent(0, "researcher", done), agent(1, "writer", took)])

    assert %{"state" => "completed", "completedAt" => 180_000} = recorded(context, 0)
    assert %{"state" => "failed", "completedAt" => 170_000} = recorded(context, 1)
    send_and_wait(context, {:settle_member, @flow, 0, 1})
    assert member(context, "researcher")["completedAt"] == "1970-01-01T00:03:00.000Z"

    progress(context, [agent(0, "researcher", %{"attempt" => 2, "startedAt" => 200_000})])
    again = recorded(context, 0)
    assert %{"state" => "running", "attempt" => 2, "startedAt" => 200_000} = again
    refute Map.has_key?(again, "completedAt") or Map.has_key?(again, "totalTokens")
    assert member(context, "researcher")["completedAt"] == nil
  end

  test "a retry shows nothing twice, nor what its first try ran at",
       %{context: context, folder: folder} do
    launch(context, folder)
    progress(context, [agent(0, "researcher")])
    text = [%{"type" => "text", "text" => "Looking"}]

    # Not read yet as the agent is tried again.
    write(folder, 0, [
      put_in(reply("r1", %{"effort" => "low"}, %{"speed" => "fast"})["message"]["content"], text)
    ])

    progress(context, [agent(0, "researcher", %{"attempt" => 2})])
    send_and_wait(context, :look_at_members)

    assert %{"attempt" => 2, "state" => "running"} = record = recorded(context, 0)
    refute Map.has_key?(record, "effort") or Map.has_key?(record, "speed")
    shown = shown(member(context, "researcher")["childThreadId"])
    assert Enum.count(shown, &match?({"assistant_message", "Looking", _}, &1)) == 1
  end

  test "the record of a workflow ended without its runtime has no agent left running",
       %{context: context, folder: folder} do
    launch(context, folder)
    progress(context, [agent(0, "researcher"), agent(1, "writer", %{"state" => "queued"})])
    id = World.thread_id(context, @thread)

    # Killed, the runtime ends nothing itself.
    pid = runtime(context)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, HalC2.Test.Wait.ms()
    HalC2.Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => id})

    states = for index <- [0, 1], do: recorded(context, index)["state"]
    assert Enum.all?(states, &(&1 in ~w(cancelled interrupted)))
  end

  # Claude has no word for an agent the user's stop cut short but failed.
  test "an agent Claude calls failed as the user stops its workflow was cancelled",
       %{context: context, folder: folder, tmp_dir: dir} do
    launch(context, folder)
    progress(context, [agent(0, "researcher"), agent(1, "writer", %{"state" => "error"})])
    failed = [agent(0, "researcher", %{"state" => "error"})]

    said = [
      %{"subtype" => "task_progress", "workflow_progress" => failed},
      %{"status" => "stopped"}
    ]

    File.write!(Path.join(dir, "stops.ends"), JSON.encode!(%{"task-#{@flow}" => said}))
    %{"id" => id, "threadId" => thread, "runId" => run} = workflow(context)
    stop = %{"type" => "subagent.stop", "threadId" => thread, "runId" => run, "subagentId" => id}

    assert {:ok, _} = HalC2.Orchestration.dispatch(stop)
    assert for(index <- [0, 1], do: recorded(context, index)["state"]) == ~w(cancelled failed)
  end

  test "an agent failed by a stop that is out as the MC updates in place was cancelled",
       %{context: context, folder: folder} do
    stopping(context, folder)
    pid = runtime(context)
    :ok = :sys.suspend(pid)
    :ok = :sys.change_code(pid, HalC2.Claude.ThreadRuntime, nil, nil)
    :ok = :sys.resume(pid)

    progress(context, [agent(0, "researcher", %{"state" => "error"})])
    assert recorded(context, 0)["state"] == "cancelled"
  end

  # Who asked for the stop went with the old MC, so nobody would take it back.
  @tag :durable
  test "an agent that fails once the MC a stop was asked of restarted has failed",
       %{context: context, folder: folder} do
    stopping(context, folder)
    restart(context)
    assert :sys.get_state(runtime(context)).stopping == %{}

    progress(context, [agent(0, "researcher", %{"state" => "error"})])
    assert recorded(context, 0)["state"] == "failed"
  end

  # The user's stop of a workflow with an agent at work is out.
  defp stopping(context, folder) do
    launch(context, folder)
    progress(context, [agent(0, "researcher")])
    stop = {:stop_subagent, workflow(context)["id"]}
    assert {:ok, _, "task-" <> @flow} = GenServer.call(runtime(context), stop)
  end

  # --- Claude's messages --------------------------------------------------------------------

  defp launch(context, folder, flow \\ @flow) do
    call = %{"type" => "tool_use", "id" => flow, "name" => "Workflow", "input" => %{}}

    for message <- [
          %{"type" => "assistant", "message" => %{"id" => "m-#{flow}", "content" => [call]}},
          Map.merge(task("task_started", flow), %{
            "description" => "Review every module",
            "task_type" => "local_workflow",
            "workflow_name" => "review-all",
            "is_backgrounded" => true
          }),
          %{
            "type" => "user",
            "message" => %{
              "role" => "user",
              "content" => [
                %{
                  "type" => "tool_result",
                  "tool_use_id" => flow,
                  "content" => "Workflow launched in background. Task ID: task-#{flow}"
                }
              ]
            },
            "tool_use_result" => %{
              "taskType" => "local_workflow",
              "runId" => "wf-1",
              "transcriptDir" => folder
            }
          }
        ],
        do: claude_says(context, message)
  end

  defp progress(context, agents, usage \\ nil, flow \\ @flow) do
    said = %{"workflow_progress" => agents, "usage" => usage}
    report = Map.merge(task("task_progress", flow), said)
    claude_says(context, report)
    _ = :sys.get_state(runtime(context))
  end

  defp notify(context, status) do
    claude_says(context, Map.put(task("task_notification", @flow), "status", status))
    _ = :sys.get_state(runtime(context))
  end

  defp task(subtype, flow) do
    %{
      "type" => "system",
      "subtype" => subtype,
      "task_id" => "task-#{flow}",
      "tool_use_id" => flow
    }
  end

  defp agent(index, label, fields \\ %{}) do
    Map.merge(
      %{
        "type" => "workflow_agent",
        "index" => index,
        "label" => label,
        "state" => "progress",
        "agentId" => "a#{index}",
        "attempt" => 1
      },
      fields
    )
  end

  defp line(type, uuid, content),
    do: %{"type" => type, "uuid" => uuid, "message" => %{"role" => type, "content" => content}}

  defp reply(id, fields, usage) do
    message = %{"id" => id, "role" => "assistant", "content" => [], "usage" => usage}
    Map.merge(%{"type" => "assistant", "uuid" => id, "message" => message}, fields)
  end

  defp bash(id, command),
    do: %{"type" => "tool_use", "id" => id, "name" => "Bash", "input" => %{"command" => command}}

  defp write(folder, index, lines) do
    path = Path.join(folder, "agent-a#{index}.jsonl")
    File.write!(path, Enum.map(lines, &[JSON.encode!(&1), "\n"]), [:append])
  end

  defp claude_says(context, message) do
    pid = runtime(context)
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end

  # --- the runtime ------------------------------------------------------------------------

  defp runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    pid
  end

  defp send_and_wait(context, message) do
    pid = runtime(context)
    send(pid, message)
    _ = :sys.get_state(pid)
  end

  # The MC goes down, leaving Claude running, and the next one adopts it.
  defp restart(context) do
    before = runtime(context)
    ref = Process.monitor(:sys.get_state(before).session)
    Recovery.leaving(true)
    GenServer.stop(before, :shutdown)
    assert_receive {:DOWN, ^ref, :process, _, _}, HalC2.Test.Wait.ms()
    Mc.restart(context.mc, fn -> Recovery.leaving(false) end)
    refute runtime(context) == before
  end

  # --- the threads ------------------------------------------------------------------------

  defp workflow(context, flow \\ @flow) do
    context
    |> World.stream(@thread)
    |> StreamState.list("subagent")
    |> Enum.find(&(&1["nativeTaskId"] in [flow, "task-#{flow}"]))
  end

  defp recorded(context, index),
    do: Enum.find(workflow(context)["workflow"]["agents"], &(&1["index"] == index))

  defp member(context, title, flow \\ @flow) do
    %{"childThreadId" => child} = workflow(context, flow)

    child
    |> HalC2.Streams.state()
    |> StreamState.list("subagent")
    |> Enum.find(&(&1["title"] == title))
  end

  defp shown(child) do
    for item <-
          child
          |> HalC2.Streams.state()
          |> StreamState.list("turn-item")
          |> Enum.sort_by(& &1["ordinal"]),
        do: {item["type"], item["output"] || item["text"], item["status"]}
  end
end
