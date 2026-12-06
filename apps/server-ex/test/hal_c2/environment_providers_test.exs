defmodule HalC2.EnvironmentProvidersTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @fake_claude Path.expand("../support/fake_claude.py", __DIR__)

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_command, ["python3", @fake_codex])
    Application.put_env(:hal_c2, :claude_command, ["python3", @fake_claude])

    on_exit(fn ->
      Application.delete_env(:hal_c2, :codex_command)
      Application.delete_env(:hal_c2, :claude_command)
    end)

    start_supervised!(HalC2.Settings)
    :ok
  end

  defp codex, do: Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == "codex"))

  test "a provider carries its instance's trimmed name and accent colour" do
    refute Map.has_key?(codex(), "displayName")

    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        Map.put(settings, "providerInstances", %{
          "codex" => %{
            "driver" => "codex",
            "displayName" => "  Work Codex ",
            "accentColor" => "#ff8800"
          }
        })
      end)

    assert %{"displayName" => "Work Codex", "accentColor" => "#ff8800"} = codex()
  end

  test "without the plugin host, the bundled plugins' providers are offered" do
    drivers = Enum.map(HalC2.Environment.providers(), & &1["driver"])

    assert "codex" in drivers
    assert "grok" in drivers
  end

  test "without the plugin host, Grok is not offered when its bundled plugin is absent" do
    bundled = HalC2.Plugins.Bundled.modules() -- [HalC2.Plugins.Bundled.Grok]
    Application.put_env(:hal_c2, :bundled_plugins, bundled)
    on_exit(fn -> Application.delete_env(:hal_c2, :bundled_plugins) end)

    drivers = Enum.map(HalC2.Environment.providers(), & &1["driver"])

    assert "codex" in drivers
    assert "cursor" in drivers
    refute "grok" in drivers
  end

  test "a blank name is left out" do
    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        Map.put(settings, "providerInstances", %{
          "codex" => %{"driver" => "codex", "displayName" => "  "}
        })
      end)

    refute Map.has_key?(codex(), "displayName")
    refute Map.has_key?(codex(), "accentColor")
  end
end
