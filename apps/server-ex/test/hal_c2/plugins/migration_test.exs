defmodule HalC2.Plugins.MigrationTest do
  @moduledoc """
  The dotted keys of `HalC2.Plugins.Migration` (a setting nested in a map, as
  the core's observability endpoints were), which the top-level cases in
  `prop/hal_c2/plugin_migration_prop_test.exs` do not name.
  """
  use ExUnit.Case, async: true

  alias HalC2.Plugins.Migration

  @migration %{
    from_settings_keys:
      ~w(observability.otlpTracesUrl observability.otlpMetricsUrl observability.otlpLogsUrl),
    move_settings: %{
      "observability.otlpTracesUrl" => "otlpTracesUrl",
      "observability.otlpMetricsUrl" => "otlpMetricsUrl",
      "observability.otlpLogsUrl" => "otlpLogsUrl"
    },
    grant_permissions: ~w(observability:export diagnostics:read)
  }
  @asked ~w(observability:export diagnostics:read)

  defp apply(settings), do: Migration.apply(settings, "observability", @migration, @asked)

  test "a configured endpoint moves out of the nested map, which leaves with it" do
    settings = %{
      "observability" => %{
        "otlpTracesUrl" => "http://localhost:4318/v1/traces",
        "otlpMetricsUrl" => "",
        "otlpLogsUrl" => ""
      },
      "other" => "kept"
    }

    assert {:migrated, %{"other" => "kept"} = next} = apply(settings)
    refute Map.has_key?(next, "observability")

    assert next["plugins"]["observability"] == %{
             "migrated" => true,
             "enabled" => true,
             "granted" => @asked,
             "settings" => %{
               "otlpTracesUrl" => "http://localhost:4318/v1/traces",
               "otlpMetricsUrl" => "",
               "otlpLogsUrl" => ""
             }
           }
  end

  test "endpoints nobody set are dropped with the plugin left off and ungranted" do
    settings = %{"observability" => %{"otlpTracesUrl" => "", "otlpMetricsUrl" => ""}}

    assert {:migrated, next} = apply(settings)
    refute Map.has_key?(next, "observability")
    config = next["plugins"]["observability"]
    assert config["migrated"] == true
    refute Map.has_key?(config, "enabled")
    refute Map.has_key?(config, "granted")
  end

  test "a value the plugin already has wins, and an unrelated nested key stays" do
    settings = %{
      "observability" => %{
        "otlpTracesUrl" => "http://old.example/v1/traces",
        "unrelated" => "stays"
      },
      "plugins" => %{
        "observability" => %{"settings" => %{"otlpTracesUrl" => "http://own.example/"}}
      }
    }

    assert {:migrated, next} = apply(settings)
    assert next["observability"] == %{"unrelated" => "stays"}
    assert next["plugins"]["observability"]["settings"]["otlpTracesUrl"] == "http://own.example/"
  end

  test "a path through a value that is not a map is not there, and nothing runs twice" do
    assert {:noop, %{"observability" => "http://old.example/"}} =
             apply(%{"observability" => "http://old.example/"})

    assert {:migrated, next} =
             apply(%{"observability" => %{"otlpTracesUrl" => "http://x.example/"}})

    assert {:noop, ^next} = apply(next)
  end
end
