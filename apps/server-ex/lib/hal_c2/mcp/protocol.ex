defmodule HalC2.Mcp.Protocol do
  @moduledoc """
  The two eras of MCP that `POST /mcp` answers.

  A client of 2025-06-18 or before opens a session with `initialize`. From 2026-07-28
  there is no session: every request names its version and the client's capabilities in
  `params._meta`, repeats its version, method and tool name in headers, and may ask
  `server/discover` what the server speaks
  (https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http).
  """

  @initialized "2025-06-18"
  @stateless "2026-07-28"
  @versions [@stateless, @initialized]

  @version "io.modelcontextprotocol/protocolVersion"
  @capabilities "io.modelcontextprotocol/clientCapabilities"
  @server_info "io.modelcontextprotocol/serverInfo"

  @header_mismatch -32_020
  @unsupported_version -32_022
  @invalid_params -32_602

  @doc "The versions this server speaks, newest first."
  def versions, do: @versions

  @doc """
  The version `initialize` answers a client that asked for `requested`: that one, or
  2025-06-18 when it named none or one that has no `initialize`.
  """
  def initialized(requested) when is_binary(requested) and requested < @stateless, do: requested
  def initialized(_requested), do: @initialized

  @doc """
  Whether `request` is of the stateless era, by its own `_meta` or its version header.
  `initialize` never is: only a client of the era before sends it.
  """
  def stateless?(%{"method" => "initialize"}, _headers), do: false

  def stateless?(request, headers) do
    header = headers["mcp-protocol-version"]
    version = meta(request)[@version]

    (is_binary(header) and header >= @stateless) or
      (is_binary(version) and version >= @stateless)
  end

  @doc """
  `:ok` when a stateless request is well formed and its headers say what its body says,
  else `{:error, code, message, data}` for an HTTP 400.

  A notification (no `id`) is always `:ok`: it gets no answer, it need not carry a
  request's `_meta`, and a 400 for one is fatal to clients that send
  `notifications/roots/list_changed` or `notifications/cancelled` bare (#4457).
  """
  def check(request, _headers) when not is_map_key(request, "id"), do: :ok

  def check(request, headers) do
    meta = meta(request)
    version = meta[@version]

    cond do
      not is_binary(version) ->
        {:error, @invalid_params, "params._meta needs #{@version}.", nil}

      headers["mcp-protocol-version"] != version ->
        mismatch("MCP-Protocol-Version", "params._meta #{@version}")

      version not in @versions ->
        {:error, @unsupported_version, "Unsupported protocol version",
         %{"supported" => @versions, "requested" => version}}

      not is_map(meta[@capabilities]) ->
        {:error, @invalid_params, "params._meta needs #{@capabilities}.", nil}

      plain(headers["mcp-method"]) != request["method"] ->
        mismatch("Mcp-Method", "method")

      request["method"] == "tools/call" and not named?(request, headers["mcp-name"]) ->
        mismatch("Mcp-Name", "params.name")

      true ->
        :ok
    end
  end

  @doc """
  The headers that go with `message`, for a bridge that posts what its client wrote:
  a stateless request's, and none for an earlier client's.
  """
  def headers(message) do
    case meta(message)[@version] do
      version when is_binary(version) and version >= @stateless ->
        name = if message["method"] == "tools/call", do: message["params"]["name"]

        for {header, value} <- [
              {"mcp-protocol-version", version},
              {"mcp-method", message["method"]},
              {"mcp-name", name}
            ],
            is_binary(value),
            into: %{},
            do: {header, encoded(value)}

      _ ->
        %{}
    end
  end

  @doc """
  `response` as the era of `request` has it: a stateless result says it is complete and
  who answered. An earlier client's is left as it is.
  """
  def answered(response, %{"method" => "initialize"}), do: response

  def answered({status, headers, %{"result" => %{} = result} = reply} = response, request) do
    if meta(request)[@version] == @stateless do
      meta = Map.put(result["_meta"] || %{}, @server_info, server_info())
      result = Map.merge(result, %{"resultType" => "complete", "_meta" => meta})
      {status, headers, %{reply | "result" => result}}
    else
      response
    end
  end

  def answered(response, _request), do: response

  @doc "The server's name and version, as both eras give them."
  def server_info, do: %{"name" => "hal-c2", "version" => "0.1.0"}

  defp mismatch(header, field),
    do: {:error, @header_mismatch, "The #{header} header must be there and match #{field}.", nil}

  defp named?(%{"params" => %{"name" => name}}, header) when is_binary(header),
    do: plain(header) == name

  defp named?(_request, _header), do: false

  # A value no plain header can carry goes as `=?base64?<UTF-8 in Base64>?=`.
  defp encoded(value) do
    if value =~ ~r/\A[\x21-\x7e]([\x20-\x7e]*[\x21-\x7e])?\z/ and
         not String.starts_with?(value, "=?base64?"),
       do: value,
       else: "=?base64?" <> Base.encode64(value) <> "?="
  end

  defp plain("=?base64?" <> rest = header) do
    with true <- String.ends_with?(rest, "?="),
         {:ok, value} <- Base.decode64(String.slice(rest, 0..-3//1)) do
      value
    else
      _ -> header
    end
  end

  defp plain(header), do: header

  defp meta(%{"params" => %{"_meta" => %{} = meta}}), do: meta
  defp meta(_request), do: %{}
end
