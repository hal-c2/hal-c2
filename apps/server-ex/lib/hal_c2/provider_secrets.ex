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

  An external OpenCode server's `serverPassword` (in `providers.opencode` or an
  instance's `config`) is sealed the same way by `seal_server_passwords/2`, leaving
  `"••••••"` in its place; sending the marker back keeps it, and
  `server_password/2` reads it back.
  """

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
  Applies pending secret-file changes (from `seal/2`, `seal_server_passwords/2`
  or `HalC2.UsageLimitSources.seal_keys/2`) and returns what they replaced,
  for `undo/1`. A change that fails undoes the ones before it and raises.
  """
  # Every pending path comes from `path/2`, `password_path/1` or
  # `HalC2.UsageLimitSources`' `key_path/1`: a fixed name with base64 parts under
  # the data directory's secrets.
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
  Moves plain OpenCode server passwords in `next` into the secret store and forgets
  those `next` clears or drops. Returns the settings to store, whether a password
  changed, and the pending secret-file changes, as `seal/2` does.
  """
  def seal_server_passwords(next, current) do
    scopes = password_scopes(next)

    {settings, changed, pending} =
      Enum.reduce(scopes, {next, false, %{}}, fn {scope, keys}, {settings, changed, pending} ->
        case get_in(settings, keys) do
          @marker ->
            # Nothing stored under this scope: no password to keep.
            if File.exists?(password_path(scope)),
              do: {settings, changed, pending},
              else: {drop_in(settings, keys), changed, pending}

          value when is_binary(value) and value != "" ->
            {put_in(settings, keys, @marker), true, Map.put(pending, password_path(scope), value)}

          _ ->
            {pending, existed} = pend_remove(pending, password_path(scope))
            {settings, existed or changed, pending}
        end
      end)

    kept = MapSet.new(scopes, &elem(&1, 0))

    {changed, pending} =
      for {scope, _keys} <- password_scopes(current),
          not MapSet.member?(kept, scope),
          reduce: {changed, pending} do
        {changed, pending} ->
          {pending, existed} = pend_remove(pending, password_path(scope))
          {existed or changed, pending}
      end

    {settings, changed, pending}
  end

  @doc """
  The password a server setting stands for: the stored one for the marker, the value
  itself otherwise, nil when blank. `scope` is `{:provider, driver}` or
  `{:instance, id}`.
  """
  # The scope is URL-safe base64 in a fixed name under the data directory's secrets.
  # sobelow_skip ["Traversal.FileModule"]
  def server_password(scope, @marker) do
    case File.read(password_path(scope)) do
      {:ok, value} when value != "" -> value
      _ -> nil
    end
  end

  def server_password(_scope, %{} = reference) do
    if HalC2.SecretProviders.reference?(reference), do: HalC2.SecretResolver.value(reference)
  end

  def server_password(_scope, value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  def server_password(_scope, _value), do: nil

  # Where a server password can be set: the OpenCode driver's settings and every
  # OpenCode instance's config.
  defp password_scopes(settings) do
    provider =
      if is_map(get_in(settings, ["providers", "opencode"])),
        do: [{{:provider, "opencode"}, ["providers", "opencode", "serverPassword"]}],
        else: []

    instances =
      for {id, %{"driver" => "opencode", "config" => %{}}} <-
            settings["providerInstances"] || %{},
          is_binary(id),
          do: {{:instance, id}, ["providerInstances", id, "config", "serverPassword"]}

    provider ++ instances
  rescue
    _ -> []
  end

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

  # `path` is `password_path/1`'s or a file under the provider secrets, its name encoded.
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

  defp password_path(scope) do
    name =
      case scope do
        {:provider, driver} -> "provider-#{driver}"
        {:instance, id} -> "instance-#{id}"
      end

    Path.join([
      HalC2.Paths.data_dir(),
      "secrets",
      "server-password-#{Base.url_encode64(name, padding: false)}.bin"
    ])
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
