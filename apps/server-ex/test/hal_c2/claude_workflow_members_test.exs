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
      progress(context, [agent(0, "researcher")], flow)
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

  defp progress(context, agents, flow \\ @flow) do
    report = Map.put(task("task_progress", flow), "workflow_progress", agents)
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
