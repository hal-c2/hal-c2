defmodule HalC2.SubagentWaitsPropTest do
  @moduledoc """
  A state machine over one delegated task whose child asks the user things
  (`HalC2.Orchestration.SubagentWaits`, hal-c2#3039): the child's requests open, as
  approvals of several kinds or as questions (`user_input`), and close, also while the
  service is down; the service restarts; the task is cancelled, and a follow-up to the
  child is a task of its own, with its own item. After each command the items in the
  parent are read back. The last task's says:

  - `"waiting"`, on `"approval"` while any of the child's pending requests is one, else on
    `"question"`, while the task has not ended;
  - `"running"` without `"waitingOn"` once nothing is pending, also when the last
    request closed while the service was down, and once the child goes on after an MC
    restart, which ends its requests and its run before the service starts;
  - once the task ended, as it ended, waiting on nothing, whatever the child asks after.

  The earlier tasks' stay as they ended.

  The child's run stays running while its task is open, with no provider behind it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.SubagentWaits
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @parent "parent"
  @child "child"
  @kinds ~w(command file-change permission user_input)

  property "a delegated task's item says what its child waits on",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("subagent-waits")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              {Registry, keys: :duplicate, name: HalC2.Orchestration.Delegation.Waits},
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch,
              SubagentWaits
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

  # pending: the child's pending requests, `{n, kind}` oldest first; next: the next
  # request's number; task: the last task's number; ended: that task was cancelled;
  # run: the child's last run's number.
  def initial_state, do: %{pending: [], next: 0, task: 1, ended: false, run: 1}

  def command(state) do
    pending = for {n, _kind} <- state.pending, do: n

    frequency(
      [
        {4, {:call, __MODULE__, :open, [state.next, oneof(@kinds), false]}},
        {1, {:call, __MODULE__, :open, [state.next, oneof(@kinds), true]}},
        {1, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :cancel, [state.task]}},
        {2, {:call, __MODULE__, :follow_up, [state.task + 1, state.run + 1]}},
        {1, {:call, __MODULE__, :restart_mc, [pending, state.run]}}
      ] ++
        if(pending == [],
          do: [],
          else: [
            {4, {:call, __MODULE__, :close, [oneof(pending), false]}},
            {1, {:call, __MODULE__, :close, [oneof(pending), true]}}
          ]
        )
    )
  end

  def precondition(state, {:call, _, :open, [n, _, _]}), do: n == state.next

  def precondition(state, {:call, _, :close, [n, _]}),
    do: List.keymember?(state.pending, n, 0)

  def precondition(state, {:call, _, :cancel, [n]}), do: n == state.task and not state.ended

  # A child still asking is still at work, so what is sent to it is no new task.
  def precondition(state, {:call, _, :follow_up, [n, run]}),
    do:
      n == state.task + 1 and run == state.run + 1 and state.ended and
        state.pending == []

  def precondition(state, {:call, _, :restart_mc, [pending, run]}),
    do:
      pending == Enum.map(state.pending, &elem(&1, 0)) and run == state.run and
        not state.ended

  def precondition(_state, _call), do: true

  def next_state(state, _res, {:call, _, :open, [n, kind, _]}),
    do: %{state | pending: state.pending ++ [{n, kind}], next: n + 1}

  def next_state(state, _res, {:call, _, :close, [n, _]}),
    do: %{state | pending: List.keydelete(state.pending, n, 0)}

  def next_state(state, _res, {:call, _, :cancel, _}), do: %{state | ended: true}

  def next_state(state, _res, {:call, _, :follow_up, [n, run]}),
    do: %{state | task: n, run: run, ended: false}

  def next_state(state, _res, {:call, _, :restart_mc, [_, run]}),
    do: %{state | pending: [], run: run + 1}

  def next_state(state, _res, _call), do: state

  # `items` are the tasks' items, by number, once the service caught up with the command.
  def postcondition(before, call, items) do
    state = next_state(before, items, call)
    {item, earlier} = Map.pop(items, state.task)

    map_size(earlier) == state.task - 1 and Enum.all?(Map.values(earlier), &cancelled?/1) and
      says?(state, item)
  end

  defp cancelled?(item),
    do: item["status"] == "cancelled" and not Map.has_key?(item, "waitingOn")

  defp says?(state, item) do
    cond do
      state.ended ->
        cancelled?(item)

      state.pending == [] ->
        item["status"] == "running" and not Map.has_key?(item, "waitingOn")

      true ->
        questions? = Enum.all?(state.pending, fn {_n, kind} -> kind == "user_input" end)
        wait = if questions?, do: "question", else: "approval"
        item["status"] == "waiting" and item["waitingOn"] == wait
    end
  end

  # --- commands -------------------------------------------------------------------

  # The child asks; with `down?` while the service is stopped.
  def open(n, kind, down?) do
    while(down?, fn ->
      commit(@child, [
        {"runtime-request", request(n),
         %{
           "id" => request(n),
           "kind" => kind,
           "status" => "pending",
           "runId" => "child-run-1",
           "createdAt" => DateTime.to_iso8601(DateTime.add(~U[2026-01-01 00:00:00Z], n))
         }}
      ])
    end)
  end

  def close(n, down?),
    do:
      while(down?, fn ->
        commit(@child, [{"runtime-request", request(n), %{"status" => "resolved"}}])
      end)

  def restart do
    :ok = HalC2.Prop.restart_service(SubagentWaits)
    items()
  end

  def cancel(n) do
    {:ok, _} = HalC2.Orchestration.Delegation.cancel(@parent, task(n))
    items()
  end

  def follow_up(n, run) do
    delegate(n)
    run(run, "running")
    items()
  end

  # What was pending expires and the run is interrupted before the service starts, and
  # the child then goes on in a run of its own.
  def restart_mc(pending, run) do
    while(true, fn ->
      for n <- pending,
          do: commit(@child, [{"runtime-request", request(n), %{"status" => "expired"}}])

      run(run, "interrupted")
    end)

    run(run + 1, "running")
    items()
  end

  defp run(n, status) do
    id = "child-run-#{n}"
    commit(@child, [{"run", id, %{"id" => id, "ordinal" => n, "status" => status}}])
  end

  defp while(false, change) do
    change.()
    items()
  end

  # The child's row reaches the shell while the service is down, so the service never
  # hears of it: only its start finds it.
  defp while(true, change) do
    :ok =
      HalC2.Prop.restart_service(SubagentWaits, fn ->
        change.()
        :ok = HalC2.Streams.flush_shell(@child)
        :ok = HalC2.Shell.sync()
      end)

    items()
  end

  # The tasks' items once the child's row reached the service and it applied it.
  defp items do
    :ok = HalC2.Streams.flush_shell(@child)
    :ok = HalC2.Shell.sync()
    :ok = SubagentWaits.sync()
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(@parent))

    for {_id, %{"type" => "subagent", "ordinal" => n} = item} <-
          StreamState.get(state, "turn-item"),
        into: %{},
        do: {n, item}
  end

  defp task(n), do: "node:subagent:task-#{n}"

  defp request(n), do: "runtime-request:codex:item-#{n}"

  defp commit(id, entities) do
    {:ok, _} =
      HalC2.Streams.commit(
        id,
        :thread,
        for({kind, key, entity} <- entities, do: {kind, key, %{"s" => entity}})
      )

    :ok
  end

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

    commit(@parent, [
      {"run", "parent-run", %{"id" => "parent-run", "ordinal" => 1, "status" => "running"}}
    ])

    delegate(1)

    commit(@child, [
      {"thread", @child,
       %{
         "id" => @child,
         "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => @parent}
       }}
    ])

    run(1, "running")
  end

  # The child's `n`th task, as its caller records it.
  defp delegate(n) do
    open = %{"status" => "running", "completedAt" => nil}
    item = "turn-item:subagent:#{task(n)}"

    commit(@parent, [
      {"subagent", task(n),
       Map.merge(open, %{
         "id" => task(n),
         "origin" => "app_owned",
         "runId" => "parent-run",
         "childThreadId" => @child,
         "title" => "Task",
         "completionWake" => "always",
         "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
       })},
      {"node", task(n), Map.put(open, "id", task(n))},
      {"turn-item", item,
       Map.merge(open, %{
         "id" => item,
         "type" => "subagent",
         "runId" => "parent-run",
         "nodeId" => task(n),
         "subagentId" => task(n),
         "origin" => "app_owned",
         "childThreadId" => @child,
         "ordinal" => n
       })}
    ])
  end
end
