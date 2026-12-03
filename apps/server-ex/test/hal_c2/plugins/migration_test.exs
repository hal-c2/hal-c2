defmodule HalC2.Plugins.MigrationTest do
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
end
