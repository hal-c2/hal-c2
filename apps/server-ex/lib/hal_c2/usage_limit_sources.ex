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

  @marker "••••••"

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
    wait = Application.get_env(:hal_c2, :limits_refresh_wait_ms, 120_000)
    GenServer.call(__MODULE__, :refresh, wait)
  catch
    :exit, _ -> :ok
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

  @doc """
  When the usage limit that stopped a turn of `driver`'s `instance` on `model` lifts,
  for an instance that sends its turns to a plugin's source (a hub pooling accounts):
  asks the plugins now, in the caller. Nil for an instance on its provider's own
  endpoint, and when no plugin knows.
  """
  @spec limit_reset(String.t(), String.t(), String.t() | nil) :: String.t() | nil
  def limit_reset(driver, instance, model) do
    if endpoint = endpoint(driver, instance),
      do:
        HalC2.Plugins.usage_limit_reset(%{
          "driver" => driver,
          "endpoint" => endpoint,
          "model" => model
        })
  end

  defp endpoint("claudeAgent", instance),
    do: HalC2.Claude.Provider.env_value(instance, "ANTHROPIC_BASE_URL")

  defp endpoint("codex", instance), do: HalC2.Codex.Provider.custom_base_url(instance)
  defp endpoint(_driver, _instance), do: nil

  @doc """
  Moves a plain management key left in the legacy core `usageLimitSources`
  (written by hand, or by a build before keys were sealed) into the secret
  store the cliproxyapi plugin's adoption reads, leaving the marker in the
  document instead, so no settings read or push carries the key to a client.
  The same sealing covers the plugin's `legacyHubs` landing place, so the
  bundled migration that moves the core key there can never write a plain
  key into that non-secret setting either. Sealed keys are never removed
  here: dropping the legacy key is the migration's move into the plugin,
  and adoption still needs the file. This goes away with the legacy key.

  Returns the settings to store, whether a key changed (which the stored
  document alone cannot show), and the pending secret-file changes sealing
  calls for, as `HalC2.ProviderSecrets.seal/2` does: sealing itself writes
  no key.
  """
  def seal_keys(next, _current) do
    {next, changed, pending} = seal_at(next, ["usageLimitSources"])

    {next, legacy_changed, legacy_pending} =
      seal_at(next, ["plugins", "cliproxyapi", "settings", "legacyHubs"])

    {next, changed or legacy_changed, Map.merge(pending, legacy_pending)}
  end

  defp seal_at(settings, path) do
    case fetch_path(settings, path) do
      %{} = sources ->
        {sealed, {changed, pending}} =
          Enum.map_reduce(sources, {false, %{}}, fn
            {id, %{"managementKey" => key} = source}, {_changed, pending}
            when is_binary(key) and key != "" and key != @marker ->
              {{id, Map.put(source, "managementKey", @marker)},
               {true, Map.put(pending, key_path(id), key)}}

            entry, acc ->
              {entry, acc}
          end)

        if changed,
          do: {put_in(settings, path, Map.new(sealed)), true, pending},
          else: {settings, false, pending}

      _ ->
        {settings, false, %{}}
    end
  end

  defp fetch_path(value, []), do: value
  defp fetch_path(%{} = map, [key | rest]), do: fetch_path(map[key], rest)
  defp fetch_path(_other, _path), do: nil

  defp key_path(id),
    do:
      Path.join([
        HalC2.Paths.data_dir(),
        "secrets",
        "usage-limit-source-#{Base.url_encode64(id, padding: false)}.bin"
      ])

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
              # A redemption that failed on the way back (an answer that is
              # not JSON) may still have been applied upstream.
              read_all()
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
