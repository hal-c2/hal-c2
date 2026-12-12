defmodule HalC2.Heir do
  @moduledoc """
  Holds a service's ETS tables while the service starts again, so readers never find
  them gone and what the service kept in them (subscribers, single-use records)
  survives its crash. `supervise/3` runs the heir before the service under a
  `rest_for_one` supervisor; the service creates its tables with `{:heir, pid, nil}`
  (`option/1`) and takes them back in `init` with `claim/2`.

  That heir goes when the service's own supervisor restarts (the service over its
  restart limit, or the heir exiting). A service whose tables must outlive that too
  also names this module's root heir, `HalC2.Heir` under the application's supervisor,
  first in a list: `option/1` and `claim/2` take the first heir running, and a table
  claimed moves to it. The root heir runs nothing that can fail, so only a stop of the
  MC (or a kill) ends it.
  """

  use GenServer

  @doc "The root heir, `HalC2.Heir`."
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The child spec of a supervisor running the heir `name`, then the processes `before`
  the server needs, and then `server`, under `server`'s id: stopping or restarting that
  id takes them all.
  """
  def supervise(name, server, supervisor, before \\ []) do
    %{
      id: server.id,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [
           [%{id: name, start: {GenServer, :start_link, [__MODULE__, nil, [name: name]]}}] ++
             before ++ [server],
           [strategy: :rest_for_one, name: supervisor]
         ]}
    }
  end

  @doc """
  The table option naming the heir `name` (the first running of a list of names), or
  none when it is not running.
  """
  def option(names) when is_list(names) do
    Enum.find_value(names, [], fn name ->
      if pid = Process.whereis(name), do: [{:heir, pid, nil}]
    end)
  end

  def option(name), do: option([name])

  @doc """
  Gives the caller every one of `tables` the heir `name` (or any of a list of names)
  holds, and returns those. Tables claimed from a list name its first running heir
  again, so one an inner heir held moves to the root heir.
  """
  def claim(names, tables) when is_list(names) do
    held = names |> Enum.flat_map(&claim(&1, tables)) |> Enum.uniq()

    heir =
      case option(names) do
        [heir] -> heir
        [] -> {:heir, :none}
      end

    for table <- held, do: :ets.setopts(table, heir)
    held
  end

  def claim(name, tables) do
    if Process.whereis(name), do: GenServer.call(name, {:claim, tables}), else: []
  end

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_call({:claim, tables}, {pid, _}, state) do
    held =
      for name <- tables,
          :ets.whereis(name) != :undefined,
          :ets.info(name, :owner) == self() do
        :ets.give_away(name, pid, nil)
        name
      end

    {:reply, held, state}
  end

  @impl true
  def handle_info({:"ETS-TRANSFER", _table, _from, _data}, state), do: {:noreply, state}
end
