defmodule HalC2.Projection.BackgroundWorkTest do
  # Pending background work cases.
  use ExUnit.Case, async: true

  alias HalC2.Projection.BackgroundWork

  defp run(id, ordinal, status), do: %{"id" => id, "ordinal" => ordinal, "status" => status}

  defp command(id, status, title, extra \\ %{}) do
    Map.merge(
      %{"id" => id, "type" => "command_execution", "status" => status, "title" => title},
      extra
    )
  end

  defp native(id), do: %{"nativeItemRef" => %{"nativeId" => id}}

  test "nothing is pending while the latest run is not settled" do
    assert BackgroundWork.derive(
             latest_run: run("run-1", 1, "running"),
             provider_threads: [
               %{"id" => "pt-1", "pendingBackgroundTasks" => [%{"taskId" => "bg-1"}]}
             ],
             turn_items: [command("item-1", "running", "npm test")]
           ) == []
  end

  test "an idle subagent does not keep a settled parent waiting" do
    idle = %{"id" => "idle-child", "type" => "subagent", "status" => "idle", "title" => "Review"}

    assert BackgroundWork.derive(
             latest_run: run("run-1", 1, "completed"),
             provider_threads: [],
             turn_items: [idle]
           ) == []
  end

  test "a waiting run (succeeded, checkpoint pending) surfaces active items" do
    assert BackgroundWork.derive(
             latest_run: run("run-1", 1, "waiting"),
             provider_threads: [%{"id" => "pt-1"}],
             turn_items: [command("item-1", "running", "npm test", native("cmd-1"))]
           ) == [
             %{
               "taskId" => "cmd-1",
               "description" => "npm test",
               "taskType" => "command_execution"
             }
           ]
  end

  test "the provider thread roster counts once the run settles" do
    task = %{"taskId" => "bg-1", "description" => "Run Codex review", "taskType" => "local_bash"}

    assert BackgroundWork.derive(
             latest_run: run("run-1", 1, "completed"),
             provider_threads: [
               %{"id" => "pt-1", "pendingBackgroundTasks" => [task]},
               %{"id" => "pt-2", "pendingBackgroundTasks" => [%{"taskId" => "other"}]}
             ],
             turn_items: [],
             active_provider_thread_id: "pt-1"
           ) == [task]
  end

  test "completed items are not pending" do
    assert BackgroundWork.derive(
             latest_run: run("run-1", 1, "completed"),
             provider_threads: [],
             turn_items: [
               command("item-1", "running", "npm test", native("cmd-1")),
               command("item-2", "completed", "done", native("cmd-2"))
             ]
           )
           |> Enum.map(& &1["taskId"]) == ["cmd-1"]
  end

  test "descriptions are trimmed and fall back to the tool name" do
    tool = %{
      "id" => "item-tool",
      "type" => "dynamic_tool",
      "status" => "running",
      "title" => :null,
      "toolName" => "  browser.search  "
    }

    assert BackgroundWork.derive(
             latest_run: run("run-1", 1, "completed"),
             provider_threads: [
               %{
                 "id" => "pt-1",
                 "pendingBackgroundTasks" => [
                   %{"taskId" => "native-task", "description" => "  native work  "}
                 ]
               }
             ],
             turn_items: [command("item-command", "running", "  npm test  "), tool]
           ) == [
             %{"taskId" => "native-task", "description" => "native work"},
             %{
               "taskId" => "item-command",
               "description" => "npm test",
               "taskType" => "command_execution"
             },
             %{
               "taskId" => "item-tool",
               "description" => "browser.search",
               "taskType" => "dynamic_tool"
             }
           ]
  end

  test "a many-line prompt or description is its first line that says anything" do
    subagent = %{
      "id" => "item-subagent",
      "type" => "subagent",
      "status" => "running",
      "prompt" => "\n  Read the issue first.\n\nWhat to build:\n- the style\n"
    }

    assert BackgroundWork.derive(
             latest_run: run("run-1", 1, "completed"),
             provider_threads: [
               %{
                 "id" => "pt-1",
                 "pendingBackgroundTasks" => [
                   %{"taskId" => "native-task", "description" => "  \r\nwatch CI\r\nthen merge"}
                 ]
               }
             ],
             turn_items: [subagent]
           ) == [
             %{"taskId" => "native-task", "description" => "watch CI"},
             %{
               "taskId" => "item-subagent",
               "description" => "Read the issue first.",
               "taskType" => "subagent"
             }
           ]
  end

  test "roster entries and turn items with the same native id are one task, roster first" do
    subagent =
      Map.merge(
        %{
          "id" => "item-sub",
          "type" => "subagent",
          "status" => "running",
          "title" => "Agent review"
        },
        native("task-9")
      )

    assert BackgroundWork.derive(
             latest_run: run("run-1", 1, "completed"),
             provider_threads: [
               %{
                 "id" => "pt-1",
                 "pendingBackgroundTasks" => [
                   %{"taskId" => "task-9", "description" => "Agent review"}
                 ]
               }
             ],
             turn_items: [subagent]
           ) == [%{"taskId" => "task-9", "description" => "Agent review"}]
  end

  # Upstream #24609.
  test "a monitor is listed as one, however long it runs, and holds nothing" do
    monitor = fn id, input ->
      %{
        "id" => id,
        "type" => "dynamic_tool",
        "toolName" => "Monitor",
        "status" => "running",
        "input" => input
      }
    end

    tasks =
      BackgroundWork.derive(
        latest_run: run("run-1", 1, "completed"),
        provider_threads: [],
        turn_items: [
          monitor.("tail", %{"persistent" => true, "description" => "Watch the log"}),
          monitor.("finite", %{"command" => "make"}),
          # Grok's keep what they watch in their name.
          Map.put(
            monitor.("named", %{"description" => "watch the build"}),
            "toolName",
            "Monitor: watch the build"
          )
        ]
      )

    assert tasks == [
             %{"taskId" => "tail", "taskType" => "monitor", "description" => "Watch the log"},
             %{"taskId" => "finite", "taskType" => "monitor", "description" => "Monitor"},
             %{"taskId" => "named", "taskType" => "monitor", "description" => "watch the build"}
           ]

    assert BackgroundWork.holding(tasks) == []
  end

  test "a long description is cut at 200 characters of its first line" do
    long = String.duplicate("é", 300)

    assert BackgroundWork.describe(command("c", "running", "\n  #{long}\nmore")) ==
             String.duplicate("é", 200)
  end

  test "items of rolled-back runs are abandoned; items without a run stay" do
    assert BackgroundWork.derive(
             latest_run: run("run-2", 2, "completed"),
             provider_threads: [],
             runs: [run("run-1", 1, "rolled_back"), run("run-2", 2, "completed")],
             turn_items: [
               command("old", "running", "old", %{"runId" => "run-1"}),
               command("new", "running", "new", %{"runId" => "run-2"}),
               command("orphan", "running", "orphan", %{"runId" => :null})
             ]
           )
           |> Enum.map(& &1["taskId"]) == ["new", "orphan"]
  end

  test "a rolled-back latest run hides even the roster" do
    assert BackgroundWork.derive(
             latest_run: run("run-1", 1, "rolled_back"),
             provider_threads: [
               %{"id" => "pt-1", "pendingBackgroundTasks" => [%{"taskId" => "bg-1"}]}
             ],
             turn_items: []
           ) == []
  end

  test "an older run still active is foreground work, not background" do
    assert BackgroundWork.derive(
             latest_run: run("run-2", 2, "cancelled"),
             provider_threads: [
               %{"id" => "pt-1", "pendingBackgroundTasks" => [%{"taskId" => "provider-task"}]}
             ],
             runs: [run("run-1", 1, "running"), run("run-2", 2, "cancelled")],
             turn_items: [command("item-active", "running", "vp check", %{"runId" => "run-1"})]
           ) == []
  end

  describe "holding/1" do
    defp settled(items, roster \\ []) do
      BackgroundWork.derive(
        latest_run: run("run-1", 1, "completed"),
        provider_threads: [%{"id" => "pt-1", "pendingBackgroundTasks" => roster}],
        turn_items: items
      )
    end

    test "commands and monitors hold only when the agent waits on them" do
      monitor = %{"type" => "dynamic_tool", "toolName" => "Monitor", "status" => "running"}

      tasks =
        settled([
          command("dev", "running", "npm run dev"),
          command("tests", "running", "mix test", %{"awaited" => true}),
          Map.put(monitor, "id", "watch"),
          Map.merge(monitor, %{"id" => "deploy", "awaited" => true}),
          command("cleared", "running", "make", %{"awaited" => false})
        ])

      assert Enum.map(tasks, & &1["taskId"]) == ~w(dev tests watch deploy cleared)

      assert [%{"taskId" => "tests", "awaited" => true}, %{"taskId" => "deploy"}] =
               BackgroundWork.holding(tasks)
    end

    test "subagents and other roster tasks always hold" do
      tasks =
        settled(
          [%{"id" => "child", "type" => "subagent", "status" => "running", "prompt" => "Review"}],
          [
            %{"taskId" => "agent", "taskType" => "local_agent"},
            %{"taskId" => "shell", "taskType" => "local_bash"},
            %{"taskId" => "build", "taskType" => "local_bash", "awaited" => true}
          ]
        )

      assert BackgroundWork.holding(tasks) |> Enum.map(& &1["taskId"]) == ~w(agent build child)
    end

    test "the mark is carried only when set" do
      assert [task] = settled([command("dev", "running", "npm run dev", %{"awaited" => false})])
      refute Map.has_key?(task, "awaited")
    end
  end

  describe "thread_waits/2" do
    defp wait_call(id, name, status \\ "running", input \\ %{}) do
      %{
        "id" => id,
        "runId" => "run-1",
        "type" => "dynamic_tool",
        "status" => status,
        "toolName" => name,
        "input" => input
      }
    end

    defp item(id, type, status),
      do: %{"id" => id, "runId" => "run-1", "type" => type, "status" => status}

    @delegate_wait %{"mode" => "wait", "title" => "Review"}

    test "a running turn blocked only on another thread holds it" do
      running = run("run-1", 1, "running")

      assert [%{"taskId" => "wait", "awaited" => true}] =
               BackgroundWork.thread_waits(running, [
                 wait_call("wait", "mcp__hal-c2__hal_c2_thread_wait"),
                 item("text", "assistant_message", "running"),
                 item("plan", "todo_list", "running"),
                 item("done", "command_execution", "completed")
               ])

      # A delegated task's item is its child's work, and Codex names the tool by server.
      assert [%{"taskId" => "call", "awaited" => true}] =
               BackgroundWork.thread_waits(running, [
                 wait_call("call", "hal-c2.delegate_task", "running", @delegate_wait),
                 item("turn-item:subagent:task-1", "subagent", "running")
               ])
    end

    test "other work in flight, or a delegation that does not wait, keeps it Working" do
      running = run("run-1", 1, "running")
      wait = wait_call("wait", "mcp__hal-c2__hal_c2_thread_wait")

      for other <- [
            item("cmd", "command_execution", "running"),
            item("edit", "file_change", "pending"),
            item("native-agent", "subagent", "running"),
            wait_call("read", "mcp__hal-c2__hal_c2_thread_read")
          ] do
        assert BackgroundWork.thread_waits(running, [wait, other]) == []
      end

      assert BackgroundWork.thread_waits(running, [
               wait_call("async", "mcp__hal-c2__delegate_task", "running", %{"mode" => "async"})
             ]) == []
    end

    # A damaged row can leave an id that is not text.
    test "an item whose id is not text is work like any other" do
      assert BackgroundWork.thread_waits(run("run-1", 1, "running"), [
               item(3, "command_execution", "running")
             ]) == []
    end

    test "HAL-C2's tool waits on a thread by whichever name, another's of that name never" do
      running = run("run-1", 1, "running")
      waits = &BackgroundWork.thread_waits(running, [wait_call("w", &1, "running", &2)])

      for name <- [
            "mcp__hal-c2__delegate_task",
            "mcp__hal_c2__delegate_task",
            "hal-c2.delegate_task",
            "hal-c2_delegate_task"
          ],
          do: assert({name, [%{"awaited" => true}]} = {name, waits.(name, @delegate_wait)})

      assert [_] = waits.("hal_c2_thread_wait", %{})

      for name <- ["delegate_task", "mcp__linear__delegate_task", "my_hal_c2_thread_wait", nil],
          do: assert({name, []} == {name, waits.(name, @delegate_wait)})
    end

    test "nothing holds once the wait ends, before the turn runs, or for another run" do
      wait = wait_call("wait", "mcp__hal-c2__hal_c2_thread_wait")

      assert BackgroundWork.thread_waits(run("run-1", 1, "running"), [
               %{wait | "status" => "completed"}
             ]) == []

      assert BackgroundWork.thread_waits(run("run-1", 1, "starting"), [wait]) == []
      assert BackgroundWork.thread_waits(run("run-2", 2, "running"), [wait]) == []
      assert BackgroundWork.thread_waits(nil, [wait]) == []
    end
  end
end
