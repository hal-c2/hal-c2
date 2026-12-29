defmodule HalC2.Plugins.ProviderRoutes do
  @moduledoc """
  Ephemeral, in-memory routing overrides a running plugin attaches to existing
  local provider instances (such as `"claudeAgent"`, `"codex"`, `"opencode"`,
  `"pi"`, or a user-configured `"acpRegistry"` instance), plus ephemeral proxy
  endpoints a running plugin exposes (such as CLIProxyAPI for sandboxed reviews),
  and the models its proxy serves for the instances it sends there (`put_models/2`).

  Routes, proxy endpoints and models live strictly in ETS and are never written to
  `settings.json`:
  - The plugin must hold the `providers:configure` scope (`HalC2.Plugins.Host`).
  - Only one plugin may own a route for a given `instance_id` at a time.
  - Stopping, disabling, uninstalling, crash-looping, or revoking the plugin's
    `providers:configure` scope clears all of its routes, proxy endpoints and
    models immediately; restarting the MC starts with an empty table.
  - Because no settings file or provider home directory is edited, the user's
    saved credentials, sessions, and `settings.json` stay untouched.
  """

  use GenServer

  @table __MODULE__
  @active_key :__active_plugins__
  @env_name_regex ~r/^[a-zA-Z_][a-zA-Z0-9_]*$/
  @max_env_name_len 128

  @type route :: %{
          required(String.t()) =>
            %{optional(String.t()) => String.t()} | [String.t()] | String.t()
        }
  @type entry :: %{plugin_id: String.t(), route: route()}
  @type proxy_endpoint :: %{base: String.t(), key: String.t()}
  @type served :: %{required(String.t()) => [map()] | %{optional(String.t()) => String.t()}}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Atomically replaces `plugin_id`'s active route set with `routes`
  (`%{instance_id => normalized_route}`).

  An `instance_id` already routed by another plugin is not overwritten and is
  returned under `"conflicts"`. Routes previously owned by `plugin_id` that are
  absent from `routes` are removed.

  Returns `{:ok, %{"routed" => [id], "conflicts" => %{id => reason}}, changed_ids}`
  where `changed_ids` lists every instance whose effective route was added,
  modified, or removed.
  """
  @spec put(String.t(), %{optional(String.t()) => route()}) ::
          {:ok, map(), [String.t()]} | {:error, String.t()}
  def put(plugin_id, routes) when is_binary(plugin_id) and is_map(routes) do
    with {:ok, normalized} <- validate_routes(routes) do
      if Process.whereis(__MODULE__) do
        GenServer.call(__MODULE__, {:put, plugin_id, normalized})
      else
        {:error, "Provider routes service is not running."}
      end
    end
  end

  @doc """
  Removes every route owned by `plugin_id`.

  Returns `{:ok, %{"cleared" => [instance_id]}}`. Safe to call when the
  service is not running (returns an empty cleared list).
  """
  @spec clear(String.t()) :: {:ok, %{String.t() => [String.t()]}}
  def clear(plugin_id) when is_binary(plugin_id) do
    if Process.whereis(__MODULE__) do
      GenServer.call(__MODULE__, {:clear, plugin_id})
    else
      {:ok, %{"cleared" => []}}
    end
  end

  @doc """
  Registers an ephemeral proxy endpoint (`%{base: url, key: api_key}`) owned by
  `plugin_id`. Used by plugins such as CLIProxyAPI so core features like
  `HalC2.ReviewSandbox` can route through the running proxy even when global
  local-provider routing is turned off.
  """
  @spec put_proxy(String.t(), map()) :: :ok | {:error, String.t()}
  def put_proxy(plugin_id, proxy) when is_binary(plugin_id) and is_map(proxy) do
    with {:ok, normalized} <- validate_proxy(proxy) do
      if Process.whereis(__MODULE__) do
        GenServer.call(__MODULE__, {:put_proxy, plugin_id, normalized})
      else
        {:error, "Provider routes service is not running."}
      end
    end
  end

  @doc "Removes the ephemeral proxy endpoint registered by `plugin_id`."
  @spec clear_proxy(String.t()) :: :ok
  def clear_proxy(plugin_id) when is_binary(plugin_id) do
    if Process.whereis(__MODULE__) do
      GenServer.call(__MODULE__, {:clear_proxy, plugin_id})
    else
      :ok
    end
  end

  @doc "The ephemeral proxy endpoint registered by `plugin_id`, or `nil`."
  @spec proxy(String.t()) :: proxy_endpoint() | nil
  def proxy(plugin_id) when is_binary(plugin_id) do
    if :ets.whereis(@table) != :undefined do
      case :ets.lookup(@table, {:proxy, plugin_id}) do
        [{{:proxy, ^plugin_id}, endpoint}] -> endpoint
        [] -> nil
      end
    else
      nil
    end
  end

  def proxy(_plugin_id), do: nil

  @doc """
  Atomically replaces the models `plugin_id`'s proxy serves, per provider instance:
  `%{instance_id => %{"models" => [%{"slug", "name", "isLegacy"}], "env" => %{}}}`.
  `"env"` holds variables that make the provider's own aliases follow those models;
  `HalC2.Settings.instance_env/1` gives them to it under whatever the user set. An
  instance's models go when its route does. `HalC2.Plugins.Host` lets a plugin name
  only instances it added or routes.

  Returns `{:ok, %{models: [id], env: [id]}}`: the instances whose list changed, and
  those whose variables did.
  """
  @spec put_models(String.t(), %{optional(String.t()) => served()}) ::
          {:ok, %{models: [String.t()], env: [String.t()]}} | {:error, String.t()}
  def put_models(plugin_id, models) when is_binary(plugin_id) and is_map(models) do
    with {:ok, normalized} <- validate_models(models) do
      if Process.whereis(__MODULE__) do
        GenServer.call(__MODULE__, {:put_models, plugin_id, normalized})
      else
        {:error, "Provider routes service is not running."}
      end
    end
  end

  @doc "What a plugin's proxy serves for `instance_id` (`put_models/2`), or `nil`."
  @spec models(String.t()) :: served() | nil
  def models(instance_id) do
    if :ets.whereis(@table) != :undefined and not held?(instance_id) do
      case :ets.lookup(@table, {:models, instance_id}) do
        [{_key, {_plugin_id, served}}] -> served
        [] -> nil
      end
    end
  end

  @doc "The active routes currently owned by `plugin_id`, keyed by `instance_id`."
  @spec list(String.t()) :: %{optional(String.t()) => route()}
  def list(plugin_id) when is_binary(plugin_id) do
    if :ets.whereis(@table) != :undefined do
      @table
      |> :ets.match_object({:_, plugin_id, :_})
      |> Map.new(fn {instance_id, _owner, route} -> {instance_id, route} end)
    else
      %{}
    end
  end

  @doc """
  The active route for `instance_id`, or `nil` when none is set, or when the machine's
  policy says how its provider is started.
  """
  @spec get(String.t()) :: entry() | nil
  def get(instance_id) when is_binary(instance_id) do
    if :ets.whereis(@table) != :undefined and not held?(instance_id) do
      case :ets.lookup(@table, instance_id) do
        [{^instance_id, plugin_id, route}] -> %{plugin_id: plugin_id, route: route}
        [] -> nil
      end
    else
      nil
    end
  end

  def get(_instance_id), do: nil

  # Settings are read only under a policy with limits: this is on every launch's path.
  defp held?(instance_id) do
    limits = HalC2.ManagedPolicy.Limits.current()

    limits != %{} and
      HalC2.ManagedPolicy.Providers.held?(
        get_in(HalC2.Settings.settings(), ["providerInstances", instance_id, "driver"]) ||
          instance_id,
        limits
      )
  end

  @doc "Whether `instance_id` currently has an active route owned by `plugin_id`."
  @spec routed_by?(String.t(), String.t()) :: boolean()
  def routed_by?(instance_id, plugin_id) when is_binary(instance_id) and is_binary(plugin_id) do
    match?(%{plugin_id: ^plugin_id}, get(instance_id))
  end

  def routed_by?(_instance_id, _plugin_id), do: false

  @doc "All active routes across all plugins, keyed by `instance_id`."
  @spec all() :: %{optional(String.t()) => entry()}
  def all do
    if :ets.whereis(@table) != :undefined do
      for {instance_id, plugin_id, route} <- :ets.tab2list(@table),
          is_binary(instance_id),
          not held?(instance_id),
          into: %{} do
        {instance_id, %{plugin_id: plugin_id, route: route}}
      end
    else
      %{}
    end
  end

  @doc false
  # Updates the set of currently active plugins permitted to hold routes, clearing
  # any routes, proxy endpoints or models whose owner is no longer in `active_ids`. Safe
  # when not running.
  @spec sync_active(MapSet.t(String.t())) :: {:ok, [String.t()]}
  def sync_active(%MapSet{} = active_ids) do
    if Process.whereis(__MODULE__) do
      GenServer.call(__MODULE__, {:sync_active, active_ids})
    else
      {:ok, []}
    end
  end

  @doc false
  # Marks `plugin_id` active right before its supervisor boots so a plugin's
  # `start_link`/`init` can install routes synchronously without deadlock.
  @spec mark_active(String.t()) :: :ok
  def mark_active(plugin_id) when is_binary(plugin_id) do
    if Process.whereis(__MODULE__) do
      GenServer.call(__MODULE__, {:mark_active, plugin_id})
    else
      :ok
    end
  end

  @doc false
  # Marks `plugin_id` inactive and clears all of its routes, proxy endpoints and models
  # atomically.
  @spec deactivate(String.t()) :: {:ok, %{String.t() => [String.t()]}}
  def deactivate(plugin_id) when is_binary(plugin_id) do
    if Process.whereis(__MODULE__) do
      GenServer.call(__MODULE__, {:deactivate, plugin_id})
    else
      {:ok, %{"cleared" => []}}
    end
  end

  @doc false
  # Checks whether `plugin_id` is currently active (when `HalC2.Plugins` has
  # synced active plugins). Returns `:ok` when no active set has been synced yet.
  @spec ensure_active(String.t()) :: :ok | {:error, String.t()}
  def ensure_active(plugin_id) when is_binary(plugin_id) do
    if :ets.whereis(@table) != :undefined do
      active_in_table(plugin_id)
    else
      {:error, "Provider routes service is not running."}
    end
  end

  defp active_in_table(plugin_id) do
    case :ets.lookup(@table, @active_key) do
      [{@active_key, active_ids}] ->
        if MapSet.member?(active_ids, plugin_id),
          do: :ok,
          else: {:error, "Plugin #{plugin_id} is not active; provider routes cannot be set."}

      [] ->
        :ok
    end
  end

  @doc """
  Validates and normalizes a `routes` map (`%{instance_id => route}`).

  Rejects blank instance ids, `plugin_*` instance ids (a plugin may only route
  local/user-owned instances, never plugin-added ones), non-string env keys or
  values, and non-string launch argument lists.
  """
  @spec validate_routes(term()) ::
          {:ok, %{optional(String.t()) => route()}} | {:error, String.t()}
  def validate_routes(routes) when is_map(routes) do
    Enum.reduce_while(routes, {:ok, %{}}, fn {instance_id, raw}, {:ok, acc} ->
      with :ok <- validate_instance_id(instance_id),
           {:ok, route} <- validate_route(instance_id, raw) do
        {:cont, {:ok, Map.put(acc, instance_id, route)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def validate_routes(_other), do: {:error, "routes must be a map of instanceId to route config."}

  # --- GenServer callbacks ---------------------------------------------------------------

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])

    # If HalC2.Plugins is already running, ProviderRoutes restarted after a crash:
    # fail closed until HalC2.Plugins re-syncs the currently running plugin set.
    if Process.whereis(HalC2.Plugins) != nil do
      :ets.insert(@table, {@active_key, MapSet.new()})
      GenServer.cast(HalC2.Plugins, :sync_provider_routes)
    end

    {:ok, %{}}
  end

  @impl true
  def handle_call({:put, plugin_id, routes}, _from, state) do
    case active_in_table(plugin_id) do
      :ok ->
        do_put(plugin_id, routes, state)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:clear, plugin_id}, _from, state) do
    cleared = delete_owned(plugin_id)
    {:reply, {:ok, %{"cleared" => cleared}}, state}
  end

  def handle_call({:put_proxy, plugin_id, endpoint}, _from, state) do
    case active_in_table(plugin_id) do
      :ok ->
        :ets.insert(@table, {{:proxy, plugin_id}, endpoint})
        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:clear_proxy, plugin_id}, _from, state) do
    :ets.delete(@table, {:proxy, plugin_id})
    {:reply, :ok, state}
  end

  def handle_call({:put_models, plugin_id, models}, _from, state) do
    case active_in_table(plugin_id) do
      :ok ->
        # An instance another plugin routes is that plugin's to list.
        models =
          Map.reject(models, fn {instance_id, _served} ->
            match?(%{plugin_id: owner} when owner != plugin_id, get(instance_id))
          end)

        previous = models_of(plugin_id)

        for {instance_id, _served} <- previous,
            not Map.has_key?(models, instance_id),
            do: :ets.delete(@table, {:models, instance_id})

        for {instance_id, served} <- models,
            do: :ets.insert(@table, {{:models, instance_id}, {plugin_id, served}})

        none = %{"models" => [], "env" => %{}}

        changed = fn key ->
          for id <- Enum.sort(Map.keys(Map.merge(previous, models))),
              Map.get(previous, id, none)[key] != Map.get(models, id, none)[key],
              do: id
        end

        {:reply, {:ok, %{models: changed.("models"), env: changed.("env")}}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:sync_active, active_ids}, _from, state) do
    :ets.insert(@table, {@active_key, active_ids})

    entries = :ets.tab2list(@table)

    cleared =
      for {instance_id, owner, _route} <- entries,
          is_binary(instance_id),
          not MapSet.member?(active_ids, owner) do
        delete_route(instance_id)
        instance_id
      end

    for {{:proxy, owner}, _endpoint} <- entries,
        not MapSet.member?(active_ids, owner) do
      :ets.delete(@table, {:proxy, owner})
    end

    for {{:models, _instance_id} = key, {owner, _served}} <- entries,
        not MapSet.member?(active_ids, owner) do
      :ets.delete(@table, key)
    end

    {:reply, {:ok, Enum.sort(cleared)}, state}
  end

  def handle_call({:mark_active, plugin_id}, _from, state) do
    case :ets.lookup(@table, @active_key) do
      [{@active_key, active_ids}] ->
        :ets.insert(@table, {@active_key, MapSet.put(active_ids, plugin_id)})

      [] ->
        :ok
    end

    {:reply, :ok, state}
  end

  def handle_call({:deactivate, plugin_id}, _from, state) do
    case :ets.lookup(@table, @active_key) do
      [{@active_key, active_ids}] ->
        :ets.insert(@table, {@active_key, MapSet.delete(active_ids, plugin_id)})

      [] ->
        :ok
    end

    :ets.delete(@table, {:proxy, plugin_id})

    for {instance_id, _served} <- models_of(plugin_id),
        do: :ets.delete(@table, {:models, instance_id})

    cleared = delete_owned(plugin_id)
    {:reply, {:ok, %{"cleared" => cleared}}, state}
  end

  defp do_put(plugin_id, routes, state) do
    previous =
      @table
      |> :ets.match_object({:_, plugin_id, :_})
      |> Map.new(fn {instance_id, _owner, route} -> {instance_id, route} end)

    {routed, conflicts, changed} =
      Enum.reduce(routes, {[], %{}, []}, fn {instance_id, route}, {routed, conflicts, changed} ->
        case :ets.lookup(@table, instance_id) do
          [{^instance_id, other, _existing}] when other != plugin_id ->
            {routed, Map.put(conflicts, instance_id, "already routed by plugin #{other}"),
             changed}

          [{^instance_id, ^plugin_id, existing}] ->
            :ets.insert(@table, {instance_id, plugin_id, route})
            changed = if existing == route, do: changed, else: [instance_id | changed]
            {[instance_id | routed], conflicts, changed}

          [] ->
            :ets.insert(@table, {instance_id, plugin_id, route})
            {[instance_id | routed], conflicts, [instance_id | changed]}
        end
      end)

    removed =
      for instance_id <- Map.keys(previous), not Map.has_key?(routes, instance_id) do
        delete_route(instance_id)
        instance_id
      end

    result = %{"routed" => Enum.sort(routed), "conflicts" => conflicts}
    changed_ids = Enum.sort(Enum.uniq(changed ++ removed))
    {:reply, {:ok, result, changed_ids}, state}
  end

  defp delete_owned(plugin_id) do
    for {instance_id, ^plugin_id, _route} <- :ets.match_object(@table, {:_, plugin_id, :_}) do
      delete_route(instance_id)
      instance_id
    end
    |> Enum.sort()
  end

  # The models listed for an instance were its route's proxy's.
  defp delete_route(instance_id) do
    :ets.delete(@table, instance_id)
    :ets.delete(@table, {:models, instance_id})
  end

  defp models_of(plugin_id) do
    for {{:models, instance_id}, {^plugin_id, served}} <-
          :ets.match_object(@table, {{:models, :_}, {plugin_id, :_}}),
        into: %{},
        do: {instance_id, served}
  end

  # --- Validation helpers ----------------------------------------------------------------

  defp validate_models(models) do
    Enum.reduce_while(models, {:ok, %{}}, fn
      {id, %{"models" => rows} = served}, {:ok, acc} when is_binary(id) and is_list(rows) ->
        with true <- Enum.all?(rows, &model_row?/1),
             {:ok, env} <- validate_env(id, served["env"]) do
          rows = Enum.map(rows, &Map.take(&1, ["slug", "name", "isLegacy"]))
          {:cont, {:ok, Map.put(acc, id, %{"models" => rows, "env" => env})}}
        else
          false -> {:halt, {:error, "Each model for #{inspect(id)} needs a slug and a name."}}
          {:error, reason} -> {:halt, {:error, reason}}
        end

      {id, _served}, _acc ->
        {:halt, {:error, "Models for #{inspect(id)} must be a map with a models list."}}
    end)
  end

  defp model_row?(%{"slug" => slug, "name" => name}) when is_binary(slug) and is_binary(name),
    do: String.trim(slug) != "" and String.trim(name) != ""

  defp model_row?(_row), do: false

  defp validate_proxy(raw) when is_map(raw) do
    base = Map.get(raw, :base) || Map.get(raw, "base")
    key = Map.get(raw, :key) || Map.get(raw, "key")

    with {:ok, normalized_base} <- validate_proxy_base(base),
         {:ok, normalized_key} <- validate_proxy_key(key) do
      {:ok, %{base: normalized_base, key: normalized_key}}
    end
  end

  defp validate_proxy_base(base) when is_binary(base) do
    trimmed = base |> String.trim() |> String.trim_trailing("/")

    case URI.parse(trimmed) do
      %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, trimmed}

      _ ->
        {:error, "proxy base must be a valid http:// or https:// URL without credentials."}
    end
  end

  defp validate_proxy_base(_other),
    do: {:error, "proxy base must be a valid http:// or https:// URL."}

  defp validate_proxy_key(key) when is_binary(key) do
    cond do
      String.trim(key) == "" -> {:error, "proxy key must be a non-empty string."}
      String.contains?(key, <<0>>) -> {:error, "proxy key cannot contain NUL bytes."}
      true -> {:ok, key}
    end
  end

  defp validate_proxy_key(_other), do: {:error, "proxy key must be a non-empty string."}

  defp validate_instance_id(id) when is_binary(id) do
    trimmed = String.trim(id)

    cond do
      trimmed == "" or trimmed != id ->
        {:error, "Route target #{inspect(id)} must be a non-empty instanceId."}

      String.starts_with?(id, "plugin_") ->
        {:error,
         "Route target #{inspect(id)} is a plugin instance: providerRoutes only targets local or user-owned instances."}

      true ->
        :ok
    end
  end

  defp validate_instance_id(id),
    do: {:error, "Route target #{inspect(id)} must be a non-empty instanceId."}

  defp validate_route(id, raw) when is_map(raw) do
    with {:ok, env} <- validate_env(id, Map.get(raw, "env", %{})),
         {:ok, prepend} <-
           validate_args(id, "prependLaunchArgs", Map.get(raw, "prependLaunchArgs", [])),
         {:ok, append} <-
           validate_args(id, "appendLaunchArgs", Map.get(raw, "appendLaunchArgs", [])),
         {:ok, label} <- validate_optional_string(id, "label", Map.get(raw, "label")),
         {:ok, proxy_base} <-
           validate_optional_string(id, "proxyBase", Map.get(raw, "proxyBase")) do
      route =
        %{
          "env" => env,
          "prependLaunchArgs" => prepend,
          "appendLaunchArgs" => append
        }
        |> maybe_put("label", label)
        |> maybe_put("proxyBase", proxy_base)

      {:ok, route}
    end
  end

  defp validate_route(id, _raw), do: {:error, "Route for #{inspect(id)} must be a map."}

  defp validate_env(_id, nil), do: {:ok, %{}}

  defp validate_env(id, env) when is_map(env) do
    Enum.reduce_while(env, {:ok, %{}}, fn
      {key, value}, {:ok, acc} when is_binary(key) and is_binary(value) ->
        cond do
          String.trim(key) == "" ->
            {:halt, {:error, "Route env for #{inspect(id)} has an empty variable name."}}

          String.length(key) > @max_env_name_len or not Regex.match?(@env_name_regex, key) ->
            {:halt,
             {:error,
              "Route env variable #{inspect(key)} for #{inspect(id)} must be a valid environment variable name."}}

          String.contains?(value, <<0>>) ->
            {:halt,
             {:error,
              "Route env value for #{inspect(key)} on #{inspect(id)} cannot contain NUL bytes."}}

          true ->
            {:cont, {:ok, Map.put(acc, key, value)}}
        end

      {key, _value}, _acc ->
        {:halt,
         {:error,
          "Route env entry #{inspect(key)} for #{inspect(id)} must have string key and string value."}}
    end)
  end

  defp validate_env(id, _env), do: {:error, "Route env for #{inspect(id)} must be a map."}

  defp validate_args(_id, _field, nil), do: {:ok, []}

  defp validate_args(id, field, args) when is_list(args) do
    cond do
      not Enum.all?(args, &is_binary/1) ->
        {:error, "Route #{field} for #{inspect(id)} must be a list of strings."}

      Enum.any?(args, &String.contains?(&1, <<0>>)) ->
        {:error, "Route #{field} for #{inspect(id)} cannot contain NUL bytes."}

      true ->
        {:ok, args}
    end
  end

  defp validate_args(id, field, _args),
    do: {:error, "Route #{field} for #{inspect(id)} must be a list of strings."}

  defp validate_optional_string(_id, _field, nil), do: {:ok, nil}
  defp validate_optional_string(_id, _field, value) when is_binary(value), do: {:ok, value}

  defp validate_optional_string(id, field, _value),
    do: {:error, "Route #{field} for #{inspect(id)} must be a string."}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
