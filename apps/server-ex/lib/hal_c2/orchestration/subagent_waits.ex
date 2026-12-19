defmodule HalC2.Orchestration.SubagentWaits do
  @moduledoc """
  Shows on a delegated task's item in its parent (`turn-item:subagent:<task>`) when its
  child waits on the user: status `"waiting"` and `"waitingOn"`, `"approval"` or
  `"question"` (a `user_input` request), so a client reads it from the parent alone
  (hal-c2#3039). Once nothing is pending the item is `"running"` again, without
  `"waitingOn"`; an ended task is left as it is, and settling it drops the field.

  The child's sidebar row carries its latest pending request, so the service follows
  the local shell rows, and on start reads them all again, so a restart misses nothing.
  Only app-owned tasks are covered: a provider's own subagent asks in its parent's
  thread, and its request is not told apart from the parent's. `sync/0` returns once
  every row seen so far is applied.
  """

  use GenServer

  require Logger

  alias HalC2.Orchestration
  alias HalC2.StreamState

  @terminal ~w(completed failed interrupted cancelled)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Returns once every shell row delivered before the call is applied."
  def sync, do: GenServer.call(__MODULE__, :sync, :infinity)

  @doc "What a thread's sidebar row says it waits on: nil, `\"approval\"` or `\"question\"`."
  def waiting_on(%{"pendingRuntimeRequest" => %{"kind" => "user_input"}}), do: "question"
  def waiting_on(%{"pendingRuntimeRequest" => %{}}), do: "approval"
  def waiting_on(_row), do: nil

  @impl true
  def init(_opts) do
    :ok = HalC2.Shell.subscribe(self())

    # Rows delivered to an earlier run of the service may never have been applied, so a
    # child still working is checked again too: its item may still read "waiting".
    rows =
      for {{_mc, id}, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
          subagent_parent(row) != nil,
          row["activeRunId"] != nil or waiting_on(row) != nil,
          do: {id, {"thread", row}}

    {:ok, apply_rows(Map.new(rows, fn {id, _} -> {id, :unknown} end), rows)}
  end

  @impl true
  def handle_call(:sync, _from, seen), do: {:reply, :ok, seen}

  @impl true
  def handle_info({:hal_c2_shell, {:rows, mc, rows}}, seen) when mc == node(),
    do: {:noreply, apply_rows(seen, rows)}

  def handle_info(_other, seen), do: {:noreply, seen}

  # `seen` holds each waiting child's wait, by child id (`:unknown` until first shown).
  defp apply_rows(seen, rows), do: Enum.reduce(rows, seen, &apply_row/2)

  defp apply_row({child_id, {"thread", row}}, seen) do
    parent_id = subagent_parent(row)
    wait = if row["deletedAt"] == nil, do: waiting_on(row)

    cond do
      parent_id == nil or Map.get(seen, child_id) == wait ->
        seen

      true ->
        show(parent_id, child_id, wait)
        if wait, do: Map.put(seen, child_id, wait), else: Map.delete(seen, child_id)
    end
  end

  defp apply_row({child_id, _gone}, seen), do: Map.delete(seen, child_id)

  defp subagent_parent(%{
         "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => parent}
       })
       when is_binary(parent),
       do: parent

  defp subagent_parent(_row), do: nil

  defp show(parent_id, child_id, wait) do
    HalC2.Streams.transact(parent_id, :thread, fn state ->
      task =
        Enum.find(
          StreamState.list(state, "subagent"),
          &(&1["origin"] == "app_owned" and &1["childThreadId"] == child_id)
        )

      change =
        task && task["status"] not in @terminal &&
          Orchestration.upsert(
            state,
            "turn-item",
            "turn-item:subagent:#{task["id"]}",
            &mark(&1, wait)
          )

      {List.wrap(change || []), :ok}
    end)
  rescue
    error ->
      Logger.warning("subagent wait not shown in #{parent_id}: #{Exception.message(error)}")
  end

  defp mark(nil, _wait), do: nil
  defp mark(%{"status" => status}, _wait) when status in @terminal, do: nil

  defp mark(%{"status" => "waiting"} = item, nil),
    do: item |> Map.delete("waitingOn") |> Map.put("status", "running")

  defp mark(item, nil), do: Map.delete(item, "waitingOn")
  defp mark(item, wait), do: Map.merge(item, %{"status" => "waiting", "waitingOn" => wait})
end
