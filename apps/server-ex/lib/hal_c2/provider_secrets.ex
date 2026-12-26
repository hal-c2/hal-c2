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
  that is not there. A variable made plain, emptied or dropped forgets its secret.
  `value/2` reads one back for the agent's environment.

  A provider's own setting that holds a secret (in `providers.<driver>` or an instance's
  `config`), such as Antigravity's `apiKey`, is sealed the same way by `seal_settings/2`,
  leaving `"••••••"` in its place; sending the marker back keeps it, and `setting/3` reads
  it back. The provider's description of its settings says which hold one
  (`HalC2.Plugins.ProviderSettings.secret?/2`), and one sealed already stays so while
  nothing describes it, whatever it is replaced with.

  A secret can still be in the document as text: typed there, or saved while nothing said
  it was one, and not sealed yet because the store cannot be written. `client_view/1`
  shows the marker for it all the same, and a write that sends that marker back keeps the
  text it stands for.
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
  for `undo/1`. A change that fails undoes the ones before it and raises, and so
  does a secret that cannot be read: nothing could put it back.
  """
  # Every pending path comes from `path/2`, `setting_path/2`,
  # `HalC2.UsageLimitSources`' `key_path/1` or `HalC2.SourceControl.HostTokens`'
  # `path/2`: a fixed name with base64 parts under the data directory's secrets.
  # sobelow_skip ["Traversal.FileModule"]
  def store(pending) do
    Enum.reduce(pending, %{}, fn {path, value}, replaced ->
      try do
        old = held!(path)

        if old == value do
          replaced
        else
          apply_file(path, value)
          Map.put(replaced, path, old)
        end
      rescue
        error ->
          undo(replaced)
          reraise error, __STACKTRACE__
      end
    end)
  end

  # The secret held at `path`, nil when there is none, as where its folder is not one.
  # sobelow_skip ["Traversal.FileModule"]
  defp held!(path) do
    case File.read(path) do
      {:ok, held} ->
        held

      {:error, reason} when reason in [:enoent, :enotdir] ->
        nil

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read the stored secret", path: path
    end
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

  @doc """
  Splits `pending` into the secrets to write and those to forget, for a start: it goes on
  without the second (`forget/1`), where a save fails.
  """
  def split_forgotten(pending), do: Map.split_with(pending, fn {_path, value} -> value != nil end)

  @doc "Forgets the secrets at `pending`'s paths; `:ok`, or the last error where one stays."
  def forget(pending) do
    Enum.reduce(pending, :ok, fn {path, nil}, result ->
      try do
        apply_file(path, nil)
        result
      rescue
        error -> {:error, Exception.message(error)}
      end
    end)
  end

  # A secret that stays when it should have gone would be read back by a later marker.
  # sobelow_skip ["Traversal.FileModule"]
  defp apply_file(path, nil) do
    case File.rm(path) do
      {:error, reason} when reason not in [:enoent, :enotdir] ->
        raise File.Error, reason: reason, action: "remove the stored secret", path: path

      _ ->
        :ok
    end
  end

  defp apply_file(path, value), do: write_file(path, value)

  # Queues forgetting the secret at `path`; whether one is held there now.
  defp pend_remove(pending, path), do: {Map.put(pending, path, nil), stored?(path)}

  # Whether a secret is held at `path`. A folder that cannot be looked in may hold it.
  # sobelow_skip ["Traversal.FileModule"]
  defp stored?(path) do
    case File.stat(path) do
      {:ok, _} -> true
      {:error, reason} -> reason not in [:enoent, :enotdir]
    end
  end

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
  """
  def environment(instance, entry) do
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
  Moves the provider settings in `next` that hold a secret in plain text into the secret
  store and forgets those `next` clears or drops. Returns the settings to store, the
  `{scope, key}` of each secret that changed, and the pending secret-file changes, as
  `seal/2` does. A marker over a value `current` holds in plain text stands for that value
  (`client_view/1`), which is sealed unless its provider now says it is no secret.
  """
  def seal_settings(next, current) do
    {next, kept} = put_back(next, current)
    fields = Enum.uniq(secret_settings(next) ++ Enum.reject(kept, &plain?(next, &1)))

    {settings, changed, pending} =
      Enum.reduce(fields, {next, [], %{}}, fn {scope, key} = field,
                                              {settings, changed, pending} ->
        at = setting_keys(scope) ++ [key]
        path = setting_path(scope, key)

        case get_in(settings, at) do
          @marker ->
            # Nothing stored under this scope: no secret to keep.
            if stored?(path),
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

  @doc """
  The settings with every secret still in plain text shown as the marker, as one that is
  sealed reads.
  """
  def client_view(settings) do
    for {scope, key} <- secret_settings(settings),
        at = setting_keys(scope) ++ [key],
        text?(get_in(settings, at)),
        reduce: settings do
      settings -> put_in(settings, at, @marker)
    end
  end

  @doc "`next` with each value `client_view/1` kept from a client taken from `current`."
  def restore(next, current), do: next |> put_back(current) |> elem(0)

  # And the `{scope, key}` of each.
  defp put_back(next, current) do
    for {scope, _driver, config} <- configs(next),
        {key, @marker} <- config,
        at = setting_keys(scope) ++ [key],
        held = held_text(current, scope, key),
        reduce: {next, []} do
      {next, kept} -> {put_in(next, at, held), [{scope, key} | kept]}
    end
  end

  # What `settings` holds for a field in plain text, or nil.
  defp held_text(settings, scope, key) do
    Enum.find_value(configs(settings), fn
      {^scope, _driver, %{^key => value}} -> if text?(value), do: value
      _ -> nil
    end)
  end

  @doc """
  `base`, which a client read, and `disk`, which its write goes over, with the marker for
  each value in plain text the client sent it back for: it changed nothing there. One that
  `disk` holds another value for stays, as any edit the client did not make does.
  """
  def marked(client, base, disk) do
    for {scope, _driver, config} <- configs(client),
        {key, @marker} <- config,
        at = setting_keys(scope) ++ [key],
        held = held_text(base, scope, key),
        reduce: {base, disk} do
      {base, disk} ->
        same? = held_text(disk, scope, key) == held
        {put_in(base, at, @marker), if(same?, do: put_in(disk, at, @marker), else: disk)}
    end
  end

  defp text?(value), do: is_binary(value) and value not in ["", @marker]

  # Whether the provider now describes the field, and as no secret.
  defp plain?(settings, {scope, key}) do
    Enum.any?(configs(settings), fn {at, driver, _config} ->
      described = HalC2.Plugins.instance_settings(driver)

      at == scope and Enum.any?(described, &(&1["key"] == key)) and
        not ProviderSettings.secret?(described, key)
    end)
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
      {:ok, value} -> unless String.trim(value) == "", do: value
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

  # The `{scope, key}` of every provider setting that is a secret: those its provider
  # declares, set or not, and any other the document holds that is sealed or named as one.
  # One stored already stays one while nothing describes it: its new value is as secret.
  defp secret_settings(settings) do
    for {scope, driver, config} <- configs(settings),
        described = HalC2.Plugins.instance_settings(driver),
        keys = Enum.map(described, & &1["key"]),
        key <- Enum.uniq(keys ++ Map.keys(config)),
        ProviderSettings.secret?(described, key) or sealed?(scope, key, config[key]) or
          (key not in keys and stored?(setting_path(scope, key))),
        do: {scope, key}
  end

  # Every provider's and instance's own settings, as `{scope, driver, config}`.
  defp configs(settings) do
    drivers =
      for {driver, %{} = config} <- map(settings["providers"]),
          do: {{:provider, driver}, driver, config}

    instances =
      for {id, %{"config" => %{} = config} = instance} <- map(settings["providerInstances"]),
          do: {{:instance, id}, instance["driver"] || id, config}

    drivers ++ instances
  end

  defp sealed?(scope, key, @marker), do: stored?(setting_path(scope, key))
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
    {environment, acc} =
      Enum.map_reduce(environment, acc, fn variable, acc ->
        seal_variable(id, variable, previous(current, id), acc)
      end)

    {{id, Map.put(instance, "environment", environment)}, acc}
  end

  defp seal_instance(id, instance, _current, acc), do: {{id, instance}, acc}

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

  # The stored instance's variables by name, the last of a name winning.
  defp previous(current, id) do
    for %{"name" => name} = variable <-
          List.wrap(get_in(current, ["providerInstances", id, "environment"])),
        into: %{},
        do: {name, variable}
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
