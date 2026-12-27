defmodule HalC2.Orchestration.OwedResults do
  @moduledoc """
  Gives a caller the results and notices it could not take once it can, with no turn of
  its own having to end first (hal-c2#3759): it was archived, or its provider was turned
  off, for its project or this MC, or the provider's plugin was gone. Each asks
  `HalC2.Orchestration.Delegation.flush_pending/1`, which keeps what the caller still
  refuses.

  The callers are the threads here whose sidebar row says they are owed one
  (`owedResults`), so no other thread is opened. One is asked for when its row comes to
  say so, when it changes provider or project, when its goal is left waiting (`goalWaits`),
  and all are on each change of the settings or the providers.

  Nothing is asked for on start: Recovery does that. It starts turns, an automatic
  action, so an MC without those (`HAL_C2_MC_NO_AUTO_ACTIONS`) asks for nothing.
  `sync/0` returns once every caller a change seen so far concerns is asked for.
  """

  use GenServer

  alias HalC2.Orchestration.Delegation

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Returns once the callers each change delivered before the call concerns are asked for."
  def sync, do: GenServer.call(__MODULE__, :sync, :infinity)

  # `callers` holds each caller owed something that may take it, with what decides whether
  # its provider is on.
  @impl true
  def init(_opts) do
    :ok = HalC2.Shell.subscribe(self())
    HalC2.Settings.watch(self())

    rows = HalC2.Shell.query(mc: :local, kind: "thread", present: "owedResults")
    {:ok, for({{_mc, id}, {"thread", row}} <- rows, owed?(row), into: %{}, do: {id, on(row)})}
  end

  @impl true
  def handle_call(:sync, _from, callers), do: {:reply, :ok, callers}

  @impl true
  def handle_info({:hal_c2_shell, {:rows, mc, rows}}, callers) when mc == node(),
    do: {:noreply, Enum.reduce(rows, callers, &row/2)}

  def handle_info({:hal_c2_settings, mc, _settings}, callers) when mc == node(),
    do: {:noreply, flush_all(callers)}

  def handle_info({:hal_c2_providers_changed, mc}, callers) when mc == node(),
    do: {:noreply, flush_all(callers)}

  def handle_info(_other, callers), do: {:noreply, callers}

  defp row({id, {"thread", row}}, callers) do
    cond do
      not owed?(row) ->
        Map.delete(callers, id)

      callers[id] == on(row) ->
        callers

      true ->
        flush(id)
        Map.put(callers, id, on(row))
    end
  end

  defp row({id, _gone}, callers), do: Map.delete(callers, id)

  defp owed?(row) do
    row["owedResults"] == true and
      Enum.all?(~w(archivedAt deletedAt moving movedTo), &(row[&1] == nil))
  end

  defp on(row) do
    {row["projectId"], get_in(row, ["modelSelection", "instanceId"]) || row["providerInstanceId"],
     row["goalWaits"] == true}
  end

  defp flush_all(callers) do
    for {id, _on} <- callers, do: flush(id)
    callers
  end

  # On its own, as it may start the caller's turn: a start that takes long, or a caller
  # whose stream cannot be read, keeps no other from its results.
  defp flush(id) do
    if Application.get_env(:hal_c2, :auto_actions, true),
      do: HalC2.Streams.Tasks.start(fn -> Delegation.flush_pending(id) end)
  end
end
