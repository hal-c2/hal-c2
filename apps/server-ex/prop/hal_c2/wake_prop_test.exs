defmodule HalC2.WakePropTest do
  @moduledoc """
  `HalC2.Orchestration.Wake` against a model of two threads the user archives,
  unarchives and deletes, woken between those for work their provider finished in the
  background, one wake at a time or several at once. Each wake's tries are refused
  (with an error or a raise) a scripted number of times before the engine takes one.
  The model checks what a wake promises:

  - a thread archived or deleted is never sent the wake, and the wake is dropped;
  - otherwise the wake is tried until the engine takes it, at most ten times, waiting
    `retry_delay/1` of each failed attempt in turn; ten refusals drop it;
  - a wake its sender no longer wants (`wanted`) is not tried again, and is dropped;
  - a wake stopped with its supervisor while the engine has a try of it, waiting for git
    or not, ends then: that try was its last, however many failed before it. So does one
    sent while no `Wake` runs, with the streams;
  - every try of one wake is the same `message.dispatch`: one message id and command id,
    queued behind the running turn, from the agent by way of the provider;
  - a wake steered into a running turn (Codex's goal runs) is steered until the engine
    refuses a try with an error, and queued behind the run from then on;
  - it carries on the runs it names (`originRunId` the first, `originRunIds` all when
    several), or else the latest run, and keeps their flow provenance (`flowId` the
    first flow, `flowIds` all when several, `fromFlow`) when flows started them;
  - a follow-up wake (`follow_up`, Muse's) of a subagent whose tasks have all ended is a
    new task of its caller's, open once the wake is sent and failed when every try was
    refused; one of a subagent still at work, or put away, is no task;
  - deleting a subagent at work ends its task, failed for want of the run its wake asked
    for (`Delegation.child_gone/1`); deleting any other thread, or archiving, ends none;
  - it says once how it ended, sent (`on_sent`) or dropped (`on_dropped`);
  - `drain/0` returns only once every wake on its way has been sent or dropped.

  `begin_work/3`, whose work may end as its wait does, answers with how the work ended or
  hands that on, one of the two and once.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.Wake
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @caller "caller"
  @child "child"
  @threads ["t1", "t2", @child]
  @instances ["codex", "claude"]
  @tries 10
  @steered "run:steered"

  property "a wake is sent once, unless its thread was put away or every try failed",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("wake")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch,
              HalC2.Orchestration.Wake
            ])

            :ets.new(__MODULE__, [:named_table, :public, :duplicate_bag])
            Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :engine, []})
            Application.put_env(:hal_c2, :wake_pause, {__MODULE__, :pause, []})

            for id <- [@caller | @threads] do
              {:ok, _} =
                HalC2.Orchestration.dispatch(%{
                  "type" => "thread.create",
                  "threadId" => id,
                  "projectId" => "project-1",
                  "title" => id,
                  "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
                  "runtimeMode" => "full-access",
                  "interactionMode" => "default"
                })
            end

            delegate()
            {history, state, result} = run_commands(__MODULE__, cmds)
            Application.delete_env(:hal_c2, :wake_hook)
            Application.delete_env(:hal_c2, :wake_pause)
            :ets.delete(__MODULE__)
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

  property "the wait between tries doubles from 100 ms to at most 5 s" do
    forall attempt <- non_neg_integer() do
      delay = Wake.retry_delay(attempt)

      delay == min(100 * 2 ** min(attempt, 6), 5_000) and delay >= 100 and delay <= 5_000 and
        Wake.retry_delay(attempt + 1) >= delay
    end
  end

  property "work that may outlast its call is answered or handed on, never both nor neither",
    numtests: HalC2.Prop.numtests(100) do
    # Waits and work of about the same length, so either may be first.
    forall jobs <- resize(6, non_empty(list({range(0, 3), range(0, 3), oneof([:ok, :raise])}))) do
      HalC2.Prop.start_services([HalC2.Orchestration.Wake])
      parent = self()

      answers =
        jobs
        |> Enum.with_index()
        |> Enum.map(fn {{wait, long, ending}, i} ->
          Task.async(fn ->
            work = fn ->
              Process.sleep(long)
              if ending == :raise, do: raise("job #{i}"), else: i
            end

            late = {__MODULE__, :late, [parent, i]}
            begun = Wake.begin_work({:erlang, :apply, [work, []]}, late, wait)
            HalC2.Pump.resume(__MODULE__, begun)
          end)
        end)
        |> Task.await_many()

      :ok = Wake.drain()
      HalC2.Prop.stop_services()

      kept =
        for {{{_wait, _long, ending}, i}, answer} <-
              Enum.zip(Enum.with_index(jobs), answers) do
          late = handed_on(i)

          case {answer, late} do
            {:late, [ended]} -> ended?(ended, ending, i)
            {ended, []} -> ended?(ended, ending, i)
            _ -> false
          end
        end

      Enum.all?(kept)
      |> when_fail(IO.inspect({jobs, answers}))
      |> aggregate(Enum.map(answers, &(&1 == :late)))
    end
  end

  def step(work, event), do: Wake.step_work(work, event)
  def late(parent, i, ended), do: send(parent, {:late, i, ended})

  defp handed_on(i) do
    receive do
      {:late, ^i, ended} -> [ended | handed_on(i)]
    after
      0 -> []
    end
  end

  defp ended?({:ok, i}, :ok, i), do: true
  defp ended?({:exit, {:error, %RuntimeError{}}}, :raise, _i), do: true
  defp ended?(_ended, _ending, _i), do: false

  # --- model ----------------------------------------------------------------------

  # `away`: the threads archived or deleted; `deleted`: those deleted, for good.
  # `next`: the number of the next wake, and of the next run. `runs`: each thread's
  # runs, newest first, as `{ordinal, instance, flow}`, `flow` the flow that started it.
  # `at_work`: a follow-up wake of the child is a task of the caller's that has not ended.
  def initial_state,
    do: %{
      away: MapSet.new(),
      deleted: MapSet.new(),
      next: 0,
      runs: Map.new(@threads, &{&1, []}),
      at_work: false
    }

  def command(state) do
    live = Enum.reject(@threads, &(&1 in state.deleted))

    frequency(
      [
        {5,
         let thread <- oneof(@threads) do
           {:call, __MODULE__, :wake,
            [state.next, thread, oneof(@instances), refusals(), origin(state, thread), steer()]}
         end},
        {2,
         {:call, __MODULE__, :wakes,
          [
            state.next,
            resize(
              3,
              non_empty(
                list({oneof(@threads -- [@child]), oneof(@instances), refusals(), nil, steer()})
              )
            )
          ]}}
      ] ++
        if(state.at_work, do: [{2, {:call, __MODULE__, :task_ends, []}}], else: []) ++
        if(live == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :archive, [oneof(live)]}},
            {2,
             {:call, __MODULE__, :unwanted, [state.next, oneof(live), refusals(), range(0, 4)]}},
            {2, {:call, __MODULE__, :unarchive, [oneof(live)]}},
            {1, {:call, __MODULE__, :delete, [oneof(live)]}},
            {1,
             {:call, __MODULE__, :stopped,
              [
                state.next,
                oneof(live),
                resize(2, list(oneof([:error, :raise]))),
                oneof([:git, :engine]),
                oneof([Wake, HalC2.Streams])
              ]}},
            {3,
             {:call, __MODULE__, :ran,
              [state.next, oneof(live), oneof(@instances), oneof([nil, "flow-a", "flow-b"])]}}
          ]
        )
    )
  end

  # The runs a wake names as the ones it carries on: none (the latest), or some of its
  # thread's, oldest notice first, as a wake answering several notices names them.
  defp origin(state, thread) do
    case state.runs[thread] do
      [] -> nil
      runs -> oneof([nil, resize(3, non_empty(list(oneof(Enum.map(runs, &elem(&1, 0))))))])
    end
  end

  # Whether the wake is steered into the thread's running turn.
  defp steer, do: frequency([{3, false}, {1, true}])

  # How each refused try fails, the engine taking the try after them. Mostly a few;
  # now and then every try.
  defp refusals,
    do:
      frequency([
        {6, resize(3, list(oneof([:error, :raise])))},
        {1, vector(@tries, oneof([:error, :raise]))}
      ])

  def precondition(state, {:call, _, :archive, [thread]}), do: thread not in state.away

  def precondition(state, {:call, _, :unarchive, [thread]}),
    do: thread in state.away and thread not in state.deleted

  def precondition(state, {:call, _, :delete, [thread]}), do: thread not in state.deleted

  def precondition(state, {:call, _, :wake, [n, thread, _, _, origin, _]}),
    do:
      n == state.next and
        (origin == nil or Enum.all?(origin, &List.keymember?(state.runs[thread], &1, 0)))

  def precondition(state, {:call, _, :wakes, [n | _]}), do: n == state.next
  def precondition(state, {:call, _, :task_ends, []}), do: state.at_work

  def precondition(state, {:call, _, :stopped, [n, thread, _, _, _]}),
    do: n == state.next and thread not in state.away

  def precondition(state, {:call, _, :unwanted, [n, _, _, _]}), do: n == state.next

  def precondition(state, {:call, _, :ran, [n, thread, _, _]}),
    do: n == state.next and thread not in state.deleted

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :wake, [_, thread, _, refusals, _, _]}),
    do: %{
      state
      | next: state.next + 1,
        at_work: state.at_work or task(state, thread, refusals) == ["running"]
    }

  def next_state(state, _result, {:call, _, :task_ends, []}), do: %{state | at_work: false}

  # Its task, if it is one, was open before the message went out.
  def next_state(state, _result, {:call, _, :stopped, [_, thread, _, _, _]}),
    do: %{
      state
      | next: state.next + 1,
        at_work: state.at_work or task(state, thread, []) == ["running"]
    }

  def next_state(state, _result, {:call, _, :unwanted, _}), do: %{state | next: state.next + 1}

  def next_state(state, _result, {:call, _, :wakes, [_, wakes]}),
    do: %{state | next: state.next + length(wakes)}

  def next_state(state, _result, {:call, _, :ran, [n, thread, instance, flow]}),
    do: %{state | next: n + 1, runs: Map.update!(state.runs, thread, &[{n, instance, flow} | &1])}

  def next_state(state, _result, {:call, _, :archive, [thread]}),
    do: %{state | away: MapSet.put(state.away, thread)}

  def next_state(state, _result, {:call, _, :unarchive, [thread]}),
    do: %{state | away: MapSet.delete(state.away, thread)}

  def next_state(state, _result, {:call, _, :delete, [thread]}),
    do: %{
      state
      | away: MapSet.put(state.away, thread),
        deleted: MapSet.put(state.deleted, thread),
        at_work: state.at_work and thread != @child
    }

  def postcondition(
        state,
        {:call, _, :wake, [n, thread, instance, refusals, origin, steer]},
        [outcome]
      ),
      do:
        kept?(state, {n, thread, instance, refusals, origin, steer}, outcome) and
          outcome.tasks == task(state, thread, refusals)

  def postcondition(state, {:call, _, :wakes, [n, wakes]}, outcomes) do
    expected =
      Enum.with_index(wakes, fn {thread, instance, refusals, origin, steer}, i ->
        {n + i, thread, instance, refusals, origin, steer}
      end)

    length(outcomes) == length(expected) and
      Enum.all?(Enum.zip(expected, outcomes), fn {w, o} -> kept?(state, w, o) end)
  end

  def postcondition(state, {:call, _, :stopped, [_, thread, refusals, _, _]}, result),
    do: result == {length(refusals) + 1, :shutdown, task(state, thread, [])}

  def postcondition(state, {:call, _, :unwanted, [_, thread, refusals, wanted]}, result) do
    needed = length(refusals) + 1

    result ==
      cond do
        thread in state.away -> {0, [:dropped]}
        needed <= min(wanted, @tries) -> {needed, [:sent]}
        true -> {min(wanted, @tries), [:dropped]}
      end
  end

  # The tasks open before the delete, as they stand after it.
  def postcondition(%{at_work: at_work}, {:call, _, :delete, [thread]}, ended) do
    ended ==
      cond do
        not at_work -> []
        thread == @child -> ["failed"]
        true -> ["running"]
      end
  end

  def postcondition(_state, _call, result), do: result == :ok

  defp kept?(state, {_n, thread, instance, refusals, origin, steer}, %{
         tries: tries,
         pauses: pauses,
         ended: ended
       }) do
    # Its run is on the model of the latest run on the instance that woke, or of the
    # latest run when that instance has none.
    runs = state.runs[thread]
    latest = Enum.find(runs, &match?({_, ^instance, _}, &1)) || List.first(runs)

    selection =
      case latest do
        nil -> nil
        {ordinal, on, _} -> selection(on, ordinal)
      end

    # It carries on the runs it names, else that latest run, keeping their flows.
    carried =
      if origin,
        do: origin |> Enum.uniq() |> Enum.map(&List.keyfind(runs, &1, 0)),
        else: List.wrap(latest)

    cond do
      thread in state.away ->
        tries == [] and ended == [:dropped]

      length(refusals) >= @tries ->
        length(tries) == @tries and one_wake?(tries, thread, selection) and
          modes?(tries, refusals, steer) and carries?(tries, carried) and
          ended == [:dropped] and
          pauses == Enum.to_list(0..(@tries - 2))

      true ->
        length(tries) == length(refusals) + 1 and one_wake?(tries, thread, selection) and
          modes?(tries, refusals, steer) and carries?(tries, carried) and
          ended == [:sent] and
          pauses == Enum.to_list(0..(length(refusals) - 1)//1)
    end
  end

  # The tasks a wake adds to the caller, by status.
  defp task(state, @child, refusals) do
    cond do
      state.at_work or @child in state.away -> []
      length(refusals) >= @tries -> ["failed"]
      true -> ["running"]
    end
  end

  defp task(_state, _thread, _refusals), do: []

  defp selection(instance, ordinal),
    do: %{"instanceId" => instance, "model" => "model-#{ordinal}"}

  # The tries differ in how they are dispatched only (`modes?/3`).
  defp one_wake?(tries, thread, selection) do
    [first | _] = tries = Enum.map(tries, &Map.delete(&1, "dispatchMode"))

    Enum.all?(tries, &(&1 == first)) and first["modelSelection"] == selection and
      match?(
        %{
          "type" => "message.dispatch",
          "threadId" => ^thread,
          "createdBy" => "agent",
          "creationSource" => "provider"
        },
        first
      ) and first["commandId"] == "command:wake:#{first["messageId"]}"
  end

  # A steered wake's tries are steered up to the first the engine refused with an
  # error, and queued behind the run after it; any other wake's are all queued.
  defp modes?(tries, refusals, steer) do
    refused = Enum.find_index(refusals, &(&1 == :error))

    tries
    |> Enum.with_index()
    |> Enum.all?(fn {try, i} ->
      try["dispatchMode"] ==
        if steer and (refused == nil or i <= refused),
          do: %{"type" => "steer_active", "targetRunId" => @steered},
          else: %{"type" => "queue_after_active"}
    end)
  end

  defp carries?([first | _], []),
    do: first["originRunId"] == nil and first["flowId"] == nil and first["fromFlow"] == nil

  defp carries?([first | _], carried) do
    ids = Enum.map(carried, fn {ordinal, _instance, _flow} -> "run:#{ordinal}" end)
    flows = carried |> Enum.map(&elem(&1, 2)) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    first["originRunId"] == hd(ids) and first["originRunIds"] == several(ids) and
      first["flowId"] == List.first(flows) and first["flowIds"] == several(flows) and
      first["fromFlow"] == if(flows != [], do: true)
  end

  defp several([_, _ | _] = list), do: list
  defp several(_list), do: nil

  # --- commands -------------------------------------------------------------------

  def wake(n, thread, instance, refusals, origin, steer),
    do: wakes(n, [{thread, instance, refusals, origin, steer}])

  # Sends each wake at once and waits on the drain; each wake's tries and waits are
  # told apart by its text.
  def wakes(n, wakes) do
    parent = self()
    before = tasks()

    for {{thread, instance, refusals, origin, steer}, i} <- Enum.with_index(wakes) do
      text = "wake #{n + i}"
      :ets.insert(__MODULE__, {{:script, text}, refusals})

      message =
        if steer,
          do: %{
            "text" => text,
            "dispatchMode" => %{"type" => "steer_active", "targetRunId" => @steered}
          },
          else: %{"text" => text}

      Wake.deliver(thread, message,
        instance: instance,
        follow_up: thread == @child,
        origin_run_ids: origin && Enum.map(origin, &"run:#{&1}"),
        on_sent: fn -> send(parent, {:ended, text, :sent}) end,
        on_dropped: fn -> send(parent, {:ended, text, :dropped}) end
      )
    end

    :ok = Wake.drain()
    added = for {id, status} <- tasks(), not Map.has_key?(before, id), do: status

    for i <- 0..(length(wakes) - 1) do
      text = "wake #{n + i}"

      %{
        tries:
          for({{:try, ^text}, command} <- :ets.lookup(__MODULE__, {:try, text}), do: command),
        pauses:
          for({{:pause, ^text}, attempt} <- :ets.lookup(__MODULE__, {:pause, text}), do: attempt),
        ended: ended(text),
        tasks: added
      }
    end
  end

  # Wakes `thread` for something that matters for `wanted` tries. Answers how often the wake
  # was tried and how it ended.
  def unwanted(n, thread, refusals, wanted) do
    text = "wake #{n}"
    parent = self()
    :ets.insert(__MODULE__, {{:script, text}, refusals})
    tries = fn -> length(:ets.lookup(__MODULE__, {:try, text})) end

    Wake.deliver(thread, %{"text" => text},
      wanted: fn -> tries.() < wanted end,
      on_sent: fn -> send(parent, {:ended, text, :sent}) end,
      on_dropped: fn -> send(parent, {:ended, text, :dropped}) end
    )

    :ok = Wake.drain()
    {tries.(), ended(text)}
  end

  # Every ending the wake told of, so one told twice is seen too.
  defp ended(text) do
    receive do
      {:ended, ^text, how} -> [how | ended(text)]
    after
      0 -> []
    end
  end

  # The caller's tasks, by how they stand.
  defp tasks do
    for task <- StreamState.list(HalC2.Streams.state(@caller), "subagent"),
        into: %{},
        do: {task["id"], task["status"]}
  end

  # The child is a subagent whose task, of the caller's one run, has ended.
  defp delegate do
    :ok = ran(0, @caller, "codex", nil)

    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => @caller}

    {:ok, _} =
      HalC2.Streams.commit(@child, :thread, [
        {"thread", @child, %{"s" => %{"lineage" => lineage}}}
      ])

    task = %{
      "id" => "task",
      "threadId" => @caller,
      "runId" => "run:0",
      "origin" => "app_owned",
      "childThreadId" => @child,
      "status" => "completed"
    }

    {:ok, _} = HalC2.Streams.commit(@caller, :thread, [{"subagent", "task", %{"s" => task}}])
  end

  # The caller's open task ends, as `Delegation` ends it once the child is quiet.
  def task_ends do
    [id] = for {id, "running"} <- tasks(), do: id

    {:ok, _} =
      HalC2.Streams.commit(@caller, :thread, [
        {"subagent", id, %{"s" => %{"status" => "completed"}}}
      ])

    :ok
  end

  # A run that ended on `instance`, numbered `n`, which `flow` started (`nil`: a person).
  def ran(n, thread, instance, flow) do
    message = %{"id" => "message:#{n}", "role" => "user", "text" => "run #{n}"}
    message = if flow, do: Map.put(message, "flowId", flow), else: message

    {:ok, _} =
      HalC2.Streams.commit(thread, :thread, [
        {"message", "message:#{n}", HalC2.Patch.diff(nil, message)},
        {"run", "run:#{n}",
         HalC2.Patch.diff(nil, %{
           "id" => "run:#{n}",
           "threadId" => thread,
           "userMessageId" => "message:#{n}",
           "ordinal" => n,
           "status" => "completed",
           "modelSelection" => selection(instance, n)
         })}
      ])

    :ok
  end

  def archive(thread), do: put_away(thread, "thread.archive")
  def unarchive(thread), do: put_away(thread, "thread.unarchive")

  # Wakes `thread`, whose engine refuses the wake as told and then has it, `where` it is
  # when `service` stops. Answers how often the wake was tried and how it ended, once the
  # service is back, and the tasks it added to the caller.
  def stopped(n, thread, refusals, where, service) do
    text = "wake #{n}"
    before = tasks()
    :ets.insert(__MODULE__, {{:script, text}, refusals})
    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :held, [self(), where]})
    if service != Wake, do: :ok = HalC2.Prop.stop_service(Wake)

    {:ok, pid} = Wake.deliver(thread, %{"text" => text}, follow_up: thread == @child)
    ref = Process.monitor(pid)

    receive do
      {:held, ^text} -> :ok
    after
      30_000 -> raise "the wake was never tried"
    end

    :ok = HalC2.Prop.restart_service(service)

    ending =
      receive do
        {:DOWN, ^ref, _, _, reason} -> reason
      after
        30_000 -> raise "the stopped wake goes on"
      end

    if service != Wake, do: :ok = HalC2.Prop.start_service(Wake)
    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :engine, []})
    added = for {id, status} <- tasks(), not Map.has_key?(before, id), do: status
    {length(:ets.lookup(__MODULE__, {:try, text})), ending, added}
  end

  # A deleted subagent's task ends behind the reply.
  def delete(thread) do
    open = for {id, "running"} <- tasks(), do: id
    :ok = put_away(thread, "thread.delete")
    :ok = settled()
    Enum.map(open, &tasks()[&1])
  end

  # Returns once the work the streams' commands left behind their replies is done.
  defp settled do
    for pid <- Task.Supervisor.children(HalC2.Streams.Tasks), ref = Process.monitor(pid) do
      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        30_000 -> raise "a command's work goes on behind its reply"
      end
    end

    :ok
  end

  defp put_away(thread, type) do
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => type, "threadId" => thread})
    :ok
  end

  # --- the engine's stand-in ------------------------------------------------------

  @doc false
  # Refuses the wake's next scripted try, then takes it in place of the engine.
  def engine(%{"text" => text} = command) do
    :ets.insert(__MODULE__, {{:try, text}, command})
    Process.put({:wake_text, self()}, text)
    [{_, refusals}] = :ets.lookup(__MODULE__, {:script, text})
    tried = length(:ets.lookup(__MODULE__, {:try, text}))

    case Enum.at(refusals, tried - 1) do
      nil -> {:ok, :sent}
      :error -> {:error, "refused"}
      :raise -> raise "refused"
    end
  end

  @doc false
  # Has the wake once its scripted refusals are spent, and tells `parent`.
  def held(parent, where, %{"text" => text} = command) do
    with {:ok, :sent} <- engine(command) do
      hold = fn ->
        send(parent, {:held, text})
        Process.sleep(60_000)
      end

      if where == :git, do: HalC2.Git.within(60_000, hold), else: hold.()
    end
  end

  @doc false
  # Records the wait asked for, by the wake this task is trying, and waits none.
  def pause(attempt) do
    text = Process.get({:wake_text, self()})
    :ets.insert(__MODULE__, {{:pause, text}, attempt})
    0
  end
end
