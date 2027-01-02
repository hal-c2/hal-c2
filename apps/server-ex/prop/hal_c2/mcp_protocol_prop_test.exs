defmodule HalC2.McpProtocolPropTest do
  @moduledoc """
  The laws of `HalC2.Mcp.Protocol`: a stateless request with the headers a bridge puts on
  it is taken, whatever its tool is called, and one with any header gone or saying
  something else is refused.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Mcp.Protocol

  property "a request is taken with its own headers and with no others",
    numtests: HalC2.Prop.numtests(300) do
    forall {method, name, other} <- {method(), utf8(), utf8()} do
      request = %{
        "id" => 1,
        "method" => method,
        "params" => %{
          "name" => name,
          "_meta" => %{
            "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities" => %{}
          }
        }
      }

      headers = Protocol.headers(request)
      # What HTTP carries unharmed: printable ASCII with no space at either end.
      plain? =
        Enum.all?(headers, fn {_, v} -> v =~ ~r/\A[\x20-\x7e]+\z/ and v == String.trim(v) end)

      plain? and Protocol.stateless?(request, headers) and
        Protocol.check(request, headers) == :ok and
        Enum.all?(headers, fn {header, value} ->
          refused?(request, Map.delete(headers, header)) and
            (other in [value, name, method] or
               refused?(request, Map.put(headers, header, other)))
        end)
    end
  end

  # A notification has no answer to refuse in: whatever it carries, it is taken (#4457).
  property "a notification is taken, whatever it carries",
    numtests: HalC2.Prop.numtests(100) do
    forall {method, version} <-
             {utf8(), oneof(["2026-07-28", "2025-11-25", "2025-06-18", nil])} do
      notification =
        if version do
          %{
            "method" => method,
            "params" => %{"_meta" => %{"io.modelcontextprotocol/protocolVersion" => version}}
          }
        else
          %{"method" => method}
        end

      Protocol.check(notification, %{}) == :ok and
        Protocol.check(notification, %{"mcp-protocol-version" => "2026-07-28"}) == :ok
    end
  end

  defp refused?(request, headers),
    do: match?({:error, -32_020, _, _}, Protocol.check(request, headers))

  defp method, do: oneof(["tools/call", "tools/list", "server/discover", utf8()])
end
