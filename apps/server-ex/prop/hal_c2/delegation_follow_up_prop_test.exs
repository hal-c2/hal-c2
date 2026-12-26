defmodule HalC2.DelegationFollowUpPropTest do
  @moduledoc """
  A state machine over a follow-up (`Delegation.follow_up/5`): a caller with a turn
  running sends its finished subagent more work, and that message is a task of its own
  (upstream #17696), as is one sent from a shell, outside any thread, with the caller's
  turn running or over (upstream #33446), and one `hal_c2_thread_send` sends for the turn
  the user started on the child, which does not take it. Its send lands at once, is still
  on its way, or is refused; behind the user's turn its run is queued, until it
  starts, the user cancels it, or it is promoted into that turn (upstream #21487); the
  run it starts and the wakes after it start and end, with an answer or without a word;
  the child's runs leave background commands running and delegate tasks of their own,
  whose ends wake the child (upstream #34958, #36411); a run of the child ends on a usage
  limit, which holds the queue and is resumed at the reset, unless someone gives the resume
  up; the caller cancels the follow-up, also as the run it is to stop ends and the user has
  the child start another (hal-c2#4022); the MC restarts. `delegation_prop_test.exs` holds
  how one task settles, `delegation_wakes_prop_test.exs` how many reach the caller; this
  holds how a follow-up to a finished one settles.

  The child's runs are written to its stream as the turn writer leaves them, with no
  provider behind them; the caller has a turn running after the send, so the result
  message waits in its queue. After each command the test reads both tasks back and
  checks:

  - the first task is never touched again;
  - the follow-up, its node and its turn item agree on how it ended, and once settled
    it never changes;
  - it never settles before the run its message starts is in (the child's quiet before
    then is the first task's end), nor while the child has a run active or queued, a
    background command or a delegate of its own still running, a delegate's result
    still to reach it, or a resume due at its usage limit's reset;
  - settled by the child, it ended as and when the child's last run did, with the last
    answer of the runs since its message, never the first task's answer nor that of the
    user's turn before it; one the user cancelled in the queue ended cancelled;
  - a check for a quiet child, a run's end, a dropped resume, or a restart settles it once
    the child is quiet and its run is in;
  - the child has a resume due exactly while the commands left it one: the cancel of a
    follow-up still queued keeps that of the user's turn, any other cancel gives it up;
  - one that could not be sent fails with why, and one the MC stopped before sending
    fails at boot; neither waits on the child;
  - cancelling it while it is open cancels it, disposes of its delivery and leaves the
    child nothing active, whatever the child holds, but for one still queued (or
    cancelled there), whose cancel leaves the user's turn alone; cancelling one that
    ended is refused and changes nothing;
  - a run of the user's that has the child by the time the cancel gets to it goes on,
    unasked to stop, and so does what it delegated;
  - the child's runs are where the commands left them: none is stopped besides;
  - the caller gets at most one result.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.{Delegation, LimitRecovery}
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @parent "parent"
  @child "child"
  @first "node:subagent:first"
  # As `hal_c2_thread_send` names the message of this caller and `clientRequestId`.
  @request "follow-up"
  @message "message:mcp:#{@parent}:#{@request}"
  @ended ~w(completed failed interrupted cancelled)
  @owed_types ~w(command_execution subagent)
  @reset "2099-01-01T07:00:00.000Z"

  property "a follow-up to a finished subagent settles once, after its own run, when the child is quiet",
    numtests: HalC2.Prop.numtests(200),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("delegation-follow-up")

            HalC2.Prop.start_services([
              HalC2.Settings,
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              {Registry, keys: :unique, name: HalC2.Codex.Registry},
              {Registry, keys: :duplicate, name: HalC2.Orchestration.Delegation.Waits},
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch
            ])

            Process.delete(:follow_up)
            Application.delete_env(:hal_c2, :delegation_hook)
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
  # %{id, status}, and held: true for one a limit held in the queue; armed: the run whose
  # limit the child resumes from, while no newer run has started;
  # commands: background commands, %{id, run, open}; delegates: the child's own
  # tasks, %{id, run, state} with state :running, :pending (ended, its result still to
  # reach the child) or :delivered.
  def initial_state,
    do: %{
      sent: nil,
      own: nil,
      over: false,
      runs: [],
      armed: nil,
      commands: [],
      delegates: []
    }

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
          do:
            [
              {6,
               {:call, __MODULE__, :follow_up,
                [
                  frequency([{4, :sent}, {2, :in_flight}, {1, :refused}]),
                  oneof([:caller, :shell, :shell_after_turn]),
                  next(state),
                  arrives(state)
                ]}}
            ] ++
              if(arrives(state) == "queued",
                do: [
                  {4, {:call, __MODULE__, :follow_up, [:sent, :tool, next(state), "queued"]}}
                ],
                else: []
              ),
          # A cancel while a limit holds the queue is a rare find otherwise.
          else: [{if(waiting?(state), do: 6, else: 1), {:call, __MODULE__, :cancel, []}}]
        ) ++
        if(stoppable(state) == nil,
          do: [],
          else: [
            {3,
             {:call, __MODULE__, :cancel_overtaken,
              [stoppable(state), next(state), "own-#{length(state.delegates) + 1}"]}}
          ]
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
            {if(queued?(state), do: 8, else: 3), {:call, __MODULE__, :limit, [hd(running)]}},
            {3,
             {:call, __MODULE__, :background, ["bg-#{length(state.commands) + 1}", hd(running)]}},
            {3,
             {:call, __MODULE__, :delegate, ["own-#{length(state.delegates) + 1}", hd(running)]}}
          ]
        ) ++
        if(waiting?(state),
          do:
            [{2, {:call, __MODULE__, :drop, []}}] ++
              if(queued?(state),
                do: [],
                else: [{5, {:call, __MODULE__, :resume, [next(state)]}}]
              ),
          else: []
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

  # The run a cancel of the open follow-up is to stop, nil when it stops none: nothing
  # runs, or the follow-up is still in the queue or was cancelled there.
  defp stoppable(%{over: false, sent: sent} = state) when sent in [:in_flight, :begun] do
    if own_status(state) not in ~w(queued cancelled),
      do: Enum.find_value(state.runs, &if(&1.status == "running", do: &1.id))
  end

  defp stoppable(_state), do: nil

  # Whether the child goes on by itself at its limit's reset: the armed run is its latest,
  # those that never started aside: held in the queue, or cancelled there.
  defp waiting?(%{armed: armed} = state) do
    latest =
      state.runs
      |> Enum.reject(&(&1.status == "cancelled" or (&1[:held] == true and &1.status == "queued")))
      |> List.last()

    armed != nil and latest != nil and latest.id == armed
  end

  # What the follow-up's run is once its message lands.
  defp arrives(state), do: if(working?(state), do: "queued", else: "running")

  def precondition(state, {:call, _, :follow_up, [_how, from, id, status]}),
    do:
      state.sent == nil and id == next(state) and status == arrives(state) and
        (from != :tool or status == "queued")

  def precondition(state, {:call, _, :user_turn, _}), do: state.sent == nil and state.runs == []
  def precondition(state, {:call, _, :start, _}), do: queued?(state) and not working?(state)
  def precondition(state, {:call, _, :unqueue, _}), do: queued?(state)

  def precondition(state, {:call, _, :promote, [_id, into]}),
    do: queued?(state) and Enum.any?(state.runs, &(&1.id == into and &1.status == "running"))

  def precondition(state, {:call, _, :cancel, _}), do: state.sent != nil

  def precondition(state, {:call, _, :cancel_overtaken, [run, new, delegate]}),
    do:
      run != nil and stoppable(state) == run and new == next(state) and
        not Enum.any?(state.delegates, &(&1.id == delegate))

  def precondition(state, {:call, _, :drop, _}), do: waiting?(state)

  def precondition(state, {:call, _, :resume, [id]}),
    do: waiting?(state) and not queued?(state) and id == next(state)

  def precondition(state, {:call, _, :arrive, [id, status]}),
    do: state.sent == :in_flight and id == next(state) and status == arrives(state)

  def precondition(state, {:call, _, call, [run | _]}) when call in [:finish, :limit],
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

  # The limit holds what is queued, and the settings have the child resume at the reset.
  def next_state(state, _result, {:call, _, :limit, [id]}) do
    state = run_state(state, id, "failed")
    hold = &if(&1.status == "queued", do: Map.put(&1, :held, true), else: &1)
    %{state | runs: Enum.map(state.runs, hold), armed: id}
  end

  def next_state(state, _result, {:call, _, :drop, []}), do: %{state | armed: nil}

  def next_state(state, _result, {:call, _, :resume, [id]}),
    do: %{state | runs: state.runs ++ [%{id: id, status: "running"}]}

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
  # the wakes for those that ended: none is owed any more, nor is a resume.
  def next_state(%{sent: sent} = state, _result, {:call, _, :cancel, []})
      when sent in [:in_flight, :begun] do
    state = %{state | over: true}
    own = Enum.find(state.runs, &(&1.id == state.own))

    if own != nil and own.status in ~w(queued cancelled),
      do: run_state(state, own.id, "cancelled"),
      else: stopped(state)
  end

  # Its run had ended by itself, so only what that and the runs before it delegated is
  # stopped: the new run, and its own delegate, are the user's.
  def next_state(state, _result, {:call, _, :cancel_overtaken, [run, new, delegate]}) do
    state = run_state(state, run, "completed")

    %{
      state
      | over: true,
        armed: nil,
        runs: state.runs ++ [%{id: new, status: "running"}],
        delegates:
          Enum.map(state.delegates, &%{&1 | state: :delivered}) ++
            [%{id: delegate, run: new, state: :running}]
    }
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
      | armed: nil,
        runs:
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
    now = next_state(state, result, did)
    quiet = quiet?(child) and not waiting?(now)

    first_kept?() and runs_kept?(now, child) and delivered_once?() and
      agree?(after_) and kept?(before, after_) and
      LimitRecovery.resumes_at(child) == if(waiting?(now), do: @reset) and
      settles_right?(state, call, args, before, after_, child, quiet) and
      expected?(state, call, before, after_, child, quiet)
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
  defp settles_right?(state, call, _args, before, task, child, quiet) do
    cond do
      settled?(before) or not settled?(task) ->
        true

      call in [:cancel, :cancel_overtaken] ->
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

        quiet and task["subagent"]["status"] == last["status"] and
          task["subagent"]["completedAt"] == last["completedAt"] and
          task["subagent"]["result"] == result(last["status"], last_answer(child))
    end
  end

  # What settles an open, begun follow-up once the child is quiet, and how a cancel ends
  # one.
  defp expected?(state, :cancel_overtaken, _before, task, child, _quiet) do
    new = next(state)
    items = StreamState.get(child, "turn-item")
    [delegate] = child |> StreamState.list("subagent") |> Enum.filter(&(&1["runId"] == new))

    task["subagent"]["status"] == "cancelled" and
      task["subagent"]["completionDelivery"]["state"] == "disposed" and
      items["turn-item:run:#{new}:signal:interrupt-request"] == nil and
      delegate["status"] == "running" and delegate["stopRequestedAt"] == nil
  end

  defp expected?(state, call, before, task, child, quiet) do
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

      call when call in [:check, :finish, :limit, :drop, :restart] ->
        settled?(before) or not begun or not quiet or settled?(task)

      _ ->
        true
    end
  end

  # The status of the run the follow-up's message was in.
  defp own_status(state),
    do: Enum.find_value(state.runs, &if(&1.id == state.own, do: &1.status))

  # The limit speaks first, before the answer given until then.
  defp result("failed", nil),
    do: "Usage limit reached: You've hit your limit (resets at #{@reset})"

  defp result("failed", answer),
    do:
      result("failed", nil) <>
        "\n\nLast assistant message before the task failed:\n#{answer}"

  defp result(status, answer), do: answer || no_answer(status)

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
         "projectId" => "project-1",
         "title" => "Task",
         "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
         "runtimeMode" => "full-access",
         "interactionMode" => "default",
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

    # Arming a resume reads from the caller's row whether it was put away.
    HalC2.Streams.flush_shell(@parent)
    HalC2.Streams.flush_shell(@child)
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "autoResumeLimitedThreads", true), version)

    Process.put(:first, first())
  end

  # `hal_c2_thread_send` to the finished child, by its caller or from a shell while the
  # caller has a turn running or none: its message lands (starting its run, or queueing it
  # behind the user's), is still on its way, or is refused.
  #
  # Or by the tool itself, automatically: no provider is behind the user's turn, so it does
  # not take the message.
  def follow_up(:sent, :tool, run_id, "queued") do
    observe(fn ->
      args = %{"message" => "Now fix them.", "clientRequestId" => @request}
      caller = StreamState.get(stream(@parent), "thread")[@parent]
      {:ok, sent} = HalC2.Mcp.Tools.deliver(@child, caller, args)
      assert %{"delivery" => "queue_after_active", "taskId" => id, "runId" => made} = sent
      assert is_binary(id) and id != @first
      Process.put(:follow_up, id)

      # The run goes on under the name the model has for it.
      run = StreamState.get(stream(@child), "run")[made]

      {:ok, _} =
        HalC2.Streams.commit(@child, :thread, [
          {"run", made, HalC2.Patch.delete()},
          {"run", run_id, %{"s" => Map.put(run, "id", run_id)}},
          {"message", @message, %{"s" => %{"runId" => run_id}}}
        ])
    end)
  end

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

  # The queue's head starts, as the end of the turn before it does, or the reset of the
  # limit that held it, or the user once nothing resumes it.
  def start(id) do
    observe(fn ->
      if LimitRecovery.resumes_at(stream(@child)),
        do: assert(at_reset()["type"] == "queue.resume")

      commit(@child, [{"run", id, Map.put(run(id, "running"), "queueHeld", false)}])
    end)
  end

  # The child's run ends on a usage limit, as the turn writer leaves it: what is queued is
  # held for the reset.
  def limit(id) do
    observe(fn ->
      held =
        for run <- runs(stream(@child)),
            run["status"] == "queued",
            do: {"run", run["id"], %{"queueHeld" => true}}

      commit(
        @child,
        [
          {"turn-item", "turn-item:error:#{id}",
           %{
             "id" => "turn-item:error:#{id}",
             "runId" => id,
             "type" => "error",
             "status" => "failed",
             "ordinal" => item_ordinal(),
             "failure" => %{
               "class" => "usage_limit",
               "message" => "You've hit your limit",
               "resetAt" => @reset
             }
           }},
          {"run", id, ended(id, "failed")}
        ] ++ held
      )

      # A sweep arms it, whether or not a task waits on the child.
      LimitRecovery.arm(stream(@child))
      Delegation.settle_if_quiet(@child)
    end)
  end

  # The reset passes with nothing queued: the child is told to go on.
  def resume(id) do
    observe(fn ->
      assert at_reset()["type"] == "message.dispatch"
      commit(@child, [{"run", id, run(id, "running")}])
    end)
  end

  # Someone gives the resume up (`Delegation.resume_dropped/1` reports it).
  def drop do
    observe(fn ->
      HalC2.Orchestration.give_up_resume(@child)
      Delegation.settle_if_quiet(@child)
    end)
  end

  defp at_reset do
    {:ok, reset, _} = DateTime.from_iso8601(@reset)
    LimitRecovery.decide(@child, DateTime.to_unix(reset, :millisecond))
  end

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
  def delegate(id, run), do: observe(fn -> commit(@child, delegated(id, run)) end)

  defp delegated(id, run) do
    [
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
    ]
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

  # `task_cancel` on the follow-up as the run it is to stop ends, and the user's next message
  # has the child before the interrupt goes out.
  def cancel_overtaken(run, new, delegate) do
    observe(fn ->
      id = Process.get(:follow_up)

      Application.put_env(
        :hal_c2,
        :delegation_hook,
        {__MODULE__, :overtake, [id, run, new, delegate]}
      )

      result = Delegation.cancel(@parent, id)
      Application.delete_env(:hal_c2, :delegation_hook)
      assert {:ok, %{"status" => "cancelled"} = answer} = result
      refute Map.has_key?(answer, "interruptFailed")
    end)
  end

  # The hook of that cancel alone, not of those for the child's own delegates.
  def overtake(id, run, new, delegate, :cancelling, id) do
    commit(
      @child,
      [
        {"run", run, ended(run, "completed")},
        {"run", new, Map.put(run(new, "running"), "userMessageId", "users-#{new}")}
      ] ++ delegated(delegate, new)
    )
  end

  def overtake(_id, _run, _new, _delegate, _stage, _task), do: :ok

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
