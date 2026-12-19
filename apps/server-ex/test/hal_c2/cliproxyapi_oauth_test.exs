Code.require_file("../../../../plugins/cliproxyapi/mc/oauth.ex", __DIR__)

defmodule HalC2.CliProxyApiOauthTest do
  use ExUnit.Case, async: true

  alias HalC2Plugins.CliProxyApi.OAuth

  test "all built-in redirect and device providers are offered" do
    providers = OAuth.providers()
    assert length(providers) == 8

    for id <- ~w(claude codex antigravity devin) do
      assert %{"flow" => "redirect"} = Enum.find(providers, &(&1["id"] == id))
    end

    for id <- ["kimi", "kimi-ai", "xai", "meta"] do
      assert %{"flow" => "device"} = Enum.find(providers, &(&1["id"] == id))
    end
  end

  test "a device sign-in exposes its code and completes or fails by state" do
    assert {:ok, session} =
             OAuth.start(
               "kimi",
               %{
                 "flow" => "device",
                 "user_code" => "ABCD-1234",
                 "expires_in" => 900,
                 "url" => "https://example.invalid/device",
                 "state" => "state-1"
               },
               []
             )

    assert session == %{
             "provider" => "kimi",
             "label" => "Kimi",
             "flow" => "device",
             "userCode" => "ABCD-1234",
             "expiresIn" => 900,
             "url" => "https://example.invalid/device",
             "state" => "state-1",
             "status" => "wait",
             "error" => nil
           }

    assert {:waiting, ^session} = OAuth.update(session, %{"status" => "pending"})
    assert {:complete, nil} = OAuth.update(session, %{"status" => "ok"})

    assert {:error, %{"status" => "error", "error" => "denied"}} =
             OAuth.update(session, %{"status" => "error", "error" => "denied"})
  end

  test "plugin OAuth providers are additive and malformed entries are ignored" do
    dynamic =
      OAuth.discover(%{
        "plugins" => [
          %{"oauthProviders" => [%{"id" => "zai", "label" => "Z.ai", "flow" => "device"}]},
          %{"id" => "broken", "flow" => "sometimes"}
        ]
      })

    assert dynamic == [%{"id" => "zai", "label" => "Z.ai", "flow" => "device"}]
    assert Enum.map(OAuth.merge(dynamic), & &1["id"]) |> List.last() == "zai"

    assert OAuth.start("zai", %{"state" => "s", "url" => "https://example.invalid"}, dynamic) ==
             {:ok,
              %{
                "provider" => "zai",
                "label" => "Z.ai",
                "flow" => "device",
                "userCode" => nil,
                "expiresIn" => nil,
                "url" => "https://example.invalid",
                "state" => "s",
                "status" => "wait",
                "error" => nil
              }}
  end

  test "malformed plugin discovery and sign-in replies are ignored safely" do
    assert OAuth.discover(%{
             "plugins" => [
               %{"oauth" => %{"id" => "not-a-list"}},
               %{"id" => "custom", "oauth" => true},
               %{"id" => "custom", "oauth" => "device"},
               %{"oauthProviders" => 42},
               %{"oauth_providers" => false}
             ]
           }) == []

    assert {:error, message} = OAuth.start("claude", "not-json-object")
    assert message =~ "did not start"
  end

  test "targeted reauthentication forwards the credential selectors" do
    assert OAuth.query(%{"provider" => "claude", "name" => "one.json", "authIndex" => 2}) == [
             provider: "claude",
             name: "one.json",
             auth_index: 2
           ]

    assert OAuth.query(%{"provider" => "claude", "name" => %{"bad" => 1}, "authIndex" => []}) == [
             provider: "claude"
           ]
  end
end
