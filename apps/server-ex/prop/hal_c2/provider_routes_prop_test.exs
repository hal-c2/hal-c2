defmodule HalC2.ProviderRoutesPropTest do
  @moduledoc """
  Stateful property test for ephemeral plugin provider routes
  (`HalC2.Plugins.ProviderRoutes` and `HalC2.Plugins.Host.provider_routes/3`).

  Commands install/update plugins with or without `providers:configure`,
  uninstall them, enable/disable them, atomically `put` sets of local target
  routes (including overlapping targets between plugins), `putModels` what their
  proxies serve for such targets, `clear` routes, `list` routes, and restart
  `HalC2.Plugins.ProviderRoutes` (simulating an MC restart).

  After every step, the real ETS table, `Host.provider_routes/3`, `Settings.instance_env/1`,
  and `settings.json` must agree with the model:
  - only plugins that are installed, enabled, and granted `providers:configure`
    own active routes;
  - no plugin can steal or overwrite a target already routed by another plugin;
  - `put` atomically replaces only the caller's own routes;
  - models are listed only for an instance their plugin routes, the last set given in
    place of the one before, and go when that route does; their variables reach the
    instance only where neither the user nor the route says otherwise;
  - `settings.json` never receives any route env or launch args (the user's
    `providerInstances` and `providers` stay byte-for-byte untouched).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Plugins
  alias HalC2.Plugins.Host
  alias HalC2.Plugins.ProviderRoutes
  alias HalC2.Settings

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @ids ["alpha", "beta"]
  @targets ["claudeAgent", "codex", "opencode", "claude-work"]
  @permission "providers:configure"
  @user_instances %{
    "claude-work" => %{
      "driver" => "claudeAgent",
      "displayName" => "Claude Work",
      "enabled" => true,
      "environment" => [%{"name" => "ANTHROPIC_API_KEY", "value" => "sk-user-secret"}]
    }
  }

  setup do
    saved =
      for key <- [:bundled_plugins, :bundled_packages, :settings_check_ms],
          do: {key, Application.fetch_env(:hal_c2, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)
  end

  property "ephemeral provider routes respect ownership, lifecycle cleanup, and never touch settings.json",
    numtests: HalC2.Prop.numtests(300),
    max_size: 200 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            problems = Process.get({__MODULE__, :problems})
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(
              IO.puts("""
              #{HalC2.Prop.report(cmds, history, state, result)}
              Mismatches:
              #{inspect(problems, pretty: true, limit: :infinity)}
              """)
            )
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    Process.delete({__MODULE__, :problems})
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages, [])
    HalC2.Prop.scratch_home("provider-routes")
    File.mkdir_p!(plugins_dir())
    HalC2.Prop.start_services([Settings, ProviderRoutes, Plugins])
    sync()
    Settings.update(&Map.put(&1, "providerInstances", @user_instances))
    sync()
  end

  # --- model ------------------------------------------------------------------

  def initial_state do
    %{
      plugins:
        Map.new(@ids, &{&1, %{installed: false, asks: false, enabled: false, granted: false}}),
      routes: %{},
      models: %{},
      version: 1
    }
  end

  # Mostly the next step for a plugin, so a run soon has active plugins with routes and
  # models to lose; any plugin now and then, for the refusals.
  def command(state) do
    id = elements(@ids)
    asks = frequency([{4, true}, {1, false}])
    startable = prefer(state, &(&1.installed and &1.asks and not active?(&1)))
    active = prefer(state, &active?/1)

    frequency([
      {3,
       {:call, __MODULE__, :install, [prefer(state, &(not &1.installed)), asks, state.version]}},
      {1, {:call, __MODULE__, :uninstall, [id]}},
      {5, {:call, __MODULE__, :enable, [startable]}},
      {1, {:call, __MODULE__, :disable, [id]}},
      {6,
       {:call, __MODULE__, :put_routes,
        [active, target_subset(), elements(["http://127.0.0.1:8317", "http://127.0.0.1:9000"])]}},
      {5,
       {:call, __MODULE__, :put_models,
        [active, target_subset(), elements(["claude-opus-5-5", "claude-opus-5-6"])]}},
      {2, {:call, __MODULE__, :clear_routes, [id]}},
      {2, {:call, __MODULE__, :list_routes, [id]}},
      {1, {:call, __MODULE__, :restart_routes, []}}
    ])
  end

  defp prefer(state, wanted?) do
    case for {id, plugin} <- state.plugins, wanted?.(plugin), do: id do
      [] -> elements(@ids)
      ids -> frequency([{5, elements(ids)}, {1, elements(@ids)}])
    end
  end

  defp target_subset do
    let list <- list(elements(@targets)) do
      Enum.uniq(list)
    end
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :install, [id, asks, version]}) do
    # Installing a new revision stops the running plugin first, clearing its ephemeral routes.
    state
    |> update_plugin(id, fn plugin ->
      %{plugin | installed: true, asks: asks, granted: plugin.granted and asks}
    end)
    |> Map.put(:version, version + 1)
    |> Map.update!(:routes, &Map.reject(&1, fn {_t, %{plugin_id: owner}} -> owner == id end))
    |> settle()
  end

  def next_state(state, _result, {:call, _, :uninstall, [id]}) do
    state
    |> update_plugin(id, &%{&1 | installed: false})
    |> settle()
  end

  def next_state(state, _result, {:call, _, :enable, [id]}) do
    if state.plugins[id].installed do
      state
      |> update_plugin(id, &%{&1 | enabled: true, granted: &1.asks})
      |> settle()
    else
      state
    end
  end

  def next_state(state, _result, {:call, _, :disable, [id]}) do
    if state.plugins[id].installed do
      state
      |> update_plugin(id, &%{&1 | enabled: false})
      |> settle()
    else
      state
    end
  end

  def next_state(state, _result, {:call, _, :put_routes, [id, targets, proxy_base]}) do
    if active?(state.plugins[id]) do
      # Drop previous routes owned by `id` that are not in `targets`
      kept_others =
        Map.reject(state.routes, fn {target, %{plugin_id: owner}} ->
          owner == id and target not in targets
        end)

      updated =
        Enum.reduce(targets, kept_others, fn target, acc ->
          case Map.get(acc, target) do
            %{plugin_id: other} when other != id ->
              acc

            _ ->
              Map.put(acc, target, %{plugin_id: id, route: route_for(id, proxy_base)})
          end
        end)

      %{state | routes: updated} |> settle()
    else
      state
    end
  end

  def next_state(state, _result, {:call, _, :put_models, [id, targets, opus]}) do
    if active?(state.plugins[id]) do
      others = Map.reject(state.models, fn {_t, %{plugin_id: owner}} -> owner == id end)
      listed = Map.new(routed(state, id, targets), &{&1, %{plugin_id: id, served: served(opus)}})
      %{state | models: Map.merge(others, listed)}
    else
      state
    end
  end

  def next_state(state, _result, {:call, _, :clear_routes, [id]}) do
    if permitted?(state, id) do
      %{state | routes: Map.reject(state.routes, fn {_t, %{plugin_id: owner}} -> owner == id end)}
      |> settle()
    else
      state
    end
  end

  def next_state(state, _result, {:call, _, :list_routes, _args}), do: state

  def next_state(state, _result, {:call, _, :restart_routes, []}) do
    %{state | routes: %{}, models: %{}}
  end

  def postcondition(state, {:call, _, :put_routes, [id, targets, proxy_base]} = call, result) do
    expected_result =
      if active?(state.plugins[id]) do
        {routed, conflicts} =
          Enum.reduce(targets, {[], %{}}, fn target, {r, c} ->
            case Map.get(state.routes, target) do
              %{plugin_id: other} when other != id ->
                {r, Map.put(c, target, "already routed by plugin #{other}")}

              _ ->
                {[target | r], c}
            end
          end)

        {:ok, %{"routed" => Enum.sort(routed), "conflicts" => conflicts}}
      else
        :error
      end

    ok_result =
      case expected_result do
        :error -> match?({:error, _}, result)
        expected -> result == expected
      end

    next = next_state(state, result, call)
    ok_result and check_invariants(next, {:put_routes, id, targets, proxy_base, result})
  end

  def postcondition(state, {:call, _, :put_models, [id, targets, _opus]} = call, result) do
    ok_result =
      if active?(state.plugins[id]) do
        result == {:ok, %{"listed" => Enum.sort(routed(state, id, targets))}}
      else
        match?({:error, _}, result)
      end

    next = next_state(state, result, call)
    ok_result and check_invariants(next, {:put_models, id, targets, result})
  end

  def postcondition(state, {:call, _, :clear_routes, [id]} = call, result) do
    expected_cleared =
      for {target, %{plugin_id: ^id}} <- state.routes, do: target

    ok_result =
      if permitted?(state, id) do
        result == {:ok, %{"cleared" => Enum.sort(expected_cleared)}}
      else
        match?({:error, _}, result)
      end

    next = next_state(state, result, call)
    ok_result and check_invariants(next, {:clear_routes, id, result})
  end

  def postcondition(state, {:call, _, :list_routes, [id]} = call, result) do
    expected =
      for {target, %{plugin_id: ^id, route: route}} <- state.routes,
          into: %{},
          do: {target, route}

    ok_result =
      if permitted?(state, id) do
        result == {:ok, %{"routes" => expected}}
      else
        match?({:error, _}, result)
      end

    next = next_state(state, result, call)
    ok_result and check_invariants(next, {:list_routes, id, result})
  end

  def postcondition(state, call, result) do
    next = next_state(state, result, call)
    check_invariants(next, {call, result})
  end

  defp check_invariants(state, context) do
    actual_routes = ProviderRoutes.all()
    saved_instances = (Settings.settings() || %{})["providerInstances"] || %{}
    claude_work_env = Settings.instance_env("claude-work")

    expected_claude_work_env =
      case Map.get(state.routes, "claude-work") do
        %{route: %{"env" => env}} ->
          Map.merge(%{"ANTHROPIC_API_KEY" => "sk-user-secret"}, env)

        nil ->
          %{"ANTHROPIC_API_KEY" => "sk-user-secret"}
      end

    expected_claude_work_env =
      case Map.get(state.models, "claude-work") do
        %{served: %{"env" => aliases}} -> Map.merge(aliases, expected_claude_work_env)
        nil -> expected_claude_work_env
      end

    actual_models =
      for target <- @targets, served = ProviderRoutes.models(target), into: %{} do
        {target, served}
      end

    expected_models =
      Map.new(state.models, fn {target, %{served: served}} -> {target, served} end)

    problems =
      []
      |> maybe_add(actual_routes != state.routes, {:routes_mismatch, actual_routes, state.routes})
      |> maybe_add(
        actual_models != expected_models,
        {:models_mismatch, actual_models, expected_models}
      )
      |> maybe_add(
        saved_instances != @user_instances,
        {:settings_mutated, saved_instances, @user_instances}
      )
      |> maybe_add(
        claude_work_env != expected_claude_work_env,
        {:env_mismatch, claude_work_env, expected_claude_work_env}
      )

    if problems == [] do
      true
    else
      Process.put({__MODULE__, :problems}, %{context: context, problems: problems})
      false
    end
  end

  defp maybe_add(list, false, _item), do: list
  defp maybe_add(list, true, item), do: [item | list]

  # --- commands ---------------------------------------------------------------

  def install(id, asks, version) do
    dir = Path.join(plugins_dir(), id)
    File.rm_rf!(dir)
    File.mkdir_p!(Path.join(dir, "mc"))
    permissions = if asks, do: [@permission, "threads:read"], else: ["threads:read"]

    manifest = %{
      "id" => id,
      "name" => "Prop #{id}",
      "version" => "1.0.#{version}",
      "apiVersion" => 1,
      "description" => "Prop test plugin #{id}",
      "permissions" => for(p <- permissions, do: %{"id" => p, "reason" => "The property."})
    }

    File.write!(Path.join(dir, "plugin.json"), JSON.encode!(manifest))

    File.write!(Path.join(dir, "mc/prop.ex"), """
    defmodule HalC2PluginProp.ProviderRoutes#{Macro.camelize(id)} do
      @behaviour HalC2.Plugins.Extension
      @impl true
      def call(_method, _input, _context), do: {:ok, %{}}
    end
    """)

    Plugins.rescan()
    sync()
  end

  def uninstall(id) do
    File.rm_rf!(Path.join(plugins_dir(), id))
    Plugins.rescan()
    sync()
  end

  def enable(id) do
    asked =
      case File.read(Path.join([plugins_dir(), id, "plugin.json"])) do
        {:ok, json} -> for %{"id" => p} <- JSON.decode!(json)["permissions"], do: p
        _ -> []
      end

    res = Plugins.handle("enable", %{"id" => id, "acceptPermissions" => asked})
    sync()
    res
  end

  def disable(id) do
    res = Plugins.handle("disable", %{"id" => id})
    sync()
    res
  end

  def put_routes(id, targets, proxy_base) do
    routes = Map.new(targets, &{&1, route_for(id, proxy_base)})
    Host.provider_routes(id, "put", %{"routes" => routes})
  end

  def put_models(id, targets, opus),
    do:
      Host.provider_routes(id, "putModels", %{"models" => Map.new(targets, &{&1, served(opus)})})

  def clear_routes(id), do: Host.provider_routes(id, "clear")
  def list_routes(id), do: Host.provider_routes(id, "list")

  def restart_routes do
    sup = Process.get({HalC2.Prop, :services})
    :ok = Supervisor.terminate_child(sup, ProviderRoutes)
    {:ok, _} = Supervisor.restart_child(sup, ProviderRoutes)
    # ProviderRoutes automatically fails closed and casts :sync_provider_routes to Plugins.
    sync()
  end

  # --- helpers ----------------------------------------------------------------

  defp route_for(id, proxy_base) do
    %{
      "env" => %{
        "ANTHROPIC_BASE_URL" => proxy_base,
        "ANTHROPIC_API_KEY" => "",
        "ROUTE_OWNER" => id
      },
      "prependLaunchArgs" => ["-c", "owner=#{id}"],
      "appendLaunchArgs" => [],
      "label" => "Route #{id}",
      "proxyBase" => proxy_base
    }
  end

  # The API key is the user's or the route's, so this one never reaches an instance.
  defp served(opus) do
    %{
      "models" => [%{"slug" => opus, "name" => "Opus", "isLegacy" => false}],
      "env" => %{"ANTHROPIC_DEFAULT_OPUS_MODEL" => opus, "ANTHROPIC_API_KEY" => "served"}
    }
  end

  defp routed(state, id, targets),
    do: Enum.filter(targets, &match?(%{plugin_id: ^id}, state.routes[&1]))

  defp plugins_dir, do: Path.join(HalC2.Paths.data_dir(), "plugins")

  defp sync do
    _ = :sys.get_state(Plugins)
    :ok
  end

  defp update_plugin(state, id, fun), do: update_in(state, [:plugins, id], fun)

  defp active?(plugin), do: plugin.installed and plugin.enabled and plugin.granted

  defp permitted?(state, id), do: state.plugins[id].granted

  defp settle(state) do
    keep =
      for {id, plugin} <- state.plugins, active?(plugin), into: MapSet.new(), do: id

    routes =
      Map.filter(state.routes, fn {_t, %{plugin_id: owner}} -> MapSet.member?(keep, owner) end)

    models =
      Map.filter(state.models, fn {target, %{plugin_id: owner}} ->
        match?(%{plugin_id: ^owner}, routes[target])
      end)

    %{state | routes: routes, models: models}
  end
end
