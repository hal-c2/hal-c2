defmodule HalC2.Flows.ControlTest do
  use ExUnit.Case, async: false

  alias HalC2.{Flows, ScheduledTasks, StreamState, Streams}
  alias HalC2.Flows.Nodes.{Filter, ForEach, Lock}
  alias HalC2.Flows.Run

  @moduletag :tmp_dir
  @moduletag capture_log: true

  # Every wait is for a message or a patch on a flow's stream; this only bounds a failing test.
  @wait 10_000

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :flow_node_types, HalC2.Test.FlowNodes.modules())

    on_exit(fn ->
      Application.delete_env(:hal_c2, :flow_node_types)
      Application.delete_env(:hal_c2, :flow_test_hold)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    start_supervised!(ScheduledTasks)
    start_supervised!(Flows.Supervisor)
    :ok
  end

  describe "for each" do
    test "hands on each item's result in the list's order" do
      config = %{
        "type" => "text.template",
        "config" => %{"template" => "N{{number}}"},
        "limit" => 3
      }

      items = for n <- 1..7, do: %{"number" => n}

      assert {:ok, %{"results" => results}} = ForEach.run(%{"items" => items}, config, ctx())
      assert results == Enum.map(1..7, &"N#{&1}")
    end

    test "fails with the first item that failed, naming it" do
      config = %{"type" => "test.fail"}

      assert {:error, "Item 1: It was made to fail."} =
               ForEach.run(%{"items" => [1, 2]}, config, ctx())
    end

    test "runs nothing over no items, and one item over a value that is not a list" do
      config = %{"type" => "text.template", "config" => %{"template" => "{{value}}"}}
      assert {:ok, %{"results" => []}} = ForEach.run(%{"items" => nil}, config, ctx())
      assert {:ok, %{"results" => ["x"]}} = ForEach.run(%{"items" => "x"}, config, ctx())
    end

    test "saves a node with no type yet, and refuses one that could never run" do
      assert :ok = ForEach.validate(%{})
      assert :ok = ForEach.validate(%{"type" => "someplugin.offNow"})
      assert :ok = ForEach.validate(%{"type" => "agent.run", "limit" => 4})

      for type <- ~w(trigger.manual proposal forEach aws.billing),
          do: assert({:error, _} = ForEach.validate(%{"type" => type}), type)

      for limit <- [0, 17, 1.5, "2"],
          do: assert({:error, _} = ForEach.validate(%{"limit" => limit}), inspect(limit))
    end
  end

  describe "lock" do
    test "a run waits for the key until its holder ends, however it ends" do
      parent = self()

      holder = spawn(fn -> Lock.hold("k") && send(parent, :held) && Process.sleep(:infinity) end)
      assert_receive :held, @wait

      waiter =
        spawn(fn ->
          Lock.hold("k", fn -> send(parent, :waiting) end)
          send(parent, :got_it)
        end)

      assert_receive :waiting, @wait
      assert Lock.holder("k") == holder

      # Another key does not wait.
      assert :ok = Lock.hold("other")

      Process.exit(holder, :kill)
      assert_receive :got_it, @wait
      refute Lock.holder("k") in [holder]
      refute Process.alive?(waiter) and Lock.holder("k") == waiter
    end

    # Regression guard: the wait sat in a bare `receive`, so a run waiting on a long-held
    # key stayed on old code and blocked the MC's release upgrades (`{:old_processes, M}`).
    test "a waiting run calls in by name as it wakes, and still takes the key at once" do
      parent = self()

      holder = spawn(fn -> Lock.hold("k") && send(parent, :held) && Process.sleep(:infinity) end)
      assert_receive :held, @wait

      # A global trace pattern sees only calls made by module name, which are what move
      # a process to new code.
      :erlang.trace_pattern({Lock, :await, 3}, true, [:global])
      on_exit(fn -> :erlang.trace_pattern({Lock, :await, 3}, false, [:global]) end)

      waiter =
        spawn(fn ->
          receive do: (:go -> :ok)
          Lock.hold("k", fn -> send(parent, :waiting) end, 10)
          send(parent, :got_it)
          receive do: (:done -> :ok)
        end)

      :erlang.trace(waiter, true, [:call])
      send(waiter, :go)

      assert_receive :waiting, @wait
      monitors = fn -> Process.info(waiter, :monitors) end

      # Once as it starts to wait, then again on each wake, keeping the one monitor.
      for _ <- 1..3, do: assert_receive({:trace, ^waiter, :call, {Lock, :await, _}}, @wait)
      assert {:monitors, [{:process, ^holder}]} = monitors.()
      assert Lock.holder("k") == holder

      Process.exit(holder, :kill)
      assert_receive :got_it, @wait
      assert Lock.holder("k") == waiter
      assert {:monitors, []} = monitors.()
      refute_received :waiting

      :erlang.trace(waiter, false, [:call])
      send(waiter, :done)
    end

    # Regression guard: a run waiting on a proposal after its lock lost the key with the
    # restart, so another run on the key went through while it went on.
    test "a run waiting on a proposal takes its keys again as it goes on after a restart" do
      Application.put_env(:hal_c2, :flow_test_hold, self())

      first = locked("First", ["proposal", "test.hold"])
      second = locked("Second", ["test.hold"])

      {:ok, %{"runId" => run}} =
        Flows.run_now(%{"flowId" => first.flow, "inputs" => %{"number" => 12}})

      await(first.flow, run, &Run.proposal_waits?/1)

      :ok = stop_supervised(Flows.Supervisor)
      start_supervised!(Flows.Supervisor)

      decided =
        Flows.decide_run(%{
          "flowId" => first.flow,
          "runId" => run,
          "nodeId" => first.nodes["proposal"],
          "decision" => "approved"
        })

      assert {:ok, _} = decided
      # Gone on past its lock again: it holds the key.
      assert_receive {:flow_held, ^run, held}, @wait

      {:ok, %{"runId" => other}} =
        Flows.run_now(%{"flowId" => second.flow, "inputs" => %{"number" => 12}})

      await(second.flow, other, &(&1["nodes"][second.lock]["status"] == "waiting"))
      send(held, :let_go)

      assert_receive {:flow_held, ^other, held}, @wait
      send(held, :let_go)
      assert await(second.flow, other, &(&1["status"] == "completed"))
    end
  end

  describe "lock keys" do
    # Regression guard: a blank key fell back to `{{value}}`, which a map value leaves
    # as it is, so every such run on the MC shared one key.
    test "a blank key is refused as it is saved, and a lock with none fails as it runs" do
      {:ok, %{"id" => flow}} = Flows.create("Keys")
      lock = node(flow, "lock")

      for key <- ["", "  "] do
        assert {:error, message} =
                 Flows.update_node(%{
                   "flowId" => flow,
                   "nodeId" => lock,
                   "config" => %{"key" => key}
                 })

        assert message =~ "key"
      end

      assert {:error, _} =
               Flows.add_node(%{
                 "flowId" => flow,
                 "type" => "lock",
                 "position" => %{"x" => 0, "y" => 0},
                 "config" => %{"key" => " "}
               })

      assert {:error, "The lock needs a key" <> _} =
               Lock.run(%{"value" => %{"number" => 12}}, %{}, ctx())
    end

    # Regression guard: a resumed run took its keys again without showing it waited,
    # so one blocked behind a new holder looked as if it were not waiting on anything.
    test "a resumed run whose key another holds now shows its lock waiting" do
      Application.put_env(:hal_c2, :flow_test_hold, self())
      first = locked("First", ["proposal", "test.hold"])

      {:ok, %{"runId" => run}} =
        Flows.run_now(%{"flowId" => first.flow, "inputs" => %{"number" => 12}})

      await(first.flow, run, &Run.proposal_waits?/1)

      # Its Live goes, and the key with it; another takes the key meanwhile.
      [{live, _}] = Registry.lookup(Flows.Registry, first.flow)
      ref = Process.monitor(live)
      Process.exit(live, :kill)
      assert_receive {:DOWN, ^ref, :process, _, _}, @wait

      parent = self()

      holder =
        spawn(fn -> Lock.hold("issue-12") && send(parent, :held) && Process.sleep(:infinity) end)

      assert_receive :held, @wait

      assert {:ok, _} =
               Flows.decide_run(%{
                 "flowId" => first.flow,
                 "runId" => run,
                 "nodeId" => first.nodes["proposal"],
                 "decision" => "approved"
               })

      await(first.flow, run, &(&1["nodes"][first.lock]["status"] == "waiting"))
      refute_received {:flow_held, ^run, _}

      Process.exit(holder, :kill)
      assert_receive {:flow_held, ^run, held}, @wait
      send(held, :let_go)

      ended = await(first.flow, run, &(&1["status"] == "completed"))
      assert ended["nodes"][first.lock]["status"] == "completed"
    end
  end

  describe "filter" do
    test "keeps the items whose field is or holds the value, by a path into them" do
      items = [
        %{"labels" => ["bug"], "user" => %{"login" => "a"}},
        %{"labels" => ["docs"], "user" => %{"login" => "b"}},
        %{"labels" => [], "user" => %{"login" => "a"}}
      ]

      [bug, _docs, unlabelled] = items
      kept = fn config -> Filter.run(%{"value" => items}, config, %{}) end

      assert {:ok, %{"kept" => [^bug]}} = kept.(%{"field" => "labels", "equals" => "bug"})

      assert {:ok, %{"kept" => [^bug, ^unlabelled]}} =
               kept.(%{"field" => "user.login", "equals" => "a"})

      assert {:ok, %{"kept" => [_, _]}} = kept.(%{"field" => "labels"})
      assert {:ok, %{}} == kept.(%{"field" => "labels", "equals" => "wontfix"})
    end

    test "passes a value that is not a list on when it matches, and nothing when not" do
      assert {:ok, %{"kept" => 12}} = Filter.run(%{"value" => 12}, %{"equals" => "12"}, %{})
      assert {:ok, %{}} == Filter.run(%{"value" => 13}, %{"equals" => "12"}, %{})
    end
  end

  defp ctx,
    do: %{flow_id: "f", run_id: "r", node_id: "each", trigger: nil, waiting: fn -> :ok end}

  # A manual trigger feeding a lock on `issue-{{number}}`, then `steps` in a line.
  defp locked(name, steps) do
    {:ok, %{"id" => flow}} = Flows.create(name)
    trigger = node(flow, "trigger.manual")
    lock = node(flow, "lock", %{"key" => "issue-{{number}}"})
    wire(flow, trigger, "event", lock, "value")

    {nodes, _} =
      Enum.reduce(steps, {%{}, {lock, "value"}}, fn type, {nodes, {from, port}} ->
        id = node(flow, type)
        wire(flow, from, port, id, "value")
        {Map.put(nodes, type, id), {id, if(type == "proposal", do: "approved", else: "value")}}
      end)

    %{flow: flow, lock: lock, nodes: nodes}
  end

  defp node(flow_id, type, config \\ %{}) do
    {:ok, node} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => type,
        "position" => %{"x" => 0, "y" => 0},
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

  # The run once `done?` holds for it, as the flow's stream says.
  defp await(flow_id, run_id, done?) do
    stream = Flows.stream_id(flow_id)
    :ok = Streams.watch(stream, self())
    deadline = System.monotonic_time(:millisecond) + @wait
    await(stream, run_id, done?, deadline)
  end

  defp await(stream, run_id, done?, deadline) do
    run = StreamState.get(Streams.state(stream), "flowRun")[run_id]

    if run && done?.(run) do
      run
    else
      receive do
        {:hal_c2_stream, ^stream, _} -> await(stream, run_id, done?, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          flunk("the run did not get there: #{inspect(run)}")
      end
    end
  end
end
