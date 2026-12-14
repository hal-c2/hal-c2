defmodule HalC2.Web.SocketRpcSpanPropTest do
  @moduledoc """
  The laws of the span a socket request leaves (`HalC2.Web.Socket.rpc_span/2`): every
  request but the four diagnostics reads is a `ws.rpc.<method>` span over a websocket; a
  reply the client sees as an error is a failure whose cause is that error, and any other
  reply is a success.
  """
  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Web.Socket

  @untraced ~w(server.getTraceDiagnostics server.getProcessDiagnostics
               server.getProcessResourceHistory server.signalProcess)

  defp method do
    oneof([
      elements(@untraced ++ ~w(server.getSettings orchestration.dispatchCommand plugins.list)),
      let({a, b} <- {utf8(), utf8()}, do: a <> "." <> b)
    ])
  end

  defp reply do
    oneof([
      {:ok, term()},
      {:error, utf8()},
      let(
        {message, tag} <- {utf8(), utf8()},
        do: {:error, %{"message" => message, "_tag" => tag}}
      ),
      let(tag <- utf8(), do: {:error, %{"_tag" => tag}})
    ])
  end

  # What the client is sent for an error reply, as `handle_info({:rpc_reply, ...})` frames it.
  defp client_error({:error, %{} = detail}), do: to_string(detail["message"] || detail["_tag"])
  defp client_error({:error, message}), do: to_string(message)
  defp client_error(_), do: nil

  property "a request is a span naming its method unless it reads diagnostics" do
    forall {method, reply} <- {method(), reply()} do
      case Socket.rpc_span(method, reply) do
        nil ->
          method in @untraced

        {name, attributes, exit} ->
          error = client_error(reply)

          method not in @untraced and name == "ws.rpc." <> method and
            attributes == %{"rpc.method" => method, "rpc.transport" => "websocket"} and
            if(error,
              do: exit == %{"_tag" => "Failure", "cause" => error},
              else: exit == %{"_tag" => "Success"}
            )
      end
    end
  end
end
