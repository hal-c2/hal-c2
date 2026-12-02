defmodule HalC2.PluginMigrationPropTest do
  @moduledoc """
  The laws of `HalC2.Plugins.Migration`, the pure rule that takes a core
  feature's settings over into a bundled plugin's on the first MC start that
  has it: it runs once, the old keys leave the document, the moved values
  land without overwriting the plugin's own, it is turned on only when a key
  that names use was in use (and the user had not already chosen), and it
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
    forall {doc, {migration, asked}} <- {document(), migration()} do
      {result, next} = Migration.apply(doc, @id, migration, asked)
      {again, same} = Migration.apply(next, @id, migration, asked)

      old = old_keys(migration)
      present = Enum.filter(old, &(Map.has_key?(doc, &1) and doc[&1] != nil))

      ran =
        result == :migrated and present != [] and
          get_in(doc, ["plugins", @id, "migrated"]) != true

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
          ((ran and in_use?(doc, migration.from_settings_keys)) or granted == before)

      prior_choice = get_in(doc, ["plugins", @id, "enabled"])

      enabled_ok =
        case {ran, prior_choice} do
          {true, nil} ->
            get_in(next, ["plugins", @id, "enabled"]) ==
              if(in_use?(doc, migration.from_settings_keys), do: true, else: nil)

          {_ran, choice} ->
            get_in(next, ["plugins", @id, "enabled"]) == choice
        end

      (result in [:migrated, :noop] and again == :noop and same == next and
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

  # An old key may name a setting nested in a map, written with dots
  # (`observability.otlpTracesUrl`): the same laws over the value at that path.
  @nested ~w(otlpTracesUrl otlpMetricsUrl otlpLogsUrl)
  @dotted %{
    from_settings_keys: Enum.map(@nested, &"observability.#{&1}"),
    move_settings: Map.new(@nested, &{"observability.#{&1}", &1}),
    grant_permissions: ["p1"]
  }

  defp nested_document do
    let {leaves, extra, own, keep} <-
          {list({elements(@nested), value()}), oneof([:absent, {"unrelated", "stays"}]),
           list({elements(@nested), value()}), value()} do
      observability =
        Map.new(leaves)
        |> then(fn map ->
          if extra == :absent, do: map, else: Map.put(map, "unrelated", "stays")
        end)

      %{
        "observability" => observability,
        "keep" => keep,
        "plugins" => %{@id => %{"granted" => [], "settings" => Map.new(own)}}
      }
    end
  end

  property "a dotted migration moves the nested values and prunes only what it empties",
    numtests: HalC2.Prop.numtests(200) do
    forall doc <- nested_document() do
      {result, next} = Migration.apply(doc, @id, @dotted, ["p1", "p2"])
      {again, same} = Migration.apply(next, @id, @dotted, ["p1", "p2"])

      leaves = doc["observability"] || %{}
      own = get_in(doc, ["plugins", @id, "settings"]) || %{}
      present = Enum.filter(@nested, &(leaves[&1] != nil))
      ran = result == :migrated and present != []
      used = Enum.any?(@nested, &(leaves[&1] not in [nil, false, "", [], %{}]))

      moved_ok =
        Enum.all?(@nested, fn field ->
          expected = if Map.has_key?(own, field), do: own[field], else: leaves[field]

          not ran or expected == nil or
            get_in(next, ["plugins", @id, "settings", field]) == expected
        end)

      left_ok =
        not ran or
          case next["observability"] do
            nil -> not Map.has_key?(leaves, "unrelated")
            rest -> rest == %{"unrelated" => "stays"}
          end

      (result in [:migrated, :noop] and again == :noop and same == next and
         (result != :noop or next == doc) and next["keep"] == doc["keep"] and
         moved_ok and left_ok and
         get_in(next, ["plugins", @id, "enabled"]) == if(ran and used, do: true, else: nil) and
         (get_in(next, ["plugins", @id, "granted"]) || []) ==
           if(ran and used, do: ["p1"], else: []))
      |> when_fail(
        IO.puts("""
        document: #{inspect(doc)}
        result: #{inspect(result)} next: #{inspect(next)}
        """)
      )
    end
  end
end
