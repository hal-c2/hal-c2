defmodule HalC2.PluginMigrationPropTest do
  @moduledoc """
  The laws of `HalC2.Plugins.Migration`, the pure rule that takes a core
  feature's settings over into a bundled plugin's on the first MC start that
  has it: it runs once, the old keys leave the document, the moved values
  land without overwriting the plugin's own, it is turned on only when a key
  that names use was in use, recorded off only when such a key says the user
  turned the feature off (`false`), and left with no recorded choice
  otherwise (and a choice the user had already made always wins), and it
  grants exactly the declared permissions the plugin asks for. Eligibility
  is computed from the input alone, never from what the migration returned.
  The host's
  scan applying it is covered by `test/hal_c2/plugins_bundled_test.exs` and
  `features/plugins/bundled-packages.feature`.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Plugins.Migration

  @id "clock"
  @keys ~w(a b c)
  @targets ~w(t1 t2)
  @perms ~w(p1 p2)

  defp value, do: oneof([nil, false, true, "", "x", 0, []])

  defp subset(pool) do
    let(
      flags <- vector(length(pool), boolean()),
      do: for({item, true} <- Enum.zip(pool, flags), do: item)
    )
  end

  defp document do
    let {top, enabled, granted, own, migrated, other} <-
          {list({elements(@keys ++ ["keep"]), value()}), oneof([:absent, true, false]),
           subset(@perms), list({elements(@targets), value()}), oneof([:absent, true]),
           list({elements(~w(x y)), value()})} do
      config =
        %{"granted" => granted, "settings" => Map.new(own)}
        |> put("enabled", enabled)
        |> put("migrated", migrated)

      Map.merge(Map.new(top), %{
        "plugins" => %{@id => config, "other" => %{"settings" => Map.new(other)}}
      })
    end
  end

  defp put(map, _key, :absent), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp migration do
    # Targets are distinct, as the manifest's check holds them.
    move =
      let pairs <- list({elements(@keys), elements(@targets)}) do
        pairs |> Enum.uniq_by(fn {_key, to} -> to end) |> Map.new()
      end

    let {from, move, grant, asked} <-
          {subset(@keys), move, subset(@perms), subset(@perms)} do
      {%{from_settings_keys: from, move_settings: move, grant_permissions: grant}, asked}
    end
  end

  defp in_use?(doc, from),
    do: Enum.any?(from, &(doc[&1] not in [nil, false, "", [], %{}]))

  # Turned off, as distinct from never configured: a `from` key set to
  # `false`, with none of them in use.
  defp turned_off?(doc, from),
    do: not in_use?(doc, from) and Enum.any?(from, &(doc[&1] == false))

  defp old_keys(migration),
    do: Enum.uniq(migration.from_settings_keys ++ Map.keys(migration.move_settings))

  property "a migration runs once, moves and drops the old keys, and grants no more than declared",
    numtests: HalC2.Prop.numtests(200) do
    forall {doc, {migration, asked}} <- {document(), migration()} do
      {result, next} = Migration.apply(doc, @id, migration, asked)
      {again, same} = Migration.apply(next, @id, migration, asked)

      old = old_keys(migration)
      present = Enum.filter(old, &(Map.has_key?(doc, &1) and doc[&1] != nil))

      # Eligibility from the input alone: an old key present and not already
      # migrated. Every assertion below uses this, so a migration that
      # always no-ops (or always runs) fails here.
      ran = present != [] and get_in(doc, ["plugins", @id, "migrated"]) != true
      result_ok = if ran, do: result == :migrated, else: result == :noop

      moved_ok =
        Enum.all?(migration.move_settings, fn {key, to} ->
          own = get_in(doc, ["plugins", @id, "settings"]) || %{}
          expected = if Map.has_key?(own, to), do: own[to], else: doc[key]
          not ran or expected == nil or get_in(next, ["plugins", @id, "settings", to]) == expected
        end)

      granted = get_in(next, ["plugins", @id, "granted"]) || []
      before = get_in(doc, ["plugins", @id, "granted"]) || []

      # Exactly the prior grants, plus (only for a used feature) the
      # declared permissions the plugin asks for: no more, and no fewer.
      expected_granted =
        if ran and in_use?(doc, migration.from_settings_keys) do
          MapSet.union(
            MapSet.new(before),
            MapSet.intersection(MapSet.new(migration.grant_permissions), MapSet.new(asked))
          )
        else
          MapSet.new(before)
        end

      grant_ok = MapSet.new(granted) == expected_granted

      prior_choice = get_in(doc, ["plugins", @id, "enabled"])

      expected_enabled =
        cond do
          prior_choice != nil -> prior_choice
          ran and in_use?(doc, migration.from_settings_keys) -> true
          ran and turned_off?(doc, migration.from_settings_keys) -> false
          true -> nil
        end

      enabled_ok = get_in(next, ["plugins", @id, "enabled"]) == expected_enabled

      (result_ok and again == :noop and same == next and
         (not ran or Enum.all?(old, &(not Map.has_key?(next, &1)))) and
         (not ran or get_in(next, ["plugins", @id, "migrated"]) == true) and
         (result != :noop or next == doc) and
         next["keep"] == doc["keep"] and
         get_in(next, ["plugins", "other"]) == get_in(doc, ["plugins", "other"]) and
         moved_ok and grant_ok and enabled_ok)
      |> when_fail(
        IO.puts("""
        document: #{inspect(doc)}
        migration: #{inspect(migration)} asked: #{inspect(asked)}
        result: #{inspect(result)} next: #{inspect(next)}
        """)
      )
    end
  end
end
