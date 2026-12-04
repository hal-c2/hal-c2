defmodule HalC2.Plugins.MigrationTest do
  @moduledoc """
  The choice a migration records (used / turned off / never configured) and
  the dotted keys of `HalC2.Plugins.Migration` (a setting nested in a map, as
  the core's observability endpoints were), which the cases in
  `prop/hal_c2/plugin_migration_prop_test.exs` do not all name.
  """
  use ExUnit.Case, async: true

  alias HalC2.Plugins.Migration

  @migration %{
    from_settings_keys: ["clockEnabled"],
    move_settings: %{"clockColor" => "color"},
    grant_permissions: ["threads:read"]
  }
  @asked ["threads:read"]

  defp migrate(settings, migration \\ @migration),
    do: Migration.apply(settings, "clock", migration, @asked)

  defp config(settings), do: get_in(settings, ["plugins", "clock"]) || %{}

  test "a feature the user turned off stays off, past the plugin's default" do
    assert {:migrated, next} = migrate(%{"clockEnabled" => false, "clockColor" => "red"})
    assert config(next)["enabled"] == false
    assert config(next)["granted"] in [nil, []]
  end

  test "a saved choice for the plugin wins over the turned-off feature" do
    settings = %{"clockEnabled" => false, "plugins" => %{"clock" => %{"enabled" => true}}}
    assert {:migrated, next} = migrate(settings)
    assert config(next)["enabled"] == true
  end

  test "a key that is present but unconfigured records no choice" do
    for empty <- ["", [], %{}] do
      assert {:migrated, next} = migrate(%{"clockEnabled" => empty})
      refute Map.has_key?(config(next), "enabled")
    end
  end

  test "a moved key alone records no choice" do
    assert {:migrated, next} = migrate(%{"clockColor" => "red"})
    refute Map.has_key?(config(next), "enabled")
    assert config(next)["settings"]["color"] == "red"
  end

  test "an absent old key is a noop that writes nothing" do
    settings = %{"other" => 1}
    assert {:noop, ^settings} = migrate(settings)
  end

  @dotted_migration %{
    from_settings_keys:
      ~w(observability.otlpTracesUrl observability.otlpMetricsUrl observability.otlpLogsUrl),
    move_settings: %{
      "observability.otlpTracesUrl" => "otlpTracesUrl",
      "observability.otlpMetricsUrl" => "otlpMetricsUrl",
      "observability.otlpLogsUrl" => "otlpLogsUrl"
    },
    grant_permissions: ~w(observability:export diagnostics:read)
  }
  @dotted_asked ~w(observability:export diagnostics:read)

  defp apply_dotted(settings),
    do: Migration.apply(settings, "observability", @dotted_migration, @dotted_asked)

  test "a configured endpoint moves out of the nested map, which leaves with it" do
    settings = %{
      "observability" => %{
        "otlpTracesUrl" => "http://localhost:4318/v1/traces",
        "otlpMetricsUrl" => "",
        "otlpLogsUrl" => ""
      },
      "other" => "kept"
    }

    assert {:migrated, %{"other" => "kept"} = next} = apply_dotted(settings)
    refute Map.has_key?(next, "observability")

    assert next["plugins"]["observability"] == %{
             "migrated" => true,
             "enabled" => true,
             "granted" => @dotted_asked,
             "settings" => %{
               "otlpTracesUrl" => "http://localhost:4318/v1/traces",
               "otlpMetricsUrl" => "",
               "otlpLogsUrl" => ""
             }
           }
  end

  test "endpoints nobody set are dropped with the plugin left off and ungranted" do
    settings = %{"observability" => %{"otlpTracesUrl" => "", "otlpMetricsUrl" => ""}}

    assert {:migrated, next} = apply_dotted(settings)
    refute Map.has_key?(next, "observability")
    obs_config = next["plugins"]["observability"]
    assert obs_config["migrated"] == true
    refute Map.has_key?(obs_config, "enabled")
    refute Map.has_key?(obs_config, "granted")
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

    assert {:migrated, next} = apply_dotted(settings)
    assert next["observability"] == %{"unrelated" => "stays"}
    assert next["plugins"]["observability"]["settings"]["otlpTracesUrl"] == "http://own.example/"
  end

  test "a path through a value that is not a map is not there, and nothing runs twice" do
    assert {:noop, %{"observability" => "http://old.example/"}} =
             apply_dotted(%{"observability" => "http://old.example/"})

    assert {:migrated, next} =
             apply_dotted(%{"observability" => %{"otlpTracesUrl" => "http://x.example/"}})

    assert {:noop, ^next} = apply_dotted(next)
  end
end
