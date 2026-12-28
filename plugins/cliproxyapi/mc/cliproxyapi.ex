defmodule HalC2Plugins.CliProxyApi do
  @moduledoc """
  CLIProxyAPI on this MC: runs `cli-proxy-api` (or connects to one already running),
  keeps standalone provider instances pointed at it or attaches ephemeral routes to
  local providers, and drains what its page shows into topics.

  The plugin is a supervisor of four processes: an Agent holding the settings saved
  last, an Agent holding the proxy as a usage limit source (`own_source/1`), `Proxy`
  (the Port) and this server, which a crash restarts with those settings.
  This server reads the proxy's management API on one timer (`@drain_ms`): the usage
  queue (summed by `Usage` and sanitized into `Requests`), in-flight requests, OAuth
  providers, routing strategy, new log lines, accounts, a waiting sign-in and,
  occasionally, the latest release. The models the proxy serves (`models/2`) it reads
  when the proxy starts answering, when its accounts or upstream keys change, when the
  user refreshes and once an hour, and hands them to the host for the pickers of the
  Claude and Codex instances that go through the proxy (`Models`). It publishes a topic
  only when what it holds changed, so the page subscribes and never polls.

  A management key the proxy refuses blocks every call until the settings change or
  the user asks to retry: the proxy bans an address after five refusals.

  Everything it keeps is in the plugin's data folder: the management secret and the
  client key agents use (`0600`), the config it starts the proxy with, the port it
  picked, the accounts (`auths/`), the downloaded releases and the one the user chose
  to run (`Release`), the usage, which it
  reports to HAL-C2's usage page as a usage source (`usage_sources/1`), its ledger of
  instances, and its hubs (`hubs.json` and their keys). The proxy's own accounts and
  the hubs' pooled ones it reports to Limits as usage limit sources (`UsageLimits`).

  Each MC on a machine runs a proxy of its own, so the port is the MC's: without one
  in the settings, the plugin picks a free one on 127.0.0.1 once and keeps it in
  `port`, and picks again when another program has taken it since. A port the user
  set that is taken is theirs to change: the proxy is not started again on it.

  `config :hal_c2, :cliproxyapi, drain_ms: ms` sets the timer, as the tests do.
  """

  use GenServer
  @behaviour HalC2.Plugins.Kind
  @behaviour HalC2.Plugins.Extension.Own
  @behaviour HalC2.Plugins.UsageLimitSource.Own
  @behaviour HalC2.Plugins.UsageSource.Own

  alias HalC2.Plugins.Host

  alias HalC2Plugins.CliProxyApi.{
    Api,
    Config,
    Hubs,
    Instances,
    Models,
    OAuth,
    Proxy,
    Release,
    Requests,
    Usage,
    UsageLimits
  }

  @id "cliproxyapi"
  @drain_ms 15_000
  @latest_ms 6 * 60 * 60 * 1000
  @models_ms 60 * 60 * 1000
  @usage_days 7
  @log_lines 100
  @queue_batch 500
  @key_providers ~w(claude codex gemini vertex xai meta interactions openai-compatibility)
  @key_provider_labels %{
    "claude" => "Claude",
    "codex" => "Codex",
    "gemini" => "Gemini",
    "vertex" => "Vertex",
    "xai" => "xAI",
    "meta" => "Meta / Muse",
    "interactions" => "Interactions",
    "openai-compatibility" => "OpenAI-compatible"
  }
  @routing_strategies ~w(round-robin weighted-round-robin fill-first)
  @config_sections ~w(routing requests observability oauth upstream)

  @settings Module.concat(__MODULE__, Settings)
  @own Module.concat(__MODULE__, OwnSource)

  @impl HalC2.Plugins.Kind
  def start_link(settings) do
    Supervisor.start_link(
      [
        %{id: @settings, start: {Agent, :start_link, [fn -> settings end, [name: @settings]]}},
        %{id: @own, start: {Agent, :start_link, [fn -> nil end, [name: @own]]}},
        Proxy,
        %{id: __MODULE__, start: {GenServer, :start_link, [__MODULE__, nil, [name: __MODULE__]]}}
      ],
      strategy: :rest_for_one
    )
  end

  # The host calls this from its own server: hand the settings over and return. The
  # Agent keeps them for this server started again after a crash.
  @impl HalC2.Plugins.Kind
  def settings_changed(_pid, settings, _old) do
    Agent.update(@settings, fn _ -> settings end)
    GenServer.cast(__MODULE__, {:settings, settings})
  end

  @impl HalC2.Plugins.Kind
  def validate_settings(settings) do
    port = settings["port"]
    url = String.trim(settings["url"] || "")

    cond do
      settings["mode"] not in [nil, "run", "connect"] ->
        {:error, "Proxy is Run or Connect."}

      port != nil and not (is_integer(port) and port in 1..65_535) ->
        {:error, "Port is a whole number from 1 to 65535."}

      settings["mode"] == "connect" and not address?(url) ->
        {:error, "Connect needs the proxy's address, such as http://127.0.0.1:8317."}

      # The plugin and Codex append their paths to it, which would land in a query.
      settings["mode"] == "connect" and suffixed?(url) ->
        {:error, "Connect takes the proxy's address without a query (?) or fragment (#)."}

      # The management key crosses the wire with every call.
      settings["mode"] == "connect" and not (https?(url) or loopback?(url)) ->
        {:error,
         "Connect over http only to a proxy on this machine (127.0.0.1, localhost); use https for one elsewhere."}

      settings["mode"] == "connect" and String.trim(settings["managementKey"] || "") == "" ->
        {:error, "Connect needs the proxy's management key."}

      not is_boolean(Map.get(settings, "takeOverLocalProviders", false)) ->
        {:error, "Route local providers is true or false."}

      not valid_takeover_providers?(Map.get(settings, "takeOverProviders", Instances.providers())) ->
        {:error,
         "Local providers to route is a list containing claude, codex, gemini, opencode, pi, kimi or qwen."}

      true ->
        :ok
    end
  end

  # The user refreshed the providers' models: the proxy may serve others by now.
  @impl HalC2.Plugins.Extension.Own
  def handle_event(%{"type" => "provider.models"}, _context),
    do: GenServer.cast(__MODULE__, :refresh_models)

  def handle_event(_event, _context), do: :ok

  @impl HalC2.Plugins.Extension.Own
  def call("setTakeOver", input, _context) do
    input = if is_map(input), do: input, else: %{}

    case takeover_patch(input) do
      {:ok, patch} ->
        # Save settings from the caller process, outside this GenServer, so a
        # concurrent plugin stop/reload from HalC2.Plugins cannot ABBA-deadlock.
        case HalC2.Plugins.handle("saveSettings", %{"id" => @id, "settings" => patch}, :all) do
          {:ok, _entry} ->
            GenServer.call(__MODULE__, {:apply_takeover, patch}, 30_000)

          {:error, error} ->
            {:error, host_error_message(error)}
        end

      {:error, message} ->
        {:error, message}
    end
  end

  def call(method, input, _context),
    do:
      GenServer.call(__MODULE__, {:call, method, if(is_map(input), do: input, else: %{})}, 30_000)

  # The proxy's accounts and the hubs' pooled ones, read each time: the
  # aggregator calls this in its process, not through this server (which may be
  # busy draining), and may ask before this server first ran, so legacy hubs are
  # adopted here too.
  @impl HalC2.Plugins.UsageLimitSource.Own
  def usage_limit_sources(settings) do
    dir = Host.data_dir(@id)
    Hubs.migrate_legacy(dir, settings)
    {:ok, UsageLimits.sources(dir, own())}
  end

  # What the proxy's accounts used, for HAL-C2's usage page, read from the plugin's
  # own files in the scan's process, each account by the name the page gives it
  # (`usage-labels.json`, written as the accounts are read). Kept out of the page's
  # totals: the agents that route through the proxy already count those turns from
  # their transcripts, and a request does not say which client sent it.
  @impl HalC2.Plugins.UsageSource.Own
  def usage_sources(_settings) do
    dir = Host.data_dir(@id)
    usage = Usage.load(read_json(dir, "usage.json", []))
    labels = Usage.load_labels(read_json(dir, "usage-labels.json", %{}))

    {:ok,
     [
       %{
         "id" => dir,
         "label" => "CLIProxyAPI",
         "countsInTotals" => false,
         "records" => Usage.records(usage, labels)
       }
     ]}
  end

  @impl HalC2.Plugins.UsageLimitSource.Own
  def consume_reset_credit(source_id, account_id, credit_id, settings) do
    dir = Host.data_dir(@id)
    Hubs.migrate_legacy(dir, settings)
    UsageLimits.consume_source(dir, source_id, account_id, credit_id, own())
  end

  @impl HalC2.Plugins.UsageLimitSource.Own
  def limit_reset(request, settings) do
    dir = Host.data_dir(@id)
    Hubs.migrate_legacy(dir, settings)
    {:ok, UsageLimits.limit_reset(dir, request, own())}
  end

  defp own do
    Agent.get(@own, & &1)
  catch
    :exit, _ -> nil
  end

  @impl GenServer
  def init(nil) do
    Process.flag(:trap_exit, true)
    dir = Host.data_dir(@id)
    # Hubs configured in core settings before they moved here, adopted once.
    # Until they are, a key no hub names may be one of theirs.
    if Hubs.migrate_legacy(dir, Agent.get(@settings, & &1)) == :ok, do: Hubs.forget_unnamed(dir)

    state = %{
      settings: Agent.get(@settings, & &1),
      dir: dir,
      management: secret(dir, "management.key", ""),
      client: secret(dir, "client.key", "hal-c2-"),
      ledger: read_json(dir, "providers.json", %{}),
      hubs: Hubs.list(dir),
      # The port when the settings name none (`auto_port/1`), and whether it was picked
      # again since the proxy last answered: a second taken port is not chased.
      auto_port: auto_port(dir),
      repicked: false,
      usage: Usage.load(read_json(dir, "usage.json", [])),
      # The accounts' names in usage (`Usage.labels/3`), kept for accounts since removed.
      usage_labels: Usage.load_labels(read_json(dir, "usage-labels.json", %{})),
      # Why the proxy gives no usage, when it refuses its usage queue.
      usage_note: nil,
      spec: nil,
      proxy: %{"state" => "stopped", "pid" => nil, "restarts" => 0, "lines" => []},
      binary: nil,
      source: nil,
      # The release Run downloads and runs, `Release.current/1`.
      release: Release.current(dir),
      download: nil,
      failure: nil,
      # A release the user asked for on the page, downloading or failed, while the
      # proxy keeps running the one it ran: `%{"version", "state", "message"}`, and the
      # download's task ref.
      update: nil,
      update_ref: nil,
      answering: false,
      unreachable: nil,
      # Connect: whether the proxy holds the plugin's client key yet (`allow_client/1`).
      allowed: false,
      # Connect: why its saved settings are not used (`validate_settings/1`).
      invalid: nil,
      blocked: nil,
      error: nil,
      # Per instance name, why the host refused it: to put it, the user has an
      # instance under its id; under Connect settings that do not validate, to
      # take it out. Tried again on the next sync.
      taken: %{},
      # Why the host could not list the plugin's instances, so none is known to be there.
      unlisted: nil,
      latest: nil,
      latest_at: nil,
      # The ids of the models the proxy serves, when they were read, what they were read
      # from (`models_from/1`) and how many more reads are due.
      models: [],
      models_at: nil,
      models_from: nil,
      models_due: 0,
      accounts: [],
      sign_in: nil,
      callback: nil,
      oauth_providers: [],
      keys: [],
      requests: [],
      in_flight: 0,
      routing_strategy: nil,
      routes: %{},
      logs: [],
      cursor: nil,
      published: %{},
      published_proxy: nil,
      # What `@own` holds for Limits; unknown after a crash, so the first publish sets it.
      own_source: :unset,
      timer: nil,
      # The drain the timer is for: one cancelled after it fired is dropped.
      drain: nil
    }

    HalC2.Settings.watch(self())
    send(self(), :apply)
    {:ok, state}
  end

  # Applied at once, so the page's next call sees the new settings. A sign-in started on
  # another proxy, or with another key, is that proxy's.
  @impl GenServer
  def handle_cast({:settings, settings}, state) do
    changed = %{state | settings: settings}
    conn_changed = conn(changed) != conn(state)
    state = if conn_changed, do: snapshot_config(state), else: state
    next = %{state | settings: settings, blocked: nil, failure: nil, repicked: false}

    next =
      if conn_changed,
        do: %{stop_callback(next) | sign_in: nil, answering: false},
        else: next

    # A cursor and its lines are the proxy's at that address; another address starts
    # its log over, where an unrelated edit leaves them alone. Its models go with it.
    next =
      if base(next) == base(state),
        do: next,
        else: %{next | cursor: nil, logs: [], models: []}

    {:noreply, apply_now(next)}
  end

  def handle_cast(:refresh_models, state) do
    state = %{state | models_due: 2}

    state =
      if state.answering and state.blocked == nil and state.invalid == nil,
        do: models(state, true),
        else: state

    {:noreply, publish(state)}
  end

  @impl GenServer
  def handle_call({:apply_takeover, patch}, _from, state) do
    state = sync(%{state | settings: Map.merge(state.settings, patch)})
    {:reply, {:ok, view(state)}, publish(state)}
  end

  def handle_call({:call, method, input}, _from, state) do
    case handle(method, input, state) do
      {:ok, reply, state} -> {:reply, {:ok, reply}, publish(state)}
      {:error, message, state} -> {:reply, {:error, message}, publish(state)}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    stop_callback(state)

    if mode(state) == "run" do
      try do
        snapshot_config(state)
      rescue
        _ -> :ok
      end
    end

    :ok
  end

  @impl GenServer
  def handle_info(:apply, state), do: {:noreply, apply_now(state)}

  def handle_info({:drain, token}, %{drain: token} = state),
    do: {:noreply, %{state | timer: nil, drain: nil} |> drain() |> schedule() |> publish()}

  def handle_info({:drain, _stale}, state), do: {:noreply, state}

  # A proxy that just started is asked soon rather than at the next drain. One whose
  # port, picked by the plugin, another program took meanwhile runs on a new one.
  def handle_info({:cliproxyapi_proxy, proxy}, state) do
    state = %{state | proxy: proxy, answering: state.answering and proxy["state"] == "running"}

    if proxy["taken"] == true and mode(state) == "run" and state.settings["port"] == nil and
         not state.repicked,
       do: {:noreply, state |> repick() |> apply_now()},
       else: {:noreply, state |> soon() |> publish()}
  end

  def handle_info({:hal_c2_settings, _mc, _settings}, state),
    do: {:noreply, state |> sync() |> publish()}

  def handle_info({ref, result}, %{download: ref} = state) do
    Process.demonitor(ref, [:flush])

    state =
      case result do
        {:ok, _path} -> %{state | download: nil}
        {:error, message} -> %{state | download: nil, failure: message}
      end

    send(self(), :apply)
    {:noreply, publish(state)}
  end

  def handle_info({ref, result}, %{update_ref: ref, update: %{"version" => version}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | update_ref: nil}

    case result do
      {:ok, _path} -> {:noreply, state |> use_release(version) |> drain() |> publish()}
      {:error, message} -> {:noreply, publish(update_failed(state, message))}
    end
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{update_ref: ref} = state),
    do:
      {:noreply,
       publish(
         update_failed(%{state | update_ref: nil}, "The download stopped: #{inspect(reason)}.")
       )}

  def handle_info({:DOWN, ref, :process, _, reason}, %{download: ref} = state),
    do:
      {:noreply,
       publish(%{state | download: nil, failure: "The download stopped: #{inspect(reason)}."})}

  def handle_info(
        {:hal_c2_oauth_callback, ref, url},
        %{callback: ref, sign_in: %{"status" => "wait"}} = state
      )
      when is_binary(url) do
    state = clear_callback_listening(%{state | callback: nil})

    case complete_sign_in(url, state) do
      {:ok, state} ->
        reply_callback(ref, callback_reply(state.sign_in, url))
        {:noreply, publish(clear_callback_listening(state))}

      {:error, message, state} ->
        reply_callback(ref, {:error, message})
        {:noreply, publish(clear_callback_listening(state))}
    end
  end

  def handle_info({:hal_c2_oauth_callback, ref, _url}, state) do
    reply_callback(ref, {:error, "This sign-in is no longer active."})
    {:noreply, state}
  end

  def handle_info({:hal_c2_oauth_callback_closed, ref, _reason}, %{callback: ref} = state) do
    state = clear_callback_listening(%{state | callback: nil})
    {:noreply, publish(state)}
  end

  def handle_info({:hal_c2_oauth_callback_closed, _ref, _reason}, state),
    do: {:noreply, state}

  def handle_info(
        {:poll_sign_in, key, left},
        %{sign_in: %{"status" => "wait", "state" => key}} = state
      )
      when left > 0 do
    state =
      case usable(state) do
        {:ok, conn} -> check_sign_in(state, conn)
        {:error, _, state} -> state
      end

    if match?(%{"status" => "wait", "state" => ^key}, state.sign_in) and left > 1 do
      Process.send_after(self(), {:poll_sign_in, key, left - 1}, 750)
    end

    {:noreply, publish(state)}
  end

  def handle_info({:poll_sign_in, _key, _left}, state), do: {:noreply, state}

  def handle_info(_message, state), do: {:noreply, state}

  defp apply_now(state) do
    state |> apply_settings() |> sync() |> drain() |> schedule() |> publish()
  end

  # --- calls from the page ---

  defp handle("status", _input, state), do: {:ok, view(state), state}

  defp handle("refresh", _input, state) do
    state = drain(%{state | models_due: 2})
    {:ok, view(state), state}
  end

  defp handle("retry", _input, state) do
    state =
      %{state | blocked: nil, failure: nil, error: nil, repicked: false}
      |> apply_settings()
      |> drain()

    {:ok, view(state), state}
  end

  # Runs another release the plugin downloads: the tested one, or the newer one the
  # page offers. One not downloaded yet is fetched and checked first while the proxy
  # keeps running; it runs, and is remembered, only once it passed.
  defp handle("useRelease", %{"version" => version}, state) when is_binary(version) do
    offered = [Release.version(), newer(state.latest, state.release)]

    cond do
      mode(state) != "run" or state.source in ["setting", "path"] ->
        {:error,
         "The plugin switches only the releases it downloads; this proxy is #{proxy_owner(state)}.",
         state}

      state.download != nil or match?(%{"state" => "downloading"}, state.update) ->
        {:error, "CLIProxyAPI is already downloading; try again once it is done.", state}

      version == state.release and state.failure == nil ->
        {:ok, view(state), %{state | update: nil}}

      version not in offered ->
        {:error, "CLIProxyAPI #{version} is not a release the page offers.", state}

      Release.installed?(state.dir, version) ->
        state = state |> use_release(version) |> drain()
        {:ok, view(state), state}

      true ->
        dir = state.dir
        task = Task.async(fn -> Release.download(dir, version) end)

        state = %{
          state
          | update: %{"version" => version, "state" => "downloading", "message" => nil},
            update_ref: task.ref
        }

        {:ok, view(state), state}
    end
  end

  defp handle("addInstance", %{"name" => name}, state) do
    if name in Instances.providers() do
      # Written before the put: one the host refuses must not come back dismissed.
      state = %{state | ledger: Map.put(state.ledger, name, nil)} |> save_ledger() |> sync()
      {:ok, view(state), state}
    else
      {:error, "#{inspect(name)} is not one of the plugin's providers.", state}
    end
  end

  defp handle("signIn", %{"provider" => provider} = input, state) when is_binary(provider) do
    with {:ok, _spec} <- known_oauth_provider(provider, state.oauth_providers),
         {:ok, conn} <- usable(state),
         {:ok, body, _} <- api(state, Api.get(conn, "/oauth/auth-url", OAuth.query(input))),
         {:ok, sign_in} <- OAuth.start(provider, body, state.oauth_providers),
         true <- address?(sign_in["url"]) || :not_web do
      state = stop_callback(state)
      {sign_in, callback} = maybe_start_callback(sign_in)
      {:ok, sign_in, %{state | sign_in: sign_in, callback: callback}}
    else
      :not_web ->
        {:error, "The proxy returned a sign-in address that is not http or https.", state}

      {:error, message, state} ->
        {:error, message, state}

      {:error, message} ->
        {:error, message, state}
    end
  end

  defp handle("signIn", _input, state),
    do: {:error, "Choose one of the OAuth providers the proxy offers.", state}

  defp handle(
         "finishSignIn",
         %{"address" => address},
         %{sign_in: %{"status" => "wait"}} = state
       )
       when is_binary(address) do
    with {:ok, state} <- complete_sign_in(address, state) do
      {:ok, %{"signIn" => state.sign_in}, state}
    end
  end

  defp handle("finishSignIn", _input, state), do: {:error, "No sign-in is waiting.", state}

  defp handle("cancelSignIn", _input, %{sign_in: %{"state" => key}} = state) do
    state = stop_callback(state)

    with {:ok, conn} <- usable(state),
         do: api(state, Api.delete(conn, "/oauth/session", state: key))

    {:ok, %{}, %{state | sign_in: nil}}
  end

  defp handle("cancelSignIn", _input, state),
    do: {:ok, %{}, %{stop_callback(state) | sign_in: nil}}

  defp handle("removeAccount", %{"name" => name}, state) when is_binary(name) do
    with {:ok, conn} <- usable(state),
         {:ok, _, _} <- api(state, Api.delete(conn, "/credentials", name: name)) do
      state = accounts(state, conn)
      {:ok, %{}, state}
    end
  end

  defp handle("removeAccount", _input, state),
    do: {:error, "Choose an account name to remove.", state}

  defp handle("toggleAccount", %{"name" => name, "disabled" => disabled}, state)
       when is_binary(name) and is_boolean(disabled) do
    with {:ok, conn} <- usable(state),
         {:ok, _, _} <-
           api(
             state,
             Api.patch(conn, "/credentials/status", %{"name" => name, "disabled" => disabled})
           ) do
      {:ok, %{}, accounts(state, conn)}
    end
  end

  defp handle("toggleAccount", _input, state),
    do: {:error, "Provide an account name and whether it is disabled.", state}

  defp handle("verifyAccount", input, state),
    do: credential_action(state, input, "/credentials/verify")

  defp handle("refreshAccount", input, state),
    do: credential_action(state, input, "/credentials/refresh")

  defp handle("resetCooldown", input, state),
    do: credential_action(state, input, "/routing/cooldown/reset")

  defp handle("setRouting", %{"strategy" => strategy}, state)
       when strategy in @routing_strategies do
    with {:ok, conn} <- usable(state),
         {:ok, etag} <- routing_etag(state, conn),
         {:ok, _, _} <- api(state, Api.put(conn, "/config/routing/strategy", strategy, etag)) do
      if mode(state) == "run", do: keep_routing_strategy(state, strategy)
      state = %{state | routing_strategy: strategy}
      {:ok, Map.put(view(state), "routingStrategy", strategy), state}
    end
  end

  defp handle("setRouting", _input, state),
    do: {:error, "Routing strategy is round-robin, weighted-round-robin or fill-first.", state}

  defp handle("addKey", %{"provider" => provider, "apiKey" => key} = input, state)
       when provider in @key_providers and is_binary(key) do
    raw_base = Map.get(input, "baseUrl")
    raw_group = Map.get(input, "groupName")
    priority = input["priority"]
    models = input["models"]

    cond do
      raw_base != nil and not is_binary(raw_base) ->
        {:error, "The base URL is an http or https address.", state}

      raw_group != nil and not is_binary(raw_group) ->
        {:error, "The group name is text.", state}

      String.trim(key) == "" ->
        {:error, "The API key is empty.", state}

      String.trim(raw_base || "") != "" and not address?(String.trim(raw_base || "")) ->
        {:error, "The base URL is an http or https address.", state}

      priority != nil and not is_integer(priority) ->
        {:error, "Priority is a whole number.", state}

      not valid_key_models?(models) ->
        {:error, "Models are a list of objects with a name and an optional alias.", state}

      true ->
        key = String.trim(key)
        base = String.trim(raw_base || "")
        group_name = String.trim(raw_group || "")
        group = %{"keys" => [%{"api-key" => key}]}
        group = if base == "", do: group, else: Map.put(group, "base-url", base)
        group = if group_name == "", do: group, else: Map.put(group, "name", group_name)
        group = if priority == nil, do: group, else: Map.put(group, "priority", priority)

        group =
          if models == nil,
            do: group,
            else: Map.put(group, "models", Enum.map(models, &Map.take(&1, ["name", "alias"])))

        edit_keys(state, provider, &(&1 ++ [group]))
    end
  end

  defp handle("removeKey", %{"provider" => provider, "id" => id}, state)
       when provider in @key_providers and is_binary(id) do
    edit_keys(state, provider, fn groups ->
      case Enum.find_index(groups, &(is_map(&1) and group_id(state, &1) == id)) do
        nil -> :changed
        index -> List.delete_at(groups, index)
      end
    end)
  end

  defp handle("addHub", input, state) do
    state.dir |> Hubs.add(input) |> hubs_changed(state)
  end

  defp handle("removeHub", %{"id" => id}, state) when is_binary(id) do
    state.dir |> Hubs.remove(id) |> hubs_changed(state)
  end

  defp handle("toggleHub", %{"id" => id, "enabled" => enabled}, state) when is_binary(id) do
    state.dir |> Hubs.set_enabled(id, enabled == true) |> hubs_changed(state)
  end

  defp handle("clearLogs", _input, state) do
    with {:ok, conn} <- usable(state),
         {:ok, _, _} <- api(state, Api.delete(conn, "/observability/logs")) do
      {:ok, %{}, %{state | logs: [], cursor: nil}}
    end
  end

  defp handle(method, _input, state),
    do: {:error, "CLIProxyAPI has no method #{method} taking that input.", state}

  defp credential_action(state, input, path) do
    body = Map.take(input, ["name", "provider"])
    auth_index = input["authIndex"] || input["auth_index"]
    body = if auth_index == nil, do: body, else: Map.put(body, "auth_index", auth_index)

    if map_size(body) == 0 do
      {:error, "Name the credential by name or authIndex.", state}
    else
      with {:ok, conn} <- usable(state),
           {:ok, _, _} <- api(state, Api.post(conn, path, body)) do
        state = accounts(state, conn)
        {:ok, %{"accounts" => state.accounts}, state}
      end
    end
  end

  defp known_oauth_provider(provider, extra) do
    case OAuth.provider(provider, extra) do
      nil -> {:error, "Choose one of the OAuth providers the proxy offers."}
      spec -> {:ok, spec}
    end
  end

  defp host_error_message(%{"message" => message}) when is_binary(message) and message != "",
    do: message

  defp host_error_message(message) when is_binary(message) and message != "", do: message
  defp host_error_message(error), do: inspect(error)

  defp takeover_patch(input) do
    enabled =
      if Map.has_key?(input, "enabled"),
        do: input["enabled"],
        else: input["takeOverLocalProviders"]

    providers = input["providers"] || input["takeOverProviders"]

    cond do
      enabled != nil and not is_boolean(enabled) ->
        {:error, "Takeover enabled is true or false."}

      providers != nil and not valid_takeover_providers?(providers) ->
        {:error,
         "Providers is a list containing claude, codex, gemini, opencode, pi, kimi or qwen."}

      enabled == nil and providers == nil ->
        {:error, "Set enabled or providers for takeover."}

      true ->
        patch = if enabled == nil, do: %{}, else: %{"takeOverLocalProviders" => enabled}

        {:ok,
         if(providers == nil,
           do: patch,
           else: Map.put(patch, "takeOverProviders", Enum.uniq(providers))
         )}
    end
  end

  defp valid_takeover_providers?(providers),
    do: is_list(providers) and Enum.all?(providers, &(&1 in Instances.providers()))

  defp valid_key_models?(nil), do: true

  defp valid_key_models?(models),
    do:
      is_list(models) and
        Enum.all?(models, fn
          %{"name" => name} = model ->
            is_binary(name) and name != "" and
              (model["alias"] == nil or is_binary(model["alias"]))

          _ ->
            false
        end)

  # The page's answer to a change of the hubs. The ledger is the state; Limits reads it
  # again now rather than at the next health check.
  defp hubs_changed({:error, message}, state), do: {:error, message, state}

  defp hubs_changed(_changed, state) do
    Host.usage_limit_sources_changed(@id)
    state = %{state | hubs: Hubs.list(state.dir)}
    {:ok, view(state), state}
  end

  # --- the proxy ---

  defp apply_settings(state) do
    case mode(state) do
      "connect" ->
        if state.spec, do: Proxy.halt()
        stopped = %{state.proxy | "state" => "stopped", "pid" => nil}

        # The host checks a save only while the plugin runs: settings saved while it was
        # off are checked here, so the key is never sent where they would send it.
        invalid =
          case validate_settings(state.settings) do
            :ok -> nil
            {:error, message} -> message
          end

        # Each drain adds the client key to the proxy until it holds it (`allow_client/1`).
        %{
          state
          | spec: nil,
            binary: nil,
            source: nil,
            proxy: stopped,
            answering: false,
            allowed: false,
            invalid: invalid
        }

      "run" ->
        # `invalid` is Connect's: a refusal there must not withhold Run's proxy.
        run(%{state | invalid: nil})
    end
  end

  defp run(%{download: ref} = state) when ref != nil, do: state
  defp run(%{failure: failure} = state) when failure != nil, do: state

  defp run(state) do
    case Release.locate(state.settings["binaryPath"], state.dir, state.release) do
      {:ok, binary, source} ->
        spec = spec(state, binary)

        if spec == state.spec and state.proxy["state"] in ["running", "restarting"] do
          state
        else
          state = snapshot_config(state)
          write_config(state)
          proxy = Proxy.run(spec)
          %{state | spec: spec, proxy: proxy, binary: binary, source: source, answering: false}
        end

      {:download, _path} ->
        if state.spec, do: Proxy.halt()
        dir = state.dir
        version = state.release
        task = Task.async(fn -> Release.download(dir, version) end)
        %{state | download: task.ref, spec: nil, binary: nil, source: "download"}

      {:error, message} ->
        if state.spec, do: Proxy.halt()
        %{state | failure: message, spec: nil, binary: nil, source: nil}
    end
  end

  defp spec(state, binary) do
    %{
      binary: binary,
      args: ["-config", config_path(state)],
      env: %{"MANAGEMENT_PASSWORD" => state.management, "WRITABLE_PATH" => state.dir},
      cd: state.dir,
      pidfile: Path.join(state.dir, "cli-proxy-api.pid"),
      port: port(state),
      # The managed config: a change of port or key restarts the proxy on it.
      config: :erlang.phash2(config(state))
    }
  end

  defp config_path(state), do: Path.join(state.dir, "config.yaml")

  # JSON is YAML, so the proxy reads this as its config.yaml. It writes the file
  # back as YAML when its API edits the config; the next start writes it again from
  # these values and the user config sections the management API last returned.
  defp config(state, preserved \\ %{}) do
    Config.merge(preserved, %{
      "config-version" => 8,
      "server" => %{"host" => "127.0.0.1", "port" => port(state)},
      "management" => %{
        "allow-remote" => false,
        "secret-key" => "",
        "disable-control-panel" => true
      },
      "access" => %{"api-keys" => [state.client]},
      "oauth" => %{"auth-dir" => Path.join(state.dir, "auths")},
      "observability" => %{
        "logs" => %{"logging-to-file" => true, "logs-max-total-size-mb" => 50},
        "usage" => %{
          "usage-statistics-enabled" => true,
          "redis-usage-queue-retention-seconds" => 300
        }
      }
    })
  end

  defp write_config(state) do
    File.mkdir_p!(Path.join(state.dir, "auths"))

    preserved =
      case read_json(state.dir, "config-sections.json", %{}) do
        %{} = sections -> sections
        _ -> %{}
      end

    upstream = read_json(state.dir, "upstream-keys.json", %{})
    preserved = if upstream == %{}, do: preserved, else: Map.put(preserved, "api-keys", upstream)
    private(config_path(state), JSON.encode!(config(state, preserved)))
  end

  # The proxy's own copy of user-managed sections, kept for the next start. Each
  # read is best-effort within a tight total budget: stop immediately on an auth
  # refusal (so five refusals never trip the proxy's ban) or a dropped proxy, and
  # only replace the cached sections when every section read completes.
  defp snapshot_config(%{answering: true, blocked: nil, spec: spec} = state) when spec != nil do
    conn = conn(state)
    deadline = System.monotonic_time(:millisecond) + 4_000

    case Api.get(Map.put(conn, :timeout, 4_000), "/config/api-keys") do
      {:ok, %{} = keys, _} ->
        private(Path.join(state.dir, "upstream-keys.json"), JSON.encode!(keys))
        snapshot_sections(state, conn, deadline)

      {:error, :auth, message} ->
        refused(state, :auth, message)

      {:error, :down, _message} ->
        state

      _ ->
        snapshot_sections(state, conn, deadline)
    end
  end

  defp snapshot_config(state), do: state

  defp snapshot_sections(state, conn, deadline) do
    existing =
      case read_json(state.dir, "config-sections.json", %{}) do
        %{} = sections -> sections
        _ -> %{}
      end

    result =
      Enum.reduce_while(@config_sections, {:ok, existing}, fn section, {:ok, kept} ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:halt, :timeout}
        else
          case Api.get(Map.put(conn, :timeout, remaining), "/config/" <> section) do
            {:ok, nil, _} -> {:cont, {:ok, kept}}
            {:ok, value, _} -> {:cont, {:ok, Map.put(kept, section, value)}}
            {:error, :auth, message} -> {:halt, {:auth, message}}
            {:error, :down, _message} -> {:halt, :down}
            _ -> {:cont, {:ok, kept}}
          end
        end
      end)

    case result do
      {:ok, sections} ->
        private(Path.join(state.dir, "config-sections.json"), JSON.encode!(sections))
        state

      {:auth, message} ->
        refused(state, :auth, message)

      _ ->
        state
    end
  end

  # In Connect the proxy is someone else's: the plugin's client key is added to its
  # access keys, without touching the others, and tried again each drain until it is.
  defp allow_client(state, tries \\ 2)

  defp allow_client(%{allowed: true} = state, _tries), do: state

  defp allow_client(state, tries) do
    conn = conn(state)

    result =
      with {:ok, keys, headers} <- Api.get(conn, "/config/access/api-keys") do
        keys = if is_list(keys), do: keys, else: []

        if state.client in keys,
          do: {:ok, nil, []},
          else:
            Api.put(conn, "/config/access/api-keys", keys ++ [state.client], Api.etag(headers))
      end

    case result do
      {:ok, _, _} -> %{state | allowed: true, unreachable: nil, error: nil}
      {:error, :conflict, _} when tries > 1 -> allow_client(state, tries - 1)
      {:error, kind, message} -> refused(state, kind, message)
    end
  end

  # --- what the page shows ---

  defp drain(%{blocked: blocked} = state) when blocked != nil, do: state
  defp drain(%{invalid: invalid} = state) when invalid != nil, do: state

  # A download in flight is Run's; in Connect the user's proxy is drained meanwhile.
  defp drain(state) do
    state = proxy_output(state)

    if mode(state) == "run" and (state.download != nil or state.proxy["state"] != "running") do
      state
    else
      conn = conn(state)

      case usage(state, conn) do
        {:ok, state} ->
          was = state.answering
          state = %{state | answering: true, unreachable: nil, repicked: false}

          # A refusal ends the drain: a refused key is not sent again (`refused/3`).
          Enum.reduce(
            [
              &if(mode(&1) == "connect", do: allow_client(&1), else: &1),
              &if(was, do: &1, else: keys(&1, conn)),
              &in_flight(&1, conn),
              &oauth_providers(&1, conn),
              &routing_strategy(&1, conn),
              &logs(&1, conn),
              &accounts(&1, conn),
              &models(&1, was),
              &check_sign_in(&1, conn),
              &latest(&1, conn)
            ],
            state,
            fn stage, state ->
              if state.blocked == nil and state.answering, do: stage.(state), else: state
            end
          )

        {:error, kind, message} ->
          refused(state, kind, message)
      end
    end
  end

  # A proxy that keeps no usage queue (usage statistics off in its config, say) still
  # routes: the page says why there is no usage, and the rest is read.
  defp usage(state, conn) do
    case Api.get(conn, "/observability/usage/queue", count: @queue_batch) do
      {:ok, records, _} ->
        records = if is_list(records), do: records, else: []
        usage = Usage.add(state.usage, records, Date.utc_today())

        if usage != state.usage,
          do: replace(Path.join(state.dir, "usage.json"), JSON.encode!(Usage.dump(usage)))

        {:ok,
         %{state | usage: usage, requests: Requests.add(state.requests, records), usage_note: nil}}

      {:error, kind, message} when kind in [:http, :missing] ->
        {:ok, %{state | usage_note: message}}

      {:error, kind, message} ->
        {:error, kind, message}
    end
  end

  defp in_flight(state, conn) do
    case Api.get(conn, "/observability/requests/in-flight") do
      {:ok, body, _} ->
        case in_flight_count(body) do
          nil -> state
          count -> %{state | in_flight: count}
        end

      {:error, kind, _message} when kind in [:http, :missing] ->
        state

      {:error, kind, message} ->
        refused(state, kind, message)
    end
  end

  defp in_flight_count(count) when is_integer(count) and count >= 0, do: count
  defp in_flight_count(items) when is_list(items), do: length(items)

  defp in_flight_count(%{} = body) do
    Enum.find_value(["inFlight", "in-flight", "in_flight", "requests", "items"], fn key ->
      in_flight_count(body[key])
    end)
  end

  defp in_flight_count(_body), do: nil

  defp oauth_providers(state, conn) do
    case Api.get(conn, "/plugins") do
      {:ok, body, _} -> %{state | oauth_providers: OAuth.discover(body)}
      {:error, kind, _message} when kind in [:http, :missing] -> state
      {:error, kind, message} -> refused(state, kind, message)
    end
  end

  defp routing_strategy(state, conn) do
    case Api.get(conn, "/config/routing/strategy") do
      {:ok, strategy, _} when is_binary(strategy) and strategy in @routing_strategies ->
        %{state | routing_strategy: strategy}

      {:ok, %{"strategy" => strategy}, _} when strategy in @routing_strategies ->
        %{state | routing_strategy: strategy}

      {:ok, _, _} ->
        state

      {:error, kind, _message} when kind in [:http, :missing] ->
        state

      {:error, kind, message} ->
        refused(state, kind, message)
    end
  end

  # The ETag to put a routing strategy with. A config with no `routing` section has no
  # strategy to read (404) until one is put.
  defp routing_etag(state, conn) do
    case Api.get(conn, "/config/routing/strategy") do
      {:ok, _current, headers} -> {:ok, Api.etag(headers)}
      {:error, :missing, _message} -> {:ok, nil}
      error -> api(state, error)
    end
  end

  defp logs(state, conn) do
    query =
      if state.cursor, do: [cursor: state.cursor, limit: @log_lines], else: [limit: @log_lines]

    case Api.get(conn, "/observability/logs", query) do
      {:ok, %{"lines" => lines} = body, _} when is_list(lines) ->
        lines = for line <- lines, is_binary(line), do: String.slice(line, 0, 500)
        kept = if body["cursor-reset"] == true, do: lines, else: state.logs ++ lines
        %{state | logs: Enum.take(kept, -@log_lines), cursor: body["next-cursor"] || state.cursor}

      {:ok, _, _} ->
        state

      {:error, kind, message} ->
        # A proxy that keeps no log file (Connect, say) still routes; say so and go on.
        if kind in [:http, :missing],
          do: %{state | logs: ["(no log: #{message})"]},
          else: refused(state, kind, message)
    end
  end

  defp accounts(state, conn) do
    case Api.get(conn, "/credentials") do
      {:ok, %{"files" => files}, _} when is_list(files) ->
        accounts = for(%{} = file <- files, do: account(file))
        labels = Usage.labels(accounts, state.usage_labels, state.usage)

        if labels != state.usage_labels,
          do: replace(Path.join(state.dir, "usage-labels.json"), JSON.encode!(labels))

        %{state | accounts: accounts, usage_labels: labels}

      {:ok, _, _} ->
        state

      {:error, kind, message} ->
        refused(state, kind, message)
    end
  end

  defp account(file) do
    status_message = credential_field(file, "status_message", "statusMessage")

    %{
      "id" => file["id"] || file["name"],
      "name" => file["name"],
      "provider" => file["provider"] || file["type"],
      "email" => file["email"] || file["account"],
      "label" => file["label"],
      "account" => file["account"],
      "status" => file["status"],
      "message" => status_message,
      "statusMessage" => status_message,
      "disabled" => file["disabled"] == true,
      "unavailable" => file["unavailable"] == true,
      "authIndex" => credential_field(file, "auth_index", "authIndex"),
      "index" => file["index"],
      "priority" => file["priority"],
      "weight" => file["weight"],
      "note" => file["note"],
      "success" => file["success"],
      "failed" => file["failed"],
      "recentRequests" => credential_field(file, "recent_requests", "recentRequests"),
      "nextRetryAfter" => credential_field(file, "next_retry_after", "nextRetryAfter"),
      "requiresSignIn" => credential_field(file, "requires_sign_in", "requiresSignIn") == true,
      "inferenceVerified" =>
        credential_field(file, "inference_verified", "inferenceVerified") == true,
      "quota" => sanitize_quota(file["quota"])
    }
  end

  defp credential_field(file, snake, camel), do: Map.get(file, snake, Map.get(file, camel))

  # Quota is an allowlist of display fields, not an arbitrary credential object.
  defp sanitize_quota(%{} = quota) do
    quota
    |> Map.take(
      ~w(label used remaining limit total unit window period percent percentage resetAt reset_at nextResetAt next_reset_at)
    )
    |> Map.new(fn {key, value} -> {key, sanitize_quota(value)} end)
  end

  defp sanitize_quota(quota) when is_number(quota) or is_boolean(quota), do: quota
  defp sanitize_quota(quota) when is_binary(quota), do: String.slice(quota, 0, 300)
  defp sanitize_quota(_quota), do: nil

  defp complete_sign_in(address, %{sign_in: %{"status" => "wait"} = sign_in} = state) do
    body = %{
      "provider" => sign_in["provider"],
      "redirect_url" => String.trim(address),
      "state" => sign_in["state"]
    }

    with {:ok, conn} <- usable(state),
         {:ok, _, _} <- api(state, Api.post(conn, "/oauth/callback", body)) do
      state = state |> stop_callback() |> check_sign_in(conn)

      if match?(%{"status" => "wait"}, state.sign_in) do
        Process.send_after(self(), {:poll_sign_in, sign_in["state"], 20}, 750)
      end

      {:ok, state}
    end
  end

  defp maybe_start_callback(%{"flow" => "device"} = sign_in), do: {sign_in, nil}

  defp maybe_start_callback(%{"url" => url, "state" => key} = sign_in) do
    if function_exported?(Host, :oauth_callback, 3) do
      case Host.oauth_callback(@id, "start", %{"url" => url, "state" => key}) do
        {:ok, %{ref: ref}} ->
          {Map.put(sign_in, "callbackListening", true), ref}

        _ ->
          {Map.put(sign_in, "callbackListening", false), nil}
      end
    else
      {Map.put(sign_in, "callbackListening", false), nil}
    end
  end

  defp maybe_start_callback(sign_in), do: {sign_in, nil}

  defp stop_callback(%{callback: ref} = state) when is_reference(ref) do
    if function_exported?(Host, :oauth_callback, 3) do
      Host.oauth_callback(@id, "stop", %{"ref" => ref})
    end

    clear_callback_listening(%{state | callback: nil})
  end

  defp stop_callback(state), do: clear_callback_listening(state)

  defp reply_callback(ref, result) when is_reference(ref) do
    if function_exported?(Host, :oauth_callback, 3) do
      Host.oauth_callback(@id, "reply", %{"ref" => ref, "result" => result})
    end

    :ok
  end

  defp reply_callback(_, _), do: :ok

  defp clear_callback_listening(%{sign_in: %{"status" => "wait"} = sign_in} = state),
    do: %{state | sign_in: Map.put(sign_in, "callbackListening", false)}

  defp clear_callback_listening(state), do: state

  defp callback_reply(sign_in, callback_url) do
    case {sign_in, callback_url_error(callback_url)} do
      {nil, _} ->
        :ok

      {%{"status" => "error", "error" => message}, _}
      when is_binary(message) and message != "" ->
        {:error, message}

      {%{"status" => "error"}, _} ->
        {:error, "The sign-in failed."}

      {_, message} when is_binary(message) ->
        {:error, message}

      _ ->
        {:pending,
         "Callback received. HAL-C2 is confirming sign-in with CLIProxyAPI — return to HAL-C2 to check your accounts."}
    end
  end

  defp callback_url_error(url) when is_binary(url) do
    with %URI{query: query} when is_binary(query) <- URI.parse(url) do
      params = query |> URI.query_decoder() |> Enum.to_list()
      error = first_nonempty_param(params, "error")
      description = first_nonempty_param(params, "error_description")

      cond do
        is_binary(error) and is_binary(description) -> description
        is_binary(error) -> error
        true -> nil
      end
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp callback_url_error(_), do: nil

  defp first_nonempty_param(params, key) do
    Enum.find_value(params, fn
      {^key, value} when is_binary(value) and value != "" -> value
      _ -> nil
    end)
  end

  defp check_sign_in(%{sign_in: %{"status" => "wait", "state" => key}} = state, conn) do
    case Api.get(conn, "/oauth/status", state: key) do
      {:ok, body, _} ->
        case OAuth.update(state.sign_in, body) do
          {:complete, sign_in} ->
            state |> stop_callback() |> Map.put(:sign_in, sign_in) |> accounts(conn)

          {:error, sign_in} ->
            state |> stop_callback() |> Map.put(:sign_in, sign_in)

          {:waiting, sign_in} ->
            %{state | sign_in: sign_in}
        end

      {:error, kind, message} when kind in [:http, :missing] ->
        state
        |> stop_callback()
        |> Map.put(:sign_in, %{state.sign_in | "status" => "error", "error" => message})

      {:error, kind, message} ->
        refused(state, kind, message)
    end
  end

  defp check_sign_in(state, _conn), do: state

  defp latest(state, conn) do
    now = System.monotonic_time(:millisecond)

    if state.latest_at && now - state.latest_at < @latest_ms do
      state
    else
      case Api.get(conn, "/server/latest-version") do
        {:ok, %{"latest-version" => latest}, _} when is_binary(latest) ->
          %{state | latest: latest, latest_at: now}

        _ ->
          %{state | latest_at: now}
      end
    end
  end

  # The models the proxy serves. It registers those of a new account, or of one just
  # started with, a moment after it lists the account, so a change is read at this drain
  # and the next. A read that fails keeps the list and is tried again at the next drain;
  # it is made with the client key, so a refusal does not block the management key.
  defp models(state, was_answering) do
    from = models_from(state)
    now = System.monotonic_time(:millisecond)

    state =
      if was_answering and from == state.models_from,
        do: state,
        else: %{state | models_from: from, models_due: 2}

    if state.models_due > 0 or now - state.models_at >= @models_ms do
      case Api.models(base(state), state.client) do
        {:ok, ids} ->
          %{state | models: ids, models_at: now, models_due: max(state.models_due - 1, 0)}

        {:error, _kind, _message} ->
          %{state | models_due: max(state.models_due, 1)}
      end
    else
      state
    end
  end

  # What decides the proxy's models, without what a request changes in an account.
  defp models_from(state) do
    accounts =
      for account <- state.accounts,
          do: Map.take(account, ["id", "provider", "disabled", "unavailable"])

    {base(state), state.client, Enum.sort(accounts), state.keys}
  end

  defp keys(state, conn) do
    case Api.get(conn, "/config/api-keys") do
      {:ok, %{} = keys, _} ->
        %{state | keys: mask_keys(state, keys)}

      {:ok, _, _} ->
        state

      {:error, kind, _} when kind in [:http, :missing] ->
        %{state | keys: []}

      {:error, kind, message} ->
        refused(state, kind, message)
    end
  end

  defp edit_keys(state, provider, fun, tries \\ 2) do
    path = "/config/api-keys/#{provider}"

    with {:ok, conn} <- usable(state),
         {:ok, groups, etag} <- groups(state, conn, path) do
      case fun.(groups) do
        :changed ->
          {:error, "That key changed on the proxy; look again.", keys(state, conn)}

        groups ->
          case Api.put(conn, path, groups, etag) do
            {:ok, _, _} ->
              if mode(state) == "run", do: keep_keys(state, provider, groups)
              state = keys(state, conn)
              {:ok, %{"keys" => state.keys}, state}

            {:error, :conflict, _} when tries > 1 ->
              edit_keys(state, provider, fun, tries - 1)

            {:error, kind, message} ->
              {:error, message, refused(state, kind, message)}
          end
      end
    end
  end

  defp groups(state, conn, path) do
    case Api.get(conn, path) do
      {:ok, groups, headers} when is_list(groups) -> {:ok, groups, Api.etag(headers)}
      {:ok, _, headers} -> {:ok, [], Api.etag(headers)}
      {:error, :missing, _} -> {:ok, [], nil}
      {:error, kind, message} -> {:error, message, refused(state, kind, message)}
    end
  end

  # What a key edit put, kept for the next start at once: the proxy writes it to its
  # config, which the next start writes again from this file.
  defp keep_keys(state, provider, groups) do
    upstream = read_json(state.dir, "upstream-keys.json", %{})

    private(
      Path.join(state.dir, "upstream-keys.json"),
      JSON.encode!(Map.put(upstream, provider, groups))
    )
  end

  defp keep_routing_strategy(state, strategy) do
    sections =
      case read_json(state.dir, "config-sections.json", %{}) do
        %{} = map -> map
        _ -> %{}
      end

    routing =
      case sections["routing"] do
        %{} = map -> Map.put(map, "strategy", strategy)
        _ -> %{"strategy" => strategy}
      end

    private(
      Path.join(state.dir, "config-sections.json"),
      JSON.encode!(Map.put(sections, "routing", routing))
    )
  end

  defp mask_keys(state, keys) do
    for provider <- @key_providers,
        group <- List.wrap(keys[provider]),
        is_map(group),
        masked = mask_group(group),
        do:
          Map.merge(masked, %{
            "provider" => provider,
            "id" => group_id(state, group),
            "masked" => List.first(masked["keys"])
          })
  end

  # Names a key group for `removeKey` without showing its keys: keyed by the client key,
  # so it says nothing of them, and it changes whenever the group does.
  defp group_id(state, group) do
    :crypto.mac(:hmac, :sha256, state.client, :erlang.term_to_binary(group, [:deterministic]))
    |> binary_part(0, 12)
    |> Base.encode16(case: :lower)
  end

  defp mask_group(group) do
    %{
      "name" => group["name"],
      "groupName" => group["name"],
      "baseUrl" => group["base-url"],
      "priority" => group["priority"],
      "disabled" => group["disabled"] == true,
      "models" =>
        for(
          %{} = model <- List.wrap(group["models"]),
          is_binary(model["name"]),
          do: Map.take(model, ["name", "alias"])
        ),
      "keys" =>
        for(%{"api-key" => key} <- List.wrap(group["keys"]), is_binary(key), do: mask(key))
    }
  end

  defp mask(key) when byte_size(key) <= 10, do: "…"
  defp mask(key), do: String.slice(key, 0, 4) <> "…" <> String.slice(key, -4, 4)

  # A refused key is never tried again by itself; a proxy that does not answer is
  # one starting, or one gone.
  defp refused(state, :auth, message), do: %{state | blocked: message}

  # The proxy at that address may be another one when it answers again, without the
  # plugin's client key: the next drain checks its access keys afresh.
  defp refused(state, :down, message),
    do: %{state | answering: false, unreachable: message, allowed: false}

  defp refused(state, _kind, message), do: %{state | error: message}

  defp usable(%{blocked: blocked} = state) when blocked != nil,
    do:
      {:error, "The proxy refused the management key (#{blocked}). Fix the key and retry.", state}

  defp usable(state) do
    cond do
      mode(state) == "connect" and state.invalid != nil ->
        {:error, state.invalid, state}

      mode(state) == "run" and state.proxy["state"] != "running" ->
        {:error, "The proxy is not running.", state}

      true ->
        {:ok, conn(state)}
    end
  end

  defp api(state, result) do
    case result do
      {:ok, body, headers} -> {:ok, body, headers}
      {:error, kind, message} -> {:error, message, refused(state, kind, message)}
    end
  end

  # The proxy tells the plugin when it starts, stops or fails, not of each line it
  # prints, so the lines it printed since are read at every drain.
  defp proxy_output(%{spec: nil} = state), do: state

  defp proxy_output(state) do
    %{state | proxy: %{state.proxy | "lines" => Proxy.status()["lines"]}}
  catch
    :exit, _ -> state
  end

  defp schedule(%{timer: nil} = state) do
    token = make_ref()
    %{state | timer: Process.send_after(self(), {:drain, token}, next_ms(state)), drain: token}
  end

  defp schedule(state), do: state

  defp soon(%{timer: nil} = state), do: state

  defp soon(state) do
    Process.cancel_timer(state.timer)
    schedule(%{state | timer: nil})
  end

  # The one timer: every `drain_ms`, or every couple of seconds while a proxy that
  # runs has not answered yet.
  defp next_ms(state) do
    starting = mode(state) == "run" and state.proxy["state"] == "running" and not state.answering
    if starting, do: min(2_000, drain_ms()), else: drain_ms()
  end

  defp drain_ms,
    do: Keyword.get(Application.get_env(:hal_c2, :cliproxyapi, []), :drain_ms, @drain_ms)

  # --- provider instances ---

  defp save_ledger(state) do
    private(Path.join(state.dir, "providers.json"), JSON.encode!(state.ledger))
    state
  end

  # Connect settings that do not validate would send agents, and the client key, where
  # the check meant to keep them from: the plugin's instances leave until the settings
  # validate, and are put as new then. Those the user deleted stay deleted.
  defp sync(%{invalid: invalid} = state) when invalid != nil do
    state = clear_routes(state)

    case Host.provider_instances(@id, "list", %{}) do
      {:ok, %{"instances" => listed} = reply} ->
        present = MapSet.new(listed, & &1["name"])
        released = MapSet.new(reply["released"] || [])

        failed =
          Enum.reduce(listed, %{}, fn %{"name" => name}, failed ->
            case Host.provider_instances(@id, "remove", %{"name" => name}) do
              {:ok, _} -> failed
              {:error, message} -> Map.put(failed, name, message)
            end
          end)

        # A remove the host refused leaves its instance there, and its ledger entry
        # with it, so the page cannot call it not added. A created instance already
        # gone was the user's doing unless the host released it while the plugin was
        # off, so it stays deleted when the settings validate again.
        ledger =
          Enum.reduce(state.ledger, %{}, fn {name, entry}, ledger ->
            cond do
              entry["state"] in ["dismissed", "suspended", "suspending"] ->
                Map.put(ledger, name, entry)

              Map.has_key?(failed, name) ->
                Map.put(ledger, name, entry)

              name not in present and name not in released ->
                Map.put(ledger, name, %{"state" => "dismissed"})

              true ->
                ledger
            end
          end)

        changed? = ledger != state.ledger

        state = %{
          state
          | ledger: ledger,
            taken: failed,
            unlisted: nil,
            error: failed |> Map.values() |> List.first() || state.error
        }

        if changed?, do: save_ledger(state), else: state

      {:error, message} ->
        %{state | error: message, unlisted: message}
    end
  end

  defp sync(state) do
    if takeover?(state) do
      selected = takeover_providers(state)
      state = sync_takeover(state, selected)

      routed =
        for {name, %{"state" => "routed"}} <- state.routes,
            do: name

      state
      |> suspend_taken_over(routed)
      |> sync_standalone(Instances.standalone_names(state.ledger) -- routed)
    else
      state
      |> clear_routes()
      |> sync_standalone(Instances.standalone_names(state.ledger))
    end
  end

  defp sync_standalone(state, names) do
    case Host.provider_instances(@id, "list", %{}) do
      {:ok, %{"instances" => listed} = reply} ->
        current = Map.new(listed, &{&1["name"], &1["instance"]})
        released = reply["released"] || []

        {ledger, taken} =
          Enum.reduce(names, {state.ledger, Map.take(state.taken, names)}, fn name,
                                                                              {ledger, taken} ->
            desired =
              Instances.desired(name, base(state), state.client, Path.join(state.dir, "claude"))

            case Instances.decide(ledger[name], current[name], desired, name in released) do
              :keep ->
                {ledger, Map.delete(taken, name)}

              :dismiss ->
                {Map.put(ledger, name, %{"state" => "dismissed"}), Map.delete(taken, name)}

              {:put, instance} ->
                case Host.provider_instances(@id, "put", %{"name" => name, "instance" => instance}) do
                  {:ok, _} ->
                    entry = %{"state" => "created", "digest" => Instances.digest(desired)}
                    {Map.put(ledger, name, entry), Map.delete(taken, name)}

                  {:error, message} ->
                    {ledger, Map.put(taken, name, message)}
                end
            end
          end)

        changed? = ledger != state.ledger
        state = %{state | ledger: ledger, taken: taken, unlisted: nil}
        if changed?, do: save_ledger(state), else: state

      {:error, message} ->
        %{state | error: message, unlisted: message}
    end
  end

  defp sync_takeover(state, selected) do
    case Host.provider_routes(@id, "targets", %{}) do
      {:ok, %{"targets" => targets}} ->
        plans = Enum.map(selected, &{&1, pick_target(&1, targets)})

        routes =
          for {name, %{} = target} <- plans,
              target["installed"] == true and target["enabled"] != false,
              into: %{} do
            {target["instanceId"], Instances.route(name, base(state), state.client)}
          end

        case Host.provider_routes(@id, "put", %{"routes" => routes}) do
          {:ok, result} ->
            rows = takeover_rows(plans, result)
            %{state | routes: rows, error: nil}

          {:error, message} ->
            %{state | routes: %{}, error: message}
        end

      {:error, message} ->
        %{state | routes: %{}, error: message}
    end
  end

  defp takeover_rows(plans, result) do
    Map.new(plans, fn {name, target} ->
      id = if target, do: target["instanceId"], else: name
      conflict = if id, do: (result["conflicts"] || %{})[id]

      {state, message} =
        cond do
          conflict -> {"conflict", conflict}
          is_nil(target) or target["installed"] != true -> {"not_installed", nil}
          target["enabled"] == false -> {"disabled", nil}
          id in (result["routed"] || []) -> {"routed", nil}
          true -> {"unknown", nil}
        end

      row = %{
        "name" => name,
        "instanceId" => id,
        "localInstanceId" => id,
        "driver" => if(target, do: target["driver"]),
        "label" => if(target, do: target["displayName"]) || Instances.label(name),
        "state" => state,
        "status" => state,
        "message" => message
      }

      {name, row}
    end)
  end

  defp pick_target(name, targets) do
    matches = Enum.filter(targets, &Instances.target?(name, &1))

    Enum.find(matches, fn target ->
      target["installed"] == true and target["enabled"] != false
    end) || List.first(matches)
  end

  # Removing a duplicate is not a user's dismissal. Write a durable `suspending`
  # record with the instance's user-owned settings before removing it from the
  # host so a crash mid-removal still restores those settings when takeover ends.
  defp suspend_taken_over(state, names) do
    case Host.provider_instances(@id, "list", %{}) do
      {:ok, %{"instances" => listed}} ->
        present = Map.new(listed, &{&1["name"], &1["instance"]})
        state = %{state | unlisted: nil}

        Enum.reduce(names, state, fn name, state ->
          prior = state.ledger[name]

          if not Map.has_key?(present, name) or prior["state"] == "dismissed" do
            state
          else
            suspending =
              (prior || %{})
              |> Map.put("state", "suspending")
              |> Map.put("saved", present[name])

            state = save_ledger(%{state | ledger: Map.put(state.ledger, name, suspending)})

            case Host.provider_instances(@id, "remove", %{"name" => name}) do
              {:ok, _} ->
                suspended = Map.put(suspending, "state", "suspended")

                save_ledger(%{
                  state
                  | ledger: Map.put(state.ledger, name, suspended),
                    taken: Map.delete(state.taken, name)
                })

              {:error, message} ->
                restored_ledger =
                  if prior,
                    do: Map.put(state.ledger, name, prior),
                    else: Map.delete(state.ledger, name)

                save_ledger(%{
                  state
                  | ledger: restored_ledger,
                    taken: Map.put(state.taken, name, message)
                })
            end
          end
        end)

      {:error, message} ->
        %{state | error: message, unlisted: message}
    end
  end

  defp clear_routes(state) do
    case Host.provider_routes(@id, "clear", %{}) do
      {:ok, _} -> %{state | routes: %{}}
      {:error, message} -> %{state | error: message, routes: %{}}
    end
  end

  # --- topics ---

  defp publish(state) do
    state = state |> publish_proxy() |> publish_own_source()
    publish_models(state)

    views = %{
      "status" => status(state),
      "accounts" => %{"accounts" => state.accounts, "signIn" => state.sign_in},
      "usage" => %{"rows" => usage_rows(state), "days" => @usage_days, "note" => state.usage_note},
      "requests" => requests_view(state),
      "logs" => %{"lines" => state.logs},
      "keys" => %{"keys" => state.keys},
      "hubs" => %{"hubs" => hub_rows(state)}
    }

    Enum.reduce(views, state, fn {topic, value}, state ->
      if state.published[topic] == value do
        state
      else
        Host.publish(@id, topic, value)
        %{state | published: Map.put(state.published, topic, value)}
      end
    end)
  end

  defp publish_proxy(state) do
    desired = desired_proxy(state)

    if desired == state.published_proxy and still_registered?(desired) do
      state
    else
      result =
        case desired do
          %{"base" => _, "key" => _} ->
            Host.provider_routes(@id, "putProxy", desired)

          nil ->
            Host.provider_routes(@id, "clearProxy", %{})
        end

      case result do
        {:ok, _} -> %{state | published_proxy: desired}
        {:error, _} -> state
      end
    end
  end

  # The host tells clients only of a change, and forgets the models with the route or the
  # run they came with, so they are given each time.
  defp publish_models(state) do
    routed =
      for {name, %{"state" => "routed"} = row} <- state.routes, do: {name, row["instanceId"]}

    standalone = for name <- Models.providers(), do: {name, "plugin_#{@id}_#{name}"}

    models =
      for {name, instance_id} <- standalone ++ routed,
          name in Models.providers(),
          into: %{},
          do: {instance_id, Models.served(name, state.models)}

    Host.provider_routes(@id, "putModels", %{"models" => models})
  end

  # Limits reads the proxy from `@own`, in its own process; it is told to read
  # again when the proxy comes up, goes down or moves.
  defp publish_own_source(state) do
    own = own_source(state)

    if own == state.own_source do
      state
    else
      Agent.update(@own, fn _ -> own end)
      Host.usage_limit_sources_changed(@id)
      %{state | own_source: own}
    end
  end

  # The proxy as a usage limit source: its address and management key while it
  # answers, the reason while it has failed, nothing while it is on its way.
  defp own_source(state) do
    case phase(state) do
      {phase, _} when phase in ["running", "connected"] ->
        %{"url" => base(state), "key" => conn(state).key}

      {phase, message} when phase in ["blocked", "failed", "unreachable", "restarting"] ->
        %{"url" => base(state), "error" => message || "CLIProxyAPI is not running."}

      _ ->
        nil
    end
  end

  # A restart of the MC's routes service drops the endpoint published before it.
  defp still_registered?(nil), do: true

  defp still_registered?(_desired),
    do: match?({:ok, %{"registered" => true}}, Host.provider_routes(@id, "proxy", %{}))

  defp desired_proxy(%{invalid: invalid}) when invalid != nil, do: nil

  defp desired_proxy(state) do
    ready? =
      case mode(state) do
        "run" -> state.proxy["state"] == "running"
        "connect" -> state.allowed == true
        _ -> false
      end

    if ready? and is_binary(state.client) and state.client != "" do
      %{"base" => base(state), "key" => state.client}
    else
      nil
    end
  end

  defp view(state) do
    %{
      "status" => status(state),
      "accounts" => state.accounts,
      "signIn" => state.sign_in,
      "usage" => usage_rows(state),
      "usageNote" => state.usage_note,
      "requests" => requests_view(state),
      "logs" => state.logs,
      "keys" => state.keys,
      "hubs" => hub_rows(state)
    }
  end

  defp requests_view(state),
    do: %{
      "summary" => Requests.summary(state.requests, state.in_flight),
      "items" => state.requests
    }

  # What the page lists: the display label is the one Limits shows, and no
  # key ever crosses to a client.
  defp hub_rows(state) do
    for hub <- state.hubs do
      %{
        "id" => hub["id"],
        "label" => UsageLimits.label(hub),
        "url" => hub["url"],
        "enabled" => hub["enabled"] != false
      }
    end
  end

  defp usage_rows(state),
    do: Usage.rows(state.usage, Date.utc_today(), @usage_days, state.usage_labels)

  defp status(state) do
    {phase, message} = phase(state)

    %{
      "mode" => mode(state),
      "state" => phase,
      "message" => message,
      "pid" => state.proxy["pid"],
      "restarts" => state.proxy["restarts"],
      "output" => Enum.take(state.proxy["lines"] || [], -5),
      # Only the binary the plugin downloads is known to be a release; one from the
      # settings or PATH is whatever the user put there.
      "version" => if(state.source == "download", do: state.release),
      "pinned" => Release.version(),
      "latest" => newer(state.latest, state.release),
      "update" => state.update,
      "binary" => state.binary,
      "source" => state.source,
      "address" => base(state),
      "error" => state.error,
      "takeOverLocalProviders" => takeover?(state),
      "takeOverProviders" => takeover_providers(state),
      "oauthProviders" => OAuth.merge(state.oauth_providers),
      "keyProviders" =>
        for(id <- @key_providers, do: %{"id" => id, "label" => @key_provider_labels[id]}),
      "routingStrategy" => state.routing_strategy,
      "signIn" => state.sign_in,
      "inFlight" => state.in_flight,
      "instances" => instance_rows(state)
    }
  end

  defp instance_rows(state) do
    standalone = standalone_rows(state)

    if takeover?(state) do
      selected = takeover_providers(state)

      routed =
        Enum.map(selected, fn name ->
          state.routes[name] ||
            %{
              "name" => name,
              "instanceId" => name,
              "localInstanceId" => name,
              "label" => Instances.label(name),
              "state" => "unknown",
              "status" => "unknown",
              "message" => state.error
            }
        end)

      Enum.reject(standalone, &(&1["name"] in selected)) ++ routed
    else
      standalone
    end
  end

  defp standalone_rows(state) do
    for name <- Instances.standalone_names(state.ledger) do
      {instance_state, message} = instance_status(state, name)

      %{
        "name" => name,
        "instanceId" => "plugin_#{@id}_#{name}",
        "label" => Instances.label(name),
        "state" => instance_state,
        "status" => instance_state,
        "message" => message
      }
    end
  end

  # One instance's state for the page, with why. Under Connect settings that do not
  # validate, `taken` holds why the host refused to take the instance out: it is
  # still in Settings → Providers, so it is never "withheld" (not added). A list
  # the host refused (`unlisted`) wins over both: `taken` then still holds whatever
  # the last successful list left there, maybe a put refusal from when the settings
  # validated, and the plugin does not know where the instance stands.
  defp instance_status(state, name) do
    cond do
      state.ledger[name]["state"] == "dismissed" ->
        {"dismissed", nil}

      state.unlisted ->
        {"unknown", state.unlisted}

      state.invalid != nil and Map.has_key?(state.taken, name) ->
        {"remove_failed", state.taken[name]}

      state.invalid ->
        {"withheld", state.invalid}

      Map.has_key?(state.taken, name) ->
        {"taken", state.taken[name]}

      state.ledger[name]["state"] == "created" ->
        {"added", nil}

      true ->
        {"unknown", nil}
    end
  end

  defp phase(state) do
    cond do
      state.blocked ->
        {"blocked", "The proxy refused the management key: #{state.blocked}"}

      # A download and its failure are Run's: one left running when the user switched
      # to Connect does not stand for the proxy they connect to.
      mode(state) == "run" and state.download ->
        {"downloading", "Downloading CLIProxyAPI #{state.release}…"}

      mode(state) == "run" and state.failure ->
        {"failed", state.failure}

      mode(state) == "connect" and state.invalid ->
        {"failed", state.invalid}

      mode(state) == "connect" and state.unreachable ->
        {"unreachable", state.unreachable}

      mode(state) == "connect" and state.answering ->
        {"connected", nil}

      mode(state) == "connect" ->
        {"connecting", nil}

      state.proxy["state"] == "restarting" ->
        {"restarting", exited(state.proxy)}

      state.proxy["state"] == "failed" and state.proxy["taken"] == true ->
        {"failed", taken(state)}

      state.proxy["state"] == "failed" ->
        {"failed", List.last(state.proxy["lines"] || []) || "The proxy did not start."}

      state.proxy["state"] == "running" and state.answering ->
        {"running", nil}

      state.proxy["state"] == "running" ->
        {"starting", nil}

      true ->
        {"stopped", nil}
    end
  end

  # The latest release when it is newer than the one Run downloads.
  defp newer(latest, current) when is_binary(latest) do
    latest = String.trim_leading(latest, "v")
    if Release.newer?(latest, current), do: latest
  end

  defp newer(_latest, _current), do: nil

  # Runs release `version` from now on: remembered, and the proxy restarted on it.
  defp use_release(state, version) do
    Release.choose(state.dir, version)

    %{state | release: Release.current(state.dir), update: nil, failure: nil}
    |> apply_settings()
  end

  # The proxy keeps running what it ran; the page says what failed.
  defp update_failed(state, message),
    do: %{state | update: %{state.update | "state" => "failed", "message" => message}}

  defp proxy_owner(state) do
    case {mode(state), state.source} do
      {"connect", _} -> "the one you connect to"
      {_, "setting"} -> "the cli-proxy-api in the plugin's settings"
      _ -> "the cli-proxy-api on PATH"
    end
  end

  defp taken(state) do
    if state.settings["port"] == nil,
      do:
        "Port #{port(state)} on 127.0.0.1, which the plugin picked as free, is in use by another program. Retry to pick another.",
      else:
        "Port #{port(state)} on 127.0.0.1 is in use by another program, perhaps another MC's CLIProxyAPI. Set another port in the plugin's settings, or clear it so the plugin picks a free one."
  end

  defp exited(proxy) do
    last = List.last(proxy["lines"] || [])

    "The proxy exited (#{proxy["code"]})#{if last, do: ": " <> last, else: ""}; it starts again in #{div(proxy["retryInMs"] || 1000, 1000)}s."
  end

  # --- settings and files ---

  defp mode(state), do: if(state.settings["mode"] == "connect", do: "connect", else: "run")
  defp port(state), do: state.settings["port"] || state.auto_port

  defp takeover?(state), do: state.settings["takeOverLocalProviders"] == true

  defp takeover_providers(state) do
    case state.settings["takeOverProviders"] || state.settings["providers"] do
      providers when is_list(providers) ->
        providers |> Enum.filter(&(&1 in Instances.providers())) |> Enum.uniq()

      _ ->
        Instances.providers()
    end
  end

  # The port when the settings name none, kept in `port` so the instances' address stays
  # put across restarts: free when picked, so no other MC's proxy has it. An install
  # from before keeps the port its proxy ran on, from the config it was started with.
  defp auto_port(dir) do
    with {:ok, text} <- File.read(Path.join(dir, "port")),
         {port, ""} when port in 1..65_535 <- Integer.parse(String.trim(text)) do
      port
    else
      _ -> keep_port(dir, config_port(dir) || free_port())
    end
  end

  # The config is the JSON the plugin wrote, or the YAML the proxy wrote back: its
  # `server` block's port, never another key's.
  defp config_port(dir) do
    with {:ok, text} <- File.read(Path.join(dir, "config.yaml")),
         port when port in 1..65_535 <- server_port(text) do
      port
    else
      _ -> nil
    end
  end

  defp server_port(text) do
    case JSON.decode(text) do
      {:ok, %{"server" => %{"port" => port}}} ->
        port

      _ ->
        case Regex.run(~r/^server:[ \t]*\n(?:[ \t]+.*\n)*?[ \t]+port:[ \t]*(\d+)/m, text) do
          [_, digits] -> String.to_integer(digits)
          nil -> nil
        end
    end
  end

  # A picked port another program took: the proxy moves to a free one, and the
  # instances with it (`sync/1`). Its log is that of another address, and a refusal
  # was that program's: another CLIProxyAPI there refuses the plugin's key.
  defp repick(state) do
    port = keep_port(state.dir, free_port())
    %{state | auto_port: port, repicked: true, cursor: nil, logs: [], blocked: nil}
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp keep_port(dir, port) do
    File.write!(Path.join(dir, "port"), "#{port}\n")
    port
  end

  defp base(state) do
    case mode(state) do
      "connect" -> String.trim_trailing(String.trim(state.settings["url"] || ""), "/")
      "run" -> "http://127.0.0.1:#{port(state)}"
    end
  end

  defp conn(state) do
    key =
      if mode(state) == "connect",
        do: String.trim(state.settings["managementKey"] || ""),
        else: state.management

    %{base: base(state), key: key}
  end

  defp https?(url), do: URI.parse(url).scheme == "https"

  defp loopback?(url) do
    case URI.parse(url).host do
      "localhost" ->
        true

      host when is_binary(host) ->
        case :inet.parse_address(to_charlist(host)) do
          {:ok, {127, _, _, _}} -> true
          {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
          _ -> false
        end

      _ ->
        false
    end
  end

  defp suffixed?(url) do
    %URI{query: query, fragment: fragment} = URI.parse(url)
    query != nil or fragment != nil
  end

  defp address?(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        true

      _ ->
        false
    end
  end

  defp secret(dir, name, prefix) do
    path = Path.join(dir, name)

    case File.read(path) do
      {:ok, text} when byte_size(text) > 16 ->
        String.trim(text)

      _ ->
        value = prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        private(path, value)
        value
    end
  end

  # Written only after the file is the user's alone.
  defp private(path, contents) do
    File.write!(path, "")
    File.chmod!(path, 0o600)
    File.write!(path, contents)
  end

  # `private/2` for a file another process reads (`usage_sources/1`): it is renamed
  # into place whole, so that reader never finds it empty.
  defp replace(path, contents) do
    tmp = path <> ".tmp"
    private(tmp, contents)
    File.rename!(tmp, path)
  end

  defp read_json(dir, name, default) do
    with {:ok, text} <- File.read(Path.join(dir, name)),
         {:ok, value} <- JSON.decode(text) do
      value
    else
      _ -> default
    end
  end
end
