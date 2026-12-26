defmodule HalC2.ProviderInstanceIds do
  @moduledoc """
  The ids of provider instances: what a new one is called and whether an id can name
  one. The rules are the desktop's (`apps/desktop/shell/src/provider/drivers.rs`,
  `derive_id`/`validate_id`, and `instances::taken`), so an id a client derives is the
  one the MC derives, and a client that skips them still cannot store a bad id.

  `add/2` is `hal-c2.addProviderInstance`: it adds one instance with a versioned
  write (`HalC2.Settings.put/3`), reading the settings again when another write
  landed first, so an id another client took in between is refused, never written
  over (#2272).
  """

  # Each driver's label and whether HAL-C2 lists an instance named after it without
  # one being added: the desktop's driver table. A driver missing here (a plugin's)
  # has no label of its own and counts as built in.
  @drivers %{
    "codex" => {"Codex", true},
    "claudeAgent" => {"Claude", true},
    "cursor" => {"Cursor", true},
    "grok" => {"Grok", true},
    "opencode" => {"OpenCode", true},
    "antigravity" => {"Antigravity", true},
    "pi" => {"Pi", true},
    "muse" => {"Muse Code", true},
    "acpRegistry" => {"ACP Registry", false}
  }

  @max 64
  @slug_max 48

  @doc """
  A label as an instance id suffix: lower case, each run of other characters one
  `_`, at most #{@slug_max} characters.
  """
  def slug(label) do
    label
    |> String.trim()
    |> String.downcase()
    |> String.to_charlist()
    |> Enum.reduce([], fn
      c, out when c in ?a..?z or c in ?0..?9 -> [c | out]
      _c, [?_ | _] = out -> out
      _c, out -> [?_ | out]
    end)
    |> Enum.reverse()
    |> to_string()
    |> String.trim("_")
    |> String.slice(0, @slug_max)
  end

  @doc """
  The id for a new `driver` instance labelled `label`: the driver alone for its own
  label or none (`acpRegistry_custom` for the ACP Registry, which has no instance of
  its own), else `<driver>_<slug>`, numbered `_2`, `_3`, ... past the `taken` ones.
  Empty when the label has nothing to name it by.
  """
  def derive(driver, label, taken) do
    known = @drivers[driver]

    base =
      cond do
        String.trim(label) == "" or match?({^label, _}, known) ->
          if match?({_, false}, known), do: driver <> "_custom", else: driver

        slug(label) == "" ->
          ""

        true ->
          driver <> "_" <> slug(label)
      end

    if base == "" or base not in taken do
      base
    else
      Stream.iterate(2, &(&1 + 1))
      |> Stream.map(fn n ->
        suffix = "_#{n}"
        String.slice(base, 0, @max - String.length(suffix)) <> suffix
      end)
      |> Enum.find(&(&1 not in taken))
    end
  end

  @doc "Why `id` cannot name an instance, or nil. `taken` ids are refused as existing."
  def invalid(id, taken \\ MapSet.new()) do
    cond do
      id == "" ->
        "Instance ID is required."

      # Counted in UTF-16 units, as the contract's `maxLength` counts.
      byte_size(:unicode.characters_to_binary(id, :utf8, :utf16)) > @max * 2 ->
        "Instance ID must be #{@max} characters or fewer."

      not (id =~ ~r/\A[A-Za-z][A-Za-z0-9_-]*\z/) ->
        "Instance ID must start with a letter and use only letters, digits, '-', or '_'."

      id in taken ->
        "An instance named '#{id}' already exists."

      true ->
        nil
    end
  end

  @doc """
  The ids a new instance cannot take in `settings`: the instances and legacy
  driver entries it holds, Codex and Claude (always listed), and the `listed`
  providers' ids.
  """
  def taken(settings, listed) do
    for section <- ["providerInstances", "providers"],
        %{} = entries <- [settings[section]],
        id <- Map.keys(entries),
        into: MapSet.new(["codex", "claudeAgent" | listed]),
        do: id
  end

  @doc """
  Adds the instance `input` describes (`hal-c2.addProviderInstance`): its `driver`,
  `label`, `accentColor` and `config`, under the `instanceId` it names or, without
  one, the id derived from its label. Returns `{:ok, %{"instanceId", "version"}}`,
  or `{:error, error}` with a `ProviderInstanceIdError` naming the id and why it was
  refused, or the `ServerSettingsError` the settings write gave. `listed` gives the
  ids of the providers the MC lists.
  """
  def add(input, listed \\ &listed/0)

  def add(%{"driver" => driver} = input, listed) when is_binary(driver) do
    if invalid(driver) == nil,
      do: add(driver, input, listed.()),
      else: add(nil, listed)
  end

  def add(_input, _listed),
    do: {:error, %{"_tag" => "ProviderInstanceIdError", "message" => "Choose a provider driver."}}

  defp add(driver, input, listed) do
    {settings, version} = HalC2.Settings.get()
    taken = taken(settings, listed)
    label = string(input["label"])

    id =
      case input["instanceId"] do
        id when is_binary(id) -> String.trim(id)
        _ -> derive(driver, label, taken)
      end

    with nil <- invalid(id, taken),
         next = put_instance(settings, id, instance(driver, label, input)),
         :ok <- HalC2.Settings.validate(next, settings),
         {:ok, version} <- HalC2.Settings.put(next, version) do
      {:ok, %{"instanceId" => id, "version" => version}}
    else
      # Another write landed since the read: read again and decide again.
      {:error, :stale} ->
        add(driver, input, listed)

      message when is_binary(message) ->
        {:error, %{"_tag" => "ProviderInstanceIdError", "instanceId" => id, "message" => message}}

      {:error, _} = error ->
        error
    end
  end

  # As the desktop's wizard writes it: enabled, with the label, accent and config it
  # was given, and no key for one left empty.
  defp instance(driver, label, input) do
    [
      {"displayName", String.trim(label)},
      {"accentColor", accent(string(input["accentColor"]))},
      {"config", input["config"]}
    ]
    |> Enum.reject(fn {_key, value} ->
      value in ["", %{}] or not (is_binary(value) or is_map(value))
    end)
    |> Map.new()
    |> Map.merge(%{"driver" => driver, "enabled" => true})
  end

  defp put_instance(settings, id, instance) do
    instances =
      if is_map(settings["providerInstances"]), do: settings["providerInstances"], else: %{}

    Map.put(settings, "providerInstances", Map.put(instances, id, instance))
  end

  # `#rrggbb` in lower case, or "" (dropped) for anything else, as the desktop's
  # `instances::accent()` keeps it.
  defp accent(color) do
    color = String.trim(color)
    if color =~ ~r/\A#[0-9A-Fa-f]{6}\z/, do: String.downcase(color), else: ""
  end

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: ""

  defp listed do
    for %{"instanceId" => id} when is_binary(id) <- HalC2.Environment.providers(), do: id
  end
end
