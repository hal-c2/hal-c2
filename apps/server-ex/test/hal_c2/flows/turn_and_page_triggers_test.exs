defmodule HalC2.Flows.TurnAndPageTriggersTest do
  use ExUnit.Case, async: false

  alias HalC2.{Flows, Orchestration, ScheduledTasks, Space, StreamState, Streams}
  alias HalC2.Flows.{NodeTypes, Nodes}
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

  # Creates a thread with an active run + user message + assistant message, ready for TurnWriter.abandon/4.
  defp seed_active_turn(thread_id, run_id, opts \\ []) do
    project_id = Keyword.get(opts, :project_id, "proj-1")
    title = Keyword.get(opts, :title, "Fix login")
    user_msg_id = Keyword.get(opts, :user_message_id, "user-#{run_id}")
    assistant_text = Keyword.get(opts, :assistant_text, "All done.")
    user_extra = Keyword.get(opts, :user_extra, %{})

    :ok =
      Streams.transact(thread_id, :thread, fn state ->
        user_msg =
          Map.merge(
            %{
              "id" => user_msg_id,
              "threadId" => thread_id,
              "role" => "user",
              "text" => "Please fix it",
              "createdAt" => "2026-01-01T00:00:00Z"
            },
            user_extra
          )

        assistant_msg = %{
          "id" => "asst-#{run_id}",
          "threadId" => thread_id,
          "runId" => run_id,
          "role" => "assistant",
          "text" => assistant_text,
          "createdAt" => "2026-01-01T00:00:01Z"
        }

        thread = %{
          "id" => thread_id,
          "projectId" => project_id,
          "title" => title,
          "activeRunId" => run_id
        }

        run = %{
          "id" => run_id,
          "threadId" => thread_id,
          "userMessageId" => user_msg_id,
          "status" => "running",
          "createdAt" => "2026-01-01T00:00:00Z"
        }

        changes = [
          Orchestration.upsert(state, "thread", thread_id, fn _ -> thread end),
          Orchestration.upsert(state, "message", user_msg_id, fn _ -> user_msg end),
          Orchestration.upsert(state, "message", assistant_msg["id"], fn _ -> assistant_msg end),
          Orchestration.upsert(state, "run", run_id, fn _ -> run end)
        ]

        {changes, :ok}
      end)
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
  end
end
