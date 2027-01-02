defmodule HalC2.Settings do
  @moduledoc """
  This MC's `ServerSettings`, kept in `<home>/settings.json` (owner-only, since
  provider environments can hold secrets).

  The MC stores the document; it does not interpret patches. A client applies a
  `server.updateSettings` patch with the shared `applyServerSettingsPatch` to the
  version it read and writes the whole result back with `put/2`, which refuses a
  stale version so concurrent editors retry instead of overwriting each other.
  Watchers (client sockets) get `{:hal_c2_settings, mc, settings}` on every change,
  and `{:hal_c2_providers_changed, mc}` when something else changes the MC's
  provider list (`notify_providers/0`). The watchers outlive a crash of this server
  and a restart of its supervisor (`HalC2.Heir`, the root heir first): the services
  and sockets watching watch once, in their own `init/1`.

  Another process may edit the file too (`mix hal_c2.theme`), so it is checked every
  couple of seconds and a change is pushed to watchers like a `put/2`.

  Reads come from a table the server keeps current, not from a call: nearly every
  service reads settings, and a server slow to answer (a machine deep in swap) would
  otherwise time them all out at once and exhaust the MC's restart budget.

  Sensitive provider variables never stay in the document:
  `HalC2.ProviderSecrets.seal/2` moves them to the secret store on every write, so
  nothing a client reads carries one. So do an MCP connector's sensitive env and
  header values (`HalC2.Mcp.Connectors.seal/2`) and a legacy usage-limit hub's
  management key (`HalC2.UsageLimitSources.seal_keys/2`), and the tokens saved for source
  control hosts and the device hosts (`HalC2.Settings.TokenFiles`).

  The settings that belong to the person rather than the machine
  (`HalC2.Settings.Shared`) follow them across their cluster. Each carries a stamp in
  `<home>/settings-shared.json`, written after settings.json so an MC that knows
  nothing of it reads and writes the document as before. A change made here, by a
  client or in the file, is stamped when it is saved, and one made while the MC was
  down (or ran a version without stamps) when it starts, at the file's time. Members
  send their stamps through `HalC2.Cluster`, and a newer one is saved here like a
  `put/2`: watchers hear of it and the version moves on, so a client writing what it
  read before it is refused as stale.
  """

  use GenServer

  # How long provider changes are gathered into one telling (`notify_providers/0`).
  @providers_burst_ms 200

  alias HalC2.Settings.Shared
  alias HalC2.Devices.HostTokens, as: DeviceHostTokens
  alias HalC2.Settings.TokenFiles
  alias HalC2.SourceControl.HostTokens

  require Logger

  # The watchers, one `{{:sub, pid, ref}, true}` row per subscription: held by the
  # heir while this server starts again, and public so a watch or unwatch in that gap
  # lands in the table the next run claims.
  @watchers __MODULE__.Watchers
  @heir __MODULE__.Heir
  # The root heir first: it outlives a restart of `HalC2.Settings.Supervisor`, which
  # takes `@heir`. Without it (tests, a run upgraded in place before its first restart)
  # `@heir` holds the tables.
  @heirs [HalC2.Heir, @heir]

  # The heir starts first, and a restart of it takes this server with it.
  def child_spec(_) do
    server = %{id: __MODULE__, start: {__MODULE__, :start_link, [nil]}}
    HalC2.Heir.supervise(@heir, server, HalC2.Settings.Supervisor)
  end

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The settings document (`%{}` when never written; clients fill in defaults)."
  def settings, do: elem(get(), 0)

  @doc """
  Whether agents must delegate with HAL-C2's workers because their provider's own
  subagent tool is turned off (`nativeSubagents` is `"hal-c2"`; the default,
  `"provider"`, leaves the tool on). Read when an agent's session starts.
  """
  def hal_c2_subagents?, do: settings()["nativeSubagents"] == "hal-c2"

  @doc """
  Whether a thread's agent is woken when a pull request it links has news
  (`pullRequestWakesEnabled`; on unless turned off). `HalC2.PullRequests.Wakes`
  reads it through `try_get/0` at every check, so a change applies at once and
  an MC without settings cannot read as on.
  """
  def pull_request_wakes?, do: settings()["pullRequestWakesEnabled"] != false

  # The keys a project may override (`ProjectSettingsOverrides`).
  @project_scoped ~w(worktreeCleanup defaultModelSelection defaultRuntimeMode defaultThreadEnvMode
                     newWorktreesStartFromOrigin worktreeSubmodules defaultAutoPull
                     defaultProjectScripts enableAgentBrowserAccess enableAgentDeviceAccess
                     textGenerationModelSelection sourceControlWriterModelSelection
                     sourceControlWritingStyle threadTitleInstructions pullRequestMergeMethod sidebarAutoSettleOnMerge
                     sidebarAutoSettleAfterDays sidebarAutoSettleKeepPullRequests
                     continueThreadsAfterServerUpdate
                     responseStreamingMode projectEnvironment projectEnvironmentFile
                     disabledMcpConnectors agentSandbox agentSandboxAllowedHosts)

  @doc """
  The settings as they apply to one project: its `projectSettingsOverrides` entry
  over the environment's values. A model
  override on a disabled provider falls back to the environment's, and so does a default
  model the user hid, which stays stored for when they show it again.
  """
  def for_project(project_id), do: resolve(settings(), project_id)

  @doc """
  Whether a turn of the project's that a restart cut off is continued: yes, unless the
  user turned "Continue threads after restarts" off. While the settings cannot say, no: a
  turn is not started for a user who may have turned it off.
  """
  def continue_threads?(project_id) do
    case try_get() do
      {:ok, {settings, _version}} ->
        not unreadable?() and
          Map.get(resolve(settings, project_id), "continueThreadsAfterServerUpdate", true) == true

      :unavailable ->
        false
    end
  end

  @doc false
  def resolve(settings, project_id) do
    overrides = get_in(settings, ["projectSettingsOverrides", project_id]) || %{}

    Enum.reduce(overrides, settings, fn {key, value}, acc ->
      cond do
        key not in @project_scoped ->
          acc

        key in ~w(textGenerationModelSelection defaultModelSelection) and is_map(value) and
            not provider_on?(settings, project_id, value["instanceId"]) ->
          acc

        key == "defaultModelSelection" and
            HalC2.Settings.ModelPreferences.hidden?(settings, value) ->
          acc

        true ->
          Map.put(acc, key, value)
      end
    end)
    |> with_project_switches(overrides["providerInstances"])
  end

  # The resolved document says which providers are on for the project where the
  # environment's say lives (`providerInstances.<id>.enabled`, else
  # `providers.<id>.enabled`), so what reads it (text generation) honours the switch.
  defp with_project_switches(settings, %{} = switches) do
    Enum.reduce(switches, settings, fn
      {instance, %{"enabled" => on}}, acc when is_boolean(on) ->
        if is_map(get_in(acc, ["providerInstances", instance])),
          do: put_in(acc, ["providerInstances", instance, "enabled"], on),
          else: deep_put(acc, ["providers", instance, "enabled"], on)

      _, acc ->
        acc
    end)
  end

  defp with_project_switches(settings, _switches), do: settings

  defp deep_put(map, [key], value), do: Map.put(map || %{}, key, value)

  defp deep_put(map, [key | rest], value) do
    map = map || %{}
    inner = if is_map(map[key]), do: map[key], else: %{}
    Map.put(map, key, deep_put(inner, rest, value))
  end

  @doc """
  Whether provider instance `instance` may run turns in project `project_id`. The
  project's own switch (`projectSettingsOverrides.<id>.providerInstances.<instance>.enabled`)
  wins in either direction; without one the environment's applies: the instance's
  `enabled` in `providerInstances`, else its driver's in `providers`. Only a switch set
  to false turns a provider off here; a provider that is off until turned on (the ACP
  agents) is its adapter's to refuse.
  """
  def provider_on?(settings \\ settings(), project_id, instance) do
    case project_switch(settings, project_id, instance) do
      on when is_boolean(on) -> on
      nil -> environment_on?(settings, instance)
    end
  end

  @doc """
  Why a turn on `instance` cannot start in project `project_id`, or nil: the reason a
  refused message or a run that did not start carries.
  """
  def provider_off(settings \\ settings(), project_id, instance) do
    unless provider_on?(settings, project_id, instance) do
      name = HalC2.ThreadMove.provider_name(instance)

      cond do
        refusal = provider_disallowed(settings, instance) ->
          refusal

        project_switch(settings, project_id, instance) == false ->
          "#{name} is turned off for this project. Turn it on in the project's provider settings or pick another provider."

        true ->
          "#{name} is turned off on this MC. Turn it on in provider settings or pick another provider."
      end
    end
  end

  @doc "Why the machine's policy keeps `instance` from running, or nil where it does not."
  def provider_disallowed(settings \\ settings(), instance) do
    driver = map(map(settings["providerInstances"])[instance])["driver"] || instance
    HalC2.ManagedPolicy.Providers.refusal(driver)
  end

  @doc """
  Whether some project turns `instance` on: a provider off on the environment keeps
  being checked and offered for that project's turns.
  """
  def provider_on_in_a_project?(settings \\ settings(), instance) do
    Enum.any?(
      Map.keys(settings["projectSettingsOverrides"] || %{}),
      &(project_switch(settings, &1, instance) == true)
    )
  end

  @doc """
  `HalC2.Environment.providers/0` as they stand for project `project_id`: `enabled` is
  the project's switch where it has one, and one the project turned off says so. What
  an agent in that project may pick a provider from.
  """
  def providers_for(project_id), do: providers_for(project_id, HalC2.Environment.providers())

  @doc "`providers` (`HalC2.Environment.providers/0`, read once) as `providers_for/1` gives them."
  def providers_for(project_id, providers) do
    settings = settings()
    Enum.map(providers, &project_provider(settings, &1, project_id))
  end

  @doc """
  The one reason a switched-off entry from `providers_for/2` cannot run: the
  project's own reason where the project turned it off, else that the instance
  is disabled. nil when the entry is switched on.
  """
  def disabled_reason(%{"enabled" => false, "offForProject" => true, "message" => message})
      when is_binary(message),
      do: message

  def disabled_reason(%{"enabled" => false, "instanceId" => id}),
    do: provider_disallowed(id) || "Provider instance is disabled."

  def disabled_reason(%{"enabled" => false}), do: "Provider instance is disabled."
  def disabled_reason(_provider), do: nil

  defp project_provider(settings, %{"instanceId" => instance} = entry, project_id) do
    case project_switch(settings, project_id, instance) do
      true ->
        Map.put(entry, "enabled", true)

      false ->
        Map.merge(entry, %{
          "enabled" => false,
          "status" => "disabled",
          "message" => provider_off(settings, project_id, instance),
          # Tells a project switch-off from an environment-level one, which reports
          # only that the instance is disabled. Internal: capability and environment
          # answers rebuild their own maps from these entries.
          "offForProject" => true
        })

      nil ->
        entry
    end
  end

  defp project_provider(_settings, entry, _project_id), do: entry

  defp project_switch(_settings, nil, _instance), do: nil

  defp project_switch(settings, project_id, instance) do
    case get_in(settings, ["projectSettingsOverrides", project_id]) do
      %{"providerInstances" => %{} = switches} ->
        case switches[instance] do
          %{"enabled" => on} when is_boolean(on) ->
            on and provider_disallowed(settings, instance) == nil

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp environment_on?(settings, instance), do: switch(settings, instance) != false

  @doc """
  The `enabled` switch settings carry for `instance`: its `providerInstances` entry's,
  else its driver's in `providers`; nil where neither says. `resolve/2` writes a
  project's switch to the same place. One the machine's policy does not allow is off.
  """
  def switch(settings, instance),
    do: if(provider_disallowed(settings, instance), do: false, else: chosen(settings, instance))

  defp chosen(settings, instance) do
    case get_in(settings, ["providerInstances", instance]) do
      %{"enabled" => on} when is_boolean(on) ->
        on

      _ ->
        case get_in(settings, ["providers", instance, "enabled"]) do
          on when is_boolean(on) -> on
          _ -> nil
        end
    end
  end

  @doc """
  The variables set on provider instance `instance` in settings, as a map, merged
  with any active ephemeral plugin route (`HalC2.Plugins.ProviderRoutes`). Route
  overrides win over settings while active without touching `settings.json`. The
  variables that point the provider's aliases at what a plugin's proxy serves
  (`ProviderRoutes.put_models/2`) fill in only what neither says.
  """
  def instance_env(instance, settings \\ settings()) do
    entry = (settings["providerInstances"] || %{})[instance] || %{}
    base = Map.new(HalC2.ProviderSecrets.environment(instance, entry))

    env =
      case HalC2.Plugins.ProviderRoutes.get(instance) do
        %{route: %{"env" => %{} = env}} when map_size(env) > 0 -> Map.merge(base, env)
        _ -> base
      end

    case HalC2.Plugins.ProviderRoutes.models(instance) do
      %{"env" => %{} = aliases} when map_size(aliases) > 0 -> under(aliases, env)
      _ -> env
    end
  end

  # A variable set for the instance also keeps out its companions, whose names extend
  # its own: a model the user chose does not get the name of the proxy's.
  defp under(aliases, env) do
    set = Map.keys(env)

    aliases
    |> Map.reject(fn {name, _value} ->
      name in set or Enum.any?(set, &String.starts_with?(name, &1 <> "_"))
    end)
    |> Map.merge(env)
  end

  @doc """
  A driver setting of provider instance `instance`, such as Codex's `launchArgs`: its
  own `config` value, else its driver's in `providers.<driver>`. A blank string counts
  as unset, and a secret is read back from where it is kept
  (`HalC2.ProviderSecrets.setting/3`).
  """
  def instance_setting(instance, key, settings \\ settings()) do
    entry = get_in(settings, ["providerInstances", instance]) || %{}
    driver = entry["driver"] || instance

    HalC2.ProviderSecrets.setting({:instance, instance}, key, map(entry["config"])[key]) ||
      HalC2.ProviderSecrets.setting(
        {:provider, driver},
        key,
        get_in(settings, ["providers", driver, key])
      )
  end

  @doc """
  The command that runs provider instance `instance`: `default`, with the instance's
  `binaryPath` setting in place of its executable when it has one. A path the user wrote
  as `~/bin/codex` names their home directory, as a shell would.
  """
  def instance_command(instance, [_executable | args] = default) do
    case instance_setting(instance, "binaryPath") do
      nil ->
        default

      path ->
        case String.trim(path) do
          "~" -> [HalC2.Paths.user_home() | args]
          "~/" <> rest -> [Path.join(HalC2.Paths.user_home(), rest) | args]
          path -> [path | args]
        end
    end
  end

  def instance_command(_instance, default), do: default

  @doc "Whether `instance` is `driver`'s built-in instance or one settings add for it."
  def known_instance?(instance, driver),
    do:
      instance == driver or
        match?(%{"driver" => ^driver}, (settings()["providerInstances"] || %{})[instance])

  @doc "The ids of the instances settings add for `driver`, besides its built-in one."
  def instances_of(driver) do
    for {id, %{"driver" => ^driver}} <- Enum.sort(settings()["providerInstances"] || %{}),
        id != driver,
        do: id
  end

  @doc """
  Whether instance `instance` is on: its own `enabled`, else for a built-in instance
  its driver's in `providers.<driver>` (`switch/2`).
  """
  def instance_enabled?(instance, _driver), do: environment_on?(settings(), instance)

  @doc """
  The provider entry of an instance whose `binaryPath` setting names nothing that
  runs, or nil when it has no such setting: a provider that is simply not on this
  machine is not listed, one the user pointed somewhere is, so the path can be fixed.
  """
  def not_installed_entry(instance, driver, name) do
    if path = instance_setting(instance, "binaryPath") do
      %{
        "instanceId" => instance,
        "driver" => driver,
        "enabled" => instance_enabled?(instance, driver),
        "installed" => false,
        "version" => nil,
        "status" => "error",
        "availability" => "available",
        "message" => "#{name} was not found at #{String.trim(path)}.",
        "auth" => %{"status" => "unknown"},
        "checkedAt" => HalC2.Orchestration.Entities.now(),
        "models" => [],
        "slashCommands" => [],
        "skills" => []
      }
    end
  end

  @doc "The settings `instance` has of its own; `%{}` for a `config` that is not a map."
  def instance_config(settings \\ settings(), instance),
    do: map(map(map(settings["providerInstances"])[instance])["config"])

  @doc """
  Why nothing may run on provider instance `instance`: its `config`, or for a built-in
  instance the driver's `providers.<driver>` under it, has a value the fields its
  driver's plugin declares cannot take. nil when it has none. A document written by
  hand or by another version gets here; a client's save is refused first
  (`validate/1`). The reason names the setting, never its value: it may be a secret. A
  sealed secret is judged by the value stored for it, and not at all while that cannot be
  read.
  """
  def config_problem(settings \\ settings(), instance) do
    entry = map(map(settings["providerInstances"])[instance])
    driver = entry["driver"] || instance
    fields = HalC2.Plugins.instance_settings(driver)
    shared = if driver == instance, do: map(map(settings["providers"])[driver]), else: %{}
    own = instance_config(settings, instance)
    scope = &if(is_map_key(own, &1), do: {:instance, instance}, else: {:provider, driver})

    config =
      shared
      |> Map.merge(own)
      # Left empty, a setting is unset.
      |> Map.reject(fn {_key, value} ->
        value == nil or (is_binary(value) and String.trim(value) == "")
      end)
      |> HalC2.ProviderSecrets.unseal_patterned(fields, scope)

    with true <- entry["config"] == nil or is_map(entry["config"]),
         :ok <- HalC2.Plugins.ProviderSettings.validate(fields, config) do
      nil
    else
      false ->
        "Its configuration is invalid: it is not a set of settings. Correct it in the MC's settings file."

      {:error, key, _message} ->
        label = Enum.find_value(fields, key, &(&1["key"] == key && &1["label"]))

        "Its configuration is invalid: the setting \"#{label}\" has a value it cannot take. " <>
          "Correct it in provider settings."
    end
  end

  @doc """
  What makes `settings` unusable, as a `ServerSettingsError`, or `:ok`. The MC keeps
  the document as clients write it, except for an instance id it adds that breaks the
  id rules (`HalC2.ProviderInstanceIds.invalid/1`) and a provider variable no process
  could be given: its name has to be one a shell accepts
  (`ProviderInstanceEnvironmentVariableName`), and a provider instance's
  settings it changes have to fit the fields its driver's plugin declares in its
  manifest (`HalC2.Plugins.ProviderSettings`). A key no manifest declares is kept as
  written, so settings from another version never fail to save. Snooze options it
  changes have to be ones clients read, at least one and no more than eight
  (`HalC2.Settings.SnoozeOptions`). What a write changes is told from `stored`, the
  settings it was made over: a caller that read them earlier passes those, or another
  client's save since could have this one refused where `put/2` would say it is stale.
  """
  def validate(settings, stored \\ settings()) do
    invalid =
      for {id, %{"environment" => variables}} when is_list(variables) <-
            Enum.sort(settings["providerInstances"] || %{}),
          %{"name" => name} when is_binary(name) <- variables,
          String.trim(name) != "",
          not (name =~ ~r/\A[a-zA-Z_][a-zA-Z0-9_]*\z/) or String.length(name) > 128,
          do: {id, name}

    case invalid do
      [] ->
        with :ok <- validate_instance_ids(settings, stored),
             :ok <- validate_provider_settings(settings, stored),
             :ok <- validate_secret_providers(settings, stored),
             :ok <- validate_token_hosts(settings, stored),
             :ok <- validate_offered_hosts(settings, stored),
             :ok <- validate_allowed_hosts(settings, stored),
             :ok <- validate_snooze_options(settings, stored),
             do: validate_temporary_files_folder(settings, stored)

      [{id, name} | _] ->
        {:error,
         %{
           "_tag" => "ServerSettingsError",
           "settingsPath" => path(),
           "operation" => "normalize",
           "providerInstanceId" => id,
           "environmentVariable" => name,
           "message" =>
             "\"#{name}\" is not a valid environment variable name: use letters, digits and " <>
               "underscores, not starting with a digit."
         }}
    end
  end

  # An instance id a write adds has to be one an add would accept
  # (`HalC2.ProviderInstanceIds.invalid/1`); one the MC already holds is the user's to
  # fix, not held against other changes.
  defp validate_instance_ids(settings, stored) do
    held = map(stored["providerInstances"])

    settings["providerInstances"]
    |> map()
    |> Map.keys()
    |> Enum.sort()
    |> Enum.find_value(:ok, fn id ->
      message = not is_map_key(held, id) and HalC2.ProviderInstanceIds.invalid(id)

      message &&
        {:error,
         %{
           "_tag" => "ServerSettingsError",
           "settingsPath" => path(),
           "operation" => "normalize",
           "providerInstanceId" => id,
           "message" => message
         }}
    end)
  end

  # The secret providers a write adds or edits, and the references it adds
  # (`HalC2.SecretProviders.validate/2`).
  defp validate_secret_providers(settings, stored) do
    case HalC2.SecretProviders.validate(HalC2.SecretProviders.store(settings, stored), stored) do
      :ok ->
        :ok

      {:error, message} ->
        {:error,
         %{
           "_tag" => "ServerSettingsError",
           "settingsPath" => path(),
           "operation" => "normalize",
           "message" => message
         }}
    end
  end

  # The source control and device hosts a write changes
  # (`HalC2.SourceControl.HostTokens.validate/2`, `HalC2.Devices.HostTokens.validate/2`).
  defp validate_token_hosts(settings, stored) do
    with :ok <- HostTokens.validate(settings, stored),
         {:error, message} <- DeviceHostTokens.validate(settings, stored) do
      hosts_error(message)
    else
      :ok -> :ok
      {:error, message} -> hosts_error(message)
    end
  end

  defp validate_offered_hosts(settings, stored) do
    with {:error, message} <- HalC2.SourceControl.Offered.validate(settings, stored),
         do: hosts_error(message)
  end

  defp hosts_error(message) do
    {:error,
     %{
       "_tag" => "ServerSettingsError",
       "settingsPath" => path(),
       "operation" => "normalize",
       "message" => message
     }}
  end

  # Each instance's `config`, and each driver's legacy `providers` entry,
  # against the fields that driver's plugin declares. An instance whose
  # driver nobody serves declares nothing and is kept as written. Only the
  # values a write changes are checked: one the MC already holds (saved
  # before its driver declared a pattern, say) is the user's to fix, not
  # held against other changes, as with allowed hosts.
  defp validate_provider_settings(settings, stored) do
    not_settings =
      for {id, %{"config" => config}} when config != nil and not is_map(config) <-
            Enum.sort(map(settings["providerInstances"])),
          map(map(stored["providerInstances"])[id])["config"] != config,
          do: id

    if id = List.first(not_settings),
      do: provider_settings_error(id, "its configuration is not a set of settings"),
      else: validate_provider_configs(settings, stored)
  end

  defp validate_provider_configs(settings, stored) do
    held = Map.new(provider_configs(stored))
    settings = HalC2.ProviderSecrets.restore(settings, stored)

    Enum.find_value(provider_configs(settings), :ok, fn {{_kind, id, driver} = at, config} ->
      unchanged = Map.get(held, at, %{})

      changed =
        Map.reject(config, fn {key, value} -> Map.fetch(unchanged, key) == {:ok, value} end)

      case HalC2.Plugins.ProviderSettings.validate(
             HalC2.Plugins.instance_settings(driver),
             changed
           ) do
        :ok ->
          nil

        {:error, _key, message} ->
          provider_settings_error(id, message)
      end
    end)
  end

  defp provider_settings_error(id, message),
    do:
      {:error,
       %{
         "_tag" => "ServerSettingsError",
         "settingsPath" => path(),
         "operation" => "normalize",
         "providerInstanceId" => id,
         "message" => "Provider instance #{inspect(id)}: #{message}."
       }}

  # Each instance's `config` and each legacy `providers` entry, in order, by
  # where it is and its driver: a held value counts as unchanged only under
  # the same driver.
  defp provider_configs(settings) do
    instances =
      for {id, %{"driver" => driver, "config" => %{} = config}} <-
            Enum.sort(map(settings["providerInstances"])),
          do: {{:instance, id, driver}, config}

    drivers =
      for {driver, %{} = config} <- Enum.sort(map(settings["providers"])),
          do: {{:legacy, driver, driver}, config}

    instances ++ drivers
  end

  defp map(%{} = value), do: value
  defp map(_value), do: %{}

  # An agent sandbox's allowed host that names no host is refused when it is written;
  # one the MC already holds is left for the user to fix, not held against other changes.
  defp validate_allowed_hosts(settings, stored) do
    held = MapSet.new(allowed_hosts(stored))

    settings
    |> allowed_hosts()
    |> Enum.reject(&MapSet.member?(held, &1))
    |> Enum.find_value(:ok, fn entry ->
      case HalC2.AgentSandbox.host_pattern(entry) do
        {:error, reason} ->
          {:error,
           %{
             "_tag" => "ServerSettingsError",
             "settingsPath" => path(),
             "operation" => "normalize",
             "message" => reason
           }}

        _ ->
          nil
      end
    end)
  end

  defp allowed_hosts(settings) do
    overrides = settings["projectSettingsOverrides"]
    projects = if is_map(overrides), do: Map.values(overrides), else: []

    for %{} = scope <- [settings | projects],
        entry <- List.wrap(scope["agentSandboxAllowedHosts"]),
        do: entry
  end

  # Snooze options every client reads are kept to their shape and cap when they change;
  # a list the MC already holds is left for the user to fix.
  defp validate_snooze_options(settings, stored) do
    options = settings["snoozeOptions"]
    message = HalC2.Settings.SnoozeOptions.invalid(options)

    if message == nil or options == stored["snoozeOptions"] do
      :ok
    else
      {:error,
       %{
         "_tag" => "ServerSettingsError",
         "settingsPath" => path(),
         "operation" => "normalize",
         "message" => message
       }}
    end
  end

  # Only a folder being chosen is tried: a disk that is away now must not refuse every
  # other change to settings. `HalC2.Scratch` falls back for as long as it stays away.
  defp validate_temporary_files_folder(settings, stored) do
    folder = temporary_files_folder(settings)
    held = temporary_files_folder(stored)

    cond do
      folder in [nil, "", held] -> :ok
      not is_binary(folder) -> temporary_files_error(folder, ": it must be a path")
      HalC2.Paths.absolute(folder, HalC2.Paths.platform()) == nil -> relative_folder(folder)
      true -> make_folder(folder)
    end
  end

  defp temporary_files_folder(%{"storageCleanup" => %{"temporaryFilesFolder" => folder}}),
    do: folder

  defp temporary_files_folder(_settings), do: nil

  defp relative_folder(folder), do: temporary_files_error(folder, ": it must be an absolute path")

  defp make_folder(folder) do
    HalC2.Paths.mkdir_private!(HalC2.Paths.scratch_dir(folder))
  rescue
    error in File.Error -> temporary_files_error(folder, ": #{:file.format_error(error.reason)}")
  end

  defp temporary_files_error(folder, why) do
    {:error,
     %{
       "_tag" => "ServerSettingsError",
       "settingsPath" => path(),
       "operation" => "normalize",
       "message" => "Temporary files cannot go in #{inspect(folder)}#{why}."
     }}
  end

  @doc """
  Whether settings.json could not be read when the MC started and nothing has replaced
  it since: `settings/0` then says nothing about what the file holds, and something
  that needs a value from it should refuse rather than go on without. A file that
  breaks later does not count, since the MC keeps the last document it read.
  """
  def unreadable? do
    :ets.lookup_element(__MODULE__, :held, 2)
  rescue
    # An MC started without settings (tests, tools) has defaults.
    ArgumentError -> false
  end

  @doc """
  `{settings, version}`, the version being what `put/2` must name. It goes up by one with
  each change, from a number of each run's own, so it says nothing by itself; it is 0 only
  without a settings server, and no server takes a write naming that.
  """
  def get do
    :ets.lookup_element(__MODULE__, :settings, 2)
  rescue
    # An MC started without settings (tests, tools) has defaults.
    ArgumentError -> {%{}, 0}
  end

  @doc """
  `{:ok, {settings, version}}` as `get/0` gives, or `:unavailable` while the
  settings cannot say: no table, so no settings server and no heir holding the last
  one's (between restarts the heir keeps the last settings published). One table
  read, so a caller that must not mistake that for the defaults
  (`HalC2.PullRequests.Wakes`, whose switch defaults to on) fails closed
  instead of checking for the table and racing its going.
  """
  def try_get do
    {:ok, :ets.lookup_element(__MODULE__, :settings, 2)}
  rescue
    ArgumentError -> :unavailable
  end

  @doc """
  Replaces the document if it is still at `version`; returns the new version. A
  `:client` document (a client's, an agent's, any caller's but the plugin host's) keeps
  the MC's `plugins` key (`HalC2.Plugins.Host.seal_records/3`): one that leaves the key
  out keeps the MC's copy, and one that changes it is refused with a
  `ServerSettingsError`. `HalC2.Plugins` writes as the `:host`. A document that changes a
  setting the machine's policy locks is refused with one too, whoever writes it.
  """
  def put(settings, version, writer \\ :client) when writer in [:client, :host],
    do: GenServer.call(__MODULE__, {:put, settings, version, writer})

  def watch(pid, ref \\ nil) do
    GenServer.call(__MODULE__, {:watch, pid, ref})
  catch
    :exit, {:noproc, _} ->
      # Between restarts while the heir still holds `@watchers`: record the
      # subscription so the next run claims and monitors it. If the server
      # registered its name right before the insert, its `init/1` may
      # have run already, so call it once to ensure `pid` is monitored.
      put_watcher(pid, ref)

      if Process.whereis(__MODULE__) != nil do
        try do
          GenServer.call(__MODULE__, {:watch, pid, ref})
        catch
          :exit, {:noproc, _} -> :ok
        end
      else
        :ok
      end
  end

  def unwatch(pid, ref \\ nil) do
    delete_watcher(pid, ref)
    GenServer.cast(__MODULE__, {:unwatch, pid, ref})
  end

  # Without `@watchers` (no settings server and no heir: the MC stopping, or a test
  # running Settings without the root heir and restarting its supervisor) the
  # subscription is dropped silently: `watch/2` still returns `:ok`, as every
  # watcher's subscription is lost with the table.
  defp put_watcher(pid, ref) do
    :ets.insert(@watchers, {{:sub, pid, ref}, true})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp delete_watcher(pid, ref) do
    :ets.delete(@watchers, {:sub, pid, ref})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Saves `fun.(settings)` as one step, whatever the version. `fun` gets the user's own
  document, without the machine's policy (`HalC2.ManagedPolicy`), and is not refused a
  locked setting: the policy still wins wherever the settings are read. Without a running
  settings server (a mix task beside a live MC) it edits settings.json
  directly, keeping keys it does not know; the MC's file check picks it up.
  """
  def update(fun) do
    GenServer.call(__MODULE__, {:update, fun})
  catch
    :exit, {:noproc, _} ->
      path = path()
      file = read_document(path)

      case parse(file) do
        {:ok, settings} ->
          try do
            # Under a name of its own: the MC, or another tool, can be saving too.
            own = ".#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}.hal-c2.tmp"
            path |> stage!(fun.(settings), own) |> commit_waiting!(text_stamp(file))
          rescue
            error in File.Error -> {:error, Exception.message(error)}
          end

        {:error, reason} ->
          {:error,
           "Could not read #{path} (#{inspect(reason)}). Fix or remove it, then run this again."}
      end
  end

  @doc """
  Tells watchers to read the provider list again, such as after a model probe. Calls
  within `@providers_burst_ms` of the first are told once, when it has passed: every
  provider probes at start, and each telling has every client's socket read the list.
  """
  def notify_providers, do: GenServer.cast(__MODULE__, :providers_changed)

  @doc """
  Moves the provider settings that hold a secret in plain text into the secret store. The
  plugin host says when what describes them changed (`HalC2.Plugins`): a plugin from a
  package is not loaded yet when this server starts. One that cannot be moved is tried
  again, less and less often, until none is left.
  """
  def seal_provider_settings, do: GenServer.cast(__MODULE__, :seal_provider_settings)

  @doc """
  Tells watchers what this MC found of its machine changed, so each reads the config again:
  the host's editors or SSH names (`HalC2.HostDiscovery`), or a drive that went below its
  limit or recovered (`HalC2.Drives.low/0`).
  """
  def notify_discovered, do: GenServer.cast(__MODULE__, :discovered)

  @doc "Tells watchers this MC now runs another version (`HalC2.Upgrade`)."
  def notify_upgraded(outcome), do: GenServer.cast(__MODULE__, {:upgraded, outcome})

  @doc "Tells watchers the published themes changed (`HalC2.EnvironmentThemes`)."
  def notify_themes, do: GenServer.cast(__MODULE__, :themes_changed)

  @doc "Tells watchers the usage-limit source snapshots changed (`HalC2.UsageLimitSources`)."
  def notify_usage_limit_sources(sources),
    do: GenServer.cast(__MODULE__, {:usage_limit_sources_changed, sources})

  @doc """
  Changes the entries of keybindings.json with `fun` (`HalC2.Keybindings`), in turn with a
  member's rules arriving, so neither writes over the other. Refused while the file cannot
  be read as a list, which the user is left to repair.
  """
  def edit_keybindings(fun), do: GenServer.call(__MODULE__, {:edit_keybindings, fun})

  @doc """
  The keybinding rules and what is wrong with their file, as this server last took them up
  (`HalC2.Keybindings.config/1`): a client connecting is given what those connected were
  told, whatever the file holds by now. Nil where no settings server has said.
  """
  def keybindings do
    :ets.lookup_element(__MODULE__, :keybindings, 2, nil)
  rescue
    ArgumentError -> nil
  end

  @doc "The stamped records of the shared settings (`HalC2.Settings.Shared`), for members."
  def shared_records do
    :ets.lookup_element(__MODULE__, :shared, 2)
  rescue
    ArgumentError -> %{}
  end

  @doc """
  Takes up the shared-settings records a member sent (`HalC2.Cluster`): each newer than
  this MC's is saved here, and any change is passed on to the members.
  """
  def merge_shared(records), do: GenServer.cast(__MODULE__, {:merge_shared, records})

  # What a write refused because its file changed since it was read says it was doing.
  @changed_meanwhile "replace a file changed meanwhile"
  # How long after a failed try the provider secrets are sealed again, doubled each time
  # up to the second.
  @seal_retry_ms {5_000, 300_000}
  # How often a start reads a document again that someone saved while it was cleaned up.
  @start_tries 5

  @impl true
  def init(nil) do
    path = path()
    shared = read_shared()

    %{settings: settings, held: held, stamp: stamp, document_at: document_at} =
      start_document!(path, shared, @start_tries)

    schedule_check()

    claimed = HalC2.Heir.claim(@heirs, [__MODULE__, @watchers])

    # Readers kept the last run's settings through the gap; this run's replace them.
    if __MODULE__ not in claimed,
      do: :ets.new(__MODULE__, settings_table_options())

    version = first_version()
    publish(settings, version, held)

    # A missing document may be an editor's save half done: the secrets it names stay.
    missing = stamp == {:error, :enoent}
    if not held and not missing, do: TokenFiles.sweep(settings)

    state = %{
      path: path,
      settings: settings,
      version: version,
      watchers: claim_watchers(claimed),
      stamp: stamp,
      gone: false,
      document_at: document_at,
      id: HalC2.Environment.id(),
      shared: shared,
      held: held,
      # Until the first document there is, no settings say which secrets it may name.
      missing: missing,
      keybindings: nil
    }

    state =
      if held or missing or HalC2.ProviderSecrets.sweep(settings, path),
        do: state,
        else: retry_secrets(state)

    {:ok, start_shared(state), {:continue, :watchers}}
  end

  # Where this run's versions start: anywhere, so a write that read an earlier run's
  # document names none of this run's (but by a chance of about one in a billion) and is
  # refused as stale. Random rather than the time, which can be set back, or a count kept on
  # disk, which can be lost or put back; and from `:crypto`, as `:rand` seeds itself by
  # the time. Never 0, which `get/0` answers when there is no server to ask. At most 2^30, so that
  # a client holding it as a 32-bit integer (the desktop's `Settings.version`) can count on.
  defp first_version do
    <<below_2_30::30, _::2>> = :crypto.strong_rand_bytes(4)
    below_2_30 + 1
  end

  # The document this MC starts with, cleaned up and written over what was read of it. One
  # saved by hand meanwhile is read again, up to `tries_left` times, and the secrets taken
  # out of the first go back: a document that names a secret as kept elsewhere means the
  # one that was there, not one from a text the user has just replaced.
  defp start_document!(path, shared, tries_left) do
    file = read_document(path)

    # Until a document that cannot be read can be (`held`), the shared settings stand in
    # for it as their records say: a write meanwhile is then compared with them, not
    # with nothing, which would reset every one of them across the cluster.
    {settings, held} =
      case parse(file) do
        {:ok, settings} ->
          {settings, false}

        {:error, reason} ->
          Logger.warning("ignoring unreadable #{path}: #{inspect(reason)}")
          {Shared.apply(%{}, shared), true}
      end

    # A plugin's record of an instance deleted by hand while the MC was down ends now: a
    # later save starts from the file, and the record would hand the id back.
    sealed = HalC2.Plugins.Host.seal_records(settings, settings, false)
    {settings, records_changed} = {sealed, sealed != settings}
    # A legacy hub key written in plain text (by hand, or before keys were sealed) moves out now.
    unsealed = settings
    {settings, keys_changed, key_pending} = HalC2.UsageLimitSources.seal_keys(settings, %{})

    {settings, secrets_changed, secret_pending} =
      HalC2.ProviderSecrets.seal(settings, settings)

    {settings, fields_changed, fields_pending} =
      HalC2.ProviderSecrets.seal_settings(settings, settings)

    {settings, hosts_changed, host_pending} = HostTokens.seal(settings)
    {settings, devices_changed, device_pending} = DeviceHostTokens.seal(settings)

    # A secret only forgotten leaves the file as the user wrote it.
    sealed_out =
      settings != unsealed and
        (keys_changed or secrets_changed or fields_changed != [] or hosts_changed or
           devices_changed)

    {sealed, connector_secrets} = HalC2.Mcp.Connectors.seal(settings, settings)
    # A value with nowhere to be sealed is dropped from the document without a secret
    # changing: the file must still be rewritten without it.
    connectors_changed =
      connector_secrets != %{} or sealed["mcpConnectors"] != settings["mcpConnectors"]

    settings = sealed

    # Taken before the startup write below replaces the file: what changed while this
    # MC was down is stamped at the time its file changed, not at this restart, or an
    # offline edit would outrank a member's newer one (`start_shared/1`).
    document_at = file_ms(path)

    # One that cannot be read is not written over.
    write? =
      not held and
        (records_changed or sealed_out or connectors_changed)

    pending =
      Enum.reduce(
        [secret_pending, fields_pending, host_pending, device_pending],
        key_pending,
        &Map.merge/2
      )

    replaced = HalC2.Mcp.Connectors.store(connector_secrets)

    try do
      with_secrets(write?, pending, path, fn ->
        if write?, do: path |> stage!(settings) |> commit_waiting!(text_stamp(file))
      end)
    rescue
      error ->
        HalC2.Mcp.Connectors.undo(replaced)

        if match?(%File.Error{action: @changed_meanwhile}, error) and tries_left > 0,
          do: start_document!(path, shared, tries_left - 1),
          else: reraise(error, __STACKTRACE__)
    else
      _ ->
        # One that cannot be read is not taken up (nil), so the check goes on trying it.
        stamp =
          cond do
            held -> nil
            write? -> written_stamp(settings)
            true -> text_stamp(file)
          end

        %{settings: settings, held: held, stamp: stamp, document_at: document_at}
    end
  end

  # Watchers that outlived a crash of this server are told the settings and keybinding
  # rules this run read: either file may have changed while it was down (a hand edit, or
  # a merge that moved the rules into place and crashed before it told anyone), and a
  # write naming a version of the last run's is refused.
  @impl true
  def handle_continue(:watchers, state) do
    if state.watchers != %{} do
      tell_settings(state.watchers, state.settings)
      tell_keybindings(state, state.keybindings.config.rules)
    end

    {:noreply, state}
  end

  defp tell_keybindings(state, rules),
    do: HalC2.Watchers.notify(state.watchers, {:hal_c2_keybindings, node(), rules})

  # The watchers the last run kept (plus any added while it was down), each monitored
  # by this one; none when no heir held them (`claimed`, the tables `init/1` claimed).
  defp claim_watchers(claimed) do
    case claimed -- [__MODULE__] do
      [@watchers] ->
        rows = :ets.tab2list(@watchers)

        # A table carried from before `@watchers` was public is replaced while this
        # server owns it, so `watch/2` and `unwatch/2` can write to it while down.
        recreated? =
          if :ets.info(@watchers, :protection) != :public do
            :ets.delete(@watchers)
            new_watchers_table()
            true
          else
            false
          end

        Enum.reduce(rows, %{}, fn
          {{:sub, pid, ref}, _}, acc ->
            if recreated?, do: :ets.insert(@watchers, {{:sub, pid, ref}, true})
            HalC2.Watchers.add(acc, pid, ref)

          # Legacy `{:watchers, map}` row from before per-subscription rows.
          {:watchers, map}, acc ->
            :ets.delete(@watchers, :watchers)

            Enum.reduce(map, acc, fn {pid, entry}, inner ->
              Enum.reduce(HalC2.Watchers.refs(entry), inner, fn ref, watchers ->
                :ets.insert(@watchers, {{:sub, pid, ref}, true})
                HalC2.Watchers.add(watchers, pid, ref)
              end)
            end)

          _, acc ->
            acc
        end)

      [] ->
        new_watchers_table()
        %{}
    end
  end

  defp new_watchers_table,
    do: :ets.new(@watchers, [:named_table, :public] ++ HalC2.Heir.option(@heirs))

  defp settings_table_options,
    do: [:named_table, :protected, read_concurrency: true] ++ HalC2.Heir.option(@heirs)

  # The records of what changed while this MC was not running, stamped at the time
  # their file changed. A document that cannot be read holds nothing to compare, and
  # until it can be (`held`) nothing a member sends is saved over it. A missing file is
  # a machine starting over, not a reset to tell the members: it forgets its records
  # and learns the shared settings from them. keybindings.json goes by the same three.
  defp start_shared(state) do
    shared =
      cond do
        state.held ->
          state.shared

        not File.exists?(state.path) ->
          Map.drop(state.shared, Shared.document_keys())

        true ->
          local_shared(
            state.shared,
            state.settings,
            Shared.document_keys(),
            state,
            state.document_at
          )
      end

    file = read_keybindings()
    parsed = HalC2.Keybindings.parse(file)
    at = file_ms(HalC2.Keybindings.path())
    shared = keybindings_records(shared, file, parsed, state, at)

    if shared != state.shared, do: write!(shared_path(), shared)
    :ets.insert(__MODULE__, {:shared, shared})
    # Whoever watches already is told in `handle_continue/2`.
    %{state | shared: shared, keybindings: followed(file, parsed)}
  end

  # The path is this MC's own keybindings file.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_keybindings, do: File.read(HalC2.Keybindings.path())

  # `records` as `file`, a read of keybindings.json, has them. One that cannot be used keeps
  # the record it last had.
  defp keybindings_records(records, {:error, :enoent}, _parsed, _state, _at),
    do: Map.delete(records, "keybindings")

  defp keybindings_records(records, _file, {:ok, entries}, state, at) do
    rules = entries |> HalC2.Keybindings.rules() |> keybindings()
    local_shared(records, rules, ["keybindings"], state, at)
  end

  defp keybindings_records(records, _file, {:error, message}, _state, _at) do
    Logger.warning("keybindings not read: #{message}")
    records
  end

  # What this server last took up of keybindings.json (`state.keybindings`): the file by
  # its stamp, and what a client is given of it (`keybindings/0`), published here, so before
  # any watcher is told: a client that watches first and reads then ends on the newest.
  # `doubted` is what the last check found that may be a save half done.
  defp followed(file, parsed) do
    config = HalC2.Keybindings.config(parsed)
    :ets.insert(__MODULE__, {:keybindings, config})
    %{stamp: text_stamp(file), config: config, doubted: nil}
  end

  # Takes `file`, parsed, up as what every client goes by, telling those connected where the
  # rules are not the ones they have.
  defp take_up_keybindings(%{keybindings: last} = state, file, parsed) do
    keybindings = followed(file, parsed)
    rules = keybindings.config.rules
    if rules != last.config.rules, do: tell_keybindings(state, rules)
    %{state | keybindings: keybindings}
  end

  # Takes up a keybindings.json changed since, and answers with what was read, nil for a
  # file that is missing, empty or cannot be used where it was not. That can be an editor
  # halfway through a save, so only a file two checks in a row find so is taken up: missing
  # or empty, the user removed the rules; unusable, there are none until it is repaired.
  defp follow_keybindings(%{keybindings: last} = state, by) do
    file = read_keybindings()
    parsed = HalC2.Keybindings.parse(file)
    doubted = doubted(file, parsed)

    cond do
      text_stamp(file) == last.stamp ->
        {%{state | keybindings: %{last | doubted: nil}}, file}

      doubted != nil and by == :merge ->
        {state, nil}

      doubted != nil and last.doubted != doubted ->
        {%{state | keybindings: %{last | doubted: doubted}}, nil}

      true ->
        shared = keybindings_records(state.shared, file, parsed, state, nil)
        {state |> take_up_keybindings(file, parsed) |> put_shared(shared), file}
    end
  end

  # What makes `file` one an editor may not be done with, the same for two finds of the same
  # kind: half a list grows between two checks. Nil for a list.
  defp doubted(_file, {:error, _message}), do: :unusable
  defp doubted(file, {:ok, _}), do: if(HalC2.Keybindings.blank?(file), do: text_stamp(file))

  # `records` with a local write for each of `units` whose value in `values` is not the
  # one its record holds, stamped now, or at `at` (a file's time) when given.
  defp local_shared(records, values, units, state, at \\ nil) do
    Shared.local(
      records,
      values,
      units,
      Shared.stamp(records, at || System.os_time(:millisecond)),
      state.id
    )
  end

  defp file_ms(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: seconds}} -> seconds * 1000
      _ -> nil
    end
  end

  # A rules file that cannot be read or written fails the edit, not the table every service
  # reads.
  defp edit_keybindings_file(fun) do
    seen = read_keybindings()

    case HalC2.Keybindings.parse(seen) do
      {:ok, entries} ->
        text = HalC2.Keybindings.written(seen, fun.(entries))
        HalC2.Keybindings.path() |> stage!({:text, text}) |> commit_waiting!(text_stamp(seen))
        {:ok, text}

      {:error, message} ->
        {:error, message <> ". Fix or remove it, then save again."}
    end
  rescue
    exception -> {:error, Exception.message(exception)}
  catch
    kind, reason -> {:error, Exception.format_banner(kind, reason)}
  end

  # A member's records are taken up file by file, each all or nothing: its values and their
  # records are written beside themselves before either is moved into place, so a file this
  # MC cannot write lets that part go, not the table every service reads, and the member's
  # next gossip brings it again. A records file left behind its values would have them
  # stamped later as this MC's own edit, over a newer one from another member. The values
  # go only over the file as it was taken up here: one saved by hand since moves nothing
  # either. While a file cannot be used (`follow_keybindings/2`, `follow_document/2`) its
  # part is let go the same way, and the other's is not.
  defp merge_keybindings(state, _theirs, nil), do: state

  defp merge_keybindings(state, theirs, file) do
    merged = Shared.merge(state.shared, theirs)

    with true <- merged != state.shared,
         {:ok, entries} <- HalC2.Keybindings.parse(file) do
      rules = merged["keybindings"]["value"] || []

      if rules == HalC2.Keybindings.rules(entries) do
        put_merged(state, merged, [])
      else
        text = HalC2.Keybindings.written(file, HalC2.Keybindings.place(entries, rules))
        placed = {HalC2.Keybindings.path(), {:text, text}, {:only_over, state.keybindings.stamp}}
        state |> put_merged(merged, [placed]) |> saved_keybindings(text)
      end
    else
      _ -> state
    end
  rescue
    exception -> not_merged(state, exception)
  end

  defp merge_document(state, _theirs, false), do: state

  defp merge_document(state, theirs, true) do
    merged = Shared.merge(state.shared, theirs)
    # Only what the member changed is applied: a value typed by hand that no member could
    # take up (`Shared.local/5`) has no record, and stays.
    newer = Map.filter(merged, fn {unit, record} -> state.shared[unit] != record end)
    settings = Shared.apply(state.settings, newer)

    cond do
      merged == state.shared -> state
      settings == state.settings -> put_merged(state, merged, [])
      true -> save(state, settings, :merge, merged)
    end
  rescue
    exception -> not_merged(state, exception)
  end

  defp not_merged(state, exception) do
    Logger.error("member's shared settings not merged: #{Exception.message(exception)}")
    retry_secrets(state)
  end

  # The records come last, like a save's: a crash in between then reads as a local edit of
  # the new value. Once the values are in place, records that cannot follow are kept and
  # shared as merged (`put_shared/2`): let go, the next check would find the member's value
  # in the file and stamp it as this MC's own edit.
  defp put_merged(state, shared, files) do
    over = if files == [], do: :over_any, else: :over_any_if_it_can
    write_all!(files ++ [{shared_path(), shared, over}])
    tell_shared(state, shared)
  end

  # Takes up `text` once it was written: what was written, not what the file holds by now,
  # which a hand edit can have changed again.
  defp saved_keybindings(state, text) do
    file = {:ok, text}
    take_up_keybindings(state, file, HalC2.Keybindings.parse(file))
  end

  defp keybindings([]), do: %{}
  defp keybindings(rules), do: %{"keybindings" => rules}

  defp shared_path, do: Path.join(HalC2.Paths.config_dir(), "settings-shared.json")

  defp read_shared do
    with {:ok, text} <- File.read(shared_path()),
         {:ok, records} <- JSON.decode(text) do
      Shared.sanitize(records)
    else
      _ -> %{}
    end
  end

  # Saves, publishes and tells the members the records of a local change, after whatever
  # they stamp has been written: a crash in between then reads as a local edit of the
  # new value. A records file that cannot be written fails neither the change nor its
  # stamp: the records are kept and shared as made, and the next records written, or a
  # start, which stamps at the file's time, brings the file up to them.
  defp put_shared(state, shared) when shared == state.shared, do: state

  defp put_shared(state, shared) do
    try do
      write!(shared_path(), shared)
    rescue
      exception -> Logger.error("shared settings not saved: #{Exception.message(exception)}")
    end

    tell_shared(state, shared)
  end

  defp tell_shared(state, shared) do
    :ets.insert(__MODULE__, {:shared, shared})
    HalC2.Cluster.share_settings()
    %{state | shared: shared}
  end

  @doc "The document as settings.json holds it, for tools running beside an MC."
  def saved, do: path() |> read_document() |> parse()

  defp path, do: Path.join(HalC2.Paths.config_dir(), "settings.json")

  # `path` is this MC's own settings file.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_document(path), do: File.read(path)

  # The document `file`, a read of settings.json, holds: none for a missing one. An empty one
  # is no document but a save half done, as is any text cut short.
  defp parse(file) do
    with {:ok, text} <- file,
         {:ok, %{} = settings} <- HalC2.TextJSON.decode_file(text) do
      {:ok, current(settings)}
    else
      {:error, :enoent} -> {:ok, %{}}
      {:ok, _not_an_object} -> {:error, :not_an_object}
      {:error, reason} -> {:error, reason}
    end
  end

  # The document with each value this version retired read as its nearest current one, the
  # projects' overrides too. The file says so at its next save.
  defp current(settings) do
    settings = current_values(settings)

    case settings["projectSettingsOverrides"] do
      %{} = projects ->
        projects =
          Map.new(projects, fn {id, entry} ->
            {id, if(is_map(entry), do: current_values(entry), else: entry)}
          end)

        Map.put(settings, "projectSettingsOverrides", projects)

      _ ->
        settings
    end
  end

  defp current_values(settings),
    do: Map.new(settings, fn {key, value} -> {key, Shared.current_value(key, value)} end)

  defp schedule_check do
    case Application.get_env(:hal_c2, :settings_check_ms, 2_000) do
      nil -> :ok
      ms -> Process.send_after(self(), :check, ms)
    end
  end

  # What a read of a file found: its contents, hashed, or why there are none. Its inode, size
  # and mtime (in whole seconds) miss an editor that rewrites it in place to the same size
  # within the second.
  defp text_stamp({:ok, text}), do: :erlang.md5(text)
  defp text_stamp(error), do: error

  # The same of a file `stage!/2` wrote `data` to.
  defp written_stamp(data),
    do: text_stamp({:ok, data |> JSON.encode_to_iodata!() |> IO.iodata_to_binary()})

  # The part of the `plugins` key a client could mean to change: whether each plugin is
  # on, what it was granted and its settings. The host's records of the instances it
  # added and released (`HalC2.Plugins.Host.seal_records/3`) and of the secret references
  # it keeps are left out: a client's write is sealed to the MC's records anyway, and its
  # copy goes stale on its own writes, as one deleting a plugin's instance ends the
  # plugin's hold on it.
  @records ~w(providerInstances releasedInstances secretReferences)

  defp users_part(%{} = plugins) do
    for {id, config} <- plugins,
        part = if(is_map(config), do: Map.drop(config, @records), else: config),
        part != %{},
        into: %{},
        do: {id, part}
  end

  defp users_part(plugins), do: plugins

  defp put_document(settings, writer, from, state) do
    save = fn disk ->
      {base, disk} = HalC2.ProviderSecrets.marked(settings, state.settings, disk)

      settings
      |> HalC2.Plugins.Host.seal_records(state.settings, writer == :client)
      |> carry_over(base, disk)
      # What the client chose is told from what it had, whatever the file holds by now.
      |> HalC2.ProjectScripts.one_on_settle_in_settings(state.settings)
    end

    handle_call({:update, save}, from, state)
  end

  @impl true
  def handle_call({:put, settings, version, writer}, from, %{version: version} = state) do
    {:reply, reply, state} =
      if writer == :client and Map.has_key?(settings, "plugins") and
           users_part(settings["plugins"]) != users_part(state.settings["plugins"]) do
        {:reply,
         {:error,
          "Plugins change through plugins.enable, plugins.disable and plugins.saveSettings, " <>
            "not the settings document."}, state}
      else
        # Whoever wrote it read the policy's values too: from here it is the user's own.
        case HalC2.ManagedPolicy.written(settings, state.settings) do
          {:ok, settings} -> put_document(settings, writer, from, state)
          {:error, refusal} -> {:reply, {:error, refusal}, state}
        end
      end

    # A client is answered with the error type it knows (`ServerSettingsError`).
    reply =
      with {:error, message} when is_binary(message) <- reply do
        {:error,
         %{
           "_tag" => "ServerSettingsError",
           "settingsPath" => state.path,
           "operation" => "write",
           "message" => message
         }}
      end

    {:reply, reply, state}
  end

  # `fun` is a caller's: a crash in it must not take the table every service reads with it.
  def handle_call({:update, fun}, _from, state),
    do: save_reply(state, fn disk -> fun.(disk) end)

  def handle_call({:put, _settings, _version, _writer}, _from, state),
    do: {:reply, {:error, :stale}, state}

  # A write the release before writers were named queued across an in-place upgrade.
  # The plugin host wrote from its own process then, so that is the host's; every other
  # caller's is a client's.
  def handle_call({:put, settings, version}, {caller, _} = from, state) do
    writer = if caller == Process.whereis(HalC2.Plugins), do: :host, else: :client
    handle_call({:put, settings, version, writer}, from, state)
  end

  def handle_call({:edit_keybindings, fun}, _from, state) do
    case edit_keybindings_file(fun) do
      {:ok, text} ->
        state = saved_keybindings(state, text)
        rules = state.keybindings.config.rules
        shared = local_shared(state.shared, keybindings(rules), ["keybindings"], state)
        {:reply, {:ok, %{"rules" => rules}}, put_shared(state, shared)}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:watch, pid, ref}, _from, state) do
    watchers = HalC2.Watchers.add(state.watchers, pid, ref)
    :ets.insert(@watchers, {{:sub, pid, ref}, true})
    {:reply, :ok, %{state | watchers: watchers}}
  end

  @impl true
  def handle_cast(:providers_changed, %{providers_pending: true} = state),
    do: {:noreply, state}

  def handle_cast(:providers_changed, state) do
    Process.send_after(self(), :providers_changed, @providers_burst_ms)
    {:noreply, Map.put(state, :providers_pending, true)}
  end

  def handle_cast(:seal_provider_settings, state), do: {:noreply, seal_provider_settings(state)}

  # A file edited by hand since is taken up first, so the merge weighs the edit rather than
  # writing over it.
  def handle_cast({:merge_shared, records}, state) do
    {rules, document} = records |> Shared.sanitize() |> Map.split(["keybindings"])
    {state, file} = follow_keybindings(state, :merge)
    state = merge_keybindings(state, rules, file)
    {state, usable?} = follow_document(state, :merge)
    {:noreply, merge_document(state, document, usable?)}
  end

  def handle_cast({:usage_limit_sources_changed, sources}, state) do
    HalC2.Watchers.notify(state.watchers, {:hal_c2_usage_limit_sources, node(), sources})
    {:noreply, state}
  end

  def handle_cast({:upgraded, outcome}, state) do
    HalC2.Watchers.notify(state.watchers, {:hal_c2_upgraded, node(), outcome})
    {:noreply, state}
  end

  def handle_cast(:discovered, state) do
    HalC2.Watchers.notify(state.watchers, {:hal_c2_discovered, node()})
    {:noreply, state}
  end

  def handle_cast(:themes_changed, state) do
    tell_themes(state)
    {:noreply, state}
  end

  def handle_cast({:unwatch, pid, ref}, state) do
    watchers = HalC2.Watchers.remove(state.watchers, pid, ref)
    :ets.delete(@watchers, {:sub, pid, ref})
    {:noreply, %{state | watchers: watchers}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    watchers = HalC2.Watchers.down(state.watchers, ref, pid)
    if watchers != state.watchers, do: :ets.match_delete(@watchers, {{:sub, pid, :_}, :_})
    {:noreply, %{state | watchers: watchers}}
  end

  # The watchers table claimed back from the heir.
  def handle_info({:"ETS-TRANSFER", _table, _from, _data}, state), do: {:noreply, state}

  def handle_info(:providers_changed, state) do
    HalC2.Watchers.notify(state.watchers, {:hal_c2_providers_changed, node()})
    {:noreply, Map.put(state, :providers_pending, false)}
  end

  # Either file changed under the MC: what it says now is taken up.
  def handle_info(:check, state) do
    schedule_check()
    {state, _usable?} = follow_document(state, :check)
    {state, _file} = follow_keybindings(state, :check)
    {:noreply, state}
  end

  def handle_info(:seal_provider_settings, state),
    do: {:noreply, seal_provider_settings(state)}

  # One try at sealing what is still in plain text, and at what a save or a start could not
  # put back or delete (`HalC2.ProviderSecrets.sweep/2`), by the document the MC has: one not
  # taken up yet may name others. It takes the place of the one a failure before it set a
  # timer for (`:seal_retry`, a key a process from an earlier release does not have), so
  # there is never more than one to come.
  defp seal_provider_settings(state) do
    last = Map.get(state, :seal_retry)

    {state, sealed} =
      with {_settings, [_ | _], _pending} <-
             HalC2.ProviderSecrets.seal_settings(state.settings, state.settings),
           {:reply, {:error, reason}, state} <- save_reply(state, & &1) do
        {state, reason}
      else
        {_settings, [], _pending} -> {state, :ok}
        {:reply, {:ok, _version}, state} -> {state, :ok}
      end

    {retry, state} = Map.pop(state, :seal_retry)
    with {timer, _wait} <- retry, do: Process.cancel_timer(timer)
    file = read_document(state.path)

    left =
      cond do
        sealed != :ok -> sealed
        # The save that takes up a document does it.
        state.held or missing?(state) -> nil
        text_stamp(file) != state.stamp -> "settings.json has changed"
        not HalC2.ProviderSecrets.sweep(state.settings, state.path) -> "a file is left"
        true -> nil
      end

    if left do
      {_first, longest} = seal_retry_ms()
      state = retry_secrets(state, last && min(elem(last, 1) * 2, longest))
      {_timer, wait} = state.seal_retry
      Logger.warning("provider secrets are not all in place, trying again in #{wait} ms: #{left}")
      state
    else
      state
    end
  end

  # Sets the timer for the next try, unless one is running.
  defp retry_secrets(state, wait \\ nil) do
    Map.put_new_lazy(state, :seal_retry, fn ->
      wait = wait || elem(seal_retry_ms(), 0)
      {Process.send_after(self(), :seal_provider_settings, wait), wait}
    end)
  end

  defp seal_retry_ms, do: Application.get_env(:hal_c2, :seal_retry_ms, @seal_retry_ms)

  # Takes up a settings.json changed since, and answers whether it is now what `state` holds.
  # One that cannot be read never is taken up, nor written over: the MC runs on with the
  # settings it has until the file is repaired or removed. A missing one may be an editor's
  # save half done, as a missing rules file may (`follow_keybindings/2`), so it is taken up
  # once two checks in a row find it gone. One that cannot be taken up now (its secrets
  # cannot be sealed out of it, or it was saved again meanwhile) is left to the next check.
  defp follow_document(state, by) do
    file = read_document(state.path)
    gone = file == {:error, :enoent}

    cond do
      text_stamp(file) == state.stamp ->
        {%{state | gone: false}, true}

      gone and by == :merge ->
        {state, false}

      gone and not state.gone ->
        {%{state | gone: true}, false}

      true ->
        case parse(file) do
          {:ok, settings} ->
            {take_up_document(%{state | stamp: text_stamp(file), gone: false}, settings), true}

          {:error, _reason} ->
            {%{state | gone: false}, false}
        end
    end
  rescue
    exception ->
      Logger.error("#{state.path} not taken up: #{Exception.message(exception)}")
      {retry_secrets(state), false}
  end

  defp take_up_document(%{held: false, settings: settings} = state, settings), do: state

  # A deleted file is a machine starting over, as at start (`start_shared/1`).
  defp take_up_document(%{stamp: {:error, :enoent}} = state, settings),
    do: save(state, settings, :adopt, Map.drop(state.shared, Shared.document_keys()))

  defp take_up_document(state, settings), do: save(state, settings, :adopt)

  # Saves what `settings.(disk)` returns and replies with the new version, `disk` being the
  # document settings.json holds now, which a hand edit the check has not noticed yet can
  # make differ from the MC's. A file that cannot be read is refused, so the user's text is
  # left for them to repair; so is any document that cannot be built or written, and
  # nothing changes.
  defp save_reply(state, settings) do
    file = read_document(state.path)

    case disk(state, file) do
      {:ok, disk} ->
        settings = HalC2.ProjectScripts.one_on_settle_in_settings(settings.(disk), disk)
        state = save(%{state | stamp: text_stamp(file)}, settings, :save)
        {:reply, {:ok, state.version}, state}

      {:error, reason} ->
        {:reply,
         {:error,
          "Could not read #{state.path} (#{inspect(reason)}). Fix or remove it, then save again."},
         state}
    end
  rescue
    exception -> {:reply, {:error, Exception.message(exception)}, retry_secrets(state)}
  catch
    kind, reason ->
      {:reply, {:error, Exception.format_banner(kind, reason)}, retry_secrets(state)}
  end

  # The document on disk, in `file`. A file that is gone is the MC's document.
  defp disk(state, {:error, :enoent}), do: {:ok, state.settings}
  defp disk(_state, file), do: parse(file)

  # What a client changed from the `base` it read, put on the `disk` document: a hand edit
  # the MC has not noticed yet stays unless the client changed that very setting. Objects
  # all three hold are merged the same way, key by key (`providers.codex` kept beside a
  # client's change to `providers.claude`). A model selection is one value: its options are
  # its model's, so a client's new model takes none the file holds for another.
  defp carry_over(client, base, disk) when disk == base, do: client

  defp carry_over(client, base, disk) do
    for key <- Enum.uniq(Map.keys(client) ++ Map.keys(base)),
        client[key] != base[key],
        reduce: disk do
      acc ->
        case {Map.fetch(client, key), base[key], acc[key]} do
          {{:ok, %{} = value}, %{} = read, %{} = held} when not is_map_key(value, "model") ->
            Map.put(acc, key, carry_over(value, read, held))

          {{:ok, value}, _, _} ->
            Map.put(acc, key, value)

          {:error, _, _} ->
            Map.delete(acc, key)
        end
    end
  end

  # A default that names a theme file written a moment ago (`mix hal_c2.theme`) must
  # not reach a watcher before the theme does, and the two are checked on their own
  # timers, so a change of default reads the themes folder and tells the set first, also
  # when the themes' own check has found it: that notice may still be waiting here.
  defp tell_themes_first(state, settings) do
    keys = ~w(defaultTheme defaultThemeSetAt)

    if Map.take(settings, keys) != Map.take(state.settings, keys), do: tell_themes(state)
  end

  # Always the set as it is now, so an older one never follows a newer one to a watcher.
  defp tell_themes(state) do
    with {:ok, themes} <- HalC2.EnvironmentThemes.refresh(),
         do: HalC2.Watchers.notify(state.watchers, {:hal_c2_themes, node(), themes})
  end

  # Takes `settings` as the MC's document, `state.stamp` being the file they were made from:
  # what is written goes over that and nothing else. An `:adopt` is of the file itself, which
  # is written only where something had to be taken out of it; a `:save` always writes; a
  # `:merge` writes with the records it was made of, both or neither.
  # `shared` is what the records are before this document's shared keys are compared
  # with them: a member's newer records, saved together with the keys they change.
  defp save(state, settings, how, shared \\ nil) do
    settings = current(settings)
    tell_themes_first(state, settings)

    # A record trimmed here is written even when adopting a hand edit: a later save
    # starts from the file (`disk/1`), and a stale record would hand the id back.
    sealed = HalC2.Plugins.Host.seal_records(settings, state.settings, false)
    {settings, records_changed} = {sealed, sealed != settings}

    # Worktrees made at a location the user moved away from stay the MC's own.
    remembered = HalC2.WorktreeLocation.remember(settings, state.settings)
    {settings, locations_changed} = {remembered, remembered != settings}

    # A secret provider's config clients never saw comes back, and what read from a
    # removed one is cleared (`HalC2.SecretProviders.store/2`).
    settings = HalC2.SecretProviders.store(settings, state.settings)
    unsealed = settings
    stored = stored_document(state)

    {settings, keys_changed, key_pending} =
      HalC2.UsageLimitSources.seal_keys(settings, state.settings)

    {settings, secrets_changed, secret_pending} =
      HalC2.ProviderSecrets.seal(settings, stored)

    {settings, fields_changed, fields_pending} =
      HalC2.ProviderSecrets.seal_settings(settings, stored)

    {settings, hosts_changed, host_pending} = HostTokens.seal(settings)
    {settings, devices_changed, device_pending} = DeviceHostTokens.seal(settings)

    # A secret only forgotten leaves the file as the user wrote it.
    sealed_out =
      settings != unsealed and
        (keys_changed or secrets_changed or fields_changed != [] or hosts_changed or
           devices_changed)

    {sealed, connector_secrets} = HalC2.Mcp.Connectors.seal(settings, state.settings)

    connectors_changed =
      connector_secrets != %{} or sealed["mcpConnectors"] != settings["mcpConnectors"]

    settings = sealed

    # The secrets go in first, so the document never names one that is not
    # there, and every one of them — a connector's, a provider variable's, a
    # provider's setting, a host's token, a management key — comes
    # back out if the document cannot be written: the save is refused and what
    # the old document redacts must still read back. One the settings no longer name goes
    # once they are published.
    replaced = HalC2.Mcp.Connectors.store(connector_secrets)

    pending =
      Enum.reduce(
        [secret_pending, fields_pending, host_pending, device_pending],
        key_pending,
        &Map.merge/2
      )

    write? =
      how != :adopt or records_changed or locations_changed or sealed_out or connectors_changed

    shared = local_shared(shared || state.shared, settings, Shared.document_keys(), state)
    file = {state.path, settings, {:only_over, state.stamp}}
    stamp = if write?, do: written_stamp(settings), else: state.stamp

    state =
      try do
        with_secrets(write?, pending, state.path, fn ->
          TokenFiles.replacing(state.settings, settings, how, fn ->
            if how == :merge do
              put_merged(state, shared, [file])
            else
              if write?, do: write_all!([file])
              state
            end
          end)
        end)
      rescue
        exception ->
          HalC2.Mcp.Connectors.undo(replaced)
          reraise exception, __STACKTRACE__
      end

    state = put_shared(state, shared)

    # Published before anything below reacts, so what it reads is the new settings.
    publish(settings, state.version + 1, false)
    TokenFiles.forget(state.settings, settings)
    missing = missing?(state) and stamp == {:error, :enoent}
    swept? = missing or HalC2.ProviderSecrets.sweep(settings, nil)

    # OpenCode read from another server (or from none) is a different inventory.
    server =
      &((get_in(&1, ["providers", "opencode"]) || %{})
        |> Map.take(["serverUrl", "serverPassword"]))

    password_changed = Enum.any?(fields_changed, &match?({_scope, "serverPassword"}, &1))

    if password_changed or server.(settings) != server.(state.settings),
      do: HalC2.Acp.forget("opencode")

    # Pi run from another binary or with other launch arguments is read again.
    pi = &((get_in(&1, ["providers", "pi"]) || %{}) |> Map.take(["binaryPath", "launchArgs"]))
    if pi.(settings) != pi.(state.settings), do: HalC2.Acp.forget("pi")

    muse = &get_in(&1, ["providers", "muse", "binaryPath"])
    if muse.(settings) != muse.(state.settings), do: HalC2.Acp.forget("muse")

    # So is an added instance whose driver, or own or driver's binaryPath, changed
    # (HalC2.Acp.binary_path/1). One removed, or pointed at another registry agent, is
    # a different agent: nothing the old one's sessions set carries over.
    binaries = fn settings ->
      for {id, %{} = entry} <- settings["providerInstances"] || %{}, into: %{} do
        {id,
         {map(entry["config"])["agentId"], entry["driver"], map(entry["config"])["binaryPath"],
          get_in(settings, ["providers", entry["driver"] || id, "binaryPath"])}}
      end
    end

    {old, new} = {binaries.(state.settings), binaries.(settings)}

    for id <- Enum.uniq(Map.keys(old) ++ Map.keys(new)),
        old[id] != new[id] do
      if new[id] == nil or elem(new[id], 0) != elem(old[id] || new[id], 0),
        do: HalC2.Acp.drop(id),
        else: HalC2.Acp.forget(id)
    end

    tell_settings(state.watchers, settings)

    state =
      Map.put(
        %{
          state
          | settings: settings,
            version: state.version + 1,
            stamp: stamp,
            gone: false,
            held: false
        },
        :missing,
        missing
      )

    if swept?, do: state, else: retry_secrets(state)
  end

  # Without a document to write or a secret to store there is nothing to put back.
  defp with_secrets(write?, pending, path, fun) do
    if write? or pending != %{},
      do: HalC2.ProviderSecrets.with_stored(pending, path, fun),
      else: fun.()
  end

  # The document whose secrets are in the store. The settings of an MC that could not read
  # one yet, or found none, do not name them: the first it can read does.
  defp stored_document(state) do
    with true <- state.held or missing?(state),
         {:ok, settings} <- parse(read_document(state.path)) do
      settings
    else
      _ -> state.settings
    end
  end

  # Whether the MC started without a document and there has been none since. A process from
  # an earlier release does not have the key.
  defp missing?(state), do: Map.get(state, :missing, state.stamp == {:error, :enoent})

  # A settings process updated in place by a release upgrade does not run `init/1` again, so one
  # from before shared settings takes up their records here, one from before its
  # watchers were kept in a table makes it, and one from before its settings were kept
  # gives that table an heir. The document it holds may have values this version retired:
  # the next check reads the file again (no `stamp` is its own), and finds the records
  # already saying the same. One from before the check read keybindings.json has told its
  # watchers what the record says, and that check finds whatever changed by hand since.
  @impl true
  def code_change(_old, %{shared: _} = state, _extra) do
    state = %{state | stamp: nil, shared: Shared.sanitize(state.shared)}
    :ets.insert(__MODULE__, {:shared, state.shared})
    :ets.insert(__MODULE__, {:held, state.held})
    :ets.setopts(__MODULE__, HalC2.Heir.option(@heirs))
    told = get_in(state.shared, ["keybindings", "value"]) || []
    config = %{rules: told, issues: []}
    state = Map.put_new(state, :keybindings, %{stamp: nil, config: config, doubted: nil})
    state = Map.put_new(state, :gone, false)
    :ets.insert(__MODULE__, {:keybindings, state.keybindings.config})
    {:ok, keep_watchers_table(state)}
  end

  def code_change(_old, state, _extra) do
    state =
      Map.merge(state, %{
        id: HalC2.Environment.id(),
        shared: read_shared(),
        held: false,
        stamp: nil,
        gone: false,
        keybindings: nil
      })

    :ets.setopts(__MODULE__, HalC2.Heir.option(@heirs))
    {:ok, state |> keep_watchers_table() |> start_shared()}
  end

  defp keep_watchers_table(state) do
    if :ets.whereis(@watchers) != :undefined and :ets.info(@watchers, :protection) != :public do
      :ets.delete(@watchers)
    end

    if :ets.whereis(@watchers) == :undefined, do: new_watchers_table()
    :ets.delete(@watchers, :watchers)

    for {pid, entry} <- state.watchers, ref <- HalC2.Watchers.refs(entry) do
      :ets.insert(@watchers, {{:sub, pid, ref}, true})
    end

    state
  end

  # Everything that leaves this process has the machine's policy laid over it. `state.settings`,
  # the file and what the members share stay the user's own.
  defp publish(settings, version, held) do
    managed = HalC2.ManagedPolicy.overlay(settings)
    :ets.insert(__MODULE__, [{:settings, {managed, version}}, {:held, held}])
  end

  defp tell_settings(watchers, settings) do
    managed = HalC2.ManagedPolicy.overlay(settings)
    HalC2.Watchers.notify(watchers, {:hal_c2_settings, node(), managed})
  end

  # Written to a temporary file and renamed, so a crash never leaves half a file. A
  # settings file that is a symbolic link (into a dotfiles repository) is written where
  # the link leads: the temporary file sits beside that target and replaces it, so the
  # link stays and the save is as atomic as one without a link. The temporary file is
  # `<file>.hal-c2.tmp`, a name that says whose it is: beside a link's target a plain
  # `<file>.tmp` can be the user's own, and staging there would overwrite it.
  defp write!(path, settings), do: path |> stage!(settings) |> commit!()

  # Where a save of `path` lands: the end of its links, as many as Linux follows (40).
  defp target!(path) do
    HalC2.Paths.canonical(path, 40) ||
      raise File.Error, reason: :eloop, action: "write", path: path
  end

  defp stage!(path, settings, suffix \\ ".hal-c2.tmp") do
    path = target!(path)
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> suffix
    File.write!(tmp, file_text(settings))
    File.chmod!(tmp, 0o600)
    {tmp, path}
  end

  # What `stage!/3` writes: a value as JSON, or the text of a file the user writes by hand.
  defp file_text({:text, text}), do: text
  defp file_text(value), do: JSON.encode_to_iodata!(value)

  # Each of `files` written beside itself, then all moved into place in order, so one
  # that cannot be written moves none. Whatever fails, nothing this call wrote is left
  # beside them, and nothing it did not write is removed: a link's target can sit in a
  # dotfiles folder whose other files are the user's.
  # `files` are this MC's own: the settings, shared settings and keybindings files, each
  # with whether it goes over whatever is there, or only over what was read of it, by its
  # `text_stamp/1` (`commit_waiting!/2`), or over whatever is there if it can, which fails
  # nothing once the files before it are in place.
  defp write_all!(files), do: files |> stage_all!([]) |> commit_all!()

  defp stage_all!([], staged), do: Enum.reverse(staged)

  defp stage_all!([{path, data, over} | rest], staged) do
    moves =
      try do
        [{stage!(path, data), over} | staged]
      rescue
        exception ->
          unstage(staged)
          reraise exception, __STACKTRACE__
      end

    stage_all!(rest, moves)
  end

  defp commit_all!([]), do: :ok

  defp commit_all!([{move, over} | rest] = left) do
    try do
      case over do
        :over_any -> commit!(move)
        :over_any_if_it_can -> commit_or_log(move)
        {:only_over, seen} -> commit_waiting!(move, seen)
      end
    rescue
      exception ->
        unstage(left)
        reraise exception, __STACKTRACE__
    end

    commit_all!(rest)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp unstage(moves), do: for({{tmp, _path}, _over} <- moves, do: File.rm(tmp))

  defp commit!({tmp, path}), do: File.rename!(tmp, path)

  # `tmp` is this MC's own staged copy.
  # sobelow_skip ["Traversal.FileModule"]
  defp commit_or_log({tmp, _path} = move) do
    commit!(move)
  rescue
    exception ->
      File.rm(tmp)
      Logger.error("shared settings not saved: #{Exception.message(exception)}")
  end

  # A program holding the file on Windows is waited out (`HalC2.Paths.rename_waiting/3`).
  # A save never writes over a file another program changed since `seen` was read: it fails
  # and leaves theirs. No system compares and renames in one step, so an edit saved between
  # the two, moments apart, is still lost.
  # `path` and `tmp` are this MC's own settings or keybindings file and its staged copy.
  # sobelow_skip ["Traversal.FileModule"]
  defp commit_waiting!({tmp, path}, seen) do
    held = HalC2.Paths.held()

    # A holder can block reads too: that is the hold, not a change.
    unchanged = fn ->
      case path |> File.read() |> text_stamp() do
        ^seen -> :ok
        {:error, reason} -> {:error, if(reason in held, do: reason, else: :changed)}
        _ -> {:error, :changed}
      end
    end

    with {:error, reason} <- HalC2.Paths.rename_waiting(tmp, path, unchanged) do
      File.rm(tmp)

      if reason == :changed,
        do: raise(File.Error, reason: :eexist, action: @changed_meanwhile, path: path),
        else: raise(File.Error, reason: reason, action: "rename", path: path)
    end
  end
end
