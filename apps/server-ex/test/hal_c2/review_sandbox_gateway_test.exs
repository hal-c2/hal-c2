defmodule HalC2.ReviewSandbox.GatewayTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn, only: [put_req_header: 3]

  alias HalC2.ReviewSandbox
  alias HalC2.ReviewSandbox.Gateway

  # A stand-in CLIProxyAPI: reports what it received to the test and answers in two chunks.
  defmodule Upstream do
    @behaviour Plug
    import Plug.Conn

    def init(test), do: test

    def call(conn, test) do
      {:ok, body, conn} = read_body(conn)

      send(
        test,
        {:upstream, conn.method, conn.request_path, conn.query_string, conn.req_headers, body}
      )

      {:ok, conn} =
        conn
        |> put_resp_header("x-upstream", "yes")
        |> send_chunked(201)
        |> chunk("data: one\n\n")

      {:ok, conn} = chunk(conn, "data: two\n\n")
      conn
    end
  end

  # The test's connection, whose review closes while the gateway reads its body.
  defmodule ClosingWhileRead do
    defdelegate send_resp(payload, status, headers, body), to: Plug.Adapters.Test.Conn
    defdelegate send_chunked(payload, status, headers), to: Plug.Adapters.Test.Conn
    defdelegate chunk(payload, body), to: Plug.Adapters.Test.Conn
    defdelegate get_http_protocol(payload), to: Plug.Adapters.Test.Conn

    def read_req_body(%{closes: token} = payload, opts) do
      :ets.delete(HalC2.ReviewSandbox, {:gateway, token})
      Plug.Adapters.Test.Conn.read_req_body(payload, opts)
    end
  end

  @key "real-cliproxyapi-key"

  setup do
    if Process.whereis(ReviewSandbox) == nil, do: start_supervised!(ReviewSandbox)

    server = start_supervised!({Bandit, plug: {Upstream, self()}, port: 0, ip: :loopback})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    entry = %{thread_id: "t", base: "http://127.0.0.1:#{port}", key: @key, deadline: now() + 600}
    :ets.insert(ReviewSandbox, {{:gateway, token}, entry})

    on_exit(fn ->
      :ets.whereis(ReviewSandbox) != :undefined && :ets.delete(ReviewSandbox, {:gateway, token})
    end)

    {:ok, token: token}
  end

  test "forwards inference with the real key in place of the sandbox's token", %{token: token} do
    conn =
      conn(:post, "/review-proxy/#{token}/v1/messages?beta=true", ~s({"model":"m"}))
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("x-api-key", token)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept-encoding", "gzip, br")
      |> Gateway.call(token, ["v1", "messages"])

    assert conn.status == 201
    assert conn.resp_body == "data: one\n\ndata: two\n\n"
    assert Plug.Conn.get_resp_header(conn, "x-upstream") == ["yes"]

    assert_received {:upstream, "POST", "/v1/messages", "beta=true", headers, ~s({"model":"m"})}
    assert {"authorization", "Bearer #{@key}"} in headers
    assert {"x-api-key", @key} in headers
    refute Enum.any?(headers, fn {_, value} -> value =~ token end)
    # A compressed answer's usage could not be read.
    refute List.keymember?(headers, "accept-encoding", 0)
  end

  test "swaps a Gemini ?key= for the real key", %{token: token} do
    conn =
      conn(
        :post,
        "/review-proxy/#{token}/v1beta/models/gemini:generateContent?key=#{token}&alt=sse",
        "{}"
      )
      |> Gateway.call(token, ["v1beta", "models", "gemini:generateContent"])

    assert conn.status == 201
    assert_received {:upstream, "POST", _path, query, headers, _body}
    assert URI.decode_query(query) == %{"key" => @key, "alt" => "sse"}
    assert {"x-goog-api-key", @key} in headers
  end

  test "refuses unknown or expired tokens without reaching CLIProxyAPI", %{token: token} do
    conn =
      conn(:post, "/review-proxy/nope/v1/messages", "{}")
      |> Gateway.call("nope", ["v1", "messages"])

    assert conn.status == 403

    [{key, entry}] = :ets.lookup(ReviewSandbox, {:gateway, token})
    :ets.insert(ReviewSandbox, {key, %{entry | deadline: now() - 1}})

    conn =
      conn(:post, "/review-proxy/#{token}/v1/messages", "{}")
      |> Gateway.call(token, ["v1", "messages"])

    assert conn.status == 403
    refute_received {:upstream, _, _, _, _, _}
  end

  test "sends nothing on for a review that closed while the body was read", %{token: token} do
    conn = conn(:post, "/review-proxy/#{token}/v1/messages", "{}")
    {_, payload} = conn.adapter
    conn = %{conn | adapter: {ClosingWhileRead, Map.put(payload, :closes, token)}}
    conn = Gateway.call(conn, token, ["v1", "messages"])

    assert conn.status == 403
    refute_received {:upstream, _, _, _, _, _}
  end

  test "refuses requests that do not come from loopback", %{token: token} do
    conn =
      conn(:post, "/review-proxy/#{token}/v1/messages", "{}")
      |> Map.put(:remote_ip, {192, 168, 1, 20})
      |> Gateway.call(token, ["v1", "messages"])

    assert conn.status == 403
    refute_received {:upstream, _, _, _, _, _}
  end

  test "refuses HTTP/2, whose requests die with an agent that hangs up", %{token: token} do
    conn =
      conn(:post, "/review-proxy/#{token}/v1/messages", "{}")
      |> put_http_protocol(:"HTTP/2")
      |> Gateway.call(token, ["v1", "messages"])

    assert conn.status == 505
    refute_received {:upstream, _, _, _, _, _}
  end

  test "refuses CLIProxyAPI's management API and path tricks", %{token: token} do
    for rest <- [
          ["v0", "management", "config"],
          ["v8", "management", "api-keys"],
          ["management", "usage"],
          ["v1", "management", "x"],
          ["v1", "..", "v8", "management"],
          ["v1", "%2e%2e", "management"],
          []
        ] do
      conn = conn(:get, "/review-proxy/#{token}") |> Gateway.call(token, rest)
      assert conn.status == 403, "expected #{inspect(rest)} to be refused"
    end

    conn =
      conn(:delete, "/review-proxy/#{token}/v1/models") |> Gateway.call(token, ["v1", "models"])

    assert conn.status == 405
    refute_received {:upstream, _, _, _, _, _}
  end

  # CLIProxyAPI's client key opens more than the model calls the budget counts.
  test "refuses everything of the proxy's that is not a model call", %{token: token} do
    for {method, path} <- [
          {:post, "v1/files"},
          {:get, "v1/files/file-1/content"},
          {:post, "v1/batches"},
          {:post, "v1/messages/batches"},
          {:post, "v1/embeddings"},
          {:post, "v1/images/generations"},
          {:get, "v1/responses"},
          {:get, "v1/responses/resp-1"},
          {:post, "v1/models"},
          {:post, "v1beta/files"},
          {:post, "v1beta/cachedContents"},
          {:post, "v1beta/models/gemini:batchGenerateContent"},
          {:post, "v1beta/models/:generateContent"},
          {:get, "v1beta/models/gemini:generateContent"},
          {:post, "v1beta/models/gemini:generateContent/more"},
          {:post, "api/provider/openai/v1/chat/completions"},
          {:get, "api/provider/openai/v1/models"}
        ] do
      conn = conn(method, "/review-proxy/#{token}/#{path}") |> Gateway.call(token, segments(path))
      assert conn.status == 403, "expected #{method} #{path} to be refused"
    end

    refute_received {:upstream, _, _, _, _, _}
  end

  test "allowed?/2 admits the model calls each agent makes" do
    for {method, path} <- [
          {"POST", "v1/messages"},
          {"POST", "v1/messages/count_tokens"},
          {"POST", "v1/chat/completions"},
          {"POST", "v1/completions"},
          {"POST", "v1/responses"},
          {"POST", "v1/responses/compact"},
          {"GET", "v1/models"},
          {"HEAD", "v1/models"},
          {"GET", "v1/models/gpt-5.5"},
          {"POST", "responses"},
          {"POST", "messages"},
          {"GET", "v1beta/models"},
          {"GET", "v1beta/models/gemini-2.5-pro"},
          {"POST", "v1beta/models/gemini-2.5-pro:generateContent"},
          {"POST", "v1beta/models/gemini-2.5-pro:streamGenerateContent"},
          {"POST", "v1alpha/models/gemini-2.5-pro:countTokens"}
        ] do
      assert Gateway.allowed?(method, segments(path)), "expected #{method} #{path} to be allowed"
    end
  end

  defp segments(path), do: String.split(path, "/")

  defp now, do: System.system_time(:second)
end
