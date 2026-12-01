defmodule HalC2.McpConnectorsTest do
  use ExUnit.Case, async: false

  alias HalC2.Mcp.Connectors

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    on_exit(fn -> Application.delete_env(:hal_c2, :home) end)
    :ok
  end

  defp connector(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "c1",
        "name" => "github",
        "transport" => "stdio",
        "command" => "github-mcp",
        "args" => ["--read-only"],
        "env" => [
          %{"name" => "PLAIN", "value" => "yes"},
          %{"name" => "TOKEN", "value" => "s3cret", "sensitive" => true}
        ],
        "headers" => []
      },
      overrides
    )
  end

  defp settings(connectors, extra \\ %{}),
    do: Map.merge(%{"mcpConnectors" => connectors}, extra)

  test "sealing moves a sensitive value out of the document and reads it back for a session" do
    {sealed, true} = Connectors.seal(settings([connector()]), %{})

    assert [%{"env" => [plain, token]}] = sealed["mcpConnectors"]
    assert plain == %{"name" => "PLAIN", "value" => "yes"}
    assert token["value"] == ""
    assert token["valueRedacted"] == true
    refute inspect(sealed) =~ "s3cret"

    assert [enabled] = Connectors.enabled(sealed)
    assert enabled.name == "github"
    assert enabled.transport == {:stdio, "github-mcp", ["--read-only"]}
    assert enabled.env == [{"PLAIN", "yes"}, {"TOKEN", "s3cret"}]
  end

  test "a redacted entry sent back keeps the stored secret, and dropping it forgets it" do
    {sealed, _} = Connectors.seal(settings([connector()]), %{})

    {again, false} = Connectors.seal(sealed, sealed)

    assert Connectors.enabled(again) |> hd() |> Map.fetch!(:env) |> List.keyfind("TOKEN", 0) ==
             {"TOKEN", "s3cret"}

    {dropped, true} = Connectors.seal(settings([]), sealed)
    assert dropped["mcpConnectors"] == []
    # The secret is gone with the connector: re-adding a redacted entry under
    # the same name reads back empty rather than a secret that is not there.
    assert [enabled] = Connectors.enabled(sealed)
    assert List.keyfind(enabled.env, "TOKEN", 0) == {"TOKEN", ""}
  end

  test "a value made plain forgets its secret and is carried in the document" do
    {sealed, _} = Connectors.seal(settings([connector()]), %{})

    plain =
      connector(%{
        "env" => [%{"name" => "TOKEN", "value" => "now-plain"}]
      })

    {next, true} = Connectors.seal(settings([plain]), sealed)
    assert [%{"env" => [%{"name" => "TOKEN", "value" => "now-plain"}]}] = next["mcpConnectors"]
    assert [enabled] = Connectors.enabled(sealed)
    assert List.keyfind(enabled.env, "TOKEN", 0) == {"TOKEN", ""}
  end

  test "enabled skips disabled, per-project disabled, reserved, duplicate and malformed connectors" do
    connectors = [
      connector(),
      connector(%{"id" => "c2", "name" => "off", "enabled" => false}),
      connector(%{"id" => "c3", "name" => "project-off"}),
      connector(%{"id" => "c4", "name" => "hal-c2"}),
      connector(%{"id" => "c5", "name" => "github", "command" => "other"}),
      connector(%{"id" => "c6", "name" => "no command!", "command" => ""}),
      %{"id" => "c7", "name" => "incomplete"},
      "not a connector"
    ]

    {sealed, _} = Connectors.seal(settings(connectors, %{"disabledMcpConnectors" => ["c3"]}), %{})

    assert [%{name: "github", transport: {:stdio, "github-mcp", _}}] =
             Connectors.enabled(sealed)
  end

  test "an HTTP connector needs an http(s) url and keeps its headers, sealed ones read back" do
    http =
      connector(%{
        "transport" => "http",
        "url" => "https://mcp.example.test/v1",
        "headers" => [
          %{"name" => "Authorization", "value" => "Bearer xyz", "sensitive" => true},
          %{"name" => "X-Plain", "value" => "1"}
        ]
      })

    {sealed, _} = Connectors.seal(settings([http]), %{})
    refute inspect(sealed) =~ "xyz"

    assert [enabled] = Connectors.enabled(sealed)
    assert enabled.transport == {:http, "https://mcp.example.test/v1"}
    assert enabled.headers == [{"Authorization", "Bearer xyz"}, {"X-Plain", "1"}]

    assert [] =
             Connectors.enabled(
               settings([connector(%{"transport" => "http", "url" => "ftp://x"})])
             )
  end

  test "provider shapes carry each connector in the adapter's native form" do
    {sealed, _} =
      Connectors.seal(
        settings([
          connector(),
          connector(%{
            "id" => "c2",
            "name" => "remote",
            "transport" => "http",
            "url" => "https://mcp.example.test",
            "headers" => [
              %{"name" => "Authorization", "value" => "Bearer xyz", "sensitive" => true}
            ]
          })
        ]),
        %{}
      )

    connectors = Connectors.enabled(sealed)

    assert %{
             "github" => %{
               "type" => "stdio",
               "command" => "github-mcp",
               "env" => %{"TOKEN" => "s3cret"}
             },
             "remote" => %{
               "type" => "http",
               "url" => "https://mcp.example.test",
               "headers" => %{"Authorization" => "Bearer xyz"}
             }
           } = Connectors.claude(connectors)

    assert %{
             "github" => %{"command" => "github-mcp", "env" => %{"PLAIN" => "yes"}},
             "remote" => %{
               "url" => "https://mcp.example.test",
               "http_headers" => %{"Authorization" => "Bearer xyz"}
             }
           } = Connectors.codex(connectors)

    # Muse takes only the HTTP connector, as an optional server.
    assert %{
             "remote" => %{
               "transport" => "streamableHttp",
               "mode" => "optional",
               "url" => "https://mcp.example.test"
             }
           } = Connectors.muse(connectors)

    refute Map.has_key?(Connectors.muse(connectors), "github")

    # ACP: stdio always, HTTP only for an agent that advertises it.
    assert [%{"name" => "github", "command" => "github-mcp"}] = Connectors.acp(connectors, %{})

    assert [
             %{"name" => "github"},
             %{
               "name" => "remote",
               "type" => "http",
               "headers" => [%{"name" => "Authorization", "value" => "Bearer xyz"}]
             }
           ] = Connectors.acp(connectors, %{"mcpCapabilities" => %{"http" => true}})
  end

  test "Claude's server map keeps HAL-C2's own server beside the connectors" do
    servers =
      HalC2.Claude.Protocol.mcp_servers(
        %{url: "http://127.0.0.1:1/mcp", authorization: "Bearer t"},
        Connectors.enabled(settings([connector()]))
      )

    assert servers["hal-c2"]["url"] == "http://127.0.0.1:1/mcp"
    assert servers["github"]["command"] == "github-mcp"

    assert %{"github" => _} =
             HalC2.Claude.Protocol.mcp_servers(nil, Connectors.enabled(settings([connector()])))
  end

  test "settings keep a connector's secret out of the document a client reads" do
    start_supervised!(HalC2.Settings)

    assert {:ok, _} = HalC2.Settings.put(%{"mcpConnectors" => [connector()]}, 0)

    {stored, _version} = HalC2.Settings.get()
    refute inspect(stored) =~ "s3cret"
    assert [%{"env" => [_, %{"valueRedacted" => true}]}] = stored["mcpConnectors"]

    assert [enabled] = Connectors.enabled(stored)
    assert List.keyfind(enabled.env, "TOKEN", 0) == {"TOKEN", "s3cret"}
  end
end
