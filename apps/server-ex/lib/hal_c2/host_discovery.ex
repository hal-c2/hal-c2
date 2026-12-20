defmodule HalC2.HostDiscovery do
  @moduledoc """
  What a server config finds on the host, kept between reads so that a client's
  config does not wait on it (upstream #14519, #28566): the installed editors
  (`HalC2.Editors.available/0`) and the SSH names (`HalC2.RemoteOpenTargets.targets/0`).

  Every read (`found/1`) answers with what was found before and runs the discoveries
  again together in the background, one run of each at a time. Only a read with no
  editors found yet waits for them, which are on this machine and have deadlines of
  their own; the SSH names wait on Tailscale and never hold a config up. A run whose
  result differs from what was kept tells the config's watchers
  (`HalC2.Settings.notify_discovered/0`), whose sockets send each a config built
  then, with the settings and keybindings as they are by then.

  Results are kept in a table this server owns and read without a call. Without the
  server (a test that did not start it) a read runs the discoveries itself, together.
  Each finished run's receipt is the telemetry event `[:hal_c2, :host_discovery, :found]`
  with `%{key: key, changed: boolean}`.
  """

  use GenServer
  require Logger

  @table __MODULE__
  # How long a read with no editors found waits for them; each lookup has its own
  # shorter deadline (`HalC2.Editors`).
  @wait_ms 15_000

  @doc """
  The discoveries: `{key, {module, function, args}, wait?}`, `wait?` when a read with
  nothing found waits for it. `config :hal_c2, host_discoveries:` replaces them in tests.
  """
  def discoveries do
    Application.get_env(:hal_c2, :host_discoveries, [
      {"availableEditors", {HalC2.Editors, :available, []}, true},
      {"remoteOpenTargets", {HalC2.RemoteOpenTargets, :targets, []}, false}
    ])
  end

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Each discovery's result by key. `:read` also runs them again in the background and
  first waits for those whose `wait?` holds and that found nothing yet; `:cached` only
  reads what was found. What was never found reads as `[]`.
  """
  @spec found(:read | :cached) :: %{String.t() => term}
  def found(mode \\ :read)

  def found(:cached), do: Map.new(discoveries(), fn {key, _, _} -> {key, cached(key, [])} end)

  def found(:read) do
    GenServer.call(__MODULE__, :read, @wait_ms)
    found(:cached)
  catch
    :exit, {:noproc, _} -> inline()
    # Timed out, or the server went down meanwhile: what was found.
    :exit, _ -> found(:cached)
  end

  @doc "Waits until no discovery runs; returns what was found."
  def settled do
    GenServer.call(__MODULE__, :settled, @wait_ms)
    found(:cached)
  end

  # Without the server: every discovery, together.
  defp inline do
    discoveries()
    |> Enum.map(fn {key, {m, f, a}, _} -> {key, Task.async(m, f, a)} end)
    |> Map.new(fn {key, task} -> {key, Task.await(task, :infinity)} end)
  end

  defp cached(key, default) do
    case :ets.lookup(@table, key) do
      [{^key, value}] -> value
      [] -> default
    end
  rescue
    ArgumentError -> default
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    # Linked, so the runs end with this process.
    {:ok, tasks} = Task.Supervisor.start_link()
    {:ok, %{tasks: tasks, running: %{}, waiting: [], settling: []}}
  end

  @impl true
  def handle_call(:read, from, state) do
    state = run(state)

    missing =
      for {key, _, true} <- discoveries(), cached(key, :none) == :none, do: key

    case missing do
      [] -> {:reply, :ok, state}
      keys -> {:noreply, %{state | waiting: [{from, keys} | state.waiting]}}
    end
  end

  def handle_call(:settled, _from, state) when state.running == %{}, do: {:reply, :ok, state}

  def handle_call(:settled, from, state),
    do: {:noreply, %{state | settling: [from | state.settling]}}

  @impl true
  def handle_info({ref, result}, state) when is_map_key(state.running, ref) do
    Process.demonitor(ref, [:flush])
    {key, running} = Map.pop!(state.running, ref)
    changed = cached(key, :none) != result
    :ets.insert(@table, {key, result})
    :telemetry.execute([:hal_c2, :host_discovery, :found], %{}, %{key: key, changed: changed})
    if changed, do: HalC2.Settings.notify_discovered()
    {:noreply, done(%{state | running: running}, key)}
  end

  # A run that crashed keeps what was found before; a read waiting on it reads that.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.running, ref) do
    {key, running} = Map.pop!(state.running, ref)
    Logger.warning("discovering #{key} on the host failed: #{inspect(reason)}")
    :telemetry.execute([:hal_c2, :host_discovery, :found], %{}, %{key: key, changed: false})
    {:noreply, done(%{state | running: running}, key)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Starts each discovery that is not running already.
  defp run(state) do
    busy = MapSet.new(Map.values(state.running))

    running =
      for {key, {m, f, a}, _} <- discoveries(),
          not MapSet.member?(busy, key),
          into: state.running do
        {Task.Supervisor.async_nolink(state.tasks, m, f, a).ref, key}
      end

    %{state | running: running}
  end

  # Answers the reads that waited for `key` alone, then the settled calls once idle.
  defp done(state, key) do
    waiting =
      Enum.flat_map(state.waiting, fn {from, keys} ->
        case List.delete(keys, key) do
          [] ->
            GenServer.reply(from, :ok)
            []

          keys ->
            [{from, keys}]
        end
      end)

    settle(%{state | waiting: waiting})
  end

  defp settle(%{running: running} = state) when running != %{}, do: state

  defp settle(state) do
    Enum.each(state.settling, &GenServer.reply(&1, :ok))
    %{state | settling: []}
  end
end
