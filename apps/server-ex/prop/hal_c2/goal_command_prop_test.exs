defmodule HalC2.GoalCommandPropTest do
  @moduledoc """
  A state machine over one Codex thread that gets `/goal` commands while it works
  (`HalC2.Orchestration.GoalCommand`, and `goal_sent/4` and `promote_goal/2` in
  `HalC2.Orchestration`): the user sends ordinary messages to wait their turn, and sets,
  resumes, pauses, clears and looks at a goal, from the composer, queued on purpose, or by
  steering with a queued one; an agent's tool and a scheduled task send them too. A turn ends
  on its own, the user stops it or resumes the queue, takes a queued goal command out, moves
  it or edits it into an ordinary message, Codex is slow to act on a stop while
  more is sent, and the MC restarts at any point of that.

  The promise (upstream #25426): a goal command never joins a turn, and at most one turn
  runs. A new goal or a resume stops the running turn and runs next, ahead of the queue,
  held or not; a pause or a clear does so only in a turn the goal drives, and else waits, as
  any goal command queued on purpose or sent by a scheduled task does. Commands sent while
  the stop is on its way act one after the other in the order sent, so the last one stands,
  also once one of them is taken out, edited or moved: the rest go on in the queue's order.
  A compaction is left to finish, with what is sent meanwhile behind what already waits,
  unless a goal is sent now from the queue. A restart in between leaves them first in the held queue, in that order, and the resumed
  queue goes on as it would have. The thread shows the goal that results.

  Turns run on the fake app-server in `test/support/fake_codex.py`. Every message says
  "wait", so its turn runs until it is stopped or the test ends it; FAKE_CODEX_GOAL_STALL
  keeps Codex from going on with a goal by itself, so a resumed goal's run waits between
  turns, where a stop ends it at once.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "goal-command-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @kinds [:set, :set, :resume, :clear, :clear, :pause, :show]

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "goal commands take over the running turn, one after the other",
    numtests: HalC2.Prop.numtests(40),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            File.rm(Process.get(:hold))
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

  defp start do
    home = HalC2.Prop.scratch_home("goal-command")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Process.put(:hold, Path.join(home, "hold-interrupt"))
    Process.put(:log, Path.join(home, "codex.log"))
    codex(nil)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Orchestration.Effects,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
        id: :pi_registry
      ),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings
    ])

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Goals",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })
  end

  # The app-server the next turn starts; it has `goal`, as Codex keeps one across its own
  # restarts.
  defp codex(goal) do
    seed =
      if goal,
        do: ["FAKE_CODEX_GOAL=#{JSON.encode!(Map.take(goal, ~w(objective status)))}"],
        else: []

    Application.put_env(
      :hal_c2,
      :codex_command,
      [
        "env",
        "FAKE_CODEX_LOG=#{Process.get(:log)}",
        "FAKE_CODEX_HOLD_INTERRUPT=#{Process.get(:hold)}",
        "FAKE_CODEX_GOAL_STALL=1",
        "FAKE_CODEX_PROCESS_TURN_IDS=1"
      ] ++ seed ++ ["python3", "-u", @fake_codex]
    )

    Application.put_env(:hal_c2, :codex_goal_grace_ms, 3_600_000)
  end

  # --- model ----------------------------------------------------------------------

  # n: the next message's number. begun: [%{n, kind, status}], the runs that started, in
  # order. queue: [%{n, kind, held, by, after}], first to start first; `by` is who sent it,
  # `after` the goal command whose turn it takes over. goal: nil, :active or :paused, as the
  # thread shows it. slow: whether Codex holds the stops it is asked for. stopping: whether
  # it holds one now.
  def initial_state,
    do: %{n: 1, begun: [], queue: [], goal: nil, slow: false, stopping: nil}

  def command(%{n: n} = state) do
    run = running(state)
    goals = for %{kind: kind, n: n} when kind != :turn <- state.queue, do: n

    frequency(
      [
        {4, {:call, __MODULE__, :say, [n]}},
        {8, {:call, __MODULE__, :goal, [n, oneof(@kinds), oneof([:composer, :composer, :tool])]}},
        {2, {:call, __MODULE__, :goal, [n, oneof(@kinds), oneof([:on_purpose, :scheduled])]}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(goals != [] and run, do: [{8, {:call, __MODULE__, :steer, [oneof(goals)]}}], else: []) ++
        if(run && not state.slow, do: [{4, {:call, __MODULE__, :slow, []}}], else: []) ++
        if(state.slow, do: [{4, {:call, __MODULE__, :quick, []}}], else: []) ++
        if(run && not state.slow, do: [{2, {:call, __MODULE__, :stop, []}}], else: []) ++
        if(ends?(state), do: [{4, {:call, __MODULE__, :finish, []}}], else: []) ++
        if(compactable?(state), do: [{4, {:call, __MODULE__, :compacting, []}}], else: []) ++
        if(goals == [],
          do: [],
          else: [
            {4, {:call, __MODULE__, :cancel, [oneof(goals)]}},
            {2, {:call, __MODULE__, :edit, [oneof(goals)]}},
            {4,
             {:call, __MODULE__, :move,
              [oneof(goals), oneof([nil | Enum.map(state.queue, & &1.n)])]}}
          ]
        ) ++
        if(run == nil and state.queue != [],
          do: [{6, {:call, __MODULE__, :resume_queue, []}}],
          else: []
        )
    )
  end

  def precondition(state, {:call, _, :steer, [n]}),
    do: running(state) != nil and Enum.any?(state.queue, &(&1.n == n and &1.kind != :turn))

  def precondition(state, {:call, _, fun, [n | _]}) when fun in [:cancel, :edit, :move],
    do: Enum.any?(state.queue, &(&1.n == n and &1.kind != :turn))

  def precondition(state, {:call, _, :slow, []}), do: running(state) != nil and not state.slow
  def precondition(state, {:call, _, :quick, []}), do: state.slow
  def precondition(state, {:call, _, :stop, []}), do: running(state) != nil and not state.slow

  def precondition(state, {:call, _, :finish, []}), do: ends?(state)
  def precondition(state, {:call, _, :compacting, []}), do: compactable?(state)

  def precondition(state, {:call, _, :resume_queue, []}),
    do: running(state) == nil and state.queue != []

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, fun, args}), do: step(state, fun, args)

  def postcondition(state, {:call, _, fun, args}, {reply, seen, steered}) do
    expected = shown(step(state, fun, args))
    ok? = reply == :ok and seen == expected and steered == []

    unless ok?,
      do:
        IO.puts(
          "#{fun} #{inspect(args)} answered #{inspect(reply)}, steered #{inspect(steered)}\n" <>
            "expected #{inspect(expected)}\n     got #{inspect(seen)}"
        )

    ok?
  end

  # A turn the user started that Codex can end by itself: a goal would keep its run open.
  defp ends?(state),
    do:
      match?(%{kind: kind} when kind in [:turn, :compact], running(state)) and
        state.goal != :active and
        state.stopping == nil and not state.slow

  defp compactable?(state), do: ends?(state) and running(state).kind == :turn

  defp running(%{begun: begun}), do: Enum.find(begun, &(&1.status == :running))

  defp step(state, :say, [n]), do: sent(state, item(n, :turn, :user), &queued/2)

  defp step(state, :goal, [n, kind, way]) do
    by = if way in [:tool, :scheduled], do: way, else: :user

    sent(state, item(n, kind, by), fn state, item ->
      if way in [:composer, :tool],
        do: takes_over(state, item, &queued/2),
        else: queued(state, item)
    end)
  end

  # Steered with, it goes first even when it stops nothing. A compaction it stops, as any
  # message sent now does.
  defp step(state, :steer, [n]) do
    item = Enum.find(state.queue, &(&1.n == n))
    rest = List.delete(state.queue, item)

    if running(state).kind == :compact do
      state |> relinked([%{item | held: false} | rest], [n]) |> stop_for()
    else
      takes_over(%{state | queue: rest}, %{item | held: false, after: nil}, &first/2)
    end
  end

  # The running turn is a compaction from here, the user's or the MC's own.
  defp step(state, :compacting, []) do
    begun =
      Enum.map(state.begun, &if(&1.status == :running, do: %{&1 | kind: :compact}, else: &1))

    %{state | begun: begun}
  end

  defp step(state, :cancel, [n]),
    do: relinked(state, Enum.reject(state.queue, &(&1.n == n)), [n])

  # An ordinary message goes behind the goals it was one of.
  defp step(state, :edit, [n]) do
    {[item], rest} = Enum.split_with(state.queue, &(&1.n == n))
    edited = %{item | kind: :turn}

    case chain(state, n) -- [n] do
      [] ->
        %{state | queue: Enum.map(state.queue, &if(&1.n == n, do: edited, else: &1))}

      goals ->
        last = rest |> Enum.reverse() |> Enum.find_index(&(&1.n in goals))
        relinked(state, List.insert_at(rest, -last - 1, %{edited | after: nil}), [n])
    end
  end

  defp step(state, :move, [n, before]) do
    {[item], rest} = Enum.split_with(state.queue, &(&1.n == n))
    at = Enum.find_index(rest, &(&1.n == before)) || length(rest)
    relinked(state, List.insert_at(rest, at, item), [n, before])
  end

  defp step(state, :slow, []), do: %{state | slow: true}

  defp step(state, :quick, []) do
    state = %{state | slow: false}
    if state.stopping, do: ended(%{state | stopping: nil}, :interrupted), else: state
  end

  defp step(state, :stop, []) do
    held = Enum.map(state.queue, &%{&1 | held: true})
    ended(%{state | queue: held, goal: paused(state.goal)}, :interrupted)
  end

  defp step(state, :finish, []), do: ended(state, :completed)

  defp step(state, :resume_queue, []),
    do: start_next(%{state | queue: Enum.map(state.queue, &%{&1 | held: false})})

  # Codex goes with the MC: what it held it never acts on, and its goal is as it was.
  defp step(state, :restart, []) do
    begun =
      Enum.map(
        state.begun,
        &if(&1.status == :running, do: %{&1 | status: :interrupted}, else: &1)
      )

    held? = running(state) != nil or state.queue != []
    queue = if held?, do: Enum.map(state.queue, &%{&1 | held: true}), else: state.queue
    %{state | begun: begun, queue: queue, stopping: nil, slow: false}
  end

  defp item(n, kind, by), do: %{n: n, kind: kind, by: by, held: false, after: nil}

  # What the user sends resumes a held queue. With nothing running it starts at once.
  defp sent(state, item, deliver) do
    state = %{state | n: state.n + 1}

    state =
      if item.by == :user,
        do: %{state | queue: Enum.map(state.queue, &%{&1 | held: false})},
        else: state

    if running(state), do: deliver.(state, item), else: begin(state, item)
  end

  defp queued(state, item), do: %{state | queue: state.queue ++ [item]}
  defp first(state, item), do: %{state | queue: [item | state.queue]}

  defp takes_over(state, item, otherwise) do
    case last_goal(state) || waiting_goal(state) do
      :none ->
        otherwise.(state, item)

      nil ->
        if stops?(state, running(state), item.kind),
          do: state |> first(item) |> stop_for(),
          else: otherwise.(state, item)

      last ->
        if stops?(state, last, item.kind) do
          at = Enum.find_index(state.queue, &(&1.n == last.n)) + 1
          %{state | queue: List.insert_at(state.queue, at, %{item | after: last.n})}
        else
          otherwise.(state, item)
        end
    end
  end

  # The last of the goal commands that wait for the stop that is on its way.
  defp last_goal(%{stopping: nil}), do: nil

  defp last_goal(state) do
    last = state |> chain(state.stopping) |> List.last()
    Enum.find(state.queue, &(&1.n == last))
  end

  # A compaction is left to finish: what one sent into it takes over is a goal command
  # straight ahead of it in the queue, if that is what waits there.
  defp waiting_goal(state) do
    case {running(state), List.last(state.queue)} do
      {%{kind: :compact}, %{kind: kind} = goal} when kind != :turn -> goal
      {%{kind: :compact}, _} -> :none
      _ -> nil
    end
  end

  # The goal commands that act one after the other, `n` among them.
  defp chain(state, n) do
    case Enum.find(state.queue, &(&1.n == n and &1.kind != :turn)) do
      nil ->
        []

      item ->
        case chain(state, item.after) do
          [] -> [n | behind(state.queue, n)]
          chain -> chain
        end
    end
  end

  defp behind(queue, n) do
    case Enum.find(queue, &(&1.after == n and &1.kind != :turn)) do
      nil -> []
      next -> [next.n | behind(queue, next.n)]
    end
  end

  # The thread with `queue`, in which the goal commands linked to any of `ns` changed: those
  # still next to each other act in that order, the first in place of the first there was.
  defp relinked(state, queue, ns) do
    chains = Enum.map(ns, &chain(state, &1))
    chain = Enum.find(chains, [], &match?([_, _ | _], &1))
    goal? = &(&1.n in chain and &1.kind != :turn)

    case queue |> Enum.drop_while(&(not goal?.(&1))) |> Enum.take_while(goal?) do
      [] ->
        %{state | queue: queue}

      [first | _] = together ->
        links = together |> Enum.map(& &1.n) |> then(&Enum.zip(tl(&1), &1)) |> Map.new()
        queue = Enum.map(queue, &if(&1.n in chain, do: %{&1 | after: links[&1.n]}, else: &1))
        stopping = if state.stopping == hd(chain), do: first.n, else: state.stopping
        %{state | queue: queue, stopping: stopping}
    end
  end

  # Codex works toward an active goal in any turn, and a turn that sets or resumes one is
  # the goal's.
  defp stops?(_state, _turn, kind) when kind in [:set, :resume], do: true
  defp stops?(_state, _turn, :show), do: false
  defp stops?(state, turn, _ending), do: turn.kind in [:set, :resume] or state.goal == :active

  # The goal is paused as the stop is asked for. Between a goal's turns there is no turn to
  # wait for.
  defp stop_for(state) do
    [item | _] = state.queue
    run = running(state)
    state = %{state | goal: paused(state.goal)}

    if state.slow and run.kind != :resume,
      do: %{state | stopping: item.n},
      else: ended(state, :interrupted)
  end

  defp paused(:active), do: :paused
  defp paused(goal), do: goal

  defp ended(state, status) do
    begun =
      Enum.map(state.begun, &if(&1.status == :running, do: %{&1 | status: status}, else: &1))

    start_next(%{state | begun: begun})
  end

  # What no person sent goes on by itself once the newest run completed.
  defp start_next(state) do
    queue =
      if match?(%{status: :completed}, List.last(state.begun)),
        do: Enum.map(state.queue, &if(&1.by == :user, do: &1, else: %{&1 | held: false})),
        else: state.queue

    state = %{state | queue: queue}

    case Enum.find(queue, &(not &1.held)) do
      nil -> state
      item -> begin(%{state | queue: List.delete(queue, item)}, item)
    end
  end

  defp begin(state, item) do
    {goal, status} =
      case item.kind do
        :turn -> {state.goal, :running}
        :set -> {:active, :running}
        :resume when state.goal != nil -> {:active, :running}
        :resume -> {nil, :completed}
        :clear -> {nil, :completed}
        :pause -> {state.goal && :paused, :completed}
        :show -> {state.goal, :completed}
      end

    begun = state.begun ++ [%{n: item.n, kind: item.kind, status: status}]
    state = %{state | begun: begun, goal: goal}

    if status == :completed do
      start_next(state)
    else
      # The goal command sent after this one takes it over in turn.
      case Enum.find(state.queue, &(&1.after == item.n)) do
        nil ->
          state

        next ->
          state = %{state | queue: List.delete(state.queue, next)}
          takes_over(state, %{next | held: false, after: nil}, &first/2)
      end
    end
  end

  defp shown(state) do
    %{
      begun: for(run <- state.begun, do: {run.n, run.status}),
      queue: for(item <- state.queue, do: {item.n, item.held}),
      goal: state.goal
    }
  end

  # --- commands ---------------------------------------------------------------------

  def say(n), do: send_message(n, "wait #{n}", on_purpose())

  def goal(n, kind, way) do
    fields =
      case way do
        :composer ->
          %{"dispatchMode" => %{"type" => "start_immediately"}, "deliveryIntent" => "auto"}

        :on_purpose ->
          on_purpose()

        # As `hal_c2_thread_send` sends for an agent: into the turn it read as running.
        :tool ->
          %{
            "createdBy" => "agent",
            "creationSource" => "mcp",
            "deliveryIntent" => "auto",
            "dispatchMode" =>
              case active() do
                nil -> %{"type" => "start_immediately"}
                run -> %{"type" => "steer_active", "targetRunId" => run["id"]}
              end
          }

        :scheduled ->
          %{
            "scheduledTaskId" => "task-#{n}",
            "dispatchMode" => %{"type" => "start_immediately"},
            "deliveryIntent" => "auto"
          }
      end

    send_message(n, text(n, kind), fields)
  end

  def steer(n) do
    run = Enum.find(runs(), &(&1["userMessageId"] == "message-#{n}"))

    seen(
      Orchestration.dispatch(%{
        "type" => "queued-message.promote-to-steer",
        "threadId" => @tid,
        "queuedRunId" => run["id"],
        "targetRunId" => active()["id"]
      })
    )
  end

  def cancel(n), do: change("queued-run.cancel", n, %{})
  def edit(n), do: change("queued-run.edit", n, %{"text" => "wait #{n}"})
  def move(n, before), do: change("queued-run.reorder", n, %{"beforeRunId" => run_id(before)})

  defp change(type, n, fields) do
    command = %{"type" => type, "threadId" => @tid, "runId" => run_id(n)}
    seen(Orchestration.dispatch(Map.merge(command, fields)))
  end

  defp run_id(n), do: Enum.find(runs(), &(&1["userMessageId"] == "message-#{n}"))["id"]

  def slow, do: seen(File.touch(Process.get(:hold)))
  def quick, do: seen(File.rm(Process.get(:hold)))

  def stop do
    run = active()
    reply = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
    await_ended(run["id"])
    seen(reply)
  end

  def resume_queue,
    do: seen(Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => @tid}))

  def finish do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, @tid)
    runtime = :sys.get_state(pid)
    turn = %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    send(pid, {:json_rpc, runtime.conn, {:notification, "turn/completed", %{"turn" => turn}}})
    await_ended(runtime.turn.ids.run)
    seen(:ok)
  end

  # As the MC finds a compaction: by the message its run is for.
  def compacting do
    id = active()["userMessageId"]

    HalC2.Streams.transact(@tid, :thread, fn state ->
      {[Orchestration.upsert(state, "message", id, &Map.put(&1, "text", "/compact"))], :ok}
    end)

    seen(:ok)
  end

  # The app-server goes with the MC, and boot recovery settles the thread.
  def restart do
    for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, @tid),
        do: :ok = DynamicSupervisor.terminate_child(HalC2.Codex.Supervisor, pid)

    File.rm(Process.get(:hold))
    codex(shown_goal())
    settled? = active() != nil or Enum.any?(runs(), &(&1["status"] == "queued"))
    if settled?, do: Orchestration.Recovery.settle(@tid)
    seen(:ok)
  end

  defp on_purpose, do: %{"dispatchMode" => %{"type" => "queue_after_active"}}

  defp text(n, :set), do: "/goal wait #{n}"
  defp text(_n, :show), do: "/goal"
  defp text(_n, kind), do: "/goal #{kind}"

  defp send_message(n, text, fields) do
    seen(
      Orchestration.dispatch(
        Map.merge(
          %{
            "type" => "message.dispatch",
            "threadId" => @tid,
            "messageId" => "message-#{n}",
            "text" => text,
            "attachments" => []
          },
          fields
        )
      )
    )
  end

  # What the command answered, the thread once nothing moves in it, and what was steered in.
  defp seen(reply) do
    reply =
      case reply do
        :ok -> :ok
        {:ok, _} -> :ok
        other -> other
      end

    {reply, await_still(), steers()}
  end

  defp await_ended(run_id) do
    if Enum.find(runs(), &(&1["id"] == run_id))["status"] == "running" do
      receive do
        {:hal_c2_stream, @tid, _} -> await_ended(run_id)
      after
        @wait_ms -> raise "run #{run_id} never ended"
      end
    end
  end

  # Waits until no run is between states: none starting, nothing ready in the queue with no
  # turn running, no stop asked for that Codex is free to act on.
  defp await_still do
    if still?() do
      %{
        begun:
          for(
            run <- Enum.sort_by(runs(), & &1["ordinal"]),
            run["status"] not in ["queued", "cancelled"],
            do: {number(run), String.to_existing_atom(run["status"])}
          ),
        queue:
          for(
            run <- Enum.sort_by(runs(), & &1["queuePosition"]),
            run["status"] == "queued",
            do: {number(run), run["queueHeld"] == true}
          ),
        goal: with(%{"status" => status} <- shown_goal(), do: String.to_existing_atom(status))
      }
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_still()
      after
        @wait_ms ->
          raise "still moving: #{inspect(for run <- runs(), do: {number(run), run["status"]})}"
      end
    end
  end

  defp still? do
    runs = runs()
    queued = Enum.filter(runs, &(&1["status"] == "queued"))

    case Enum.reject(runs, &(&1["status"] in ~w(queued completed interrupted failed cancelled))) do
      [] ->
        Enum.all?(queued, &(&1["queueHeld"] == true))

      [%{"status" => "running"} = run] ->
        stopping? = run["steeredByRunId"] != nil
        goes_on? = Enum.any?(queued, &(&1["steersRunId"] == run["id"]))

        not goes_on? and
          still?(stopping?, StreamState.fetch(state(), "message", run["userMessageId"])["text"])

      _ ->
        false
    end
  end

  # A resumed goal's run waits between turns, where a stop needs no answer of Codex's; one
  # that sets or resumes a goal runs before the goal shows; and any other goal command is
  # over at once.
  defp still?(stopping?, "/goal resume"),
    do: not stopping? and shown_goal()["status"] == "active"

  defp still?(true, _text), do: File.exists?(Process.get(:hold))
  defp still?(false, "/goal wait" <> _), do: shown_goal()["status"] == "active"
  defp still?(false, "/goal" <> _), do: false
  defp still?(false, _text), do: true

  defp steers do
    case File.read(Process.get(:log)) do
      {:ok, log} -> for line <- String.split(log, "\n"), line =~ "turn/steer", do: line
      _ -> []
    end
  end

  defp state, do: HalC2.Streams.state(@tid)
  defp runs, do: StreamState.list(state(), "run")
  defp active, do: Enum.find(runs(), &(&1["status"] in ~w(preparing starting running waiting)))

  defp number(run),
    do: run["userMessageId"] |> String.replace("message-", "") |> String.to_integer()

  defp shown_goal,
    do: state() |> StreamState.list("provider-thread") |> Enum.find_value(& &1["goal"])
end
