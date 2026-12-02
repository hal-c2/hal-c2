defmodule HalC2.PluginMigrationPropTest do
  @moduledoc """
  The laws of `HalC2.Plugins.Migration`, the pure rule that takes a core
  feature's settings over into a bundled plugin's on the first MC start that
  has it: it runs once, the old keys leave the document, the moved values
  land without overwriting the plugin's own, it is turned on only when a key
  that names use was in use — or the feature's data is in the store's meta,
  for a feature that kept no settings (`from_store_meta`, passed here as the
  generated `meta_used?`) — and the user had not already chosen, and it
  grants exactly the declared permissions the plugin asks for. The host's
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

  defp old_keys(migration),
    do: Enum.uniq(migration.from_settings_keys ++ Map.keys(migration.move_settings))

  property "a migration runs once, moves and drops the old keys, and grants no more than declared",
    numtests: HalC2.Prop.numtests(200) do
    forall {doc, {migration, asked}, meta_used?} <- {document(), migration(), boolean()} do
      {result, next} = Migration.apply(doc, @id, migration, asked, meta_used?)
      {again, same} = Migration.apply(next, @id, migration, asked, meta_used?)

      old = old_keys(migration)
      present = Enum.filter(old, &(Map.has_key?(doc, &1) and doc[&1] != nil))

      should_run =
        (present != [] or meta_used?) and
          get_in(doc, ["plugins", @id, "migrated"]) != true

      ran = result == :migrated and should_run

      used? = meta_used? or in_use?(doc, migration.from_settings_keys)

      moved_ok =
        Enum.all?(migration.move_settings, fn {key, to} ->
          own = get_in(doc, ["plugins", @id, "settings"]) || %{}
          expected = if Map.has_key?(own, to), do: own[to], else: doc[key]
          not ran or expected == nil or get_in(next, ["plugins", @id, "settings", to]) == expected
        end)

      granted = get_in(next, ["plugins", @id, "granted"]) || []
      before = get_in(doc, ["plugins", @id, "granted"]) || []

      grant_ok =
        Enum.all?(granted, &(&1 in before or (&1 in migration.grant_permissions and &1 in asked))) and
          Enum.all?(before, &(&1 in granted)) and
          if ran and used? do
            # Exactly the declared permissions the plugin asks for, no others:
            # the meta-only path (no settings key present, `meta_used?`) lands here too.
            Enum.sort(granted) ==
              Enum.sort(
                Enum.uniq(before ++ Enum.filter(migration.grant_permissions, &(&1 in asked)))
              )
          else
            granted == before
          end

      prior_choice = get_in(doc, ["plugins", @id, "enabled"])

      enabled_ok =
        case {ran, prior_choice} do
          {true, nil} ->
            get_in(next, ["plugins", @id, "enabled"]) == if(used?, do: true, else: nil)

          {_ran, choice} ->
            get_in(next, ["plugins", @id, "enabled"]) == choice
        end

      (result == :migrated == should_run and again == :noop and same == next and
         (not ran or Enum.all?(old, &(not Map.has_key?(next, &1)))) and
         (not ran or get_in(next, ["plugins", @id, "migrated"]) == true) and
         (result != :noop or next == doc) and
         next["keep"] == doc["keep"] and
         get_in(next, ["plugins", "other"]) == get_in(doc, ["plugins", "other"]) and
         moved_ok and grant_ok and enabled_ok)
      |> when_fail(
        IO.puts("""
        document: #{inspect(doc)}
        migration: #{inspect(migration)} asked: #{inspect(asked)} meta_used?: #{inspect(meta_used?)}
        result: #{inspect(result)} next: #{inspect(next)}
        """)
      )
    end
  end
end
