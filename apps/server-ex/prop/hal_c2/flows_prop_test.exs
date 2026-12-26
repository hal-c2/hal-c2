defmodule HalC2.FlowsPropTest do
  @moduledoc """
  A flow's stream (`HalC2.Flows`) against a model of its nodes and edges: nodes are
  added and removed, ports connected and disconnected, and the flow's streams restart,
  which reads everything back from disk. After each command the graph in the stream
  matches the model, and `HalC2.Flows.Graph.problems/2` finds nothing: no edge names a
  node or port that is not there, every edge type-checks, no two edges join the same
  ports and no edges make a loop. A connect the model refuses is refused for the same
  reason (`node`, `port`, `type` or `cycle`); one it takes adds an edge beside any
  already on that input, and connecting the same ports again adds nothing.

  The second property is the trigger receipt: whatever the order of fires, restarts of
  the flows' processes, bursts of more than twenty other runs (which prune the runs
  before them) and days passing within a receipt's week, a key always answers the run
  it first started, and distinct keys start distinct runs.

  The third is run gating, over random graphs of two triggers and steps with required
  and optional inputs, one trigger fired: the fired trigger completes and the other is
  skipped; a step runs when each required input has a feeder that completed and, when
  edges come into it, one of them did, and is skipped otherwise; a required input
  nothing is connected to fails the step; and a step that ran got a value on exactly
  the inputs whose feeders completed.

  The fourth is runs against what stops around them, over fires from two sources, runs
  let go, the flow's `HalC2.Flows.Live` crashing or killed outright, and the flows'
  processes restarting: a trigger joins the queued run of its own source and no other;
  a Live that goes takes its run's task with it; what a crashed Live ran and queued ends
  failed as it goes; what a killed one left ends failed once the next takes the flow
  over, or the flows restart; and after a restart nothing shows as going and the flow,
  which is on, has its Live again.

  The fifth is the one wait a restart keeps: a run waiting on a proposal, through the
  flows' processes restarting, its Live crashing or killed, and the proposal edited to
  apply without asking, waits on until a person decides, and holds no process on the
  flows' code as it waits: its process, if it has one, is parked with no frame of
  `HalC2.Flows.Run` or the proposal's node on its stack, which is what lets a release
  upgrade purge them. Then it goes on exactly once, decided as the processes run or as
  they restart, the decision racing the take-over for the run, down the branch they chose, with the value it was given whole, and a second decision
  is refused. A run cancelled while it waits, with its Live there or gone, stays
  cancelled: no restart or decision takes it up again. Beside the proposal, two
  locks in a line let a template through to a probe that waits below it; a resume that
  cannot take the second lock's key again fails it, and from then on, over any more
  restarts, what it let through stays completed but feeds nothing: the probe below it
  never runs, and the run ends failed. The cut goes only along the branches taken: a
  filter below the second lock keeps nothing, and a template fed by the trigger and
  past that filter feeds a probe that runs either way.

  Beside it, runs of one flow each waiting on a proposal, fired, decided, restarted,
  crashed and killed around in any order: a run waiting on a person does not hold back
  the flow's next one, so every run fired and not yet decided waits on its proposal at
  once, holding no process on the flows' code, after each step and across every
  restart; and each goes on exactly once, down the branch decided for it, decided as
  the processes run or as they restart.

  And a flow kept or not keeping its trigger's values, its run waiting on a proposal
  through restarts, crashes, kills and reloads: a flow that does not keep them never
  has the trigger's value in its run's outputs, checkpoint or receipt, nor any text a
  template or an effect built from it. Its run goes on with each whole while its process
  holds it; once a restart, crash or kill took the process, it goes on with the value
  its trigger reads again, and the text templates build from it again, only when that is
  the value it fired with. An effect's text is gone with the process either way, as it
  never runs twice, and what reads it fails, but its count, which its type says carries
  nothing, is still read. Where the trigger reads nothing or something else, the run
  ends failed, and every node that reads a value or a text built from it says the flow
  does not keep its trigger's values, as do the tool answer that answered with the value
  before the run waited and the locks keyed by either, whose nodes below get nothing,
  the proposal among them. A flow that keeps them waits on as the fifth does.

  The sixth is a for each (`HalC2.Flows.Nodes.ForEach`) whose items are let go in any
  order: no more than its limit are ever going at once, and as many as it allows are;
  no item starts twice; and it answers every item's result in the list's order, or
  fails naming the first item in that order that failed.

  The seventh is a lock (`HalC2.Flows.Nodes.Lock`) on three keys, over runs that
  arrive, take more keys, end and are killed: no two runs ever hold one key, a run waits
  only while another holds its key, and a holder that goes, however it goes, lets one
  run waiting on its key through. A run whose wait would close a loop of runs each
  waiting on the next's key is refused instead, holding what it held, and only then:
  no loop of waits ever forms. Two runs taking keys at the same moment come to what
  one of them taking its key after the other would: of two closing a loop at once,
  exactly one is refused, and the other waits.

  The eighth is a paid node's floor (`HalC2.Flows.Meter`), over runs fired by a
  schedule, by hand and by an agent's tool, each asking to bill a few requests, the
  clock moving on, and the flows' processes and streams restarting: in no window are
  more requests billed than the budget; a run nobody asked for first bills no sooner
  than the interval after the node last began billing; and each run bills exactly as
  many requests as a model of the floor allows.

  The ninth is an agent's wait in a process of its own (`AgentRun.await/4`), as a run
  without a place to park waits on its turn, wrapped in a catch as callers wrap a node,
  over its thread changing, its turn ending and the run's process stopping, for any
  reason, in any order: it answers how its turn ended once it ended, unless its run
  stopped first, and then it ends with the run's reason and nothing around it goes on
  (hal-c2/hal-c2#2885).

  Beside it, an agent's tools on two flows, called, renamed and let go in any order: a
  call reaches the first flow by id offering its name, or answers nothing when none
  does; it runs at once on a flow with nothing going and otherwise waits behind what is;
  and a call that waited runs only while its flow's tool still has the name it was
  called by, failing without running anything once it was renamed.

  The tenth and eleventh are the turn and page triggers (`HalC2.Flows.Nodes.Turn` and
  `HalC2.Flows.Nodes.Page`), over random streams of events and restarts of the flows'
  processes: project/status and space/page/event filters match an independent model,
  self-flow events are always suppressed even when flow origins are otherwise allowed
  (also when an event came from several flows at once),
  flow-originated events are skipped by default, and duplicate deliveries of the same
  `runId` or `{pageId, revision}` start at most one run across restarts.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Flows, Streams}
  alias HalC2.Flows.{Graph, Live, NodeTypes}
  alias __MODULE__.{Loose, Strict}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @names ~w(n1 n2 n3 n4 n5)

  # The ports of the types drawn, as the model knows them: inputs and outputs, each
  # `port => type`. Enough to make every refusal reachable: an event does not fit a
  # text input, a thread does not either, and template ↔ agent makes a loop.
  @types %{
    "trigger.manual" => {%{}, %{"event" => "event"}},
    "text.template" => {%{"variables" => "any"}, %{"text" => "text"}},
    "agent.run" => {%{"prompt" => "text"}, %{"text" => "text", "thread" => "thread"}},
    "state.write" => {%{"value" => "any"}, %{}},
    "slack.post" => {%{"text" => "text"}, %{}}
  }

  property "a flow's graph follows the model and keeps every rule",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {:ok, flow} = Flows.create("Prop")
            Process.put(:flow, flow["id"])
            Process.put(:ids, %{})
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  property "a trigger's key answers the run it first started, across restarts and pruning",
    numtests: HalC2.Prop.numtests(30) do
    forall steps <-
             resize(
               15,
               list(
                 frequency([
                   {5, {:fire, oneof(~w(a b c d))}},
                   {1, :restart},
                   {1, :others},
                   {1, :later}
                 ])
               )
             ) do
      # Six days at most, so every fire falls within its key's receipt week; three
      # bursts at most, each enough to prune every run before it.
      steps = steps |> at_most(:later, 6) |> at_most(:others, 3)

      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            clock = :counters.new(1, [])

            HalC2.Prop.put_env(:flow_github_clock, fn ->
              DateTime.from_unix!(1_800_000_000 + :counters.get(clock, 1))
            end)

            {:ok, flow} = Flows.create("Receipts")

            {:ok, node} =
              Flows.add_node(%{
                "flowId" => flow["id"],
                "type" => "trigger.manual",
                "position" => %{"x" => 0, "y" => 0}
              })

            trigger = fn key ->
              %{
                node_id: node["id"],
                payload: %{},
                key: key,
                summary: "Prop",
                coalesce: false,
                by_hand: true
              }
            end

            {runs, others, ok?} =
              Enum.reduce(steps, {%{}, [], true}, fn
                :restart, acc ->
                  :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
                  acc

                :later, acc ->
                  :counters.add(clock, 1, 86_400)
                  acc

                # Each waits for its run to end, so the runs before the burst are pruned.
                :others, {runs, others, ok?} ->
                  burst =
                    for _ <- 1..21 do
                      {:ok, run, _} = Live.call(flow["id"], trigger.(HalC2.Environment.uuid4()))
                      run["id"]
                    end

                  {runs, others ++ burst, ok? and Enum.all?(burst, &(&1 not in Map.values(runs)))}

                {:fire, key}, {runs, others, ok?} ->
                  {:ok, run_id} = Live.fire(flow["id"], trigger.(key))

                  case runs[key] do
                    nil ->
                      new? = run_id not in Map.values(runs) and run_id not in others
                      {Map.put(runs, key, run_id), others, ok? and new?}

                    first ->
                      {runs, others, ok? and first == run_id}
                  end
              end)

            kept = Streams.state(Flows.stream_id(flow["id"])) |> HalC2.StreamState.get("flowRun")
            HalC2.Prop.stop_services()

            # No run the model did not start.
            (ok? and Enum.all?(Map.keys(kept), &(&1 in Map.values(runs) or &1 in others)))
            |> when_fail(IO.inspect(%{steps: steps, runs: runs, kept: Map.keys(kept)}))
            |> aggregate(Enum.map(steps, &if(is_tuple(&1), do: :fire, else: &1)))
          end,
          fn -> %{steps: steps} end
        )
      end
    end
  end

  # Step types for the gating property: `prop.strict` needs `a` and may take `b`,
  # `prop.loose` may take `a`. Each answers the inputs it got.
  defmodule Strict do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "prop.strict",
        "label" => "Strict",
        "description" => "Needs a.",
        "category" => "transform",
        "role" => "step",
        "inputs" => [input("a", "A", "any"), input("b", "B", "any", true)],
        "outputs" => [output("got", "Got", "any")]
      })
    end

    @impl true
    def run(inputs, _config, _ctx), do: {:ok, %{"got" => Map.keys(inputs) |> Enum.sort()}}
  end

  defmodule Loose do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "prop.loose",
        "label" => "Loose",
        "description" => "May take a.",
        "category" => "transform",
        "role" => "step",
        "inputs" => [input("a", "A", "any", true)],
        "outputs" => [output("got", "Got", "any")]
      })
    end

    @impl true
    def run(inputs, _config, _ctx), do: {:ok, %{"got" => Map.keys(inputs) |> Enum.sort()}}
  end

  # Two triggers (0 and 1), then steps; an edge goes from an earlier node to a later
  # one, so the graph never loops.
  defp gating_case do
    let steps <- resize(6, list(oneof(["prop.strict", "prop.loose"]))) do
      types = ["trigger.manual", "trigger.manual" | steps]
      n = length(types)

      let {edges, fired} <-
            {list({choose(0, n - 1), choose(0, n - 1), oneof(~w(a b))}), oneof([0, 1])} do
        # `prop.loose` has only `a`.
        edges =
          for {i, j, port} <- edges,
              i < j,
              j >= 2,
              port == "a" or Enum.at(types, j) == "prop.strict",
              do: {i, j, port}

        {types, Enum.uniq(edges), fired}
      end
    end
  end

  property "a step runs when each required input has a feeder that completed",
    numtests: HalC2.Prop.numtests(60) do
    forall {types, edges, fired} <- gating_case() do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            HalC2.Prop.put_env(:flow_node_types, [Strict, Loose])
            # Stopped whatever fails below, so the next case starts clean.
            try do
              gating(types, edges, fired)
            after
              HalC2.Prop.stop_services()
            end
          end,
          fn -> %{types: types, edges: edges, fired: fired} end
        )
      end
    end
  end

  defp gating(types, edges, fired) do
    {:ok, flow} = Flows.create("Gating")

    ids =
      types
      |> Enum.with_index()
      |> Enum.map(fn {type, i} ->
        {:ok, node} =
          Flows.add_node(%{
            "flowId" => flow["id"],
            "type" => type,
            "position" => %{"x" => 0, "y" => i * 100}
          })

        node["id"]
      end)

    # Every edge drawn joins ports the types have, so each is taken.
    for {i, j, port} <- edges do
      {:ok, _} =
        Flows.connect(%{
          "flowId" => flow["id"],
          "from" => %{"nodeId" => Enum.at(ids, i), "port" => out(Enum.at(types, i))},
          "to" => %{"nodeId" => Enum.at(ids, j), "port" => port}
        })
    end

    {:ok, run, _} =
      Live.call(flow["id"], %{
        node_id: Enum.at(ids, fired),
        payload: %{},
        key: "gating",
        summary: "Prop",
        coalesce: false,
        by_hand: true
      })

    values =
      for {id, i} <- Enum.with_index(ids), into: %{} do
        {i, HalC2.Flows.State.output(flow["id"], run["id"], id, "got")}
      end

    statuses =
      for {id, i} <- Enum.with_index(ids), into: %{}, do: {i, run["nodes"][id]["status"]}

    expected = gated(types, edges, fired)
    got = for {i, v} <- values, v != nil, into: %{}, do: {i, v["value"]}

    (statuses == Map.new(expected, fn {i, {status, _}} -> {i, status} end) and
       got ==
         for({i, {"completed", ports}} <- expected, ports != nil, into: %{}, do: {i, ports}))
    |> when_fail(
      IO.inspect(%{types: types, edges: edges, fired: fired, run: statuses, model: expected})
    )
    |> aggregate(Enum.map(Map.values(statuses), &String.to_atom/1))
  end

  # --- runs against crashes ----------------------------------------------------------

  @stopped "The flow stopped during this run."
  @restarted "The MC's flows restarted during this run."
  # Every wait is for a message a run or a process sends; this only bounds a failing case.
  @wait 10_000

  property "runs end, and flows start again, whatever stops around them",
    numtests: HalC2.Prop.numtests(30) do
    forall steps <-
             resize(
               14,
               list(
                 frequency([
                   {5, {:fire, oneof([0, 1])}},
                   {3, :let_go},
                   {1, :crash},
                   {1, :kill},
                   {1, :restart},
                   {1, :upgrade}
                 ])
               )
             ) do
      # More restarts than `HalC2.Flows.Supervisor`'s intensity (3 in 5 s) end it, as
      # OTP should, and hand the restart to the supervisor above.
      steps = at_most(steps, :restart, 3)

      trap_exit do
        start()
        HalC2.Prop.put_env(:flow_node_types, HalC2.Test.FlowNodes.modules())
        HalC2.Prop.put_env(:flow_test_hold, self())

        try do
          HalC2.Prop.explain(
            fn ->
              {flow_id, sources} = held_flow()
              model = %{running: nil, queue: [], runs: %{}, orphans: []}

              {_model, failures} =
                Enum.reduce(steps, {model, []}, fn step, {model, failures} ->
                  {model, broke} = crash_step(step, model, flow_id, sources)
                  step_done(step, model)

                  {model, failures ++ Enum.map(broke ++ crash_check(model, flow_id), &{step, &1})}
                end)

              report = failures != [] && flow_report(steps)

              (failures == [])
              |> when_fail(IO.inspect(%{failures: failures, report: report}, limit: :infinity))
              |> aggregate(Enum.map(steps, &if(is_tuple(&1), do: :fire, else: &1)))
            end,
            fn -> flow_report(steps) end
          )
        after
          HalC2.Prop.stop_services()
        end
      end
    end
  end

  # `steps` with only the first `n` of `step`.
  defp at_most(steps, step, n) do
    {kept, _} =
      Enum.flat_map_reduce(steps, 0, fn
        ^step, seen when seen >= n -> {[], seen}
        ^step, seen -> {[step], seen + 1}
        other, seen -> {[other], seen}
      end)

    kept
  end

  # A flow that is on, whose two sources each feed a step that holds until let go.
  defp held_flow do
    {:ok, %{"id" => flow_id}} = Flows.create("Held")
    Process.put({__MODULE__, :flow}, flow_id)

    [a, b, hold] =
      for {type, y} <- [{"trigger.manual", 0}, {"trigger.manual", 100}, {"test.hold", 200}] do
        {:ok, node} =
          Flows.add_node(%{
            "flowId" => flow_id,
            "type" => type,
            "position" => %{"x" => 0, "y" => y}
          })

        node["id"]
      end

    for source <- [a, b] do
      {:ok, _} =
        Flows.connect(%{
          "flowId" => flow_id,
          "from" => %{"nodeId" => source, "port" => "event"},
          "to" => %{"nodeId" => hold, "port" => "value"}
        })
    end

    {:ok, _} = Flows.set_enabled(flow_id, true)
    {flow_id, [a, b]}
  end

  # One step against the flow: the model after it, and what broke while it ran.
  defp crash_step({:fire, i}, model, flow_id, sources) do
    {:ok, run_id} =
      Live.fire(flow_id, %{
        node_id: Enum.at(sources, i),
        payload: %{},
        key: HalC2.Environment.uuid4(),
        summary: "Prop",
        coalesce: true,
        by_hand: true
      })

    # A Live that was killed left its runs to this one, which took them over.
    model = end_runs(%{model | orphans: []}, model.orphans, @stopped)

    cond do
      model.running == nil ->
        start_run(model, run_id, [])

      queued = List.keyfind(model.queue, i, 0) ->
        {model, if(elem(queued, 1) == run_id, do: [], else: [{:joined_another, run_id}])}

      Map.has_key?(model.runs, run_id) ->
        {model, [{:not_new, run_id}]}

      true ->
        {%{
           model
           | queue: model.queue ++ [{i, run_id}],
             runs: Map.put(model.runs, run_id, :queued)
         }, []}
    end
  end

  defp crash_step(:let_go, %{running: nil} = model, _flow_id, _sources), do: {model, []}

  defp crash_step(:let_go, %{running: {run_id, task}} = model, flow_id, _sources) do
    ref = Process.monitor(task)
    send(task, :let_go)
    down = await_down(ref)
    model = %{model | running: nil, runs: Map.put(model.runs, run_id, {"completed", nil})}

    case model.queue do
      [{_, next} | rest] ->
        start_run(%{model | queue: rest}, next, down)

      [] ->
        # The Live has taken the run's end once it answers.
        :sys.get_state(live(flow_id))
        {model, down}
    end
  end

  defp crash_step(:crash, model, flow_id, _sources) do
    case live(flow_id) do
      nil ->
        {model, []}

      live ->
        downs = monitor_going(live, model)
        catch_exit(GenServer.call(live, :no_such_call))
        broke = Enum.flat_map(downs, &await_down/1)
        {end_runs(%{model | running: nil, queue: []}, going(model), @stopped), broke}
    end
  end

  defp crash_step(:kill, model, flow_id, _sources) do
    case live(flow_id) do
      nil ->
        {model, []}

      live ->
        downs = monitor_going(live, model)
        Process.exit(live, :kill)
        broke = Enum.flat_map(downs, &await_down/1)
        {%{model | running: nil, queue: [], orphans: model.orphans ++ going(model)}, broke}
    end
  end

  defp crash_step(:restart, model, flow_id, _sources) do
    tasks = Process.whereis(HalC2.Flows.Tasks)
    ref = Process.monitor(tasks)
    Process.exit(tasks, :kill)
    broke = await_down(ref)

    # The supervisor answers once it has started its children again; the boot step
    # once it has started the flows that are on.
    {_, start, _, _} =
      HalC2.Flows.Supervisor
      |> Supervisor.which_children()
      |> List.keyfind({HalC2.Flows.Boot, :start}, 0)

    :sys.get_state(start)

    # What was going may have ended as its task went, before the restart reached it.
    model =
      %{model | running: nil, queue: [], orphans: []}
      |> end_runs(model.orphans, @restarted)
      |> end_runs(going(model), :any)

    {model, broke ++ if(live(flow_id), do: [], else: [:flow_not_started_again])}
  end

  # An upgrade in place, as the release handler does it: the flow's stream and the
  # supervisor suspended, the supervisor's code changed, and both resumed. Nothing ends.
  defp crash_step(:upgrade, model, flow_id, _sources) do
    [{stream, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.stream_id(flow_id))
    supervisor = Process.whereis(HalC2.Flows.Supervisor)
    :ok = :sys.suspend(stream)
    :ok = :sys.suspend(supervisor)

    changed =
      try do
        :sys.change_code(supervisor, HalC2.Flows.Supervisor, :old, [], @wait)
      catch
        :exit, reason -> {:exit, reason}
      after
        :sys.resume(supervisor)
        :sys.resume(stream)
      end

    {model, if(changed == :ok, do: [], else: [{:upgrade_failed, changed}])}
  end

  defp start_run(model, run_id, broke) do
    receive do
      {:flow_held, ^run_id, task} ->
        {%{model | running: {run_id, task}, runs: Map.put(model.runs, run_id, :going)}, broke}
    after
      @wait ->
        ran_out({:start, run_id})
        {model, [{:did_not_start, run_id} | broke]}
    end
  end

  # --- what a failing case prints ---------------------------------------------------

  # A step the case took, and what it left (the model, or the decision so far).
  defp step_done(step, left),
    do: Process.put({__MODULE__, :done}, [{step, left} | Process.get({__MODULE__, :done}, [])])

  # A wait that ran out: what it waited on, and when, by the steps taken before it.
  defp ran_out(what) do
    done = length(Process.get({__MODULE__, :done}, []))
    Process.put({__MODULE__, :ran_out}, [{done, what} | Process.get({__MODULE__, :ran_out}, [])])
  end

  # Where a failing case stood: the steps drawn and those taken, each with what it left;
  # each wait that ran out; the flow's Live and its state; the run tasks registered for
  # the flow, alive or not, and where each stands; who holds each lock's key and who
  # waits; and each run's receipt.
  defp flow_report(steps) do
    flow_id = Process.get({__MODULE__, :flow})

    %{
      steps: steps,
      done: Enum.reverse(Process.get({__MODULE__, :done}, [])),
      ran_out: Enum.reverse(Process.get({__MODULE__, :ran_out}, [])),
      live: safely(fn -> live_report(flow_id) end),
      run_tasks: safely(fn -> run_tasks(flow_id) end),
      locks: safely(fn -> locks_report() end),
      runs: safely(fn -> runs_report(flow_id) end)
    }
  end

  defp safely(fun) do
    fun.()
  catch
    kind, reason -> {:unreadable, kind, reason}
  end

  defp live_report(flow_id) do
    case live(flow_id) do
      nil ->
        nil

      pid ->
        state =
          try do
            :sys.get_state(pid, 1_000)
          catch
            :exit, _ -> {:no_answer, where(pid)}
          end

        %{pid: pid, alive: Process.alive?(pid), state: state}
    end
  end

  defp run_tasks(flow_id) do
    for {pid, run_id} <- Registry.lookup(HalC2.Flows.Registry, {:run, flow_id}),
        do: %{run: run_id, pid: pid, alive: Process.alive?(pid), at: where(pid)}
  end

  defp locks_report do
    HalC2.Flows.Locks
    |> Registry.select([{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}])
    |> Enum.map(fn {key, pid, value} -> {key, pid, Process.alive?(pid), value} end)
  end

  defp runs_report(flow_id) do
    Streams.state(Flows.stream_id(flow_id))
    |> HalC2.StreamState.get("flowRun")
    |> Map.new(fn {id, run} -> {id, run_summary(run)} end)
  end

  defp run_summary(nil), do: nil

  defp run_summary(run) do
    nodes =
      Map.new(run["nodes"] || %{}, fn {id, node} ->
        {id, Map.take(node, ~w(status decision error))}
      end)

    run |> Map.take(~w(status error)) |> Map.put("nodes", nodes)
  end

  defp where(pid) do
    case Process.info(pid, [:current_stacktrace, :message_queue_len]) do
      nil -> :gone
      info -> info
    end
  end

  defp going(model) do
    running = if model.running, do: [elem(model.running, 0)], else: []
    running ++ Enum.map(model.queue, &elem(&1, 1))
  end

  defp end_runs(model, run_ids, error) do
    runs = Enum.reduce(run_ids, model.runs, &Map.put(&2, &1, {"failed", error}))
    %{model | runs: runs}
  end

  defp monitor_going(live, model) do
    task = if model.running, do: [Process.monitor(elem(model.running, 1))], else: []
    [Process.monitor(live) | task]
  end

  defp await_down(ref) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> []
    after
      @wait ->
        ran_out({:down, ref})
        [:still_running]
    end
  end

  defp live(flow_id) do
    case Registry.lookup(HalC2.Flows.Registry, flow_id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  # Each run's receipt says what the model says; no receipt is one the model never saw.
  defp crash_check(model, flow_id) do
    kept = Streams.state(Flows.stream_id(flow_id)) |> HalC2.StreamState.get("flowRun")

    unknown = for id <- Map.keys(kept), not Map.has_key?(model.runs, id), do: {:unknown, id}

    wrong =
      for {id, expected} <- model.runs,
          run = kept[id] || %{},
          not receipt?(expected, run["status"], run["error"]),
          do: {:receipt, id, expected, Map.take(run, ~w(status error))}

    unknown ++ wrong
  end

  defp receipt?(:queued, status, _), do: status == "queued"
  defp receipt?(:going, status, _), do: status in ~w(running waiting)
  defp receipt?({status, :any}, got, _), do: got == status
  defp receipt?({status, error}, got, got_error), do: got == status and got_error == error

  # --- a proposal across restarts ----------------------------------------------------

  # Tells the case's process each time it runs, naming its branch, so the case counts
  # how often each branch ran.
  defmodule Probe do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "prop.probe",
        "label" => "Probe",
        "description" => "Says it ran.",
        "category" => "effect",
        "role" => "sink",
        "inputs" => [input("value", "Value", "any")],
        "outputs" => [],
        "config" => [setting("branch", "Branch", "string")]
      })
    end

    @impl true
    def run(inputs, config, _ctx) do
      send(
        Application.get_env(:hal_c2, :flow_test_probe),
        {:ran, config["branch"], inputs["value"]}
      )

      {:ok, %{}}
    end
  end

  # A trigger that passes on what was said, whole and as its `body`, and reads it again
  # (`HalC2.Flows.NodeType.reread/2`) as the case's `:flow_prop_reread` has it now: not
  # at all, `{:same, event}`, or `{:changed, event}`, its body said otherwise since.
  defmodule Said do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "prop.said",
        "label" => "Said",
        "description" => "Starts with what was said.",
        "category" => "trigger",
        "role" => "source",
        "outputs" => [output("event", "Event", "event"), output("said", "Said", "text")]
      })
    end

    @impl true
    def run(_inputs, _config, ctx) do
      event = ctx.trigger || %{}
      {:ok, %{"event" => event, "said" => event["body"]}}
    end

    @impl true
    def ref(_outputs), do: %{"said" => "again"}

    @impl true
    def reread(_ref, config) do
      case Application.get_env(:hal_c2, :flow_prop_reread) do
        {:same, event} -> run(%{}, config, %{trigger: event})
        {:changed, event} -> run(%{}, config, %{trigger: %{event | "body" => "June, now"}})
        _ -> {:error, "It is not said again."}
      end
    end
  end

  # An effect that answers with text built from what it was given, and a count that is
  # not. It says each time it runs, as `Probe` does.
  defmodule Posts do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "prop.posts",
        "label" => "Posts",
        "description" => "Says it ran, and what it was given.",
        "category" => "effect",
        "role" => "step",
        "inputs" => [input("value", "Value", "any")],
        "outputs" => [output("posted", "Posted", "text"), output("count", "Count", "number")],
        "config" => []
      })
    end

    @impl true
    def own_outputs, do: ["count"]

    @impl true
    def run(inputs, _config, _ctx) do
      send(Application.get_env(:hal_c2, :flow_test_probe), {:ran, "posts", inputs["value"]})
      {:ok, %{"posted" => "Posted: #{inputs["value"]}", "count" => 1}}
    end
  end

  # Over what `flow.run.value` keeps of one value (256 KiB), so a run that went on with
  # that instead of the value itself shows.
  @event %{"body" => String.duplicate("a\"b", 70_000), "n" => 12}

  property "a run waiting on a proposal goes on exactly once, with the decision",
    numtests: HalC2.Prop.numtests(30) do
    forall steps <-
             resize(
               10,
               list(
                 frequency([
                   {3, {:decide, oneof(~w(approved rejected))}},
                   {1, {:decide_racing, oneof(~w(approved rejected))}},
                   {2, :restart},
                   {2, :crash},
                   {2, :kill},
                   {2, :edit},
                   {1, :cancel},
                   {1, :lose},
                   {2, :wait_lock},
                   {1, :reload}
                 ])
               )
             ) do
      steps = at_most(steps, :restart, 3)

      trap_exit do
        poller_off()
        start()
        HalC2.Prop.put_env(:flow_node_types, [Probe])
        HalC2.Prop.put_env(:flow_test_probe, self())

        try do
          HalC2.Prop.explain(fn -> proposal_case(steps) end, fn -> flow_report(steps) end)
        after
          HalC2.Prop.stop_services()
        end
      end
    end
  end

  defp proposal_case(steps) do
    {flow, run_id} = proposal_run()

    # `lost`: a resume could not take the second lock's key again before the
    # person decided.
    {decision, lost, broke} =
      Enum.reduce(steps, {nil, false, []}, fn step, {decision, lost, broke} ->
        lost = lost or (step == :lose and decision == nil)
        {decision, more} = proposal_step(step, decision, flow, run_id)
        step_done(step, decision)
        {decision, lost, broke ++ Enum.map(more, &{step, &1})}
      end)

    # Nobody decided along the way: the person decides last. A cancelled run is
    # restarted around once more, and a decision on it refused.
    {decision, broke} =
      case decision do
        nil ->
          {decision, more} = proposal_step({:decide, "approved"}, nil, flow, run_id)
          {decision, broke ++ more}

        :cancelled ->
          {_, more} = proposal_step(:restart, decision, flow, run_id)
          {_, refused} = proposal_step({:decide, "approved"}, decision, flow, run_id)
          {decision, broke ++ more ++ refused}

        _ ->
          {decision, broke}
      end

    ran = ran()
    run = receipt(flow.id, run_id)

    {status, decided, expected} =
      cond do
        decision == :cancelled ->
          {"cancelled", nil, []}

        lost ->
          {"failed", decision, [{decision, @event}, {"beside", "Beside 12"}]}

        true ->
          {"completed", decision,
           [{decision, @event}, {"below", "Fix 12"}, {"beside", "Beside 12"}]}
      end

    broke =
      broke ++
        if(ran == expected, do: [], else: [{:ran, Enum.map(ran, &elem(&1, 0))}]) ++
        if(run["status"] == status, do: [], else: [{:run, run["status"]}]) ++
        if(run["nodes"][flow.proposal]["decision"] == decided,
          do: [],
          else: [{:decision, run["nodes"][flow.proposal]["decision"]}]
        ) ++
        if(run["nodes"][flow.template]["status"] == "completed",
          do: [],
          else: [{:template, run["nodes"][flow.template]["status"]}]
        )

    report = broke != [] && flow_report(steps)

    (broke == [])
    |> when_fail(IO.inspect(%{broke: broke, report: report}, limit: :infinity))
    |> aggregate(Enum.map(steps, &if(is_tuple(&1), do: elem(&1, 0), else: &1)))
  end

  # A flow that is on: a manual trigger feeds a proposal whose "approved" and "rejected"
  # outputs each feed a probe, and, beside it, two locks in a line, on "prop-first-12"
  # and "prop-second-12", then a template and a probe "below". Below the second lock a
  # filter keeps nothing; a template fed by the trigger and past that filter feeds a
  # probe "beside". The run, waiting on the proposal, has gone through the locks, the
  # filter and the templates, and the probes below wait their turn after the proposal:
  # the run's order goes by place.
  defp proposal_run do
    {:ok, %{"id" => flow_id}} = Flows.create("Proposal")
    Process.put({__MODULE__, :flow}, flow_id)

    add = fn type, config, y ->
      {:ok, node} =
        Flows.add_node(%{
          "flowId" => flow_id,
          "type" => type,
          "position" => %{"x" => 0, "y" => y},
          "config" => config
        })

      node["id"]
    end

    wire = fn from, from_port, to, to_port ->
      {:ok, _} =
        Flows.connect(%{
          "flowId" => flow_id,
          "from" => %{"nodeId" => from, "port" => from_port},
          "to" => %{"nodeId" => to, "port" => to_port}
        })
    end

    trigger = add.("trigger.manual", %{}, 0)
    first = add.("lock", %{"key" => "prop-first-{{n}}"}, 1)
    second = add.("lock", %{"key" => "prop-second-{{n}}"}, 2)
    template = add.("text.template", %{"template" => "Fix {{n}}"}, 3)
    proposal = add.("proposal", %{"text" => "Close issue 12"}, 4)
    below = add.("prop.probe", %{"branch" => "below"}, 6)
    filter = add.("filter", %{"field" => "nothing"}, 3)
    beside = add.("text.template", %{"template" => "Beside {{n}}"}, 3)
    beside_probe = add.("prop.probe", %{"branch" => "beside"}, 7)

    for {branch, port} <- [{"approved", "approved"}, {"rejected", "rejected"}],
        probe = add.("prop.probe", %{"branch" => branch}, 5),
        do: wire.(proposal, port, probe, "value")

    wire.(trigger, "event", proposal, "value")
    wire.(trigger, "event", first, "value")
    wire.(first, "value", second, "value")
    wire.(second, "value", template, "variables")
    wire.(template, "text", below, "value")
    wire.(second, "value", filter, "value")
    wire.(filter, "kept", beside, "variables")
    wire.(trigger, "event", beside, "variables")
    wire.(beside, "text", beside_probe, "value")

    {:ok, _} = Flows.set_enabled(flow_id, true)
    {:ok, %{"runId" => run_id}} = Flows.run_now(%{"flowId" => flow_id, "inputs" => @event})
    flow = %{id: flow_id, first: first, proposal: proposal, second: second, template: template}
    {flow, await_receipt(flow_id, run_id, &Flows.Run.proposal_waits?/1) && run_id}
  end

  # `:decide_racing` decides as the flows' processes restart, so the decision's nudge
  # and the take-over's resume race for the run.
  defp proposal_step({how, choice}, decision, flow, run_id)
       when how in [:decide, :decide_racing] do
    answer =
      decide(how, %{
        "flowId" => flow.id,
        "runId" => run_id,
        "nodeId" => flow.proposal,
        "decision" => choice
      })

    case {decision, answer} do
      {nil, {:ok, _}} ->
        ok? = await_receipt(flow.id, run_id, &(&1["status"] in ~w(completed failed cancelled)))
        {choice, if(ok?, do: [], else: [:did_not_end])}

      {nil, other} ->
        {decision, [{:not_decided, other}]}

      {:cancelled, {:ok, _}} ->
        {decision, [{:decided_cancelled, receipt(flow.id, run_id)["status"]}]}

      {_, {:error, _}} ->
        {decision, []}

      {_, other} ->
        {decision, [{:decided_twice, other}]}
    end
  end

  # The proposal set to apply without asking, and to say something else, while its run
  # waits: the run goes on as the graph it started with says.
  defp proposal_step(:edit, decision, flow, run_id) do
    {:ok, _} =
      Flows.update_node(%{
        "flowId" => flow.id,
        "nodeId" => flow.proposal,
        "config" => %{"apply" => true, "text" => "Something else"}
      })

    still_waits(decision, flow, run_id)
  end

  defp proposal_step(:cancel, decision, flow, run_id) do
    answer = Flows.cancel_run(%{"flowId" => flow.id, "runId" => run_id})

    case {decision, answer} do
      {nil, {:ok, _}} ->
        ok? = await_receipt(flow.id, run_id, &(&1["status"] == "cancelled"))
        {:cancelled, if(ok?, do: [], else: [:not_cancelled])}

      {_, {:ok, _}} ->
        still_waits(decision, flow, run_id)

      {_, other} ->
        {decision, [{:cancel, other}]}
    end
  end

  # The run's Live goes, and with it the run's keys. Another run takes the second key
  # and waits for the first, which its holder gives up without ending: free, but still
  # waited on. The resumed run takes the first key, and taking the second would never
  # end, so it fails that lock and waits on its proposal again. The other runs go, and
  # every key is free once more.
  defp proposal_step(:lose, nil, flow, run_id) do
    broke =
      case live(flow.id) do
        nil ->
          []

        live ->
          refs = monitor_live(live)
          Process.exit(live, :kill)
          Enum.flat_map(refs, &await_down/1)
      end

    giver = holding("prop-first-12")
    other = holding("prop-second-12")
    send(other, {:take, "prop-first-12"})
    waited? = receive_within({:waiting, other})
    send(giver, :give_up)
    gave_up? = receive_within({:gave_up, giver})
    Live.ensure(flow.id)

    failed? =
      await_receipt(
        flow.id,
        run_id,
        &(&1["nodes"][flow.second]["status"] == "failed" and Flows.Run.proposal_waits?(&1))
      )

    for pid <- [giver, other], do: Process.exit(pid, :kill)

    {nil,
     broke ++
       for(
         {ok?, what} <- [{waited?, :not_waiting}, {gave_up?, :not_given_up}, {failed?, :kept}],
         not ok?,
         do: what
       )}
  end

  defp proposal_step(:lose, decision, _flow, _run_id), do: {decision, []}

  # Kills Live, grabs the first lock key, and restarts Live so the resumed run must
  # wait on its first lock before returning to the proposal. Verifies zero flow frames
  # and clean `soft_purge` while parked on the resumed lock, then releases the lock.
  defp proposal_step(:wait_lock, nil, flow, run_id) do
    broke =
      case live(flow.id) do
        nil ->
          []

        live ->
          refs = monitor_live(live)
          Process.exit(live, :kill)
          Enum.flat_map(refs, &await_down/1)
      end

    holder = holding("prop-first-12")
    Live.ensure(flow.id)

    waiting? =
      await_receipt(
        flow.id,
        run_id,
        &(&1["nodes"][flow.first]["status"] == "waiting")
      )

    while_waiting =
      if waiting?, do: holds_nothing() ++ reload_and_purge(), else: [:not_lock_waiting]

    ref = Process.monitor(holder)
    Process.exit(holder, :kill)
    downs = await_down(ref)

    resumed? =
      await_receipt(
        flow.id,
        run_id,
        &(&1["nodes"][flow.first]["status"] == "completed" and Flows.Run.proposal_waits?(&1))
      )

    after_resume = if resumed?, do: holds_nothing(), else: [:not_resumed_after_lock]
    {nil, broke ++ while_waiting ++ downs ++ after_resume}
  end

  defp proposal_step(:wait_lock, decision, _flow, _run_id), do: {decision, []}

  defp proposal_step(:reload, nil, flow, run_id) do
    parked = parked(flow.id)
    {nil, parked ++ elem(still_waits(nil, flow, run_id), 1) ++ reload_and_purge()}
  end

  defp proposal_step(:reload, decision, _flow, _run_id), do: {decision, []}

  defp proposal_step(:restart, decision, flow, run_id) do
    :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
    still_waits(decision, flow, run_id)
  end

  defp proposal_step(:crash, decision, flow, run_id) do
    case live(flow.id) do
      nil ->
        {decision, []}

      live ->
        refs = monitor_live(live)
        catch_exit(GenServer.call(live, :no_such_call))
        downs = Enum.flat_map(refs, &await_down/1)
        {decision, downs ++ elem(still_waits(decision, flow, run_id), 1)}
    end
  end

  defp proposal_step(:kill, decision, flow, run_id) do
    case live(flow.id) do
      nil ->
        {decision, []}

      live ->
        refs = monitor_live(live)
        Process.exit(live, :kill)
        downs = Enum.flat_map(refs, &await_down/1)
        {decision, downs ++ elem(still_waits(decision, flow, run_id), 1)}
    end
  end

  # Monitors on the Live and on its run tasks, the one going and those parked on a
  # proposal, taken before the Live goes. A Live that goes takes its tasks with it, a
  # killed one through their links a moment after it, so a step waits for all of them:
  # nothing after it meets a task still on its way out. A Live already gone (the
  # registry still names it) has nothing to say: its tasks went with it.
  defp monitor_live(live) do
    tasks =
      try do
        %{running: running, parked: parked} = :sys.get_state(live)
        for %{pid: pid} <- [running | Map.values(parked)], do: pid
      catch
        :exit, _ -> []
      end

    Enum.map([live | tasks], &Process.monitor/1)
  end

  # A process standing in for another run: it holds `key`, takes the key it is sent
  # (`{:take, key}`), telling the case `{:waiting, pid}` as it starts to wait, and
  # gives `key` up without ending (`:give_up`), which a run never does: its waiters
  # wait on.
  defp holding(key) do
    case_pid = self()

    pid =
      spawn(fn ->
        :ok = Flows.Nodes.Lock.hold(key)
        send(case_pid, {:holding, self()})

        Stream.repeatedly(fn ->
          receive do
            {:take, more} ->
              Flows.Nodes.Lock.hold(more, fn -> send(case_pid, {:waiting, self()}) end)

            :give_up ->
              :ok = Registry.unregister(HalC2.Flows.Locks, key)
              send(case_pid, {:gave_up, self()})
          end
        end)
        |> Stream.run()
      end)

    receive_within({:holding, pid})
    pid
  end

  # The GitHub poller starts the Live of every flow that is on and has none: a second
  # after it started, then once a minute. A case whose steps leave a flow without one
  # says itself when it is back (`Live.ensure/1`), or that clock would, in the middle
  # of a step. Called before `start/0`; `stop_services/0` puts the setting back.
  defp poller_off, do: HalC2.Prop.put_env(:flow_github_poll_ms, 3_600_000)

  # The flow's Live taken up again if it went, and its one waiting run parked. The
  # receipt cannot tell: it says the run waits from before the Live went, through the
  # resumed run restoring its values on the flows' code, to its parking.
  defp parked(flow_id) do
    %{running: running, parked: parked} = :sys.get_state(Live.ensure(flow_id))

    case [running | Map.values(parked)] |> Enum.filter(& &1) do
      [%{pid: pid}] -> if await_hibernated(pid), do: [], else: [:not_parked]
      runs -> [{:not_one_run, length(runs)}]
    end
  end

  defp decide(:decide, input), do: Flows.decide_run(input)

  defp decide(:decide_racing, input) do
    task = Task.async(fn -> Flows.decide_run(input) end)
    :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
    Task.await(task, @wait)
  end

  # Runs waiting on their proposals hold no process on the flows' code: no process has
  # a frame of `HalC2.Flows.Run` or the proposal's node on its stack, which is what lets
  # a release upgrade purge them. A parked run's process has none; one on its way to
  # parking, or a decided run on its way out, has until the case's wait to get there.
  defp holds_nothing do
    deadline = System.monotonic_time(:millisecond) + @wait

    for pid <- Process.list(),
        pid != self(),
        frames = frames(pid, deadline),
        frames != [],
        do: {:holds, pid, frames}
  end

  @flow_modules [
    HalC2.Flows.Run,
    HalC2.Flows.Nodes.AgentRun,
    HalC2.Flows.Nodes.ForEach,
    HalC2.Flows.Nodes.Lock,
    HalC2.Flows.Nodes.Proposal
  ]

  @frame ~r/\('Elixir\.HalC2\.Flows\.(?:Run|Nodes\.(?:AgentRun|ForEach|Lock|Proposal))':[^)]*\)/

  # Reloads all five flow modules and checks that no process holds old code and
  # `:code.soft_purge/1` succeeds for every one of them.
  defp reload_and_purge do
    Enum.flat_map(@flow_modules, fn module ->
      {^module, binary, file} = :code.get_object_code(module)
      {:module, ^module} = :code.load_binary(module, file, binary)

      old =
        for pid <- Process.list(),
            pid != self(),
            :erlang.check_process_code(pid, module),
            do: {:old_code, module, pid, Process.info(pid, :current_stacktrace)}

      purged = if :code.soft_purge(module), do: [], else: [{:not_purged, module}]
      old ++ purged
    end)
  end

  defp frames(pid, deadline) do
    frames =
      case Process.info(pid, :backtrace) do
        {:backtrace, trace} -> @frame |> Regex.scan(trace) |> Enum.map(&hd/1) |> Enum.uniq()
        nil -> []
      end

    if frames == [] or System.monotonic_time(:millisecond) > deadline,
      do: frames,
      else: :erlang.yield() && frames(pid, deadline)
  end

  defp receive_within(message) do
    receive do
      ^message -> true
    after
      @wait ->
        ran_out({:message, message})
        false
    end
  end

  # Undecided, the run still waits on its proposal, holding no process; decided, it
  # ended and stays so.
  defp still_waits(decision, flow, run_id) do
    run = receipt(flow.id, run_id)

    ok? =
      case decision do
        nil -> Flows.Run.proposal_waits?(run)
        :cancelled -> run["status"] == "cancelled"
        # Failed when a resume lost a lock's key; the final check tells which.
        _ -> run["status"] in ~w(completed failed)
      end

    {decision,
     if(ok?, do: [], else: [{:receipt, Map.take(run, ~w(status error))}]) ++
       if(decision == nil, do: holds_nothing(), else: [])}
  end

  defp receipt(flow_id, run_id),
    do:
      Streams.state(Flows.stream_id(flow_id))
      |> HalC2.StreamState.get("flowRun")
      |> Map.get(run_id)

  # Whether the run gets to where `done?` holds, as the flow's stream says.
  defp await_receipt(flow_id, run_id, done?) do
    stream = Flows.stream_id(flow_id)
    :ok = Streams.watch(stream, self())
    deadline = System.monotonic_time(:millisecond) + @wait
    await_receipt(stream, flow_id, run_id, done?, deadline)
  end

  defp await_receipt(stream, flow_id, run_id, done?, deadline) do
    run = receipt(flow_id, run_id)

    if run && done?.(run) do
      true
    else
      receive do
        {:hal_c2_stream, ^stream, _} -> await_receipt(stream, flow_id, run_id, done?, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          ran_out({:receipt, run_id, run_summary(run)})
          false
      end
    end
  end

  # The branches the probes said ran, in order.
  defp ran do
    receive do
      {:ran, branch, value} -> [{branch, value} | ran()]
    after
      0 -> []
    end
  end

  # --- a flow that does not keep its trigger's values --------------------------------

  @secret %{"body" => "the launch is in May", "n" => 12}

  property "a flow not keeping its trigger's values stores none, and a run that lost them fails",
    numtests: HalC2.Prop.numtests(30) do
    forall {keep, reread, steps} <-
             {boolean(), oneof([:none, :same, :changed]),
              resize(
                6,
                list(
                  frequency([
                    {2, {:decide, oneof(~w(approved rejected))}},
                    {2, :restart},
                    {2, :crash},
                    {2, :kill},
                    {1, :reload}
                  ])
                )
              )} do
      steps = at_most(steps, :restart, 2)

      trap_exit do
        poller_off()
        start()
        HalC2.Prop.put_env(:flow_node_types, [Probe, Said, Posts])
        HalC2.Prop.put_env(:flow_test_probe, self())
        HalC2.Prop.put_env(:flow_prop_reread, reread != :none && {reread, @secret})

        try do
          HalC2.Prop.explain(fn -> keep_case({keep, reread}, steps) end, fn ->
            flow_report(steps)
          end)
        after
          HalC2.Prop.stop_services()
        end
      end
    end
  end

  # The model: the run `:waits`, or waits `:again` with what its trigger reads again, its
  # process gone; was `{:decided, choice, waited}`, waited being either; or `:lost` the
  # values its process held. Only a flow not keeping them goes beyond `:waits`, and
  # is lost only when its trigger does not read them again as they were (`reread`).
  defp keep_case({keep, reread}, steps) do
    {flow, run_id} = keep_run(keep)
    keep = {keep, reread}

    {state, broke} =
      Enum.reduce(steps, {:waits, stored(keep, flow, run_id)}, fn step, {state, broke} ->
        {state, more} = keep_step(step, state, keep, flow, run_id)
        step_done(step, state)
        {state, broke ++ Enum.map(more ++ stored(keep, flow, run_id), &{step, &1})}
      end)

    {state, broke} =
      case state do
        waits when waits in [:waits, :again] ->
          {state, more} = keep_step({:decide, "approved"}, state, keep, flow, run_id)
          {state, broke ++ more ++ stored(keep, flow, run_id)}

        _ ->
          {state, broke}
      end

    run = receipt(flow.id, run_id)
    proposal = run["nodes"][flow.proposal]

    answer = run["nodes"][flow.answer]

    {status, expected, node_ok?} =
      case state do
        {:decided, choice, waited} ->
          built = "They said: #{@secret["body"]}"

          whole = [
            {choice, @secret},
            {"below", "Fix 12"},
            {"reviewed", "Reviewed"},
            {"built", built},
            {"locked", built}
          ]

          done? = proposal["status"] == "completed" and answer["status"] == "completed"

          case waited do
            :waits ->
              {"completed", whole ++ [{"posted", "Posted: #{built}"}, {"counted", 1}], done?}

            :again ->
              {"failed", whole ++ [{"counted", 1}],
               done? and not_kept?(run["nodes"][flow.posted])}
          end

        :lost ->
          # The locks' keys are lost with the rest, so the proposal below one is skipped.
          {"failed", [{"counted", 1}],
           proposal["status"] == "skipped" and
             Enum.all?(
               ~w(lock answer said_lock built_lock below built posted)a,
               &not_kept?(run["nodes"][flow[&1]])
             )}
      end

    # The effect ran before the run waited, once.
    expected = [{"posts", "They said: #{@secret["body"]}"} | expected]

    ran = ran()

    broke =
      broke ++
        if(ran == expected, do: [], else: [{:ran, ran}]) ++
        if(run["status"] == status, do: [], else: [{:run, run["status"]}]) ++
        if(node_ok?,
          do: [],
          else: [
            {:nodes, Map.take(proposal, ~w(status error)), Map.take(answer, ~w(status error))}
          ]
        )

    (broke == [])
    |> when_fail(IO.inspect(%{keep: keep, broke: broke}, limit: :infinity))
    |> aggregate([
      {:keep, keep} | Enum.map(steps, &if(is_tuple(&1), do: elem(&1, 0), else: &1))
    ])
  end

  defp not_kept?(entry),
    do: entry["status"] == "failed" and entry["error"] =~ "does not keep its trigger's values"

  # A flow that is on, keeping its trigger's values or not: a trigger (`Said`) feeds a
  # tool answer, which answers with it before the run waits; a lock, which passes the
  # value on to a proposal whose "approved" and "rejected" outputs each feed a probe;
  # a template that feeds a probe "below", which waits its turn after the proposal; a
  # lock keyed by what was said, whose template feeds a probe "reviewed" after that; and
  # a template that says what was said, which feeds a probe "built", a lock keyed by its
  # text with a probe "locked", and an effect (`Posts`), run before the run waits, whose
  # text and count feed a probe each.
  defp keep_run(keep) do
    {:ok, %{"id" => flow_id}} = Flows.create("Keep")
    Process.put({__MODULE__, :flow}, flow_id)
    {:ok, _} = Flows.set_keep_trigger_values(flow_id, keep)

    add = fn type, config, y ->
      {:ok, node} =
        Flows.add_node(%{
          "flowId" => flow_id,
          "type" => type,
          "position" => %{"x" => 0, "y" => y},
          "config" => config
        })

      node["id"]
    end

    wire = fn from, from_port, to, to_port ->
      {:ok, _} =
        Flows.connect(%{
          "flowId" => flow_id,
          "from" => %{"nodeId" => from, "port" => from_port},
          "to" => %{"nodeId" => to, "port" => to_port}
        })
    end

    trigger = add.("prop.said", %{}, 0)
    answer = add.("tool.answer", %{}, 1)
    lock = add.("lock", %{"key" => "prop-keep-{{n}}"}, 1)
    template = add.("text.template", %{"template" => "Fix {{n}}"}, 2)
    proposal = add.("proposal", %{"text" => "Close issue 12"}, 3)
    below = add.("prop.probe", %{"branch" => "below"}, 5)
    said_lock = add.("lock", %{"key" => "{{value}}"}, 1)
    reviewing = add.("text.template", %{"template" => "Reviewed"}, 2)
    reviewed = add.("prop.probe", %{"branch" => "reviewed"}, 6)
    building = add.("text.template", %{"template" => "They said: {{value}}"}, 1)
    built = add.("prop.probe", %{"branch" => "built"}, 7)
    built_lock = add.("lock", %{"key" => "{{value}}"}, 2)
    locked = add.("prop.probe", %{"branch" => "locked"}, 8)
    posts = add.("prop.posts", %{}, 2)
    posted = add.("prop.probe", %{"branch" => "posted"}, 9)
    counted = add.("prop.probe", %{"branch" => "counted"}, 10)

    for branch <- ~w(approved rejected),
        probe = add.("prop.probe", %{"branch" => branch}, 4),
        do: wire.(proposal, branch, probe, "value")

    wire.(trigger, "event", answer, "value")
    wire.(trigger, "event", lock, "value")
    wire.(lock, "value", proposal, "value")
    wire.(trigger, "event", template, "variables")
    wire.(template, "text", below, "value")
    wire.(trigger, "said", said_lock, "value")
    wire.(said_lock, "value", reviewing, "variables")
    wire.(reviewing, "text", reviewed, "value")
    wire.(trigger, "said", building, "variables")
    wire.(building, "text", built, "value")
    wire.(building, "text", built_lock, "value")
    wire.(built_lock, "value", locked, "value")
    wire.(building, "text", posts, "value")
    wire.(posts, "posted", posted, "value")
    wire.(posts, "count", counted, "value")

    {:ok, _} = Flows.set_enabled(flow_id, true)
    {:ok, %{"runId" => run_id}} = Flows.run_now(%{"flowId" => flow_id, "inputs" => @secret})

    flow = %{
      id: flow_id,
      proposal: proposal,
      answer: answer,
      lock: lock,
      said_lock: said_lock,
      built_lock: built_lock,
      below: below,
      built: built,
      posted: posted
    }

    {flow, await_receipt(flow_id, run_id, &Flows.Run.proposal_waits?/1) && run_id}
  end

  defp keep_step({:decide, choice}, state, _keep, flow, run_id) do
    answer =
      Flows.decide_run(%{
        "flowId" => flow.id,
        "runId" => run_id,
        "nodeId" => flow.proposal,
        "decision" => choice
      })

    case {state, answer} do
      {waits, {:ok, _}} when waits in [:waits, :again] ->
        ok? = await_receipt(flow.id, run_id, &(&1["status"] in ~w(completed failed)))
        {{:decided, choice, waits}, if(ok?, do: [], else: [:did_not_end])}

      {waits, other} when waits in [:waits, :again] ->
        {state, [{:not_decided, other}]}

      {_, {:error, _}} ->
        {state, []}

      {_, other} ->
        {state, [{:decided_after_end, other}]}
    end
  end

  defp keep_step(:reload, waits, keep, flow, run_id) when waits in [:waits, :again] do
    parked = parked(flow.id)
    keep_waits(waits, keep, flow, run_id, parked ++ holds_nothing() ++ reload_and_purge())
  end

  defp keep_step(:restart, state, keep, flow, run_id) do
    :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
    keep_waits(lose(state, keep), keep, flow, run_id, [])
  end

  defp keep_step(how, state, keep, flow, run_id) when how in [:crash, :kill] do
    case live(flow.id) do
      nil ->
        {state, []}

      live ->
        refs = monitor_live(live)

        if how == :crash,
          do: catch_exit(GenServer.call(live, :no_such_call)),
          else: Process.exit(live, :kill)

        downs = Enum.flat_map(refs, &await_down/1)
        Live.ensure(flow.id)
        {state, more} = keep_waits(lose(state, keep), keep, flow, run_id, [])
        {state, downs ++ more}
    end
  end

  defp keep_step(_step, state, _keep, _flow, _run_id), do: {state, []}

  # A waiting run whose process went: a flow that keeps its trigger's values takes it
  # up whole, one that does not has lost them, unless its trigger reads them again as
  # they were, all but what the effect said.
  defp lose(:waits, {false, reread}), do: if(reread == :same, do: :again, else: :lost)
  defp lose(state, _keep), do: state

  # The run as the model says, once the flows' processes took it up again.
  defp keep_waits(state, _keep, flow, run_id, broke) do
    ok? =
      case state do
        waits when waits in [:waits, :again] ->
          await_receipt(flow.id, run_id, &Flows.Run.proposal_waits?/1)

        :lost ->
          await_receipt(flow.id, run_id, &(&1["status"] == "failed"))

        {:decided, _, :waits} ->
          receipt(flow.id, run_id)["status"] == "completed"

        {:decided, _, :again} ->
          receipt(flow.id, run_id)["status"] == "failed"
      end

    {state,
     broke ++ if(ok?, do: [], else: [{:receipt, state, run_summary(receipt(flow.id, run_id))}])}
  end

  # The trigger's value, wherever the run stored it, for a flow that does not keep it.
  defp stored({true, _reread}, _flow, _run_id), do: []

  defp stored({false, _reread}, flow, run_id) do
    json =
      JSON.encode!([
        Flows.State.outputs(flow.id, run_id),
        Flows.State.checkpoint(flow.id, run_id),
        receipt(flow.id, run_id)
      ])

    if String.contains?(json, @secret["body"]), do: [:stored], else: []
  end

  property "runs of one flow wait on their proposals at once, and each goes on once",
    numtests: HalC2.Prop.numtests(30) do
    forall steps <-
             resize(
               12,
               list(
                 frequency([
                   {3, :fire},
                   {3, {:decide, non_neg_integer(), oneof(~w(approved rejected))}},
                   {1, {:decide_racing, non_neg_integer(), oneof(~w(approved rejected))}},
                   {2, :restart},
                   {1, :crash},
                   {1, :kill}
                 ])
               )
             ) do
      # Several wait before anything else happens.
      steps = [:fire, :fire | at_most(steps, :restart, 3)]

      trap_exit do
        start()
        HalC2.Prop.put_env(:flow_node_types, [Probe])
        HalC2.Prop.put_env(:flow_test_probe, self())

        try do
          HalC2.Prop.explain(fn -> waiting_case(steps) end, fn -> flow_report(steps) end)
        after
          HalC2.Prop.stop_services()
        end
      end
    end
  end

  defp waiting_case(steps) do
    flow = proposals_flow()

    # waiting: run ids fired and not decided, oldest first; decided: run id to
    # its decision.
    {model, broke} =
      Enum.reduce(steps, {%{waiting: [], decided: %{}, n: 0}, []}, fn step, {model, broke} ->
        {model, more} = waiting_step(step, model, flow)
        step_done(step, model)
        more = more ++ all_wait(model, flow)
        {model, broke ++ Enum.map(more, &{step, &1})}
      end)

    # Whatever still waits is decided last.
    {model, broke} =
      Enum.reduce(model.waiting, {model, broke}, fn _, {model, broke} ->
        {model, more} = waiting_step({:decide, 0, "approved"}, model, flow)
        {model, broke ++ more}
      end)

    ran = ran() |> Enum.map(fn {branch, %{"n" => n}} -> {n, branch} end) |> Enum.sort()

    expected =
      model.decided
      |> Enum.map(fn {run_id, decision} -> {model.ns[run_id], decision} end)
      |> Enum.sort()

    runs = Streams.state(Flows.stream_id(flow.id)) |> HalC2.StreamState.get("flowRun")

    broke =
      broke ++
        if(ran == expected, do: [], else: [{:ran, ran, expected}]) ++
        for(
          {run_id, decision} <- model.decided,
          runs[run_id]["status"] != "completed" or
            runs[run_id]["nodes"][flow.proposal]["decision"] != decision,
          do: {:run, run_id, Map.take(runs[run_id] || %{}, ~w(status error))}
        )

    report = broke != [] && flow_report(steps)

    (broke == [])
    |> when_fail(IO.inspect(%{broke: broke, report: report}, limit: :infinity))
    |> aggregate(Enum.map(steps, &if(is_tuple(&1), do: elem(&1, 0), else: &1)))
  end

  # A flow that is off, run by hand: a manual trigger feeds a proposal whose "approved"
  # and "rejected" outputs each feed a probe.
  defp proposals_flow do
    {:ok, %{"id" => flow_id}} = Flows.create("Proposals")
    Process.put({__MODULE__, :flow}, flow_id)

    add = fn type, config ->
      {:ok, node} =
        Flows.add_node(%{
          "flowId" => flow_id,
          "type" => type,
          "position" => %{"x" => 0, "y" => 0},
          "config" => config
        })

      node["id"]
    end

    trigger = add.("trigger.manual", %{})
    proposal = add.("proposal", %{"text" => "Close issue {{n}}"})

    for branch <- ~w(approved rejected) do
      {:ok, _} =
        Flows.connect(%{
          "flowId" => flow_id,
          "from" => %{"nodeId" => proposal, "port" => branch},
          "to" => %{"nodeId" => add.("prop.probe", %{"branch" => branch}), "port" => "value"}
        })
    end

    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => trigger, "port" => "event"},
        "to" => %{"nodeId" => proposal, "port" => "value"}
      })

    %{id: flow_id, proposal: proposal}
  end

  defp waiting_step(:fire, model, flow) do
    n = model.n + 1
    {:ok, %{"runId" => run_id}} = Flows.run_now(%{"flowId" => flow.id, "inputs" => %{"n" => n}})
    model = %{model | n: n, waiting: model.waiting ++ [run_id]}
    model = Map.update(model, :ns, %{run_id => n}, &Map.put(&1, run_id, n))
    ok? = await_receipt(flow.id, run_id, &Flows.Run.proposal_waits?/1)
    {model, if(ok?, do: [], else: [{:not_waiting, n}])}
  end

  defp waiting_step({_, _, _}, %{waiting: []} = model, _flow), do: {model, []}

  defp waiting_step({how, pick, decision}, model, flow) do
    run_id = Enum.at(model.waiting, rem(pick, length(model.waiting)))

    answer =
      decide(how, %{
        "flowId" => flow.id,
        "runId" => run_id,
        "nodeId" => flow.proposal,
        "decision" => decision
      })

    model = %{
      model
      | waiting: model.waiting -- [run_id],
        decided: Map.put(model.decided, run_id, decision)
    }

    ended? = await_receipt(flow.id, run_id, &(&1["status"] in ~w(completed failed cancelled)))

    {model,
     for(
       {ok?, what} <- [{match?({:ok, _}, answer), {:not_decided, answer}}, {ended?, :did_not_end}],
       not ok?,
       do: what
     )}
  end

  defp waiting_step(:restart, model, _flow) do
    :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
    {model, []}
  end

  defp waiting_step(how, model, flow) when how in [:crash, :kill] do
    case live(flow.id) do
      nil ->
        {model, []}

      live ->
        refs = monitor_live(live)

        if how == :crash,
          do: catch_exit(GenServer.call(live, :no_such_call)),
          else: Process.exit(live, :kill)

        {model, Enum.flat_map(refs, &await_down/1)}
    end
  end

  # Every run not decided yet waits on its proposal, all of them at once.
  defp all_wait(model, flow) do
    runs = Streams.state(Flows.stream_id(flow.id)) |> HalC2.StreamState.get("flowRun")

    for(
      run_id <- model.waiting,
      not Flows.Run.proposal_waits?(runs[run_id] || %{}),
      do: {:not_waiting, model.ns[run_id], Map.take(runs[run_id] || %{}, ~w(status))}
    ) ++ holds_nothing()
  end

  # --- for each and lock ---------------------------------------------------------------

  # One item of a for each: counts itself going in `active` (keeping the most in
  # `most`), tells the case it started, and waits to be let go; an item that `fail`s
  # fails then.
  defmodule Gate do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "prop.gate",
        "label" => "Gate",
        "description" => "Waits to be let go.",
        "category" => "control",
        "role" => "step",
        "inputs" => [input("item", "Item", "any")],
        "outputs" => [output("item", "Item", "any")]
      })
    end

    @impl true
    def run(%{"item" => item}, %{"counts" => counts, "case" => case_pid}, _ctx) do
      going = :atomics.add_get(counts, 1, 1)
      most(counts, going)
      send(case_pid, {:started, self(), item})

      receive do
        :go -> :ok
      end

      :atomics.sub(counts, 1, 1)
      if item["fail"], do: {:error, "no"}, else: {:ok, %{"item" => item}}
    end

    defp most(counts, going) do
      seen = :atomics.get(counts, 2)

      if going > seen and :atomics.compare_exchange(counts, 2, seen, going) != :ok,
        do: most(counts, going)
    end
  end

  property "for each never has more than its limit going, and runs each item once",
    numtests: HalC2.Prop.numtests(100) do
    forall {fails, limit, picks} <-
             {resize(8, list(boolean())), integer(1, 4), resize(16, list(integer(0, 7)))} do
      HalC2.Prop.put_env(:flow_node_types, [Gate])

      # An item that brings the case down takes the shell with it but for this.
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            each_property(fails, limit, picks)
          end,
          fn -> %{fails: fails, limit: limit, picks: picks} end
        )
      end
    end
  end

  defp each_property(fails, limit, picks) do
    try do
      items = for {fail, n} <- Enum.with_index(fails, 1), do: %{"n" => n, "fail" => fail}
      counts = :atomics.new(2, [])

      config = %{
        "type" => "prop.gate",
        "limit" => limit,
        "config" => %{"counts" => counts, "case" => self()}
      }

      ctx = %{flow_id: "f", run_id: "r", node_id: "each", trigger: nil, waiting: fn -> :ok end}
      task = Task.async(fn -> Flows.Nodes.ForEach.run(%{"items" => items}, config, ctx) end)
      {result, started} = each_case(task, length(items), limit, picks, [], [], 0)

      first_fail = Enum.find(items, & &1["fail"])
      most = :atomics.get(counts, 2)

      broke =
        if(most <= limit, do: [], else: [{:most, most}]) ++
          if(length(Enum.uniq(started)) == length(started), do: [], else: [{:twice, started}]) ++
          case {first_fail, result} do
            {nil, {:ok, %{"results" => ^items}}} ->
              if most == min(limit, length(items)), do: [], else: [{:not_used, most}]

            {%{"n" => n}, {:error, message}} ->
              if message == "Item #{n}: no", do: [], else: [{:error, message}]

            _ ->
              [{:result, result}]
          end

      (broke == [])
      |> when_fail(IO.inspect(%{fails: fails, limit: limit, broke: broke}))
      |> collect(if(first_fail, do: :failing, else: :all_ok))
    after
      HalC2.Prop.stop_services()
    end
  end

  # Drives a for each's items: lets one go (the next of `picks` among those going) once
  # every item its limit allows has started, until it answers. Answers what it answered
  # and the items that started, in order.
  defp each_case(task, total, limit, picks, held, started, gone) do
    ref = task.ref

    if length(started) < min(total, limit + gone) or held == [] do
      receive do
        {:started, pid, item} ->
          each_case(task, total, limit, picks, held ++ [pid], started ++ [item["n"]], gone)

        {^ref, result} ->
          Process.demonitor(ref, [:flush])
          {result, started}
      after
        10_000 -> {{:stalled, held, started}, started}
      end
    else
      {pick, picks} = if picks == [], do: {0, []}, else: {hd(picks), tl(picks)}
      {pid, held} = List.pop_at(held, rem(pick, length(held)))
      send(pid, :go)
      each_case(task, total, limit, picks, held, started, gone + 1)
    end
  end

  property "a lock lets one run of a key through at a time, and no runs wait in a loop",
    numtests: HalC2.Prop.numtests(100) do
    forall steps <-
             resize(
               30,
               list(
                 frequency([
                   {3, {:arrive, oneof(~w(a b c))}},
                   {3, {:take, integer(0, 5), oneof(~w(a b c))}},
                   {2,
                    {:together, integer(0, 5), integer(0, 5), oneof(~w(a b c)), oneof(~w(a b c))}},
                   {2, {:finish, integer(0, 5)}},
                   {1, {:kill, integer(0, 5)}}
                 ])
               )
             ) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.start_services([{Registry, keys: :unique, name: HalC2.Flows.Locks}])

            try do
              model = %{runs: [], holders: %{}, waits: %{}}

              {model, broke} =
                Enum.reduce(steps, {model, []}, fn step, {model, broke} ->
                  {model, more} = lock_step(step, model)
                  {model, broke ++ Enum.map(more ++ looped(model), &{step, &1})}
                end)

              broke =
                broke ++
                  for {key, pid} <- model.holders,
                      Flows.Nodes.Lock.holder(key) != pid,
                      do: {:holder, key}

              for pid <- model.runs, do: Process.exit(pid, :kill)

              (broke == [])
              |> when_fail(IO.inspect(%{steps: steps, broke: broke}))
              |> aggregate(Enum.map(steps, &elem(&1, 0)))
            after
              HalC2.Prop.stop_services()
            end
          end,
          fn -> %{steps: steps} end
        )
      end
    end
  end

  # A run reaching a lock on `key` takes it: it holds it, waits while another does, or is
  # refused when that wait would close a loop. Only a run not waiting goes on to take
  # another key or end; any run can be killed. A run that goes lets its keys go, and
  # one run waiting on each (any) takes it.
  defp lock_step({:arrive, key}, model) do
    case_pid = self()
    pid = spawn(fn -> lock_run(case_pid) end)
    lock_take(pid, key, %{model | runs: model.runs ++ [pid]})
  end

  defp lock_step({:take, i, key}, model) do
    case unblocked(model) do
      [] -> {model, []}
      runs -> lock_take(Enum.at(runs, rem(i, length(runs))), key, model)
    end
  end

  defp lock_step({:together, i, j, key, other_key}, model) do
    case unblocked(model) do
      [_, _ | _] = runs ->
        pid = Enum.at(runs, rem(i, length(runs)))
        rest = List.delete(runs, pid)
        lock_together([{pid, key}, {Enum.at(rest, rem(j, length(rest))), other_key}], model)

      _ ->
        {model, []}
    end
  end

  defp lock_step({how, i}, model) do
    pick = if how == :finish, do: unblocked(model), else: model.runs

    case pick do
      [] -> {model, []}
      runs -> lock_end(how, Enum.at(runs, rem(i, length(runs))), model)
    end
  end

  defp unblocked(model), do: Enum.reject(model.runs, &Map.has_key?(model.waits, &1))

  # A run: it takes each key it is sent, saying what came of it, until it ends.
  defp lock_run(case_pid) do
    receive do
      {:take, key} ->
        case Flows.Nodes.Lock.hold(key, fn -> send(case_pid, {:waits, self(), key}) end) do
          :ok -> send(case_pid, {:holds, self(), key})
          {:error, message} -> send(case_pid, {:refused, self(), key, message})
        end

        lock_run(case_pid)

      :finish ->
        :ok
    end
  end

  defp lock_take(pid, key, model) do
    send(pid, {:take, key})
    expected = expect(pid, key, model)

    receive do
      {:holds, ^pid, ^key} ->
        {put_in(model, [:holders, key], pid), was(:holds, expected, key) ++ stray()}

      {:waits, ^pid, ^key} ->
        {put_in(model, [:waits, pid], key), was(:waits, expected, key) ++ stray()}

      {:refused, ^pid, ^key, message} ->
        named = if message =~ "Waiting for #{key} ", do: [], else: [{:message, message}]
        {model, was(:refused, expected, key) ++ named ++ stray()}
    after
      10_000 -> {model, [:stalled]}
    end
  end

  # Two runs take their keys at once. What came of it is what one order of the two
  # takes, one after the other, comes to; the model goes on as that order left it.
  defp lock_together(takes, model) do
    for {pid, key} <- takes, do: send(pid, {:take, key})
    got = Enum.map(takes, fn {pid, key} -> answer(pid, key) end)
    seen = Enum.map(got, &shown/1)

    orders =
      for order <- [takes, Enum.reverse(takes)],
          {done, ^seen} <- [take_in_order(order, takes, model)],
          do: done

    named =
      for {:refused, message, key} <- got,
          not (message =~ "Waiting for #{key} "),
          do: {:message, message}

    case orders do
      [done | _] -> {done, named ++ stray()}
      [] -> {model, [{:together, takes, got}] ++ named ++ stray()}
    end
  end

  # The model after `order`, and what each take in `takes` came to in it.
  defp take_in_order(order, takes, model) do
    {model, came} =
      Enum.reduce(order, {model, %{}}, fn {pid, key}, {model, came} ->
        case expect(pid, key, model) do
          :holds -> {put_in(model, [:holders, key], pid), Map.put(came, pid, :holds)}
          :waits -> {put_in(model, [:waits, pid], key), Map.put(came, pid, :waits)}
          :refused -> {model, Map.put(came, pid, {:refused, key})}
        end
      end)

    {model, Enum.map(takes, fn {pid, _key} -> came[pid] end)}
  end

  # An answer as the model has it: a refusal of its key, whatever it said.
  defp shown({:refused, _message, key}), do: {:refused, key}
  defp shown(came), do: came

  # What came of `pid` taking `key`: it holds it, waits, or was refused (with what).
  defp answer(pid, key) do
    receive do
      {:holds, ^pid, ^key} -> :holds
      {:waits, ^pid, ^key} -> :waits
      {:refused, ^pid, ^key, message} -> {:refused, message, key}
    after
      10_000 -> :stalled
    end
  end

  defp was(got, got, _key), do: []
  defp was(got, expected, key), do: [{got, key, expected}]

  # What taking `key` comes to for `pid`: free or its own, it holds it; held by a run
  # whose waits lead back to `pid`, it is refused; otherwise it waits.
  defp expect(pid, key, model) do
    case model.holders[key] do
      nil -> :holds
      ^pid -> :holds
      holder -> if leads_to?(holder, pid, model, []), do: :refused, else: :waits
    end
  end

  # Whether the waits from `from`, each on a key the next run holds, reach `pid`.
  defp leads_to?(pid, pid, _model, _seen), do: true

  defp leads_to?(from, pid, model, seen) do
    with key when is_binary(key) <- model.waits[from],
         false <- key in seen,
         holder when is_pid(holder) <- model.holders[key] do
      leads_to?(holder, pid, model, [key | seen])
    else
      _ -> false
    end
  end

  # The runs whose waits lead back to themselves: a loop that never ends.
  defp looped(model) do
    for {pid, key} <- model.waits,
        holder = model.holders[key],
        is_pid(holder) and leads_to?(holder, pid, model, [key]),
        do: {:loop, key}
  end

  defp lock_end(how, pid, %{runs: runs} = model) do
    ref = Process.monitor(pid)
    if how == :finish, do: send(pid, :finish), else: Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      10_000 -> :stalled
    end

    {gone, holders} = Map.split_with(model.holders, fn {_, holder} -> holder == pid end)
    model = %{model | runs: List.delete(runs, pid), holders: holders}
    model = %{model | waits: Map.delete(model.waits, pid)}

    Enum.reduce(Map.keys(gone), {model, []}, fn key, {model, broke} ->
      case for({waiter, ^key} <- model.waits, do: waiter) do
        [] ->
          {model, broke}

        waiters ->
          receive do
            {:holds, next, ^key} ->
              more = if next in waiters, do: [], else: [{:not_waiting, key}]

              model = %{
                model
                | waits: Map.delete(model.waits, next),
                  holders: Map.put(model.holders, key, next)
              }

              {model, broke ++ more}
          after
            10_000 -> {model, broke ++ [{:none_took, key}]}
          end
      end
    end)
    |> then(fn {model, broke} -> {model, broke ++ stray()} end)
  end

  # A run that says it holds a key, or was refused one, when the model has nothing come
  # of it: two through at once, or a refusal out of nowhere.
  defp stray do
    receive do
      {:holds, _pid, key} -> [{:two_hold, key}]
      {:refused, _pid, key, _} -> [{:stray_refusal, key}]
    after
      0 -> []
    end
  end

  defp out("trigger.manual"), do: "event"
  defp out(_step), do: "got"

  # The model: each node's `{status, inputs it got}`, in index order.
  defp gated(types, edges, fired) do
    types
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {type, i}, acc ->
      into = for {from, ^i, port} <- edges, do: {port, acc[from] |> elem(0)}
      done = for {port, "completed"} <- into, uniq: true, do: port
      fed = for {port, _} <- into, uniq: true, do: port

      entry =
        cond do
          type == "trigger.manual" ->
            if(i == fired, do: {"completed", nil}, else: {"skipped", nil})

          into != [] and done == [] ->
            {"skipped", nil}

          type == "prop.strict" and "a" in fed and "a" not in done ->
            {"skipped", nil}

          type == "prop.strict" and "a" not in fed ->
            {"failed", nil}

          true ->
            {"completed", Enum.sort(done)}
        end

      Map.put(acc, i, entry)
    end)
  end

  # A node that bills `n` requests (`n` from its trigger's payload), at most 4 an hour
  # and on its own at most once every 30 minutes; it tells the case each one billed.
  defmodule Paid do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @limits %{
      "billed" => ["bill"],
      "requests" => 4,
      "windowMinutes" => 60,
      "minIntervalMinutes" => 30
    }

    def limits, do: @limits

    @impl true
    def spec do
      spec(%{
        "type" => "prop.paid",
        "label" => "Paid",
        "description" => "Bills by the request.",
        "category" => "integration",
        "role" => "step",
        "inputs" => [input("value", "Value", "any")],
        "outputs" => [output("value", "Value", "any")],
        "limits" => @limits
      })
    end

    @impl true
    def run(inputs, _config, ctx) do
      case_pid = Application.get_env(:hal_c2, :prop_paid_case)
      n = (inputs["value"] || %{})["n"] || 0

      Enum.reduce_while(1..n//1, {:ok, %{"value" => n}}, fn _, ok ->
        case ctx.bill.("bill") do
          :ok ->
            send(case_pid, {:billed, ctx.run_id, HalC2.Flows.Meter.now()})
            {:cont, ok}

          {:error, why} ->
            {:halt, {:error, why}}
        end
      end)
    end
  end

  @paid_start 1_800_000_000_000

  property "a paid node never bills past its floor, across runs, triggers and restarts",
    numtests: HalC2.Prop.numtests(40) do
    forall steps <-
             resize(
               20,
               list(
                 frequency([
                   {5, {:fire, oneof([:schedule, :hand, :agent]), choose(1, 3)}},
                   {2, {:later, oneof([5, 10, 30, 45, 60])}},
                   {1, :restart}
                 ])
               )
             ) do
      # More restarts than `HalC2.Flows.Supervisor`'s intensity end it.
      steps = at_most(steps, :restart, 3)

      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            HalC2.Prop.put_env(:flow_node_types, [Paid])
            HalC2.Prop.put_env(:prop_paid_case, self())
            clock = :counters.new(1, [])
            HalC2.Prop.put_env(:flow_meter_clock, fn -> @paid_start + :counters.get(clock, 1) end)

            try do
              {flow_id, sources} = paid_flow()

              {_model, billed, failures} =
                Enum.reduce(steps, {nil, [], []}, fn
                  {:later, minutes}, acc ->
                    :counters.add(clock, 1, minutes * 60_000)
                    acc

                  :restart, acc ->
                    :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
                    :ok = HalC2.Prop.restart_service(HalC2.Streams)
                    acc

                  {:fire, how, n}, {model, billed, failures} ->
                    {run_id, got} = paid_fire(flow_id, sources, how, n)
                    now = @paid_start + :counters.get(clock, 1)
                    {model, expected} = paid_model(model, run_id, now, how != :schedule, n)
                    broke = if got == expected, do: [], else: [{:bills, run_id, got, expected}]
                    times = List.duplicate({now, run_id, how}, got)
                    {model, billed ++ times, failures ++ broke}
                end)

              failures = failures ++ paid_floor(billed)

              (failures == [])
              |> when_fail(IO.inspect(%{steps: steps, failures: failures}))
              |> aggregate(Enum.map(steps, &if(is_tuple(&1), do: elem(&1, 0), else: &1)))
            after
              HalC2.Prop.stop_services()
            end
          end,
          fn -> %{steps: steps} end
        )
      end
    end
  end

  # A flow that is on: a schedule-like manual trigger and an agent's tool, both feeding
  # one paid node.
  defp paid_flow do
    {:ok, %{"id" => flow_id}} = Flows.create("Paid")

    [manual, tool, paid] =
      for {type, y, config} <- [
            {"trigger.manual", 0, %{}},
            {"trigger.mcpTool", 100, %{"name" => "paid"}},
            {"prop.paid", 200, %{}}
          ] do
        {:ok, node} =
          Flows.add_node(%{
            "flowId" => flow_id,
            "type" => type,
            "position" => %{"x" => 0, "y" => y},
            "config" => config
          })

        node["id"]
      end

    for {source, port} <- [{manual, "event"}, {tool, "arguments"}] do
      {:ok, _} =
        Flows.connect(%{
          "flowId" => flow_id,
          "from" => %{"nodeId" => source, "port" => port},
          "to" => %{"nodeId" => paid, "port" => "value"}
        })
    end

    {:ok, _} = Flows.set_enabled(flow_id, true)
    {flow_id, %{manual: manual, tool: tool}}
  end

  # Fires the flow as `how` would and answers the run and how many requests it billed.
  defp paid_fire(flow_id, sources, how, n) do
    {node_id, by_hand} =
      case how do
        :schedule -> {sources.manual, false}
        :hand -> {sources.manual, true}
        :agent -> {sources.tool, false}
      end

    {:ok, run, _} =
      Live.call(flow_id, %{
        node_id: node_id,
        payload: %{"n" => n},
        key: "#{how}:" <> HalC2.Environment.uuid4(),
        summary: "Prop",
        coalesce: false,
        by_hand: by_hand
      })

    {run["id"], paid_billed(run["id"], 0)}
  end

  defp paid_billed(run_id, seen) do
    receive do
      {:billed, ^run_id, _at} -> paid_billed(run_id, seen + 1)
    after
      0 -> seen
    end
  end

  # The floor as the model keeps it: the times billed in the window and when the last
  # run that billed began. Answers the model after a run asking `n`, and how many it bills.
  defp paid_model(model, _run_id, now, asked?, n) do
    %{"requests" => budget, "windowMinutes" => window, "minIntervalMinutes" => interval} =
      Paid.limits()

    {at, last} = model || {[], nil}
    at = Enum.filter(at, &(&1 > now - window * 60_000))
    waits? = not asked? and last != nil and now - last < interval * 60_000
    bills = if waits?, do: 0, else: min(n, budget - length(at))

    case bills do
      0 -> {{at, last}, 0}
      bills -> {{at ++ List.duplicate(now, bills), now}, bills}
    end
  end

  # What the floor promises of everything billed, whatever the model says.
  defp paid_floor(billed) do
    %{"requests" => budget, "windowMinutes" => window, "minIntervalMinutes" => interval} =
      Paid.limits()

    over =
      for {t, _, _} <- billed,
          count = Enum.count(billed, fn {u, _, _} -> u > t - window * 60_000 and u <= t end),
          count > budget,
          uniq: true,
          do: {:over_budget, t, count}

    starts =
      billed
      |> Enum.uniq_by(fn {_, run, _} -> run end)

    soon =
      for {{t, run, :schedule}, i} <- Enum.with_index(starts),
          i > 0,
          {prev, _, _} = Enum.at(starts, i - 1),
          t - prev < interval * 60_000,
          do: {:too_soon, run, t - prev}

    over ++ soon
  end

  # --- an agent's tools under renames -------------------------------------------------

  @tools ~w(digest summarize)

  property "an agent's tool call runs on the flow it matched, as the tool it was called",
    numtests: HalC2.Prop.numtests(30) do
    forall {names, steps} <-
             {{oneof(@tools), oneof(@tools)},
              resize(
                14,
                list(
                  frequency([
                    {4, {:call, oneof(@tools)}},
                    {2, {:rename, oneof([0, 1]), oneof(@tools)}},
                    {3, {:let_go, oneof([0, 1])}}
                  ])
                )
              )} do
      trap_exit do
        start()
        HalC2.Prop.put_env(:flow_node_types, HalC2.Test.FlowNodes.modules())
        HalC2.Prop.put_env(:flow_test_hold, self())

        try do
          model = %{flows: tool_flows(names), running: %{}, queue: %{0 => [], 1 => []}}

          {model, failures} =
            Enum.reduce(steps, {model, []}, fn step, {model, failures} ->
              {model, broke} = tool_step(step, model)
              {model, failures ++ Enum.map(broke, &{step, &1})}
            end)

          # Every call answers once what it waits behind is let go.
          {_model, broke} =
            Enum.reduce([0, 1], {model, []}, fn i, {model, broke} ->
              {model, more} = tool_drain(model, i)
              {model, broke ++ more}
            end)

          stray =
            receive do
              {:flow_held, run_id, _pid} -> [{:stray_run, run_id}]
            after
              0 -> []
            end

          failures = failures ++ Enum.map(broke ++ stray, &{:drain, &1})

          (failures == [])
          |> when_fail(IO.inspect(%{names: names, steps: steps, failures: failures}))
          |> aggregate(Enum.map(steps, &elem(&1, 0)))
        after
          HalC2.Prop.stop_services()
        end
      end
    end
  end

  # Two flows that are on, each an agent's tool named as `names` says feeding a step
  # that holds until let go; in the order a call looks them up (by id).
  defp tool_flows({first, second}) do
    for name <- [first, second] do
      {:ok, %{"id" => flow_id}} = Flows.create("Tool #{name}")

      [tool, hold] =
        for {type, y} <- [{"trigger.mcpTool", 0}, {"test.hold", 100}] do
          {:ok, node} =
            Flows.add_node(%{
              "flowId" => flow_id,
              "type" => type,
              "position" => %{"x" => 0, "y" => y}
            })

          node["id"]
        end

      {:ok, _} =
        Flows.update_node(%{"flowId" => flow_id, "nodeId" => tool, "config" => %{"name" => name}})

      {:ok, _} =
        Flows.connect(%{
          "flowId" => flow_id,
          "from" => %{"nodeId" => tool, "port" => "arguments"},
          "to" => %{"nodeId" => hold, "port" => "value"}
        })

      {:ok, _} = Flows.set_enabled(flow_id, true)
      %{id: flow_id, tool: tool, name: name}
    end
    |> Enum.sort_by(& &1.id)
  end

  # One step against the flows: the model after it, and what broke while it ran. A call
  # reaches the first flow offering its name, runs at once on a flow with nothing going,
  # and otherwise waits behind what is.
  defp tool_step({:call, name}, model) do
    target = Enum.find_index(model.flows, &(&1.name == name))
    lives = for flow <- model.flows, pid = live(flow.id), do: {pid, flow}
    for {pid, _} <- lives, do: :erlang.trace(pid, true, [:receive])
    task = Task.async(fn -> Flows.call_tool(name, %{}) end)

    try do
      case target do
        nil ->
          case Task.yield(task, @wait) do
            {:ok, nil} -> {model, []}
            other -> {model, [{:unoffered_answered, other}]}
          end

        i ->
          receive do
            {:trace, pid, :receive, {:"$gen_call", _, {:fire, _, true}}} ->
              {_, flow} = List.keyfind(lives, pid, 0)
              # Handled once the Live answers a call behind it.
              _ = :sys.get_state(pid)

              cond do
                flow.id != Enum.at(model.flows, i).id ->
                  {model, [{:wrong_flow, flow.id}]}

                Map.has_key?(model.running, i) ->
                  {update_in(model.queue[i], &(&1 ++ [{task, name}])), []}

                true ->
                  tool_started(model, i, task, name)
              end
          after
            @wait -> {model, [:never_fired]}
          end
      end
    after
      for {pid, _} <- lives, do: :erlang.trace(pid, false, [:receive])
      for {pid, _} <- lives, do: flush_traces(pid)
    end
  end

  defp tool_step({:rename, i, name}, model) do
    flow = Enum.at(model.flows, i)

    {:ok, _} =
      Flows.update_node(%{
        "flowId" => flow.id,
        "nodeId" => flow.tool,
        "config" => %{"name" => name}
      })

    {%{model | flows: List.replace_at(model.flows, i, %{flow | name: name})}, []}
  end

  defp tool_step({:let_go, i}, model) do
    case model.running[i] do
      nil -> {model, []}
      going -> tool_finish(model, i, going)
    end
  end

  # Lets the run going on flow `i` finish, and starts what waits behind it.
  defp tool_finish(model, i, {task, pid}) do
    send(pid, :let_go)

    broke =
      case Task.yield(task, @wait) do
        {:ok, {:ok, _}} -> []
        other -> [{:held_call_answered, other}]
      end

    {model, more} = tool_next(%{model | running: Map.delete(model.running, i)}, i)
    {model, broke ++ more}
  end

  # The next call waiting on flow `i` runs when its flow's tool still has the name it
  # was called by, and fails without running anything otherwise.
  defp tool_next(model, i) do
    case model.queue[i] do
      [] ->
        {model, []}

      [{task, called} | rest] ->
        model = put_in(model.queue[i], rest)

        if Enum.at(model.flows, i).name == called do
          tool_started(model, i, task, called)
        else
          case Task.yield(task, @wait) do
            {:ok, {:error, "flow_failed", "The tool it was called as changed before it ran."}} ->
              tool_next(model, i)

            other ->
              {model, [{:renamed_ran, called, other}]}
          end
        end
    end
  end

  defp tool_started(model, i, task, _name) do
    flow = Enum.at(model.flows, i)

    receive do
      {:flow_held, run_id, pid} ->
        runs = Streams.state(Flows.stream_id(flow.id)) |> HalC2.StreamState.get("flowRun")
        broke = if Map.has_key?(runs, run_id), do: [], else: [{:held_elsewhere, run_id}]
        {put_in(model.running[i], {task, pid}), broke}
    after
      @wait -> {model, [{:never_ran, flow.id}]}
    end
  end

  defp tool_drain(model, i) do
    case model.running[i] do
      nil ->
        {model, []}

      going ->
        {model, broke} = tool_finish(model, i, going)
        {model, more} = tool_drain(model, i)
        {model, broke ++ more}
    end
  end

  defmodule AgentEffectsStub do
    use GenServer

    def start_link(_),
      do: GenServer.start_link(__MODULE__, nil, name: HalC2.Orchestration.Effects)

    def child_spec(arg), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}}

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call(_req, _from, state), do: {:reply, :ok, state}
  end

  property "a run waiting on an agent holds no flow frames and goes on once without duplicating work",
    numtests: HalC2.Prop.numtests(20) do
    forall steps <-
             resize(
               8,
               list(
                 frequency([
                   {4, :reload},
                   {3, :note},
                   {2, :noop},
                   {1, :cancel},
                   {1, :restart},
                   {1, :crash},
                   {1, :kill},
                   {2, {:finish, oneof(~w(completed failed))}}
                 ])
               )
             ) do
      steps = at_most(steps, :restart, 2)

      trap_exit do
        home = start_agent()
        HalC2.Prop.put_env(:flow_node_types, [Probe])
        HalC2.Prop.put_env(:flow_test_probe, self())

        try do
          HalC2.Prop.explain(fn -> agent_case(steps, home) end, fn -> flow_report(steps) end)
        after
          HalC2.Prop.stop_services()
        end
      end
    end
  end

  defp start_agent do
    home = HalC2.Prop.scratch_home("flows-agent")
    work = Path.join(home, "work")
    File.mkdir_p!(work)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      AgentEffectsStub,
      HalC2.Flows.Supervisor
    ])

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p",
        "title" => "Prop",
        "workspaceRoot" => work
      })

    home
  end

  defp agent_case(steps, home) do
    {flow, run_id, thread_id} = agent_run()

    {outcome, broke} =
      Enum.reduce(steps, {nil, []}, fn step, {outcome, broke} ->
        {outcome, more} = agent_step(step, outcome, flow, run_id, thread_id)
        step_done(step, outcome)
        {outcome, broke ++ Enum.map(more, &{step, &1})}
      end)

    # If the agent thread is still running at the end of the trace, complete it now.
    {outcome, broke} =
      case outcome do
        nil ->
          {outcome, more} = agent_step({:finish, "completed"}, nil, flow, run_id, thread_id)
          {outcome, broke ++ more}

        _ ->
          {outcome, broke}
      end

    ran = ran()
    run = receipt(flow.id, run_id)

    threads =
      home
      |> Path.join("hal-c2.sqlite")
      |> HalC2.Store.list_streams()
      |> Enum.count(&(&1.kind == "thread"))

    {expected_status, expected_ran} =
      case outcome do
        "completed" -> {"completed", [{"after", "agent done"}]}
        "failed" -> {"failed", []}
        :cut_off -> {"failed", []}
        :cancelled -> {"cancelled", []}
      end

    broke =
      broke ++
        if(threads == 1, do: [], else: [{:duplicate_threads, threads}]) ++
        if(outcome == :cut_off or run["nodes"][flow.agent]["threadId"] == thread_id,
          do: [],
          else: [{:thread_changed, run["nodes"][flow.agent]["threadId"], thread_id}]
        ) ++
        if(run["status"] == expected_status, do: [], else: [{:run_status, run["status"]}]) ++
        if(ran == expected_ran, do: [], else: [{:ran, ran, expected_ran}])

    report = broke != [] && flow_report(steps)

    (broke == [])
    |> when_fail(IO.inspect(%{broke: broke, report: report}, limit: :infinity))
    |> aggregate(Enum.map(steps, &if(is_tuple(&1), do: elem(&1, 0), else: &1)))
  end

  defp agent_run do
    {:ok, %{"id" => flow_id}} = Flows.create("ParkedAgent")
    Process.put({__MODULE__, :flow}, flow_id)

    {:ok, trigger} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "trigger.manual",
        "position" => %{"x" => 0, "y" => 0},
        "config" => %{}
      })

    {:ok, prompt} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "text.template",
        "position" => %{"x" => 0, "y" => 1},
        "config" => %{"template" => "{{prompt}}"}
      })

    {:ok, agent} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "agent.run",
        "position" => %{"x" => 0, "y" => 2},
        "config" => %{"projectId" => "p"}
      })

    {:ok, probe} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "prop.probe",
        "position" => %{"x" => 0, "y" => 3},
        "config" => %{"branch" => "after"}
      })

    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => trigger["id"], "port" => "event"},
        "to" => %{"nodeId" => prompt["id"], "port" => "variables"}
      })

    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => prompt["id"], "port" => "text"},
        "to" => %{"nodeId" => agent["id"], "port" => "prompt"}
      })

    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => agent["id"], "port" => "text"},
        "to" => %{"nodeId" => probe["id"], "port" => "value"}
      })

    {:ok, _} = Flows.set_enabled(flow_id, true)

    {:ok, %{"runId" => run_id}} =
      Flows.run_now(%{"flowId" => flow_id, "inputs" => %{"prompt" => "go"}})

    true =
      await_receipt(flow_id, run_id, fn run ->
        entry = run["nodes"][agent["id"]]
        entry["status"] == "waiting" and is_binary(entry["threadId"])
      end)

    thread_id = receipt(flow_id, run_id)["nodes"][agent["id"]]["threadId"]
    {%{id: flow_id, agent: agent["id"]}, run_id, thread_id}
  end

  defp agent_step(:reload, nil, flow, run_id, _thread_id) do
    {nil, agent_waiting(flow, run_id) ++ reload_and_purge()}
  end

  defp agent_step(:reload, outcome, _flow, _run_id, _thread_id), do: {outcome, []}

  defp agent_step(:note, nil, flow, run_id, thread_id) do
    id = "msg-#{System.unique_integer([:positive])}"
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    {:ok, _} =
      Streams.commit(thread_id, :thread, [
        {"message", id,
         %{
           "s" => %{
             "id" => id,
             "role" => "assistant",
             "text" => "still working",
             "streaming" => true,
             "createdAt" => now,
             "updatedAt" => now
           }
         }}
      ])

    {nil, agent_waiting(flow, run_id)}
  end

  defp agent_step(:note, outcome, _flow, _run_id, _thread_id), do: {outcome, []}

  defp agent_step(:noop, nil, flow, run_id, _thread_id) do
    case Registry.lookup(Flows.Registry, {:run, flow.id, run_id}) do
      [{pid, _}] -> send(pid, {:hal_c2_stream, "noop", %{}})
      [] -> :ok
    end

    {nil, agent_waiting(flow, run_id)}
  end

  defp agent_step(:noop, outcome, _flow, _run_id, _thread_id), do: {outcome, []}

  defp agent_step(:restart, nil, flow, run_id, _thread_id) do
    :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
    ok? = await_receipt(flow.id, run_id, &(&1["status"] == "failed"))
    {:cut_off, if(ok?, do: [], else: [:not_cut_off])}
  end

  defp agent_step(:restart, outcome, _flow, _run_id, _thread_id) do
    :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
    {outcome, []}
  end

  defp agent_step(:crash, nil, flow, run_id, _thread_id) do
    case live(flow.id) do
      nil ->
        {:cut_off, [:no_live]}

      live ->
        refs = monitor_live(live)
        catch_exit(GenServer.call(live, :no_such_call))
        downs = Enum.flat_map(refs, &await_down/1)
        Live.ensure(flow.id)
        ok? = await_receipt(flow.id, run_id, &(&1["status"] == "failed"))
        {:cut_off, downs ++ if(ok?, do: [], else: [:not_cut_off])}
    end
  end

  defp agent_step(:crash, outcome, _flow, _run_id, _thread_id), do: {outcome, []}

  defp agent_step(:kill, nil, flow, run_id, _thread_id) do
    case live(flow.id) do
      nil ->
        {:cut_off, [:no_live]}

      live ->
        refs = monitor_live(live)
        Process.exit(live, :kill)
        downs = Enum.flat_map(refs, &await_down/1)
        Live.ensure(flow.id)
        ok? = await_receipt(flow.id, run_id, &(&1["status"] == "failed"))
        {:cut_off, downs ++ if(ok?, do: [], else: [:not_cut_off])}
    end
  end

  defp agent_step(:kill, outcome, _flow, _run_id, _thread_id), do: {outcome, []}

  defp agent_step(:cancel, nil, flow, run_id, _thread_id) do
    case Flows.cancel_run(%{"flowId" => flow.id, "runId" => run_id}) do
      {:ok, _} ->
        ok? = await_receipt(flow.id, run_id, &(&1["status"] == "cancelled"))
        {:cancelled, if(ok?, do: [], else: [:not_cancelled])}

      other ->
        {nil, [{:cancel, other}]}
    end
  end

  defp agent_step(:cancel, outcome, _flow, _run_id, _thread_id), do: {outcome, []}

  defp agent_step({:finish, status}, nil, flow, run_id, thread_id) do
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    [thread_run | _] = HalC2.StreamState.list(Streams.state(thread_id), "run")

    changes =
      if status == "completed" do
        msg_id = "msg-final-#{System.unique_integer([:positive])}"

        [
          {"message", msg_id,
           %{
             "s" => %{
               "id" => msg_id,
               "role" => "assistant",
               "text" => "agent done",
               "streaming" => false,
               "runId" => thread_run["id"],
               "createdAt" => now,
               "updatedAt" => now
             }
           }},
          {"run", thread_run["id"],
           %{"s" => Map.merge(thread_run, %{"status" => "completed", "updatedAt" => now})}}
        ]
      else
        [
          {"run", thread_run["id"],
           %{
             "s" =>
               Map.merge(thread_run, %{
                 "status" => "failed",
                 "error" => "boom",
                 "updatedAt" => now
               })
           }}
        ]
      end

    {:ok, _} = Streams.commit(thread_id, :thread, changes)
    ok? = await_receipt(flow.id, run_id, &(&1["status"] == status))
    {status, if(ok?, do: [], else: [{:did_not_finish, status}])}
  end

  defp agent_step({:finish, _}, outcome, _flow, _run_id, _thread_id), do: {outcome, []}

  defp agent_waiting(flow, run_id) do
    ok? =
      await_receipt(flow.id, run_id, fn run ->
        run["nodes"][flow.agent]["status"] == "waiting" and run["status"] == "waiting"
      end)

    parked? =
      case Registry.lookup(Flows.Registry, {:run, flow.id, run_id}) do
        [{pid, _}] -> await_hibernated(pid)
        [] -> false
      end

    if(ok?, do: [], else: [:not_agent_waiting]) ++
      if(parked?, do: [], else: [:not_hibernated]) ++
      holds_nothing()
  end

  # Whether `pid` gets to sleep in `:erlang.hibernate/3`, parked with an empty stack, as
  # its scheduler reports it going out there. A task of its own hears the trace, so
  # none of it is left for a later wait on the same process.
  defp await_hibernated(pid) do
    hibernate = {:erlang, :hibernate, 3}

    parked? =
      Task.async(fn ->
        session = :trace.session_create(__MODULE__, self(), [])
        :trace.process(session, pid, true, [:running])

        # Traced first and looked at after, so going to sleep either side of the trace
        # is seen.
        parked? =
          Process.info(pid, :current_function) == {:current_function, hibernate} or
            receive do
              {:trace, ^pid, :out, ^hibernate} -> true
            after
              @wait -> false
            end

        :trace.session_destroy(session)
        parked?
      end)
      |> Task.await(:infinity)

    if not parked?, do: ran_out({:hibernated, pid})
    parked?
  end

  # --- turn and page triggers ----------------------------------------------------------

  property "trigger.turn filters projects and statuses, suppresses self-flow turns, and deduplicates by runId across restarts",
    numtests: HalC2.Prop.numtests(30) do
    forall steps <-
             resize(
               16,
               list(
                 frequency([
                   {6,
                    {:turn, oneof(~w(proj-a proj-b)),
                     oneof(~w(completed failed interrupted cancelled)), oneof(~w(r1 r2 r3 r4)),
                     origin()}},
                   # A turn that committed before a flow went off and on again, or before
                   # its trigger was edited and edited back: the flow armed since is a
                   # new activation, which it never starts.
                   {2,
                    {:stale_turn, oneof([:flow_a, :flow_b, :flow_c]), oneof(~w(proj-a proj-b)),
                     oneof(~w(completed failed)), oneof(~w(r1 r2 r3 r4)), oneof([:user, :flow_b]),
                     oneof([:re_enabled, :edited_back])}},
                   # A turn that reaches flow_a's Live after new settings for its trigger
                   # committed, or new ones and then the old ones again, but before the
                   # Live armed again: it starts nothing.
                   {2,
                    {:edited_turn, oneof(~w(proj-a proj-b)), oneof(~w(completed failed)),
                     oneof(~w(r1 r2 r3 r4)), oneof([:user, :flow_b]),
                     oneof([:edited, :edited_back])}},
                   # A turn whose run flow_a's Live appends just after flow_a is turned
                   # off, or off and on again (`:off_on`), its own read of the flow
                   # done: refused, a cancelled run that never ran. The flow is turned
                   # on again after.
                   {2,
                    {:off_turn, oneof(~w(proj-a proj-b)), oneof(~w(completed failed)),
                     oneof(~w(r1 r2 r3 r4)), oneof([:user, :flow_b]), oneof([:off, :off_on])}},
                   {1, :restart}
                 ])
               )
             ) do
      steps = at_most(steps, :restart, 3)

      trap_exit do
        start()
        HalC2.Prop.put_env(:flow_node_types, [Probe])
        HalC2.Prop.put_env(:flow_test_probe, self())

        try do
          turn_trigger_case(steps)
        after
          HalC2.Prop.stop_services()
        end
      end
    end
  end

  defp turn_trigger_case(steps) do
    flows = [
      trigger_probe_flow(:flow_a, "trigger.turn", %{
        "projectId" => "proj-a",
        "statuses" => ~w(completed failed)
      }),
      trigger_probe_flow(:flow_b, "trigger.turn", %{
        "projectId" => "proj-a",
        "ignoreFlowThreads" => false
      }),
      trigger_probe_flow(:flow_c, "trigger.turn", %{
        "ignoreFlowThreads" => false
      })
    ]

    flow_ids = Map.new(flows, &{&1.tag, &1.id})

    init_model = %{
      seen: Map.new(flows, &{&1.tag, MapSet.new()}),
      refused: Map.new(flows, &{&1.tag, 0}),
      expected: []
    }

    {model, broke} =
      Enum.reduce(steps, {init_model, []}, fn
        :restart, {model, broke} ->
          :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
          await_flows_booted()
          {model, broke}

        {:turn, project, status, run_id, origin}, {model, broke} ->
          event = turn_step_event(project, status, run_id, origin, flow_ids)
          :ok = Flows.turn_event(event)
          turn_step_check(flows, model, broke, event, nil)

        {:stale_turn, tag, project, status, run_id, origin, how}, {model, broke} ->
          event = turn_step_event(project, status, run_id, origin, flow_ids)
          # The activations armed when the turn committed, read before the flow goes
          # off and on again, as `HalC2.Orchestration.TurnWriter` reads them.
          armed = HalC2.Flows.Live.activations(:turn)

          case how do
            :re_enabled ->
              {:ok, _} = Flows.set_enabled(flow_ids[tag], false)
              {:ok, _} = Flows.set_enabled(flow_ids[tag], true)

            :edited_back ->
              {node_id, config} = turn_node(flow_ids[tag])
              ignore = config["ignoreFlowThreads"]

              for value <- [ignore != true, ignore],
                  do:
                    {:ok, _} = set_turn_config(flow_ids[tag], node_id, "ignoreFlowThreads", value)
          end

          :ok = Flows.turn_event(event, armed: armed)
          turn_step_check(flows, model, broke, event, tag)

        {:edited_turn, project, status, run_id, origin, how}, {model, broke} ->
          event = turn_step_event(project, status, run_id, origin, flow_ids)
          edit_during_turn(flow_ids[:flow_a], event, turn_model_hears?(hd(flows), event), how)
          turn_step_check(flows, model, broke, event, :flow_a)

        {:off_turn, project, status, run_id, origin, how}, {model, broke} ->
          event = turn_step_event(project, status, run_id, origin, flow_ids)

          # Only a turn flow_a hears and has no receipt for appends a run.
          appends? =
            turn_model_hears?(hd(flows), event) and
              not MapSet.member?(model.seen[:flow_a], run_id)

          started = off_during_turn(flow_ids[:flow_a], event, appends?, how)
          model = if appends?, do: update_in(model.refused[:flow_a], &(&1 + 1)), else: model
          turn_step_check(flows, model, broke ++ started, event, :flow_a)
      end)

    turn_trigger_verdict(steps, flows, model, broke)
  end

  defp turn_node(flow_id) do
    [node] =
      for {id, %{"type" => "trigger.turn"} = node} <-
            Flows.graph(Streams.state(Flows.stream_id(flow_id))).nodes,
          do: {id, node["config"]}

    node
  end

  defp set_turn_config(flow_id, node_id, key, value),
    do:
      Flows.update_node(%{"flowId" => flow_id, "nodeId" => node_id, "config" => %{key => value}})

  # Delivers `event` to the flow's Live under the activation armed now, but lets the
  # Live take it only once its trigger's settings changed (its statuses reordered,
  # which hears the same turns), or changed and changed back (`:edited_back`), and
  # before it arms again (`Flows.transact/2`).
  defp edit_during_turn(flow_id, event, heard?, how) do
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    armed = Live.activations(:turn)
    {node_id, config} = turn_node(flow_id)

    try do
      :ok = :sys.suspend(live)
      :erlang.trace(live, true, [:receive])
      dispatch = Task.async(fn -> Flows.turn_event(event, armed: armed) end)

      if heard?,
        do: assert_receive({:trace, ^live, :receive, {:"$gen_call", _, {:fire, _, _}}}, 10_000)

      values =
        case how do
          :edited -> [Enum.reverse(config["statuses"])]
          :edited_back -> [Enum.reverse(config["statuses"]), config["statuses"]]
        end

      # Each edit commits, then waits on the suspended Live to arm again.
      edits =
        for value <- values do
          edit = Task.async(fn -> set_turn_config(flow_id, node_id, "statuses", value) end)
          assert_receive {:trace, ^live, :receive, {:"$gen_call", _, :rearm}}, 10_000
          edit
        end

      :erlang.trace(live, false, [:receive])
      :ok = :sys.resume(live)
      :ok = Task.await(dispatch)
      for edit <- edits, do: {:ok, _} = Task.await(edit)
      flush_traces(live)
    after
      release([live])
    end
  end

  # Delivers `event` to flow_a's Live, which reads the flow as on, then appends its run
  # once the turning off, or off and on again (`:off_on`), committed after the append's
  # own read (`appends?`), and to the other flows after; then turns the flow on again.
  # Any task the refused run started or receipt it wrote comes back as a break.
  defp off_during_turn(flow_id, event, appends?, how) do
    {mine, others} = Enum.split_with(Live.activations(:turn), &(elem(&1, 0) == flow_id))

    if appends? do
      [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
      :ok = await_run_handled(live)
      [{index, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.index())
      [{stream, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.stream_id(flow_id))
      tasks = Process.whereis(HalC2.Flows.Tasks)
      {node_id, _config} = turn_node(flow_id)

      try do
        :erlang.trace(tasks, true, [:procs])
        :erlang.trace(live, true, [:receive])
        :erlang.trace(index, true, [:receive, :send])
        :ok = :sys.suspend(index)
        dispatch = Task.async(fn -> Flows.turn_event(event, armed: mine) end)
        answer_read(index, live, flow_id, :suspended)
        answer_read(index, stream, flow_id, :running)
        off = Task.async(fn -> Flows.set_enabled(flow_id, false) end)
        assert_receive {:trace, ^live, :receive, {:"$gen_call", _, :sync}}, 10_000
        on = if how == :off_on, do: on_committed(index, flow_id)
        true = :erlang.resume_process(stream)
        :ok = Task.await(dispatch)
        {:ok, _} = Task.await(off)
        if on, do: {:ok, %{"enabled" => true}} = Task.await(on)
        for pid <- [tasks, index], do: :erlang.trace(pid, false, [:all])
        spawned = for {:trace, ^tasks, :spawn, pid, _} <- traces(tasks), do: {:started, pid}
        flush_traces(live)
        flush_traces(index)
        key = "turn:#{node_id}:#{event["runId"]}"
        receipt = if run = Live.receipt(flow_id, key), do: [{:receipt, key, run}], else: []
        {:ok, _} = Flows.set_enabled(flow_id, true)
        :ok = Flows.turn_event(event, armed: others)
        spawned ++ receipt
      after
        release([live, index, stream, tasks])
      end
    else
      :ok = Flows.turn_event(event, armed: mine)
      {:ok, _} = Flows.set_enabled(flow_id, false)
      {:ok, _} = Flows.set_enabled(flow_id, true)
      :ok = Flows.turn_event(event, armed: others)
      []
    end
  end

  # Waits until `live` has handled the end of the run it has going, if any. A run's
  # status commits before its task answers the Live, so the run looks settled while
  # the Live has yet to take its answer and read the flow again (`idle/1`); a step
  # that holds the index for the next delivery's read would answer that read
  # instead (hal-c2/hal-c2#3016).
  defp await_run_handled(live) do
    :erlang.trace(live, true, [:receive])

    try do
      case :sys.get_state(live) do
        %{running: %{ref: ref}} ->
          receive do
            {:trace, ^live, :receive, {^ref, {_, _}}} -> :ok
            {:trace, ^live, :receive, {:DOWN, ^ref, :process, _, _}} -> :ok
          after
            10_000 -> flunk("the Live's run never ended")
          end

          # Handled once the Live answers a call queued behind that end.
          _ = :sys.get_state(live)
          :erlang.trace(live, false, [:receive])
          flush_traces(live)
          await_run_handled(live)

        _ ->
          :ok
      end
    after
      :erlang.trace(live, false, [:receive])
      flush_traces(live)
    end
  end

  # Undoes what holds a race step put on `pids` (traces, `:sys` and process
  # suspensions) and a failed assertion left in place, so neither teardown nor the
  # next case waits on them; on success there is none left and nothing changes.
  defp release(pids) do
    for pid <- pids do
      for undo <- [
            fn -> :erlang.trace(pid, false, [:all]) end,
            fn -> :erlang.resume_process(pid) end,
            fn -> :sys.resume(pid, 1_000) end
          ] do
        try do
          undo.()
        catch
          _, _ -> :ok
        end
      end
    end

    :ok
  end

  # Turns the flow on again from another caller, answered once the traced (`:send`)
  # index committed it; its arming waits on the flow's suspended stream.
  defp on_committed(index, flow_id) do
    %{pid: pid} = on = Task.async(fn -> Flows.set_enabled(flow_id, true) end)

    assert_receive {:trace, ^index, :send, {_, {:transacted, {:ok, %{"enabled" => true}}, _}},
                    ^pid},
                   10_000

    on
  end

  defp traces(pid) do
    receive do
      {:trace, ^pid, _, _, _} = trace -> [trace | traces(pid)]
      {:trace, ^pid, _, _} = trace -> [trace | traces(pid)]
    after
      0 -> []
    end
  end

  # Answers `from`'s read of the flow on the suspended, traced (`:receive` and `:send`)
  # index, then leaves `from` suspended and the index `:running`, or the other way round.
  defp answer_read(index, from, flow_id, leave) do
    assert_receive {:trace, ^index, :receive,
                    {:"$gen_call", {^from, tag}, {:get, "flow", ^flow_id}}},
                   10_000

    true = :erlang.suspend_process(from)
    :ok = :sys.resume(index)
    assert_receive {:trace, ^index, :send, {^tag, %{"enabled" => true}}, ^from}, 10_000

    if leave == :suspended do
      :ok = :sys.suspend(index)
      true = :erlang.resume_process(from)
    end
  end

  defp flush_traces(pid) do
    receive do
      {:trace, ^pid, _, _} -> flush_traces(pid)
      {:trace, ^pid, _, _, _} -> flush_traces(pid)
    after
      0 -> :ok
    end
  end

  defp turn_step_event(project, status, run_id, origin, flow_ids) do
    %{
      "type" => "turn.finished",
      "threadId" => "t-#{run_id}",
      "runId" => run_id,
      "projectId" => project,
      "threadTitle" => "Thread #{run_id}",
      "status" => status,
      "text" => "Done #{run_id}",
      "finishedAt" => "2026-01-01T00:00:00Z"
    }
    |> with_trigger_origin(origin, flow_ids)
  end

  # Each flow hears `event` as the model says, but the one turned off and on again
  # after the event committed (`deaf`) hears nothing.
  defp turn_step_check(flows, model, broke, event, deaf) do
    run_id = event["runId"]

    {model, more} =
      Enum.reduce(flows, {model, []}, fn flow, {model, more} ->
        heard? = flow.tag != deaf and turn_model_hears?(flow, event)
        seen? = MapSet.member?(model.seen[flow.tag], run_id)

        model =
          if heard? and not seen? do
            %{
              model
              | seen: Map.update!(model.seen, flow.tag, &MapSet.put(&1, run_id)),
                expected: model.expected ++ [{flow.branch, run_id}]
            }
          else
            model
          end

        # Each run it heard, and each it refused (`:off_turn`), which left a record.
        expected_count = MapSet.size(model.seen[flow.tag]) + model.refused[flow.tag]
        settled? = await_flow_runs_settled(flow.id, expected_count)

        more =
          if settled?,
            do: more,
            else: more ++ [{:unsettled, flow.tag, run_id, expected_count}]

        {model, more}
      end)

    {model, broke ++ more}
  end

  defp turn_trigger_verdict(steps, flows, model, broke) do
    got =
      ran()
      |> Enum.map(fn {branch, %{"runId" => run_id}} -> {branch, run_id} end)
      |> Enum.sort()

    expected = Enum.sort(model.expected)

    run_checks =
      Enum.flat_map(flows, fn flow ->
        runs = Streams.state(Flows.stream_id(flow.id)) |> HalC2.StreamState.get("flowRun")
        got = runs |> Map.values() |> Enum.frequencies_by(& &1["status"])

        # Each turn the flow heard completed, and each it refused (`:off_turn`) left a
        # cancelled run.
        wanted =
          %{
            "completed" => MapSet.size(model.seen[flow.tag]),
            "cancelled" => model.refused[flow.tag]
          }
          |> Map.reject(fn {_, n} -> n == 0 end)

        if got == wanted,
          do: [],
          else: [{:runs, flow.tag, got, wanted}]
      end)

    broke =
      broke ++
        if(got == expected, do: [], else: [{:ran, got, expected}]) ++
        run_checks

    (broke == [])
    |> when_fail(IO.inspect(%{steps: steps, broke: broke, got: got, expected: expected}))
    |> aggregate(Enum.map(steps, &if(is_tuple(&1), do: elem(&1, 0), else: &1)))
  end

  property "trigger.page filters spaces, pages, and events, suppresses self-flow writes, and deduplicates by revision across restarts",
    numtests: HalC2.Prop.numtests(30) do
    forall steps <-
             resize(
               16,
               list(
                 frequency([
                   {6,
                    {:page, oneof(~w(space-a space-b)), oneof(~w(page-1 page-2)),
                     oneof(~w(created updated deleted)), oneof([1, 2, 3]), origin()}},
                   {1, :restart}
                 ])
               )
             ) do
      steps = at_most(steps, :restart, 3)

      trap_exit do
        start()
        HalC2.Prop.put_env(:flow_node_types, [Probe])
        HalC2.Prop.put_env(:flow_test_probe, self())

        try do
          page_trigger_case(steps)
        after
          HalC2.Prop.stop_services()
        end
      end
    end
  end

  defp page_trigger_case(steps) do
    flows = [
      trigger_probe_flow(:flow_a, "trigger.page", %{
        "spaceId" => "space-a",
        "events" => ~w(created updated)
      }),
      trigger_probe_flow(:flow_b, "trigger.page", %{
        "spaceId" => "space-a",
        "pageId" => "page-1",
        "events" => ~w(updated deleted),
        "ignoreFlowWrites" => false
      }),
      trigger_probe_flow(:flow_c, "trigger.page", %{
        "ignoreFlowWrites" => false
      })
    ]

    flow_ids = Map.new(flows, &{&1.tag, &1.id})
    init_model = %{seen: Map.new(flows, &{&1.tag, MapSet.new()}), expected: []}

    {model, broke} =
      Enum.reduce(steps, {init_model, []}, fn
        :restart, {model, broke} ->
          :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
          await_flows_booted()
          {model, broke}

        {:page, space_id, page_id, kind, revision, origin}, {model, broke} ->
          event =
            %{
              "type" => "page.changed",
              "kind" => kind,
              "spaceId" => space_id,
              "pageId" => page_id,
              "title" => "Page #{page_id}",
              "revision" => revision,
              "text" => "rev #{revision}",
              "changedAt" => "2026-01-01T00:00:00Z"
            }
            |> with_trigger_origin(origin, flow_ids)

          :ok = Flows.page_event(event)
          dedupe_key = {page_id, revision}

          {model, more} =
            Enum.reduce(flows, {model, []}, fn flow, {model, more} ->
              heard? = page_model_hears?(flow, event)
              seen? = MapSet.member?(model.seen[flow.tag], dedupe_key)

              model =
                if heard? and not seen? do
                  %{
                    model
                    | seen: Map.update!(model.seen, flow.tag, &MapSet.put(&1, dedupe_key)),
                      expected: model.expected ++ [{flow.branch, dedupe_key}]
                  }
                else
                  model
                end

              expected_count = MapSet.size(model.seen[flow.tag])
              settled? = await_flow_runs_settled(flow.id, expected_count)

              more =
                if settled?,
                  do: more,
                  else: more ++ [{:unsettled, flow.tag, dedupe_key, expected_count}]

              {model, more}
            end)

          {model, broke ++ more}
      end)

    got =
      ran()
      |> Enum.map(fn {branch, %{"pageId" => page_id, "revision" => rev}} ->
        {branch, {page_id, rev}}
      end)
      |> Enum.sort()

    expected = Enum.sort(model.expected)

    run_checks =
      Enum.flat_map(flows, fn flow ->
        runs = Streams.state(Flows.stream_id(flow.id)) |> HalC2.StreamState.get("flowRun")
        wanted = MapSet.size(model.seen[flow.tag])

        if map_size(runs) == wanted and
             Enum.all?(Map.values(runs), &(&1["status"] == "completed")),
           do: [],
           else: [{:runs, flow.tag, map_size(runs), wanted}]
      end)

    broke =
      broke ++
        if(got == expected, do: [], else: [{:ran, got, expected}]) ++
        run_checks

    (broke == [])
    |> when_fail(IO.inspect(%{steps: steps, broke: broke, got: got, expected: expected}))
    |> aggregate(Enum.map(steps, &if(is_tuple(&1), do: elem(&1, 0), else: &1)))
  end

  defp trigger_probe_flow(tag, trigger_type, config) do
    branch = Atom.to_string(tag)
    {:ok, %{"id" => flow_id}} = Flows.create("Prop #{branch}")

    {:ok, trigger} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => trigger_type,
        "position" => %{"x" => 0, "y" => 0},
        "config" => config
      })

    {:ok, probe} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "prop.probe",
        "position" => %{"x" => 0, "y" => 1},
        "config" => %{"branch" => branch}
      })

    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => trigger["id"], "port" => "event"},
        "to" => %{"nodeId" => probe["id"], "port" => "value"}
      })

    {:ok, _} = Flows.set_enabled(flow_id, true)
    %{tag: tag, branch: branch, id: flow_id, config: config}
  end

  # Who an event came from: a person, one flow, a flow of old records that named none,
  # or several flows at once, as a wake answering notices of their work does (#2989).
  defp origin,
    do:
      oneof([
        :user,
        :flow_a,
        :flow_b,
        :flow_c,
        :legacy_flow,
        {:flows, oneof([[:flow_a, :flow_b], [:flow_b, :flow_c], [:flow_c, :flow_a]])}
      ])

  defp with_trigger_origin(event, :user, _flow_ids), do: event

  defp with_trigger_origin(event, {:flows, tags}, flow_ids) do
    ids = Enum.map(tags, &flow_ids[&1])
    Map.merge(event, %{"fromFlow" => true, "originFlowId" => hd(ids), "originFlowIds" => ids})
  end

  defp with_trigger_origin(event, :legacy_flow, _flow_ids),
    do: Map.put(event, "fromFlow", true)

  defp with_trigger_origin(event, flow_tag, flow_ids),
    do: Map.merge(event, %{"fromFlow" => true, "originFlowId" => flow_ids[flow_tag]})

  defp turn_model_hears?(flow, event) do
    origins = event["originFlowIds"] || List.wrap(event["originFlowId"])
    from_flow? = origins != [] or event["fromFlow"] == true
    same_flow? = flow.id in origins
    ignore_flow? = Map.get(flow.config, "ignoreFlowThreads", true) != false
    project_ok? = flow.config["projectId"] in [nil, event["projectId"]]
    statuses = flow.config["statuses"]
    status_ok? = statuses == nil or event["status"] in statuses

    not same_flow? and not (ignore_flow? and from_flow?) and project_ok? and status_ok?
  end

  defp page_model_hears?(flow, event) do
    origins = event["originFlowIds"] || List.wrap(event["originFlowId"])
    from_flow? = origins != [] or event["fromFlow"] == true
    same_flow? = flow.id in origins
    ignore_flow? = Map.get(flow.config, "ignoreFlowWrites", true) != false
    space_ok? = flow.config["spaceId"] in [nil, event["spaceId"]]
    page_ok? = flow.config["pageId"] in [nil, event["pageId"]]
    events = flow.config["events"]
    event_ok? = events == nil or event["kind"] in events

    not same_flow? and not (ignore_flow? and from_flow?) and space_ok? and page_ok? and event_ok?
  end

  defp await_flows_booted do
    {_, boot_start, _, _} =
      HalC2.Flows.Supervisor
      |> Supervisor.which_children()
      |> List.keyfind({HalC2.Flows.Boot, :start}, 0)

    :sys.get_state(boot_start)
    :ok
  end

  defp await_flow_runs_settled(flow_id, expected_count) do
    stream = Flows.stream_id(flow_id)
    :ok = Streams.watch(stream, self())
    deadline = System.monotonic_time(:millisecond) + @wait
    await_flow_runs_settled(stream, expected_count, deadline)
  end

  defp await_flow_runs_settled(stream, expected_count, deadline) do
    runs = Streams.state(stream) |> HalC2.StreamState.get("flowRun")

    if map_size(runs) >= expected_count and
         Enum.all?(Map.values(runs), &(&1["status"] in ~w(completed failed cancelled))) do
      true
    else
      receive do
        {:hal_c2_stream, ^stream, _} ->
          await_flow_runs_settled(stream, expected_count, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          false
      end
    end
  end

  property "an agent's wait answers how its turn ended, or ends with its run past any catch",
    numtests: HalC2.Prop.numtests(40) do
    forall {steps, wrap} <-
             {resize(
                8,
                list(
                  frequency([
                    {3, :note},
                    {1, {:finish, oneof(~w(completed failed interrupted))}},
                    {1,
                     {:stop, oneof([:shutdown, {:shutdown, :cancelled}, :boom, :kill, :normal])}}
                  ])
                )
              ), oneof([:none, :catch_all, :catch_exit])} do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("flows-wait")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams
            ])

            try do
              {got, expected} = wait_case(steps, wrap)

              (got == expected)
              |> when_fail(IO.inspect(%{steps: steps, wrap: wrap, got: got, expected: expected}))
              |> aggregate(Enum.map(steps, &if(is_tuple(&1), do: elem(&1, 0), else: &1)))
            after
              HalC2.Prop.stop_services()
            end
          end,
          fn -> %{steps: steps, wrap: wrap} end
        )
      end
    end
  end

  # Runs `steps` against one wait up to the first that ends it (a run that never ends
  # its wait is stopped at the end), answering what came of the wait and what should.
  defp wait_case(steps, wrap) do
    thread_id = "wait-#{System.unique_integer([:positive])}"
    # The run's process, ended by the case or by the timeout should the case go wrong.
    run =
      spawn(fn ->
        receive do
          :end -> :ok
        after
          @wait * 6 -> :ok
        end
      end)

    {waiter, ref} = waiter(thread_id, run, wrap)

    # Linked to its run before the run can stop.
    receive do
      {:waiting, ^waiter} -> :ok
    after
      @wait -> :ok
    end

    ending =
      Enum.find(steps, &(&1 != :note)) || {:stop, :shutdown}

    for :note <- Enum.take_while(steps, &(&1 == :note)), do: wait_note(thread_id)
    got = wait_end(ending, thread_id, run, waiter, ref)
    Process.exit(run, :kill)
    {got, wait_expected(ending)}
  end

  defp waiter(thread_id, run, wrap) do
    test = self()

    spawn_monitor(fn ->
      Process.flag(:trap_exit, true)
      Process.link(run)
      :ok = Streams.watch(thread_id, self())
      send(test, {:waiting, self()})
      wait = fn -> HalC2.Flows.Nodes.AgentRun.await(thread_id, "m", :timer.minutes(10), run) end
      send(test, {:went_on, self(), wrapped(wrap, wait)})
    end)
  end

  defp wrapped(:none, wait), do: wait.()

  defp wrapped(:catch_all, wait) do
    wait.()
  catch
    kind, reason -> {:caught, kind, reason}
  end

  defp wrapped(:catch_exit, wait) do
    wait.()
  catch
    :exit, reason -> {:caught, :exit, reason}
  end

  defp wait_note(thread_id) do
    id = "msg-#{System.unique_integer([:positive])}"
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    message = %{"id" => id, "role" => "assistant", "text" => "still working"}

    {:ok, _} =
      Streams.commit(thread_id, :thread, [
        {"message", id, %{"s" => Map.merge(message, %{"createdAt" => now, "updatedAt" => now})}}
      ])
  end

  defp wait_end({:finish, status}, thread_id, _run, waiter, ref) do
    :ok =
      Streams.transact(thread_id, :thread, fn state ->
        {[
           HalC2.Orchestration.upsert(state, "run", "r", fn run ->
             Map.merge(run || %{"id" => "r"}, %{"userMessageId" => "m", "status" => status})
           end)
         ], :ok}
      end)

    wait_down(waiter, ref)
  end

  # A run's process stops as its supervisor or a cancel stops it, or ends on its own.
  defp wait_end({:stop, :normal}, _thread_id, run, waiter, ref) do
    send(run, :end)
    wait_down(waiter, ref)
  end

  defp wait_end({:stop, reason}, _thread_id, run, waiter, ref) do
    Process.exit(run, reason)
    wait_down(waiter, ref)
  end

  # What the waiter said before it ended (sent before its `:DOWN`, so here first), and
  # how it ended.
  defp wait_down(waiter, ref) do
    receive do
      {:DOWN, ^ref, :process, ^waiter, reason} ->
        said =
          receive do
            {:went_on, ^waiter, result} -> result
          after
            0 -> nil
          end

        {said, reason}
    after
      @wait -> {:still_waiting, nil}
    end
  end

  defp wait_expected({:finish, "completed"}), do: {{:ok, ""}, :normal}

  defp wait_expected({:finish, status}),
    do: {{:error, "The agent's turn ended #{status}."}, :normal}

  defp wait_expected({:stop, :kill}), do: {nil, :killed}
  defp wait_expected({:stop, reason}), do: {nil, reason}

  defp start do
    home = HalC2.Prop.scratch_home("flows")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Flows.Supervisor
    ])
  end

  # --- model ------------------------------------------------------------------------

  # nodes: name => type; edges: a set of {from_name, from_port, to_name, to_port}, since
  # an input may take several edges and the same ports join at most once.
  def initial_state, do: %{nodes: %{}, edges: MapSet.new()}

  def command(state) do
    names = Map.keys(state.nodes)
    name = oneof(@names)
    any = if names == [], do: name, else: frequency([{4, oneof(names)}, {1, name}])

    frequency(
      [
        {4, {:call, __MODULE__, :add, [name, oneof(Map.keys(@types))]}},
        {6, {:call, __MODULE__, :connect, [any, port(), any, port()]}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(names == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :remove, [resize(2, list(oneof(names)))]}},
            {2, {:call, __MODULE__, :disconnect, [oneof(names), port()]}}
          ]
        )
    )
  end

  defp port, do: oneof(~w(event text thread prompt variables value))

  def precondition(state, {:call, _, :add, [name, _]}), do: not Map.has_key?(state.nodes, name)
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :add, [name, type]}),
    do: put_in(state, [:nodes, name], type)

  def next_state(state, _result, {:call, _, :connect, [from, out, to, in_]}) do
    case refusal(state, from, out, to, in_) do
      nil -> %{state | edges: MapSet.put(state.edges, {from, out, to, in_})}
      _ -> state
    end
  end

  def next_state(state, _result, {:call, _, :remove, [names]}) do
    %{
      nodes: Map.drop(state.nodes, names),
      edges: MapSet.reject(state.edges, fn {from, _, to, _} -> to in names or from in names end)
    }
  end

  def next_state(state, _result, {:call, _, :disconnect, [to, in_]}),
    do: %{state | edges: MapSet.reject(state.edges, &match?({_, _, ^to, ^in_}, &1))}

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :connect, [from, out, to, in_]}, result) do
    expected =
      case refusal(state, from, out, to, in_) do
        nil -> :ok
        reason -> {:refused, to_string(reason)}
      end

    expected == result and
      sound?(next_state(state, result, {:call, nil, :connect, [from, out, to, in_]}))
  end

  def postcondition(state, call, _result), do: sound?(next_state(state, nil, call))

  # Why the model refuses the edge, in the order `HalC2.Flows.Graph.check/4` asks.
  defp refusal(state, from, out, to, in_) do
    cond do
      not Map.has_key?(state.nodes, from) ->
        :node

      not Map.has_key?(elem(@types[state.nodes[from]], 1), out) ->
        :port

      not Map.has_key?(state.nodes, to) ->
        :node

      not Map.has_key?(elem(@types[state.nodes[to]], 0), in_) ->
        :port

      not fits?(elem(@types[state.nodes[from]], 1)[out], elem(@types[state.nodes[to]], 0)[in_]) ->
        :type

      reaches?(state.edges, to, from) ->
        :cycle

      true ->
        nil
    end
  end

  # The rule as the spec states it, not as `HalC2.Flows.Graph` codes it: the same type,
  # or `any` on either end.
  defp fits?(out, in_), do: out == in_ or out == "any" or in_ == "any"

  defp reaches?(edges, a, b) do
    next = for {^a, _, to, _} <- edges, do: to
    a == b or Enum.any?(next, &reaches?(edges, &1, b))
  end

  # The stream's graph is the model's, with no rule broken.
  defp sound?(model) do
    ids = Process.get(:ids)
    names = Map.new(ids, fn {name, id} -> {id, name} end)
    graph = Flows.graph(Streams.state(Flows.stream_id(Process.get(:flow))))

    nodes = Map.new(graph.nodes, fn {id, node} -> {names[id], node["type"]} end)

    edges =
      for {_, e} <- graph.edges,
          do:
            {names[e["from"]["nodeId"]], e["from"]["port"], names[e["to"]["nodeId"]],
             e["to"]["port"]}

    Graph.problems(graph, &NodeTypes.spec/1) == [] and nodes == model.nodes and
      length(edges) == MapSet.size(model.edges) and MapSet.new(edges) == model.edges
  end

  # --- commands ---------------------------------------------------------------------

  defp flow, do: Process.get(:flow)
  defp id(name), do: Process.get(:ids)[name] || "missing-" <> name

  def add(name, type) do
    {:ok, node} =
      Flows.add_node(%{"flowId" => flow(), "type" => type, "position" => %{"x" => 0, "y" => 0}})

    Process.put(:ids, Map.put(Process.get(:ids), name, node["id"]))
    :ok
  end

  def connect(from, out, to, in_) do
    case Flows.connect(%{
           "flowId" => flow(),
           "from" => %{"nodeId" => id(from), "port" => out},
           "to" => %{"nodeId" => id(to), "port" => in_}
         }) do
      {:ok, _edge} -> :ok
      {:error, %{"_tag" => "FlowEdgeRefused", "reason" => reason}} -> {:refused, reason}
    end
  end

  def remove(names) do
    {:ok, _} = Flows.remove_nodes(%{"flowId" => flow(), "nodeIds" => Enum.map(names, &id/1)})
    Process.put(:ids, Map.drop(Process.get(:ids), names))
    :ok
  end

  def disconnect(to, in_) do
    state = Streams.state(Flows.stream_id(flow()))

    ids =
      for {id, e} <- HalC2.StreamState.get(state, "flowEdge"),
          e["to"] == %{"nodeId" => id(to), "port" => in_},
          do: id

    {:ok, _} = Flows.disconnect(%{"flowId" => flow(), "edgeIds" => ids})
    :ok
  end

  def restart, do: HalC2.Prop.restart_service(HalC2.Streams)
end
