defmodule HalC2.DelegationWakesPropTest do
  @moduledoc """
  A state machine over the wakes of one caller whose turn delegated several tasks
  (`HalC2.Orchestration.Delegation`): the tasks end at any point, the caller's turns
  (its own, the user's, and the wakes) start, queue and end, and each end of a caller
  turn reports back (`Delegation.finished/3`) and starts the queue
  (`Orchestration.start_next/1`) in either order, as the turn writer's two processes
  may. `delegation_prop_test.exs` holds how one task settles; this holds how the
  results of many reach the caller (hal-c2/hal-c2#892).

  No provider is behind the caller: a turn the MC starts waits until the test ends it.
  After each command the test reads the caller back and checks what it is promised:

  - every task that ended is delivered, or waits on a wake for its turn already with
    the caller; none is dropped, however many wakes came before;
  - no task is named by two wakes, and every wake names its tasks once;
  - a wake runs as a turn of its own, never joining the turn it found working: the
    caller is on Codex or on Claude, and Claude would cancel its pending tools for a
    message mid-turn (Upstream #15892);
  - each request a working child opens reaches the caller in one message, however
    many times, and however concurrently, it is told (`Delegation.request_opened/2`),
    one opened while the caller waits on the task included: the wait returns it, or
    tells it once it is over;
  - an interrupt that is not the user's Stop (a client's plain one, an agent's, the
    MC's clean-up, an urgent steer that starts the turn again), of any turn, gives up no
    result: each still owed wakes the caller once after it, past whatever else the
    interrupt holds in the queue, ended before it, while the agent stopped or later
    (Upstream #28204, hal-c2#3173);
  - the user's Stop gives up the results of what its turn delegated and, on a wake, of
    the turn that wake was for: none of them wakes the caller again, also when it
    follows another interrupt of the same turn;
  - every wake carries the flow provenance of the turn that delegated the tasks, a
    flow's or a person's, however many wakes came before it;
  - a task the caller's agent delegated and waits on (`settled_only`) reaches it once:
    in the wait's answer when it ended while the wait held the turn, else in a wake,
    also when the user steered the turn or the turn ended during the wait, in either
    order with the task's end (Upstream #27387, #32573);
  - a notice of a child's request that was answered or closed, or whose child finished,
    while it waited in the caller's queue never runs (Upstream #25680), whether the
    child's turn stops on the request or it is a question answered with a message, which
    outlives the turn (#3175), and also when the user sends a message as the caller's
    turn ends, before its queue moves on (#3720); one still open is never dropped;
  - what the user sent runs in the order they sent it, except that one sent to an idle
    caller starts at once, ahead of those an interrupt held in the queue (Upstream
    #21473), and once a turn's end is through an idle caller has nothing left to start;

  and once the commands are done and the caller has worked through its queue, every
  task that ended was named by exactly one wake, and that wake ran to its end or was
  interrupted, unless the wait on it answered with its result, when no wake names it, or
  the user's Stop gave it up. The caller's turns end, wakes and the user's own included,
  are interrupted and sent again (a retry), and are steered throughout (Upstream #34568);
  a wake interrupted before the caller's agent got it counts for none, and its results
  come in another (hal-c2#4060).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.Delegation
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @parent "parent"
  @tasks ~w(t1 t2 t3 t4)
  @active ~w(preparing starting running waiting)
  @models %{"codex" => "gpt-5.4", "claudeAgent" => "claude-sonnet-4-6"}

  for {instance, caller} <- [{"codex", "a Codex caller"}, {"claudeAgent", "a Claude caller"}] do
    property "every delegated result reaches #{caller} in exactly one wake that ran",
      numtests: HalC2.Prop.numtests(100),
      max_size: 30 do
      forall {cmds, flow} <- {commands(__MODULE__), oneof([nil, "flow-a"])} do
        trap_exit do
          HalC2.Prop.explain(
            fn ->
              Process.put(:caller_instance, unquote(instance))
              Process.put(:caller_flow, flow)
              Process.put(:held, MapSet.new())
              run(cmds)
            end,
            fn -> %{cmds: cmds, flow: flow} end
          )
        end
      end
    end
  end

  defp run(cmds) do
    home = HalC2.Prop.scratch_home("delegation-wakes")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      {Registry, keys: :duplicate, name: HalC2.Orchestration.Delegation.Waits},
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      __MODULE__.Provider
    ])

    setup()
    {history, state, result} = run_commands(__MODULE__, cmds)
    drained = result == :ok and drained?(state)
    HalC2.Prop.stop_services()

    drained
    |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
    |> aggregate(command_names(cmds))
  end

  # Stands in for the effects runner: a turn the MC starts is taken and never driven,
  # so it stays active until `end_turn/1` ends it.
  defmodule Provider do
    use GenServer

    def start_link(_),
      do: GenServer.start_link(__MODULE__, nil, name: HalC2.Orchestration.Effects)

    def child_spec(arg), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}}

    @impl true
    def init(nil), do: {:ok, nil}

    # No rewind is left to finish (`Rollback.finish_left/1`).
    @impl true
    def handle_call({:unfinished, _thread_id}, _from, state), do: {:reply, [], state}
    def handle_call(_request, _from, state), do: {:reply, :ok, state}
  end

  # --- model ----------------------------------------------------------------------

  # tasks: the tasks delegated, those of the first turn and those delegated later to be
  # waited on. ended: the tasks that ended, in order. asked: the requests the children
  # opened. returned: what each `ask_waiting` returned, the request its wait told, or
  # nil. waited: each waited-on task with how its wait answered (`delegate_wait/3`).
  # answered: each request answered or closed, or whose child finished, with the caller's
  # runs started by then. stopped: what each `interrupt/1` gave up, the turns whose
  # results the user's Stop discards. stopping: whether the caller's turn was asked to
  # stop and has not ended since.
  def initial_state,
    do: %{
      tasks: @tasks,
      ended: [],
      asked: [],
      returned: [],
      waited: [],
      answered: [],
      stopped: [],
      stopping: false
    }

  def command(state) do
    working = state.tasks -- state.ended
    order = oneof([:report_first, :queue_first])
    unanswered = state.asked -- Enum.map(state.answered, &elem(&1, 0))

    frequency(
      [
        {3, {:call, __MODULE__, :end_turn, [order]}},
        {2, {:call, __MODULE__, :send_at_end, [order]}},
        {2, {:call, __MODULE__, :end_unread, [order]}},
        {3, {:call, __MODULE__, :interrupt, [oneof([:plain, :agent, :clean_up, :stop])]}},
        {1, {:call, __MODULE__, :retry, [order]}},
        {2, {:call, __MODULE__, :start_next, []}},
        {1, {:call, __MODULE__, :user_turn, []}},
        {1, {:call, __MODULE__, :steer, []}}
      ] ++
        if(state.stopping, do: [], else: [{1, {:call, __MODULE__, :urgent_steer, []}}]) ++
        if(state.stopping or length(state.tasks) >= length(@tasks) + 3,
          do: [],
          else: [
            {2,
             {:call, __MODULE__, :delegate_wait,
              ["w#{length(state.tasks) - length(@tasks) + 1}", during(), order]}}
          ]
        ) ++
        if(unanswered == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :answer, [oneof(unanswered), oneof(~w(resolved cancelled))]}}
          ]
        ) ++
        if(working == [],
          do: [],
          else: [
            {4, {:call, __MODULE__, :finish, [oneof(working)]}},
            {2,
             {:call, __MODULE__, oneof([:ask, :ask_waiting]),
              [oneof(working), oneof(["user_input", "command", "async"]), length(state.asked)]}}
          ]
        )
    )
  end

  # What happens while the caller's agent waits on the task it delegated, in order.
  defp during do
    oneof([
      [:finish],
      [:steer],
      [:end_run],
      [:finish, :steer],
      [:steer, :finish],
      [:finish, :end_run],
      [:end_run, :finish],
      [:steer, :end_run]
    ])
  end

  def precondition(state, {:call, _, call, [task | _]})
      when call in [:finish, :ask, :ask_waiting],
      do: task in state.tasks and task not in state.ended

  # An agent being stopped delegates nothing more.
  def precondition(state, {:call, _, :delegate_wait, [task | _]}),
    do: task not in state.tasks and not state.stopping

  # Nor can one be steered: the MC refuses it.
  def precondition(state, {:call, _, :urgent_steer, []}), do: not state.stopping

  def precondition(state, {:call, _, :answer, [request, _status]}),
    do: request in state.asked and not List.keymember?(state.answered, request, 0)

  def precondition(_state, _call), do: true

  def next_state(state, result, {:call, _, :finish, [task]}) do
    gone =
      for request <- state.asked -- Enum.map(state.answered, &elem(&1, 0)),
          task_of(request) == task,
          do: {request, result}

    %{state | ended: state.ended ++ [task], answered: state.answered ++ gone}
  end

  def next_state(state, _result, {:call, _, :ask, [task, _kind, n]}),
    do: %{state | asked: state.asked ++ [request(task, n)]}

  def next_state(state, result, {:call, _, :ask_waiting, [task, _kind, n]}),
    do: %{state | asked: state.asked ++ [request(task, n)], returned: [result | state.returned]}

  def next_state(state, result, {:call, _, :delegate_wait, [task, during, _order]}) do
    %{
      state
      | tasks: state.tasks ++ [task],
        ended: if(:finish in during, do: state.ended ++ [task], else: state.ended),
        waited: state.waited ++ [{task, result}]
    }
  end

  def next_state(state, result, {:call, _, :answer, [request, _status]}),
    do: %{state | answered: state.answered ++ [{request, result}]}

  def next_state(state, result, {:call, _, :interrupt, [_by]}),
    do: %{state | stopped: state.stopped ++ [result], stopping: true}

  def next_state(state, _result, {:call, _, :urgent_steer, []}), do: %{state | stopping: true}

  def next_state(state, _result, {:call, _, call, _args})
      when call in [:end_turn, :send_at_end, :end_unread, :retry],
      do: %{state | stopping: false}

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, call, args} = command, result) do
    next = next_state(state, result, command)
    caller = stream(@parent)

    answered?(call, args, result) and ended?(caller, next.ended) and
      never_dropped?(caller, next) and wakes_agree?(caller) and own_turns?(caller) and
      results_go_on?(caller, next) and
      told_once?(caller, next.asked, next.returned) and provenance?(caller) and
      stale_notices_dropped?(caller, next.answered) and
      open_notices_kept?(caller, next) and in_order?(caller) and moved_on?(call, caller)
  end

  # A wait answers with the task's result when the task ended and the wait still held the
  # caller's turn as it took it, and otherwise says the result comes as a message. A turn
  # that moves on after the end may do so before or after the wait takes the result.
  defp answered?(:delegate_wait, [_task, [:finish], _order], result), do: result == :read

  defp answered?(:delegate_wait, [_task, [:finish | _], _order], result),
    do: result in [:read, :by_message]

  defp answered?(:delegate_wait, _args, result), do: result == :by_message

  defp answered?(_call, _args, _result), do: true

  # The tasks whose result a wait handed the caller.
  defp read(state), do: for({task, :read} <- state.waited, do: task)

  # No notice of a request answered or closed runs after it was: each that started a
  # run had started it by then.
  defp stale_notices_dropped?(caller, answered) do
    messages = StreamState.get(caller, "message")

    Enum.all?(StreamState.list(caller, "run"), fn run ->
      request = get_in(messages, [run["userMessageId"], "notification", "requestId"])

      case List.keyfind(answered, request, 0) do
        {_, started} when request != nil ->
          run["status"] in ["queued", "cancelled"] or run["id"] in started

        _ ->
          true
      end
    end)
  end

  # A notice of a request still open is never dropped.
  defp open_notices_kept?(caller, state) do
    messages = StreamState.get(caller, "message")
    open = state.asked -- Enum.map(state.answered, &elem(&1, 0))

    Enum.all?(StreamState.list(caller, "run"), fn run ->
      request = get_in(messages, [run["userMessageId"], "notification", "requestId"])
      run["status"] != "cancelled" or request not in open
    end)
  end

  # No message of the user's still waits behind one they sent after it. Those an interrupt
  # held (`remember_held/0`) keep their order among themselves only: a newer one sent once
  # the caller is idle resumes the queue and starts ahead of them.
  defp in_order?(caller) do
    {held, rest} =
      for(
        %{"userMessageId" => "msg-user-" <> n} = run <- StreamState.list(caller, "run"),
        do: {String.to_integer(n), run}
      )
      |> Enum.sort()
      |> Enum.map(&elem(&1, 1))
      |> Enum.split_with(&(&1["id"] in Process.get(:held)))

    Enum.all?([held, rest], fn runs ->
      waiting = Enum.map(runs, &(&1["status"] == "queued"))
      waiting == Enum.sort(waiting)
    end)
  end

  # What ends the caller's turn, or starts its queue, leaves nothing ready while idle:
  # what is held waits for the user, or for a turn that completes.
  defp moved_on?(call, caller) when call in [:end_turn, :send_at_end, :end_unread, :start_next] do
    runs = StreamState.list(caller, "run")

    Enum.any?(runs, &(&1["status"] in @active)) or
      not Enum.any?(runs, &(&1["status"] == "queued" and &1["queueHeld"] != true))
  end

  defp moved_on?(_call, _caller), do: true

  # Each wake is the delegating turn's (a wake names the tasks of one turn): the first
  # turn's is the case's flow or nobody's, as the caller is; a turn the user started is
  # nobody's. A turn a wake or a notice started is a flow's when the turn it goes back
  # to is (`HalC2.Flows.run_origin/4`), so it is the case's flow or nobody's, never
  # another's.
  defp provenance?(caller) do
    runs = StreamState.get(caller, "run")
    tasks = StreamState.get(caller, "subagent")

    flow =
      case Process.get(:caller_flow) do
        nil -> %{}
        flow -> %{"flowId" => flow, "fromFlow" => true}
      end

    Enum.all?(wakes(caller), fn {message, [id | _]} ->
      run = runs[tasks[id]["runId"]] || %{}
      origin = Map.take(message, ["flowId", "fromFlow"])

      cond do
        run["id"] == "parent-run" -> origin == flow
        String.starts_with?(run["userMessageId"] || "", "msg-") -> origin == %{}
        true -> origin in [%{}, flow]
      end
    end)
  end

  # Each request the children opened reaches the caller once, in a message or in the
  # wait that returned it, and no message tells of any other.
  defp told_once?(caller, asked, returned) do
    told =
      for message <- StreamState.list(caller, "message"),
          String.starts_with?(message["id"], "message:delegate-request:"),
          do: message["id"]

    Enum.all?(told, fn id -> Enum.any?(asked, &(id =~ ":#{&1}:")) end) and
      Enum.all?(asked, fn request ->
        Enum.count(told, &(&1 =~ ":#{request}:")) + Enum.count(returned, &(&1 == request)) == 1
      end)
  end

  # Each wake the caller is working on, or worked on, started that turn itself.
  defp own_turns?(caller) do
    runs = StreamState.get(caller, "run")

    Enum.all?(wakes(caller), fn {message, _ids} ->
      run = message["runId"] && runs[message["runId"]]
      run == nil or run["userMessageId"] == message["id"]
    end)
  end

  # The tasks that ended in the MC are those the model ended.
  defp ended?(caller, ended) do
    for(
      task <- StreamState.list(caller, "subagent"),
      task["status"] == "completed",
      do: task["id"]
    )
    |> Enum.sort() == Enum.sort(ended)
  end

  # Every ended task is delivered, by a wake naming it, or pending on a wake for its
  # turn that is with the caller now, or acknowledged to the wait that handed it over
  # and named by no wake; never acknowledged to no one, nor disposed unless the user's
  # Stop gave it up, when it is always disposed, or was read before.
  defp never_dropped?(caller, state) do
    named = caller |> wakes() |> Enum.flat_map(fn {_message, ids} -> ids end)
    in_flight = in_flight(caller)
    read = read(state)
    given_up = given_up(caller, state)

    Enum.all?(StreamState.list(caller, "subagent"), fn task ->
      case {task["status"], task["completionDelivery"]["state"]} do
        {_status, "disposed"} -> task["id"] in given_up
        {"completed", "acknowledged"} -> task["id"] in read and task["id"] not in named
        {"running", "pending"} -> task["id"] not in given_up
        {"completed", "delivered"} -> task["id"] in named and task["id"] not in given_up
        {"completed", "pending"} -> task["runId"] in in_flight and task["id"] not in named
        _ -> false
      end
    end)
  end

  # The tasks whose results the user's Stop gave up: those of the turns it stopped.
  defp given_up(caller, state) do
    turns = List.flatten(state.stopped)
    for task <- StreamState.list(caller, "subagent"), task["runId"] in turns, do: task["id"]
  end

  # A result waits behind the turn working and what was sent before it, never on the hold
  # an interrupt puts on the queue, unless that was the user's Stop; and once the user's
  # Stop gave a turn's results up, no wake for that turn waits to start.
  defp results_go_on?(caller, state) do
    turns = List.flatten(state.stopped)
    runs = StreamState.get(caller, "run")

    Enum.all?(wakes(caller), fn {message, _ids} ->
      run = runs[message["runId"]] || %{}

      run["status"] != "queued" or
        (message["delegatedCompletion"]["parentRunId"] not in turns and
           (run["queueHeld"] != true or turns != []))
    end)
  end

  # No task in two wakes, none named twice in one.
  defp wakes_agree?(caller) do
    named = caller |> wakes() |> Enum.flat_map(fn {_message, ids} -> ids end)
    length(named) == length(Enum.uniq(named))
  end

  # With the commands done, the caller works through what it has: each turn ends and
  # the next starts, until nothing is left. Every task that ended was then named by
  # one wake, which ran to its end or was interrupted with the task's result in it,
  # unless a wait handed its result over or the user's Stop gave it up.
  defp drained?(state) do
    drain(length(state.tasks) * 2 + 20)
    caller = stream(@parent)
    runs = StreamState.get(caller, "run")
    wakes = wakes(caller)
    read = read(state)
    given_up = given_up(caller, state)

    Enum.all?(state.ended, fn task ->
      case {task in read or task in given_up,
            Enum.filter(wakes, fn {_message, ids} -> task in ids end)} do
        {true, []} ->
          true

        # The wake had started when the user's Stop gave up the rest of its turn's.
        {true, [_wake]} ->
          task in given_up

        {false, [{message, _ids}]} ->
          runs[message["runId"]]["status"] in ~w(completed interrupted)

        _ ->
          false
      end
    end) and
      Enum.all?(StreamState.list(caller, "subagent"), fn task ->
        case {task["status"], task["completionDelivery"]["state"]} do
          {"completed", "delivered"} -> true
          {"completed", "acknowledged"} -> task["id"] in read
          {"completed", "disposed"} -> task["id"] in given_up
          {"completed", _} -> false
          _ -> true
        end
      end)
  end

  defp drain(0), do: :ok

  defp drain(steps) do
    runs = StreamState.list(stream(@parent), "run")

    cond do
      Enum.any?(runs, &(&1["status"] in @active)) ->
        end_turn(:report_first)
        drain(steps - 1)

      Enum.any?(runs, &(&1["status"] == "queued" and &1["queueHeld"] != true)) ->
        start_next()
        drain(steps - 1)

      # Only what an interrupt held is left: the user resumes it.
      Enum.any?(runs, &(&1["status"] == "queued")) ->
        {:ok, _} =
          HalC2.Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => @parent})

        drain(steps - 1)

      true ->
        :ok
    end
  end

  # The wakes the caller was sent: a message naming the tasks it carries, with its run.
  # A queued wake that was cancelled (`Delegation.stop_wakes/2`) never runs, so is none;
  # nor is one interrupted before the caller's agent got it, whose results come again.
  defp wakes(caller) do
    runs = StreamState.get(caller, "run")

    for message <- StreamState.list(caller, "message"),
        ids = get_in(message, ["delegatedCompletion", "taskIds"]),
        ids != nil,
        run = runs[message["runId"]] || %{},
        run["status"] != "cancelled" and run["unsent"] != true,
        do: {message, ids}
  end

  # The caller's turns a wake is with now: the turn that started each active wake.
  defp in_flight(caller) do
    runs = StreamState.get(caller, "run")

    for {message, _ids} <- wakes(caller),
        (runs[message["runId"]] || %{})["status"] in @active,
        do: message["delegatedCompletion"]["parentRunId"]
  end

  # --- the real side ----------------------------------------------------------------

  # The caller, with its turn running, and the tasks it delegated, each to a child
  # thread of its own with a run working.
  defp setup do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @parent,
        "projectId" => "project-1",
        "title" => "Caller",
        "modelSelection" => selection(),
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    commit(
      @parent,
      [
        {"message", "parent-message",
         %{"id" => "parent-message", "runId" => "parent-run", "role" => "user"}
         |> Map.merge(if flow = Process.get(:caller_flow), do: %{"flowId" => flow}, else: %{})},
        {"run", "parent-run",
         %{
           "id" => "parent-run",
           "ordinal" => 1,
           "status" => "running",
           "userMessageId" => "parent-message",
           "providerInstanceId" => selection()["instanceId"]
         }}
      ] ++ Enum.flat_map(@tasks, &delegated(&1, "parent-run", "always"))
    )

    Enum.each(@tasks, &start_child/1)
  end

  # The task and its node, as the caller's run `run_id` delegating it leaves them.
  defp delegated(task, run_id, wake) do
    open = %{"status" => "running", "completedAt" => nil}

    [
      {"subagent", task,
       Map.merge(open, %{
         "id" => task,
         "origin" => "app_owned",
         "runId" => run_id,
         "childThreadId" => child(task),
         "title" => task,
         "completionWake" => wake,
         "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
       })},
      {"node", task, Map.put(open, "id", task)}
    ]
  end

  # The task's child thread, its run working.
  defp start_child(task) do
    commit(child(task), [
      {"thread", child(task),
       %{
         "id" => child(task),
         "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => @parent}
       }},
      {"run", "run-1", %{"id" => "run-1", "ordinal" => 1, "status" => "running"}}
    ])
  end

  # The caller's agent delegates `task` in its turn and waits on it (a turn of the user's
  # starts first when the caller is idle); meanwhile `during` happens, in order: the
  # child finishes, the user steers the turn, or the turn ends (`end_turn/1`). Returns
  # how the wait answered: `:read` with the task's result, `:by_message` saying the
  # result comes as a message, or what else it said.
  def delegate_wait(task, during, order) do
    run = active_run()
    commit(@parent, delegated(task, run["id"], "settled_only"))
    start_child(task)
    waiter = Task.async(fn -> Delegation.wait(@parent, task, 30_000) end)

    Enum.each(during, fn
      :finish -> finish(task)
      :steer -> steer()
      :end_run -> end_turn(order)
    end)

    case Task.await(waiter, :infinity) do
      {:ok, %{"status" => "completed", "summary" => _} = reply}
      when not is_map_key(reply, "waitEnded") ->
        :read

      {:ok, %{"waitEnded" => true} = reply}
      when not is_map_key(reply, "summary") or
             :erlang.map_get("summary", reply) == nil ->
        :by_message

      other ->
        other
    end
  end

  # The caller's active turn, a user's one started for it when it has none.
  defp active_run do
    Enum.find_value([fn -> :ok end, &user_turn/0, &start_next/0], fn step ->
      step.()
      active()
    end) || raise "the caller has no turn"
  end

  defp active, do: Enum.find(StreamState.list(stream(@parent), "run"), &(&1["status"] in @active))

  # The user steers the caller's active turn, if it has one: the message the MC writes
  # into the turn once its provider took the steer.
  def steer do
    case active() do
      nil ->
        :ok

      run ->
        id = "steer-#{System.unique_integer([:positive])}"

        commit(@parent, [
          {"message", id,
           %{
             "id" => id,
             "runId" => run["id"],
             "role" => "user",
             "text" => "steer",
             "createdBy" => "user"
           }}
        ])

        :ok
    end
  end

  # The user retries a turn: it is interrupted, ends, and they send their message again.
  def retry(order) do
    interrupt(:plain)
    end_turn(order)
    user_turn()
  end

  # The child's request is answered or closed. Returns the caller's runs started by
  # then.
  def answer(request, status) do
    started = started()

    commit(child(task_of(request)), [{"runtime-request", request, %{"status" => status}}])
    started
  end

  defp started do
    for run <- StreamState.list(stream(@parent), "run"),
        run["status"] != "queued",
        do: run["id"]
  end

  # The task's child answers and its run ends, which reports to the caller at once. The
  # end closes the requests the run stopped on, as the turn writer does; a question
  # answered with a message stays open. Returns the caller's runs started by then.
  def finish(task) do
    started = started()

    closed =
      for request <- StreamState.list(stream(child(task)), "runtime-request"),
          request["status"] == "pending",
          request["responseCapability"]["type"] != "message",
          do: {"runtime-request", request["id"], %{"status" => "cancelled"}}

    commit(child(task), [
      {"message", "answer",
       %{"id" => "answer", "runId" => "run-1", "role" => "assistant", "text" => "#{task} done"}},
      {"run", "run-1", %{"status" => "completed", "completedAt" => "2026-01-01T00:00:00.000Z"}}
      | closed
    ])

    :ok = Delegation.finished(child(task), "run-1", "completed")
    started
  end

  # The task's child opens a request: the turn writer tells the caller as it opens, and
  # a second telling (a retry, a restart) lands at the same moment.
  def ask(task, kind, n) do
    open(task, kind, n)
    tell_twice(task, n)
    :ok
  end

  # The caller waits on the task, briefly, and the child opens the request as the wait
  # gives up, told twice meanwhile. The wait returns it, or a request an earlier `ask`
  # left pending, and tells the one it did not return once it is over. Returns the
  # request opened here if the wait returned it.
  def ask_waiting(task, kind, n) do
    Application.put_env(:hal_c2, :delegation_hook, {__MODULE__, :during_wait, [task, kind, n]})

    try do
      {:ok, reply} = Delegation.wait(@parent, task, 1)
      if get_in(reply, ["pendingRequest", "requestId"]) == request(task, n), do: request(task, n)
    after
      Application.delete_env(:hal_c2, :delegation_hook)
    end
  end

  @doc false
  def during_wait(task, kind, n, :expiring, task) do
    open(task, kind, n)
    tell_twice(task, n)
  end

  def during_wait(_task, _kind, _n, _stage, _id), do: :ok

  defp tell_twice(task, n) do
    [fn -> Delegation.request_opened(child(task), request(task, n)) end]
    |> List.duplicate(2)
    |> List.flatten()
    |> Enum.map(&Task.async/1)
    |> Enum.each(&(:ok = Task.await(&1)))
  end

  defp open(task, kind, n) do
    request = request(task, n)

    commit(child(task), [
      {"runtime-request", request,
       %{
         "id" => request,
         "kind" => if(kind == "async", do: "user_input", else: kind),
         "responseCapability" => %{"type" => if(kind == "async", do: "message", else: "live")},
         "status" => "pending",
         "createdAt" => "2026-01-01T00:00:00.000Z"
       }}
    ])
  end

  defp request(task, n), do: "req-#{task}-#{n}"

  defp task_of(request), do: request |> String.split("-") |> Enum.at(1)

  # The caller's active turn ends, if it has one. As the turn writer does, the end
  # reports to delegation and starts the next queued turn, from two processes, so
  # either may come first. `meanwhile` happens once the turn ended, before both.
  def end_turn(order, meanwhile \\ fn -> :ok end, unread? \\ false) do
    case active() do
      nil ->
        :ok

      run ->
        status = if asked_to_stop?(run), do: "interrupted", else: "completed"

        done = %{"status" => status, "completedAt" => "2026-01-01T00:00:00.000Z"}

        if unread? and status == "interrupted" do
          {:ok, _} =
            HalC2.Streams.transact(@parent, :thread, fn state ->
              done = %{"s" => Map.put(done, "unsent", true)}
              {[{"run", run["id"], done} | Delegation.unheard(state, run)], {:ok, nil}}
            end)
        else
          commit(@parent, [{"run", run["id"], done}])
        end

        meanwhile.()
        report = fn -> Delegation.finished(@parent, run["id"], status) end
        queue = fn -> HalC2.Orchestration.start_next(@parent) end
        steps = if order == :report_first, do: [report, queue], else: [queue, report]
        Enum.each(steps, & &1.())
    end

    :ok
  end

  # The user's message lands as the caller's turn ends, before its queue moves on.
  def send_at_end(order), do: end_turn(order, &user_turn/0)

  # The caller's turn ends, and when it was asked to stop, before its agent got the message.
  def end_unread(order), do: end_turn(order, fn -> :ok end, true)

  # Whether an interrupt or an urgent steer asked the caller's turn to stop.
  defp asked_to_stop?(run) do
    item = "turn-item:run:#{run["id"]}:signal:interrupt-request"

    StreamState.get(stream(@parent), "turn-item")[item] != nil or
      stream(@parent) |> StreamState.get("run") |> get_in([run["id"], "steeredByRunId"]) != nil
  end

  # The caller's active turn, if it has one, is asked to stop: by the user's Stop
  # (`:stop`), or by a client's plain interrupt, an agent's `hal_c2_thread_interrupt` or
  # the MC cleaning up after itself. It ends with the next `end_turn/1`. The tasks go on
  # after a Stop here, as one that ends just as it is stopped does. Returns the turns
  # whose results this gave up.
  def interrupt(by) do
    case took_message() do
      nil ->
        []

      run ->
        {:ok, _} =
          HalC2.Orchestration.dispatch(
            Map.merge(
              %{"type" => "run.interrupt", "threadId" => @parent, "runId" => run["id"]},
              case by do
                :plain -> %{}
                :agent -> %{"requestedBy" => "agent"}
                :clean_up -> %{"holdQueue" => false}
                :stop -> %{"stopDelegated" => true, "stopDelegatedBy" => []}
              end
            )
          )

        remember_held()
        message = StreamState.get(stream(@parent), "message")[run["userMessageId"]]
        woken_for = get_in(message, ["delegatedCompletion", "parentRunId"])
        if by == :stop, do: Enum.reject([run["id"], woken_for], &is_nil/1), else: []
    end
  end

  # The user's urgent message: the caller's turn is interrupted, and the message starts
  # the next one.
  def urgent_steer do
    if run = took_message() do
      id = System.unique_integer([:positive, :monotonic])

      send_message("msg-urgent-#{id}", %{"type" => "restart_active", "targetRunId" => run["id"]})
      remember_held()
    end

    :ok
  end

  # The runs an interrupt holds in the caller's queue now, for `in_order?/1`: a message the
  # user sends later releases them.
  defp remember_held do
    held =
      for %{"queueHeld" => true} = run <- StreamState.list(stream(@parent), "run"), do: run["id"]

    Process.put(:held, MapSet.union(Process.get(:held), MapSet.new(held)))
  end

  # The caller's active turn, its provider having taken its message.
  defp took_message do
    if run = active() do
      commit(@parent, [
        {"run", run["id"], %{"status" => "running", "startedAt" => "2026-01-01T00:00:00.000Z"}}
      ])

      run
    end
  end

  # The queue starts its next turn, if the caller is idle and one waits.
  def start_next do
    HalC2.Orchestration.start_next(@parent)
    :ok
  end

  # The user sends the caller a message: it starts a turn, or waits behind the one
  # working.
  def user_turn do
    id = System.unique_integer([:positive, :monotonic])
    send_message("msg-user-#{id}", %{"type" => "queue_after_active"})
  end

  defp send_message(id, mode) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => "cmd-#{id}",
        "threadId" => @parent,
        "messageId" => id,
        "text" => "carry on",
        "attachments" => [],
        "modelSelection" => selection(),
        "dispatchMode" => mode,
        "createdBy" => "user",
        "creationSource" => "web"
      })

    :ok
  end

  defp child(task), do: "child-#{task}"

  # The caller's provider, picked for the run.
  defp selection do
    instance = Process.get(:caller_instance, "codex")
    %{"instanceId" => instance, "model" => @models[instance]}
  end

  defp commit(id, entities) do
    {:ok, _} =
      HalC2.Streams.commit(
        id,
        :thread,
        for({kind, eid, s} <- entities, do: {kind, eid, %{"s" => s}})
      )
  end

  defp stream(id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
end
