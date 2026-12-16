defmodule HalC2.Plugins.Run do
  @moduledoc """
  The supervisor a running plugin's processes start under (`HalC2.Plugins`), marked
  with the plugin's id so the host can tell which plugin a process belongs to
  (`plugin_of/0`): `HalC2.Plugins.Host` checks a call's permissions against that
  plugin, not the id the call names.

  It is no isolation (plugin Elixir shares the MC's VM); it keeps one plugin's honest
  bug from acting with another plugin's grants.
  """

  use Supervisor

  @key :"$hal_c2_plugin"

  def start_link(id, children, opts), do: Supervisor.start_link(__MODULE__, {id, children, opts})

  @impl true
  def init({id, children, opts}) do
    Process.put(@key, id)
    Supervisor.init(children, opts)
  end

  @doc """
  The id of the plugin the calling process runs for, or nil for the MC's own: the
  mark of the nearest of its `$ancestors` that has one, so anything started under a
  plugin's run, Tasks included, is the plugin's. A provider's thread processes run
  the MC's code under the run (`Sessions`), marked the MC's. A process spawned bare,
  or under the MC's own supervisors, is the MC's.
  """
  def plugin_of do
    case Enum.find_value(Process.get(:"$ancestors", []), &mark/1) do
      id when is_binary(id) -> id
      _ -> nil
    end
  end

  @doc """
  The process under a provider plugin's `Sessions` that `pid` runs in: `pid` itself
  when `Sessions` started it, else its ancestor `Sessions` started. Nil for a process
  outside every plugin's `Sessions`. Force stop kills a plugin runtime from there.
  """
  def session_root(pid) when is_pid(pid) do
    with {:dictionary, dict} <- Process.info(pid, :dictionary),
         ancestors = List.wrap(dict[:"$ancestors"]),
         index when is_integer(index) <- Enum.find_index(ancestors, &(mark(&1) == :mc)) do
      if index == 0, do: pid, else: Enum.at(ancestors, index - 1)
    else
      _ -> nil
    end
  end

  # Registered names are the MC's own supervisors: a run is never named.
  defp mark(pid) when is_pid(pid) and node(pid) == node() do
    case :erlang.process_info(pid, {:dictionary, @key}) do
      {{:dictionary, @key}, :undefined} -> nil
      {{:dictionary, @key}, mark} -> mark
      # An ancestor that has exited, as a Task's parent may have.
      :undefined -> nil
    end
  end

  defp mark(_name), do: nil

  defmodule Stopping do
    @moduledoc """
    A provider plugin's last process to start, so the first its run stops, however the
    run ends: turned off (`HalC2.Plugins`' `stop/2`), or given up after crashing more
    than it may. Going, it marks the turns its run's processes drive
    (`HalC2.Orchestration.TurnWatch.stopping/2`) before they go, so each fails saying
    `failure` instead of reading as running for good. Nothing else would mark them in
    time: the host hears that a run gave up only once its processes are gone.
    """

    use GenServer

    def start_link(failure), do: GenServer.start_link(__MODULE__, failure)

    @impl true
    def init(failure) do
      Process.flag(:trap_exit, true)
      {:ok, {hd(Process.get(:"$ancestors")), failure}}
    end

    @impl true
    def terminate(_reason, {run, failure}),
      do: HalC2.Orchestration.TurnWatch.stopping(run, failure)
  end

  defmodule Sessions do
    @moduledoc """
    A provider plugin's thread processes (`HalC2.Plugins.sessions/1`): the MC's
    provider runtimes, under the plugin's run but acting as the MC, not the plugin.
    """

    use DynamicSupervisor

    def start_link(_), do: DynamicSupervisor.start_link(__MODULE__, nil)

    @impl true
    def init(nil) do
      Process.put(:"$hal_c2_plugin", :mc)
      DynamicSupervisor.init(strategy: :one_for_one)
    end
  end
end
