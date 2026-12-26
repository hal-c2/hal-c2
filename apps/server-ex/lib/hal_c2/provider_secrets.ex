defmodule HalC2.ProviderSecrets do
  @moduledoc """
  Sensitive provider environment variables (`providerInstances[id].environment` entries
  with `"sensitive": true`) live in the secret store, not the settings document. An
  earlier install kept them under the same `provider-env-<id>-<name>` secret names, so
  a home it wrote reads the same.

  On every write `seal/2` moves a sensitive value out and leaves
  `%{"value" => "", "valueRedacted" => true}` in its place; a client that sends a
  redacted entry back means "keep what is stored". A redacted entry whose name has
  nothing stored (a renamed variable) is saved empty and unredacted, never as a secret
  that is not there. A variable made plain, emptied or dropped forgets its secret, but
  not while another row of the same name keeps it.
  `value/2` reads one back for the agent's environment.

  A provider's own setting that holds a secret (in `providers.<driver>` or an instance's
  `config`), such as Antigravity's `apiKey`, is sealed the same way by `seal_settings/2`,
  leaving `"••••••"` in its place; sending the marker back keeps it, and `setting/3` reads
  it back. The provider's description of its settings says which hold one
  (`HalC2.Plugins.ProviderSettings.secret?/2`), and one sealed already stays so while
  nothing describes it.
  """

  alias HalC2.Plugins.ProviderSettings

  @marker "••••••"

  @doc """
  The settings to store for `next`, given the stored `current`, whether a secret
  changed (which the stored document alone cannot show), and the secret-file
  changes that sealing calls for (`%{path => value | nil}`, nil forgets). Sealing
  itself writes no secret: `store/1` applies the changes, so a save the settings
  document then refuses can put every secret back (`with_stored/2`).
  """
  def seal(next, current) do
    instances = next["providerInstances"]

    {sealed, {changed, kept, pending}} =
      if is_map(instances) do
        Enum.map_reduce(instances, {false, MapSet.new(), %{}}, fn {id, instance}, acc ->
          seal_instance(id, instance, current, acc)
        end)
      else
        {[], {false, MapSet.new(), %{}}}
      end

    # Secrets of variables that are gone, or no longer sensitive.
    {changed, pending} =
      for {id, %{} = instance} <- current["providerInstances"] || %{},
          %{"name" => name, "sensitive" => true} <- List.wrap(instance["environment"]),
          is_binary(name),
          not MapSet.member?(kept, {id, name}),
          reduce: {changed, pending} do
        {changed, pending} ->
          {pending, existed} = pend_remove(pending, path(id, name))
          {existed or changed, pending}
      end

    settings =
      if is_map(instances), do: Map.put(next, "providerInstances", Map.new(sealed)), else: next

    {settings, changed, pending}
  end

  @doc """
  Applies pending secret-file changes (from `seal/2`, `seal_settings/2`,
  `HalC2.UsageLimitSources.seal_keys/2` or
  `HalC2.SourceControl.HostTokens.seal/2`) and returns what they replaced,
  for `undo/1`. A change that fails undoes the ones before it and raises.
  """
  # Every pending path comes from `path/2`, `setting_path/2`,
  # `HalC2.UsageLimitSources`' `key_path/1` or `HalC2.SourceControl.HostTokens`'
  # `path/2`: a fixed name with base64 parts under the data directory's secrets.
  # sobelow_skip ["Traversal.FileModule"]
  def store(pending) do
    Enum.reduce(pending, %{}, fn {path, value}, replaced ->
      old =
        case File.read(path) do
          {:ok, held} -> held
          _ -> nil
        end

      if old == value do
        replaced
      else
        try do
          apply_file(path, value)
        rescue
          error ->
            undo(replaced)
            reraise error, __STACKTRACE__
        end

        Map.put(replaced, path, old)
      end
    end)
  end

  @doc """
  Puts back what `store/1` replaced, as far as the files allow: one that
  cannot be put back is left, so a broken store fails the save instead of
  looping.
  """
  def undo(replaced) do
    for {path, value} <- replaced do
      try do
        apply_file(path, value)
      rescue
        _ -> :error
      end
    end

    :ok
  end

  @doc """
  Stores `pending`, runs `fun`, and puts every secret back if it raises: the
  settings save is all-or-nothing for secrets.
  """
  def with_stored(pending, fun) do
    replaced = store(pending)

    try do
      fun.()
    rescue
      exception ->
        undo(replaced)
        reraise exception, __STACKTRACE__
    end
  end

  defp apply_file(path, nil), do: File.rm(path)
  defp apply_file(path, value), do: write_file(path, value)

  # Queues forgetting the secret at `path`; whether one is held there now.
  defp pend_remove(pending, path), do: {Map.put(pending, path, nil), File.exists?(path)}

  @doc "A sealed variable's value, or \"\"."
  def value(instance, name) do
    case File.read(path(instance, name)) do
      {:ok, value} -> value
      _ -> ""
    end
  end

  @doc """
  An instance's variables as `{name, value}` pairs, sealed ones read back. One that
  reads from a secret provider has the value `HalC2.SecretResolver` holds, and is left
  out while none is: a process given it keeps the value it inherits, not an empty one.
  An empty row does not blank a variable another row of its name sets.
  """
  def environment(instance, entry) do
    pairs = pairs(instance, entry)
    set = for {name, value} when value != "" <- pairs, into: MapSet.new(), do: name
    Enum.reject(pairs, fn {name, value} -> value == "" and name in set end)
  end

  defp pairs(instance, entry) do
    for %{"name" => name} = variable <- List.wrap(entry["environment"]), is_binary(name) do
      cond do
        HalC2.SecretProviders.reference?(variable["secret"]) ->
          {name, HalC2.SecretResolver.value(variable["secret"])}

        variable["sensitive"] == true and variable["valueRedacted"] == true ->
          {name, value(instance, name)}

        true ->
          {name, variable["value"]}
      end
    end
    |> Enum.filter(fn {_name, value} -> is_binary(value) end)
  end

  @doc """
  The secret values the instances of `driver` hold, in their settings (`fields` describes
  them, as `HalC2.Plugins.ProviderSettings.wire/1` does) and their sensitive variables:
  what no text its plugin wrote may show.
  """
  def values(driver, fields) do
    settings = HalC2.Settings.settings()

    instances =
      for {id, %{} = entry} <- map(settings["providerInstances"]),
          (entry["driver"] || id) == driver,
          do: {id, entry}

    configs = [
      {{:provider, driver}, map(settings["providers"])[driver]}
      | for({id, entry} <- instances, do: {{:instance, id}, entry["config"]})
    ]

    held =
      for {scope, %{} = config} <- configs,
          {key, value} <- config,
          ProviderSettings.secret?(fields, key) or value == @marker,
          value = setting(scope, key, value),
          do: value

    variables =
      for {id, entry} <- instances,
          %{} = variable <- List.wrap(entry["environment"]),
          variable["sensitive"] == true,
          {_name, value} <- pairs(id, %{"environment" => [variable]}),
          do: value

    held ++ variables
  end

  @doc """
  Moves the provider settings in `next` that hold a secret in plain text into the secret
  store and forgets those `next` clears or drops. Returns the settings to store, the
  `{scope, key}` of each secret that changed, and the pending secret-file changes, as
  `seal/2` does.
  """
  def seal_settings(next, current) do
    fields = secret_settings(next)

    {settings, changed, pending} =
      Enum.reduce(fields, {next, [], %{}}, fn {scope, key} = field,
                                              {settings, changed, pending} ->
        at = setting_keys(scope) ++ [key]
        path = setting_path(scope, key)

        case get_in(settings, at) do
          @marker ->
            # Nothing stored under this scope: no secret to keep.
            if File.exists?(path),
              do: {settings, changed, pending},
              else: {drop_in(settings, at), changed, pending}

          value when is_binary(value) and value != "" ->
            {put_in(settings, at, @marker), [field | changed], Map.put(pending, path, value)}

          _ ->
            {changed, pending} = forget_setting(field, changed, pending)
            {settings, changed, pending}
        end
      end)

    {changed, pending} =
      for field <- secret_settings(current) -- fields, reduce: {changed, pending} do
        {changed, pending} -> forget_setting(field, changed, pending)
      end

    {settings, changed, pending}
  end

  defp forget_setting({scope, key} = field, changed, pending) do
    {pending, existed} = pend_remove(pending, setting_path(scope, key))
    {if(existed, do: [field | changed], else: changed), pending}
  end

  @doc """
  What the provider setting `key`, held as `value`, stands for: the stored secret for the
  marker, a secret provider's value for a reference to one, the text itself otherwise, and
  nil when blank or not text. `scope` is `{:provider, driver}` or `{:instance, id}`.
  """
  # The file is a fixed name with base64 parts under the data directory's secrets.
  # sobelow_skip ["Traversal.FileModule"]
  def setting(scope, key, @marker) do
    case File.read(setting_path(scope, key)) do
      {:ok, value} when value != "" -> value
      _ -> nil
    end
  end

  def setting(_scope, _key, %{} = reference) do
    if HalC2.SecretProviders.reference?(reference), do: HalC2.SecretResolver.value(reference)
  end

  def setting(_scope, _key, value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  def setting(_scope, _key, _value), do: nil

  @doc """
  `config` as the patterns of `fields` are to judge it: a sealed setting that has one is
  read back from `scope_of.(key)`, and left out where it cannot be read. No other secret
  is read.
  """
  def unseal_patterned(config, fields, scope_of) do
    for %{"key" => key, "pattern" => _} <- fields, config[key] == @marker, reduce: config do
      config ->
        case setting(scope_of.(key), key, @marker) do
          nil -> Map.delete(config, key)
          value -> Map.put(config, key, value)
        end
    end
  end

  # The `{scope, key}` of every provider setting that is a secret: those its provider
  # declares, set or not, and any other the document holds that is sealed or named as one.
  defp secret_settings(settings) do
    drivers =
      for {driver, %{} = config} <- map(settings["providers"]),
          do: {{:provider, driver}, driver, config}

    instances =
      for {id, %{"config" => %{} = config} = instance} <- map(settings["providerInstances"]),
          do: {{:instance, id}, instance["driver"] || id, config}

    for {scope, driver, config} <- drivers ++ instances,
        described = HalC2.Plugins.instance_settings(driver),
        key <- Enum.uniq(Enum.map(described, & &1["key"]) ++ Map.keys(config)),
        ProviderSettings.secret?(described, key) or sealed?(scope, key, config[key]),
        do: {scope, key}
  end

  defp sealed?(scope, key, @marker), do: File.exists?(setting_path(scope, key))
  defp sealed?(_scope, _key, _value), do: false

  defp setting_keys({:provider, driver}), do: ["providers", driver]
  defp setting_keys({:instance, id}), do: ["providerInstances", id, "config"]

  defp map(%{} = value), do: value
  defp map(_value), do: %{}

  defp drop_in(settings, keys) do
    {parent, [key]} = Enum.split(keys, -1)
    update_in(settings, parent, &Map.delete(&1, key))
  end

  defp seal_instance(id, %{"environment" => environment} = instance, current, acc)
       when is_list(environment) do
    previous = previous(current, id)

    kept =
      for %{"name" => name} = variable <- environment,
          keeps_secret?(variable, previous),
          into: MapSet.new(),
          do: name

    {environment, acc} =
      Enum.map_reduce(environment, acc, fn variable, acc ->
        {sealed, next} = seal_variable(id, variable, previous, acc)

        # Another row of its name keeps the secret: this one does not forget it.
        if is_map(variable) and variable["name"] in kept and
             not keeps_secret?(variable, previous),
           do: {sealed, acc},
           else: {sealed, next}
      end)

    {{id, Map.put(instance, "environment", environment)}, acc}
  end

  defp seal_instance(id, instance, _current, acc), do: {{id, instance}, acc}

  # Whether a row, saved, leaves a secret stored under its name.
  defp keeps_secret?(%{"name" => name, "sensitive" => true} = variable, previous)
       when is_binary(name) and not is_map_key(variable, "secret") do
    held = if variable["valueRedacted"] == true, do: previous[name], else: variable
    held != nil and set?(held)
  end

  defp keeps_secret?(_variable, _previous), do: false

  defp set?(variable),
    do: variable["valueRedacted"] == true or variable["value"] not in [nil, ""]

  # One that reads from a secret provider holds only the reference: a value stored
  # for it earlier is forgotten.
  defp seal_variable(id, %{"name" => name, "secret" => %{} = ref} = variable, _previous, acc)
       when is_binary(name) do
    if HalC2.SecretProviders.reference?(ref) do
      {changed, kept, pending} = acc
      {pending, existed} = pend_remove(pending, path(id, name))

      variable = variable |> unset() |> Map.put("sensitive", true)
      {variable, {existed or changed, MapSet.put(kept, {id, name}), pending}}
    else
      seal_variable(id, Map.delete(variable, "secret"), nil, acc)
    end
  end

  defp seal_variable(
         id,
         %{"name" => name, "sensitive" => true} = variable,
         previous,
         {changed, kept, pending}
       )
       when is_binary(name) do
    kept = MapSet.put(kept, {id, name})
    value = if is_binary(variable["value"]), do: variable["value"], else: ""

    cond do
      # Kept as stored, unless an older write left the value in plain text.
      variable["valueRedacted"] == true ->
        case previous[name] do
          %{"valueRedacted" => true} ->
            {Map.put(variable, "value", ""), {changed, kept, pending}}

          %{"value" => inline} when is_binary(inline) and inline != "" ->
            {redacted(variable), {true, kept, Map.put(pending, path(id, name), inline)}}

          # Nothing is stored under this name (a renamed row, say): no secret to keep,
          # so the entry says so rather than claiming one.
          _ ->
            {pending, existed} = pend_remove(pending, path(id, name))
            {unset(variable), {existed or changed, kept, pending}}
        end

      value != "" ->
        {redacted(variable), {true, kept, Map.put(pending, path(id, name), value)}}

      true ->
        {pending, existed} = pend_remove(pending, path(id, name))
        {unset(variable), {existed or changed, kept, pending}}
    end
  end

  defp seal_variable(id, %{"name" => name} = variable, _previous, {changed, kept, pending})
       when is_binary(name) do
    {pending, existed} = pend_remove(pending, path(id, name))
    {Map.delete(variable, "valueRedacted"), {existed or changed, kept, pending}}
  end

  defp seal_variable(_id, variable, _previous, acc), do: {variable, acc}

  defp unset(variable), do: variable |> Map.put("value", "") |> Map.delete("valueRedacted")

  defp redacted(variable), do: variable |> Map.put("value", "") |> Map.put("valueRedacted", true)

  # The stored instance's variables by name, the last one set of a name winning.
  defp previous(current, id) do
    rows =
      for %{"name" => _} = variable <-
            List.wrap(get_in(current, ["providerInstances", id, "environment"])),
          do: variable

    rows |> Enum.sort_by(&set?/1) |> Map.new(&{&1["name"], &1})
  rescue
    _ -> %{}
  end

  # `path` is `setting_path/2`'s or a file under the provider secrets, its name encoded.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_file(path, value) do
    File.mkdir_p!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)
    tmp = path <> ".tmp"

    try do
      File.write!(tmp, value)
      File.chmod!(tmp, 0o600)
      File.rename!(tmp, path)
    after
      # Gone once moved into place; a secret that could not be stored leaves no copy.
      File.rm(tmp)
    end
  end

  # `serverPassword` keeps the name it had when it was the only setting sealed.
  # The other names join two encoded parts with a dot, which the encoding never writes.
  defp setting_path(scope, key) do
    encode = &Base.url_encode64(&1, padding: false)

    name =
      case scope do
        {:provider, driver} -> encode.("provider-#{driver}")
        {:instance, id} -> encode.("instance-#{id}")
      end

    file =
      if key == "serverPassword",
        do: "server-password-#{name}.bin",
        else: "provider-setting-#{name}.#{encode.(key)}.bin"

    Path.join([HalC2.Paths.data_dir(), "secrets", file])
  end

  defp path(id, name) do
    encode = &Base.url_encode64(&1, padding: false)

    Path.join([
      HalC2.Paths.data_dir(),
      "secrets",
      "provider-env-#{encode.(id)}-#{encode.(name)}.bin"
    ])
  end
end
