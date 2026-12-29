defmodule HalC2.ManagedPolicy.Providers do
  @moduledoc """
  How a policy's limits shape the user's provider instances. `limits.providers.allowedDrivers`
  names the providers that may run. `limits.providers.instances.<driver>` pins what the
  instances of one run and with which variables: `locked` over the user's own, else only
  where the user set nothing. Under `limits.maxRuntimeMode` everything that decides how a
  provider is started is the policy's, or HAL-C2's default where it pins nothing: a wrapper
  binary, a flag, or a config folder with rules of its own would each outrank the mode.

  Like locked settings, this is laid over the settings each time they are published
  (`overlay/2`) and never stored: `written/3` takes it out of what a client writes back.
  """

  alias HalC2.ManagedPolicy
  alias HalC2.ManagedPolicy.Limits

  @pinned ~w(binaryPath launchArgs)

  # The provider settings that stay the user's under a cap, because none decides what is
  # started or where it reads its rules. Any other is the policy's, so a field added to a
  # provider is closed until it is judged (`test/hal_c2/managed_policy/providers_test.exs`).
  @users ~w(agentId apiKey authMethod authMethodId autoCompactWindow customModels distribution
            enabled gcpLocation gcpProject idleCompaction serverPassword setupMode)

  # Settings that start a provider without what a pin sets: HAL-C2's own Codex, a server
  # it does not start, another endpoint.
  @bypasses %{"codex" => ["setupMode"], "cursor" => ["apiEndpoint"], "opencode" => ["serverUrl"]}

  # Settings a provider lists and HAL-C2 starts it without: Cursor runs in HAL-C2's own host.
  # A pin of one would be a limit nothing enforces.
  @unread %{"cursor" => ["binaryPath"]}

  # The variable a provider reads its folder from, and the settings that replace it.
  @homes %{
    "claudeAgent" => {"CLAUDE_CONFIG_DIR", ["homePath"]},
    "codex" => {"CODEX_HOME", ["homePath", "shadowHomePath"]}
  }

  # Built in and on without anyone turning them on; the other built-in ones start off.
  @on_by_default ~w(codex claudeAgent)

  # --- what a policy may say -------------------------------------------------------------

  @doc "`limits.providers`, or why this version cannot enforce it."
  @spec parse(term) :: {:ok, map} | {:error, String.t()}
  def parse(%{} = providers) do
    allowed = Map.get(providers, "allowedDrivers", ["codex"])
    pins = Map.get(providers, "instances", %{})

    with :ok <-
           ManagedPolicy.known(providers, ~w(allowedDrivers instances), "limits.providers"),
         :ok <-
           ManagedPolicy.expect(
             is_list(allowed) and allowed != [],
             "limits.providers.allowedDrivers must be a list of providers"
           ),
         :ok <- each(allowed, &shipped(&1, "allowedDrivers")),
         :ok <-
           ManagedPolicy.expect(is_map(pins), "limits.providers.instances must be an object"),
         :ok <- each(Enum.sort(pins), &pin/1),
         do: {:ok, providers}
  end

  def parse(_providers), do: {:error, "limits.providers must be an object"}

  defp each(list, check), do: Enum.find_value(list, :ok, &with(:ok <- check.(&1), do: nil))

  defp shipped(driver, where) do
    ManagedPolicy.expect(
      driver in drivers(),
      "#{inspect(driver)} in limits.providers.#{where} is not a provider this version of HAL-C2 ships"
    )
  end

  defp pin({driver, pin}) do
    where = "limits.providers.instances.#{driver}"

    with :ok <- shipped(driver, "instances"),
         :ok <- ManagedPolicy.expect(is_map(pin), "#{where} must be an object"),
         :ok <- ManagedPolicy.known(pin, ["locked", "environment" | @pinned], where),
         :ok <-
           ManagedPolicy.expect(
             is_boolean(pin["locked"]),
             "#{where}.locked must be true or false"
           ),
         :ok <- each(@pinned, &pinned_field(&1, pin, driver, where)),
         do: variables(Map.get(pin, "environment", []), "#{where}.environment")
  end

  defp pinned_field(field, pin, _driver, _where) when not is_map_key(pin, field), do: :ok

  defp pinned_field(field, pin, driver, where) do
    with :ok <-
           ManagedPolicy.expect(
             field not in Map.get(@unread, driver, []) and
               Enum.any?(HalC2.Plugins.instance_settings(driver), &(&1["key"] == field)),
             "#{where}.#{field} is not a setting that provider is started with"
           ),
         do:
           ManagedPolicy.expect(
             ManagedPolicy.text?(pin[field]),
             "#{where}.#{field} must be a text"
           )
  end

  defp variables(rows, where) do
    valid? =
      is_list(rows) and
        Enum.all?(rows, fn row ->
          is_map(row) and Enum.sort(Map.keys(row)) == ~w(name value) and
            is_binary(row["name"]) and is_binary(row["value"]) and
            row["name"] =~ ~r/\A[a-zA-Z_][a-zA-Z0-9_]*\z/
        end)

    with :ok <- ManagedPolicy.expect(valid?, "#{where} must be a list of names and values") do
      names = Enum.map(rows, &variable(&1["name"]))
      ManagedPolicy.expect(Enum.uniq(names) == names, "#{where} repeats a variable")
    end
  end

  @doc "The drivers of the providers this version ships, by the MC's own list of them."
  @spec drivers() :: [String.t()]
  def drivers do
    for module <- HalC2.Plugins.Bundled.modules(),
        driver = module.manifest()[:provider][:driver],
        do: to_string(driver)
  end

  # --- what the policy owns --------------------------------------------------------------

  # `config`: the fields that take the pin or the default, never the user's value; `:launch`
  # is all but the user's own. `fill`: those that take the pin where the user set nothing.
  # `variables`: the variables that are the policy's, `:all` or by name.
  defp rule(limits, driver) do
    pin = pin_of(limits, driver)

    cond do
      Limits.max_mode(limits) ->
        bypasses = if pin == %{}, do: [], else: Map.get(@bypasses, driver, [])
        %{pin: pin, config: {:launch, bypasses}, fill: [], variables: :all}

      pin == %{} ->
        nil

      pin["locked"] ->
        fields = for field <- @pinned, is_map_key(pin, field), do: field
        names = Enum.map(rows(pin), &variable(&1["name"]))

        homes =
          case @homes[driver] do
            {home, fields} -> if variable(home) in names, do: fields, else: []
            nil -> []
          end

        %{
          pin: pin,
          config: fields ++ Map.get(@bypasses, driver, []) ++ homes,
          fill: [],
          variables: names
        }

      true ->
        %{pin: pin, config: [], fill: @pinned, variables: []}
    end
  end

  defp pin_of(limits, driver), do: map(map(map(limits["providers"])["instances"])[driver])

  defp owned?(%{config: {:launch, bypasses}}, field),
    do: field not in @users or field in bypasses

  defp owned?(%{config: fields}, field), do: field in fields

  defp owned_variable?(%{variables: :all}, _row), do: true
  defp owned_variable?(%{variables: names}, row), do: variable(row["name"]) in names

  # Windows reads a variable's name in any case.
  defp variable(name) when is_binary(name),
    do: if(match?({:win32, _}, :os.type()), do: String.upcase(name), else: name)

  defp variable(name), do: name

  @doc """
  Whether the policy says how instances of `driver` are started, so nothing a plugin or a
  project adds may change it.
  """
  @spec held?(String.t(), map) :: boolean
  def held?(driver, limits \\ Limits.current()),
    do: Limits.max_mode(limits) != nil or pin_of(limits, driver)["locked"] == true

  @doc "Whether the policy sets `field` of `driver`'s instances, or keeps it at its default."
  @spec locks?(String.t(), String.t()) :: boolean
  def locks?(driver, field) do
    rule = rule(Limits.current(), driver)
    rule != nil and owned?(rule, field)
  end

  @doc """
  The variables a locked pin or a cap sets on `driver`'s instances, for a provider that
  reads its own configuration after its environment.
  """
  @spec held_variables(String.t()) :: %{String.t() => String.t()}
  def held_variables(driver) do
    limits = Limits.current()

    if held?(driver, limits),
      do: Map.new(rows(pin_of(limits, driver)), &{&1["name"], &1["value"]}),
      else: %{}
  end

  @doc "Why no instance of `driver` may run, or nil where the policy allows it."
  @spec refusal(String.t() | nil, map) :: String.t() | nil
  def refusal(driver, limits \\ Limits.current()) do
    allowed = map(limits["providers"])["allowedDrivers"]

    if allowed != nil and driver not in allowed,
      do:
        "#{ManagedPolicy.current().organization}'s policy does not allow the #{name(driver)} provider."
  end

  defp name(driver) do
    Enum.find_value(HalC2.Plugins.Bundled.modules(), driver, fn module ->
      provider = module.manifest()[:provider] || %{}
      if to_string(provider[:driver]) == driver, do: provider[:name]
    end)
  end

  @doc "The part of `HalC2.ManagedPolicy.summary/0` about providers."
  @spec summary(map) :: map
  def summary(limits) do
    locked =
      for driver <- drivers(),
          rule = rule(limits, driver),
          fields = locked_fields(driver, rule),
          fields != [],
          into: %{},
          do: {driver, fields}

    told =
      limits["providers"]
      |> map()
      |> Map.take(["allowedDrivers"])
      |> then(&if locked == %{}, do: &1, else: Map.put(&1, "lockedInstanceFields", locked))

    if told == %{}, do: %{}, else: %{"providers" => told}
  end

  defp locked_fields(driver, rule) do
    config =
      for %{"key" => key} <- HalC2.Plugins.instance_settings(driver),
          owned?(rule, key),
          do: "config." <> key

    variables =
      if rule.variables == :all,
        do: ["environment"],
        else: Enum.map(rule.variables, &("environment." <> &1))

    config ++ variables
  end

  # --- laid over the user's settings -----------------------------------------------------

  @doc """
  `settings` with the policy's say over every instance. A provider's built-in instance
  needs no entry in the settings, so one with a pin is given it.
  """
  @spec overlay(map, map) :: map
  def overlay(settings, limits) do
    pinned =
      for {driver, _pin} <- map(map(limits["providers"])["instances"]),
          driver != "acpRegistry",
          into: %{},
          do: {driver, %{"driver" => driver}}

    shared = map(settings["providers"])
    instances = Map.merge(pinned, map(settings["providerInstances"]))

    settings
    |> put_unless_empty("providers", Map.new(shared, &over_shared(&1, limits)))
    |> put_unless_empty(
      "providerInstances",
      Map.new(instances, fn {id, entry} -> {id, over_instance(id, entry, shared, limits)} end)
    )
  end

  defp put_unless_empty(settings, key, value),
    do: if(value == %{}, do: settings, else: Map.put(settings, key, value))

  # What instances of a driver share holds no pin: each instance has its own.
  defp over_shared({driver, %{} = config}, limits) do
    case rule(limits, driver) do
      nil -> {driver, config}
      rule -> {driver, Map.reject(config, fn {field, _} -> owned?(rule, field) end)}
    end
  end

  defp over_shared(other, _limits), do: other

  defp over_instance(id, %{} = entry, shared, limits) do
    driver = driver(id, entry)

    case rule(limits, driver) do
      nil ->
        entry

      rule ->
        entry
        |> put_over("config", over_config(entry["config"], rule, map(shared[driver])), %{})
        |> put_over("environment", over_rows(rows(entry), rule), [])
    end
  end

  defp over_instance(_id, entry, _shared, _limits), do: entry

  defp put_over(entry, key, empty, empty) when not is_map_key(entry, key), do: entry
  defp put_over(entry, key, value, _empty), do: Map.put(entry, key, value)

  defp over_config(config, rule, shared) do
    config = Map.reject(map(config), fn {field, _} -> owned?(rule, field) end)

    Enum.reduce(@pinned, config, fn field, config ->
      set? = set?(config[field]) or (field in rule.fill and set?(shared[field]))
      if is_map_key(rule.pin, field) and not set?, do: put_pin(config, rule, field), else: config
    end)
  end

  defp put_pin(config, rule, field), do: Map.put(config, field, String.trim(rule.pin[field]))

  defp over_rows(rows, rule) do
    kept = Enum.reject(rows, &owned_variable?(rule, &1))
    names = Enum.map(kept, &variable(&1["name"]))

    kept ++
      for row <- rows(rule.pin),
          variable(row["name"]) not in names,
          do: Map.put(row, "sensitive", false)
  end

  # --- taken out of what is written back -------------------------------------------------

  @doc """
  The user's document to keep for `settings`, written by someone who read the policy over
  `stored`: what the policy set goes and what it hid comes back. `{:error, path, message}`
  when it changes what the policy owns (`message` nil), or turns on a provider the policy
  does not allow.
  """
  @spec written(map, map, map) :: {:ok, map} | {:error, String.t(), String.t() | nil}
  def written(settings, stored, limits) do
    with :ok <- none_turned_on(settings, stored, limits),
         {:ok, shared} <- keep_each(settings, "providers", &keep_shared(&1, &2, stored, limits)),
         {:ok, instances} <-
           keep_each(settings, "providerInstances", &keep_instance(&1, &2, stored, limits)),
         do: {:ok, settings |> Map.merge(shared) |> Map.merge(instances) |> none_added(stored)}
  end

  # A list that held nothing but the policy's entries is not in the user's document.
  defp none_added(settings, stored) do
    Map.reject(settings, fn {key, value} ->
      key in ~w(providers providerInstances) and value == %{} and not is_map_key(stored, key)
    end)
  end

  defp keep_each(settings, key, keep) do
    case settings[key] do
      %{} = entries ->
        Enum.reduce_while(entries, {:ok, %{key => %{}}}, fn {id, entry}, {:ok, kept} ->
          case keep.(id, entry) do
            {:ok, nil} -> {:cont, {:ok, kept}}
            {:ok, entry} -> {:cont, {:ok, put_in(kept, [key, id], entry)}}
            {:error, _path, _message} = error -> {:halt, error}
          end
        end)

      _other ->
        {:ok, %{}}
    end
  end

  defp keep_shared(driver, %{} = config, stored, limits) do
    rule = rule(limits, driver)
    own = map(map(stored["providers"])[driver])

    if rule,
      do: keep_config(config, own, %{}, %{rule | fill: []}, "providers.#{driver}"),
      else: {:ok, config}
  end

  defp keep_shared(_driver, config, _stored, _limits), do: {:ok, config}

  defp keep_instance(id, %{} = entry, stored, limits) do
    driver = driver(id, entry)
    own = map(map(stored["providerInstances"])[id])
    own = if driver(id, own) == driver, do: own, else: %{}
    path = "providerInstances.#{id}"

    with %{} = rule <- rule(limits, driver),
         shared = map(map(stored["providers"])[driver]),
         shown = over_config(own["config"], rule, shared),
         {:ok, config} <-
           keep_config(entry["config"], own["config"], shown, rule, path <> ".config"),
         {:ok, rows} <- keep_rows(rows(entry), rows(own), rule, path <> ".environment") do
      kept =
        entry
        |> put_kept("config", config, own)
        |> put_kept("environment", rows, own)

      # The policy's own entry for a built-in instance, sent back as it was.
      echo? = own == %{} and id == driver and kept == %{"driver" => driver}
      {:ok, if(echo?, do: nil, else: kept)}
    else
      nil -> {:ok, entry}
      error -> error
    end
  end

  defp keep_instance(_id, entry, _stored, _limits), do: {:ok, entry}

  defp put_kept(entry, key, value, own) when value in [%{}, []] and not is_map_key(own, key),
    do: Map.delete(entry, key)

  defp put_kept(entry, key, value, _own), do: Map.put(entry, key, value)

  defp keep_config(config, own, shown, rule, path) do
    config = map(config)
    own = map(own)
    fields = Enum.uniq(Map.keys(config) ++ Map.keys(own))

    Enum.reduce_while(fields, {:ok, config}, fn field, {:ok, kept} ->
      value = config[field]
      unchanged? = value == own[field] or value == shown[field]

      cond do
        owned?(rule, field) and (unchanged? or not set?(value) or default?(field, value)) ->
          {:cont, {:ok, restore(kept, own, field)}}

        owned?(rule, field) ->
          {:halt, {:error, "#{path}.#{field}", nil}}

        field in rule.fill and value == shown[field] ->
          {:cont, {:ok, restore(kept, own, field)}}

        true ->
          {:cont, {:ok, kept}}
      end
    end)
  end

  # A client adding a Codex instance says it is not HAL-C2's own.
  defp default?(field, value), do: field == "setupMode" and value == "existing"

  defp restore(kept, own, field) when is_map_key(own, field), do: Map.put(kept, field, own[field])
  defp restore(kept, _own, field), do: Map.delete(kept, field)

  defp keep_rows(rows, own, rule, path) do
    {owned, users} = Enum.split_with(rows, &owned_variable?(rule, &1))
    known = Enum.map(own ++ over_rows(own, rule), &plain/1)

    case Enum.find(owned, &(plain(&1) not in known)) do
      nil ->
        names = Enum.map(own, &variable(&1["name"]))
        pins = Enum.map(rows(rule.pin), &plain/1)
        # A pin that only filled a gap is not the user's own.
        users = Enum.reject(users, &(plain(&1) in pins and variable(&1["name"]) not in names))
        {:ok, users ++ Enum.filter(own, &owned_variable?(rule, &1))}

      row ->
        {:error, if(rule.variables == :all, do: path, else: "#{path}.#{row["name"]}"), nil}
    end
  end

  defp plain(row) do
    {row["name"], row["value"], row["sensitive"] == true, row["valueRedacted"] == true,
     row["secret"]}
  end

  defp none_turned_on(settings, stored, limits) do
    ids = Map.keys(map(settings["providers"])) ++ Map.keys(map(settings["providerInstances"]))

    newly_on =
      for(id <- ids, on?(settings, id), not on?(stored, id), do: {id, "providerInstances.#{id}"}) ++
        for {project, entry} <- map(settings["projectSettingsOverrides"]),
            own = map(map(map(stored["projectSettingsOverrides"])[project])["providerInstances"]),
            {id, %{"enabled" => true}} <- map(map(entry)["providerInstances"]),
            map(own[id])["enabled"] != true,
            do: {id, "projectSettingsOverrides.#{project}.providerInstances.#{id}"}

    Enum.find_value(newly_on, :ok, fn {id, path} ->
      message = refusal(driver(id, map(settings["providerInstances"])[id]), limits)
      message && {:error, path, message}
    end)
  end

  # As the user has it, whatever the policy makes of it (`HalC2.Settings.switch/2`).
  defp on?(settings, id) do
    entry = map(settings["providerInstances"])[id]
    built_in? = driver(id, entry) == id
    default = if built_in?, do: id in @on_by_default, else: is_map(entry)

    [map(entry)["enabled"], map(map(settings["providers"])[id])["enabled"], default]
    |> Enum.find(&is_boolean/1)
  end

  defp driver(id, entry), do: map(entry)["driver"] || id

  defp rows(entry), do: Enum.filter(List.wrap(entry["environment"]), &is_map/1)

  defp set?(value), do: value not in [nil, "", []]

  defp map(%{} = map), do: map
  defp map(_other), do: %{}
end
