defmodule HalC2.SettlementPropTest do
  @moduledoc """
  A state machine over `HalC2.Orchestration.Settlement`: a thread and two of its
  subagents' threads, the work that comes and goes in them, what the user does to them,
  and the sweeps (`features/threads/settle.feature`).

  The model keeps what holds each thread open: a run going, a question or approval
  waiting, background work the agent waits on, a delegated task's result it has not been
  given, a pin, a snooze, auto-settle off for it, the user having un-settled it, an
  archive. Then:

  - **no thread settles on its own while anything holds it**, above all a run, a request,
    background work or an owed result, whatever its parent did and however long it sat;
  - a subagent's thread settles once its parent has settled, or is archived or deleted,
    and nothing holds it, with the settings' rules off too, and not before, one the
    provider runs in its parent's session as well;
  - the parent settles once it has been quiet for the settings' days, counted from its
    last wake when it was snoozed, and never by them while they are off;
  - each does so by itself, with no sweep, once the last of its work, or its parent,
    ends; a pin, an owed result, a snooze or an age that goes is left for a sweep,
    which settles all that is left;
  - a thread its stream refused to settle, as its row did not show a change or the
    result it is owed, is judged again at its next change, whatever that is.

  A change may reach a thread's stream and not yet its sidebar row (`touch/1`), so the
  next check may judge it by the row before. After every other command the test waits for
  the service to have judged what the command changed. After each it compares which threads
  are settled with the model. The work is written as the turn writer and the delegation
  would leave it; no provider is behind it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration
  alias HalC2.Orchestration.Settlement
  alias HalC2.Projection.JS

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @parent "parent"
  # The provider runs the second inside the parent's session: its thread has a prompt and
  # never a run.
  @native "child-2"
  @children ["child-1", @native]
  @threads [@parent | @children]
  @day 86_400_000
  # What holds a thread open, and the words of the main check.
  @work ~w(run request background owed)a

  property "a thread settles when nothing holds it, and never before",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("settlement")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Settings,
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch,
              {Settlement, interval: nil}
            ])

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

  # rules: whether the settings settle quiet threads; threads: what holds each, by name,
  # `work` being the kinds of `@work` it has; `quiet`, whether it woke or was made days ago;
  # `refused`, whether it was due when last judged but for a result it is owed; touched:
  # the thread the last command left with a row to come, or nil.
  def initial_state do
    thread = %{
      settled: false,
      kept: false,
      archived: false,
      deleted: false,
      pinned: false,
      snoozed: false,
      off: false,
      quiet: true,
      refused: false,
      work: MapSet.new()
    }

    %{rules: false, touched: nil, threads: Map.new(@threads, &{&1, thread})}
  end

  # A thread that is snoozed is mostly woken next: only a wake with the rules on, before
  # its quiet days pass again, shows that the wake counts. A touch is mostly followed by
  # what judges the thread, as any other command brings its row.
  #
  # Each command shares its weight evenly among its calls, and only the calls the state
  # allows are offered. PropEr gives a case up after 50 refused in a row, which it met
  # when most threads were deleted and little but a sweep was left to do.
  def command(state) do
    snoozed = for {id, %{snoozed: true}} <- state.threads, do: [id]
    each = for id <- @threads, do: [id]
    work = for id <- @threads, kind <- @work, do: [id, kind]

    judged =
      case state.touched do
        nil ->
          []

        @parent ->
          [{40, :rules, [[true]]}]

        _child ->
          for end_ <- ~w(settle archive delete)a, do: {15, end_, [[@parent]]}
      end

    offered = [
      {8, :start, work},
      {8, :finish, work},
      {4, :settle, each},
      {3, :unsettle, each},
      {2, :archive, each},
      {2, :unarchive, each},
      {1, :delete, each},
      {2, :pin, each},
      {2, :unpin, each},
      {6, :snooze, [[@parent] | each]},
      {2, :age, each},
      {2, :auto_settle, for(id <- @threads, on? <- [false, true], do: [id, on?])},
      {4, :rules, [[false], [true]]},
      {6, :touch, each},
      {5, :sweep, [[]]},
      {12, :wake, snoozed}
      | judged
    ]

    # Twelve is a multiple of how many calls any of them has.
    frequency(
      for {weight, fun, calls} <- offered,
          args <- calls,
          call = {:call, __MODULE__, fun, args},
          precondition(state, call),
          do: {weight * div(12, length(calls)), call}
    )
  end

  def precondition(state, {:call, _, :rules, [on?]}), do: state.rules != on?
  def precondition(_state, {:call, _, :sweep, []}), do: true

  def precondition(state, {:call, _, fun, [id | args]}) do
    thread = state.threads[id]

    not thread.deleted and allowed?(fun, args, thread) and
      not (id == @native and fun == :start and args != [:request] and args != [:owed])
  end

  # Work comes only to a thread that is not put away: a message un-settles one first.
  defp allowed?(:start, [kind], t),
    do: not t.settled and not t.archived and kind not in t.work

  defp allowed?(:finish, [kind], t), do: kind in t.work
  # A settle by hand ends the background work and leaves an owed result be. What it, an
  # archive or a snooze does to other work is other suites' matter.
  defp allowed?(:settle, [], t),
    do: not t.settled and not t.archived and :run not in t.work and :request not in t.work

  defp allowed?(:unsettle, [], t), do: t.settled and not t.archived
  defp allowed?(:archive, [], t), do: not t.archived and MapSet.size(t.work) == 0
  defp allowed?(:unarchive, [], t), do: t.archived
  defp allowed?(:delete, [], t), do: MapSet.size(t.work) == 0
  defp allowed?(:pin, [], t), do: not t.pinned and not t.archived
  defp allowed?(:unpin, [], t), do: t.pinned and not t.archived

  defp allowed?(:snooze, [], t),
    do: not t.snoozed and not t.settled and not t.archived and MapSet.size(t.work) == 0

  defp allowed?(:wake, [], t), do: t.snoozed and not t.archived
  defp allowed?(:age, [], t), do: not t.quiet and not t.snoozed
  defp allowed?(:auto_settle, [on?], t), do: t.off == on? and not t.archived

  defp allowed?(:touch, [], _t), do: true

  # The threads a command changes in a way the service watches are checked at once, with
  # the subagents of one that ended; those that settle are changes of their own.
  def next_state(state, _result, {:call, _, fun, args}) do
    touched = if fun == :touch, do: hd(args)
    next(%{state | touched: touched}, fun, args)
  end

  defp next(state, :sweep, []), do: judge(state, @threads)
  defp next(state, :rules, [on?]), do: judge(%{state | rules: on?}, @threads)

  defp next(state, fun, [id | args]) do
    judged? = watched?(fun, args) or state.threads[id].refused
    change = &%{change(fun, args, &1) | refused: false}
    state = %{state | threads: Map.update!(state.threads, id, change)}
    if judged?, do: judge(state, [id | children(id)]), else: state
  end

  defp change(:start, [kind], t), do: %{t | work: MapSet.put(t.work, kind)}
  defp change(:finish, [kind], t), do: %{t | work: MapSet.delete(t.work, kind)}
  defp change(:settle, [], t), do: settled(%{t | work: MapSet.delete(t.work, :background)})
  defp change(:unsettle, [], t), do: %{t | settled: false, kept: true}
  defp change(:archive, [], t), do: %{t | archived: true}
  defp change(:unarchive, [], t), do: %{t | archived: false}
  defp change(:delete, [], t), do: %{t | deleted: true}

  defp change(:pin, [], t),
    do: %{woken(t) | pinned: true, settled: false, kept: t.kept or t.settled}

  defp change(:unpin, [], t), do: %{t | pinned: false}
  defp change(:snooze, [], t), do: %{t | snoozed: true}
  defp change(:wake, [], t), do: woken(t)
  defp change(:age, [], t), do: %{t | quiet: true}
  defp change(:auto_settle, [on?], t), do: %{t | off: not on?}
  defp change(:touch, [], t), do: t

  defp settled(t), do: %{woken(t) | settled: true, kept: false, pinned: false, refused: false}
  defp woken(t), do: %{t | snoozed: false, quiet: t.quiet and not t.snoozed}

  # An owed result, a pin, a snooze and time passing are left for the sweep.
  defp watched?(fun, [kind]) when fun in [:start, :finish], do: kind != :owed
  defp watched?(fun, _args), do: fun not in ~w(pin unpin snooze wake age touch)a

  defp children(@parent), do: @children
  defp children(_id), do: []

  # Settles those of `ids` that are due, and what their ends make due.
  defp judge(state, ids) do
    case Enum.find(ids, &(due?(state, &1) and not owed?(state, &1))) do
      nil ->
        for id <- ids, due?(state, id), reduce: state do
          state -> put_in(state.threads[id].refused, true)
        end

      id ->
        state = %{state | threads: Map.update!(state.threads, id, &settled/1)}
        judge(state, Enum.uniq(ids ++ children(id)))
    end
  end

  defp owed?(state, id), do: :owed in state.threads[id].work

  # Whether nothing its row shows holds the thread: a result it is owed is not on it.
  defp due?(state, id) do
    t = state.threads[id]

    held? =
      t.settled or t.kept or t.archived or t.deleted or t.pinned or t.snoozed or t.off or
        MapSet.size(MapSet.delete(t.work, :owed)) > 0

    parent = state.threads[@parent]

    over? =
      if id == @parent,
        do: state.rules and t.quiet,
        else: parent.deleted or parent.settled or parent.archived

    not held? and over?
  end

  def postcondition(state, {:call, _, _fun, _args} = call, _result) do
    after_state = next_state(state, nil, call)

    for {id, thread} <- after_state.threads, not thread.deleted, reduce: true do
      ok? ->
        {"thread", row} = HalC2.Shell.row(node(), id)
        settled? = row["settledOverride"] == "settled"

        unless settled? == thread.settled do
          IO.puts(
            "#{id}: settled #{settled?}, the model says #{thread.settled}\n" <>
              "  row #{inspect(row)}\n  model #{inspect(after_state)}"
          )
        end

        ok? and settled? == thread.settled
    end
  end

  # --- commands ---------------------------------------------------------------------

  # A run started days ago, so that its end leaves the thread as quiet as it was.
  def start(id, :run) do
    n = System.unique_integer([:positive, :monotonic])
    Process.put({:run, id}, "run-#{n}")

    commit(id, "run", "run-#{n}", %{
      "id" => "run-#{n}",
      "ordinal" => n,
      "status" => "running",
      "requestedAt" => days_ago(9),
      "startedAt" => days_ago(9)
    })
  end

  def start(id, :request) do
    commit(id, "runtime-request", "request", %{
      "id" => "request",
      "threadId" => id,
      "status" => "pending",
      "kind" => "user_input",
      "createdAt" => days_ago(9)
    })
  end

  def start(id, :background) do
    commit(id, "turn-item", "background", %{
      "id" => "background",
      "threadId" => id,
      "runId" => "run-0",
      "type" => "command_execution",
      "status" => "running",
      "awaited" => true
    })
  end

  def start(id, :owed) do
    commit(id, "subagent", "owed", %{
      "id" => "owed",
      "threadId" => id,
      "origin" => "app_owned",
      "status" => "completed",
      "completionDelivery" => %{"state" => "pending"}
    })
  end

  def finish(id, :run) do
    fields = %{"status" => "completed", "completedAt" => days_ago(9)}
    commit(id, "run", Process.get({:run, id}), fields)
  end

  def finish(id, :request),
    do: commit(id, "runtime-request", "request", %{"status" => "resolved"})

  def finish(id, :background),
    do: commit(id, "turn-item", "background", %{"status" => "completed"})

  def finish(id, :owed),
    do: commit(id, "subagent", "owed", %{"completionDelivery" => %{"state" => "delivered"}})

  def settle(id), do: organize(id, "thread.settle")
  def unsettle(id), do: organize(id, "thread.unsettle")
  def archive(id), do: organize(id, "thread.archive")
  def unarchive(id), do: organize(id, "thread.unarchive")
  def delete(id), do: organize(id, "thread.delete")
  def pin(id), do: organize(id, "thread.pin")
  def unpin(id), do: organize(id, "thread.unpin")
  def snooze(id), do: organize(id, "thread.snooze", %{"snoozedUntil" => days_ago(-1)})
  def wake(id), do: organize(id, "thread.unsnooze")
  def auto_settle(id, on?), do: organize(id, "thread.auto-settle.set", %{"enabled" => on?})

  # Days pass since the thread woke.
  def age(id), do: commit(id, "thread", id, %{"lastSnoozeWakeAt" => days_ago(8)})

  # A change the service does not watch, left for its row to follow when it does.
  def touch(id) do
    title = "touched #{System.unique_integer([:positive])}"
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => %{"title" => title}}}])
    :ok
  end

  def rules(on?) do
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(settings, "sidebarAutoSettleAfterDays", if(on?, do: 3)),
        version
      )

    settle_down()
  end

  def sweep do
    :ok = Settlement.sweep()
    settle_down()
  end

  # --- the real side ----------------------------------------------------------------

  defp setup do
    rules(false)

    for id <- @threads do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => id,
          "projectId" => "project-1",
          "title" => id,
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
          "runtimeMode" => "full-access",
          "interactionMode" => "default"
        })

      lineage = %{
        "parentThreadId" => @parent,
        "relationshipToParent" => "subagent",
        "rootThreadId" => @parent
      }

      made = %{"createdAt" => days_ago(10)}
      made = if id == @parent, do: made, else: Map.put(made, "lineage", lineage)
      commit(id, "thread", id, made)

      if id == @native do
        commit(id, "thread", id, %{"creationSource" => "provider"})
        prompt = %{"id" => "prompt", "role" => "user", "text" => "Look", "createdBy" => "agent"}
        at = days_ago(0)

        commit(
          id,
          "message",
          "prompt",
          Map.merge(prompt, %{"createdAt" => at, "updatedAt" => at})
        )
      else
        # Background work outlives a turn, so there has been one.
        commit(id, "run", "run-0", %{
          "id" => "run-0",
          "ordinal" => 0,
          "status" => "completed",
          "requestedAt" => days_ago(9),
          "startedAt" => days_ago(9),
          "completedAt" => days_ago(9)
        })
      end
    end
  end

  defp days_ago(days), do: JS.iso(System.system_time(:millisecond) - days * @day)

  defp organize(id, type, fields \\ %{}) do
    {:ok, _} = Orchestration.dispatch(Map.merge(%{"type" => type, "threadId" => id}, fields))
    settle_down()
  end

  defp commit(id, kind, entity, fields) do
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{kind, entity, %{"s" => fields}}])
    settle_down()
  end

  # Each round carries one change to the sidebar, the service's check of it, and what
  # that settles back to the sidebar; a parent's end settles its subagents in the next.
  # The parent's row comes alone, so its subagents may be judged before theirs come.
  defp settle_down do
    for _round <- 1..4 do
      for id <- @threads do
        HalC2.Streams.flush_shell(id)
        :ok = GenServer.call(HalC2.Shell, :sync)
        # The row, then the check it had it send itself.
        _ = :sys.get_state(Settlement)
        _ = :sys.get_state(Settlement)
      end
    end

    :ok
  end
end
