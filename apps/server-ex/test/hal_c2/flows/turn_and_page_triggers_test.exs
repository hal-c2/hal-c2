defmodule HalC2.Flows.TurnAndPageTriggersTest do
  use ExUnit.Case, async: false

  alias HalC2.{Flows, Orchestration, ScheduledTasks, Space, StreamState, Streams}
  alias HalC2.Flows.{Live, NodeTypes, Nodes, Run, State}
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
    # A wake still starting its turn when a test ends stops with it. Unsupervised it
    # lives on and starts a provider in the next test's MC.
    start_supervised!(HalC2.Orchestration.Wake)

    # A thread whose project has no folder works in the MC's directory, and a turn starts
    # with a checkpoint of it: a repository of the test's own here, not this checkout.
    checkout = File.cwd!()
    repository = Path.join(dir, "checkout")
    File.mkdir_p!(repository)

    # Nor does git take a repository the tests were started for (`GIT_DIR`, in a hook).
    {_, 0} =
      System.cmd("git", ~w(init -q -b main),
        cd: repository,
        env: [
          {"GIT_CONFIG_GLOBAL", "/dev/null"}
          | Enum.map(HalC2.Git.inherited_overrides(), &{&1, nil})
        ]
      )

    File.cd!(repository)
    on_exit(fn -> File.cd!(checkout) end)
    :ok
  end

  # A stand-in effects worker that answers every call `:ok`, the first after putting
  # `HalC2.Streams.Tasks` back under its name (`tasks_back_on_first_effect_call/0`).
  defmodule EffectsStandIn do
    use GenServer

    def start_link(tasks),
      do: GenServer.start_link(__MODULE__, tasks, name: HalC2.Orchestration.Effects)

    @impl true
    def init(tasks), do: {:ok, tasks}

    @impl true
    def handle_call(_call, _from, nil), do: {:reply, :ok, nil}

    def handle_call(_call, _from, tasks) do
      Process.register(tasks, Streams.Tasks)
      {:reply, :ok, nil}
    end
  end

  # `HalC2.Streams.Tasks` is down (its name unregistered, so `Streams.Tasks.start/1`
  # answers `:stopped`) until the first call to the effects worker: the clean-up after
  # an end runs with the task supervisor back.
  defp tasks_back_on_first_effect_call do
    tasks = Process.whereis(Streams.Tasks)
    Process.unregister(Streams.Tasks)
    start_supervised!({EffectsStandIn, tasks})
  end

  # A stand-in `HalC2.Streams.Tasks` that answers the first worker it is asked for as
  # started, though that worker goes before it runs, and puts the real one back.
  defmodule LosesFirstTask do
    use GenServer

    def start_link(tasks), do: GenServer.start_link(__MODULE__, tasks)

    @impl true
    def init(tasks), do: {:ok, tasks}

    @impl true
    def handle_call(_start, _from, tasks) do
      Process.unregister(Streams.Tasks)
      Process.register(tasks, Streams.Tasks)
      {:reply, {:ok, spawn(fn -> :ok end)}, nil}
    end
  end

  defp first_task_lost do
    tasks = Process.whereis(Streams.Tasks)
    Process.unregister(Streams.Tasks)
    Process.register(start_supervised!({LosesFirstTask, tasks}), Streams.Tasks)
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
  # A runtime the test started, stopped unless it already went: it can end between an
  # alive check and the stop, which then exits the test's on_exit.
  defp stop_runtime(pid) do
    GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end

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

  # A flow keeping none of its turn trigger's values: the turn's text waits on a
  # proposal, whose approval writes it to the flow's state as "text".
  # As `keeps_none_flow/0`, with a template between the turn's text and the proposal.
  defp template_flow do
    {:ok, %{"id" => flow_id}} = Flows.create("Builds text")
    {:ok, _} = Flows.set_keep_trigger_values(flow_id, false)
    turn = add_node(flow_id, "trigger.turn", %{"projectId" => "proj-a"}, 0)
    t = add_node(flow_id, "text.template", %{"template" => "They said: {{value}}"}, 200)
    p = add_node(flow_id, "proposal", %{"text" => "Save the answer?"}, 300)
    w = add_node(flow_id, "state.write", %{"key" => "text"}, 600)
    wire(flow_id, turn, "text", t, "variables")
    wire(flow_id, t, "text", p, "value")
    wire(flow_id, p, "approved", w, "value")
    {:ok, _} = Flows.set_enabled(flow_id, true)
    {flow_id, t, p, w}
  end

  # All a run stores: its outputs, its checkpoint and its receipt.
  defp stored(flow_id, run_id) do
    receipt = Enum.find(runs(flow_id), &(&1["id"] == run_id))

    JSON.encode!([State.outputs(flow_id, run_id), State.checkpoint(flow_id, run_id), receipt])
  end

  defp keeps_none_flow do
    {:ok, %{"id" => flow_id}} = Flows.create("Keeps none")
    {:ok, _} = Flows.set_keep_trigger_values(flow_id, false)
    t = add_node(flow_id, "trigger.turn", %{"projectId" => "proj-a"}, 0)
    p = add_node(flow_id, "proposal", %{"text" => "Save the answer?"}, 300)
    w = add_node(flow_id, "state.write", %{"key" => "text"}, 600)
    wire(flow_id, t, "text", p, "value")
    wire(flow_id, p, "approved", w, "value")
    {:ok, _} = Flows.set_enabled(flow_id, true)
    {flow_id, p, w}
  end

  defp proposal_waits(flow_id) do
    wait_for(fn ->
      match?([run] when is_map(run), runs(flow_id)) and Run.proposal_waits?(hd(runs(flow_id)))
    end)

    [%{"id" => run_id}] = runs(flow_id)
    run_id
  end

  # Approves the run's proposal while the flows are stopped, and starts them again, so
  # the run is taken up from its checkpoint: what it ended as.
  defp restart_approving(flow_id, run_id, proposal) do
    :ok = stop_supervised(Flows.Supervisor)
    assert {:ok, _} = Run.decide(flow_id, run_id, proposal, "approved")
    start_supervised!(Flows.Supervisor)
    wait_for(fn -> hd(runs(flow_id))["status"] in ~w(completed failed) end)
    hd(runs(flow_id))
  end

  # Takes run `run_id`'s answer out of its thread, as one never given.
  defp drop_answer(thread_id, run_id),
    do: put_answer(thread_id, run_id, %{"runId" => "run-elsewhere", "role" => "user"})

  # Answers run `run_id` with `text` instead, as a later turn under the same run id does.
  defp change_answer(thread_id, run_id, text),
    do: put_answer(thread_id, run_id, %{"text" => text})

  defp put_answer(thread_id, run_id, fields) do
    :ok =
      Streams.transact(thread_id, :thread, fn state ->
        {[
           Orchestration.upsert(state, "message", "asst-#{run_id}", &Map.merge(&1, fields))
         ], :ok}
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

      assert Enum.map(turn["config"], & &1["key"]) ==
               ~w(projectId statuses ignoreFlowThreads includeText)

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
      assert :ok = Nodes.Turn.validate(%{"includeText" => false})
      assert {:error, _} = Nodes.Turn.validate(%{"includeText" => "no"})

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

    # Regression (CodeRabbit on #3023): the shipped turn-to-memory flow wired the turn's
    # answer through, so every run's kept outputs held the raw text it was asked to redact.
    test "with includeText off it passes on none of the turn's text" do
      event = %{"threadId" => "t1", "runId" => "r1", "status" => "completed", "text" => "secret"}

      assert {:ok, outputs} = Nodes.Turn.run(%{}, %{"includeText" => false}, %{trigger: event})
      refute Map.has_key?(outputs, "text")
      assert outputs["event"] == Map.delete(event, "text")
      assert outputs["thread"] == %{"threadId" => "t1"}

      assert {:ok, %{"text" => "secret", "event" => ^event}} =
               Nodes.Turn.run(%{}, %{}, %{trigger: event})
    end

    # A flow that does not keep its trigger's values keeps no turn answer while its
    # proposal waits, and a run taken up after a restart reads it again from the thread.
    test "a run that kept none of its turn's text reads it again from the thread on resume" do
      {:ok, %{"id" => flow_id}} = Flows.create("Keeps none")
      {:ok, _} = Flows.set_keep_trigger_values(flow_id, false)
      t = add_node(flow_id, "trigger.turn", %{"projectId" => "proj-a"}, 0)
      p = add_node(flow_id, "proposal", %{"text" => "Save the answer?"}, 300)
      w = add_node(flow_id, "state.write", %{"key" => "text"}, 600)
      wire(flow_id, t, "text", p, "value")
      wire(flow_id, p, "approved", w, "value")
      {:ok, _} = Flows.set_enabled(flow_id, true)

      seed_active_turn("thread-1", "run-1",
        project_id: "proj-a",
        assistant_text: "Launch is May."
      )

      :ok = TurnWriter.abandon("thread-1", "run-1", "completed", nil)

      wait_for(fn ->
        match?([run] when is_map(run), runs(flow_id)) and Run.proposal_waits?(hd(runs(flow_id)))
      end)

      [%{"id" => run_id}] = runs(flow_id)

      stored = JSON.encode!([State.outputs(flow_id, run_id), State.checkpoint(flow_id, run_id)])
      refute stored =~ "Launch is May."

      :ok = stop_supervised(Flows.Supervisor)
      assert {:ok, _} = Run.decide(flow_id, run_id, p, "approved")
      start_supervised!(Flows.Supervisor)

      [run] = wait_runs(flow_id, 1)
      assert run["id"] == run_id
      assert state_value(flow_id, "text") == "Launch is May."
      refute JSON.encode!(State.outputs(flow_id, run_id)) =~ "Launch is May."
    end

    # Regression (CodeRabbit on #3128): a run id is reused by a retried workspace
    # preparation, and a turn's answer can be gone, so what a resume reads again under
    # the run id is not the answer the trigger fired with. It fails what reads it.
    test "a resumed run whose turn answer changed under its run id fails what reads it" do
      {flow_id, p, w} = keeps_none_flow()
      seed_active_turn("thread-1", "run-1", project_id: "proj-a", assistant_text: "First.")
      :ok = TurnWriter.abandon("thread-1", "run-1", "completed", nil)
      run_id = proposal_waits(flow_id)

      change_answer("thread-1", "run-1", "A later one.")
      run = restart_approving(flow_id, run_id, p)

      assert run["status"] == "failed"
      assert run["nodes"][p]["status"] == "failed"
      assert run["nodes"][p]["error"] =~ "does not keep its trigger's values"
      refute Map.has_key?(run["nodes"], w) and run["nodes"][w]["status"] == "completed"
      assert state_value(flow_id, "text") == nil
    end

    test "a resumed run whose turn answer is gone fails what reads it" do
      {flow_id, p, _w} = keeps_none_flow()
      seed_active_turn("thread-1", "run-1", project_id: "proj-a", assistant_text: "First.")
      :ok = TurnWriter.abandon("thread-1", "run-1", "completed", nil)
      run_id = proposal_waits(flow_id)

      drop_answer("thread-1", "run-1")
      run = restart_approving(flow_id, run_id, p)

      assert run["status"] == "failed"
      assert run["nodes"][p]["error"] =~ "does not keep its trigger's values"
      assert state_value(flow_id, "text") == nil
    end

    # Issue #3129: text a node builds from the turn's answer is no more stored than the
    # answer is, and a template, which changes nothing outside, is worked out again.
    test "a run stores no text a template built from its turn's, and builds it again on resume" do
      {flow_id, t, p, _w} = template_flow()
      seed_active_turn("thread-1", "run-1", project_id: "proj-a", assistant_text: "In May.")
      :ok = TurnWriter.abandon("thread-1", "run-1", "completed", nil)
      run_id = proposal_waits(flow_id)

      refute stored(flow_id, run_id) =~ "In May.", "the run stored the answer"
      [waiting] = runs(flow_id)
      assert waiting["nodes"][t]["notKept"] == ["text"]
      # The thread's title is the turn's too, so the run says only what kind it is.
      assert waiting["trigger"]["summary"] == NodeTypes.spec("trigger.turn")["label"]

      run = restart_approving(flow_id, run_id, p)

      assert run["status"] == "completed"
      assert state_value(flow_id, "text") == "They said: In May."
      refute stored(flow_id, run_id) =~ "In May.", "the run stored the answer"
    end

    test "a resumed run whose turn answer changed fails what reads the text built from it" do
      {flow_id, _t, p, _w} = template_flow()
      seed_active_turn("thread-1", "run-1", project_id: "proj-a", assistant_text: "In May.")
      :ok = TurnWriter.abandon("thread-1", "run-1", "completed", nil)
      run_id = proposal_waits(flow_id)

      change_answer("thread-1", "run-1", "In June.")
      run = restart_approving(flow_id, run_id, p)

      assert run["status"] == "failed"
      assert run["nodes"][p]["error"] =~ "does not keep its trigger's values"
      assert state_value(flow_id, "text") == nil
    end

    # A run waiting since an MC that stored built text goes on with what it stored.
    test "a run stored before built text was withheld still goes on" do
      {flow_id, t, p, _w} = template_flow()
      seed_active_turn("thread-1", "run-1", project_id: "proj-a", assistant_text: "In May.")
      :ok = TurnWriter.abandon("thread-1", "run-1", "completed", nil)
      run_id = proposal_waits(flow_id)

      checkpoint =
        State.checkpoint(flow_id, run_id)
        |> put_in(["outputs", t], %{"text" => "They said: In May."})
        |> Map.update!("notKept", fn not_kept ->
          Map.update!(not_kept, "outputs", &Map.delete(&1, t))
        end)

      :ok = State.put_checkpoint(flow_id, run_id, checkpoint)
      change_answer("thread-1", "run-1", "In June.")
      run = restart_approving(flow_id, run_id, p)

      assert run["status"] == "completed"
      assert state_value(flow_id, "text") == "They said: In May."
    end

    # A turn that never started has an empty answer (a failed workspace preparation),
    # and read again unchanged it is that empty answer still.
    test "a resumed run whose turn ended with an empty answer reads it again unchanged" do
      {flow_id, p, _w} = keeps_none_flow()
      seed_active_turn("thread-1", "run-1", project_id: "proj-a")
      drop_answer("thread-1", "run-1")
      :ok = Flows.turn_finished("thread-1", "run-1", "failed", answer: "")
      run_id = proposal_waits(flow_id)

      run = restart_approving(flow_id, run_id, p)

      assert run["status"] == "completed"
      assert state_value(flow_id, "text") == ""
    end

    # Regression (CodeRabbit on #3128): a lock whose key is a trigger value the run did
    # not keep, and a resume could not read again, fails and cuts off what it let
    # through, so a template it fed does not carry the branch on without the key.
    test "a resumed run that cannot take its lock's key again fails the lock and cuts below" do
      {:ok, %{"id" => flow_id}} = Flows.create("Keeps none")
      {:ok, _} = Flows.set_keep_trigger_values(flow_id, false)
      t = add_node(flow_id, "trigger.turn", %{"projectId" => "proj-a"}, 0)
      lock = add_node(flow_id, "lock", %{"key" => "{{value}}"}, 300)
      template = add_node(flow_id, "text.template", %{"template" => "Review it"}, 600)
      p = add_node(flow_id, "proposal", %{"text" => "Go on?"}, 900)
      w = add_node(flow_id, "state.write", %{"key" => "text"}, 1200)
      wire(flow_id, t, "text", lock, "value")
      wire(flow_id, lock, "value", template, "variables")
      wire(flow_id, template, "text", p, "value")
      wire(flow_id, p, "approved", w, "value")
      {:ok, _} = Flows.set_enabled(flow_id, true)

      seed_active_turn("thread-1", "run-1", project_id: "proj-a", assistant_text: "K")
      :ok = TurnWriter.abandon("thread-1", "run-1", "completed", nil)
      run_id = proposal_waits(flow_id)
      checkpoint = State.checkpoint(flow_id, run_id)
      refute Map.has_key?(checkpoint["outputs"][lock] || %{}, "key")

      change_answer("thread-1", "run-1", "Not K")
      run = restart_approving(flow_id, run_id, p)

      assert run["status"] == "failed"
      assert run["nodes"][lock]["status"] == "failed"
      assert run["nodes"][lock]["error"] =~ "does not keep its trigger's values"
      refute run["nodes"][w]["status"] == "completed"
      assert state_value(flow_id, "text") == nil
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

    # Regression (PR #2919 review): `Delegation.wake_command/4` delivers tasks that
    # different runs started in one wake, naming only the first task's run as
    # `parentRunId`. A flow's task behind a user's must still make the wake the flow's.
    test "a delegated completion delivering tasks of a user run and a flow run is the flow's" do
      {flow_a, _ta, _wa} = recording_flow("Batched A", "trigger.turn", %{})

      {flow_c, _tc, _wc} =
        recording_flow("Batched C", "trigger.turn", %{"ignoreFlowThreads" => false})

      task = fn id, run_id ->
        %{
          "id" => id,
          "threadId" => "batched-parent",
          "runId" => run_id,
          "childThreadId" => "child-#{id}",
          "origin" => "app_owned",
          "status" => "completed"
        }
      end

      seed_active_turn("batched-parent", "run-user-1",
        run_extra: %{"ordinal" => 1, "status" => "completed"},
        subagents: [task.("task-user", "run-user-1")]
      )

      seed_active_turn("batched-parent", "run-flow-2",
        created_at: "2026-01-01T00:01:00Z",
        run_extra: %{"ordinal" => 2, "status" => "completed"},
        user_extra: %{"flowId" => flow_a},
        subagents: [task.("task-flow", "run-flow-2")]
      )

      seed_active_turn("batched-parent", "run-wake-3",
        user_message_id: "message:delegate-result:task-user",
        user_role: "system",
        created_at: "2026-01-01T00:02:00Z",
        run_extra: %{"ordinal" => 3},
        user_extra: %{
          "delegatedCompletion" => %{
            "parentRunId" => "run-user-1",
            "taskIds" => ["task-user", "task-flow"],
            "acceptedAt" => "2026-01-01T00:02:00Z"
          }
        }
      )

      parent = self()
      handler = "batched-wake-#{inspect(make_ref())}"

      :telemetry.attach(
        handler,
        [:hal_c2, :flows, :trigger_dispatched],
        fn _event, _meas, meta, _cfg ->
          if meta[:run_id] == "run-wake-3", do: send(parent, :batched_wake_dispatched)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      :ok = TurnWriter.abandon("batched-parent", "run-wake-3", "completed", nil)

      [_] = wait_runs(flow_c, 1)
      assert state_value(flow_c, "last")["runId"] == "run-wake-3"
      assert state_value(flow_c, "last")["originFlowId"] == flow_a
      assert state_value(flow_c, "last")["fromFlow"] == true
      # Every trigger has had the event; the flow's own wake is not an ordinary turn to it.
      assert_receive :batched_wake_dispatched, 5_000
      assert runs(flow_a) == []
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
        recording_flow("Flow C", "trigger.turn", %{
          "ignoreFlowThreads" => false,
          "statuses" => ["completed"]
        })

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
      assert state_value(flow_c, "last")["status"] == "completed"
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
        recording_flow("Flow C", "trigger.turn", %{
          "ignoreFlowThreads" => false,
          "statuses" => ["completed"]
        })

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
      assert state_value(flow_c, "last")["runId"] == "run-flow-1"
      assert state_value(flow_c, "last")["status"] == "completed"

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
      assert state_value(flow_c, "last")["status"] == "completed"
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
      wait_runs(flow_c, 3)
      assert state_value(flow_c, "last")["runId"] == "run-user-3"
      assert state_value(flow_c, "last")["status"] == "completed"
      assert state_value(flow_b, "last")["runId"] == "run-user-3"
      assert state_value(flow_b, "last")["status"] == "completed"
      assert state_value(flow_b, "last")["originFlowId"] == nil
      refute state_value(flow_b, "last")["fromFlow"] == true
    end

    # Regression (PR #2919 review): a wake keeps the flow provenance it inherits, so
    # wakes chained on wakes past the depth of the origin walk still count as the flow's.
    test "a wake chained on more wakes than the origin walk follows stays the flow's" do
      {:ok, %{"id" => flow_a}} = Flows.create("Wake Chain Flow")
      thread_id = "provider-wake-chain-#{System.unique_integer([:positive])}"

      seed_active_turn(thread_id, "run-chain-flow",
        run_extra: %{
          "ordinal" => 1,
          "modelSelection" => %{"provider" => "claude", "model" => "claude-sonnet-4-5"}
        },
        user_extra: %{"flowId" => flow_a}
      )

      :ok = TurnWriter.abandon(thread_id, "run-chain-flow", "completed", nil)

      last_run_id =
        Enum.reduce(1..17, "run-chain-flow", fn n, origin_run_id ->
          message_id = "msg-chain-wake-#{n}"

          {:ok, _} =
            HalC2.Orchestration.Wake.deliver(
              thread_id,
              %{"text" => "Background task #{n} completed.", "providerWake" => true},
              origin_run_id: origin_run_id,
              message_id: message_id
            )

          :ok = HalC2.Orchestration.Wake.drain()

          thread_id
          |> Streams.state()
          |> StreamState.list("run")
          |> Enum.find(&(&1["userMessageId"] == message_id))
          |> Map.fetch!("id")
        end)

      stream = Streams.state(thread_id)
      last_run = StreamState.fetch(stream, "run", last_run_id)
      assert {[^flow_a], true} = Flows.run_origin(stream, last_run, thread_id)
    end

    # Regression (#2989): a wake answering notices of work two flows started carries on
    # both, so neither flow hears that turn as the other's.
    test "a wake answering two flows' notices is both flows' turn" do
      thread_id = "provider-wake-two-flows-#{System.unique_integer([:positive])}"
      {:ok, %{"id" => flow_a}} = Flows.create("Notice A")
      {:ok, %{"id" => flow_b}} = Flows.create("Notice B")

      # Each flow's turn ends with no turn trigger armed yet, so neither starts anything.
      for {run_id, flow_id, ordinal} <- [{"run-notice-a", flow_a, 1}, {"run-notice-b", flow_b, 2}] do
        seed_active_turn(thread_id, run_id,
          run_extra: %{
            "ordinal" => ordinal,
            "modelSelection" => %{"provider" => "claude", "model" => "claude-sonnet-4-5"}
          },
          user_extra: %{"flowId" => flow_id}
        )

        :ok = TurnWriter.abandon(thread_id, run_id, "completed", nil)
      end

      listen = fn flow_id ->
        t = add_node(flow_id, "trigger.turn", %{"ignoreFlowThreads" => false}, 0)
        w = add_node(flow_id, "state.write", %{"key" => "last"}, 300)
        wire(flow_id, t, "event", w, "value")
        {:ok, _} = Flows.set_enabled(flow_id, true)
      end

      listen.(flow_a)
      listen.(flow_b)

      {observer, _t, _w} =
        recording_flow("Notice observer", "trigger.turn", %{"ignoreFlowThreads" => false})

      {:ok, _} =
        HalC2.Orchestration.Wake.deliver(
          thread_id,
          %{"text" => "Background task completed.", "providerWake" => true},
          origin_run_ids: ["run-notice-a", "run-notice-b"],
          message_id: "msg-two-flows-wake"
        )

      :ok = HalC2.Orchestration.Wake.drain()
      stream = Streams.state(thread_id)

      assert %{
               "originRunId" => "run-notice-a",
               "originRunIds" => ["run-notice-a", "run-notice-b"],
               "flowId" => ^flow_a,
               "flowIds" => [^flow_a, ^flow_b],
               "fromFlow" => true
             } = StreamState.fetch(stream, "message", "msg-two-flows-wake")

      wake_run =
        stream
        |> StreamState.list("run")
        |> Enum.find(&(&1["userMessageId"] == "msg-two-flows-wake"))

      assert {[^flow_a, ^flow_b], true} = Flows.run_origin(stream, wake_run, thread_id)

      # The triggers hear the end synchronously: each fire is a call on the flow's Live.
      :ok = Flows.turn_finished(thread_id, wake_run["id"], "completed")
      assert runs(flow_a) == []
      assert runs(flow_b) == []

      wait_runs(observer, 1)
      assert state_value(observer, "last")["originFlowId"] == flow_a
      assert state_value(observer, "last")["originFlowIds"] == [flow_a, flow_b]
    end

    test "turn and page triggers hear none of the flows an event came from" do
      turn = %{
        "type" => "turn.finished",
        "threadId" => "t-1",
        "runId" => "r-1",
        "status" => "completed",
        "fromFlow" => true,
        "originFlowId" => "flow-a",
        "originFlowIds" => ["flow-a", "flow-b"]
      }

      page = %{
        "type" => "page.changed",
        "kind" => "updated",
        "spaceId" => "s-1",
        "pageId" => "p-1",
        "fromFlow" => true,
        "originFlowId" => "flow-a",
        "originFlowIds" => ["flow-a", "flow-b"]
      }

      for flow_id <- ["flow-a", "flow-b"] do
        refute Nodes.Turn.hears?(%{"ignoreFlowThreads" => false}, turn, flow_id)
        refute Nodes.Page.hears?(%{"ignoreFlowWrites" => false}, page, flow_id)
      end

      assert Nodes.Turn.hears?(%{"ignoreFlowThreads" => false}, turn, "flow-c")
      assert Nodes.Page.hears?(%{"ignoreFlowWrites" => false}, page, "flow-c")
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

      parent = self()
      handler = {:test_delete_dispatch, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:hal_c2, :flows, :trigger_dispatched],
          fn _event, _meas, meta, _cfg ->
            if meta[:kind] == :turn and meta[:run_id] == run_id do
              send(parent, {:delete_dispatched, meta})
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, _} =
               Orchestration.dispatch(%{
                 "type" => "thread.delete",
                 "commandId" => "cmd-delete-1",
                 "threadId" => thread_id
               })

      # Heard as the delete commits and again after its clean-up; the flow runs once.
      assert_receive {:delete_dispatched, %{run_id: ^run_id}}, 2_000
      assert_receive {:delete_dispatched, %{run_id: ^run_id}}, 2_000
      [_] = wait_runs(flow_id, 1)
      assert state_value(flow_id, "last")["runId"] == run_id
      assert state_value(flow_id, "last")["status"] == "cancelled"

      # Deleting the already-deleted thread again succeeds and emits no duplicate cancel event.
      assert {:ok, %{"sequence" => _}} =
               Orchestration.dispatch(%{
                 "type" => "thread.delete",
                 "commandId" => "cmd-delete-2",
                 "threadId" => thread_id
               })

      # A late TurnWriter.abandon for the already-cancelled run must not emit a second event.
      :ok = TurnWriter.abandon(thread_id, run_id, "cancelled", nil)
      refute_receive {:delete_dispatched, %{run_id: ^run_id}}, 120
      assert length(runs(flow_id)) == 1
    end

    # Regression (PR #2919 review): the clean-up after a delete (here its effects
    # worker going while the delete waits on it) cannot lose the end the delete
    # committed, which a retried delete no longer ends.
    test "deleting a thread whose clean-up fails still emits its cancelled turn" do
      {flow_id, _t, _w} =
        recording_flow("Cancelled despite clean-up", "trigger.turn", %{
          "statuses" => ["cancelled"]
        })

      thread_id = "delete-cleanup-fails-thread"
      run_id = "run-delete-cleanup-1"
      seed_active_turn(thread_id, run_id, project_id: "proj-cancel", title: "Deleted mid-turn")

      effects =
        spawn(fn ->
          receive do
            {:"$gen_call", _, _} -> exit(:effects_gone)
          end
        end)

      # Gone with the test if the delete never calls it.
      on_exit(fn -> Process.exit(effects, :kill) end)
      Process.register(effects, HalC2.Orchestration.Effects)

      assert {:effects_gone, _} =
               catch_exit(
                 Orchestration.dispatch(%{
                   "type" => "thread.delete",
                   "commandId" => "cmd-delete-cleanup-1",
                   "threadId" => thread_id
                 })
               )

      [_] = wait_runs(flow_id, 1)
      assert state_value(flow_id, "last")["runId"] == run_id
      assert state_value(flow_id, "last")["status"] == "cancelled"
    end

    # Regression (PR #2919 review): an abandoned run's end is heard before the pending
    # start is cancelled, so the effects worker going then cannot lose it; a retried
    # abandon ends nothing.
    test "abandoning a run whose pending start cannot be cancelled still emits its turn" do
      {flow_id, _t, _w} =
        recording_flow("Abandoned despite clean-up", "trigger.turn", %{
          "statuses" => ["cancelled"]
        })

      thread_id = "abandon-cleanup-fails-thread"
      run_id = "run-abandon-cleanup-1"
      seed_active_turn(thread_id, run_id, project_id: "proj-cancel", title: "Abandoned")

      effects =
        spawn(fn ->
          receive do
            {:"$gen_call", _, {:cancel_matching, _, _, _}} -> exit(:effects_gone)
          end
        end)

      on_exit(fn -> Process.exit(effects, :kill) end)
      Process.register(effects, HalC2.Orchestration.Effects)

      assert {:effects_gone, _} =
               catch_exit(TurnWriter.abandon(thread_id, run_id, "cancelled", nil))

      [_] = wait_runs(flow_id, 1)
      assert state_value(flow_id, "last")["runId"] == run_id
      assert state_value(flow_id, "last")["status"] == "cancelled"
    end

    # Regression (PR #3026 review): an end whose notice finds the task supervisor down
    # keeps its armed triggers and submits it again once the clean-up after it is
    # done; a retried abandon or delete ends nothing, so a notice dropped then is lost.
    test "abandoning a run while the task supervisor is down still emits its turn" do
      {flow_id, _t, _w} =
        recording_flow("Abandoned while tasks down", "trigger.turn", %{
          "statuses" => ["cancelled"]
        })

      thread_id = "abandon-tasks-down-thread"
      run_id = "run-abandon-tasks-down-1"
      seed_active_turn(thread_id, run_id, project_id: "proj-cancel", title: "Abandoned")

      tasks_back_on_first_effect_call()

      assert :ok = TurnWriter.abandon(thread_id, run_id, "cancelled", nil)

      [_] = wait_runs(flow_id, 1)
      assert state_value(flow_id, "last")["runId"] == run_id
      assert state_value(flow_id, "last")["status"] == "cancelled"
    end

    # Regression (PR #3026 review): an end whose first notice's worker started gave up
    # the notice after its clean-up, so a worker that went before it reached a flow
    # lost the end, and a retried abandon or delete ends nothing. The notice goes again
    # after the clean-up; a flow hears it once.
    test "abandoning a run whose first notice is lost still emits its turn once" do
      {flow_id, _t, _w} =
        recording_flow("Abandoned, notice lost", "trigger.turn", %{"statuses" => ["cancelled"]})

      thread_id = "abandon-notice-lost-thread"
      run_id = "run-abandon-notice-lost-1"
      seed_active_turn(thread_id, run_id, project_id: "proj-cancel", title: "Abandoned")

      first_task_lost()

      assert :ok = TurnWriter.abandon(thread_id, run_id, "cancelled", nil)

      [_] = wait_runs(flow_id, 1)
      assert state_value(flow_id, "last")["runId"] == run_id
    end

    test "a run abandoned with its notice heard twice starts a flow once" do
      {flow_id, _t, _w} =
        recording_flow("Abandoned, heard twice", "trigger.turn", %{"statuses" => ["cancelled"]})

      thread_id = "abandon-heard-twice-thread"
      run_id = "run-abandon-heard-twice-1"
      seed_active_turn(thread_id, run_id, project_id: "proj-cancel", title: "Abandoned")

      assert :ok = TurnWriter.abandon(thread_id, run_id, "cancelled", nil)
      [_] = wait_runs(flow_id, 1)

      # Both notices reached the flow's Live before its next call is answered.
      _ = Flows.turn_finished(thread_id, run_id, "cancelled")
      [{live, _}] = Registry.lookup(Flows.Registry, flow_id)
      _ = :sys.get_state(live)
      assert [_] = runs(flow_id)
    end

    test "deleting a thread whose first notice is lost still emits its cancelled turn" do
      {flow_id, _t, _w} =
        recording_flow("Deleted, notice lost", "trigger.turn", %{"statuses" => ["cancelled"]})

      thread_id = "delete-notice-lost-thread"
      run_id = "run-delete-notice-lost-1"
      seed_active_turn(thread_id, run_id, project_id: "proj-cancel", title: "Deleted mid-turn")

      first_task_lost()

      assert {:ok, %{"sequence" => _}} =
               Orchestration.dispatch(%{
                 "type" => "thread.delete",
                 "commandId" => "cmd-delete-notice-lost-1",
                 "threadId" => thread_id
               })

      [_] = wait_runs(flow_id, 1)
      assert state_value(flow_id, "last")["runId"] == run_id
    end

    test "deleting a thread while the task supervisor is down still emits its cancelled turn" do
      {flow_id, _t, _w} =
        recording_flow("Deleted while tasks down", "trigger.turn", %{
          "statuses" => ["cancelled"]
        })

      thread_id = "delete-tasks-down-thread"
      run_id = "run-delete-tasks-down-1"
      seed_active_turn(thread_id, run_id, project_id: "proj-cancel", title: "Deleted mid-turn")

      tasks_back_on_first_effect_call()

      assert {:ok, %{"sequence" => _}} =
               Orchestration.dispatch(%{
                 "type" => "thread.delete",
                 "commandId" => "cmd-delete-tasks-down-1",
                 "threadId" => thread_id
               })

      [_] = wait_runs(flow_id, 1)
      assert state_value(flow_id, "last")["runId"] == run_id
      assert state_value(flow_id, "last")["status"] == "cancelled"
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

      armed = fn ->
        {Enum.filter(Live.armed(:turn), &(elem(&1, 0) == flow_id)),
         Enum.filter(Live.activations(:turn), &(elem(&1, 0) == flow_id))}
      end

      assert {[{^flow_id, ^t, %{"projectId" => "proj-stable"}}], [activation]} = armed.()

      # Updating the unrelated state.write node must leave the turn trigger armed without
      # dropping it, all through the rearm: held in its schedule work, the trigger and its
      # activation are still registered as they were.
      [{live, _}] = Registry.lookup(Flows.Registry, flow_id)
      scheduler = Process.whereis(ScheduledTasks)
      :erlang.trace(scheduler, true, [:receive])
      :ok = :sys.suspend(scheduler)

      on_exit(fn ->
        if Process.alive?(scheduler), do: :sys.resume(scheduler)
      end)

      edit =
        Task.async(fn ->
          Flows.update_node(%{
            "flowId" => flow_id,
            "nodeId" => w,
            "config" => %{"key" => "updated_key"}
          })
        end)

      assert_receive {:trace, ^scheduler, :receive,
                      {:"$gen_call", {^live, _}, {:put_flow_task, _}}},
                     @wait

      assert {[{^flow_id, ^t, %{"projectId" => "proj-stable"}}], [^activation]} = armed.()

      :ok = :sys.resume(scheduler)
      assert {:ok, _} = Task.await(edit, @wait)
      :erlang.trace(scheduler, false, [:receive])

      assert {[{^flow_id, ^t, %{"projectId" => "proj-stable"}}], [^activation]} = armed.()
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

    # The end-to-end Space cases below change the page as well as the Space, so they
    # pass whatever the Space filter does: this changes only the Space (PR #2919 review).
    test "an update that differs from one the trigger hears only in its Space is not heard" do
      config = %{"spaceId" => "space-a", "pageId" => "page-1", "events" => ["updated"]}

      event = %{
        "type" => "page.changed",
        "kind" => "updated",
        "spaceId" => "space-a",
        "pageId" => "page-1"
      }

      assert Nodes.Page.hears?(config, event)
      refute Nodes.Page.hears?(config, %{event | "spaceId" => "space-b"})

      # The filter that keeps Space work from starting at all (`HalC2.Space.transact/3`).
      assert Nodes.Page.matches_scope?(config, "space-a", "page-1", "updated")
      refute Nodes.Page.matches_scope?(config, "space-b", "page-1", "updated")
      assert Nodes.Page.matches_space?(config, "space-a")
      refute Nodes.Page.matches_space?(config, "space-b")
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

    # The agent's edit names its thread and no run, so its turn is looked up.
    test "an agent's edit is its turn's flow's, whatever was queued behind the turn and cancelled" do
      {:ok, space} = Space.create("Agent Space")
      {:ok, page} = Space.create_page(space["id"], "Spec")

      {flow_a, _ta, _wa} = recording_flow("Flow A", "trigger.page", %{"spaceId" => "elsewhere"})

      {flow_c, _tc, _wc} =
        recording_flow("Flow C", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      ran = %{"status" => "completed", "ordinal" => 1, "startedAt" => "2026-01-01T00:00:00Z"}

      seed_active_turn("agent-thread-a", "run-a",
        user_extra: %{"flowId" => flow_a},
        run_extra: ran
      )

      seed_active_turn("agent-thread-a", "run-b",
        run_extra: %{"status" => "cancelled", "ordinal" => 2}
      )

      {:ok, _} =
        Space.insert_block(
          space["id"],
          page["id"],
          %{"kind" => "paragraph", "text" => "Agent note"},
          :last,
          Space.agent("agent-thread-a")
        )

      wait_runs(flow_c, 1)
      assert %{"originFlowId" => ^flow_a, "fromFlow" => true} = state_value(flow_c, "last")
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
    test "Pi.ThreadRuntime.code_change/3 keeps v14 rollback-safe and populates last_run_id" do
      assert {:ok, %{v: 14, last_run_id: nil}} =
               HalC2.Pi.ThreadRuntime.code_change(nil, %{v: 14, turn: nil}, nil)

      assert {:ok, %{v: 14, last_run_id: "run-in-flight"}} =
               HalC2.Pi.ThreadRuntime.code_change(
                 nil,
                 %{v: 14, turn: %{ids: %{run: "run-in-flight"}}},
                 nil
               )

      assert {:ok, %{v: 14, last_run_id: "run-kept"}} =
               HalC2.Pi.ThreadRuntime.code_change(
                 nil,
                 %{v: 14, turn: nil, last_run_id: "run-kept"},
                 nil
               )
    end

    test "Pi.ThreadRuntime.code_change/3 gives a v14 state the fields added since" do
      assert {:ok,
              %{v: 14, statuses: [], status_due: false, async_runs: runs, async_latest: latest}} =
               HalC2.Pi.ThreadRuntime.code_change(nil, %{v: 14, turn: nil}, nil)

      assert {runs, latest} == {%{}, %{}}

      kept = %{v: 14, turn: nil, statuses: [:waiting], status_due: true}

      assert {:ok, %{statuses: [:waiting], status_due: true}} =
               HalC2.Pi.ThreadRuntime.code_change(nil, kept, nil)
    end

    test "Codex.ThreadRuntime.code_change/3 preserves last_run for wake origin attribution" do
      assert {:ok, %{last_run: "run-codex-1"}} =
               HalC2.Codex.ThreadRuntime.code_change(
                 nil,
                 %{v: 3, turn: nil, last_run: "run-codex-1"},
                 nil
               )
    end

    test "Claude.ThreadRuntime.code_change/3 gives a v14 state its wake_origins and keeps the ones it has" do
      assert {:ok, %{wake_origins: []}} =
               HalC2.Claude.ThreadRuntime.code_change(
                 nil,
                 %{v: 14, turn: nil, last_ids: %{run: "run-claude-1"}, requests: %{}},
                 nil
               )

      assert {:ok, %{wake_origins: ["run-kept"]}} =
               HalC2.Claude.ThreadRuntime.code_change(
                 nil,
                 %{
                   v: 14,
                   turn: nil,
                   last_ids: %{run: "run-claude-1"},
                   requests: %{},
                   wake_origins: ["run-kept"]
                 },
                 nil
               )
    end
  end

  describe "review hardening regressions" do
    # Regression (PR #3026 review): an ancestor walk that answered as it was shut down,
    # past its timeout, still gave its origin; past the timeout it is nobody's.
    test "an origin walk answering only as it is shut down is nobody's flow's" do
      test = self()

      walk = fn ->
        send(test, {:walking, self()})

        receive do
          :answer -> {"flow-late", true}
        end
      end

      # The walk answers once its time is up, before its task is shut down.
      stop = fn %Task{pid: pid} = task ->
        ref = Process.monitor(pid)
        send(pid, :answer)
        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, @wait
        Task.shutdown(task, :brutal_kill)
      end

      assert {[], false} = Flows.within_time(walk, 10, stop)
      assert_received {:walking, _}
      assert {"flow-now", true} = Flows.within_time(fn -> {"flow-now", true} end, @wait, stop)
    end

    # Regression (PR #3026 review): a page write read its caller's thread for the run
    # it is for with no bound, so a thread whose stream stalled held the write; past
    # `:page_author_timeout` it is the run the caller's row names.
    test "a page write from a thread whose stream stalls still lands, as its row's run" do
      Application.put_env(:hal_c2, :page_author_timeout, 50)
      on_exit(fn -> Application.delete_env(:hal_c2, :page_author_timeout) end)
      {:ok, space} = Space.create("Stalled author")
      {:ok, page} = Space.create_page(space["id"], "Stalled doc")
      thread_id = "stalled-author-thread"
      seed_active_turn(thread_id, "run-stalled-author")
      thread = Streams.ensure(thread_id)
      :ok = :sys.suspend(thread)

      try do
        write =
          Task.async(fn ->
            HalC2.Mcp.Tools.Pages.run(
              "hal_c2_page_block_insert",
              %{
                "spaceId" => space["id"],
                "pageId" => page["id"],
                "kind" => "paragraph",
                "text" => "Written while the thread stalls"
              },
              %{thread_id: thread_id, row: %{"activeRunId" => "run-stalled-author"}}
            )
          end)

        assert {:ok, {:ok, _}} = Task.yield(write, @wait)
      after
        if Process.alive?(thread), do: :sys.resume(thread)
      end

      {:ok, state} = Space.state(space["id"])

      assert [%{"updatedBy" => %{"threadId" => ^thread_id, "runId" => "run-stalled-author"}}] =
               state
               |> StreamState.list("block")
               |> Enum.filter(&(&1["text"] == "Written while the thread stalls"))
    end

    # Regression (PR #3026 review): a page change by an agent read the agent's thread
    # for the flow it is for with no bound, so a stalled thread held its delivery; past
    # `:page_origin_timeout` it is nobody's flow's, and still delivered.
    test "a page change by an agent whose thread stalls still reaches page triggers" do
      Application.put_env(:hal_c2, :page_origin_timeout, 50)
      on_exit(fn -> Application.delete_env(:hal_c2, :page_origin_timeout) end)
      {:ok, space} = Space.create("Stalled origin")
      {:ok, page} = Space.create_page(space["id"], "Stalled origin doc")

      {watcher, _, _} =
        recording_flow("Stalled origin", "trigger.page", %{"spaceId" => space["id"]})

      thread_id = "stalled-origin-thread-#{System.unique_integer([:positive])}"
      seed_active_turn(thread_id, "run-stalled-origin")
      thread = Streams.ensure(thread_id)
      :ok = :sys.suspend(thread)

      try do
        event = %{
          "type" => "page.changed",
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "kind" => "updated",
          "title" => "Stalled origin doc",
          "revision" => "rev-stalled-origin",
          "author" => %{
            "type" => "agent",
            "threadId" => thread_id,
            "runId" => "run-stalled-origin"
          }
        }

        delivery = Task.async(fn -> Flows.page_event(event) end)
        assert {:ok, :ok} = Task.yield(delivery, @wait)
      after
        if Process.alive?(thread), do: :sys.resume(thread)
      end

      [_] = wait_runs(watcher, 1)
      refute Map.has_key?(state_value(watcher, "last"), "fromFlow")
    end

    test "trigger.turn and trigger.page validate string filter config types" do
      assert :ok == HalC2.Flows.Nodes.Turn.validate(%{"projectId" => nil})
      assert :ok == HalC2.Flows.Nodes.Turn.validate(%{"projectId" => "proj-1"})
      assert {:error, _} = HalC2.Flows.Nodes.Turn.validate(%{"projectId" => 123})
      assert {:error, _} = HalC2.Flows.Nodes.Turn.validate(%{"projectId" => ["proj-1"]})

      assert :ok == HalC2.Flows.Nodes.Page.validate(%{"spaceId" => nil, "pageId" => nil})
      assert :ok == HalC2.Flows.Nodes.Page.validate(%{"spaceId" => "sp-1", "pageId" => "pg-1"})
      assert {:error, _} = HalC2.Flows.Nodes.Page.validate(%{"spaceId" => 42})
      assert {:error, _} = HalC2.Flows.Nodes.Page.validate(%{"pageId" => %{"id" => "pg-1"}})
    end

    test "turn_answer picks the final assistant message by stream creation order on same-millisecond timestamps" do
      {flow_id, _t, _w} = recording_flow("Answer order", "trigger.turn", %{}, "text")

      thread_id = "same-ms-answer-thread"
      run_id = "run-same-ms"
      same_ts = "2026-01-01T00:00:00.000Z"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-1", "title" => "Same MS"}}},
          {"message", "msg-user-1",
           %{
             "s" => %{
               "id" => "msg-user-1",
               "threadId" => thread_id,
               "role" => "user",
               "text" => "Prompt",
               "createdAt" => same_ts
             }
           }},
          {"run", run_id,
           %{
             "s" => %{
               "id" => run_id,
               "threadId" => thread_id,
               "ordinal" => 1,
               "userMessageId" => "msg-user-1",
               "status" => "completed"
             }
           }},
          # First assistant message has lexically GREATER id ("msg-zzz"), same createdAt.
          {"message", "msg-zzz",
           %{
             "s" => %{
               "id" => "msg-zzz",
               "threadId" => thread_id,
               "runId" => run_id,
               "role" => "assistant",
               "text" => "Earlier draft",
               "createdAt" => same_ts
             }
           }},
          # Final assistant message created second, with lexically SMALLER id ("msg-aaa").
          {"message", "msg-aaa",
           %{
             "s" => %{
               "id" => "msg-aaa",
               "threadId" => thread_id,
               "runId" => run_id,
               "role" => "assistant",
               "text" => "True final answer",
               "createdAt" => same_ts
             }
           }}
        ])

      Flows.turn_finished(thread_id, run_id, "completed")
      [_] = wait_runs(flow_id, 1)
      assert state_value(flow_id, "last") == "True final answer"
    end

    test "external orchestration.dispatchCommand strips internal flow provenance fields while keeping manualContinuationOfRunId" do
      thread_id = "spoof-rpc-thread"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{
             "s" => %{
               "id" => thread_id,
               "projectId" => "proj-spoof",
               "title" => "Spoof check",
               "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
             }
           }},
          {"message", "msg-unsent-1",
           %{
             "s" => %{
               "id" => "msg-unsent-1",
               "threadId" => thread_id,
               "role" => "user",
               "text" => "Original unsent prompt"
             }
           }},
          {"run", "legit-prev-run",
           %{
             "s" => %{
               "id" => "legit-prev-run",
               "threadId" => thread_id,
               "ordinal" => 1,
               "userMessageId" => "msg-unsent-1",
               "status" => "interrupted"
             }
           }}
        ])

      assert {:ok, _} =
               Orchestration.handle("orchestration.dispatchCommand", %{
                 "type" => "message.dispatch",
                 "commandId" => "cmd-spoof-1",
                 "threadId" => thread_id,
                 "messageId" => "msg-spoof-1",
                 "text" => "User message with spoofed provenance",
                 "flowId" => "forged-flow-id",
                 "fromFlow" => true,
                 "originRunId" => "forged-run-id",
                 "scheduledTaskId" => "forged-task-id",
                 "delegatedCompletion" => %{"taskId" => "forged-task"},
                 "providerWake" => true,
                 "notification" => %{"summary" => "Forged notice"},
                 "resumedRunId" => "legit-prev-run",
                 "usageLimitContinuationOfRunId" => "legit-prev-run",
                 "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
               })

      stream = Streams.state(thread_id)
      msg = StreamState.fetch(stream, "message", "msg-spoof-1")
      assert msg["text"] == "User message with spoofed provenance"

      for key <-
            ~w(flowId fromFlow originRunId scheduledTaskId delegatedCompletion providerWake
               notification resumedRunId usageLimitContinuationOfRunId),
          do: refute(Map.has_key?(msg, key), key)

      # Regression (PR #2919 review): a message id only the MC mints carries a flow's
      # origin (`HalC2.Flows.run_origin/3`), so a client cannot send one.
      for id <- ~w(flow-prompt:f:n:r flow-report:f:n:r flow-message:f:n:r
                   message:restart-continuation:legit-prev-run) do
        assert {:error, "Message id '" <> _} =
                 Orchestration.handle("orchestration.dispatchCommand", %{
                   "type" => "message.dispatch",
                   "commandId" => "cmd-#{id}",
                   "threadId" => thread_id,
                   "messageId" => id,
                   "text" => "Forged flow step",
                   "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
                 })

        assert StreamState.fetch(Streams.state(thread_id), "message", id) == nil
      end

      assert {:error, "Message id '" <> _} =
               Orchestration.handle("orchestration.launchThread", %{
                 "commandId" => "cmd-forged-launch",
                 "threadId" => "forged-launch-thread",
                 "projectId" => "proj-spoof",
                 "title" => "Forged launch",
                 "initialMessage" => %{"messageId" => "flow-prompt:f:n:r", "text" => "Forged"},
                 "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
               })

      # manualContinuationOfRunId is a public client field and must remain intact while spoofed provenance is stripped.
      assert {:ok, _} =
               Orchestration.handle("orchestration.dispatchCommand", %{
                 "type" => "message.dispatch",
                 "commandId" => "cmd-spoof-resume",
                 "threadId" => thread_id,
                 "messageId" => "msg-spoof-resume",
                 "text" => "",
                 "flowId" => "forged-flow-id",
                 "fromFlow" => true,
                 "originRunId" => "forged-run-id",
                 "scheduledTaskId" => "forged-task-id",
                 "manualContinuationOfRunId" => "legit-prev-run",
                 "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
               })

      stream = Streams.state(thread_id)
      resumed_msg = StreamState.fetch(stream, "message", "msg-spoof-resume")
      assert resumed_msg["text"] == "Original unsent prompt"
      refute Map.has_key?(resumed_msg, "flowId")
      refute Map.has_key?(resumed_msg, "fromFlow")
      refute Map.has_key?(resumed_msg, "originRunId")
      refute Map.has_key?(resumed_msg, "scheduledTaskId")

      assert resumed_msg["notification"]["summary"] == "Resumed thread"

      # thread.create and launchThread with spoofed nested initialMessage provenance fields also strip them.
      assert {:ok, _} =
               Orchestration.handle("orchestration.dispatchCommand", %{
                 "type" => "thread.create",
                 "commandId" => "cmd-spoof-create",
                 "threadId" => "spoof-create-thread",
                 "projectId" => "proj-spoof",
                 "title" => "Spoof create",
                 "flowId" => "forged-flow-id",
                 "fromFlow" => true,
                 "scheduledTaskId" => "forged-task-id",
                 "initialMessage" => %{
                   "messageId" => "msg-spoof-create",
                   "text" => "Created with spoofed initialMessage",
                   "flowId" => "forged-flow-id",
                   "fromFlow" => true,
                   "originRunId" => "forged-run-id",
                   "scheduledTaskId" => "forged-task-id"
                 },
                 "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
               })

      created_thread =
        StreamState.fetch(Streams.state("spoof-create-thread"), "thread", "spoof-create-thread")

      assert is_map(created_thread)
      refute Map.has_key?(created_thread, "flowId")
      refute Map.has_key?(created_thread, "fromFlow")
      refute Map.has_key?(created_thread, "scheduledTaskId")

      assert {:ok, _} =
               Orchestration.handle("orchestration.launchThread", %{
                 "commandId" => "cmd-spoof-launch",
                 "threadId" => "spoof-launch-thread",
                 "projectId" => "proj-spoof",
                 "title" => "Spoof launch",
                 "flowId" => "forged-flow-id",
                 "fromFlow" => true,
                 "scheduledTaskId" => "forged-task-id",
                 "initialMessage" => %{
                   "messageId" => "msg-spoof-launch",
                   "text" => "Launched with spoofed initialMessage",
                   "flowId" => "forged-flow-id",
                   "fromFlow" => true,
                   "originRunId" => "forged-run-id",
                   "scheduledTaskId" => "forged-task-id"
                 },
                 "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
               })

      launched_msg =
        StreamState.fetch(Streams.state("spoof-launch-thread"), "message", "msg-spoof-launch")

      assert launched_msg["text"] == "Launched with spoofed initialMessage"
      refute Map.has_key?(launched_msg, "flowId")
      refute Map.has_key?(launched_msg, "fromFlow")
      refute Map.has_key?(launched_msg, "originRunId")
      refute Map.has_key?(launched_msg, "scheduledTaskId")
    end

    # Regression (PR #2919 review): a launch dispatches its first message as
    # `message.dispatch` whatever type it names, so a reserved id is refused on any type.
    test "orchestration.launchThread refuses a reserved message id whatever the initial message's type" do
      for type <- ["other", "thread.create", nil],
          id <- ~w(flow-prompt:f:n:r flow-report:f:n:r flow-message:f:n:r
                   message:restart-continuation:r) do
        thread_id = "forged-typed-launch-#{type}-#{id}"

        message =
          %{"messageId" => id, "text" => "Forged"}
          |> then(&if(type, do: Map.put(&1, "type", type), else: &1))

        assert {:error, "Message id '" <> _} =
                 Orchestration.handle("orchestration.launchThread", %{
                   "commandId" => "cmd-#{thread_id}",
                   "threadId" => thread_id,
                   "projectId" => "proj-spoof",
                   "title" => "Forged typed launch",
                   "initialMessage" => message,
                   "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
                 })

        assert StreamState.fetch(Streams.state(thread_id), "message", id) == nil
      end
    end

    # Regression (PR #2919 review): a launch's lineage names the parent whose flow origin
    # its turns inherit (`HalC2.Flows.thread_flow_origin/2`), so only the MC sets it.
    test "orchestration.launchThread ignores a client's lineage" do
      thread_id = "forged-lineage-launch"

      assert {:ok, _} =
               Orchestration.handle("orchestration.launchThread", %{
                 "commandId" => "cmd-#{thread_id}",
                 "threadId" => thread_id,
                 "projectId" => "proj-spoof",
                 "title" => "Forged lineage",
                 "lineage" => %{
                   "parentThreadId" => "flow-thread",
                   "relationshipToParent" => "subagent",
                   "rootThreadId" => "flow-thread"
                 },
                 "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
               })

      thread = StreamState.fetch(Streams.state(thread_id), "thread", thread_id)

      assert thread["lineage"] == %{
               "parentThreadId" => nil,
               "relationshipToParent" => nil,
               "rootThreadId" => thread_id
             }
    end

    # Regression (PR #2919 review): a run's end reads the armed triggers after it commits
    # (`HalC2.Orchestration.TurnWriter`); the registry stopping between `armed/1`'s check
    # and its lookup, as the Flows tree restarts, leaves nothing armed, not a raise that
    # skips the rest of the end. A name the registry no longer backs stands in for it.
    test "the triggers armed while the triggers registry stops are none" do
      :ok = stop_supervised(Flows.Supervisor)
      Process.register(self(), HalC2.Flows.Triggers)

      try do
        assert HalC2.Flows.Live.activations(:turn) == []
        assert HalC2.Flows.Live.armed(:page) == []
      after
        Process.unregister(HalC2.Flows.Triggers)
      end
    end

    test "prepared-run.fail transitions a preparing run to failed and emits to trigger.turn" do
      {flow_id, _t, _w} =
        recording_flow("Prepared run fail", "trigger.turn", %{"statuses" => ["failed"]})

      thread_id = "real-prepared-fail-thread"
      run_id = "run-prepared-1"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{
             "s" => %{
               "id" => thread_id,
               "projectId" => "proj-prep",
               "title" => "Prepared thread",
               "activeRunId" => run_id,
               "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
             }
           }},
          {"message", "msg-prep-1",
           %{
             "s" => %{
               "id" => "msg-prep-1",
               "threadId" => thread_id,
               "role" => "user",
               "text" => "Prepare workspace"
             }
           }},
          {"run", run_id,
           %{
             "s" => %{
               "id" => run_id,
               "threadId" => thread_id,
               "ordinal" => 1,
               "userMessageId" => "msg-prep-1",
               "status" => "preparing"
             }
           }},
          {"run-attempt", "attempt-prep-1",
           %{
             "s" => %{
               "id" => "attempt-prep-1",
               "threadId" => thread_id,
               "runId" => run_id,
               "status" => "preparing"
             }
           }},
          {"node", "node-prep-1",
           %{
             "s" => %{
               "id" => "node-prep-1",
               "threadId" => thread_id,
               "runId" => run_id,
               "attemptId" => "attempt-prep-1",
               "status" => "preparing"
             }
           }}
        ])

      assert {:ok, _} =
               Orchestration.dispatch(%{
                 "type" => "prepared-run.fail",
                 "threadId" => thread_id,
                 "runId" => run_id,
                 "failure" => %{"message" => "Worktree setup failed"}
               })

      [_] = wait_runs(flow_id, 1)
      event = state_value(flow_id, "last")
      assert event["threadId"] == thread_id
      assert event["runId"] == run_id
      assert event["status"] == "failed"
    end

    test "Codex background command and subagent wakes keep their spawning flow run origin after a newer user turn" do
      {:ok, %{"id" => flow_id}} = Flows.create("Codex BG Origin Flow")
      thread_id = "codex-bg-origin-thread"

      seed_active_turn(thread_id, "run-flow-1",
        run_extra: %{"ordinal" => 1, "status" => "completed"},
        user_extra: %{"flowId" => flow_id}
      )

      seed_active_turn(thread_id, "run-user-2",
        run_extra: %{"ordinal" => 2, "status" => "completed"},
        thread_extra: %{
          "activeRunId" => nil,
          "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
        }
      )

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"item", "item-cmd-1",
           %{"s" => %{"id" => "item-cmd-1", "threadId" => thread_id, "kind" => "command"}}},
          {"node", "node-cmd-1",
           %{"s" => %{"id" => "node-cmd-1", "threadId" => thread_id, "status" => "running"}}}
        ])

      ensure_registry(HalC2.Codex.Registry)
      pid = start_supervised!({HalC2.Codex.ThreadRuntime, thread_id})

      # 1. Background command spawned by run-flow-1 completes AFTER run-user-2 ran (last_run: run-user-2).
      :sys.replace_state(pid, fn st ->
        Map.merge(st, %{
          conn: :fake_conn,
          turn: nil,
          last_run: "run-user-2",
          last_turn_status: "completed",
          stopped: false,
          background: %{
            "cmd-1" => %{
              item: %{id: "item-cmd-1", node: "node-cmd-1"},
              process: nil,
              origin_run_id: "run-flow-1"
            }
          }
        })
      end)

      send(
        pid,
        {:json_rpc, :fake_conn,
         {:notification, "item/completed",
          %{"item" => %{"type" => "commandExecution", "id" => "cmd-1", "exitCode" => 0}}}}
      )

      wait_until(fn ->
        Streams.state(thread_id)
        |> StreamState.list("message")
        |> Enum.any?(&(&1["originRunId"] == "run-flow-1"))
      end)

      # 2. Subagent spawned by run-flow-1 finishes AFTER run-user-2 ran (last_run: run-user-2).
      sub_handle =
        HalC2.Orchestration.NativeSubagent.start(
          %{
            thread: thread_id,
            run: "run-flow-1",
            attempt: "att-1",
            root_node: "node-1",
            provider_thread: "pt-codex-1",
            driver: HalC2.Codex
          },
          "sub-native-1",
          %{"prompt" => "Run subagent work"}
        )

      :sys.replace_state(pid, fn st ->
        Map.merge(st, %{
          conn: :fake_conn,
          turn: nil,
          last_run: "run-user-2",
          last_turn_status: "completed",
          stopped: false,
          subagents: %{
            "sub-thread-1" => %{
              sub: sub_handle,
              done: false,
              origin_run_id: "run-flow-1",
              mcp_calls: %{}
            }
          }
        })
      end)

      send(
        pid,
        {:json_rpc, :fake_conn,
         {:notification, "item/completed",
          %{
            "item" => %{
              "type" => "collabAgentToolCall",
              "agentsStates" => %{
                "sub-thread-1" => %{"status" => "completed", "message" => "Subagent done"}
              }
            }
          }}}
      )

      wait_until(fn ->
        Streams.state(thread_id)
        |> StreamState.list("message")
        |> Enum.count(&(&1["originRunId"] == "run-flow-1")) >= 2
      end)
    end

    test "Claude background task wake keeps spawning flow run origin across task_notification and refused turns" do
      {:ok, %{"id" => flow_id}} = Flows.create("Claude BG Origin Flow")
      thread_id = "claude-bg-origin-thread"

      seed_active_turn(thread_id, "run-flow-c1",
        run_extra: %{"ordinal" => 1, "status" => "completed"},
        user_extra: %{"flowId" => flow_id}
      )

      seed_active_turn(thread_id, "run-user-c2",
        run_extra: %{"ordinal" => 2, "status" => "completed"},
        thread_extra: %{
          "activeRunId" => nil,
          "modelSelection" => %{"provider" => "claudeAgent", "model" => "claude-sonnet-4-6"}
        }
      )

      ensure_registry(HalC2.Claude.Registry)
      pid = start_supervised!({HalC2.Claude.ThreadRuntime, thread_id})

      # Background task from run-flow-c1 finishes via task_notification AFTER run-user-c2 ran;
      # task_notification pops state.work before the follow-up wake message arrives.
      :sys.replace_state(pid, fn st ->
        %{
          st
          | session: :fake_session,
            turn: nil,
            last_ids: %{thread: thread_id, run: "run-user-c2", instance: "claudeAgent"},
            last_run: "run-user-c2",
            tasks: %{"task-bg-1" => "tool-bg-1"},
            work: %{
              "tool-bg-1" => %{
                sub: nil,
                item: nil,
                background: true,
                origin_run_id: "run-flow-c1"
              }
            }
        }
      end)

      send(
        pid,
        {:claude, :fake_session,
         {:message,
          %{
            "type" => "system",
            "subtype" => "task_notification",
            "task_id" => "task-bg-1",
            "tool_use_id" => "tool-bg-1",
            "status" => "completed",
            "summary" => "Done"
          }}}
      )

      send(
        pid,
        {:claude, :fake_session,
         {:message,
          %{
            "type" => "assistant",
            "message" => %{"content" => [%{"type" => "text", "text" => "Task finished"}]}
          }}}
      )

      wait_until(fn ->
        Streams.state(thread_id)
        |> StreamState.list("message")
        |> Enum.any?(&(&1["originRunId"] == "run-flow-c1"))
      end)

      # Refused turn leaves last_run on the refused run while last_ids stays on run-flow-c1:
      # fallback wake origin must use last_ids.run (run-flow-c1), NOT the refused run.
      :sys.replace_state(pid, fn st ->
        %{
          st
          | session: :fake_session,
            turn: nil,
            wake: nil,
            notices: [],
            wake_origins: [],
            work: %{},
            last_ids: %{thread: thread_id, run: "run-flow-c1", instance: "claudeAgent"},
            last_run: "run-refused-c3"
        }
      end)

      send(
        pid,
        {:claude, :fake_session,
         {:message,
          %{
            "type" => "assistant",
            "message" => %{
              "content" => [%{"type" => "text", "text" => "Follow-up after refused"}]
            }
          }}}
      )

      wait_until(fn ->
        Streams.state(thread_id)
        |> StreamState.list("message")
        |> Enum.count(&(&1["originRunId"] == "run-flow-c1")) >= 2
      end)
    end

    test "Pi preserves last_run_id on unstarted/failed turns and keeps wake origin on split redelivery" do
      {:ok, %{"id" => flow_id}} = Flows.create("Pi Origin Flow")
      thread_id = "pi-origin-thread"

      seed_active_turn(thread_id, "run-flow-p1",
        run_extra: %{"ordinal" => 1, "status" => "completed"},
        user_extra: %{"flowId" => flow_id}
      )

      seed_active_turn(thread_id, "run-ended-p2",
        run_extra: %{"ordinal" => 2, "status" => "completed"},
        thread_extra: %{
          "activeRunId" => nil,
          "modelSelection" => %{"provider" => "pi", "model" => "pi-model"}
        }
      )

      ensure_registry(HalC2.Pi.Registry)
      pid = start_supervised!({HalC2.Pi.ThreadRuntime, thread_id})

      # Seed last_run_id to flow run-flow-p1 and an already-buffered wake originated by run-flow-p1.
      :sys.replace_state(pid, fn st ->
        %{
          st
          | conn: :fake_pi_conn,
            turn: nil,
            last_run_id: "run-flow-p1",
            wake: %{
              open: false,
              buffer: [{"agent_start", %{}}, {"agent_settled", %{}}],
              ids: ["wake-msg-1"],
              origin_run_id: "run-flow-p1"
            }
        }
      end)

      # Start an already-completed wake turn (started/1 returns :ended):
      # last_run_id must NOT be clobbered to run-ended-p2.
      :ok =
        GenServer.call(
          pid,
          {:start_turn,
           %{
             wake: true,
             model: "pi-model",
             ids: %{
               driver: HalC2.Pi,
               thread: thread_id,
               run: "run-ended-p2",
               attempt: "att-p2",
               root_node: "node-p2",
               message: "other-msg-id",
               provider_thread: "pt-p2"
             }
           }}
        )

      state = :sys.get_state(pid)
      assert state.last_run_id == "run-flow-p1"

      # Simulate split wake redelivery via left_wake after last_run_id moved to run-ended-p2:
      # the second half still carries origin_run_id: "run-flow-p1", so redelivery stamps run-flow-p1.
      :sys.replace_state(pid, fn st ->
        %{
          st
          | conn: :fake_pi_conn,
            turn: nil,
            last_run_id: "run-ended-p2",
            wake: %{
              open: false,
              buffer: [
                {"agent_settled", %{}},
                {"agent_start", %{}},
                :exited,
                {"agent_start", %{}}
              ],
              ids: ["wake-msg-old"],
              origin_run_id: "run-flow-p1"
            }
        }
      end)

      :ok =
        GenServer.call(
          pid,
          {:start_turn,
           %{
             wake: true,
             model: "pi-model",
             ids: %{
               driver: HalC2.Pi,
               thread: thread_id,
               run: "run-ended-p2",
               attempt: "att-p2",
               root_node: "node-p2",
               message: "wake-msg-old",
               provider_thread: "pt-p2"
             }
           }}
        )

      wait_until(fn ->
        Streams.state(thread_id)
        |> StreamState.list("message")
        |> Enum.any?(&(&1["originRunId"] == "run-flow-p1"))
      end)

      # Also verify a fresh unsolicited wake while last_run_id is run-flow-p2 stamps run-flow-p2.
      :sys.replace_state(pid, fn st ->
        %{st | conn: :fake_pi_conn, turn: nil, wake: nil, last_run_id: "run-flow-p2"}
      end)

      seen =
        Streams.state(thread_id)
        |> StreamState.list("message")
        |> MapSet.new(& &1["id"])

      send(pid, {:json_rpc, :fake_pi_conn, {:notification, "agent_start", %{}}})

      wait_until(fn ->
        Streams.state(thread_id)
        |> StreamState.list("message")
        |> Enum.any?(&(&1["originRunId"] == "run-flow-p2" and &1["id"] not in seen))
      end)
    end

    # Regression (PR #2919 review): the page a flow's agent opens from a project file,
    # made or brought back from the trash, is the flow's write, not the file's; a page a
    # person's caller opens, or the file's own sync, stays nobody's flow's.
    test "a page a flow's agent opens from a project file is the flow's write", %{
      tmp_dir: dir
    } do
      work = Path.join(dir, "work")
      File.mkdir_p!(work)
      File.write!(Path.join(work, "a.md"), "# A\n\nalpha\n")
      File.write!(Path.join(work, "b.md"), "# B\n\nbeta\n")
      start_supervised!(HalC2.Settings)
      start_supervised!(HalC2.Shell)
      start_supervised!(HalC2.Space.Files)

      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.create",
          "projectId" => "open-file-project",
          "title" => "Open file",
          "workspaceRoot" => work
        })

      :ok = Streams.flush_shell("open-file-project")
      :sys.get_state(HalC2.Shell)

      {:ok, %{"id" => flow_a}} = Flows.create("Opening Flow")

      {observer, _to, _wo} =
        recording_flow("Observer", "trigger.page", %{"ignoreFlowWrites" => false})

      thread_id = "open-file-thread-#{System.unique_integer([:positive])}"

      seed_active_turn(thread_id, "run-open-file-flow",
        project_id: "open-file-project",
        run_extra: %{"ordinal" => 1, "status" => "running"},
        user_extra: %{"flowId" => flow_a}
      )

      open = fn path ->
        HalC2.Mcp.Tools.Pages.run(
          "hal_c2_page_open_file",
          %{"projectId" => "open-file-project", "relativePath" => path},
          %{thread_id: thread_id, row: %{"activeRunId" => "run-open-file-flow"}}
        )
      end

      assert {:ok, _} = open.("a.md")
      [_] = wait_runs(observer, 1)

      assert %{"kind" => "created", "originFlowId" => ^flow_a, "fromFlow" => true} =
               state_value(observer, "last")

      space = Space.project_space_id("open-file-project")
      {:ok, state} = Space.state(space)
      [page] = StreamState.list(state, "page")
      {:ok, _} = Space.trash_page(space, page["id"])
      [_, _] = wait_runs(observer, 2)

      assert {:ok, _} = open.("a.md")
      [_, _, _] = wait_runs(observer, 3)

      assert %{"kind" => "updated", "originFlowId" => ^flow_a, "fromFlow" => true} =
               state_value(observer, "last")

      assert {:ok, %{"created" => true}} = Space.open_file("open-file-project", "b.md")
      [_, _, _, _] = wait_runs(observer, 4)
      last = state_value(observer, "last")
      assert last["kind"] == "created"
      refute last["fromFlow"]
    end

    test "native Claude and Codex subagent MCP page writes inherit spawning flow run origin while parent runs another turn" do
      {:ok, space} = Space.create("Subagent MCP Space")
      {:ok, page} = Space.create_page(space["id"], "Subagent MCP Doc")

      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      {watcher, _tw, _ww} =
        recording_flow("Watcher", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"]
        })

      {observer, _to, _wo} =
        recording_flow("Observer", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      # 1. Claude native subagent spawned by flow_a writes while parent is actively running ordinary user turn.
      claude_thread = "claude-subagent-mcp-thread"

      seed_active_turn(claude_thread, "run-claude-flow",
        run_extra: %{"ordinal" => 1, "status" => "completed"},
        user_extra: %{"flowId" => flow_a}
      )

      seed_active_turn(claude_thread, "run-claude-user",
        run_extra: %{"ordinal" => 2, "status" => "running"}
      )

      ensure_registry(HalC2.Claude.Registry)
      claude_pid = start_supervised!({HalC2.Claude.ThreadRuntime, claude_thread})

      :sys.replace_state(claude_pid, fn st ->
        %{
          st
          | turn: %{ids: %{run: "run-claude-user"}},
            work: %{
              "tool-agent-1" => %{
                sub: %{run: "run-claude-flow", tools: %{"mcp-tu-1" => :tool}},
                item: nil,
                background: true,
                origin_run_id: "run-claude-flow"
              }
            }
        }
      end)

      assert {:ok, _} =
               HalC2.Mcp.Tools.Pages.run(
                 "hal_c2_page_block_insert",
                 %{
                   "spaceId" => space["id"],
                   "pageId" => page["id"],
                   "kind" => "paragraph",
                   "text" => "Claude subagent write"
                 },
                 %{
                   thread_id: claude_thread,
                   row: %{"activeRunId" => "run-claude-user"},
                   tool_use_id: "mcp-tu-1",
                   tool_name: "hal_c2_page_block_insert",
                   tool_arguments: %{}
                 }
               )

      [_] = wait_runs(observer, 1)
      assert state_value(observer, "last")["originFlowId"] == flow_a
      assert state_value(observer, "last")["fromFlow"] == true
      Process.sleep(80)
      assert runs(flow_a) == []
      assert runs(watcher) == []

      # 2. Codex native subagent spawned by flow_a writes while parent is actively running ordinary user turn.
      codex_thread = "codex-subagent-mcp-thread"

      seed_active_turn(codex_thread, "run-codex-flow",
        run_extra: %{"ordinal" => 1, "status" => "completed"},
        user_extra: %{"flowId" => flow_a}
      )

      seed_active_turn(codex_thread, "run-codex-user",
        run_extra: %{"ordinal" => 2, "status" => "running"}
      )

      ensure_registry(HalC2.Codex.Registry)
      codex_pid = start_supervised!({HalC2.Codex.ThreadRuntime, codex_thread})

      codex_args = %{
        "spaceId" => space["id"],
        "pageId" => page["id"],
        "kind" => "paragraph",
        "text" => "Codex subagent write"
      }

      :sys.replace_state(codex_pid, fn st ->
        Map.merge(st, %{
          turn: %{ids: %{run: "run-codex-user"}},
          subagents: %{
            "codex-sub-1" => %{
              sub: %{run: "run-codex-flow"},
              done: false,
              origin_run_id: "run-codex-flow",
              mcp_calls: %{
                "call-1" => %{tool: "hal_c2_page_block_insert", arguments: codex_args}
              }
            }
          }
        })
      end)

      assert {:ok, _} =
               HalC2.Mcp.Tools.Pages.run(
                 "hal_c2_page_block_insert",
                 codex_args,
                 %{
                   thread_id: codex_thread,
                   row: %{"activeRunId" => "run-codex-user"},
                   tool_use_id: nil,
                   tool_name: "hal_c2_page_block_insert",
                   tool_arguments: codex_args
                 }
               )

      [_, _] = wait_runs(observer, 2)
      assert state_value(observer, "last")["originFlowId"] == flow_a
      assert state_value(observer, "last")["fromFlow"] == true
      Process.sleep(80)
      assert runs(flow_a) == []
      assert runs(watcher) == []
    end

    test "resumed Codex native subagent attributes MCP calls and completion wake to the resuming run" do
      {:ok, %{"id" => flow_id}} = Flows.create("Codex Resumed Subagent Flow")
      thread_id = "codex-resumed-subagent-thread"

      seed_active_turn(thread_id, "run-user-spawn",
        run_extra: %{"ordinal" => 1, "status" => "completed"}
      )

      seed_active_turn(thread_id, "run-flow-resume",
        run_extra: %{"ordinal" => 2, "status" => "running"},
        user_extra: %{"flowId" => flow_id}
      )

      seed_active_turn(thread_id, "run-user-later",
        run_extra: %{"ordinal" => 3, "status" => "completed"},
        thread_extra: %{
          "activeRunId" => "run-flow-resume",
          "modelSelection" => %{"provider" => "codex", "model" => "gpt-5"}
        }
      )

      ensure_registry(HalC2.Codex.Registry)
      pid = start_supervised!({HalC2.Codex.ThreadRuntime, thread_id})

      initial_sub =
        HalC2.Orchestration.NativeSubagent.start(
          %{
            thread: thread_id,
            run: "run-user-spawn",
            attempt: "att-1",
            root_node: "node-1",
            provider_thread: "pt-codex-resume",
            driver: HalC2.Codex
          },
          "sub-resume-1",
          %{"prompt" => "Initial user subagent task"}
        )

      finished_sub =
        HalC2.Orchestration.NativeSubagent.finish(initial_sub, "completed", "Initial result")

      stale_args = %{"text" => "stale call from original run"}
      resumed_args = %{"text" => "resumed call from flow run"}

      :sys.replace_state(pid, fn st ->
        Map.merge(st, %{
          conn: :fake_conn,
          turn: %{
            ids: %{
              thread: thread_id,
              run: "run-flow-resume",
              attempt: "att-2",
              root_node: "node-2",
              provider_thread: "pt-codex-resume",
              driver: HalC2.Codex
            }
          },
          last_run: "run-flow-resume",
          last_turn_status: "completed",
          stopped: false,
          subagents: %{
            "sub-thread-resume" => %{
              sub: finished_sub,
              done: true,
              origin_run_id: "run-user-spawn",
              mcp_calls: %{
                "stale-call" => %{tool: "hal_c2_page_block_insert", arguments: stale_args}
              }
            }
          }
        })
      end)

      # Resume the completed subagent during run-flow-resume.
      send(
        pid,
        {:json_rpc, :fake_conn,
         {:notification, "item/completed",
          %{
            "threadId" => "sub-thread-resume",
            "item" => %{
              "type" => "userMessage",
              "content" => [%{"type" => "text", "text" => "Continue for flow run"}]
            }
          }}}
      )

      resumed_entry = :sys.get_state(pid).subagents["sub-thread-resume"]
      assert resumed_entry.done == false
      assert resumed_entry.sub.run == "run-flow-resume"
      assert resumed_entry.origin_run_id == "run-flow-resume"
      assert resumed_entry.mcp_calls == %{}

      # Stale MCP call from the original spawning run was cleared on resume.
      assert HalC2.Codex.ThreadRuntime.mcp_origin_run_id(
               thread_id,
               "hal_c2_page_block_insert",
               stale_args
             ) == :none

      # A new MCP call on the resumed subagent attributes to run-flow-resume.
      send(
        pid,
        {:json_rpc, :fake_conn,
         {:notification, "item/started",
          %{
            "threadId" => "sub-thread-resume",
            "item" => %{
              "type" => "mcpToolCall",
              "id" => "resumed-call-1",
              "tool" => "hal_c2_page_block_insert",
              "arguments" => resumed_args
            }
          }}}
      )

      _ = :sys.get_state(pid)

      assert HalC2.Codex.ThreadRuntime.mcp_origin_run_id(
               thread_id,
               "hal_c2_page_block_insert",
               resumed_args
             ) == {:ok, "run-flow-resume"}

      # Even if entry.origin_run_id were stale, sub.run takes precedence.
      :sys.replace_state(pid, fn st ->
        put_in(st.subagents["sub-thread-resume"][:origin_run_id], "run-user-spawn")
      end)

      assert HalC2.Codex.ThreadRuntime.mcp_origin_run_id(
               thread_id,
               "hal_c2_page_block_insert",
               resumed_args
             ) == {:ok, "run-flow-resume"}

      # Parent turn ends and a later user turn updates last_run before the resumed subagent finishes.
      :sys.replace_state(pid, fn st ->
        Map.merge(st, %{
          turn: nil,
          last_run: "run-user-later",
          last_turn_status: "completed",
          stopped: false
        })
      end)

      send(
        pid,
        {:json_rpc, :fake_conn,
         {:notification, "item/completed",
          %{
            "item" => %{
              "type" => "collabAgentToolCall",
              "agentsStates" => %{
                "sub-thread-resume" => %{
                  "status" => "completed",
                  "message" => "Resumed subagent finished"
                }
              }
            }
          }}}
      )

      wait_until(fn ->
        Streams.state(thread_id)
        |> StreamState.list("message")
        |> Enum.any?(&(&1["originRunId"] == "run-flow-resume"))
      end)

      wake_origins =
        Streams.state(thread_id)
        |> StreamState.list("message")
        |> Enum.filter(&is_binary(&1["originRunId"]))
        |> Enum.map(& &1["originRunId"])

      assert wake_origins == ["run-flow-resume"]
    end

    test "active Codex parent user turn MCP page write is not hijacked by background flow subagent call with different args" do
      {:ok, space} = Space.create("Parent Not Hijacked Space")
      {:ok, page} = Space.create_page(space["id"], "Parent Not Hijacked Doc")

      {flow_a, _ta, _wa} =
        recording_flow("Hijack Source Flow", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      {watcher, _tw, _ww} =
        recording_flow("Parent User Watcher", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"]
        })

      {observer, _to, _wo} =
        recording_flow("Parent User Observer", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      codex_thread = "codex-parent-not-hijacked-thread"

      seed_active_turn(codex_thread, "run-codex-bg-flow",
        run_extra: %{"ordinal" => 1, "status" => "completed"},
        user_extra: %{"flowId" => flow_a}
      )

      seed_active_turn(codex_thread, "run-codex-active-user",
        run_extra: %{"ordinal" => 2, "status" => "running"}
      )

      ensure_registry(HalC2.Codex.Registry)
      codex_pid = start_supervised!({HalC2.Codex.ThreadRuntime, codex_thread})

      subagent_args = %{
        "spaceId" => space["id"],
        "pageId" => page["id"],
        "kind" => "paragraph",
        "text" => "Background flow subagent write"
      }

      parent_args = %{
        "spaceId" => space["id"],
        "pageId" => page["id"],
        "kind" => "paragraph",
        "text" => "Concurrent parent user write"
      }

      :sys.replace_state(codex_pid, fn st ->
        Map.merge(st, %{
          turn: %{ids: %{run: "run-codex-active-user"}},
          subagents: %{
            "codex-bg-sub" => %{
              sub: %{run: "run-codex-bg-flow"},
              done: false,
              origin_run_id: "run-codex-bg-flow",
              mcp_calls: %{
                "bg-call-1" => %{tool: "hal_c2_page_block_insert", arguments: subagent_args}
              }
            }
          }
        })
      end)

      # With an active parent turn, different args must NOT fall back to tool-name-only subagent matching.
      assert HalC2.Codex.ThreadRuntime.mcp_origin_run_id(
               codex_thread,
               "hal_c2_page_block_insert",
               parent_args
             ) == :none

      assert {:ok, _} =
               HalC2.Mcp.Tools.Pages.run(
                 "hal_c2_page_block_insert",
                 parent_args,
                 %{
                   thread_id: codex_thread,
                   row: %{"activeRunId" => "run-codex-active-user"},
                   tool_use_id: nil,
                   tool_name: "hal_c2_page_block_insert",
                   tool_arguments: parent_args
                 }
               )

      [_] = wait_runs(watcher, 1)
      [_] = wait_runs(observer, 1)
      assert state_value(observer, "last")["originFlowId"] == nil
      refute state_value(observer, "last")["fromFlow"] == true

      # Once parent turn ends (turn == nil), tool-name-only fallback is allowed again.
      :sys.replace_state(codex_pid, fn st -> %{st | turn: nil} end)

      assert HalC2.Codex.ThreadRuntime.mcp_origin_run_id(
               codex_thread,
               "hal_c2_page_block_insert",
               parent_args
             ) == {:ok, "run-codex-bg-flow"}
    end

    test "identical MCP calls from Codex subagents of different runs count as ordinary whichever claims first" do
      {:ok, space} = Space.create("Multi Subagent Candidates Space")
      {:ok, page} = Space.create_page(space["id"], "Multi Subagent Candidates Doc")

      {flow_a, _ta, _wa} =
        recording_flow("Candidate Flow A", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      {watcher, _tw, _ww} =
        recording_flow("Candidate Watcher", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"]
        })

      {observer, _to, _wo} =
        recording_flow("Candidate Observer", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      codex_thread = "codex-multi-candidates-thread"

      seed_active_turn(codex_thread, "run-sub-user",
        run_extra: %{"ordinal" => 1, "status" => "completed"}
      )

      seed_active_turn(codex_thread, "run-sub-flow",
        run_extra: %{"ordinal" => 2, "status" => "completed"},
        user_extra: %{"flowId" => flow_a}
      )

      seed_active_turn(codex_thread, "run-parent-user",
        run_extra: %{"ordinal" => 3, "status" => "running"}
      )

      ensure_registry(HalC2.Codex.Registry)
      codex_pid = start_supervised!({HalC2.Codex.ThreadRuntime, codex_thread})

      shared_args = %{
        "spaceId" => space["id"],
        "pageId" => page["id"],
        "kind" => "paragraph",
        "text" => "Shared subagent write"
      }

      user_entry = %{
        sub: %{run: "run-sub-user"},
        done: false,
        origin_run_id: "run-sub-user",
        mcp_calls: %{
          "u-call" => %{tool: "hal_c2_page_block_insert", arguments: shared_args, seq: 1}
        }
      }

      flow_entry = %{
        sub: %{run: "run-sub-flow"},
        done: false,
        origin_run_id: "run-sub-flow",
        mcp_calls: %{
          "f-call" => %{tool: "hal_c2_page_block_insert", arguments: shared_args, seq: 2}
        }
      }

      write = fn ->
        assert {:ok, _} =
                 HalC2.Mcp.Tools.Pages.run(
                   "hal_c2_page_block_insert",
                   shared_args,
                   %{
                     thread_id: codex_thread,
                     row: %{"activeRunId" => "run-parent-user"},
                     tool_use_id: nil,
                     tool_name: "hal_c2_page_block_insert",
                     tool_arguments: shared_args
                   }
                 )
      end

      # Whichever subagent the map holds first, the first request could be either
      # run's, so it is ordinary; the call it leaves stays ambiguous between the same
      # runs, so the second request is ordinary too.
      orderings = [
        {%{"aaa-user-sub" => user_entry, "zzz-flow-sub" => flow_entry}, 1},
        {%{"aaa-flow-sub" => flow_entry, "zzz-user-sub" => user_entry}, 2}
      ]

      for {subagents_map, round} <- orderings do
        :sys.replace_state(codex_pid, fn st ->
          Map.merge(st, %{
            turn: %{ids: %{run: "run-parent-user"}},
            subagents: subagents_map
          })
        end)

        write.()
        _ = wait_runs(observer, 2 * round - 1)
        assert state_value(observer, "last")["originFlowId"] == nil

        write.()
        _ = wait_runs(observer, 2 * round)
        assert state_value(observer, "last")["originFlowId"] == nil
        refute state_value(observer, "last")["fromFlow"] == true
      end

      # Every write may be a person's, so Flow A and the watcher hear all four.
      _ = wait_runs(flow_a, 4)
      _ = wait_runs(watcher, 4)
      Process.sleep(80)
      assert length(runs(flow_a)) == 4
      assert length(runs(watcher)) == 4

      # Also verify tool-name-only fallback returns {:candidates, origins} when turn == nil.
      :sys.replace_state(codex_pid, fn st ->
        Map.merge(st, %{
          turn: nil,
          subagents: %{"aaa-user-sub" => user_entry, "zzz-flow-sub" => flow_entry}
        })
      end)

      assert {:candidates, ["run-sub-user", "run-sub-flow"]} =
               HalC2.Codex.ThreadRuntime.mcp_origin_run_id(
                 codex_thread,
                 "hal_c2_page_block_insert",
                 %{"different" => "args"}
               )
    end

    test "Claude sidechain nested background work inherits parent subagent origin over active user turn" do
      ensure_registry(HalC2.Claude.Registry)
      thread_id = "claude-nested-sidechain-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{
             "s" => %{"id" => thread_id, "projectId" => "proj-nested-claude", "title" => "Nested"}
           }}
        ])

      {:ok, pid} = HalC2.Claude.ThreadRuntime.start_link(thread_id)
      on_exit(fn -> stop_runtime(pid) end)

      parent_ids = %{
        driver: HalC2.Claude,
        thread: thread_id,
        run: "run-parent-user",
        attempt: "att-parent-user",
        root_node: "node-parent-user",
        message: "msg-parent-user",
        provider_thread: "pt-nested-claude",
        provider_turn: "pturn-parent-user"
      }

      parent_sub = %{
        id: "node:subagent:claudeAgent:tool-parent-sub",
        run: "run-parent-flow",
        thread: "subthread-parent-flow",
        tools: %{}
      }

      :sys.replace_state(pid, fn st ->
        %{
          st
          | session: :fake_claude_session,
            turn: %{ids: parent_ids, launch: %{}},
            last_ids: parent_ids,
            last_run: "run-parent-user",
            work: %{
              "tool-parent-sub" => %{
                sub: parent_sub,
                item: nil,
                background: true,
                origin_run_id: "run-parent-flow"
              }
            }
        }
      end)

      # Parent subagent launches a nested background subagent via sidechain while parent runs a user turn.
      send(
        pid,
        {:claude, :fake_claude_session,
         {:message,
          %{
            "type" => "assistant",
            "parent_tool_use_id" => "tool-parent-sub",
            "message" => %{
              "id" => "msg-nested-1",
              "content" => [
                %{
                  "type" => "tool_use",
                  "id" => "tool-nested-agent",
                  "name" => "Agent",
                  "input" => %{
                    "description" => "Nested worker",
                    "prompt" => "Write to page",
                    "run_in_background" => true
                  }
                }
              ]
            }
          }}}
      )

      wait_until(fn ->
        is_map_key(:sys.get_state(pid).work, "tool-nested-agent")
      end)

      nested_work = :sys.get_state(pid).work["tool-nested-agent"]
      assert nested_work[:origin_run_id] == "run-parent-flow"

      # Grandchild MCP tool call inside the nested subagent resolves to the ancestor flow run.
      send(
        pid,
        {:claude, :fake_claude_session,
         {:message,
          %{
            "type" => "assistant",
            "parent_tool_use_id" => "tool-nested-agent",
            "message" => %{
              "id" => "msg-grandchild-1",
              "content" => [
                %{
                  "type" => "tool_use",
                  "id" => "tool-grandchild-mcp",
                  "name" => "mcp__hal_c2__hal_c2_page_block_insert",
                  "input" => %{"text" => "Nested page edit"}
                }
              ]
            }
          }}}
      )

      wait_until(fn ->
        HalC2.Claude.ThreadRuntime.mcp_origin_run_id(thread_id, "tool-grandchild-mcp") ==
          {:ok, "run-parent-flow"}
      end)
    end

    test "Mcp.Tools.Pages routes subagent origin lookup by caller provider driver" do
      {:ok, space} = Space.create("Provider Route Space")
      {:ok, page} = Space.create_page(space["id"], "Provider Route Doc")

      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      {watcher, _tw, _ww} =
        recording_flow("Watcher", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"]
        })

      ensure_registry(HalC2.Claude.Registry)
      ensure_registry(HalC2.Codex.Registry)
      thread_id = "multi-provider-thread-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-multi", "title" => "Multi"}}},
          {"message", "msg-flow-claude",
           %{
             "s" => %{
               "id" => "msg-flow-claude",
               "role" => "user",
               "text" => "flow",
               "flowId" => flow_a
             }
           }},
          {"run", "run-flow-claude",
           %{
             "s" => %{
               "id" => "run-flow-claude",
               "threadId" => thread_id,
               "userMessageId" => "msg-flow-claude",
               "status" => "completed",
               "ordinal" => 1
             }
           }},
          {"message", "msg-user-active",
           %{"s" => %{"id" => "msg-user-active", "role" => "user", "text" => "user"}}},
          {"run", "run-user-active",
           %{
             "s" => %{
               "id" => "run-user-active",
               "threadId" => thread_id,
               "userMessageId" => "msg-user-active",
               "status" => "running",
               "ordinal" => 2
             }
           }}
        ])

      {:ok, claude_pid} = HalC2.Claude.ThreadRuntime.start_link(thread_id)
      {:ok, codex_pid} = HalC2.Codex.ThreadRuntime.start_link(thread_id)

      on_exit(fn ->
        stop_runtime(claude_pid)
        stop_runtime(codex_pid)
      end)

      # Claude runtime is idle with lingering flow background work, while Codex/Pi runs a user turn.
      :sys.replace_state(claude_pid, fn st ->
        %{
          st
          | turn: nil,
            work: %{
              "tool-claude-bg" => %{
                sub: %{
                  id: "node:subagent:claudeAgent:tool-claude-bg",
                  run: "run-flow-claude",
                  tools: %{}
                },
                item: nil,
                background: true,
                origin_run_id: "run-flow-claude"
              }
            }
        }
      end)

      :sys.replace_state(codex_pid, fn st ->
        Map.merge(st, %{turn: %{ids: %{run: "run-user-active"}}, subagents: %{}})
      end)

      codex_args = %{
        "spaceId" => space["id"],
        "pageId" => page["id"],
        "kind" => "paragraph",
        "text" => "Codex user edit"
      }

      assert {:ok, _} =
               HalC2.Mcp.Tools.Pages.run("hal_c2_page_block_insert", codex_args, %{
                 thread_id: thread_id,
                 instance: "codex",
                 row: %{"activeRunId" => "run-user-active"},
                 tool_use_id: nil,
                 tool_name: "hal_c2_page_block_insert",
                 tool_arguments: codex_args
               })

      wait_runs(watcher, 1)
      assert state_value(watcher, "last")["originFlowId"] == nil
      refute state_value(watcher, "last")["fromFlow"]

      pi_args = %{
        "spaceId" => space["id"],
        "pageId" => page["id"],
        "kind" => "paragraph",
        "text" => "Pi user edit"
      }

      assert {:ok, _} =
               HalC2.Mcp.Tools.Pages.run("hal_c2_page_block_insert", pi_args, %{
                 thread_id: thread_id,
                 instance: "pi",
                 row: %{"activeRunId" => "run-user-active"},
                 tool_use_id: nil,
                 tool_name: "hal_c2_page_block_insert",
                 tool_arguments: pi_args
               })

      wait_runs(watcher, 2)
      assert state_value(watcher, "last")["originFlowId"] == nil
      refute state_value(watcher, "last")["fromFlow"]
    end

    # Regression (PR #2919 review): identical calls of different runs could be either
    # run's, so the request counts as the ordinary one's, and the call that started first
    # is used up; the call left of that group stays ambiguous.
    test "Codex identical MCP calls in a flow parent turn and an ordinary subagent count as ordinary" do
      {:ok, space} = Space.create("Codex Parent Subagent Collision Space")
      {:ok, page} = Space.create_page(space["id"], "Collision Doc")

      {flow_a, _ta, _wa} =
        recording_flow("Flow A", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      {watcher, _tw, _ww} =
        recording_flow("Watcher", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"]
        })

      {observer, _to, _wo} =
        recording_flow("Observer", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      ensure_registry(HalC2.Codex.Registry)
      thread_id = "codex-parent-collision-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-col", "title" => "Collision"}}},
          {"message", "msg-sub-user",
           %{"s" => %{"id" => "msg-sub-user", "role" => "user", "text" => "user sub"}}},
          {"run", "run-sub-user",
           %{
             "s" => %{
               "id" => "run-sub-user",
               "threadId" => thread_id,
               "userMessageId" => "msg-sub-user",
               "status" => "completed",
               "ordinal" => 1
             }
           }},
          {"message", "msg-parent-flow",
           %{
             "s" => %{
               "id" => "msg-parent-flow",
               "role" => "user",
               "text" => "flow parent",
               "flowId" => flow_a
             }
           }},
          {"run", "run-parent-flow",
           %{
             "s" => %{
               "id" => "run-parent-flow",
               "threadId" => thread_id,
               "userMessageId" => "msg-parent-flow",
               "status" => "running",
               "ordinal" => 2
             }
           }}
        ])

      {:ok, codex_pid} = HalC2.Codex.ThreadRuntime.start_link(thread_id)
      on_exit(fn -> stop_runtime(codex_pid) end)

      shared_args = %{
        "spaceId" => space["id"],
        "pageId" => page["id"],
        "kind" => "paragraph",
        "text" => "Concurrent identical call"
      }

      :sys.replace_state(codex_pid, fn st ->
        Map.merge(st, %{
          turn: %{ids: %{run: "run-parent-flow"}},
          mcp_calls: %{
            "parent-mcp-1" => %{tool: "hal_c2_page_block_insert", arguments: shared_args, seq: 1}
          },
          subagents: %{
            "sub-user-thread" => %{
              sub: %{run: "run-sub-user"},
              done: false,
              origin_run_id: "run-sub-user",
              mcp_calls: %{
                "sub-mcp-1" => %{tool: "hal_c2_page_block_insert", arguments: shared_args, seq: 2}
              }
            }
          }
        })
      end)

      # The first request could be either's: it is the ordinary subagent's write, which
      # every page trigger hears, Flow A's too.
      assert {:ok, _} =
               HalC2.Mcp.Tools.Pages.run("hal_c2_page_block_insert", shared_args, %{
                 thread_id: thread_id,
                 instance: "codex",
                 row: %{"activeRunId" => "run-parent-flow"},
                 tool_use_id: nil,
                 tool_name: "hal_c2_page_block_insert",
                 tool_arguments: shared_args
               })

      wait_runs(observer, 1)
      assert state_value(observer, "last")["originFlowId"] == nil
      assert state_value(observer, "last")["fromFlow"] != true
      wait_runs(flow_a, 1)
      wait_runs(watcher, 1)

      # It used up the parent's call, which started first; the subagent's is left, still
      # ambiguous between the same runs.
      assert {:ambiguous, ["run-parent-flow", "run-sub-user"]} =
               HalC2.Codex.ThreadRuntime.mcp_origin_run_id(
                 thread_id,
                 "hal_c2_page_block_insert",
                 shared_args
               )
    end

    # Regression (PR #2919 review): an ordinary parent's page call is not taken for a
    # flow subagent's identical one.
    test "Codex identical MCP calls in an ordinary parent turn and a flow subagent keep the parent's call ordinary" do
      {:ok, space} = Space.create("Codex Ordinary Parent Space")
      {:ok, page} = Space.create_page(space["id"], "Ordinary Doc")
      {:ok, %{"id" => flow_b}} = Flows.create("Flow B")

      {observer, _to, _wo} =
        recording_flow("Observer", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      ensure_registry(HalC2.Codex.Registry)
      thread_id = "codex-ordinary-parent-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-ord", "title" => "Ordinary"}}},
          {"message", "msg-sub-flow",
           %{
             "s" => %{
               "id" => "msg-sub-flow",
               "role" => "user",
               "text" => "flow sub",
               "flowId" => flow_b
             }
           }},
          {"run", "run-sub-flow",
           %{
             "s" => %{
               "id" => "run-sub-flow",
               "threadId" => thread_id,
               "userMessageId" => "msg-sub-flow",
               "status" => "completed",
               "ordinal" => 1
             }
           }},
          {"message", "msg-parent-user",
           %{"s" => %{"id" => "msg-parent-user", "role" => "user", "text" => "user parent"}}},
          {"run", "run-parent-user",
           %{
             "s" => %{
               "id" => "run-parent-user",
               "threadId" => thread_id,
               "userMessageId" => "msg-parent-user",
               "status" => "running",
               "ordinal" => 2
             }
           }}
        ])

      {:ok, codex_pid} = HalC2.Codex.ThreadRuntime.start_link(thread_id)
      on_exit(fn -> stop_runtime(codex_pid) end)

      shared_args = %{
        "spaceId" => space["id"],
        "pageId" => page["id"],
        "kind" => "paragraph",
        "text" => "Concurrent identical call"
      }

      :sys.replace_state(codex_pid, fn st ->
        Map.merge(st, %{
          turn: %{ids: %{run: "run-parent-user"}},
          mcp_calls: %{
            "parent-mcp-1" => %{tool: "hal_c2_page_block_insert", arguments: shared_args, seq: 1}
          },
          subagents: %{
            "sub-flow-thread" => %{
              sub: %{run: "run-sub-flow"},
              done: false,
              origin_run_id: "run-sub-flow",
              mcp_calls: %{
                "sub-mcp-1" => %{tool: "hal_c2_page_block_insert", arguments: shared_args, seq: 2}
              }
            }
          }
        })
      end)

      assert {:ok, _} =
               HalC2.Mcp.Tools.Pages.run("hal_c2_page_block_insert", shared_args, %{
                 thread_id: thread_id,
                 instance: "codex",
                 row: %{"activeRunId" => "run-parent-user"},
                 tool_use_id: nil,
                 tool_name: "hal_c2_page_block_insert",
                 tool_arguments: shared_args
               })

      wait_runs(observer, 1)
      assert state_value(observer, "last")["originFlowId"] == nil
      assert state_value(observer, "last")["fromFlow"] != true

      # The flow's call is left, still ambiguous: that request may have been its.
      assert {:ambiguous, ["run-parent-user", "run-sub-flow"]} =
               HalC2.Codex.ThreadRuntime.mcp_origin_run_id(
                 thread_id,
                 "hal_c2_page_block_insert",
                 shared_args
               )
    end

    # Regression (PR #2919 review): Codex names no call in its MCP requests, so when a
    # flow subagent's call starts first and the ordinary parent's identical request
    # reaches the MC first, the request is not taken for the flow's: the person's write
    # still fires a page trigger that ignores flow writes. Calls of one run stay FIFO.
    test "Codex identical MCP calls arriving in reverse start order keep the parent's write heard" do
      {:ok, space} = Space.create("Codex Reverse Order Space")
      {:ok, page} = Space.create_page(space["id"], "Reverse Order Doc")
      {:ok, %{"id" => flow_b}} = Flows.create("Flow B")

      {watcher, _tw, _ww} =
        recording_flow("Watcher", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"]
        })

      ensure_registry(HalC2.Codex.Registry)
      thread_id = "codex-reverse-order-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-rev", "title" => "Reverse"}}},
          {"message", "msg-sub-flow",
           %{
             "s" => %{
               "id" => "msg-sub-flow",
               "role" => "user",
               "text" => "flow sub",
               "flowId" => flow_b
             }
           }},
          {"run", "run-sub-flow",
           %{
             "s" => %{
               "id" => "run-sub-flow",
               "threadId" => thread_id,
               "userMessageId" => "msg-sub-flow",
               "status" => "completed",
               "ordinal" => 1
             }
           }},
          {"message", "msg-parent-user",
           %{"s" => %{"id" => "msg-parent-user", "role" => "user", "text" => "user parent"}}},
          {"run", "run-parent-user",
           %{
             "s" => %{
               "id" => "run-parent-user",
               "threadId" => thread_id,
               "userMessageId" => "msg-parent-user",
               "status" => "running",
               "ordinal" => 2
             }
           }}
        ])

      {:ok, codex_pid} = HalC2.Codex.ThreadRuntime.start_link(thread_id)
      on_exit(fn -> stop_runtime(codex_pid) end)

      shared_args = %{
        "spaceId" => space["id"],
        "pageId" => page["id"],
        "kind" => "paragraph",
        "text" => "Reverse order identical call"
      }

      # The flow subagent's call started first.
      :sys.replace_state(codex_pid, fn st ->
        Map.merge(st, %{
          turn: %{ids: %{run: "run-parent-user"}},
          mcp_calls: %{
            "parent-mcp-1" => %{tool: "hal_c2_page_block_insert", arguments: shared_args, seq: 2}
          },
          subagents: %{
            "sub-flow-thread" => %{
              sub: %{run: "run-sub-flow"},
              done: false,
              origin_run_id: "run-sub-flow",
              mcp_calls: %{
                "sub-mcp-1" => %{tool: "hal_c2_page_block_insert", arguments: shared_args, seq: 1}
              }
            }
          }
        })
      end)

      # The parent's request arrives first.
      assert {:ok, _} =
               HalC2.Mcp.Tools.Pages.run("hal_c2_page_block_insert", shared_args, %{
                 thread_id: thread_id,
                 instance: "codex",
                 row: %{"activeRunId" => "run-parent-user"},
                 tool_use_id: nil,
                 tool_name: "hal_c2_page_block_insert",
                 tool_arguments: shared_args
               })

      wait_runs(watcher, 1)
      assert state_value(watcher, "last")["originFlowId"] == nil
      assert state_value(watcher, "last")["fromFlow"] != true

      # Identical calls of one run are claimed in start order, one request each.
      :sys.replace_state(codex_pid, fn st ->
        Map.merge(st, %{
          mcp_calls: %{
            "parent-mcp-2" => %{tool: "hal_c2_page_block_insert", arguments: shared_args, seq: 3}
          },
          subagents: %{
            "sub-user-thread" => %{
              sub: %{run: "run-parent-user"},
              done: false,
              origin_run_id: "run-parent-user",
              mcp_calls: %{
                "sub-mcp-2" => %{tool: "hal_c2_page_block_insert", arguments: shared_args, seq: 4}
              }
            }
          }
        })
      end)

      for _ <- 1..2 do
        assert {:ok, "run-parent-user"} =
                 HalC2.Codex.ThreadRuntime.mcp_origin_run_id(
                   thread_id,
                   "hal_c2_page_block_insert",
                   shared_args
                 )
      end

      claimed =
        :sys.get_state(codex_pid)
        |> then(
          &[&1.mcp_calls["parent-mcp-2"], &1.subagents["sub-user-thread"].mcp_calls["sub-mcp-2"]]
        )
        |> Enum.map(& &1[:claimed])

      assert claimed == [true, true]
    end

    # Regression (PR #2919 review): the parent's call starts first and the flow
    # subagent's identical request reaches the MC first. It is ambiguous and takes the
    # parent's call, so the parent's request that follows finds only the flow's call
    # left. It is still ambiguous, being of the same group, and the person's write is
    # heard. A call started after the ambiguity is not of its group.
    test "Codex ambiguity holds for the identical calls still waiting with it" do
      {:ok, space} = Space.create("Codex Ambiguous Group Space")
      {:ok, page} = Space.create_page(space["id"], "Ambiguous Group Doc")
      {:ok, %{"id" => flow_b}} = Flows.create("Flow B")

      {watcher, _tw, _ww} =
        recording_flow("Watcher", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"]
        })

      ensure_registry(HalC2.Codex.Registry)
      thread_id = "codex-ambiguous-group-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-amb", "title" => "Ambiguous"}}},
          {"message", "msg-sub-flow",
           %{
             "s" => %{
               "id" => "msg-sub-flow",
               "role" => "user",
               "text" => "flow sub",
               "flowId" => flow_b
             }
           }},
          {"run", "run-sub-flow",
           %{
             "s" => %{
               "id" => "run-sub-flow",
               "threadId" => thread_id,
               "userMessageId" => "msg-sub-flow",
               "status" => "completed",
               "ordinal" => 1
             }
           }},
          {"message", "msg-parent-user",
           %{"s" => %{"id" => "msg-parent-user", "role" => "user", "text" => "user parent"}}},
          {"run", "run-parent-user",
           %{
             "s" => %{
               "id" => "run-parent-user",
               "threadId" => thread_id,
               "userMessageId" => "msg-parent-user",
               "status" => "running",
               "ordinal" => 2
             }
           }}
        ])

      {:ok, codex_pid} = HalC2.Codex.ThreadRuntime.start_link(thread_id)
      on_exit(fn -> stop_runtime(codex_pid) end)

      shared_args = %{
        "spaceId" => space["id"],
        "pageId" => page["id"],
        "kind" => "paragraph",
        "text" => "Ambiguous group identical call"
      }

      # The parent's call started first.
      :sys.replace_state(codex_pid, fn st ->
        Map.merge(st, %{
          turn: %{ids: %{run: "run-parent-user"}},
          mcp_calls: %{
            "parent-mcp-1" => %{tool: "hal_c2_page_block_insert", arguments: shared_args, seq: 1}
          },
          subagents: %{
            "sub-flow-thread" => %{
              sub: %{run: "run-sub-flow"},
              done: false,
              origin_run_id: "run-sub-flow",
              mcp_calls: %{
                "sub-mcp-1" => %{tool: "hal_c2_page_block_insert", arguments: shared_args, seq: 2}
              }
            }
          }
        })
      end)

      # The flow subagent's request arrives first.
      assert {:ambiguous, ["run-parent-user", "run-sub-flow"]} =
               HalC2.Codex.ThreadRuntime.mcp_origin_run_id(
                 thread_id,
                 "hal_c2_page_block_insert",
                 shared_args
               )

      # The parent's request follows, and its write is heard as a person's.
      assert {:ok, _} =
               HalC2.Mcp.Tools.Pages.run("hal_c2_page_block_insert", shared_args, %{
                 thread_id: thread_id,
                 instance: "codex",
                 row: %{"activeRunId" => "run-parent-user"},
                 tool_use_id: nil,
                 tool_name: "hal_c2_page_block_insert",
                 tool_arguments: shared_args
               })

      wait_runs(watcher, 1)
      assert state_value(watcher, "last")["originFlowId"] == nil
      assert state_value(watcher, "last")["fromFlow"] != true

      # A call started after the ambiguity is matched exactly.
      :sys.replace_state(codex_pid, fn st ->
        put_in(st.mcp_calls["parent-mcp-2"], %{
          tool: "hal_c2_page_block_insert",
          arguments: shared_args,
          seq: 3
        })
      end)

      assert {:ok, "run-parent-user"} =
               HalC2.Codex.ThreadRuntime.mcp_origin_run_id(
                 thread_id,
                 "hal_c2_page_block_insert",
                 shared_args
               )
    end

    test "Claude interrupt while idle clears wake_origins after releasing notices" do
      ensure_registry(HalC2.Claude.Registry)
      thread_id = "claude-end-work-wake-clear-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-clear", "title" => "Clear"}}}
        ])

      {:ok, pid} = HalC2.Claude.ThreadRuntime.start_link(thread_id)
      on_exit(fn -> stop_runtime(pid) end)

      {:ok, fake_session} = Agent.start_link(fn -> :ok end)

      :sys.replace_state(pid, fn st ->
        %{
          st
          | session: fake_session,
            turn: nil,
            notices: [
              %{
                "type" => "system",
                "subtype" => "task_notification",
                "task_id" => "task-held-1",
                "tool_use_id" => "tool-held-1",
                "status" => "completed",
                "summary" => "done"
              }
            ],
            tasks: %{"task-held-1" => "tool-held-1"},
            work: %{
              "tool-held-1" => %{
                sub: nil,
                item: "item-held-1",
                background: true,
                awaited: true,
                origin_run_id: "run-flow-stale"
              }
            },
            wake_origins: ["run-flow-older"]
        }
      end)

      assert :ok == GenServer.call(pid, :interrupt)
      state = :sys.get_state(pid)
      assert state.work == %{}
      assert state.notices == []
      assert state.wake_origins == []
    end

    test "Pi.ThreadRuntime.code_change/3 handles unknown future state version without crashing" do
      assert {:ok, %{v: 99, last_run_id: nil}} =
               HalC2.Pi.ThreadRuntime.code_change(nil, %{v: 99, turn: nil}, nil)
    end

    test "Claude timed-out held task notice does not leave a stale origin in wake_origins" do
      ensure_registry(HalC2.Claude.Registry)
      thread_id = "claude-release-timeout-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-timeout", "title" => "Timeout"}}}
        ])

      {:ok, pid} = HalC2.Claude.ThreadRuntime.start_link(thread_id)
      on_exit(fn -> stop_runtime(pid) end)

      :sys.replace_state(pid, fn st ->
        %{
          st
          | turn: nil,
            last_ids: %{run: "run-user-ordinary"},
            notices: [
              %{
                "type" => "system",
                "subtype" => "task_notification",
                "task_id" => "task-timeout-1",
                "tool_use_id" => "tool-timeout-1",
                "status" => "completed",
                "summary" => "timed out notice"
              }
            ],
            tasks: %{"task-timeout-1" => "tool-timeout-1"},
            work: %{
              "tool-timeout-1" => %{
                sub: nil,
                item: "item-timeout-1",
                background: true,
                awaited: true,
                origin_run_id: "run-flow-timed-out"
              }
            },
            wake_origins: []
        }
      end)

      send(pid, {:release_notices, "task-timeout-1"})
      wait_until(fn -> :sys.get_state(pid).notices == [] end)

      state = :sys.get_state(pid)
      assert state.work == %{}
      assert state.wake_origins == []
    end

    # Regression (PR #2919 review): a refused wake's notices were the wake's to answer, so
    # replaying them leaves no origin in wake_origins for a later, unrelated wake.
    test "Claude notices replayed from a refused wake leave no wake origin behind" do
      ensure_registry(HalC2.Claude.Registry)
      thread_id = "claude-wake-refused-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-refused", "title" => "Refused"}}}
        ])

      {:ok, pid} = HalC2.Claude.ThreadRuntime.start_link(thread_id)
      on_exit(fn -> stop_runtime(pid) end)

      notice = %{
        "type" => "system",
        "subtype" => "task_notification",
        "task_id" => "task-refused-1",
        "tool_use_id" => "tool-refused-1",
        "status" => "completed",
        "summary" => "done"
      }

      :sys.replace_state(pid, fn st ->
        %{
          st
          | turn: nil,
            last_ids: %{run: "run-user-ordinary"},
            wake: %{
              open: false,
              buffer: [notice],
              origin_run_id: "run-flow-wake",
              message_id: "message-refused-wake"
            },
            tasks: %{"task-refused-1" => "tool-refused-1"},
            work: %{
              "tool-refused-1" => %{
                sub: nil,
                item: nil,
                background: true,
                origin_run_id: "run-flow-wake"
              }
            },
            wake_origins: []
        }
      end)

      send(pid, {:wake_refused, "message-refused-wake"})
      wait_until(fn -> :sys.get_state(pid).work == %{} end)

      state = :sys.get_state(pid)
      assert state.wake == nil
      assert state.wake_origins == []
      refute Map.has_key?(state, :replaying)
    end

    # Regression (PR #2919 review): a refused wake still open goes on as that wake's
    # until its result: the work it starts then is the wake's, not the thread's last
    # run's, and its notices leave no origin in wake_origins for a later wake.
    test "Claude work a refused, still-open wake starts after its refusal is the wake's" do
      ensure_registry(HalC2.Claude.Registry)
      thread_id = "claude-wake-refused-open-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-refused", "title" => "Refused"}}}
        ])

      {:ok, pid} = HalC2.Claude.ThreadRuntime.start_link(thread_id)
      on_exit(fn -> stop_runtime(pid) end)

      :sys.replace_state(pid, fn st ->
        %{
          st
          | turn: nil,
            last_ids: %{run: "run-user-ordinary"},
            wake: %{open: true, buffer: nil, origin_run_id: "run-flow-wake"},
            items: Map.put(st.items, "tool-late-1", %{kind: :command}),
            wake_origins: []
        }
      end)

      claude = fn message -> send(pid, {:claude, nil, {:message, message}}) end

      claude.(%{
        "type" => "system",
        "subtype" => "task_started",
        "task_id" => "task-late-1",
        "tool_use_id" => "tool-late-1",
        "is_backgrounded" => true
      })

      assert %{origin_run_id: "run-flow-wake"} = :sys.get_state(pid).work["tool-late-1"]

      claude.(%{
        "type" => "system",
        "subtype" => "task_notification",
        "task_id" => "task-late-1",
        "tool_use_id" => "tool-late-1",
        "status" => "completed",
        "summary" => "done"
      })

      state = :sys.get_state(pid)
      refute Map.has_key?(state.work, "tool-late-1")
      assert state.wake_origins == []
      assert %{open: true, buffer: nil} = state.wake
      refute Map.has_key?(state, :replaying)
    end

    test "turn_finished preserves captured finished_at when run completedAt was cleared by retry" do
      project_id = "proj-captured-at-#{System.unique_integer([:positive])}"

      {watcher, _, _} =
        recording_flow("Capture finishedAt", "trigger.turn", %{"projectId" => project_id})

      thread_id = "thread-captured-at-#{System.unique_integer([:positive])}"
      run_id = "run-captured-at-#{System.unique_integer([:positive])}"
      captured_at = "2026-01-02T03:04:05.000Z"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => project_id, "title" => "Retry Race"}}},
          {"run", run_id,
           %{
             "s" => %{
               "id" => run_id,
               "threadId" => thread_id,
               "status" => "preparing",
               "completedAt" => nil
             }
           }}
        ])

      assert :ok == Flows.turn_finished(thread_id, run_id, "failed", finished_at: captured_at)

      wait_runs(watcher, 1)
      assert state_value(watcher, "last")["finishedAt"] == captured_at
      assert state_value(watcher, "last")["status"] == "failed"

      # And Orchestration.fail_prepared/3 returns :ok and delivers the committed completedAt.
      run_id_2 = "run-fail-prepared-at-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"run", run_id_2,
           %{
             "s" => %{
               "id" => run_id_2,
               "threadId" => thread_id,
               "status" => "preparing",
               "completedAt" => nil
             }
           }}
        ])

      assert :ok == HalC2.Orchestration.fail_prepared(thread_id, run_id_2, "failed")
      committed_at = StreamState.get(Streams.state(thread_id), "run")[run_id_2]["completedAt"]
      assert is_binary(committed_at)

      wait_runs(watcher, 2)
      assert state_value(watcher, "last")["runId"] == run_id_2
      assert state_value(watcher, "last")["finishedAt"] == committed_at
    end

    test "turn and page events start only the activations armed when they committed" do
      project_id = "proj-armed-at-#{System.unique_integer([:positive])}"
      space_id = "space-armed-at-#{System.unique_integer([:positive])}"
      page_id = "page-armed-at-#{System.unique_integer([:positive])}"

      {turn_before, _, _} =
        recording_flow("Turn Before", "trigger.turn", %{"projectId" => project_id})

      {page_before, _, _} =
        recording_flow("Page Before", "trigger.page", %{"spaceId" => space_id})

      # What a commit reads just after it lands, before the second pair arms.
      turn_armed = Live.activations(:turn)
      page_armed = Live.activations(:page)

      {turn_after, _, _} =
        recording_flow("Turn After", "trigger.turn", %{"projectId" => project_id})

      {page_after, _, _} =
        recording_flow("Page After", "trigger.page", %{"spaceId" => space_id})

      thread_id = "thread-armed-at-#{System.unique_integer([:positive])}"
      run_id = "run-armed-at-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => project_id, "title" => "Armed At"}}},
          {"run", run_id,
           %{"s" => %{"id" => run_id, "threadId" => thread_id, "status" => "completed"}}}
        ])

      parent = self()
      ref = make_ref()

      :telemetry.attach_many(
        "armed-at-#{inspect(ref)}",
        [[:hal_c2, :flows, :trigger_dispatched]],
        fn _event, _measurements, meta, _ -> send(parent, {ref, meta.kind}) end,
        nil
      )

      try do
        assert :ok == Flows.turn_finished(thread_id, run_id, "completed", armed: turn_armed)

        assert :ok ==
                 Flows.page_event(
                   %{
                     "type" => "page.changed",
                     "spaceId" => space_id,
                     "pageId" => page_id,
                     "kind" => "updated",
                     "title" => "Doc",
                     "revision" => "rev-1",
                     "changedAt" => "2026-01-02T03:04:05.000Z"
                   },
                   armed: page_armed
                 )

        # Both dispatched (and `Live.fire/2` answered for each) before telemetry.
        assert_receive {^ref, :turn}, 5_000
        assert_receive {^ref, :page}, 5_000
      after
        :telemetry.detach("armed-at-#{inspect(ref)}")
      end

      wait_runs(turn_before, 1)
      wait_runs(page_before, 1)
      assert runs(turn_after) == []
      assert runs(page_after) == []
    end

    # Regression (PR #2919 review): a run that ended before it started has no answer of
    # its own; the event says so rather than reading one by run id later.
    test "a run failed in preparation reaches turn triggers with an empty answer" do
      project_id = "proj-prep-answer-#{System.unique_integer([:positive])}"

      {watcher, _, _} =
        recording_flow("Prep Answer", "trigger.turn", %{"projectId" => project_id})

      thread_id = "thread-prep-answer-#{System.unique_integer([:positive])}"
      run_id = "run-prep-answer-#{System.unique_integer([:positive])}"

      # An assistant message the run would otherwise be read as having answered with.
      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => project_id, "title" => "Prep"}}},
          {"run", run_id,
           %{"s" => %{"id" => run_id, "threadId" => thread_id, "status" => "preparing"}}},
          {"message", "m-stale-#{run_id}",
           %{
             "s" => %{
               "id" => "m-stale-#{run_id}",
               "threadId" => thread_id,
               "runId" => run_id,
               "role" => "assistant",
               "text" => "not this run's answer"
             }
           }}
        ])

      assert :ok == HalC2.Orchestration.fail_prepared(thread_id, run_id, "failed")

      wait_runs(watcher, 1)
      assert state_value(watcher, "last")["runId"] == run_id
      assert state_value(watcher, "last")["text"] == ""
    end

    test "Claude normal wake turn completion preserves remaining queued wake_origins for subsequent wakes",
         %{tmp_dir: dir} do
      {:ok, %{"id" => flow_1}} = Flows.create("Claude Queued Wake Flow 1")
      {:ok, %{"id" => flow_2}} = Flows.create("Claude Queued Wake Flow 2")
      thread_id = "claude-queued-wakes-#{System.unique_integer([:positive])}"

      seed_active_turn(thread_id, "run-flow-1",
        run_extra: %{"ordinal" => 1, "status" => "completed"},
        user_extra: %{"flowId" => flow_1}
      )

      seed_active_turn(thread_id, "run-flow-2",
        run_extra: %{"ordinal" => 2, "status" => "completed"},
        user_extra: %{"flowId" => flow_2}
      )

      seed_active_turn(thread_id, "run-user-3",
        run_extra: %{"ordinal" => 3, "status" => "completed"},
        thread_extra: %{
          "activeRunId" => nil,
          "modelSelection" => %{"provider" => "claudeAgent", "model" => "claude-sonnet-4-6"}
        }
      )

      ensure_registry(HalC2.Claude.Registry)
      pid = start_supervised!({HalC2.Claude.ThreadRuntime, thread_id})

      # Two background tasks from different flow runs are tracked while idle.
      :sys.replace_state(pid, fn st ->
        %{
          st
          | session: :fake_session,
            turn: nil,
            last_ids: %{thread: thread_id, run: "run-user-3", instance: "claudeAgent"},
            last_run: "run-user-3",
            tasks: %{"task-bg-1" => "tool-bg-1", "task-bg-2" => "tool-bg-2"},
            work: %{
              "tool-bg-1" => %{
                sub: nil,
                item: nil,
                background: true,
                origin_run_id: "run-flow-1"
              },
              "tool-bg-2" => %{
                sub: nil,
                item: nil,
                background: true,
                origin_run_id: "run-flow-2"
              }
            }
        }
      end)

      # Both tasks finish before either follow-up wake runs, leaving state.work == %{} and
      # two queued origins in wake_origins.
      for {task_id, tool_id} <- [{"task-bg-1", "tool-bg-1"}, {"task-bg-2", "tool-bg-2"}] do
        send(
          pid,
          {:claude, :fake_session,
           {:message,
            %{
              "type" => "system",
              "subtype" => "task_notification",
              "task_id" => task_id,
              "tool_use_id" => tool_id,
              "status" => "completed",
              "summary" => "Done"
            }}}
        )
      end

      wait_until(fn ->
        st = :sys.get_state(pid)
        st.work == %{} and st.wake_origins == ["run-flow-1", "run-flow-2"]
      end)

      # Wake 1 arrives and finishes between turns, popping run-flow-1 and leaving [run-flow-2].
      send(
        pid,
        {:claude, :fake_session,
         {:message,
          %{
            "type" => "assistant",
            "message" => %{"content" => [%{"type" => "text", "text" => "Wake 1 done"}]}
          }}}
      )

      send(
        pid,
        {:claude, :fake_session,
         {:message, %{"type" => "result", "subtype" => "success", "is_error" => false}}}
      )

      wait_until(fn ->
        Streams.state(thread_id)
        |> StreamState.list("message")
        |> Enum.any?(&(&1["originRunId"] == "run-flow-1"))
      end)

      assert :sys.get_state(pid).wake_origins == ["run-flow-2"]

      # Run wake 1 through start_turn -> replay_wake -> end_turn/4 -> end_work/3 ("completed")
      # while state.work is empty: wake_origins must NOT be wiped.
      seed_active_turn(thread_id, "run-wake-1",
        run_extra: %{"ordinal" => 4, "status" => "starting"},
        thread_extra: %{
          "activeRunId" => "run-wake-1",
          "modelSelection" => %{"provider" => "claudeAgent", "model" => "claude-sonnet-4-6"}
        }
      )

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"run-attempt", "att-wake-1",
           %{
             "s" => %{
               "id" => "att-wake-1",
               "threadId" => thread_id,
               "runId" => "run-wake-1",
               "status" => "starting"
             }
           }},
          {"node", "node-wake-1",
           %{
             "s" => %{
               "id" => "node-wake-1",
               "threadId" => thread_id,
               "runId" => "run-wake-1",
               "attemptId" => "att-wake-1",
               "status" => "starting"
             }
           }},
          {"provider-thread", "pt-claude-queued-wakes",
           %{
             "s" => %{
               "id" => "pt-claude-queued-wakes",
               "threadId" => thread_id,
               "provider" => "claudeAgent",
               "status" => "active"
             }
           }}
        ])

      :ok =
        GenServer.call(
          pid,
          {:start_turn,
           %{
             wake: true,
             run_ordinal: 4,
             cwd: dir,
             model: "claude-sonnet-4-6",
             ids: %{
               driver: HalC2.Claude,
               instance: "claudeAgent",
               thread: thread_id,
               run: "run-wake-1",
               attempt: "att-wake-1",
               root_node: "node-wake-1",
               message: "msg-wake-1",
               provider_thread: "pt-claude-queued-wakes"
             }
           }}
        )

      after_wake_1 = :sys.get_state(pid)
      assert after_wake_1.turn == nil
      assert after_wake_1.work == %{}
      assert after_wake_1.wake_origins == ["run-flow-2"]

      # Wake 2 now arrives: it must pop run-flow-2 rather than falling back to run-wake-1.
      send(
        pid,
        {:claude, :fake_session,
         {:message,
          %{
            "type" => "assistant",
            "message" => %{"content" => [%{"type" => "text", "text" => "Wake 2 done"}]}
          }}}
      )

      wait_until(fn ->
        Streams.state(thread_id)
        |> StreamState.list("message")
        |> Enum.any?(&(&1["originRunId"] == "run-flow-2"))
      end)

      assert :sys.get_state(pid).wake_origins == []
    end

    test "Mcp.Tools.Pages resolves built-in and custom providerInstances via Settings without Environment.providers" do
      start_supervised!(HalC2.Settings)

      {:ok, _} =
        HalC2.Settings.put(
          %{
            "providerInstances" => %{
              "claude-work" => %{"driver" => "claudeAgent"},
              "codex-work" => %{"driver" => "codex"},
              "pi-work" => %{"driver" => "pi"}
            }
          },
          elem(HalC2.Settings.get(), 1)
        )

      {:ok, space} = Space.create("Custom Provider Instance Space")
      {:ok, page} = Space.create_page(space["id"], "Custom Provider Instance Doc")

      {flow_a, _ta, _wa} =
        recording_flow("Instance Flow A", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      {watcher, _tw, _ww} =
        recording_flow("Instance Watcher", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"]
        })

      {observer, _to, _wo} =
        recording_flow("Instance Observer", "trigger.page", %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "ignoreFlowWrites" => false
        })

      ensure_registry(HalC2.Claude.Registry)
      ensure_registry(HalC2.Codex.Registry)
      thread_id = "custom-instance-pages-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Streams.commit(thread_id, :thread, [
          {"thread", thread_id,
           %{"s" => %{"id" => thread_id, "projectId" => "proj-inst", "title" => "Instances"}}},
          {"message", "msg-flow-inst",
           %{
             "s" => %{
               "id" => "msg-flow-inst",
               "role" => "user",
               "text" => "flow",
               "flowId" => flow_a
             }
           }},
          {"run", "run-flow-inst",
           %{
             "s" => %{
               "id" => "run-flow-inst",
               "threadId" => thread_id,
               "userMessageId" => "msg-flow-inst",
               "status" => "completed",
               "ordinal" => 1
             }
           }},
          {"message", "msg-user-inst",
           %{"s" => %{"id" => "msg-user-inst", "role" => "user", "text" => "user"}}},
          {"run", "run-user-inst",
           %{
             "s" => %{
               "id" => "run-user-inst",
               "threadId" => thread_id,
               "userMessageId" => "msg-user-inst",
               "status" => "running",
               "ordinal" => 2
             }
           }}
        ])

      {:ok, claude_pid} = HalC2.Claude.ThreadRuntime.start_link(thread_id)
      {:ok, codex_pid} = HalC2.Codex.ThreadRuntime.start_link(thread_id)

      on_exit(fn ->
        stop_runtime(claude_pid)
        stop_runtime(codex_pid)
      end)

      codex_sub_args = %{
        "spaceId" => space["id"],
        "pageId" => page["id"],
        "kind" => "paragraph",
        "text" => "Codex subagent flow write"
      }

      :sys.replace_state(claude_pid, fn st ->
        %{
          st
          | turn: nil,
            work: %{
              "tool-claude-sub" => %{
                sub: %{
                  id: "node:subagent:claudeAgent:tool-claude-sub",
                  run: "run-flow-inst",
                  tools: %{"tu-claude-sub" => :tool}
                },
                item: nil,
                background: true,
                origin_run_id: "run-flow-inst"
              }
            }
        }
      end)

      :sys.replace_state(codex_pid, fn st ->
        Map.merge(st, %{
          turn: %{ids: %{run: "run-user-inst"}},
          subagents: %{
            "codex-sub-inst" => %{
              sub: %{run: "run-flow-inst"},
              done: false,
              origin_run_id: "run-flow-inst",
              mcp_calls: %{
                "call-codex-sub" => %{
                  tool: "hal_c2_page_block_insert",
                  arguments: codex_sub_args
                }
              }
            }
          }
        })
      end)

      # 1 & 2. Built-in "claudeAgent" and custom "claude-work" both resolve to Claude subagent.
      for {instance, idx} <- [{"claudeAgent", 1}, {"claude-work", 2}] do
        args = %{
          "spaceId" => space["id"],
          "pageId" => page["id"],
          "kind" => "paragraph",
          "text" => "Claude #{instance} write"
        }

        assert {:ok, _} =
                 HalC2.Mcp.Tools.Pages.run("hal_c2_page_block_insert", args, %{
                   thread_id: thread_id,
                   instance: instance,
                   row: %{"activeRunId" => "run-user-inst"},
                   tool_use_id: "tu-claude-sub",
                   tool_name: "hal_c2_page_block_insert",
                   tool_arguments: args
                 })

        _ = wait_runs(observer, idx)
        assert state_value(observer, "last")["originFlowId"] == flow_a
        assert state_value(observer, "last")["fromFlow"] == true
      end

      # 3 & 4. Built-in "codex" and custom "codex-work" both resolve to Codex subagent.
      for {instance, idx} <- [{"codex", 3}, {"codex-work", 4}] do
        assert {:ok, _} =
                 HalC2.Mcp.Tools.Pages.run("hal_c2_page_block_insert", codex_sub_args, %{
                   thread_id: thread_id,
                   instance: instance,
                   row: %{"activeRunId" => "run-user-inst"},
                   tool_use_id: nil,
                   tool_name: "hal_c2_page_block_insert",
                   tool_arguments: codex_sub_args
                 })

        _ = wait_runs(observer, idx)
        assert state_value(observer, "last")["originFlowId"] == flow_a
        assert state_value(observer, "last")["fromFlow"] == true
      end

      Process.sleep(80)
      assert runs(watcher) == []

      # 5. Custom "codex-work" user edit does NOT leak lingering idle Claude background work.
      codex_user_args = %{
        "spaceId" => space["id"],
        "pageId" => page["id"],
        "kind" => "paragraph",
        "text" => "Codex custom instance user write"
      }

      assert {:ok, _} =
               HalC2.Mcp.Tools.Pages.run("hal_c2_page_block_insert", codex_user_args, %{
                 thread_id: thread_id,
                 instance: "codex-work",
                 row: %{"activeRunId" => "run-user-inst"},
                 tool_use_id: nil,
                 tool_name: "hal_c2_page_block_insert",
                 tool_arguments: codex_user_args
               })

      _ = wait_runs(watcher, 1)
      assert state_value(watcher, "last")["originFlowId"] == nil
      refute state_value(watcher, "last")["fromFlow"]

      # 6. Custom "pi-work" resolves to "pi" and queries neither Claude nor Codex subagents.
      assert {:ok, _} =
               HalC2.Mcp.Tools.Pages.run("hal_c2_page_block_insert", codex_sub_args, %{
                 thread_id: thread_id,
                 instance: "pi-work",
                 row: %{"activeRunId" => "run-user-inst"},
                 tool_use_id: "tu-claude-sub",
                 tool_name: "hal_c2_page_block_insert",
                 tool_arguments: codex_sub_args
               })

      _ = wait_runs(watcher, 2)
      assert state_value(watcher, "last")["originFlowId"] == nil
      refute state_value(watcher, "last")["fromFlow"]
    end
  end

  defp ensure_registry(name) do
    if Process.whereis(name) == nil do
      start_supervised!({Registry, keys: :unique, name: name})
    end
  end

  defp wait_until(pred, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(pred, deadline)
  end

  defp do_wait_until(pred, deadline) do
    if pred.() do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("condition not met before timeout")
      else
        Process.sleep(15)
        do_wait_until(pred, deadline)
      end
    end
  end
end
