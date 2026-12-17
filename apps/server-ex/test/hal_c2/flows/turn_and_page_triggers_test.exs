defmodule HalC2.Flows.TurnAndPageTriggersTest do
  use ExUnit.Case, async: false

  alias HalC2.{Flows, Orchestration, ScheduledTasks, Space, StreamState, Streams}
  alias HalC2.Flows.{Live, NodeTypes, Nodes}
  alias HalC2.Orchestration.TurnWriter
  alias HalC2.Space.Schedule, as: SpaceSchedule

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @wait 5_000

  setup %{tmp_dir: dir} do
    home = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    start_supervised!(ScheduledTasks)
    start_supervised!(Flows.Supervisor)
    :ok
  end

  defp add_node(flow_id, type, config, x) do
    {:ok, node} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => type,
        "position" => %{"x" => x, "y" => 0},
        "config" => config
      })

    node["id"]
  end

  defp wire(flow_id, from, from_port, to, to_port) do
    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => from, "port" => from_port},
        "to" => %{"nodeId" => to, "port" => to_port}
      })
  end

  defp runs(flow_id), do: StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun")

  defp wait_runs(flow_id, expected_count, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait
    list = runs(flow_id)

    if length(list) >= expected_count and Enum.all?(list, &(&1["status"] == "completed")) do
      Enum.sort_by(list, & &1["startedAt"])
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("expected #{expected_count} completed runs for #{flow_id}, got: #{inspect(list)}")
      end

      Process.sleep(20)
      wait_runs(flow_id, expected_count, deadline)
    end
  end

  defp wait_for(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait

    case fun.() do
      true ->
        :ok

      false ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("condition not met within #{@wait}ms")
        end

        Process.sleep(20)
        wait_for(fun, deadline)
    end
  end

  # Builds a flow with trigger -> state.write so every firing writes a JSON payload into flow state.
  defp recording_flow(name, trigger_type, trigger_config, port \\ "event", state_key \\ "last") do
    {:ok, %{"id" => flow_id}} = Flows.create(name)
    t = add_node(flow_id, trigger_type, trigger_config, 0)
    w = add_node(flow_id, "state.write", %{"key" => state_key}, 300)
    wire(flow_id, t, port, w, "value")
    {:ok, _} = Flows.set_enabled(flow_id, true)
    {flow_id, t, w}
  end

  # Creates or updates a thread with an active run + user/system message + assistant message,
  # ready for TurnWriter.abandon/4. Preserves existing thread fields, runs, and messages.
  defp seed_active_turn(thread_id, run_id, opts \\ []) do
    project_id = Keyword.get(opts, :project_id, "proj-1")
    title = Keyword.get(opts, :title, "Fix login")
    user_msg_id = Keyword.get(opts, :user_message_id, "user-#{run_id}")
    user_role = Keyword.get(opts, :user_role, "user")
    assistant_text = Keyword.get(opts, :assistant_text, "All done.")
    created_at = Keyword.get(opts, :created_at, "2026-01-01T00:00:00Z")
    user_extra = Keyword.get(opts, :user_extra, %{})
    thread_extra = Keyword.get(opts, :thread_extra, %{})
    run_extra = Keyword.get(opts, :run_extra, %{})
    subagents = Keyword.get(opts, :subagents, [])

    :ok =
      Streams.transact(thread_id, :thread, fn state ->
        user_msg =
          Map.merge(
            %{
              "id" => user_msg_id,
              "threadId" => thread_id,
              "role" => user_role,
              "text" => "Please fix it",
              "createdAt" => created_at
            },
            user_extra
          )

        assistant_msg = %{
          "id" => "asst-#{run_id}",
          "threadId" => thread_id,
          "runId" => run_id,
          "role" => "assistant",
          "text" => assistant_text,
          "createdAt" => created_at
        }

        base_thread =
          Map.merge(
            %{
              "id" => thread_id,
              "projectId" => project_id,
              "title" => title,
              "activeRunId" => run_id
            },
            thread_extra
          )

        run =
          Map.merge(
            %{
              "id" => run_id,
              "threadId" => thread_id,
              "userMessageId" => user_msg_id,
              "status" => "running",
              "createdAt" => created_at
            },
            run_extra
          )

        subagent_changes =
          Enum.map(subagents, fn sub ->
            Orchestration.upsert(state, "subagent", sub["id"], fn _ -> sub end)
          end)

        changes =
          [
            Orchestration.upsert(state, "thread", thread_id, fn existing ->
              existing
              |> Kernel.||(%{})
              |> Map.merge(base_thread)
            end),
            Orchestration.upsert(state, "message", user_msg_id, fn _ -> user_msg end),
            Orchestration.upsert(state, "message", assistant_msg["id"], fn _ -> assistant_msg end),
            Orchestration.upsert(state, "run", run_id, fn _ -> run end)
          ] ++ subagent_changes

        {changes, :ok}
      end)
  end

  defp hold_flow!(flow_id) do
    _ =
      add_node(
        flow_id,
        "aws.billing",
        %{"connections" => ["prod"], "ops" => ["ce:GetCostAndUsage"]},
        600
      )

    assert %{"code" => "awaitingGrant"} = Flows.get(flow_id)["held"]
    :ok
  end

  defp state_value(flow_id, key) do
    HalC2.Flows.State.read(flow_id)[key]
  end

  describe "node catalog & validation" do
    test "trigger.turn and trigger.page are registered with expected ports and settings" do
      turn = NodeTypes.spec("trigger.turn")
      assert turn["role"] == "source"
      assert turn["category"] == "trigger"
      assert Enum.map(turn["outputs"], & &1["id"]) == ~w(thread text status event)
      assert Enum.map(turn["config"], & &1["key"]) == ~w(projectId statuses ignoreFlowThreads)

      page = NodeTypes.spec("trigger.page")
      assert page["role"] == "source"
      assert page["category"] == "trigger"
      assert Enum.map(page["outputs"], & &1["id"]) == ~w(page text change event)
      assert Enum.map(page["config"], & &1["key"]) == ~w(spaceId pageId events ignoreFlowWrites)
    end

    test "validates trigger.turn and trigger.page config" do
      assert :ok = Nodes.Turn.validate(%{})
      assert :ok = Nodes.Turn.validate(%{"statuses" => ["completed", "failed"]})
      assert {:error, _} = Nodes.Turn.validate(%{"statuses" => ["bogus"]})
      assert {:error, _} = Nodes.Turn.validate(%{"ignoreFlowThreads" => "yes"})

      assert :ok = Nodes.Page.validate(%{})
      assert :ok = Nodes.Page.validate(%{"events" => ["created", "updated"]})
      assert {:error, _} = Nodes.Page.validate(%{"events" => ["moved"]})
      assert {:error, _} = Nodes.Page.validate(%{"ignoreFlowWrites" => "no"})
    end
  end

  describe "trigger.turn" do
    test "fires end-to-end when TurnWriter ends a turn, with thread, text, status and event outputs" do
      {:ok, %{"id" => flow_id}} = Flows.create("On turn")
      t = add_node(flow_id, "trigger.turn", %{"projectId" => "proj-a"}, 0)
      w_thread = add_node(flow_id, "state.write", %{"key" => "thread"}, 300)
      w_text = add_node(flow_id, "state.write", %{"key" => "text"}, 300)
      w_status = add_node(flow_id, "state.write", %{"key" => "status"}, 300)
      w_event = add_node(flow_id, "state.write", %{"key" => "event"}, 300)
      wire(flow_id, t, "thread", w_thread, "value")
      wire(flow_id, t, "text", w_text, "value")
      wire(flow_id, t, "status", w_status, "value")
      wire(flow_id, t, "event", w_event, "value")
      {:ok, _} = Flows.set_enabled(flow_id, true)

      # A turn in another project is ignored.
      seed_active_turn("thread-other", "run-other", project_id: "proj-b", assistant_text: "Nope")
      :ok = TurnWriter.abandon("thread-other", "run-other", "completed", nil)

      # A turn in the watched project triggers the flow.
      seed_active_turn("thread-1", "run-1",
        project_id: "proj-a",
        title: "Ship triggers",
        assistant_text: "Implemented triggers."
      )

      :ok = TurnWriter.abandon("thread-1", "run-1", "completed", nil)

      [run] = wait_runs(flow_id, 1)
      assert run["trigger"]["nodeId"] == t

      assert state_value(flow_id, "thread") == %{
               "threadId" => "thread-1",
               "projectId" => "proj-a",
               "title" => "Ship triggers"
             }

      assert state_value(flow_id, "text") == "Implemented triggers."
      assert state_value(flow_id, "status") == "completed"
      assert state_value(flow_id, "event")["runId"] == "run-1"
      assert state_value(flow_id, "event")["threadId"] == "thread-1"
    end

    test "filters by statuses and deduplicates by runId" do
      {flow_id, _t, _w} =
        recording_flow("Only failed", "trigger.turn", %{"statuses" => ["failed"]})

      seed_active_turn("thread-ok", "run-ok", assistant_text: "Fine")
      :ok = TurnWriter.abandon("thread-ok", "run-ok", "completed", nil)

      seed_active_turn("thread-fail", "run-fail", assistant_text: "Boom")
      :ok = TurnWriter.abandon("thread-fail", "run-fail", "failed", "Timed out")

      [_run] = wait_runs(flow_id, 1)
      assert state_value(flow_id, "last")["runId"] == "run-fail"
      assert state_value(flow_id, "last")["status"] == "failed"

      # Delivering the same runId again does not start a second run.
      :ok =
        Flows.turn_event(%{
          "type" => "turn.finished",
          "threadId" => "thread-fail",
          "runId" => "run-fail",
          "status" => "failed",
          "text" => "Boom"
        })

      Process.sleep(50)
      assert length(runs(flow_id)) == 1
    end

    test "prevents self-loops even when ignoreFlowThreads is false, and skips flow turns by default" do
      # Flow A listens to all turns even from flows; its own turns must STILL never trigger it.
      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.turn", %{"ignoreFlowThreads" => false})

      # Flow B uses default ignoreFlowThreads (true): ignores Flow A's turns.
      {flow_b, _tb, _wb} = recording_flow("Flow B", "trigger.turn", %{})

      # Flow C opts into hearing other flows' turns.
      {flow_c, _tc, _wc} =
        recording_flow("Flow C", "trigger.turn", %{"ignoreFlowThreads" => false})

      # A turn started by Flow A (stamped with flowId).
      seed_active_turn("thread-from-a", "run-from-a",
        assistant_text: "From A",
        user_extra: %{"flowId" => flow_a}
      )

      :ok = TurnWriter.abandon("thread-from-a", "run-from-a", "completed", nil)

      # Flow C hears it; Flow A (self-loop) and Flow B (ignoreFlowThreads default) do not.
      [_] = wait_runs(flow_c, 1)
      Process.sleep(80)
      assert runs(flow_a) == []
      assert runs(flow_b) == []

      # A turn with flow-prompt: messageId (even without flowId) is also skipped by default.
      seed_active_turn("thread-legacy-flow", "run-legacy-flow",
        user_message_id: "flow-prompt:r1:n1",
        assistant_text: "Legacy flow turn"
      )

      :ok = TurnWriter.abandon("thread-legacy-flow", "run-legacy-flow", "completed", nil)

      wait_runs(flow_c, 2)
      Process.sleep(80)
      assert runs(flow_b) == []
    end

    test "turning a flow off disarms its turn trigger" do
      {flow_id, _t, _w} = recording_flow("Toggle turn", "trigger.turn", %{})
      {:ok, _} = Flows.set_enabled(flow_id, false)

      seed_active_turn("thread-off", "run-off")
      :ok = TurnWriter.abandon("thread-off", "run-off", "completed", nil)

      Process.sleep(80)
      assert runs(flow_id) == []
    end

    test "editing, deleting, or holding an armed turn trigger clears stale registrations" do
      {flow_id, t, _w} =
        recording_flow("Editable turn", "trigger.turn", %{"projectId" => "proj-a"})

      assert [{^flow_id, ^t, %{"projectId" => "proj-a"}}] =
               Enum.filter(Live.armed(:turn), &(elem(&1, 0) == flow_id))

      # Narrow filter to proj-b while enabled: old proj-a stops firing, proj-b fires once, no duplicates.
      {:ok, _} =
        Flows.update_node(%{
          "flowId" => flow_id,
          "nodeId" => t,
          "config" => %{"projectId" => "proj-b"}
        })

      assert [{^flow_id, ^t, %{"projectId" => "proj-b"}}] =
               Enum.filter(Live.armed(:turn), &(elem(&1, 0) == flow_id))

      seed_active_turn("thread-edit-a", "run-edit-a", project_id: "proj-a")
      :ok = TurnWriter.abandon("thread-edit-a", "run-edit-a", "completed", nil)
      Process.sleep(60)
      assert runs(flow_id) == []

      seed_active_turn("thread-edit-b", "run-edit-b", project_id: "proj-b")
      :ok = TurnWriter.abandon("thread-edit-b", "run-edit-b", "completed", nil)
      [_] = wait_runs(flow_id, 1)
      Process.sleep(60)
      assert length(runs(flow_id)) == 1

      # Deleting the armed trigger node while enabled stops firing.
      {:ok, _} = Flows.remove_nodes(%{"flowId" => flow_id, "nodeIds" => [t]})
      assert Enum.filter(Live.armed(:turn), &(elem(&1, 0) == flow_id)) == []

      seed_active_turn("thread-after-del", "run-after-del", project_id: "proj-b")
      :ok = TurnWriter.abandon("thread-after-del", "run-after-del", "completed", nil)
      Process.sleep(60)
      assert length(runs(flow_id)) == 1

      # Holding an enabled flow with an armed turn trigger stops firing.
      {held_flow, _ht, _hw} =
        recording_flow("Held turn", "trigger.turn", %{"projectId" => "proj-h"})

      assert length(Enum.filter(Live.armed(:turn), &(elem(&1, 0) == held_flow))) == 1
      hold_flow!(held_flow)
      assert Enum.filter(Live.armed(:turn), &(elem(&1, 0) == held_flow)) == []

      seed_active_turn("thread-held", "run-held", project_id: "proj-h")
      :ok = TurnWriter.abandon("thread-held", "run-held", "completed", nil)
      Process.sleep(60)
      assert runs(held_flow) == []
    end

    test "inherits flow origin for delegated child threads, completion wakes, and usage-limit continuations" do
      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.turn", %{"ignoreFlowThreads" => false})

      {flow_b, _tb, _wb} = recording_flow("Flow B", "trigger.turn", %{})

      {flow_c, _tc, _wc} =
        recording_flow("Flow C", "trigger.turn", %{"ignoreFlowThreads" => false})

      # 1. Parent thread started by Flow A spawns a delegated child thread.
      seed_active_turn("parent-flow-a", "run-parent-1",
        assistant_text: "Delegating work",
        user_extra: %{"flowId" => flow_a},
        subagents: [
          %{
            "id" => "task-1",
            "threadId" => "parent-flow-a",
            "runId" => "run-parent-1",
            "childThreadId" => "child-flow-a",
            "origin" => "app_owned",
            "status" => "running"
          }
        ]
      )

      seed_active_turn("child-flow-a", "run-child-1",
        user_message_id: "message:delegate:child-1",
        assistant_text: "Subagent finished",
        thread_extra: %{
          "lineage" => %{
            "parentThreadId" => "parent-flow-a",
            "relationshipToParent" => "subagent",
            "rootThreadId" => "parent-flow-a"
          }
        }
      )

      :ok = TurnWriter.abandon("child-flow-a", "run-child-1", "completed", nil)

      wait_runs(flow_c, 1)
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true
      Process.sleep(60)
      assert runs(flow_a) == []
      assert runs(flow_b) == []

      # 2. Delegated completion wake-up turn on the parent thread inherits flowId via parentRunId.
      seed_active_turn("parent-flow-a", "run-wake-2",
        user_message_id: "message:delegate-result:task-1",
        user_role: "system",
        assistant_text: "Synthesized worker report",
        created_at: "2026-01-01T00:01:00Z",
        user_extra: %{
          "delegatedCompletion" => %{
            "parentRunId" => "run-parent-1",
            "taskIds" => ["task-1"],
            "acceptedAt" => "2026-01-01T00:01:00Z"
          }
        }
      )

      :ok = TurnWriter.abandon("parent-flow-a", "run-wake-2", "completed", nil)

      wait_runs(flow_c, 2)
      assert state_value(flow_c, "last")["runId"] == "run-wake-2"
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true
      Process.sleep(60)
      assert runs(flow_a) == []
      assert runs(flow_b) == []

      # 3. Usage-limit recovery continuation turn (via message usageLimitContinuationOfRunId)
      # chained off the wake turn still traces back to Flow A.
      seed_active_turn("parent-flow-a", "run-limit-3",
        user_message_id: "limit-resume:3",
        assistant_text: "Continued after limit",
        created_at: "2026-01-01T00:02:00Z",
        user_extra: %{"usageLimitContinuationOfRunId" => "run-wake-2"}
      )

      :ok = TurnWriter.abandon("parent-flow-a", "run-limit-3", "completed", nil)

      wait_runs(flow_c, 3)
      assert state_value(flow_c, "last")["runId"] == "run-limit-3"
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true

      # 4. Usage-limit recovery continuation via queue.resume (usageLimitContinuationOfRunId on run).
      seed_active_turn("parent-flow-a", "run-limit-4",
        user_message_id: "queued-4",
        assistant_text: "Continued queued run",
        created_at: "2026-01-01T00:03:00Z",
        run_extra: %{"usageLimitContinuationOfRunId" => "run-limit-3"}
      )

      :ok = TurnWriter.abandon("parent-flow-a", "run-limit-4", "completed", nil)

      wait_runs(flow_c, 4)
      assert state_value(flow_c, "last")["runId"] == "run-limit-4"
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true

      Process.sleep(80)
      assert runs(flow_a) == []
      assert runs(flow_b) == []

      # 5. A user fork of a flow thread is NOT a subagent and does not inherit flow origin.
      seed_active_turn("fork-of-flow-a", "run-fork-1",
        assistant_text: "User fork turn",
        thread_extra: %{
          "lineage" => %{
            "parentThreadId" => "parent-flow-a",
            "relationshipToParent" => "fork",
            "rootThreadId" => "parent-flow-a"
          }
        }
      )

      :ok = TurnWriter.abandon("fork-of-flow-a", "run-fork-1", "completed", nil)

      wait_runs(flow_b, 1)
      assert state_value(flow_b, "last")["threadId"] == "fork-of-flow-a"
      refute state_value(flow_b, "last")["fromFlow"] == true

      # 6. Cyclic continuation / lineage pointers terminate cleanly as non-flow turns.
      seed_active_turn("cyclic-thread", "run-cycle-1",
        assistant_text: "Cycle handled",
        user_extra: %{
          "delegatedCompletion" => %{"parentRunId" => "run-cycle-1"}
        },
        thread_extra: %{
          "lineage" => %{
            "parentThreadId" => "cyclic-thread",
            "relationshipToParent" => "subagent",
            "rootThreadId" => "cyclic-thread"
          }
        }
      )

      :ok = TurnWriter.abandon("cyclic-thread", "run-cycle-1", "completed", nil)
      wait_runs(flow_b, 2)
      assert state_value(flow_b, "last")["threadId"] == "cyclic-thread"
    end

    test "preserves flow origin when the original prompt message has been demoted to cold storage" do
      previous = Application.get_env(:hal_c2, :stream_hot_items)
      Application.put_env(:hal_c2, :stream_hot_items, 2)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, :stream_hot_items, previous),
          else: Application.delete_env(:hal_c2, :stream_hot_items)
      end)

      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.turn", %{"ignoreFlowThreads" => false})

      {flow_b, _tb, _wb} = recording_flow("Flow B", "trigger.turn", %{})

      {flow_c, _tc, _wc} =
        recording_flow("Flow C", "trigger.turn", %{"ignoreFlowThreads" => false})

      # Seed an initial settled flow-started run whose user message has a runId so it can go cold.
      {:ok, _} =
        Streams.commit("cold-flow-parent", :thread, [
          {"thread", "cold-flow-parent",
           %{"s" => %{"id" => "cold-flow-parent", "projectId" => "proj-1", "title" => "Cold"}}},
          {"run", "run-cold-0",
           %{
             "s" => %{
               "id" => "run-cold-0",
               "threadId" => "cold-flow-parent",
               "ordinal" => 0,
               "userMessageId" => "user-cold-0",
               "status" => "completed",
               "createdAt" => "2026-01-01T00:00:00Z"
             }
           }},
          {"message", "user-cold-0",
           %{
             "s" => %{
               "id" => "user-cold-0",
               "threadId" => "cold-flow-parent",
               "runId" => "run-cold-0",
               "role" => "user",
               "text" => "Original flow prompt",
               "flowId" => flow_a,
               "createdAt" => "2026-01-01T00:00:00Z"
             }
           }},
          {"turn-item", "cold-item-0",
           %{
             "s" => %{
               "id" => "cold-item-0",
               "threadId" => "cold-flow-parent",
               "runId" => "run-cold-0",
               "type" => "assistant_message",
               "text" => "Initial answer"
             }
           }},
          {"subagent", "cold-task-1",
           %{
             "s" => %{
               "id" => "cold-task-1",
               "threadId" => "cold-flow-parent",
               "runId" => "run-cold-0",
               "childThreadId" => "cold-flow-child",
               "origin" => "app_owned",
               "status" => "running"
             }
           }}
        ])

      # Push enough subsequent settled runs + turn items to demote run-cold-0 and user-cold-0 to SQLite cold rows.
      for i <- 1..6 do
        run_id = "run-cold-#{i}"

        {:ok, _} =
          Streams.commit("cold-flow-parent", :thread, [
            {"run", run_id,
             %{
               "s" => %{
                 "id" => run_id,
                 "threadId" => "cold-flow-parent",
                 "ordinal" => i,
                 "userMessageId" => "user-cold-#{i}",
                 "status" => "completed",
                 "createdAt" => "2026-01-01T00:0#{i}:00Z"
               }
             }},
            {"message", "user-cold-#{i}",
             %{
               "s" => %{
                 "id" => "user-cold-#{i}",
                 "threadId" => "cold-flow-parent",
                 "runId" => run_id,
                 "role" => "user",
                 "text" => "Filler #{i}",
                 "createdAt" => "2026-01-01T00:0#{i}:00Z"
               }
             }},
            {"turn-item", "cold-item-#{i}-a",
             %{
               "s" => %{
                 "id" => "cold-item-#{i}-a",
                 "threadId" => "cold-flow-parent",
                 "runId" => run_id,
                 "type" => "assistant_message",
                 "text" => "Reply #{i}a"
               }
             }},
            {"turn-item", "cold-item-#{i}-b",
             %{
               "s" => %{
                 "id" => "cold-item-#{i}-b",
                 "threadId" => "cold-flow-parent",
                 "runId" => run_id,
                 "type" => "assistant_message",
                 "text" => "Reply #{i}b"
               }
             }}
          ])
      end

      parent_stream = Streams.state("cold-flow-parent")
      assert parent_stream.floor != nil
      assert StreamState.get(parent_stream, "message")["user-cold-0"] == nil
      assert StreamState.fetch(parent_stream, "message", "user-cold-0")["flowId"] == flow_a

      # 1. Continuation turn on the parent thread referencing cold run-cold-0 still resolves flow_a.
      seed_active_turn("cold-flow-parent", "run-cold-wake",
        user_message_id: "message:delegate-result:cold-task-1",
        user_role: "system",
        assistant_text: "Woke after cold demotion",
        created_at: "2026-01-01T00:10:00Z",
        run_extra: %{"ordinal" => 7},
        user_extra: %{
          "runId" => "run-cold-wake",
          "delegatedCompletion" => %{
            "parentRunId" => "run-cold-0",
            "taskIds" => ["cold-task-1"]
          }
        }
      )

      :ok = TurnWriter.abandon("cold-flow-parent", "run-cold-wake", "completed", nil)

      wait_runs(flow_c, 1)
      assert state_value(flow_c, "last")["runId"] == "run-cold-wake"
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true
      Process.sleep(60)
      assert runs(flow_a) == []
      assert runs(flow_b) == []

      # 2. Delegated child thread spawned by cold run-cold-0 also resolves flow_a through cold fetch.
      seed_active_turn("cold-flow-child", "run-cold-child-1",
        user_message_id: "message:delegate:cold-child-1",
        assistant_text: "Child finished after parent went cold",
        thread_extra: %{
          "lineage" => %{
            "parentThreadId" => "cold-flow-parent",
            "relationshipToParent" => "subagent",
            "rootThreadId" => "cold-flow-parent"
          }
        }
      )

      :ok = TurnWriter.abandon("cold-flow-child", "run-cold-child-1", "completed", nil)

      wait_runs(flow_c, 2)
      assert state_value(flow_c, "last")["runId"] == "run-cold-child-1"
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true
      Process.sleep(60)
      assert runs(flow_a) == []
      assert runs(flow_b) == []
    end

    test "inherits flow origin across restart continuations and delegated task notification wakes" do
      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.turn", %{"ignoreFlowThreads" => false})

      {flow_b, _tb, _wb} = recording_flow("Flow B", "trigger.turn", %{})

      {flow_c, _tc, _wc} =
        recording_flow("Flow C", "trigger.turn", %{"ignoreFlowThreads" => false})

      seed_active_turn("parent-cont-flow", "run-orig-1",
        assistant_text: "Initial flow turn",
        user_extra: %{"flowId" => flow_a},
        subagents: [
          %{
            "id" => "task-held",
            "threadId" => "parent-cont-flow",
            "runId" => "run-orig-1",
            "childThreadId" => "child-held",
            "origin" => "app_owned",
            "status" => "running"
          },
          %{
            "id" => "task-resumed",
            "threadId" => "parent-cont-flow",
            "runId" => "run-missing",
            "resumedRunId" => "run-restart-2",
            "childThreadId" => "child-resumed",
            "origin" => "app_owned",
            "status" => "running"
          }
        ]
      )

      # 1. Restart continuation turn (message:restart-continuation:<parent_run_id>).
      seed_active_turn("parent-cont-flow", "run-restart-2",
        user_message_id: "message:restart-continuation:run-orig-1",
        assistant_text: "Continued after restart",
        created_at: "2026-01-01T00:01:00Z"
      )

      :ok = TurnWriter.abandon("parent-cont-flow", "run-restart-2", "completed", nil)

      wait_runs(flow_c, 1)
      assert state_value(flow_c, "last")["runId"] == "run-restart-2"
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true
      Process.sleep(60)
      assert runs(flow_a) == []
      assert runs(flow_b) == []

      # 2. Delegated held-queue notification wake (notification.source.kind == "delegated_task").
      seed_active_turn("parent-cont-flow", "run-held-wake-3",
        user_message_id: "message:delegate-held:task-held:1",
        user_role: "system",
        assistant_text: "Handled held queue",
        created_at: "2026-01-01T00:02:00Z",
        user_extra: %{
          "notification" => %{
            "source" => %{"kind" => "delegated_task", "taskIds" => ["task-held"]},
            "outcome" => "updated",
            "summary" => "Worker has a held queue"
          }
        }
      )

      :ok = TurnWriter.abandon("parent-cont-flow", "run-held-wake-3", "completed", nil)

      wait_runs(flow_c, 2)
      assert state_value(flow_c, "last")["runId"] == "run-held-wake-3"
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true
      Process.sleep(60)
      assert runs(flow_a) == []
      assert runs(flow_b) == []

      # 3. Delegated approval/question notification wake resolving via subagent resumedRunId -> restart continuation -> flow_a.
      seed_active_turn("parent-cont-flow", "run-request-wake-4",
        user_message_id: "message:delegate-request:task-resumed:req-1",
        user_role: "system",
        assistant_text: "Answered delegated question",
        created_at: "2026-01-01T00:03:00Z",
        user_extra: %{
          "notification" => %{
            "source" => %{
              "kind" => "delegated_task",
              "taskIds" => ["unknown-task", "task-resumed"]
            },
            "outcome" => "updated",
            "summary" => "Worker asks a question"
          }
        }
      )

      :ok = TurnWriter.abandon("parent-cont-flow", "run-request-wake-4", "completed", nil)

      wait_runs(flow_c, 3)
      assert state_value(flow_c, "last")["runId"] == "run-request-wake-4"
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true
      Process.sleep(80)
      assert runs(flow_a) == []
      assert runs(flow_b) == []
    end

    test "preserves flow origin across more than 16 repeated manual resumes" do
      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.turn", %{"ignoreFlowThreads" => false})

      {flow_b, _tb, _wb} = recording_flow("Flow B", "trigger.turn", %{})

      {flow_c, _tc, _wc} =
        recording_flow("Flow C", "trigger.turn", %{"ignoreFlowThreads" => false})

      thread_id = "manual-resume-chain"
      first_run_id = "run-resume-0"

      # Seed an initial stopped unsent flow run (no run-attempt accepted by a provider).
      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{
             "s" => %{
               "id" => thread_id,
               "projectId" => "proj-1",
               "title" => "Retry chain",
               "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
             }
           }},
          {"message", "user-resume-0",
           %{
             "s" => %{
               "id" => "user-resume-0",
               "threadId" => thread_id,
               "role" => "user",
               "text" => "Try again",
               "flowId" => flow_a,
               "createdAt" => "2026-01-01T00:00:00Z"
             }
           }},
          {"run", first_run_id,
           %{
             "s" => %{
               "id" => first_run_id,
               "threadId" => thread_id,
               "ordinal" => 0,
               "userMessageId" => "user-resume-0",
               "status" => "failed",
               "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"},
               "createdAt" => "2026-01-01T00:00:00Z"
             }
           }}
        ])

      # Repeat manualContinuationOfRunId 18 times (> @max_origin_depth = 16).
      final_run_id =
        Enum.reduce(1..18, first_run_id, fn step, prev_run_id ->
          msg_id = "msg-resume-#{step}"

          assert {:ok, _} =
                   Orchestration.dispatch(%{
                     "type" => "message.dispatch",
                     "commandId" => "cmd-resume-#{step}",
                     "threadId" => thread_id,
                     "messageId" => msg_id,
                     "manualContinuationOfRunId" => prev_run_id,
                     "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
                   })

          # Flow identity is copied onto every continuation message directly.
          stream = Streams.state(thread_id)
          assert StreamState.fetch(stream, "message", msg_id)["flowId"] == flow_a

          next_run_id =
            stream
            |> StreamState.list("run")
            |> Enum.find(&(&1["userMessageId"] == msg_id))
            |> Map.fetch!("id")

          # Wait for the unstarted turn's fail_prepared to settle before the next resume.
          wait_for(fn ->
            StreamState.get(Streams.state(thread_id), "run")[next_run_id]["status"] == "failed"
          end)

          next_run_id
        end)

      # Finish the 18th resumed run via TurnWriter: Flow A and Flow B must still suppress it.
      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"run", final_run_id, %{"s" => %{"status" => "running"}}},
          {"message", "asst-final-resume",
           %{
             "s" => %{
               "id" => "asst-final-resume",
               "threadId" => thread_id,
               "runId" => final_run_id,
               "role" => "assistant",
               "text" => "Eventually succeeded",
               "createdAt" => "2026-01-01T00:20:00Z"
             }
           }}
        ])

      :ok = TurnWriter.abandon(thread_id, final_run_id, "completed", nil)

      wait_runs(flow_c, 1)
      assert state_value(flow_c, "last")["runId"] == final_run_id
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true
      Process.sleep(80)
      assert runs(flow_a) == []
      assert runs(flow_b) == []
    end

    test "preserves flow origin across provider background wakes without marking later ordinary user turns" do
      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.turn", %{"ignoreFlowThreads" => false})

      {flow_b, _tb, _wb} = recording_flow("Flow B", "trigger.turn", %{})

      {flow_c, _tc, _wc} =
        recording_flow("Flow C", "trigger.turn", %{"ignoreFlowThreads" => false})

      thread_id = "provider-wake-thread"

      seed_active_turn(thread_id, "run-flow-1",
        assistant_text: "Started background work",
        run_extra: %{
          "ordinal" => 1,
          "modelSelection" => %{"provider" => "claude", "model" => "claude-sonnet-4-5"}
        },
        user_extra: %{"flowId" => flow_a}
      )

      :ok = TurnWriter.abandon(thread_id, "run-flow-1", "completed", nil)
      wait_runs(flow_c, 1)

      start_supervised!(HalC2.Orchestration.Wake)

      # Deliver a provider background wake referencing run-flow-1.
      {:ok, _} =
        HalC2.Orchestration.Wake.deliver(
          thread_id,
          %{
            "text" => "Background task completed.",
            "providerWake" => true
          },
          origin_run_id: "run-flow-1",
          message_id: "msg-provider-wake-1"
        )

      :ok = HalC2.Orchestration.Wake.drain()

      stream = Streams.state(thread_id)
      wake_msg = StreamState.fetch(stream, "message", "msg-provider-wake-1")
      assert wake_msg["providerWake"] == true
      assert wake_msg["originRunId"] == "run-flow-1"

      wake_run =
        stream
        |> StreamState.list("run")
        |> Enum.find(&(&1["userMessageId"] == "msg-provider-wake-1"))

      assert is_map(wake_run)

      # Wait for fail_prepared (no Claude runtime in unit test) before completing the wake run.
      wait_for(fn ->
        StreamState.get(Streams.state(thread_id), "run")[wake_run["id"]]["status"] == "failed"
      end)

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"run", wake_run["id"], %{"s" => %{"status" => "running"}}},
          {"message", "asst-provider-wake-1",
           %{
             "s" => %{
               "id" => "asst-provider-wake-1",
               "threadId" => thread_id,
               "runId" => wake_run["id"],
               "role" => "assistant",
               "text" => "Background work done",
               "createdAt" => "2026-01-01T00:05:00Z"
             }
           }}
        ])

      :ok = TurnWriter.abandon(thread_id, wake_run["id"], "completed", nil)

      wait_runs(flow_c, 2)
      assert state_value(flow_c, "last")["runId"] == wake_run["id"]
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true
      Process.sleep(80)
      assert runs(flow_a) == []
      assert runs(flow_b) == []

      # A subsequent ordinary user turn in the same thread MUST NOT inherit flow origin.
      seed_active_turn(thread_id, "run-user-3",
        assistant_text: "Manual follow-up",
        run_extra: %{"ordinal" => 3}
      )

      :ok = TurnWriter.abandon(thread_id, "run-user-3", "completed", nil)

      wait_runs(flow_b, 1)
      assert state_value(flow_b, "last")["runId"] == "run-user-3"
      assert state_value(flow_b, "last")["originFlowId"] == nil
      refute state_value(flow_b, "last")["fromFlow"] == true
    end

    test "reads finished turn answer text even after the assistant message has been demoted to cold storage" do
      previous = Application.get_env(:hal_c2, :stream_hot_items)
      Application.put_env(:hal_c2, :stream_hot_items, 2)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, :stream_hot_items, previous),
          else: Application.delete_env(:hal_c2, :stream_hot_items)
      end)

      {flow_id, _t, _w} = recording_flow("Cold answer", "trigger.turn", %{})
      thread_id = "cold-answer-thread"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-1", "title" => "Cold answer"}}},
          {"run", "run-target",
           %{
             "s" => %{
               "id" => "run-target",
               "threadId" => thread_id,
               "ordinal" => 0,
               "userMessageId" => "user-target",
               "status" => "completed",
               "createdAt" => "2026-01-01T00:00:00Z"
             }
           }},
          {"message", "user-target",
           %{
             "s" => %{
               "id" => "user-target",
               "threadId" => thread_id,
               "runId" => "run-target",
               "role" => "user",
               "text" => "Summarize",
               "createdAt" => "2026-01-01T00:00:00Z"
             }
           }},
          {"message", "asst-target",
           %{
             "s" => %{
               "id" => "asst-target",
               "threadId" => thread_id,
               "runId" => "run-target",
               "role" => "assistant",
               "text" => "Demoted final answer",
               "createdAt" => "2026-01-01T00:00:01Z"
             }
           }}
        ])

      # Push newer settled runs so run-target's assistant message is demoted below stream.floor.
      for i <- 1..6 do
        rid = "run-newer-#{i}"

        {:ok, _} =
          Streams.commit(thread_id, :thread, [
            {"run", rid,
             %{
               "s" => %{
                 "id" => rid,
                 "threadId" => thread_id,
                 "ordinal" => i,
                 "userMessageId" => "user-newer-#{i}",
                 "status" => "completed",
                 "createdAt" => "2026-01-01T00:0#{i}:00Z"
               }
             }},
            {"turn-item", "item-newer-#{i}-a",
             %{"s" => %{"id" => "item-newer-#{i}-a", "runId" => rid, "text" => "A"}}},
            {"turn-item", "item-newer-#{i}-b",
             %{"s" => %{"id" => "item-newer-#{i}-b", "runId" => rid, "text" => "B"}}}
          ])
      end

      stream = Streams.state(thread_id)
      assert stream.floor != nil
      assert StreamState.get(stream, "message")["asst-target"] == nil

      :ok = Flows.turn_finished(thread_id, "run-target", "completed")

      wait_runs(flow_id, 1)
      assert state_value(flow_id, "last")["runId"] == "run-target"
      assert state_value(flow_id, "last")["text"] == "Demoted final answer"
    end

    test "deleting a thread with a running turn emits cancelled once without duplicate from late abandon" do
      {flow_id, _t, _w} =
        recording_flow("Cancelled turns", "trigger.turn", %{"statuses" => ["cancelled"]})

      thread_id = "delete-running-thread"
      run_id = "run-delete-1"

      seed_active_turn(thread_id, run_id,
        project_id: "proj-cancel",
        title: "Deleted mid-turn",
        assistant_text: "Partial work"
      )

      assert {:ok, _} =
               Orchestration.dispatch(%{
                 "type" => "thread.delete",
                 "commandId" => "cmd-delete-1",
                 "threadId" => thread_id
               })

      [_] = wait_runs(flow_id, 1)
      assert state_value(flow_id, "last")["runId"] == run_id
      assert state_value(flow_id, "last")["status"] == "cancelled"

      # A late TurnWriter.abandon for the already-cancelled run must not emit a second event.
      :ok = TurnWriter.abandon(thread_id, run_id, "cancelled", nil)
      Process.sleep(80)
      assert length(runs(flow_id)) == 1
    end

    test "failing a prepared run before provider start emits failed to trigger.turn" do
      {flow_id, _t, _w} =
        recording_flow("Failed before start", "trigger.turn", %{"statuses" => ["failed"]})

      thread_id = "fail-prepared-thread"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{
             "s" => %{
               "id" => thread_id,
               "projectId" => "proj-fail-prepared",
               "title" => "Never started",
               "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
             }
           }}
        ])

      assert {:ok, _} =
               Orchestration.dispatch(%{
                 "type" => "message.dispatch",
                 "commandId" => "cmd-fail-prepared-1",
                 "threadId" => thread_id,
                 "messageId" => "msg-fail-prepared-1",
                 "text" => "Do work",
                 "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
               })

      [_] = wait_runs(flow_id, 1)
      assert state_value(flow_id, "last")["threadId"] == thread_id
      assert state_value(flow_id, "last")["status"] == "failed"
    end

    test "editing an unrelated node keeps unchanged turn trigger registered during rearm" do
      {flow_id, t, w} =
        recording_flow("Stable registration", "trigger.turn", %{"projectId" => "proj-stable"})

      # Add a schedule trigger alongside the turn trigger so rearm performs synchronous schedule work.
      _sched = add_node(flow_id, "trigger.schedule", %{"cadence" => "hourly"}, 100)

      # Updating the unrelated state.write node must leave the turn trigger armed without dropping it.
      {:ok, _} =
        Flows.update_node(%{
          "flowId" => flow_id,
          "nodeId" => w,
          "config" => %{"key" => "updated_key"}
        })

      assert [{^flow_id, ^t, %{"projectId" => "proj-stable"}}] =
               Enum.filter(Live.armed(:turn), &(elem(&1, 0) == flow_id))
    end
  end

  describe "trigger.page" do
    test "fires on page create, block update, rename, trash (deleted), and restore (updated), ignoring purge of trashed page" do
      {:ok, space} = Space.create("Docs")
      space_id = space["id"]

      {:ok, %{"id" => flow_id}} = Flows.create("Watch Docs")
      t = add_node(flow_id, "trigger.page", %{"spaceId" => space_id}, 0)
      w_page = add_node(flow_id, "state.write", %{"key" => "page"}, 300)
      w_text = add_node(flow_id, "state.write", %{"key" => "text"}, 300)
      w_change = add_node(flow_id, "state.write", %{"key" => "change"}, 300)
      w_event = add_node(flow_id, "state.write", %{"key" => "event"}, 300)
      wire(flow_id, t, "page", w_page, "value")
      wire(flow_id, t, "text", w_text, "value")
      wire(flow_id, t, "change", w_change, "value")
      wire(flow_id, t, "event", w_event, "value")
      {:ok, _} = Flows.set_enabled(flow_id, true)

      # 1. Create page
      {:ok, page} = Space.create_page(space_id, "Runbook")
      page_id = page["id"]
      wait_runs(flow_id, 1)
      assert state_value(flow_id, "change") == "created"
      assert state_value(flow_id, "page")["pageId"] == page_id
      assert state_value(flow_id, "page")["spaceId"] == space_id
      assert state_value(flow_id, "page")["title"] == "Runbook"
      rev1 = state_value(flow_id, "page")["revision"]
      assert is_integer(rev1) and rev1 > 0

      # 2. Insert block -> updated with rendered markdown
      {:ok, _block} =
        Space.insert_block(space_id, page_id, %{
          "kind" => "paragraph",
          "text" => "Restart gently."
        })

      wait_runs(flow_id, 2)
      assert state_value(flow_id, "change") == "updated"
      assert state_value(flow_id, "text") =~ "Restart gently."
      rev2 = state_value(flow_id, "page")["revision"]
      assert rev2 > rev1

      # 3. Rename page -> updated
      {:ok, _} = Space.rename_page(space_id, page_id, "Ops Runbook")
      wait_runs(flow_id, 3)
      assert state_value(flow_id, "change") == "updated"
      assert state_value(flow_id, "page")["title"] == "Ops Runbook"

      # 4. Trash page -> deleted
      {:ok, _} = Space.trash_page(space_id, page_id)
      wait_runs(flow_id, 4)
      assert state_value(flow_id, "change") == "deleted"
      assert state_value(flow_id, "text") == ""

      # 5. Restore page -> updated
      {:ok, _} = Space.restore_page(space_id, page_id)
      wait_runs(flow_id, 5)
      assert state_value(flow_id, "change") == "updated"

      # 6. Trash then permanently delete: trash fires deleted, purge of already-trashed does NOT re-fire.
      {:ok, _} = Space.trash_page(space_id, page_id)
      wait_runs(flow_id, 6)
      assert state_value(flow_id, "change") == "deleted"

      {:ok, _} = Space.delete_page(space_id, page_id)
      Process.sleep(80)
      assert length(runs(flow_id)) == 6
    end

    test "filters by spaceId, pageId, and events, ignores metadata-only writes, and deduplicates by revision" do
      {:ok, space_a} = Space.create("Alpha")
      {:ok, space_b} = Space.create("Beta")
      {:ok, page_1} = Space.create_page(space_a["id"], "Target")
      {:ok, page_2} = Space.create_page(space_a["id"], "Other")

      {flow_id, _t, _w} =
        recording_flow("Only target updates", "trigger.page", %{
          "spaceId" => space_a["id"],
          "pageId" => page_1["id"],
          "events" => ["updated"]
        })

      # Different Space -> ignored
      {:ok, _} = Space.create_page(space_b["id"], "Noise")
      # Different page in same Space -> ignored
      {:ok, _} =
        Space.insert_block(space_a["id"], page_2["id"], %{"kind" => "paragraph", "text" => "Hi"})

      # Schedule metadata write on target page -> ignored
      :ok =
        SpaceSchedule.show(
          %{"spaceId" => space_a["id"], "pageId" => page_1["id"]},
          %{"enabled" => true, "nextRunAt" => "2026-01-01T00:00:00Z"}
        )

      # Target page content update -> fires once
      {:ok, _} =
        Space.insert_block(space_a["id"], page_1["id"], %{
          "kind" => "paragraph",
          "text" => "Watched edit"
        })

      [_] = wait_runs(flow_id, 1)
      last = state_value(flow_id, "last")
      assert last["pageId"] == page_1["id"]
      assert last["text"] =~ "Watched edit"

      # Re-delivering the same revision does not start a second run.
      :ok = Flows.page_event(last)
      Process.sleep(60)
      assert length(runs(flow_id)) == 1

      # Identical scheduled write twice: first fires (new generated block), second is no-op.
      {:ok, _} = SpaceSchedule.write(space_a["id"], page_1["id"], "Generated summary")
      wait_runs(flow_id, 2)
      {:ok, _} = SpaceSchedule.write(space_a["id"], page_1["id"], "Generated summary")
      Process.sleep(80)
      assert length(runs(flow_id)) == 2
    end

    test "self-writing flow (trigger.page -> page.write) never loops, even with ignoreFlowWrites false" do
      {:ok, space} = Space.create("Notes")
      {:ok, page} = Space.create_page(space["id"], "Scratch")
      space_id = space["id"]
      page_id = page["id"]

      # Flow A watches page P (even with ignoreFlowWrites: false) and writes back to page P via page.write!
      {:ok, %{"id" => flow_a}} = Flows.create("Self writer")

      t_a =
        add_node(
          flow_a,
          "trigger.page",
          %{
            "spaceId" => space_id,
            "pageId" => page_id,
            "events" => ["updated"],
            "ignoreFlowWrites" => false
          },
          0
        )

      tpl =
        add_node(
          flow_a,
          "text.template",
          %{"template" => "Echo: {{value}}"},
          200
        )

      pw = add_node(flow_a, "page.write", %{}, 400)
      wire(flow_a, t_a, "text", tpl, "variables")
      wire(flow_a, t_a, "page", pw, "page")
      wire(flow_a, tpl, "text", pw, "text")
      {:ok, _} = Flows.set_enabled(flow_a, true)

      # Flow B uses default ignoreFlowWrites (true): hears the user's edit, ignores Flow A's page.write.
      {flow_b, _tb, _wb} =
        recording_flow("Observer default", "trigger.page", %{
          "spaceId" => space_id,
          "pageId" => page_id,
          "events" => ["updated"]
        })

      # Flow C opts into flow writes: hears BOTH the user's edit and Flow A's page.write.
      {flow_c, _tc, _wc} =
        recording_flow("Observer all", "trigger.page", %{
          "spaceId" => space_id,
          "pageId" => page_id,
          "events" => ["updated"],
          "ignoreFlowWrites" => false
        })

      # User edits the page once.
      {:ok, _} =
        Space.insert_block(space_id, page_id, %{"kind" => "paragraph", "text" => "Hello world"})

      # Flow A runs once and writes the generated block; Flow C sees both edits (2 runs).
      wait_runs(flow_a, 1)
      wait_runs(flow_c, 2)
      wait_runs(flow_b, 1)

      # Confirm Flow A's page.write actually landed on the page, and did NOT re-trigger Flow A or Flow B.
      wait_for(fn ->
        {:ok, md} = Space.export_markdown(space_id, page_id)
        md =~ "Echo:"
      end)

      Process.sleep(100)
      assert length(runs(flow_a)) == 1
      assert length(runs(flow_b)) == 1
      assert length(runs(flow_c)) == 2
    end

    test "agent edits from a flow-started thread carry originFlowId and do not self-loop" do
      {:ok, space} = Space.create("Agent Space")
      {:ok, page} = Space.create_page(space["id"], "Spec")

      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      {flow_b, _tb, _wb} =
        recording_flow("Flow B", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"]
        })

      {flow_c, _tc, _wc} =
        recording_flow("Flow C", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      # Seed an active agent thread launched by Flow A.
      seed_active_turn("agent-thread-a", "run-a", user_extra: %{"flowId" => flow_a})

      # That agent edits the page via Space.insert_block with Space.agent(thread_id).
      {:ok, _} =
        Space.insert_block(
          space["id"],
          page["id"],
          %{"kind" => "paragraph", "text" => "Agent note"},
          :last,
          Space.agent("agent-thread-a")
        )

      # Flow C hears it; Flow A (self-loop) and Flow B (default ignoreFlowWrites) do not.
      wait_runs(flow_c, 1)
      Process.sleep(80)
      assert runs(flow_a) == []
      assert runs(flow_b) == []
    end

    test "turning a flow off disarms its page trigger" do
      {:ok, space} = Space.create("Quiet")

      {flow_id, _t, _w} =
        recording_flow("Toggle page", "trigger.page", %{"spaceId" => space["id"]})

      {:ok, _} = Flows.set_enabled(flow_id, false)

      {:ok, _} = Space.create_page(space["id"], "Silent page")
      Process.sleep(80)
      assert runs(flow_id) == []
    end

    test "editing, deleting, or holding an armed page trigger clears stale registrations" do
      {:ok, space} = Space.create("Mutable")
      {:ok, page_a} = Space.create_page(space["id"], "Page A")
      {:ok, page_b} = Space.create_page(space["id"], "Page B")

      {flow_id, t, _w} =
        recording_flow("Editable page", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page_a["id"],
          "events" => ["updated"]
        })

      assert [{^flow_id, ^t, %{"pageId" => page_a_id}}] =
               Enum.filter(Live.armed(:page), &(elem(&1, 0) == flow_id))

      assert page_a_id == page_a["id"]

      # Narrow filter to page_b while enabled: page_a stops firing, page_b fires once, no duplicates.
      {:ok, _} =
        Flows.update_node(%{
          "flowId" => flow_id,
          "nodeId" => t,
          "config" => %{
            "spaceId" => space["id"],
            "pageId" => page_b["id"],
            "events" => ["updated"]
          }
        })

      assert [{^flow_id, ^t, %{"pageId" => page_b_id}}] =
               Enum.filter(Live.armed(:page), &(elem(&1, 0) == flow_id))

      assert page_b_id == page_b["id"]

      {:ok, _} =
        Space.insert_block(space["id"], page_a["id"], %{
          "kind" => "paragraph",
          "text" => "Ignored edit on A"
        })

      Process.sleep(60)
      assert runs(flow_id) == []

      {:ok, _} =
        Space.insert_block(space["id"], page_b["id"], %{
          "kind" => "paragraph",
          "text" => "Watched edit on B"
        })

      [_] = wait_runs(flow_id, 1)
      Process.sleep(60)
      assert length(runs(flow_id)) == 1

      # Deleting the armed trigger node while enabled stops firing.
      {:ok, _} = Flows.remove_nodes(%{"flowId" => flow_id, "nodeIds" => [t]})
      assert Enum.filter(Live.armed(:page), &(elem(&1, 0) == flow_id)) == []

      {:ok, _} =
        Space.insert_block(space["id"], page_b["id"], %{
          "kind" => "paragraph",
          "text" => "After delete"
        })

      Process.sleep(60)
      assert length(runs(flow_id)) == 1

      # Holding an enabled flow with an armed page trigger stops firing.
      {held_flow, _ht, _hw} =
        recording_flow("Held page", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page_b["id"],
          "events" => ["updated"]
        })

      assert length(Enum.filter(Live.armed(:page), &(elem(&1, 0) == held_flow))) == 1
      hold_flow!(held_flow)
      assert Enum.filter(Live.armed(:page), &(elem(&1, 0) == held_flow)) == []

      {:ok, _} =
        Space.insert_block(space["id"], page_b["id"], %{
          "kind" => "paragraph",
          "text" => "While held"
        })

      Process.sleep(60)
      assert runs(held_flow) == []
    end

    test "delegated child thread editing a Space page inherits ancestor flow origin" do
      {:ok, space} = Space.create("Delegated Space")
      {:ok, page} = Space.create_page(space["id"], "Worker Spec")

      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      {flow_b, _tb, _wb} =
        recording_flow("Flow B", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"]
        })

      {flow_c, _tc, _wc} =
        recording_flow("Flow C", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      seed_active_turn("page-parent-a", "run-page-parent",
        user_extra: %{"flowId" => flow_a},
        subagents: [
          %{
            "id" => "page-task-1",
            "threadId" => "page-parent-a",
            "runId" => "run-page-parent",
            "childThreadId" => "page-child-a",
            "origin" => "app_owned",
            "status" => "running"
          }
        ]
      )

      seed_active_turn("page-child-a", "run-page-child",
        user_message_id: "message:delegate:page-child",
        thread_extra: %{
          "lineage" => %{
            "parentThreadId" => "page-parent-a",
            "relationshipToParent" => "subagent",
            "rootThreadId" => "page-parent-a"
          }
        }
      )

      {:ok, _} =
        Space.insert_block(
          space["id"],
          page["id"],
          %{"kind" => "paragraph", "text" => "Delegated worker note"},
          :last,
          Space.agent("page-child-a")
        )

      wait_runs(flow_c, 1)
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true
      Process.sleep(80)
      assert runs(flow_a) == []
      assert runs(flow_b) == []
    end

    test "user version-restore that only deletes flow-agent blocks is attributed to the user and fires ignoreFlowWrites" do
      {:ok, space} = Space.create("Restore Space")
      {:ok, page} = Space.create_page(space["id"], "Changelog")
      space_id = space["id"]
      page_id = page["id"]

      {:ok, _} =
        Space.insert_block(space_id, page_id, %{
          "kind" => "paragraph",
          "text" => "User baseline"
        })

      {:ok, %{versions: [%{version: baseline_version} | _]}} =
        Space.page_versions(space_id, page_id)

      # Seed a flow-originating agent thread.
      {:ok, %{"id" => writer_flow}} = Flows.create("Writer Flow")

      seed_active_turn("restore-agent-thread", "run-restore-agent",
        user_extra: %{"flowId" => writer_flow}
      )

      # Watcher ignores flow writes (default ignoreFlowWrites: true).
      {watcher_flow, _tw, _ww} =
        recording_flow("Watch user restores", "trigger.page", %{
          "spaceId" => space_id,
          "pageId" => page_id,
          "events" => ["updated"]
        })

      # Flow agent adds a block: ignored by watcher.
      {:ok, _} =
        Space.insert_block(
          space_id,
          page_id,
          %{"kind" => "paragraph", "text" => "Added by flow agent"},
          :last,
          Space.agent("restore-agent-thread")
        )

      Process.sleep(80)
      assert runs(watcher_flow) == []

      # User restores baseline version, which ONLY deletes the block added by the flow agent.
      assert {:ok, _} = Space.restore_page_version(space_id, page_id, baseline_version)

      [_] = wait_runs(watcher_flow, 1)
      event = state_value(watcher_flow, "last")
      assert event["author"] == %{"type" => "user"}
      refute event["fromFlow"] == true
      assert event["originFlowId"] == nil
      assert event["text"] =~ "User baseline"
      refute event["text"] =~ "Added by flow agent"
    end

    test "attributes agent page edit using the writing runId even if an ordinary user turn starts immediately after" do
      {:ok, space} = Space.create("Race Space")
      {:ok, page} = Space.create_page(space["id"], "Race Doc")

      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      {flow_b, _tb, _wb} =
        recording_flow("Flow B", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"]
        })

      {flow_c, _tc, _wc} =
        recording_flow("Flow C", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      # Thread has completed flow run (run-flow-a) AND a newer active ordinary user run (run-user-b).
      seed_active_turn("shared-agent-thread", "run-flow-a",
        run_extra: %{"ordinal" => 1, "status" => "completed"},
        user_extra: %{"flowId" => flow_a}
      )

      seed_active_turn("shared-agent-thread", "run-user-b",
        run_extra: %{"ordinal" => 2, "status" => "running"}
      )

      # An edit stamped with run-flow-a MUST still be attributed to Flow A even though run-user-b is now active.
      {:ok, _} =
        Space.insert_block(
          space["id"],
          page["id"],
          %{"kind" => "paragraph", "text" => "Written by flow run"},
          :last,
          Space.agent("shared-agent-thread", "run-flow-a")
        )

      wait_runs(flow_c, 1)
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true
      Process.sleep(80)
      assert runs(flow_a) == []
      assert runs(flow_b) == []

      # An edit stamped with the ordinary user run-user-b is NOT attributed to Flow A.
      {:ok, _} =
        Space.insert_block(
          space["id"],
          page["id"],
          %{"kind" => "paragraph", "text" => "Written by user run"},
          :last,
          Space.agent("shared-agent-thread", "run-user-b")
        )

      wait_runs(flow_b, 1)
      assert state_value(flow_b, "last")["originFlowId"] == nil
      refute state_value(flow_b, "last")["fromFlow"] == true
    end

    test "selects latest run by ordinal rather than lexical id when no run is active" do
      {:ok, space} = Space.create("Ordinal Space")
      {:ok, page} = Space.create_page(space["id"], "Ordinal Doc")

      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      {flow_b, _tb, _wb} =
        recording_flow("Flow B", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"]
        })

      thread_id = "ordinal-selection-thread"

      # Older flow run has a lexically GREATER id ("run-zzz") and no createdAt (production shape),
      # while newer ordinary user run has a lexically SMALLER id ("run-aaa") and higher ordinal.
      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-1", "title" => "Ordinal"}}},
          {"message", "msg-zzz",
           %{
             "s" => %{
               "id" => "msg-zzz",
               "threadId" => thread_id,
               "role" => "user",
               "text" => "Flow run",
               "flowId" => flow_a
             }
           }},
          {"run", "run-zzz",
           %{
             "s" => %{
               "id" => "run-zzz",
               "threadId" => thread_id,
               "ordinal" => 1,
               "userMessageId" => "msg-zzz",
               "status" => "completed",
               "requestedAt" => "2026-01-01T00:00:00Z"
             }
           }},
          {"message", "msg-aaa",
           %{
             "s" => %{
               "id" => "msg-aaa",
               "threadId" => thread_id,
               "role" => "user",
               "text" => "User run"
             }
           }},
          {"run", "run-aaa",
           %{
             "s" => %{
               "id" => "run-aaa",
               "threadId" => thread_id,
               "ordinal" => 2,
               "userMessageId" => "msg-aaa",
               "status" => "completed",
               "requestedAt" => "2026-01-01T00:01:00Z"
             }
           }}
        ])

      # Legacy author without runId resolves latest run by ordinal -> run-aaa (user run, not flow_a).
      {:ok, _} =
        Space.insert_block(
          space["id"],
          page["id"],
          %{"kind" => "paragraph", "text" => "Ordinal test"},
          :last,
          Space.agent(thread_id)
        )

      wait_runs(flow_b, 1)
      assert state_value(flow_b, "last")["originFlowId"] == nil
      refute state_value(flow_b, "last")["fromFlow"] == true
    end

    test "skips page event dispatch entirely for pages and spaces no armed trigger matches" do
      {:ok, space_watched} = Space.create("Watched Space")
      {:ok, space_other} = Space.create("Other Space")
      {:ok, page_watched} = Space.create_page(space_watched["id"], "Watched")
      {:ok, page_other} = Space.create_page(space_watched["id"], "Unwatched")

      {_flow_id, _t, _w} =
        recording_flow("Scoped watcher", "trigger.page", %{
          "spaceId" => space_watched["id"],
          "pageId" => page_watched["id"],
          "events" => ["updated"]
        })

      parent = self()
      ref = make_ref()
      handler = {:test_page_scope_filter, ref}

      :ok =
        :telemetry.attach(
          handler,
          [:hal_c2, :flows, :trigger_dispatched],
          fn _event, _measurements, meta, _config ->
            send(parent, {:dispatched, ref, meta})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      # Edits to another space or another page in the same space should be filtered BEFORE dispatch.
      {:ok, _} = Space.create_page(space_other["id"], "Ignored in other space")

      {:ok, _} =
        Space.insert_block(space_watched["id"], page_other["id"], %{
          "kind" => "paragraph",
          "text" => "Ignored page"
        })

      refute_receive {:dispatched, ^ref, %{kind: :page}}, 120

      # An edit to the watched page dispatches and exports accurate Markdown.
      {:ok, _} =
        Space.insert_block(space_watched["id"], page_watched["id"], %{
          "kind" => "paragraph",
          "text" => "Matched edit"
        })

      assert_receive {:dispatched, ^ref,
                      %{
                        kind: :page,
                        page_id: pid,
                        event: %{"text" => text}
                      }},
                     2_000

      assert pid == page_watched["id"]
      assert text =~ "Matched edit"
    end
  end

  describe "runtime state upgrades" do
    test "Pi.ThreadRuntime.code_change/3 migrates v14 to v15 preserving active run id" do
      assert {:ok, %{v: 15, last_run_id: nil}} =
               HalC2.Pi.ThreadRuntime.code_change(nil, %{v: 14, turn: nil}, nil)

      assert {:ok, %{v: 15, last_run_id: "run-in-flight"}} =
               HalC2.Pi.ThreadRuntime.code_change(
                 nil,
                 %{v: 14, turn: %{ids: %{run: "run-in-flight"}}},
                 nil
               )
    end

    test "Codex.ThreadRuntime.code_change/3 preserves last_run for wake origin attribution" do
      assert {:ok, %{last_run: "run-codex-1"}} =
               HalC2.Codex.ThreadRuntime.code_change(
                 nil,
                 %{v: 3, turn: nil, last_run: "run-codex-1"},
                 nil
               )
    end
  end
end
