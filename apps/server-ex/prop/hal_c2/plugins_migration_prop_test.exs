defmodule HalC2.PluginsMigrationPropTest do
  @moduledoc """
  The laws of `HalC2.Plugins.Migration.move/4`: moving is idempotent, touches
  nothing but the legacy key and the plugin's own record, turns the plugin on
  exactly when a moved field held a value, and never overwrites settings the
  plugin already has. The module holds no state, so these are plain `forall`s.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Plugins.Migration

  @id "observability"
  @key "observability"
  @fields ~w(otlpTracesUrl otlpMetricsUrl otlpLogsUrl)
  @migrates %{"settingsKey" => @key, "fields" => @fields}
  @asked ~w(observability:export diagnostics:read)

  # A settings document: some other keys, maybe the legacy key with any of the
  # fields set, blank or absent (and junk beside them), maybe a plugins record
  # whose settings are empty or the plugin's own.
  defp document do
    let {other, legacy, held} <-
          {map(resize(6, utf8()), resize(8, utf8())), legacy(),
           oneof([nil, %{}, %{"otlpTracesUrl" => "own"}])} do
      base = other |> Map.delete(@key) |> Map.delete("plugins")
      base = if legacy == :absent, do: base, else: Map.put(base, @key, legacy)

      case held do
        nil -> base
        settings -> Map.put(base, "plugins", %{@id => %{"settings" => settings}})
      end
    end
  end

  defp legacy do
    oneof([
      :absent,
      let(values <- list(oneof([resize(10, utf8()), "  ", integer(), boolean(), ["nested"]]))) do
        @fields
        |> Enum.zip(values ++ ["", "", ""])
        |> Map.new()
        |> Map.put("unrelated", "kept out")
      end
    ])
  end

  defp move(settings), do: Migration.move(settings, @id, @migrates, @asked)

  defp moved(settings) do
    case move(settings) do
      :noop -> settings
      next -> next
    end
  end

  property "moving twice is moving once", numtests: HalC2.Prop.numtests(100), max_size: 30 do
    forall settings <- document() do
      once = moved(settings)
      move(once) == :noop or moved(once) == once
    end
  end

  property "nothing outside the legacy key and the plugin's record changes",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall settings <- document() do
      next = moved(settings)
      rest = &Map.drop(&1, [@key, "plugins"])

      rest.(next) == rest.(settings) and
        Map.drop(next["plugins"] || %{}, [@id]) == Map.drop(settings["plugins"] || %{}, [@id])
    end
  end

  property "a moved document no longer holds the legacy key, unless the plugin had settings",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall settings <- document() do
      held = get_in(settings, ["plugins", @id, "settings"])

      case move(settings) do
        :noop -> held not in [nil, %{}] or not is_map(settings[@key])
        next -> not Map.has_key?(next, @key)
      end
    end
  end

  property "the plugin is on with the moved values exactly when one field held a value",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall settings <- document() do
      legacy = settings[@key]
      held = get_in(settings, ["plugins", @id, "settings"])

      used? =
        is_map(legacy) and
          Enum.any?(@fields, fn field ->
            case legacy[field] do
              value when is_binary(value) -> String.trim(value) != ""
              value when is_number(value) -> true
              value -> value == true
            end
          end)

      case {move(settings), held not in [nil, %{}]} do
        {:noop, true} ->
          true

        {:noop, false} ->
          not is_map(legacy)

        {next, false} ->
          config = next["plugins"][@id]

          if used? do
            config["enabled"] == true and config["granted"] == @asked and
              Enum.all?(@fields, fn field ->
                value = legacy[field]

                not (is_binary(value) or is_number(value) or is_boolean(value)) or
                  config["settings"][field] == value
              end)
          else
            get_in(next, ["plugins", @id, "enabled"]) != true
          end

        {_next, true} ->
          false
      end
    end
  end
end
