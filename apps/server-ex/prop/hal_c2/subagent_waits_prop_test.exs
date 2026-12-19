defmodule HalC2.SubagentWaitsPropTest do
  @moduledoc """
  A state machine over one delegated task whose child asks the user things
  (`HalC2.Orchestration.SubagentWaits`, hal-c2#3039): the child's requests open, as
  approvals of several kinds or as questions (`user_input`), and close, also while the
  service is down; the service restarts; the task is cancelled. After each command the
  task's item in its parent is read back, and it says:

  - `"waiting"`, on `"question"` or `"approval"` as the child's latest pending request
    is a question or not, while the task has not ended;
  - `"running"` without `"waitingOn"` once nothing is pending, also when the last
    request closed while the service was down;
  - once the task ended, as it ended, waiting on nothing, whatever the child asks after.

  The child's run stays running throughout, with no provider behind it.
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
  @task "node:subagent:task"
  @item "turn-item:subagent:node:subagent:task"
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
  # request's number; ended: the task was cancelled.
  def initial_state, do: %{pending: [], next: 0, ended: false}

  def command(state) do
    pending = for {n, _kind} <- state.pending, do: n

    frequency(
      [
        {4, {:call, __MODULE__, :open, [state.next, oneof(@kinds), false]}},
        {1, {:call, __MODULE__, :open, [state.next, oneof(@kinds), true]}},
        {1, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :cancel, []}}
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

  def precondition(state, {:call, _, :cancel, []}), do: not state.ended
  def precondition(_state, _call), do: true

  def next_state(state, _res, {:call, _, :open, [n, kind, _]}),
    do: %{state | pending: state.pending ++ [{n, kind}], next: n + 1}

  def next_state(state, _res, {:call, _, :close, [n, _]}),
    do: %{state | pending: List.keydelete(state.pending, n, 0)}

  def next_state(state, _res, {:call, _, :cancel, []}), do: %{state | ended: true}
  def next_state(state, _res, _call), do: state

  # `item` is the task's item once the service caught up with the command.
  def postcondition(before, call, item) do
    state = next_state(before, item, call)

    cond do
      state.ended ->
        item["status"] == "cancelled" and not Map.has_key?(item, "waitingOn")

      state.pending == [] ->
        item["status"] == "running" and not Map.has_key?(item, "waitingOn")

      true ->
        {_n, kind} = List.last(state.pending)
        wait = if kind == "user_input", do: "question", else: "approval"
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
           "runId" => "child-run",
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
    item()
  end

  def cancel do
    {:ok, _} = HalC2.Orchestration.Delegation.cancel(@parent, @task)
    item()
  end

  defp while(false, change) do
    change.()
    item()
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

    item()
  end

  # The task's item once the child's row reached the service and it applied it.
  defp item do
    :ok = HalC2.Streams.flush_shell(@child)
    :ok = HalC2.Shell.sync()
    :ok = SubagentWaits.sync()
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(@parent))
    StreamState.get(state, "turn-item")[@item]
  end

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

    open = %{"status" => "running", "completedAt" => nil}

    commit(@parent, [
      {"run", "parent-run", %{"id" => "parent-run", "ordinal" => 1, "status" => "running"}},
      {"subagent", @task,
       Map.merge(open, %{
         "id" => @task,
         "origin" => "app_owned",
         "runId" => "parent-run",
         "childThreadId" => @child,
         "title" => "Task",
         "completionWake" => "always",
         "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
       })},
      {"node", @task, Map.put(open, "id", @task)},
      {"turn-item", @item,
       Map.merge(open, %{
         "id" => @item,
         "type" => "subagent",
         "runId" => "parent-run",
         "nodeId" => @task,
         "subagentId" => @task,
         "origin" => "app_owned",
         "childThreadId" => @child,
         "ordinal" => 0
       })}
    ])

    commit(@child, [
      {"thread", @child,
       %{
         "id" => @child,
         "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => @parent}
       }},
      {"run", "child-run", %{"id" => "child-run", "ordinal" => 1, "status" => "running"}}
    ])
  end
end
