defmodule HalC2.UsageLimitSources do
  @moduledoc """
  Quota from places this MC cannot run turns on, reported by plugins of the
  `HalC2.Plugins.UsageLimitSource` kind (a CLIProxyAPI hub's pooled accounts,
  say). Core knows nothing about any one plugin's sources: it pools every
  running plugin's snapshots and routes a reset credit redemption to the
  plugin that reported the account.

  Every plugin's sources are read at boot, when the plugin list changes (a
  plugin turns on or off), when a plugin says its sources changed
  (`HalC2.Plugins.Host.usage_limit_sources_changed/1`), on an untargeted
  `server.refreshProviders`, and every `providerHealthRefreshInterval` while
  a client watches this MC's config. Clients get the snapshots
  (`UsageLimitSourceSnapshot[]`) after the config snapshot and whenever they
  change, as `{:hal_c2_usage_limit_sources, mc, sources}` through
  `HalC2.Settings` watchers. A source that cannot be read keeps its row with
  `error` set (the plugin shapes it). Nothing is persisted.

  Reads and redemptions run one at a time in this process, so a slow read
  started before a change never publishes after the change's own read. The
  published set, and which plugin owns each source, live in ETS, so
  `current/0` never waits on a plugin.
  """

  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The published snapshots."
  def current do
    case :ets.lookup(__MODULE__, :sources) do
      [{_, sources}] -> sources
      [] -> []
    end
  rescue
    ArgumentError -> []
  end

  @doc "Reads every plugin's sources now."
  def refresh do
    GenServer.call(__MODULE__, :refresh, 120_000)
  catch
    :exit, {:noproc, _} -> :ok
  end

  @doc "Reads every plugin's sources soon, such as after a plugin changed them."
  def refresh_async do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, :refresh)
    :ok
  end

  @doc "`provider.consumeResetCredit` for an account a plugin reported."
  def consume_reset_credit(%{"sourceId" => _, "accountId" => _, "creditId" => _} = input),
    do: GenServer.call(__MODULE__, {:consume, input}, 120_000)

  def consume_reset_credit(_), do: source_error("The reset credit request is incomplete.")

  # The plugin that owns each published source, for redemption routing.
  defp owners do
    case :ets.lookup(__MODULE__, :owners) do
      [{_, owners}] -> owners
      [] -> %{}
    end
  rescue
    ArgumentError -> %{}
  end

  # --- server --------------------------------------------------------------------

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    :ets.insert(__MODULE__, {:sources, []})
    :ets.insert(__MODULE__, {:owners, %{}})
    {:ok, %{running: nil}, {:continue, :refresh}}
  end

  @impl true
  def handle_continue(:refresh, state) do
    # A plugin turning on or off changes whose sources these are.
    if Process.whereis(HalC2.Plugins), do: HalC2.Plugins.subscribe(self())
    read_all()
    schedule()
    {:noreply, state}
  end

  @impl true
  def handle_call(:refresh, _from, state) do
    read_all()
    {:reply, :ok, state}
  end

  def handle_call({:consume, input}, _from, state) do
    %{"sourceId" => id, "accountId" => account, "creditId" => credit} = input

    reply =
      case owners() do
        %{^id => plugin} ->
          case HalC2.Plugins.consume_usage_limit_reset_credit(plugin, id, account, credit) do
            {:ok, result} ->
              read_all()
              {:ok, result}

            {:error, detail} ->
              source_error(detail)
          end

        _ ->
          source_error("The usage limit source is missing or disabled.")
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_cast(:refresh, state) do
    drain_refreshes()
    read_all()
    {:noreply, state}
  end

  @impl true
  def handle_info(:tick, state) do
    if HalC2.ProviderUsageLimits.wanted?() and HalC2.ProviderUsageLimits.interval() != :off,
      do: read_all()

    schedule()
    {:noreply, state}
  end

  # The list is pushed on every settings change; only a change in which
  # usage-limit-source plugins run is worth reading sources again for.
  def handle_info({:hal_c2_plugins, _mc, list}, state) do
    running =
      MapSet.new(
        for %{"id" => id, "status" => "running", "kinds" => kinds} <- list,
            "usageLimitSource" in kinds,
            do: id
      )

    if running == state.running do
      {:noreply, state}
    else
      read_all()
      {:noreply, %{state | running: running}}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp schedule do
    ms = with :off <- HalC2.ProviderUsageLimits.interval(), do: 60_000
    Process.send_after(self(), :tick, ms)
  end

  # Changes arrive in bursts; one read after them covers them all.
  defp drain_refreshes do
    receive do
      {:"$gen_cast", :refresh} -> drain_refreshes()
    after
      0 -> :ok
    end
  end

  defp read_all do
    reported = HalC2.Plugins.usage_limit_sources()

    publish(
      Enum.map(reported, &elem(&1, 1)),
      Map.new(reported, fn {plugin, snapshot} -> {snapshot["id"], plugin} end)
    )
  end

  defp publish(sources, owners) do
    if sources != current() or owners != owners() do
      :ets.insert(__MODULE__, {:sources, sources})
      :ets.insert(__MODULE__, {:owners, owners})
      HalC2.Settings.notify_usage_limit_sources(sources)
    end
  end

  defp source_error(detail),
    do: {:error, %{"_tag" => "UsageLimitSourceError", "detail" => detail, "message" => detail}}
end
