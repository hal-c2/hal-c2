defmodule HalC2.Devices.HostTokensTest do
  @moduledoc """
  How the EAS and Simlock hosts of Settings and their tokens are kept, past what
  `features/settings/device-hosts.feature` says of them.
  """
  # Sets the MC's home.
  use ExUnit.Case, async: false

  alias HalC2.Devices.HostTokens
  alias HalC2.{Redact, Rpc, Settings}
  alias HalC2.Test.Mc

  @moduletag :tmp_dir

  @saved %{"valueRedacted" => true}
  @token "simlock-pool-token"

  setup %{tmp_dir: dir} do
    Mc.start(dir)
    Mc.ensure(Settings)
    :ok
  end

  test "a gateway is its origin, however the address is written" do
    for url <- [
          "https://pool.example",
          "https://POOL.example/",
          "https://pool.example:443/v1/agent-device"
        ],
        do: assert(HostTokens.gateway(url) == "https://pool.example")

    for url <- ["pool.example", "ftp://pool.example", "https://", "https://u:p@pool.example", nil],
        do: assert(HostTokens.gateway(url) == nil)
  end

  test "a token stays with a pool's other fields, and goes with its gateway" do
    {:ok, _} = pool(%{"agentToken" => %{"value" => @token}})
    {:ok, _} = pool(%{"label" => "Renamed", "maxLeases" => 3})
    assert HostTokens.token("simlockDeviceHosts", "pool", Settings.settings()) == {:ok, @token}

    # The same gateway in other words keeps it.
    {:ok, _} = pool(%{"gatewayUrl" => "https://pool.example/v1/agent-device"})
    assert HostTokens.token("simlockDeviceHosts", "pool", Settings.settings()) == {:ok, @token}

    for sent <- [%{}, %{"agentToken" => @saved}] do
      {:ok, _} =
        pool(%{"gatewayUrl" => "https://pool.example", "agentToken" => %{"value" => @token}})

      {:ok, _} = pool(Map.put(sent, "gatewayUrl", "https://other.example"))
      assert HostTokens.token("simlockDeviceHosts", "pool", Settings.settings()) == :none
      refute read()["simlockDeviceHosts"]["pool"]["agentToken"]
    end
  end

  test "a token goes back to no gateway once the pool has left it" do
    {:ok, _} = pool(%{"agentToken" => %{"value" => @token}})
    {:ok, _} = pool(%{"gatewayUrl" => "https://other.example"})
    {:ok, _} = pool(%{"gatewayUrl" => "https://pool.example"})
    assert HostTokens.token("simlockDeviceHosts", "pool", Settings.settings()) == :none
  end

  test "settings.json holds no token, and a refused save does not repeat it" do
    {:ok, _} = pool(%{"agentToken" => %{"value" => @token}})
    refute File.read!(Path.join(HalC2.Paths.config_dir(), "settings.json")) =~ @token

    for fields <- [
          %{"agentToken" => %{"value" => @token <> " x"}},
          %{"agentToken" => %{"value" => @token <> "x"}, "maxLeases" => 0},
          %{"agentToken" => %{"value" => @token <> "x"}, "gatewayUrl" => "pool"},
          %{"agentToken" => @token}
        ] do
      assert {:error, %{"_tag" => "ServerSettingsError"} = error} = pool(fields)
      refute inspect(error) =~ @token
    end
  end

  test "a host's id is not one another device host has" do
    {:ok, _} = pool(%{})
    eas = %{"easDeviceHosts" => %{"pool" => %{"label" => "Cloud iPhone"}}}
    assert {:error, %{"message" => message}} = write(eas)
    assert message =~ "must be unique"
  end

  test "what is logged of a request or a settings document has no device host's token" do
    typed = %{"gatewayUrl" => "https://pool.example", "agentToken" => @token}
    saved = %{"easDeviceHosts" => %{"e" => %{"accessToken" => %{"value" => @token}}}}
    for term <- [typed, saved], do: refute(inspect(Redact.term(term)) =~ @token)
  end

  defp pool(fields) do
    held = read()["simlockDeviceHosts"]["pool"]
    new = %{"label" => "Lab pool", "gatewayUrl" => "https://pool.example"}
    write(%{"simlockDeviceHosts" => %{"pool" => Map.merge(held || new, fields)}})
  end

  defp read do
    {:ok, %{"settings" => settings}} = Rpc.handle("hal-c2.readSettings", %{})
    settings
  end

  defp write(changes) do
    {:ok, %{"settings" => settings, "version" => version}} =
      Rpc.handle("hal-c2.readSettings", %{})

    Rpc.handle("hal-c2.writeSettings", %{
      "settings" => Map.merge(settings, changes),
      "version" => version
    })
  end
end
