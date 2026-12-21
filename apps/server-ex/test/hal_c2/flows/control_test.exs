defmodule HalC2.Flows.ControlTest do
  use ExUnit.Case, async: false

  alias HalC2.{Flows, ScheduledTasks, StreamState, Streams}
  alias HalC2.Flows.Nodes.{Filter, ForEach, Lock}
  alias HalC2.Flows.{Live, Run}
  alias HalC2.Test.CallTrace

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

    # Regression guard: an item ran in a task linked to the run, so one that raised took
    # the run down with it instead of failing its node.
    test "an item that raises fails as its item, and the caller goes on" do
      assert {:error, "Item 1: It broke."} =
               ForEach.run(%{"items" => [1, 2]}, %{"type" => "test.raise"}, ctx())
    end

    # Regression (#2940): an item's catch took the stop its run's end sent it in the
    # middle of the item's git, so the item ended as if it had failed, not stopped.
    test "an item whose run stops during its git ends with the stop" do
      Application.put_env(:hal_c2, :flow_node_types, [HalC2.Test.FlowNodes.InGit])
      Application.put_env(:hal_c2, :flow_test_hold, self())
      test = self()

      # The run waits to be traced, so every process under it, the item and its git
      # included, tells this test how it ended, however early that was.
      run =
        spawn(fn ->
          receive do: (:go -> :ok)
          send(test, {:ran, ForEach.run(%{"items" => [1]}, %{"type" => "test.inGit"}, ctx())})
        end)

      session = :trace.session_create(__MODULE__, self(), [])
      on_exit(fn -> :trace.session_destroy(session) end)
      :trace.process(session, run, true, [:procs, :set_on_spawn])
      send(run, :go)
      assert_receive {:in_git, "r", item}, @wait

      Process.exit(run, :shutdown)

      assert_receive {:trace, ^item, :exit, reason}, @wait
      assert reason == :shutdown, "The item ended with #{inspect(reason)}: #{inspect(ended())}"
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

      for type <- ~w(trigger.manual proposal forEach lock aws.billing),
          do: assert({:error, _} = ForEach.validate(%{"type" => type}), type)

      for limit <- [0, 17, 1.5, "2"],
          do: assert({:error, _} = ForEach.validate(%{"limit" => limit}), inspect(limit))
    end
  end

  describe "lock" do
    test "a run waits for the key until its holder ends, however it ends" do
      holder = holding(["k"])
      waiter = holding([])

      take(waiter, "k")
      assert_receive {:waiting, ^waiter}, @wait
      assert Lock.holder("k") == holder

      # Another key does not wait.
      assert :ok = Lock.hold("other")

      Process.exit(holder, :kill)
      assert_receive {:took, ^waiter, :ok}, @wait
      assert Lock.holder("k") == waiter
    end

    test "a run that would wait on a run waiting on it fails its lock, naming the keys" do
      first = holding(["a"])
      second = holding(["b"])

      take(first, "b")
      assert_receive {:waiting, ^first}, @wait

      take(second, "a")
      assert_receive {:took, ^second, {:error, message}}, @wait

      assert message ==
               "Waiting for a would never end: the run holding it waits for b, " <>
                 "which this run holds."

      # It holds what it held, and nothing more; the other waits on.
      assert {Lock.holder("a"), Lock.holder("b")} == {first, second}
      refute_received {:took, ^first, _}

      # Round three runs, each holding one key and wanting the next.
      third = holding(["c"])
      take(second, "c")
      assert_receive {:waiting, ^second}, @wait

      take(third, "a")
      assert_receive {:took, ^third, {:error, message}}, @wait

      assert message ==
               "Waiting for a would never end: the run holding it waits for b, " <>
                 "whose holder waits for c, which this run holds."

      # The loop gone, the waits end as the holders do.
      Process.exit(third, :kill)
      assert_receive {:took, ^second, :ok}, @wait
      Process.exit(second, :kill)
      assert_receive {:took, ^first, :ok}, @wait
      assert Lock.holder("b") == first
    end

    # Regression guard: the wait sat in a bare `receive`, so a run waiting on a long-held
    # key stayed on old code and blocked the MC's release upgrades (`{:old_processes, M}`).
    test "a waiting run calls in by name as it wakes, and still takes the key at once" do
      parent = self()
      holder = holding(["k"])

      # A global trace pattern sees only calls made by module name, which are what move
      # a process to new code.
      CallTrace.calls({Lock, :await, 3}, [[:_, :_, :_]])

      waiter =
        spawn(fn ->
          receive do: (:go -> :ok)
          Lock.hold("k", fn -> send(parent, :waiting) end, 10)
          send(parent, :got_it)
          receive do: (:done -> :ok)
        end)

      on_exit(fn -> Process.exit(waiter, :kill) end)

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

      send(waiter, :done)
    end

    # Regression guard: a run waiting on another's key sat in a loop on the run's own
    # code, so a long-held key held back the MC's release upgrades.
    test "a run waiting on a key holds no process on the code it waits in" do
      holder = holding(["issue-12"])
      waiter = locked("Waiter", [])

      {:ok, %{"runId" => run}} =
        Flows.run_now(%{"flowId" => waiter.flow, "inputs" => %{"number" => 12}})

      await(waiter.flow, run, &(&1["nodes"][waiter.lock]["status"] == "waiting"))
      [{pid, _}] = Registry.lookup(Flows.Registry, {:run, waiter.flow, run})
      # It shows the lock waiting before it parks, so it may still be on its way there.
      hibernated(pid)

      for module <- [Run, Lock] do
        {^module, binary, file} = :code.get_object_code(module)
        {:module, ^module} = :code.load_binary(module, file, binary)

        old =
          for p <- Process.list(),
              :erlang.check_process_code(p, module),
              do: {if(p == pid, do: {:run, p}, else: p), Process.info(p, :current_stacktrace)}

        assert old == [], "Still on the old #{inspect(module)}: #{inspect(old, pretty: true)}"
        assert :code.soft_purge(module)
      end

      Process.exit(holder, :kill)
      assert await(waiter.flow, run, &(&1["status"] == "completed"))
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

    test "classifies absent peer RPC errors as nil and timeouts/unexpected errors as failures" do
      pid = self()

      # Expected peer-absent errors are treated as no holder / not waiting.
      assert Lock.classify_remote_holders([
               {:ok, nil},
               {:error, {:erpc, :noconnection}},
               {:error, {:exception, :undef, []}},
               {:exit, {:exception, :noproc}},
               {:error, {:erpc, :noproc}}
             ]) == {:ok, nil}

      # Timeouts and unexpected errors fail closed unless another peer holds the key.
      assert Lock.classify_remote_holders([{:error, {:erpc, :timeout}}, {:ok, nil}]) ==
               {:error, {:erpc, :timeout}}

      assert Lock.classify_remote_holders([{:error, {:erpc, :timeout}}, {:ok, pid}]) == {:ok, pid}

      assert Lock.classify_waits_error(:error, {:erpc, :noconnection}) == {:ok, nil}
      assert Lock.classify_waits_error(:error, {:exception, :undef, []}) == {:ok, nil}
      assert Lock.classify_waits_error(:exit, {:exception, :noproc}) == {:ok, nil}
      assert Lock.classify_waits_error(:error, {:erpc, :noproc}) == {:ok, nil}
      assert Lock.classify_waits_error(:exit, :noproc) == {:ok, nil}

      assert Lock.classify_waits_error(:error, {:erpc, :timeout}) == {:error, {:erpc, :timeout}}
      assert Lock.classify_waits_error(:error, :badarg) == {:error, :badarg}
    end

    test "fails closed without granting the lock or leaking wait state on RPC timeout" do
      # 1. Timeout checking remote_holder must NOT grant the lock locally.
      rpc_holder_timeout = %{
        peers: fn -> [:peer@host] end,
        remote_holder: fn _key, _peers -> {:error, {:erpc, :timeout}} end,
        waits_for: fn _pid -> {:ok, nil} end
      }

      assert {:error, message} =
               Lock.acquire_or_wait_cluster("fail-closed-1", [], rpc_holder_timeout)

      assert message =~ "Could not verify cluster lock for fail-closed-1"
      assert Lock.local_holder("fail-closed-1") == nil
      assert Lock.local_waits(self()) == nil

      # 2. Timeout checking waits_for during deadlock detection must fail closed and clear waits.
      holder = holding(["fail-closed-2"])

      rpc_waits_timeout = %{
        peers: fn -> [:peer@host] end,
        remote_holder: fn _key, _peers -> {:ok, nil} end,
        waits_for: fn ^holder -> {:error, {:erpc, :timeout}} end
      }

      assert {:error, message} =
               Lock.acquire_or_wait_cluster("fail-closed-2", [], rpc_waits_timeout)

      assert message =~ "Could not verify cluster lock for fail-closed-2"
      assert Lock.local_holder("fail-closed-2") == holder
      assert Lock.local_waits(self()) == nil
      Process.exit(holder, :kill)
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
      stop_live(first.flow)

      holder = holding(["issue-12"])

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

    # Regression guard: a resumed run that could not take a key again failed only that
    # lock, while what the lock had let through still fed on, so an approved proposal
    # below it went on to its step without the key.
    test "what waits below a lock a resumed run cannot take again does not run" do
      Application.put_env(:hal_c2, :flow_test_hold, self())
      {:ok, %{"id" => flow}} = Flows.create("Below")
      trigger = node(flow, "trigger.manual")
      first = node(flow, "lock", %{"key" => "first-{{number}}"})
      second = node(flow, "lock", %{"key" => "second-{{number}}"})
      template = node(flow, "text.template", %{"template" => "Fix {{number}}"})
      proposal = node(flow, "proposal")
      step = node(flow, "test.hold")
      wire(flow, trigger, "event", first, "value")
      wire(flow, first, "value", second, "value")
      wire(flow, second, "value", template, "variables")
      wire(flow, template, "text", proposal, "value")
      wire(flow, proposal, "approved", step, "value")

      {:ok, %{"runId" => run}} =
        Flows.run_now(%{"flowId" => flow, "inputs" => %{"number" => 12}})

      await(flow, run, &Run.proposal_waits?/1)
      stop_live(flow)

      # Another run holds the second key and waits for the first, which its holder
      # gives up without ending: free, but still waited on.
      giver = holding(["first-12"])
      other = holding(["second-12"])
      take(other, "first-12")
      assert_receive {:waiting, ^other}, @wait
      send(giver, {:give_up, "first-12"})
      assert_receive {:gave_up, ^giver}, @wait

      decide(%{flow: flow, run: run, proposal: proposal})

      ended = await(flow, run, &(&1["status"] in ~w(completed failed)))
      assert ended["status"] == "failed"
      assert ended["nodes"][second]["status"] == "failed"
      assert ended["nodes"][second]["error"] =~ "would never end"
      assert ended["nodes"][template]["status"] == "completed"

      for id <- [proposal, step],
          do: assert(ended["nodes"][id]["status"] == "skipped", id)

      refute_received {:flow_held, ^run, _}
    end

    # Regression guard: what a resumed run cut off below a lock it could not take again
    # was cut off only in memory, so a run restarted once more while a proposal waited
    # fed it on, and a step below the lock ran without its key.
    test "what a lock a resumed run lost let through stays cut off over another restart" do
      Application.put_env(:hal_c2, :flow_test_hold, self())
      {:ok, %{"id" => flow}} = Flows.create("Twice")
      # The proposal comes before the step in the run's order, which goes by place.
      trigger = node(flow, "trigger.manual", %{}, 0)
      first = node(flow, "lock", %{"key" => "first-{{number}}"}, 1)
      second = node(flow, "lock", %{"key" => "second-{{number}}"}, 2)
      template = node(flow, "text.template", %{"template" => "Fix {{number}}"}, 3)
      proposal = node(flow, "proposal", %{}, 4)
      step = node(flow, "test.hold", %{}, 5)
      wire(flow, trigger, "event", first, "value")
      wire(flow, first, "value", second, "value")
      wire(flow, second, "value", template, "variables")
      wire(flow, trigger, "event", proposal, "value")
      wire(flow, template, "text", step, "value")

      {:ok, %{"runId" => run}} =
        Flows.run_now(%{"flowId" => flow, "inputs" => %{"number" => 12}})

      await(flow, run, &Run.proposal_waits?/1)
      stop_live(flow)

      # As before, the second key cannot be taken again; the proposal waits on.
      giver = holding(["first-12"])
      other = holding(["second-12"])
      take(other, "first-12")
      assert_receive {:waiting, ^other}, @wait
      send(giver, {:give_up, "first-12"})
      assert_receive {:gave_up, ^giver}, @wait
      Live.ensure(flow)

      await(flow, run, &(&1["nodes"][second]["status"] == "failed" and Run.proposal_waits?(&1)))

      # Restarted again, with every key free.
      stop_live(flow)
      for pid <- [giver, other], do: Process.exit(pid, :kill)
      decide(%{flow: flow, run: run, proposal: proposal})

      ended =
        await(
          flow,
          run,
          &(&1["status"] in ~w(completed failed) or
              &1["nodes"][step]["status"] in ~w(running waiting))
        )

      assert ended["nodes"][step]["status"] == "skipped"
      assert ended["status"] == "failed"
      assert ended["nodes"][second]["status"] == "failed"
      assert ended["nodes"][template]["status"] == "completed"
      assert ended["nodes"][proposal]["status"] == "completed"
      refute_received {:flow_held, ^run, _}
    end

    # Regression guard: the cut below a lock a resumed run lost went along every edge,
    # so a node fed only past a branch it did not take was cut off too, and a step
    # below that node was skipped although nothing it had came from the lock.
    test "what a lost lock let through is cut off only along the branches it took" do
      Application.put_env(:hal_c2, :flow_test_hold, self())
      {:ok, %{"id" => flow}} = Flows.create("Branches")
      trigger = node(flow, "trigger.manual", %{}, 0)
      first = node(flow, "lock", %{"key" => "first-{{number}}"}, 1)
      second = node(flow, "lock", %{"key" => "second-{{number}}"}, 2)
      rejected = node(flow, "proposal", %{}, 3)
      template = node(flow, "text.template", %{"template" => "Fix {{number}}"}, 4)
      waits = node(flow, "proposal", %{}, 5)
      step = node(flow, "test.hold", %{}, 6)
      # Past the branch the proposal took, which the cut goes along.
      went = node(flow, "text.template", %{"template" => "Not {{number}}"}, 4)
      below = node(flow, "text.template", %{"template" => "{{text}}"}, 7)
      wire(flow, trigger, "event", first, "value")
      wire(flow, first, "value", second, "value")
      wire(flow, second, "value", rejected, "value")
      wire(flow, rejected, "rejected", went, "variables")
      wire(flow, went, "text", below, "variables")
      # The template is fed by the trigger, and past the rejected proposal's approval.
      wire(flow, rejected, "approved", template, "variables")
      wire(flow, trigger, "event", template, "variables")
      wire(flow, trigger, "event", waits, "value")
      wire(flow, template, "text", step, "value")

      {:ok, %{"runId" => run}} =
        Flows.run_now(%{"flowId" => flow, "inputs" => %{"number" => 12}})

      await(flow, run, &Run.proposal_waits?/1)

      assert {:ok, _} =
               Flows.decide_run(%{
                 "flowId" => flow,
                 "runId" => run,
                 "nodeId" => rejected,
                 "decision" => "rejected"
               })

      await(flow, run, &(&1["nodes"][waits]["status"] == "waiting" and Run.proposal_waits?(&1)))
      stop_live(flow)

      # The second key cannot be taken again, as in the tests above.
      giver = holding(["first-12"])
      other = holding(["second-12"])
      take(other, "first-12")
      assert_receive {:waiting, ^other}, @wait
      send(giver, {:give_up, "first-12"})
      assert_receive {:gave_up, ^giver}, @wait
      Live.ensure(flow)

      await(flow, run, &(&1["nodes"][second]["status"] == "failed" and Run.proposal_waits?(&1)))

      # Restarted again, so the cut is made once more from the failed lock.
      stop_live(flow)
      for pid <- [giver, other], do: Process.exit(pid, :kill)
      decide(%{flow: flow, run: run, proposal: waits})

      assert_receive {:flow_held, ^run, held}, @wait
      send(held, :let_go)

      ended = await(flow, run, &(&1["status"] in ~w(completed failed)))
      assert ended["status"] == "failed"
      assert ended["nodes"][second]["status"] == "failed"
      assert ended["nodes"][rejected]["status"] == "completed"
      assert ended["nodes"][template]["status"] == "completed"
      assert ended["nodes"][step]["status"] == "completed"
      assert ended["nodes"][went]["status"] == "completed"
      assert ended["nodes"][below]["status"] == "skipped"
    end

    # Regression guard: a resumed run took its keys again in the order its receipt's map
    # held them, so a run that took them in the flow's order waited on it, each holding
    # what the other wanted.
    test "a resumed run takes its keys again in the order the flow takes them" do
      {both, other, held} = crossed()
      decide(both)

      # It waits for the first key, holding neither: the other run can take the second.
      await(both.flow, both.run, &(&1["nodes"][both.first]["status"] == "waiting"))
      send(held, :let_go)

      assert await(other.flow, other.run, &(&1["status"] in ~w(completed failed)))["status"] ==
               "completed"

      assert await(both.flow, both.run, &(&1["status"] == "completed"))
    end

    # Regression guard: a run stopped again while it waited to take a key again showed
    # its lock waiting, which the next resume took for a lock that had never run.
    test "a run stopped again as it takes its keys again goes on as before" do
      {both, other, held} = crossed()
      decide(both)

      shown = await(both.flow, both.run, &(&1["nodes"][both.first]["status"] == "waiting"))
      started = shown["nodes"][both.first]["startedAt"]
      stop_live(both.flow)
      Live.ensure(both.flow)

      send(held, :let_go)

      assert await(other.flow, other.run, &(&1["status"] in ~w(completed failed)))["status"] ==
               "completed"

      ended = await(both.flow, both.run, &(&1["status"] == "completed"))
      assert ended["nodes"][both.first]["startedAt"] == started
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

    # Regression guard: a path through a list gave a list of what each item had, so items
    # none of which had the field still matched (`[nil]` was there).
    test "looks into each item of a list on the path, and finds the field only where it is" do
      named = %{"labels" => [%{"name" => "bug"}]}
      items = [named, %{"labels" => [%{"color" => "red"}]}, %{"labels" => []}]
      kept = fn config -> Filter.run(%{"value" => items}, config, %{}) end

      assert {:ok, %{"kept" => [^named]}} = kept.(%{"field" => "labels.name"})
      assert {:ok, %{"kept" => [^named]}} = kept.(%{"field" => "labels.name", "equals" => "bug"})
      assert {:ok, %{}} == kept.(%{"field" => "labels.name", "equals" => "red"})
    end

    test "passes a value that is not a list on when it matches, and nothing when not" do
      assert {:ok, %{"kept" => 12}} = Filter.run(%{"value" => 12}, %{"equals" => "12"}, %{})
      assert {:ok, %{}} == Filter.run(%{"value" => 13}, %{"equals" => "12"}, %{})
    end
  end

  defp ctx,
    do: %{flow_id: "f", run_id: "r", node_id: "each", trigger: nil, waiting: fn -> :ok end}

  # A process standing in for a run: it holds `keys`, then takes each key it is sent
  # (`take/2`), telling the test `{:waiting, pid}` as it starts to wait and
  # `{:took, pid, answer}` once it has an answer, or gives a key up without ending
  # (`{:give_up, key}`), which a run never does: its waiters wait on. It goes as the
  # test ends.
  defp holding(keys) do
    parent = self()

    pid =
      spawn(fn ->
        for key <- keys, do: :ok = Lock.hold(key)
        send(parent, {:holding, self()})
        taking(parent)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:holding, ^pid}, @wait
    pid
  end

  defp taking(parent) do
    receive do
      {:take, key} ->
        answer = Lock.hold(key, fn -> send(parent, {:waiting, self()}) end)
        send(parent, {:took, self(), answer})
        taking(parent)

      {:give_up, key} ->
        :ok = Registry.unregister(HalC2.Flows.Locks, key)
        send(parent, {:gave_up, self()})
        taking(parent)
    end
  end

  defp take(pid, key), do: send(pid, {:take, key})

  # A flow taking two keys, `first-{{number}}` then `second-{{number}}`, before a
  # proposal. Its locks' ids sort the other way round, as a map of them hands them on.
  defp both_locks do
    {:ok, %{"id" => flow}} = Flows.create("Both")
    trigger = node(flow, "trigger.manual")
    [second, first] = Enum.sort([node(flow, "lock"), node(flow, "lock")])
    proposal = node(flow, "proposal")

    for {id, key} <- [{first, "first-{{number}}"}, {second, "second-{{number}}"}] do
      {:ok, _} =
        Flows.update_node(%{"flowId" => flow, "nodeId" => id, "config" => %{"key" => key}})
    end

    wire(flow, trigger, "event", first, "value")
    wire(flow, first, "value", second, "value")
    wire(flow, second, "value", proposal, "value")
    %{flow: flow, first: first, second: second, proposal: proposal}
  end

  # A flow taking `first-{{number}}`, holding (`test.hold`), then `second-{{number}}`.
  defp other_way do
    {:ok, %{"id" => flow}} = Flows.create("Other way")
    trigger = node(flow, "trigger.manual")
    first = node(flow, "lock", %{"key" => "first-{{number}}"})
    hold = node(flow, "test.hold")
    second = node(flow, "lock", %{"key" => "second-{{number}}"})
    wire(flow, trigger, "event", first, "value")
    wire(flow, first, "value", hold, "value")
    wire(flow, hold, "value", second, "value")
    %{flow: flow}
  end

  # Runs `both_locks/0` to its proposal and stops its Live, which lets its keys go, then
  # runs `other_way/0`, which takes the first key and holds. Answers both, with their
  # runs, and the other's holder to let go.
  defp crossed do
    Application.put_env(:hal_c2, :flow_test_hold, self())
    both = both_locks()
    other = other_way()

    {:ok, %{"runId" => run}} =
      Flows.run_now(%{"flowId" => both.flow, "inputs" => %{"number" => 12}})

    await(both.flow, run, &Run.proposal_waits?/1)
    stop_live(both.flow)

    {:ok, %{"runId" => other_run}} =
      Flows.run_now(%{"flowId" => other.flow, "inputs" => %{"number" => 12}})

    assert_receive {:flow_held, ^other_run, held}, @wait
    {Map.put(both, :run, run), Map.put(other, :run, other_run), held}
  end

  defp decide(both) do
    assert {:ok, _} =
             Flows.decide_run(%{
               "flowId" => both.flow,
               "runId" => both.run,
               "nodeId" => both.proposal,
               "decision" => "approved"
             })
  end

  # Kills the flow's Live, and the run it runs with it, waiting until it is gone.
  defp stop_live(flow) do
    [{live, _}] = Registry.lookup(Flows.Registry, flow)
    ref = Process.monitor(live)
    Process.exit(live, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, @wait
  end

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

  defp node(flow_id, type, config \\ %{}, y \\ 0) do
    {:ok, node} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => type,
        "position" => %{"x" => 0, "y" => y},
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

  # Once `pid` sleeps in `:erlang.hibernate/3`, parked with an empty stack, as its
  # scheduler reports it going out there. Being `:waiting` is not enough: a process waits
  # inside every call or receive on its way, with that code on its stack (hal-c2#2814).
  defp hibernated(pid) do
    session = :trace.session_create(__MODULE__, self(), [])
    :trace.process(session, pid, true, [:running])

    # Traced first and looked at after, so a hibernation either side of the trace is seen.
    unless Process.info(pid, :current_function) == {:current_function, {:erlang, :hibernate, 3}} do
      receive do
        {:trace, ^pid, :out, {:erlang, :hibernate, 3}} -> :ok
      after
        @wait -> flunk("The run did not park: #{inspect(Process.info(pid, :current_stacktrace))}")
      end
    end

    :trace.session_destroy(session)
  end

  # What the run answered and how each process traced under it ended, as far as this
  # test has heard.
  defp ended do
    receive do
      {:ran, result} -> [{:ran, result} | ended()]
      {:trace, pid, :exit, reason} -> [{pid, reason} | ended()]
    after
      0 -> []
    end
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
