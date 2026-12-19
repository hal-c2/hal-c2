defmodule HalC2.ReviewSandbox.Gateway do
  @moduledoc """
  Loopback-only, per-review token-scoped HTTP reverse proxy between a sandboxed
  code-review agent (`HalC2.ReviewSandbox`) and CLIProxyAPI.

  Mounted on `HalC2.Web.Router` at `/review-proxy/:token/*path` ahead of
  `Plug.Parsers` so every `AgentSandbox` tier — Linux bubblewrap, macOS Seatbelt,
  and Linux KVM microVM — reaches CLIProxyAPI through the MC loopback port
  already bridged into the sandbox:

  - The sandbox receives only an ephemeral per-review bearer token, never the
    host's real CLIProxyAPI client key or any provider OAuth/API credentials.
  - Only model inference paths are forwarded; CLIProxyAPI's management API
    (`/v0/management/*`, `/v8/management/*`, `/management/*`, path traversal)
    is rejected with `403`.
  - Revoking or closing the review sandbox deletes the token in ETS immediately,
    cutting off both new requests and in-flight streaming responses.
  - Each response's reported usage is charged to the review's token budget as it
    streams (`HalC2.ReviewSandbox.Meter`).
  """

  import Plug.Conn

  alias HalC2.ReviewSandbox.Meter

  @max_body_bytes 32 * 1024 * 1024
  @connect_timeout_ms 15_000
  @idle_timeout_ms 300_000

  @allowed_methods ~w(GET POST HEAD)

  @hop_by_hop MapSet.new(~w(
    connection
    keep-alive
    proxy-authenticate
    proxy-authorization
    te
    trailer
    trailers
    transfer-encoding
    upgrade
  ))

  @stripped_req_headers MapSet.union(
                          @hop_by_hop,
                          MapSet.new(~w(
                            host
                            content-length
                            authorization
                            x-api-key
                            x-goog-api-key
                            api-key
                          ))
                        )

  @stripped_resp_headers MapSet.put(@hop_by_hop, "content-length")

  @doc "Handles a `/review-proxy/:token/*rest` request on `HalC2.Web.Router`."
  @spec call(Plug.Conn.t(), String.t(), [String.t()]) :: Plug.Conn.t()
  def call(conn, token, rest) when is_binary(token) and is_list(rest) do
    cond do
      not HalC2.Web.local_request?(conn) ->
        json_error(conn, 403, "Review proxy is only reachable from loopback.")

      conn.method not in @allowed_methods ->
        json_error(conn, 405, "Method #{conn.method} is not allowed on the review proxy.")

      not allowed_path?(rest) ->
        json_error(conn, 403, "Path is not permitted on the review proxy.")

      true ->
        case HalC2.ReviewSandbox.lookup_gateway(token) do
          {:ok, entry} ->
            forward(conn, token, rest, entry)

          :error ->
            json_error(conn, 403, "Review sandbox proxy token is invalid or expired.")
        end
    end
  end

  @doc """
  Whether `segments` (the path segments after `/review-proxy/:token`) name an
  allowed model inference endpoint. Management, admin, OAuth, and traversal
  paths are always rejected.
  """
  @spec allowed_path?([String.t()]) :: boolean()
  def allowed_path?(segments) when is_list(segments) do
    with true <- segments != [],
         true <- Enum.all?(segments, &safe_segment?/1) do
      case Enum.map(segments, &String.downcase/1) do
        ["v1", first | _] when first not in ~w(management admin auth oauth config debug) ->
          true

        ["v1beta", first | _] when first not in ~w(management admin auth oauth config debug) ->
          true

        ["v1alpha", first | _] when first not in ~w(management admin auth oauth config debug) ->
          true

        ["api", "provider", _provider | rest] when rest != [] ->
          not Enum.any?(rest, &(&1 in ~w(management admin auth oauth config debug)))

        ["responses"] ->
          true

        ["messages"] ->
          true

        ["messages", "count_tokens"] ->
          true

        ["chat", "completions"] ->
          true

        ["completions"] ->
          true

        ["embeddings"] ->
          true

        ["models"] ->
          true

        ["models", _model] ->
          true

        _ ->
          false
      end
    else
      _ -> false
    end
  end

  def allowed_path?(_other), do: false

  defp safe_segment?(seg) when is_binary(seg) do
    lower = String.downcase(seg)

    seg != "" and
      seg not in [".", ".."] and
      not String.contains?(seg, ["/", "\\", <<0>>, "\r", "\n"]) and
      not String.contains?(lower, ["%2e", "%2f", "%5c", "%00"])
  end

  defp safe_segment?(_), do: false

  # --- Upstream forwarding over Mint.HTTP ------------------------------------------------

  defp forward(conn, token, rest, entry) do
    with {:ok, body, conn} <- read_full_body(conn),
         {:ok, target} <- parse_upstream(entry.base, rest, conn.query_string, entry.key) do
      headers = build_request_headers(conn.req_headers, rest, entry.key, target.host_header, body)

      case connect_upstream(target) do
        {:ok, mint} ->
          try do
            stream_request(
              conn,
              {token, entry.thread_id},
              mint,
              conn.method,
              target,
              headers,
              body
            )
          after
            _ = Mint.HTTP.close(mint)
          end

        {:error, reason} ->
          json_error(
            conn,
            502,
            "Could not reach CLIProxyAPI upstream: #{format_error(reason)}"
          )
      end
    else
      {:error, :body_too_large, conn} ->
        json_error(conn, 413, "Request body exceeds review proxy limit.")

      {:error, reason} ->
        json_error(conn, 502, "Review proxy request failed: #{format_error(reason)}")
    end
  end

  defp read_full_body(conn), do: read_full_body(conn, [], 0)

  defp read_full_body(conn, acc, size) do
    case read_body(conn, length: 1_048_576, read_length: 262_144) do
      {:ok, chunk, conn} ->
        if size + byte_size(chunk) > @max_body_bytes do
          {:error, :body_too_large, conn}
        else
          {:ok, IO.iodata_to_binary(Enum.reverse([chunk | acc])), conn}
        end

      {:more, chunk, conn} ->
        next = size + byte_size(chunk)

        if next > @max_body_bytes do
          {:error, :body_too_large, conn}
        else
          read_full_body(conn, [chunk | acc], next)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_upstream(base, rest, query_string, upstream_key) do
    case URI.parse(base) do
      %URI{scheme: scheme, host: host, port: port, path: base_path}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        scheme_atom = if scheme == "https", do: :https, else: :http
        port = port || if(scheme_atom == :https, do: 443, else: 80)
        prefix = String.trim_trailing(base_path || "", "/")
        encoded_rest = Enum.map_join(rest, "/", &URI.encode(&1, fn c -> c != ?/ end))
        path = prefix <> "/" <> encoded_rest
        query = rewrite_query(query_string, upstream_key)
        path_and_query = if query == "", do: path, else: path <> "?" <> query

        default_port? =
          (scheme_atom == :http and port == 80) or (scheme_atom == :https and port == 443)

        host_header = if default_port?, do: host, else: "#{host}:#{port}"

        {:ok,
         %{
           scheme: scheme_atom,
           host: host,
           port: port,
           host_header: host_header,
           path_and_query: path_and_query
         }}

      _ ->
        {:error, :invalid_upstream}
    end
  end

  # Gemini SDKs sometimes pass `?key=<api_key>` in the query string. Replace any
  # dummy sandbox key with the real CLIProxyAPI key on the host side.
  defp rewrite_query("", _upstream_key), do: ""
  defp rewrite_query(nil, _upstream_key), do: ""

  defp rewrite_query(query_string, upstream_key) do
    query_string
    |> URI.query_decoder()
    |> Enum.map(fn
      {"key", _dummy} -> {"key", upstream_key}
      pair -> pair
    end)
    |> URI.encode_query()
  rescue
    _ -> query_string
  end

  defp build_request_headers(req_headers, rest, upstream_key, host_header, body) do
    had_x_api_key? = Enum.any?(req_headers, fn {k, _} -> String.downcase(k) == "x-api-key" end)

    had_x_goog_key? =
      Enum.any?(req_headers, fn {k, _} -> String.downcase(k) == "x-goog-api-key" end)

    first = rest |> List.first("") |> String.downcase()
    second = rest |> Enum.at(1, "") |> String.downcase()

    anthropic? =
      had_x_api_key? or first == "messages" or (first == "v1" and second == "messages")

    gemini? = had_x_goog_key? or first in ~w(v1beta v1alpha)

    forwarded =
      for {name, value} <- req_headers,
          down = String.downcase(name),
          not MapSet.member?(@stripped_req_headers, down) do
        {down, value}
      end

    auth =
      [{"authorization", "Bearer #{upstream_key}"}] ++
        if(anthropic?, do: [{"x-api-key", upstream_key}], else: []) ++
        if(gemini?, do: [{"x-goog-api-key", upstream_key}], else: [])

    length_header =
      if byte_size(body) > 0,
        do: [{"content-length", Integer.to_string(byte_size(body))}],
        else: []

    [{"host", host_header} | auth ++ length_header ++ forwarded]
  end

  defp connect_upstream(%{scheme: :https, host: host, port: port}) do
    transport_opts = [
      timeout: @connect_timeout_ms,
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]

    Mint.HTTP.connect(:https, host, port, protocols: [:http1], transport_opts: transport_opts)
  end

  defp connect_upstream(%{scheme: :http, host: host, port: port}) do
    Mint.HTTP.connect(:http, host, port,
      protocols: [:http1],
      transport_opts: [timeout: @connect_timeout_ms]
    )
  end

  defp stream_request(conn, {token, thread_id}, mint, method, target, headers, body) do
    if HalC2.ReviewSandbox.watch_gateway(token, thread_id) do
      try do
        case Mint.HTTP.request(mint, method, target.path_and_query, headers, body) do
          {:ok, mint, ref} ->
            acc = %{status: nil, headers: [], started: false, thread_id: thread_id, meter: nil}
            loop_response(conn, token, mint, ref, acc)

          {:error, _mint, reason} ->
            json_error(conn, 502, "Upstream request failed: #{format_error(reason)}")
        end
      after
        HalC2.ReviewSandbox.unwatch_gateway(thread_id)
      end
    else
      json_error(conn, 403, "The review's sandbox closed.")
    end
  end

  # Takes only the upstream socket's messages, so the request process keeps the rest.
  defp loop_response(conn, token, mint, ref, acc) do
    receive do
      message
      when (is_tuple(message) and tuple_size(message) == 3 and
              elem(message, 0) in [:tcp, :ssl, :tcp_error, :ssl_error]) or
             (is_tuple(message) and tuple_size(message) == 2 and
                elem(message, 0) in [:tcp_closed, :ssl_closed]) ->
        case Mint.HTTP.stream(mint, message) do
          :unknown ->
            loop_response(conn, token, mint, ref, acc)

          {:ok, mint, responses} ->
            handle_responses(conn, token, mint, ref, acc, responses)

          {:error, _mint, reason, _responses} ->
            if acc.started,
              do: conn,
              else: json_error(conn, 502, "Upstream stream failed: #{format_error(reason)}")
        end

      # The review closed: its upstream request ends with it (the caller closes `mint`).
      {:review_sandbox_closed, thread_id} when thread_id == acc.thread_id ->
        if acc.started, do: conn, else: json_error(conn, 403, "The review's sandbox closed.")
    after
      @idle_timeout_ms ->
        if acc.started,
          do: conn,
          else: json_error(conn, 504, "Upstream CLIProxyAPI timed out.")
    end
  end

  defp handle_responses(conn, token, mint, ref, acc, []) do
    loop_response(conn, token, mint, ref, acc)
  end

  defp handle_responses(conn, token, mint, ref, acc, [item | rest]) do
    case item do
      {:status, ^ref, status} ->
        handle_responses(conn, token, mint, ref, %{acc | status: status}, rest)

      {:headers, ^ref, headers} ->
        filtered =
          for {name, value} <- headers,
              down = String.downcase(name),
              not MapSet.member?(@stripped_resp_headers, down) do
            {down, value}
          end

        conn =
          conn
          |> merge_resp_headers(filtered)
          |> send_chunked(acc.status || 200)

        meter = filtered |> List.keyfind("content-type", 0, {nil, nil}) |> elem(1) |> Meter.new()
        acc = %{acc | headers: filtered, started: true, meter: meter}
        handle_responses(conn, token, mint, ref, acc, rest)

      {:data, ^ref, data} ->
        if HalC2.ReviewSandbox.gateway_active?(token) do
          conn =
            if acc.started do
              conn
            else
              send_chunked(conn, acc.status || 200)
            end

          acc = metered(acc, data)

          case Plug.Conn.chunk(conn, data) do
            {:ok, conn} ->
              handle_responses(conn, token, mint, ref, %{acc | started: true}, rest)

            {:error, _closed} ->
              conn
          end
        else
          # Review sandbox closed mid-stream; sever immediately.
          conn
        end

      {:done, ^ref} ->
        if acc.meter, do: HalC2.ReviewSandbox.charged(acc.thread_id, Meter.finish(acc.meter))
        if acc.started, do: conn, else: send_resp(conn, acc.status || 200, "")

      {:error, ^ref, reason} ->
        if acc.started,
          do: conn,
          else: json_error(conn, 502, "Upstream error: #{format_error(reason)}")

      _other ->
        handle_responses(conn, token, mint, ref, acc, rest)
    end
  end

  # Charges what `data` reports to the review as it streams, so a long answer counts
  # before it ends. Data before any headers has no meter.
  defp metered(%{meter: nil} = acc, _data), do: acc

  defp metered(acc, data) do
    {meter, tokens} = Meter.feed(acc.meter, data)
    HalC2.ReviewSandbox.charged(acc.thread_id, tokens)
    %{acc | meter: meter}
  end

  defp json_error(conn, status, message) do
    body = JSON.encode!(%{"error" => %{"message" => message}})

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, body)
  end

  defp format_error(reason) when is_exception(reason), do: Exception.message(reason)
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end
