defmodule HalC2.ProbeTimeoutTest do
  use ExUnit.Case, async: false

  alias HalC2.ProbeTimeout
  alias HalC2.Test.Mc.World

  @drivers %{
    "codex" => "HAL_C2_CODEX_PROBE_TIMEOUT_MS",
    "claudeAgent" => "HAL_C2_CLAUDE_PROBE_TIMEOUT_MS",
    "cursor" => "HAL_C2_CURSOR_PROBE_TIMEOUT_MS",
    "antigravity" => "HAL_C2_ANTIGRAVITY_PROBE_TIMEOUT_MS",
    "grok" => "HAL_C2_GROK_PROBE_TIMEOUT_MS",
    "pi" => "HAL_C2_PI_PROBE_TIMEOUT_MS",
    "muse" => "HAL_C2_MUSE_PROBE_TIMEOUT_MS",
    "opencode" => "HAL_C2_OPENCODE_PROBE_TIMEOUT_MS",
    "acpRegistry" => "HAL_C2_ACP_REGISTRY_PROBE_TIMEOUT_MS"
  }

  test "a provider's variable extends its own checks and no other's" do
    for {driver, name} <- @drivers do
      assert ProbeTimeout.variable(driver) == name
      World.put_os_env(name, "60000")

      for other <- Map.keys(@drivers) do
        assert ProbeTimeout.ms(other, "no-such-instance", 25_000) ==
                 if(other == driver, do: 60_000, else: 25_000)
      end

      World.put_os_env(name, nil)
    end
  end

  test "a phase keeps its default over a shorter or an unusable value" do
    for value <- [
          "1000",
          "",
          " ",
          "bad",
          "0",
          "-1",
          "60000.5",
          "60000ms",
          "Infinity",
          "2147483648"
        ] do
      World.put_os_env("HAL_C2_CLAUDE_PROBE_TIMEOUT_MS", value)
      assert ProbeTimeout.ms("claudeAgent", "claudeAgent", 25_000) == 25_000, inspect(value)
    end

    World.put_os_env("HAL_C2_CLAUDE_PROBE_TIMEOUT_MS", "2147483647")
    assert ProbeTimeout.ms("claudeAgent", "claudeAgent", 25_000) == 2_147_483_647
  end

  test "an instance's own variable goes before the MC's, for that instance alone" do
    start_supervised!(HalC2.Settings)
    on_exit(fn -> HalC2.Settings.update(&Map.delete(&1, "providerInstances")) end)

    slow = %{
      "driver" => "claudeAgent",
      "enabled" => false,
      "environment" => [%{"name" => "HAL_C2_CLAUDE_PROBE_TIMEOUT_MS", "value" => "90000"}]
    }

    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "providerInstances", %{"claude-slow" => slow}))
    assert ProbeTimeout.ms("claudeAgent", "claude-slow", 20_000) == 90_000
    assert ProbeTimeout.ms("claudeAgent", "claudeAgent", 20_000) == 20_000

    World.put_os_env("HAL_C2_CLAUDE_PROBE_TIMEOUT_MS", "60000")
    assert ProbeTimeout.ms("claudeAgent", "claude-slow", 20_000) == 90_000
    assert ProbeTimeout.ms("claudeAgent", "claudeAgent", 20_000) == 60_000
  end
end
