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
  nothing describes it, whatever it is replaced with.

  A secret can still be in the document as text: typed there, or saved while nothing said
  it was one, and not sealed yet because the store cannot be written. `client_view/1`
  shows the marker for it all the same, and a write that sends that marker back keeps the
  text it stands for.

  The files and the document change together (`with_stored/3`). A secret a save replaces is
  first moved aside in its own folder, under a name that says which document it belongs to,
  so putting it back is a rename: it needs no free space, and a crash loses nothing. One the
  settings no longer name is no secret of theirs, whatever its file does: a marker is only
  kept where the settings held one, and `sweep/2` deletes the file, now or later.
  """

  alias HalC2.Plugins.ProviderSettings

  require Logger

  @marker "••••••"

  # What this module names its own files (`path/2`, `setting_path/2`).
  @own ~w(provider-env- provider-setting- server-password-)

  # A secret moved aside: its file's name, when, and the `stamp/1` of the document it is of.
  @aside ~r/\A(.+\.bin)\.\d+-([^.]+)\.aside\z/

  @doc """
  The settings to store for `next`, given the stored `current`, whether what is stored must
  be written for it, and the secrets to write (`%{path => value}`). Sealing itself writes
  none: `with_stored/3` does, so a save the settings document then refuses can put every
  secret back.
  """
  def seal(next, current) do
    case next["providerInstances"] do
      %{} = instances ->
        {sealed, {changed, pending}} =
          Enum.map_reduce(instances, {false, %{}}, fn {id, instance}, acc ->
            seal_instance(id, instance, current, acc)
          end)

        {Map.put(next, "providerInstances", Map.new(sealed)), changed, pending}

      _ ->
        {next, false, %{}}
    end
  end

  @doc """
  Writes the secrets in `pending` (from `seal/2`, `seal_settings/2`,
  `HalC2.UsageLimitSources.seal_keys/2` or `HalC2.SourceControl.HostTokens.seal/1`), runs
  `fun`, which writes the settings to `document`, and puts every secret back if either
  fails: the save is all-or-nothing for secrets. One that cannot be put back stays aside,
  where it is still read, until `sweep/2` or the next save can. The asides of a save that
  went through are left for `sweep/2`, once its settings are what readers get.
  """
  def with_stored(pending, document, fun) do
    for {path, reason} <- recover(document), not blank?(path) do
      # The file still has a refused save's value, which only the document as it is tells.
      raise File.Error, reason: reason, action: "put back the stored secret", path: path
    end

    pending
    |> Enum.reject(fn {path, value} -> read(path) == value end)
    |> replacing(stamp(document), fun)
  end

  defp replacing([], _stamp, fun), do: fun.()

  defp replacing([{path, value} | rest], stamp, fun) do
    aside = move_aside(path, stamp)

    try do
      write_file(path, value)
      replacing(rest, stamp, fun)
    catch
      kind, reason ->
        if aside, do: file_back(path, aside), else: remove(path)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  @doc """
  Puts back what a save that did not go through left aside, and deletes what `settings`,
  read from `document` or just written, do not name. False while something is left to do,
  which is logged by name. A nil `document` is the one a save has just written: what is
  still aside is then older.
  """
  # Only names this module makes: the folder has other modules' files too.
  def sweep(settings, document) do
    named = named(settings)
    unfinished = for {path, _reason} <- recover(document), do: aside(path)

    left =
      for name <- names(),
          name =~ @aside or (String.starts_with?(name, @own) and name not in named),
          path = Path.join(dir(), name),
          path not in unfinished,
          remove(path) != :ok,
          do: path

    unfinished ++ left == []
  end

  # Puts back every secret whose file is gone, or was written by a save that did not get to
  # its document: that is then still the one the secret was moved aside for. Returns the
  # path and reason of each that failed.
  defp recover(document) do
    stamp = stamp(document)

    for name <- names(),
        [_, file, made_for] <- [Regex.run(@aside, name)],
        path = Path.join(dir(), file),
        # Of several, only the last can be of a save that did not go through.
        aside(path) == Path.join(dir(), name),
        blank?(path) or made_for == stamp,
        {:error, reason} <- [file_back(path, aside(path))],
        do: {path, reason}
  end

  # Tells a document from the one a save writes over it, which is always another file: the
  # text can be the same, as one password's marker is another's.
  # `document` is the MC's own settings file.
  # sobelow_skip ["Traversal.FileModule"]
  defp stamp(nil), do: nil

  defp stamp(document) do
    case File.stat(document, time: :posix) do
      {:ok, %{inode: inode, mtime: mtime, size: size}} ->
        Enum.map_join([inode, mtime, size], "-", &Integer.to_string(&1, 36))

      _ ->
        "none"
    end
  end

  # Where the secret at `path` now is, nil when there is none. One that could not be put
  # back earlier takes the place of the file it belongs in.
  # sobelow_skip ["Traversal.FileModule"]
  defp move_aside(path, stamp) do
    if from = if(blank?(path), do: aside(path), else: path) do
      to = "#{path}.#{System.os_time(:microsecond)}-#{stamp}.aside"

      # A folder in its place could not be deleted later.
      move = fn -> if File.dir?(from), do: {:error, :eisdir}, else: File.rename(from, to) end

      with {:error, reason} <- op(:move_aside, path, move),
           do: raise(File.Error, reason: reason, action: "replace the stored secret", path: path)

      to
    end
  end

  # Without the file of the save that failed, the one aside is what is read.
  # sobelow_skip ["Traversal.FileModule"]
  defp file_back(path, aside) do
    with {:error, reason} <- op(:put_back, path, fn -> File.rename(aside, path) end) do
      Logger.error("#{Path.basename(path)}, a secret, not put back: #{why(reason)}")
      remove(path)
      {:error, reason}
    end
  end

  # One that cannot be deleted is emptied, which its folder has no say in.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove(path) do
    case op(:delete, path, fn -> File.rm(path) end) do
      {:error, reason} when reason not in [:enoent, :enotdir] ->
        Logger.error("#{Path.basename(path)}, an unused secret, not deleted: #{why(reason)}")
        op(:empty, path, fn -> File.write(path, "") end)
        {:error, reason}

      _ ->
        :ok
    end
  end

  defp why(reason), do: :file.format_error(reason)

  # The last secret moved aside from `path`, nil when there is none.
  defp aside(path) do
    file = Path.basename(path)
    asides = for name <- names(), [_, ^file, _] <- [Regex.run(@aside, name)], do: name
    last = asides != [] && Path.join(dir(), Enum.max(asides))
    if last && not blank?(last), do: last
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp names do
    case File.ls(dir()) do
      {:ok, names} -> names
      _ -> []
    end
  end

  # The secret of `path`, nil when there is none. Looked for again last: between the two, a
  # save may have written it and its aside may be gone.
  defp held(path) do
    aside = if blank?(path), do: aside(path)
    (aside && read(aside)) || read(path)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read(path) do
    case op(:read, path, fn -> File.read(path) end) do
      {:ok, value} when value != "" -> value
      _ -> nil
    end
  end

  # Whether `path` holds nothing. A folder that cannot be looked in may hold something.
  # sobelow_skip ["Traversal.FileModule"]
  defp blank?(path) do
    case File.stat(path) do
      {:ok, stat} -> stat.type == :regular and stat.size == 0
      {:error, reason} -> reason in [:enoent, :enotdir]
    end
  end

  defp stored?(path), do: not blank?(path) or aside(path) != nil

  # Tests make a step fail, or stop there: `{module, function, args}`, called with the step
  # and its file, which goes on when it answers `:ok`.
  defp op(step, path, fun) do
    case Application.get_env(:hal_c2, :provider_secrets_hook) do
      {m, f, a} -> with :ok <- apply(m, f, a ++ [step, path]), do: fun.()
      nil -> fun.()
    end
  end

  # The files of the secrets `settings` name.
  defp named(settings) do
    variables =
      for {id, %{} = instance} <- map(settings["providerInstances"]),
          %{"name" => name, "sensitive" => true, "valueRedacted" => true} <-
            List.wrap(instance["environment"]),
          is_binary(name),
          do: path(id, name)

    fields = for {scope, key} <- markers(settings), do: setting_path(scope, key)
    Enum.map(variables ++ fields, &Path.basename/1)
  end

  # The `{scope, key}` of every provider setting `settings` have a marker for.
  defp markers(settings),
    do:
      for(
        {scope, _driver, config} <- configs(settings),
        {key, @marker} <- config,
        do: {scope, key}
      )

  @doc "A sealed variable's value, or \"\"."
  def value(instance, name), do: held(path(instance, name)) || ""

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
  `said`, a text or an error (`HalC2.Redact.replace/2`), with every secret value set on
  the instance `id` replaced: its sensitive variables, those a secret provider holds, and
  its secret settings, its driver's included, sealed or still in the document as text. For
  what its agent said, before a client or the MC's log is given it; an error goes through
  this before `inspect/1`, which writes a quote in a value another way.
  """
  def hide(said, id, settings \\ HalC2.Settings.settings()),
    do: HalC2.Redact.replace(said, instance_values(id, settings))

  defp instance_values(id, settings) do
    instance = map(map(settings["providerInstances"])[id])
    driver = instance["driver"] || id

    secret =
      for %{"name" => name} = variable <- List.wrap(instance["environment"]),
          variable["sensitive"] == true or variable["secret"] != nil,
          do: name

    variables = for {name, value} <- environment(id, instance), name in secret, do: value

    described = HalC2.Plugins.instance_settings(driver)

    held =
      for {scope, config} <- [
            {{:instance, id}, instance["config"]},
            {{:provider, driver}, map(settings["providers"])[driver]}
          ],
          {key, held} <- map(config),
          held == @marker or is_map(held) or ProviderSettings.secret?(described, key),
          value = setting(scope, key, held),
          do: value

    variables ++ held
  end

  @doc """
  Moves the provider settings in `next` that hold a secret in plain text into the secret
  store. Returns the settings to store, the `{scope, key}` of each setting that is not what
  `next` or `current` has, and the secrets to write, as `seal/2` does. A marker over a value `current`
  holds in plain text stands for that value (`client_view/1`), which is sealed unless its
  provider now says it is no secret. One where `current` has none stands for nothing.
  """
  def seal_settings(next, current) do
    {next, kept} = put_back(next, current)
    # No secret, but the text the marker is written over must be written again.
    {text, kept} = Enum.split_with(kept, &plain?(next, &1))
    fields = Enum.uniq(secret_settings(next) ++ markers(next) ++ kept)
    held = markers(current)
    gone = held -- markers(next)

    Enum.reduce(fields, {next, text ++ gone, %{}}, fn {scope, key} = field,
                                                      {settings, changed, pending} ->
      at = setting_keys(scope) ++ [key]
      path = setting_path(scope, key)

      case get_in(settings, at) do
        @marker ->
          cond do
            # Written without it, or a restart would read an old file no longer named, or
            # that of a save that did not get to its document.
            field not in held -> {drop_in(settings, at), [field | changed], pending}
            stored?(path) -> {settings, changed, pending}
            true -> {drop_in(settings, at), changed, pending}
          end

        value when is_binary(value) and value != "" ->
          {put_in(settings, at, @marker), [field | changed], Map.put(pending, path, value)}

        _ ->
          {settings, changed, pending}
      end
    end)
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

  @doc """
  What the provider setting `key`, held as `value`, stands for: the stored secret for the
  marker, a secret provider's value for a reference to one, the text itself otherwise, and
  nil when blank or not text. `scope` is `{:provider, driver}` or `{:instance, id}`.
  """
  def setting(scope, key, @marker), do: filled(held(setting_path(scope, key)))

  def setting(_scope, _key, %{} = reference) do
    if HalC2.SecretProviders.reference?(reference), do: HalC2.SecretResolver.value(reference)
  end

  def setting(_scope, _key, value), do: filled(value)

  defp filled(value) when is_binary(value), do: if(String.trim(value) != "", do: value)
  defp filled(_value), do: nil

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
  # declares, set or not, and any other the document holds that is named as one.
  # One stored already stays one while nothing describes it: its new value is as secret.
  defp secret_settings(settings) do
    for {scope, driver, config} <- configs(settings),
        described = HalC2.Plugins.instance_settings(driver),
        keys = Enum.map(described, & &1["key"]),
        key <- Enum.uniq(keys ++ Map.keys(config)),
        ProviderSettings.secret?(described, key) or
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
    {environment, acc} = Enum.map_reduce(environment, acc, &seal_variable(id, &1, previous, &2))

    {{id, Map.put(instance, "environment", environment)}, acc}
  end

  defp seal_instance(id, instance, _current, acc), do: {{id, instance}, acc}

  # One that reads from a secret provider holds only the reference.
  defp seal_variable(id, %{"name" => name, "secret" => %{} = ref} = variable, _previous, acc)
       when is_binary(name) do
    if HalC2.SecretProviders.reference?(ref),
      do: {variable |> unset() |> Map.put("sensitive", true), acc},
      else: seal_variable(id, Map.delete(variable, "secret"), nil, acc)
  end

  defp seal_variable(
         id,
         %{"name" => name, "sensitive" => true} = variable,
         previous,
         {_changed, pending} = acc
       )
       when is_binary(name) do
    path = path(id, name)

    # Kept as stored, unless an older write left the value in plain text.
    case {variable["valueRedacted"] == true, variable["value"], previous[name]} do
      {true, _, %{"valueRedacted" => true}} ->
        {if(stored?(path), do: redacted(variable), else: unset(variable)), acc}

      {true, _, %{"value" => inline}} when is_binary(inline) and inline != "" ->
        {redacted(variable), {true, Map.put(pending, path, inline)}}

      # Nothing is stored under this name (a renamed row, say): no secret to keep, so the
      # entry says so, on disk too (`seal_settings/2`).
      {true, _, _} ->
        {unset(variable), {true, pending}}

      {false, value, _} when is_binary(value) and value != "" ->
        {redacted(variable), {true, Map.put(pending, path, value)}}

      _ ->
        {unset(variable), acc}
    end
  end

  defp seal_variable(_id, %{"name" => name} = variable, _previous, acc) when is_binary(name),
    do: {Map.delete(variable, "valueRedacted"), acc}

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

  defp set?(variable),
    do: variable["valueRedacted"] == true or variable["value"] not in [nil, ""]

  # `path` is `setting_path/2`'s or a file under the provider secrets, its name encoded.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_file(path, value) do
    File.mkdir_p!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)
    tmp = path <> ".tmp"

    try do
      File.write!(tmp, value)
      File.chmod!(tmp, 0o600)

      with {:error, reason} <- op(:write, path, fn -> File.rename(tmp, path) end),
           do: raise(File.Error, reason: reason, action: "store the secret", path: path)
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

    Path.join(dir(), file)
  end

  defp path(id, name) do
    encode = &Base.url_encode64(&1, padding: false)

    Path.join(dir(), "provider-env-#{encode.(id)}-#{encode.(name)}.bin")
  end

  defp dir, do: Path.join(HalC2.Paths.data_dir(), "secrets")
end
