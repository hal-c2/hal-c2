defmodule HalC2.McpProtocolTest do
  use ExUnit.Case, async: true

  alias HalC2.Mcp.Protocol

  @version "io.modelcontextprotocol/protocolVersion"
  @capabilities "io.modelcontextprotocol/clientCapabilities"

  defp request(method, params \\ %{}, meta \\ %{}) do
    meta = Map.merge(%{@version => "2026-07-28", @capabilities => %{}}, meta)
    %{"id" => 1, "method" => method, "params" => Map.put(params, "_meta", meta)}
  end

  test "a request of 2026-07-28 is refused when its headers do not say what it says" do
    call = request("tools/call", %{"name" => "task_status"})
    headers = Protocol.headers(call)

    assert headers == %{
             "mcp-protocol-version" => "2026-07-28",
             "mcp-method" => "tools/call",
             "mcp-name" => "task_status"
           }

    assert Protocol.check(call, headers) == :ok

    for header <- Map.keys(headers) do
      assert {:error, -32_020, _, nil} = Protocol.check(call, Map.delete(headers, header))
      assert {:error, -32_020, _, nil} = Protocol.check(call, Map.put(headers, header, "other"))
    end
  end

  # `mcp_protocol_prop_test.exs` found the method compared as it was sent, undecoded.
  test "a method or name no plain header can carry is sent encoded and read back" do
    for name <- ["", "søk", " padded ", "=?base64?c8O4aw==?="] do
      call = request("tools/call", %{"name" => name})
      assert "=?base64?" <> _ = Protocol.headers(call)["mcp-name"]
      assert Protocol.check(call, Protocol.headers(call)) == :ok

      other = request(name)
      assert Protocol.check(other, Protocol.headers(other)) == :ok
    end
  end

  test "a request that leaves out what every request must carry is refused" do
    bare = %{"id" => 1, "method" => "tools/list"}
    headers = %{"mcp-protocol-version" => "2026-07-28", "mcp-method" => "tools/list"}
    assert Protocol.stateless?(bare, headers)
    assert {:error, -32_602, _, nil} = Protocol.check(bare, headers)

    assert {:error, -32_602, _, nil} =
             Protocol.check(request("tools/list", %{}, %{@capabilities => nil}), headers)
  end

  test "a version this server does not speak is answered with those it does" do
    later = request("tools/list", %{}, %{@version => "2099-01-01"})

    assert {:error, -32_022, _,
            %{"supported" => ["2026-07-28", "2025-06-18"], "requested" => "2099-01-01"}} =
             Protocol.check(later, Protocol.headers(later))

    # `initialize` is the era before, which 2026-07-28 and later have not.
    for version <- ["2099-01-01", "2026-07-28", nil],
        do: assert(Protocol.initialized(version) == "2025-06-18")

    assert Protocol.initialized("2025-03-26") == "2025-03-26"
  end

  # hal-c2/hal-c2#4457: Antigravity's Go client aborts the turn when a stateless
  # notification gets HTTP 400, so one must never be refused for request-only `_meta`.
  test "a stateless notification is never refused, whatever it carries" do
    headers = %{"mcp-protocol-version" => "2026-07-28"}

    for notification <- [
          %{"method" => "notifications/roots/list_changed"},
          %{"method" => "notifications/cancelled"},
          %{"method" => "notifications/cancelled", "params" => %{"requestId" => 1}},
          %{
            "method" => "notifications/roots/list_changed",
            "params" => %{"_meta" => %{@version => "2026-07-28"}}
          }
        ] do
      assert Protocol.stateless?(notification, headers)
      assert Protocol.check(notification, headers) == :ok
      assert Protocol.check(notification, %{}) == :ok
    end
  end

  test "a version before the stateless era in _meta is not stateless" do
    for version <- ["2025-11-25", "2025-03-26", "2024-11-05"] do
      request = %{
        "id" => 1,
        "method" => "tools/list",
        "params" => %{"_meta" => %{@version => version}}
      }

      refute Protocol.stateless?(request, %{})
      refute Protocol.stateless?(request, %{"mcp-protocol-version" => version})
    end

    assert Protocol.stateless?(
             %{
               "id" => 1,
               "method" => "tools/list",
               "params" => %{"_meta" => %{@version => "2026-07-28"}}
             },
             %{}
           )
  end

  test "a client of the era before is neither checked nor answered differently" do
    list = %{"id" => 1, "method" => "tools/list"}
    response = {200, %{}, %{"id" => 1, "result" => %{"tools" => []}}}

    for headers <- [%{}, %{"mcp-protocol-version" => "2025-06-18"}],
        do: refute(Protocol.stateless?(list, headers))

    refute Protocol.stateless?(request("initialize"), %{})
    assert Protocol.answered(response, list) == response
    assert Protocol.headers(list) == %{}
  end
end
