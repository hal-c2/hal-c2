defmodule HalC2.Plugins.Migration do
  @moduledoc """
  The upgrade migration a bundled plugin package declares in its manifest
  (`migration` in `PluginManifest`, `packages/contracts/src/plugin.ts`): on the
  first MC start that has the plugin, the old core feature's settings move into
  the plugin's and nobody loses the feature.

  This module is the whole rule over a settings document (string keys, as
  `HalC2.Settings` holds it); `HalC2.Plugins` applies it for its bundled
  packages and saves what it returns. Only a bundled package's migration is
  ever applied: a package installed by hand cannot take settings over.

  A migration names `from_settings_keys` (keys whose being in use means the
  user used the feature), `from_store_meta` (prefixes of keys in the store's
  meta table that mean the same, for a feature that kept no settings — what
  they name is the feature's data and stays where it is; the caller says
  whether any is there), `move_settings` (an old key to one of the plugin's own
  settings keys) and `grant_permissions` (exactly what the core feature
  already exercised). When any old key is there, or the feature's meta is, the
  moved values land in `plugins.<id>.settings` without overwriting a value the
  plugin already has, every named old key leaves the document, and
  `plugins.<id>.migrated` records that it ran, so it runs once. When the
  feature was in use, the plugin is also turned on (unless the user already
  chose) and granted the declared permissions it actually asks for, without
  a consent prompt; anything more it asks for still waits for the user. A
  `from_settings_keys` key set to `false` says the user turned a default-on
  feature off, so the plugin is recorded off (again, unless already chosen):
  its own `defaultEnabled` must not turn it back on. A present but empty key
  (`""`, `[]`, `%{}`) only says the feature was never configured, and a key
  that is only moved says nothing either way, so neither records a choice.

  An old key may name a setting nested in a map, written with dots
  (`observability.otlpTracesUrl`): the value at that path is what moves, says
  whether the feature was used, and leaves the document, with a map it
  empties. A path through a value that is not a map is not there.
  """

  @doc """
  Applies plugin `id`'s `migration` (the atom-keyed map
  `HalC2.Plugins.Package` reads from its manifest, or nil) to `settings`,
  where `asked` is every permission id the plugin's manifest asks for and
  `meta_used?` whether the store holds a meta key under one of the migration's
  `from_store_meta` prefixes: `{:migrated, settings}` when an old key or the
  feature's meta was there, else `{:noop, settings}` with the document unchanged.
  """
  def apply(settings, id, migration, asked, meta_used? \\ false)

  def apply(settings, _id, migration, _asked, _meta_used?)
      when not is_map(settings) or not is_map(migration),
      do: {:noop, settings}

  def apply(settings, id, migration, asked, meta_used?) when is_binary(id) do
    config = get_in(settings, ["plugins", id]) || %{}
    from = migration[:from_settings_keys] || []
    move = migration[:move_settings] || %{}
    old = Enum.uniq(from ++ Map.keys(move))
    present = Enum.filter(old, &(fetch(settings, &1) != :absent))

    if config["migrated"] == true or (present == [] and not meta_used?) do
      {:noop, settings}
    else
      # Only a `from_settings_keys` key, or the feature's own meta, says the
      # feature was used; a key that is only moved (its colour, say) does not
      # turn the plugin on.
      used? = meta_used? or Enum.any?(from, &in_use?(value_of(settings, &1)))
      # Only `false` says the user turned the feature off; an empty value
      # (`""`, `[]`, `%{}`) says it was never configured, which is no choice.
      off? = not used? and Enum.any?(from, &(value_of(settings, &1) == false))
      moved = Map.new(move, fn {key, to} -> {to, value_of(settings, key)} end)
      moved = Map.filter(moved, fn {_to, value} -> value != nil end)
      kept = Map.merge(moved, config["settings"] || %{})

      config =
        config
        |> Map.put("migrated", true)
        |> Map.put("settings", kept)
        |> enable(used?, off?)
        |> grant(used?, migration[:grant_permissions] || [], asked || [])

      settings =
        settings
        |> drop(old)
        |> Map.put("plugins", Map.put(settings["plugins"] || %{}, id, config))

      {:migrated, settings}
    end
  end

  def apply(settings, _id, _migration, _asked, _meta_used?), do: {:noop, settings}

  # The value at `key`, a top-level key or a dotted path into nested maps:
  # `{:ok, value}` (a present nil counts as absent, as it always did), else
  # `:absent` — for a path whose way is not a map, too.
  defp fetch(settings, key) when is_binary(key) do
    key
    |> String.split(".")
    |> Enum.reduce_while({:ok, settings}, fn
      segment, {:ok, %{} = map} ->
        if Map.has_key?(map, segment), do: {:cont, {:ok, map[segment]}}, else: {:halt, :absent}

      _segment, {:ok, _other} ->
        {:halt, :absent}
    end)
    |> case do
      {:ok, nil} -> :absent
      found -> found
    end
  end

  defp fetch(_settings, _key), do: :absent

  defp value_of(settings, key) do
    case fetch(settings, key) do
      {:ok, value} -> value
      :absent -> nil
    end
  end

  # Every named old key leaves: deepest paths first, and a map a path empties
  # (the `observability` its endpoints lived in) leaves with it.
  defp drop(settings, keys) do
    keys
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.split(&1, "."))
    |> Enum.sort_by(&length/1, :desc)
    |> Enum.reduce(settings, &drop_path/2)
  end

  defp drop_path([segment], %{} = map), do: Map.delete(map, segment)

  defp drop_path([segment | rest], %{} = map) do
    case map[segment] do
      %{} = inner ->
        case drop_path(rest, inner) do
          next when next == %{} -> Map.delete(map, segment)
          next -> Map.put(map, segment, next)
        end

      _ ->
        map
    end
  end

  defp drop_path(_path, map), do: map

  # What the user already chose for the plugin wins over the migration. A
  # feature that was turned off is recorded off, so the plugin's own default
  # does not turn it back on; no choice either way records nothing.
  defp enable(config, true, _off?), do: Map.put_new(config, "enabled", true)
  defp enable(config, false, true), do: Map.put_new(config, "enabled", false)
  defp enable(config, false, false), do: config

  # Exactly the declared permissions the plugin asks for, no others.
  defp grant(config, true, declared, asked) do
    granted = Enum.uniq((config["granted"] || []) ++ Enum.filter(declared, &(&1 in asked)))
    Map.put(config, "granted", granted)
  end

  defp grant(config, false, _declared, _asked), do: config

  # A key that is present but holds nothing (off, empty) was never in use:
  # the feature was not used, so its plugin stays off and gets nothing.
  defp in_use?(value), do: value not in [nil, false, "", [], %{}]
end
