defmodule HalC2.DelegationFollowUpPropTest do
  @moduledoc """
  A state machine over a follow-up (`Delegation.follow_up/5`): a caller with a turn
  running sends its finished subagent more work, and that message is a task of its own
  (upstream #17696), as is one sent from a shell, outside any thread, with the caller's
  turn running or over (upstream #33446). Its send lands at once, is still on its way, or
  is refused; behind a turn the user started on the child its run is queued, until it
  starts, the user cancels it, or it is promoted into that turn (upstream #21487); the
  run it starts and the wakes after it start and end, with an answer or without a word;
  the child's runs leave background commands running and delegate tasks of their own,
  whose ends wake the child (upstream #34958, #36411); the caller cancels the
  follow-up; the MC restarts. `delegation_prop_test.exs` holds how one task settles,
  `delegation_wakes_prop_test.exs` how many reach the caller; this holds how a
  follow-up to a finished one settles.

  The child's runs are written to its stream as the turn writer leaves them, with no
  provider behind them; the caller has a turn running after the send, so the result
  message waits in its queue. After each command the test reads both tasks back and
  checks:

  - the first task is never touched again;
  - the follow-up, its node and its turn item agree on how it ended, and once settled
    it never changes;
  - it never settles before the run its message starts is in (the child's quiet before
    then is the first task's end), nor while the child has a run active or queued, a
    background command or a delegate of its own still running, or a delegate's result
    still to reach it;
  - settled by the child, it ended as and when the child's last run did, with the last
    answer of the runs since its message, never the first task's answer nor that of the
    user's turn before it; one the user cancelled in the queue ended cancelled;
  - a check for a quiet child, a run's end, or a restart settles it once the child is
    quiet and its run is in;
  - one that could not be sent fails with why, and one the MC stopped before sending
    fails at boot; neither waits on the child;
  - cancelling it while it is open cancels it, disposes of its delivery and leaves the
    child nothing active, whatever the child holds, but for one still queued (or
    cancelled there), whose cancel leaves the user's turn alone; cancelling one that
    ended is refused and changes nothing;
  - the child's runs are where the commands left them: none is stopped besides;
  - the caller gets at most one result.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.Delegation
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @parent "parent"
  @child "child"
  @first "node:subagent:first"
  @message "follow-up-message"
  @ended ~w(completed failed interrupted cancelled)
  @owed_types ~w(command_execution subagent)

  property "a follow-up to a finished subagent settles once, after its own run, when the child is quiet",
    numtests: HalC2.Prop.numtests(200),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("delegation-follow-up")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              {Registry, keys: :duplicate, name: HalC2.Orchestration.Delegation.Waits},
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch
            ])

            Process.delete(:follow_up)
            setup()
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

  # --- model ----------------------------------------------------------------------

  # sent: nil until the follow-up is sent; :in_flight while its message has not
  # landed, :begun once its run is in, :refused or :lost when it never reached the
  # child; own: the run its message is in; over: whether the caller cancelled it; runs:
  # the child's runs since the first task, the user's before the follow-up's,
  # %{id, status};
  # commands: background commands, %{id, run, open}; delegates: the child's own
  # tasks, %{id, run, state} with state :running, :pending (ended, its result still to
  # reach the child) or :delivered.
  def initial_state,
    do: %{sent: nil, own: nil, over: false, runs: [], commands: [], delegates: []}

  def command(state) do
    running = for %{status: "running", id: id} <- state.runs, do: id
    open = for %{open: true, id: id} <- state.commands, do: id
    delegating = for %{state: :running, id: id} <- state.delegates, do: id
    pending = for %{state: :pending, id: id} <- state.delegates, do: id

    frequency(
      [
        {1, {:call, __MODULE__, :check, []}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(state.sent == nil,
          do: [
            {6,
             {:call, __MODULE__, :follow_up,
              [
                frequency([{4, :sent}, {2, :in_flight}, {1, :refused}]),
                oneof([:caller, :shell, :shell_after_turn]),
                next(state),
                arrives(state)
              ]}}
          ],
          else: [{1, {:call, __MODULE__, :cancel, []}}]
        ) ++
        if(state.sent == nil and state.runs == [],
          do: [{12, {:call, __MODULE__, :user_turn, [next(state)]}}],
          else: []
        ) ++
        if(state.sent == :in_flight,
          do: [{4, {:call, __MODULE__, :arrive, [next(state), arrives(state)]}}],
          else: []
        ) ++
        if(queued?(state),
          do:
            if(running == [],
              do: [{8, {:call, __MODULE__, :start, [state.own]}}],
              else: [{3, {:call, __MODULE__, :promote, [state.own, hd(running)]}}]
            ) ++ [{2, {:call, __MODULE__, :unqueue, [state.own]}}],
          else: []
        ) ++
        if(running == [],
          do: [],
          else: [
            {5, {:call, __MODULE__, :finish, [hd(running), frequency([{3, true}, {1, false}])]}},
            {3,
             {:call, __MODULE__, :background, ["bg-#{length(state.commands) + 1}", hd(running)]}},
            {3,
             {:call, __MODULE__, :delegate, ["own-#{length(state.delegates) + 1}", hd(running)]}}
          ]
        ) ++
        if(open == [],
          do: [],
          else: [
            {5, {:call, __MODULE__, :end_background, [oneof(open), oneof([:wakes, :quiet])]}}
          ]
        ) ++
        if(delegating == [],
          do: [],
          else: [{5, {:call, __MODULE__, :end_delegate, [oneof(delegating)]}}]
        ) ++
        if(pending == [] or working?(state) or queued?(state),
          do: [],
          else: [{6, {:call, __MODULE__, :deliver, [hd(pending), next(state)]}}]
        )
    )
  end

  defp next(state), do: "run-#{length(state.runs) + 2}"

  defp working?(state), do: Enum.any?(state.runs, &(&1.status == "running"))

  # The follow-up's run waits in the child's queue, which goes before any wake.
  defp queued?(state), do: Enum.any?(state.runs, &(&1.status == "queued"))

  # What the follow-up's run is once its message lands.
  defp arrives(state), do: if(working?(state), do: "queued", else: "running")

  def precondition(state, {:call, _, :follow_up, [_how, _from, id, status]}),
    do: state.sent == nil and id == next(state) and status == arrives(state)

  def precondition(state, {:call, _, :user_turn, _}), do: state.sent == nil and state.runs == []
  def precondition(state, {:call, _, :start, _}), do: queued?(state) and not working?(state)
  def precondition(state, {:call, _, :unqueue, _}), do: queued?(state)

  def precondition(state, {:call, _, :promote, [_id, into]}),
    do: queued?(state) and Enum.any?(state.runs, &(&1.id == into and &1.status == "running"))

  def precondition(state, {:call, _, :cancel, _}), do: state.sent != nil

  def precondition(state, {:call, _, :arrive, [id, status]}),
    do: state.sent == :in_flight and id == next(state) and status == arrives(state)

  def precondition(state, {:call, _, call, [run | _]}) when call in [:finish],
    do: Enum.any?(state.runs, &(&1.id == run and &1.status == "running"))

  def precondition(state, {:call, _, call, [id, run]}) when call in [:background, :delegate],
    do:
      Enum.any?(state.runs, &(&1.id == run and &1.status == "running")) and
        not Enum.any?(state.commands ++ state.delegates, &(&1.id == id))

  def precondition(state, {:call, _, :end_background, [id, how]}),
    do:
      Enum.any?(state.commands, &(&1.id == id and &1.open)) and
        (how == :quiet or not (working?(state) or queued?(state)))

  def precondition(state, {:call, _, :end_delegate, [id]}),
    do: Enum.any?(state.delegates, &(&1.id == id and &1.state == :running))

  def precondition(state, {:call, _, :deliver, [id, _run]}),
    do:
      not working?(state) and not queued?(state) and
        Enum.any?(state.delegates, &(&1.id == id and &1.state == :pending))

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :follow_up, [:sent, _from, id, status]}),
    do: landed(state, id, status)

  def next_state(state, _result, {:call, _, :follow_up, [how | _]}), do: %{state | sent: how}

  def next_state(state, _result, {:call, _, :arrive, [id, status]}),
    do: landed(state, id, status)

  def next_state(state, _result, {:call, _, :user_turn, [id]}),
    do: %{state | runs: [%{id: id, status: "running"}]}

  def next_state(state, _result, {:call, _, :start, [id]}), do: run_state(state, id, "running")

  def next_state(state, _result, {:call, _, :unqueue, [id]}),
    do: run_state(state, id, "cancelled")

  def next_state(state, _result, {:call, _, :promote, [id, into]}),
    do: %{run_state(state, id, "cancelled") | own: into}

  def next_state(state, _result, {:call, _, :finish, [id, _said]}),
    do: run_state(state, id, "completed")

  def next_state(state, _result, {:call, _, :background, [id, run]}),
    do: %{state | commands: state.commands ++ [%{id: id, run: run, open: true}]}

  # A provider that wakes itself for the command's end starts a run about it.
  def next_state(state, _result, {:call, _, :end_background, [id, how]}) do
    state = %{
      state
      | commands: Enum.map(state.commands, &if(&1.id == id, do: %{&1 | open: false}, else: &1))
    }

    if how == :wakes,
      do: %{state | runs: state.runs ++ [%{id: next(state), status: "running"}]},
      else: state
  end

  def next_state(state, _result, {:call, _, :delegate, [id, run]}),
    do: %{state | delegates: state.delegates ++ [%{id: id, run: run, state: :running}]}

  def next_state(state, _result, {:call, _, :end_delegate, [id]}),
    do: delegate_state(state, id, :pending)

  def next_state(state, _result, {:call, _, :deliver, [id, run]}) do
    state = delegate_state(state, id, :delivered)
    %{state | runs: state.runs ++ [%{id: run, status: "running"}]}
  end

  # One that ended is refused, the first cancel's included.
  def next_state(%{over: true} = state, _result, {:call, _, :cancel, []}), do: state

  # The cancel of a follow-up in the queue, or cancelled there, takes only its run out.
  # Any other interrupts the child's running run, ending it with the commands it left
  # (no provider drives it, hal-c2#2108), and stops the tasks the child delegated and
  # the wakes for those that ended: none is owed any more.
  def next_state(%{sent: sent} = state, _result, {:call, _, :cancel, []})
      when sent in [:in_flight, :begun] do
    state = %{state | over: true}
    own = Enum.find(state.runs, &(&1.id == state.own))

    if own != nil and own.status in ~w(queued cancelled),
      do: run_state(state, own.id, "cancelled"),
      else: stopped(state)
  end

  # A follow-up whose message the MC stopped before sending fails at boot.
  def next_state(%{sent: :in_flight, over: false} = state, _result, {:call, _, :restart, []}),
    do: %{state | sent: :lost}

  def next_state(state, _result, _call), do: state

  defp landed(state, id, status),
    do: %{state | sent: :begun, own: id, runs: state.runs ++ [%{id: id, status: status}]}

  defp run_state(state, id, status),
    do: %{
      state
      | runs: Enum.map(state.runs, &if(&1.id == id, do: %{&1 | status: status}, else: &1))
    }

  defp stopped(state) do
    interrupted = for %{status: "running", id: id} <- state.runs, do: id

    %{
      state
      | runs:
          Enum.map(
            state.runs,
            &if(&1.status == "running", do: %{&1 | status: "interrupted"}, else: &1)
          ),
        commands:
          Enum.map(state.commands, &if(&1.run in interrupted, do: %{&1 | open: false}, else: &1)),
        delegates:
          Enum.map(
            state.delegates,
            &%{&1 | state: :delivered}
          )
    }
  end

  defp delegate_state(state, id, to),
    do: %{
      state
      | delegates: Enum.map(state.delegates, &if(&1.id == id, do: %{&1 | state: to}, else: &1))
    }

  # Every command returns the follow-up before and after it, and the child after.
  def postcondition(state, {:call, _, call, args} = did, {before, after_, child} = result) do
    first_kept?() and runs_kept?(next_state(state, result, did), child) and delivered_once?() and
      agree?(after_) and kept?(before, after_) and
      settles_right?(state, call, args, before, after_, child) and
      expected?(state, call, before, after_, child)
  end

  defp settled?(nil), do: false
  defp settled?(task), do: task["subagent"]["status"] in @ended

  defp first_kept?, do: first() == Process.get(:first)

  defp runs_kept?(%{runs: runs}, child) do
    [_first | since] = runs(child)
    Enum.map(since, &{&1["id"], &1["status"]}) == Enum.map(runs, &{&1.id, &1.status})
  end

  defp agree?(nil), do: true

  defp agree?(%{"subagent" => s, "node" => n, "item" => i}),
    do: s["status"] == n["status"] and s["status"] == i["status"]

  defp kept?(before, task), do: not settled?(before) or before == task

  defp delivered_once? do
    results =
      for message <- StreamState.list(stream(@parent), "message"),
          message["text"] =~ "<delegated_task_result",
          do: message

    length(results) <= 1
  end

  # How a follow-up that just settled ended, by what settled it.
  defp settles_right?(state, call, _args, before, task, child) do
    cond do
      settled?(before) or not settled?(task) ->
        true

      call == :cancel ->
        true

      call == :follow_up and state.sent == nil ->
        task["subagent"]["status"] == "failed" and
          task["subagent"]["result"] =~ "The follow-up was not sent" and
          task["subagent"]["completionDelivery"]["state"] == "disposed"

      call == :restart and state.sent == :in_flight ->
        task["subagent"]["status"] == "failed" and
          task["subagent"]["result"] =~ "never reached the subagent"

      true ->
        [own | _] = since = follow_up_runs(child)
        ran = Enum.reject(since, &(&1["status"] == "cancelled"))
        last = if own["status"] == "cancelled", do: own, else: List.last(ran)

        quiet?(child) and task["subagent"]["status"] == last["status"] and
          task["subagent"]["completedAt"] == last["completedAt"] and
          task["subagent"]["result"] == (last_answer(child) || no_answer(last["status"]))
    end
  end

  # What settles an open, begun follow-up once the child is quiet, and how a cancel ends
  # one.
  defp expected?(state, call, before, task, child) do
    begun = state.sent == :begun

    case call do
      :cancel ->
        if settled?(before),
          do: before == task,
          else:
            task["subagent"]["status"] == "cancelled" and
              task["subagent"]["completionDelivery"]["state"] == "disposed" and
              (own_status(state) in ~w(queued cancelled) or
                 not Enum.any?(
                   runs(child),
                   &(&1["status"] in ~w(queued starting running waiting))
                 ))

      call when call in [:check, :finish, :restart] ->
        settled?(before) or not begun or not quiet?(child) or settled?(task)

      _ ->
        true
    end
  end

  # The status of the run the follow-up's message was in.
  defp own_status(state),
    do: Enum.find_value(state.runs, &if(&1.id == state.own, do: &1.status))

  defp no_answer("completed"), do: "Child task completed without an assistant result."
  defp no_answer("interrupted"), do: "Child task ended with status interrupted."
  defp no_answer(_status), do: nil

  defp runs(child), do: StreamState.list(child, "run") |> Enum.sort_by(& &1["ordinal"])

  # The runs since the follow-up's message, the one it is in first.
  defp follow_up_runs(child) do
    own = StreamState.get(child, "message")[@message]["runId"]
    runs(child) |> Enum.drop_while(&(&1["id"] != own))
  end

  defp last_answer(child) do
    messages = StreamState.get(child, "message")

    child
    |> follow_up_runs()
    |> Enum.map(&messages["answer-#{&1["id"]}"])
    |> Enum.reject(&is_nil/1)
    |> List.last(%{})
    |> Map.get("text")
  end

  # Nothing running or queued, no background command or delegate of its own running,
  # and no delegate's result still to reach it.
  defp quiet?(child) do
    not Enum.any?(runs(child), &(&1["status"] in ~w(preparing starting running waiting queued))) and
      not Enum.any?(
        StreamState.list(child, "turn-item"),
        &(&1["type"] in @owed_types and &1["status"] == "running")
      ) and
      not Enum.any?(
        StreamState.list(child, "subagent"),
        &(&1["status"] in @ended and &1["completionDelivery"]["state"] == "pending")
      )
  end

  # --- the real side ----------------------------------------------------------------

  # The caller, with a turn running, and a first task its child finished, delivered.
  defp setup do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @parent,
        "projectId" => "project-1",
        "title" => "Caller",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    done = %{"status" => "completed", "completedAt" => at(1, 30)}

    commit(@parent, [
      {"run", "parent-run", %{"id" => "parent-run", "ordinal" => 1, "status" => "running"}},
      {"subagent", @first,
       Map.merge(done, %{
         "id" => @first,
         "origin" => "app_owned",
         "runId" => "parent-run",
         "childThreadId" => @child,
         "providerInstanceId" => "codex",
         "title" => "Task",
         "result" => answer("run-1"),
         "startedAt" => at(1, 0),
         "completionWake" => "always",
         "completionDelivery" => %{"state" => "delivered", "observedByRunId" => "parent-run"}
       })},
      {"node", @first, Map.put(done, "id", @first)},
      {"turn-item", "turn-item:subagent:#{@first}",
       Map.merge(done, %{
         "id" => "turn-item:subagent:#{@first}",
         "type" => "subagent",
         "runId" => "parent-run",
         "nodeId" => @first,
         "ordinal" => 0
       })}
    ])

    commit(@child, [
      {"thread", @child,
       %{
         "id" => @child,
         "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => @parent}
       }},
      {"provider-session", "child-session",
       %{"id" => "child-session", "threadId" => @child, "status" => "ready"}},
      {"message", "answer-run-1",
       %{
         "id" => "answer-run-1",
         "runId" => "run-1",
         "role" => "assistant",
         "text" => answer("run-1")
       }},
      {"run", "run-1", ended("run-1", "completed")}
    ])

    Process.put(:first, first())
  end

  # `hal_c2_thread_send` to the finished child, by its caller or from a shell while the
  # caller has a turn running or none: its message lands (starting its run, or queueing it
  # behind the user's), is still on its way, or is refused.
  def follow_up(how, from, run_id, status) do
    observe(fn ->
      if from == :shell_after_turn, do: caller_run("parent-run", 1, "completed")

      send = fn ->
        case how do
          :sent ->
            arrived(run_id, status)
            {:ok, %{}}

          :in_flight ->
            {:ok, %{}}

          :refused ->
            {:error, :refused, "the subagent's thread is archived"}
        end
      end

      sender = if from == :caller, do: @parent
      {_sent, id} = Delegation.follow_up(sender, @child, @message, "Now fix them.", send)
      assert is_binary(id) and id != @first
      Process.put(:follow_up, id)
      if from == :shell_after_turn, do: caller_run("parent-run-2", 2, "running")
    end)
  end

  defp caller_run(id, ordinal, status),
    do: commit(@parent, [{"run", id, %{"id" => id, "ordinal" => ordinal, "status" => status}}])

  def arrive(id, status), do: observe(fn -> arrived(id, status) end)

  # The user writes to the finished child.
  def user_turn(id) do
    observe(fn ->
      commit(@child, [{"run", id, Map.put(run(id, "running"), "userMessageId", "users")}])
    end)
  end

  # The queue's head starts, as the end of the turn before it does.
  def start(id), do: observe(fn -> commit(@child, [{"run", id, run(id, "running")}]) end)

  # The user takes the follow-up's message out of the queue.
  def unqueue(id) do
    observe(fn ->
      assert {:ok, _} =
               HalC2.Orchestration.dispatch(%{
                 "type" => "queued-run.cancel",
                 "threadId" => @child,
                 "runId" => id
               })
    end)
  end

  # The user has the running turn take the queued message, as `queued-message.promote-to-steer`
  # leaves it once the provider has.
  def promote(id, into) do
    observe(fn ->
      commit(@child, [
        {"message", @message, %{"runId" => into}},
        {"run", id, ended(id, "cancelled")}
      ])
    end)
  end

  defp arrived(id, status) do
    commit(@child, [
      {"message", @message,
       %{"id" => @message, "runId" => id, "role" => "user", "text" => "Now fix them."}},
      {"run", id, Map.put(run(id, status), "userMessageId", @message)}
    ])
  end

  def finish(id, said) do
    observe(fn ->
      answer =
        if said,
          do: [
            {"message", "answer-#{id}",
             %{"id" => "answer-#{id}", "runId" => id, "role" => "assistant", "text" => answer(id)}}
          ],
          else: []

      commit(@child, answer ++ [{"run", id, ended(id, "completed")}])
      # What of `Delegation.finished/3` settles the caller's task: the rest would queue
      # the wake for a delegate's result, which `deliver/2` stands in for.
      Delegation.settle_if_quiet(@child)
    end)
  end

  def background(id, run) do
    observe(fn ->
      commit(@child, [
        {"turn-item", id,
         %{
           "id" => id,
           "ordinal" => item_ordinal(),
           "type" => "command_execution",
           "runId" => run,
           "input" => "npm run build",
           "status" => "running"
         }}
      ])
    end)
  end

  # The command ends: a provider that wakes itself for it starts a run about it, one
  # that does not checks whether the child is quiet.
  def end_background(id, how) do
    observe(fn ->
      commit(@child, [{"turn-item", id, %{"status" => "completed"}}])

      case how do
        :quiet -> Delegation.settle_if_quiet(@child)
        :wakes -> commit(@child, [{"run", wake_id(), run(wake_id(), "running")}])
      end
    end)
  end

  # The child delegates a task of its own (`delegate_task`), as the MC records one.
  def delegate(id, run) do
    observe(fn ->
      commit(@child, [
        {"subagent", id,
         %{
           "id" => id,
           "origin" => "app_owned",
           "runId" => run,
           "childThreadId" => "grandchild-#{id}",
           "status" => "running",
           "completionWake" => "always",
           "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
         }},
        {"node", id, %{"id" => id, "kind" => "subagent", "status" => "running"}},
        {"turn-item", "turn-item:subagent:#{id}",
         %{
           "id" => "turn-item:subagent:#{id}",
           "ordinal" => item_ordinal(),
           "type" => "subagent",
           "runId" => run,
           "nodeId" => id,
           "status" => "running"
         }}
      ])
    end)
  end

  # Its delegate ends; its result is still to reach the child.
  def end_delegate(id) do
    observe(fn ->
      at = at(99, 0)

      commit(@child, [
        {"subagent", id, %{"status" => "completed", "completedAt" => at, "result" => "found it"}},
        {"node", id, %{"status" => "completed", "completedAt" => at}},
        {"turn-item", "turn-item:subagent:#{id}", %{"status" => "completed", "completedAt" => at}}
      ])
    end)
  end

  # The result wakes the child: the wake run starts, and the delivery is its.
  def deliver(id, run) do
    observe(fn ->
      commit(@child, [
        {"run", run, run(run, "running")},
        {"subagent", id,
         %{"completionDelivery" => %{"state" => "delivered", "observedByRunId" => run}}}
      ])
    end)
  end

  def check, do: observe(fn -> Delegation.settle_if_quiet(@child) end)

  # `task_cancel` on the follow-up, refused only once it ended.
  def cancel do
    observe(fn ->
      ended = settled?(follow_up_task())
      result = Delegation.cancel(@parent, Process.get(:follow_up))

      if ended,
        do: assert(match?({:error, "task_not_cancellable", _}, result)),
        else: assert({:ok, %{"status" => "cancelled"}} = result)
    end)
  end

  def restart do
    observe(fn ->
      HalC2.Prop.restart_service(HalC2.Streams)
      Delegation.reconcile(@parent)
    end)
  end

  defp wake_id, do: "run-#{length(runs(stream(@child))) + 1}"

  defp observe(fun) do
    before = follow_up_task()
    fun.()
    {before, follow_up_task(), stream(@child)}
  end

  defp follow_up_task, do: task(Process.get(:follow_up))

  defp first, do: task(@first)

  defp task(nil), do: nil

  defp task(id) do
    state = stream(@parent)

    %{
      "subagent" => StreamState.get(state, "subagent")[id],
      "node" => StreamState.get(state, "node")[id],
      "item" => StreamState.get(state, "turn-item")["turn-item:subagent:#{id}"]
    }
  end

  defp run(id, status) do
    ordinal = id |> String.trim_leading("run-") |> String.to_integer()
    run = %{"id" => id, "ordinal" => ordinal, "status" => status, "updatedAt" => at(ordinal, 0)}
    if status in ~w(queued cancelled), do: run, else: Map.put(run, "startedAt", at(ordinal, 0))
  end

  defp ended(id, status) do
    run = run(id, status)
    end_at = at(run["ordinal"], 30)
    Map.merge(run, %{"completedAt" => end_at, "updatedAt" => end_at})
  end

  defp at(ordinal, second), do: "2026-01-01T00:#{pad(ordinal)}:#{pad(second)}.000Z"

  defp pad(n), do: String.pad_leading("#{n}", 2, "0")

  defp answer(id), do: "answer of #{id}"

  defp commit(id, entities) do
    {:ok, _} =
      HalC2.Streams.commit(
        id,
        :thread,
        for({kind, eid, s} <- entities, do: {kind, eid, %{"s" => s}})
      )
  end

  defp item_ordinal, do: HalC2.Orchestration.next_ordinal(stream(@child))

  defp stream(id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
end
