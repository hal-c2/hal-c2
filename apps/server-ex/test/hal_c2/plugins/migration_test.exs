defmodule HalC2.Plugins.MigrationTest do
  use ExUnit.Case, async: true

  alias HalC2.Plugins.Migration

  @migrates %{
    "settingsKey" => "observability",
    "fields" => ~w(otlpTracesUrl otlpMetricsUrl otlpLogsUrl)
  }
  @asked ~w(observability:export diagnostics:read)

  defp move(settings), do: Migration.move(settings, "observability", @migrates, @asked)

  test "a configured endpoint moves, turns the plugin on and drops the old key" do
    settings = %{
      "observability" => %{
        "otlpTracesUrl" => "http://localhost:4318/v1/traces",
        "otlpMetricsUrl" => "",
        "otlpLogsUrl" => ""
      },
      "other" => "kept"
    }

    assert %{"other" => "kept"} = next = move(settings)
    refute Map.has_key?(next, "observability")

    assert next["plugins"]["observability"] == %{
             "enabled" => true,
             "granted" => @asked,
             "settings" => %{
               "otlpTracesUrl" => "http://localhost:4318/v1/traces",
               "otlpMetricsUrl" => "",
               "otlpLogsUrl" => ""
             }
           }
  end

  test "endpoints nobody set are dropped with the plugin left off" do
    settings = %{"observability" => %{"otlpTracesUrl" => "", "otlpMetricsUrl" => "  "}}

    assert next = move(settings)
    refute Map.has_key?(next, "observability")
    assert get_in(next, ["plugins", "observability", "enabled"]) != true
  end

  test "settings the plugin already has are never overwritten, and the old key stays" do
    settings = %{
      "observability" => %{"otlpTracesUrl" => "http://old.example/v1/traces"},
      "plugins" => %{
        "observability" => %{"settings" => %{"otlpTracesUrl" => "http://own.example/"}}
      }
    }

    assert move(settings) == :noop
  end

  test "no legacy key, a legacy value that is not a map, and no declaration are no-ops" do
    assert move(%{"other" => 1}) == :noop
    assert move(%{"observability" => "http://old.example/"}) == :noop
    assert Migration.move(%{"observability" => %{}}, "observability", %{}, @asked) == :noop
  end

  test "fields the declaration does not name stay behind, and moving again is a no-op" do
    settings = %{
      "observability" => %{
        "otlpTracesUrl" => "http://localhost:4318/v1/traces",
        "somethingElse" => "gone with the key"
      }
    }

    assert next = move(settings)

    assert next["plugins"]["observability"]["settings"] == %{
             "otlpTracesUrl" => "http://localhost:4318/v1/traces"
           }

    assert move(next) == :noop
  end

  # Found by prop/hal_c2/plugins_migration_prop_test.exs: a field holding `false`
  # was dropped by the comprehension that gathered the moved fields.
  test "a moved field holding false still moves" do
    settings = %{
      "observability" => %{
        "otlpTracesUrl" => "http://localhost:4318/v1/traces",
        "otlpMetricsUrl" => false
      }
    }

    assert move(settings)["plugins"]["observability"]["settings"] == %{
             "otlpTracesUrl" => "http://localhost:4318/v1/traces",
             "otlpMetricsUrl" => false
           }
  end
end
