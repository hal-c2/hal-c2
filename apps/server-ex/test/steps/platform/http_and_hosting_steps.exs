defmodule HalC2.Steps.Platform.HttpAndHosting do
  @moduledoc "Steps for features/mc/platform/http-and-hosting.feature."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @fake_gh Path.expand("../../support/fake_gh.py", __DIR__)
  @patch "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-a\n+b\n"

  # A project whose origin is on `remote`, with `gh` answered by `rules` (fake_gh.py).
  defp pull_request_project(context, remote, rules) do
    home = context.mc.home
    World.put_app_env(:gh_command, @fake_gh)
    System.put_env("FAKE_GH_RULES", Path.join(home, "gh-rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(home, "gh.log"))

    ExUnit.Callbacks.on_exit(fn ->
      System.delete_env("FAKE_GH_RULES")
      System.delete_env("FAKE_GH_LOG")
    end)

    File.write!(Path.join(home, "gh-rules.json"), JSON.encode!(rules))
    context = World.create_project(context, "widgets")
    root = World.project(context, "widgets").root
    {_, 0} = System.cmd("git", ["remote", "add", "origin", remote], cd: root)
    context
  end

  defp ask_diff(context) do
    ref = %{
      "projectId" => World.project(context, "widgets").id,
      "repository" => "acme/widgets",
      "number" => 5
    }

    response =
      Mc.request(context.mc, :post, "/api/pull-requests/diff",
        bearer: context.access,
        json: ref
      )

    Map.put(context, :response, response)
  end

  step "a browser on another origin sends a preflight request", context do
    response =
      Mc.request(context.mc, :options, "/api/auth/websocket-ticket",
        headers: [
          {"origin", "https://elsewhere.example"},
          {"access-control-request-method", "POST"},
          {"access-control-request-headers", "authorization"}
        ]
      )

    Map.put(context, :response, response)
  end

  step "the MC answers it with no content and allows the request", context do
    assert {204, headers, body} = context.response
    assert body in ["", nil]
    headers = Map.new(headers)
    assert headers["access-control-allow-origin"] == "*"
    assert headers["access-control-allow-methods"] =~ "POST"
    assert headers["access-control-allow-headers"] =~ "authorization"
    context
  end

  step "anyone asks the MC's well-known environment route", context do
    Map.put(
      context,
      :response,
      Mc.request(context.mc, :get, "/.well-known/hal-c2/environment")
    )
  end

  step "it answers with the environment descriptor and MC name", context do
    assert {200, _, descriptor} = context.response
    assert descriptor["environmentId"] == context.mc.environment
    assert is_binary(descriptor["label"])
    assert descriptor["mc"] == Atom.to_string(node())
    context
  end

  step "the list of cluster members", context do
    assert {200, _, %{"cluster" => cluster}} = context.response
    assert [%{"environmentId" => id, "label" => _}] = cluster
    assert id == context.mc.environment
    context
  end

  step "a browser opens the MC's root address", context do
    Map.put(context, :response, Mc.request(context.mc, :get, "/"))
  end

  step "it shows how to paste a pairing link into Add environment", context do
    assert {200, headers, html} = context.response
    assert Map.new(headers)["content-type"] =~ "text/html"
    assert html =~ "pairing link"
    assert html =~ "Add environment"
    context
  end

  step "says links work once and expire after five minutes", context do
    {200, _, html} = context.response
    assert html =~ "Pairing links work once and expire after 5 minutes."
    context
  end

  step "a client requests a route the MC does not have", context do
    Map.put(context, :response, Mc.request(context.mc, :get, "/api/no-such-route"))
  end

  step "a thread's agent with its MCP bearer", context do
    Mc.ensure(HalC2.Mcp)
    context = context |> World.create_project("Work") |> World.create_thread("Agent work")

    %{authorization: authorization} =
      HalC2.Mcp.server(World.thread_id(context, "Agent work"), "codex")

    Map.put(context, :mcp, authorization)
  end

  step "the agent posts an MCP request", context do
    request = %{"jsonrpc" => "2.0", "id" => 7, "method" => "tools/list"}

    response =
      Mc.request(context.mc, :post, "/mcp",
        headers: [{"authorization", context.mcp}],
        json: request
      )

    Map.put(context, :response, response)
  end

  step "the MC answers it on the same request", context do
    assert {200, _, %{"jsonrpc" => "2.0", "id" => 7, "result" => %{"tools" => tools}}} =
             context.response

    assert tools != []
    # Another bearer is not an agent's.
    assert {401, _, _} =
             Mc.request(context.mc, :post, "/mcp",
               bearer: "not-an-agent",
               json: %{"jsonrpc" => "2.0", "id" => 8, "method" => "tools/list"}
             )

    context
  end

  step "an agent opens the MCP route for streaming", context do
    Map.put(context, :response, Mc.request(context.mc, :get, "/mcp"))
  end

  step "the MC answers that the method is not allowed", context do
    assert {405, _, _} = context.response
    context
  end

  step "ending an MCP session always succeeds", context do
    assert {200, _, _} = Mc.request(context.mc, :delete, "/mcp")
    context
  end

  step "a client with orchestration:read", context do
    assert {200, %{"access_token" => access, "scope" => scope}} =
             Mc.exchange(context.mc, HalC2.Auth.create_pairing_token(context.mc.store))

    assert "orchestration:read" in String.split(scope)
    Map.put(context, :access, access)
  end

  step "it asks for a pull request's diff over HTTP", context do
    context
    |> pull_request_project("https://github.com/acme/widgets.git", [
      %{"args" => ["pr diff 5", "--repo github.com/acme/widgets"], "stdout" => @patch}
    ])
    |> ask_diff()
  end

  step "the project's MC answers with the diff", context do
    assert {200, _, %{"patch" => @patch, "truncated" => false}} = context.response
    context
  end

  step ~r/^it asks for a pull request diff and (?<problem>the pull request provider is unavailable|fetching the diff fails)$/,
       %{args: [problem]} = context do
    case problem do
      "the pull request provider is unavailable" ->
        pull_request_project(context, "https://gitlab.com/acme/widgets.git", [])

      "fetching the diff fails" ->
        pull_request_project(context, "https://github.com/acme/widgets.git", [
          %{"args" => ["pr diff 5"], "exit" => 1, "stderr" => "HTTP 500: server error"}
        ])
    end
    |> ask_diff()
  end

  step "a client is receiving a large response or a socket upgrade", context do
    context = World.create_project(context, "stream-drop")
    root = World.project(context, "stream-drop").root
    # 2 MiB, far more than the client's receive buffer, so the MC is still writing.
    File.write!(Path.join(root, "big.bin"), :binary.copy(<<0, 1, 2, 3, 4, 5, 6, 7>>, 256 * 1024))

    {:ok, %{"relativeUrl" => asset_url}} =
      HalC2.Attachments.create_url(%{
        "resource" => %{"_tag" => "draft-workspace-file", "cwd" => root, "path" => "big.bin"}
      })

    listener = Process.whereis(HalC2.Web.Listener)
    assert is_pid(listener)
    Map.merge(context, %{listener: listener, large_asset_path: asset_url})
  end

  step "the client disconnects before the MC finishes writing", context do
    port = context.mc.port
    opts = [:binary, active: false, recbuf: 4096, linger: {true, 0}]

    # A download hung up after its first bytes.
    before = handlers(context.listener)
    {:ok, http} = :gen_tcp.connect({127, 0, 0, 1}, port, opts)

    :ok =
      :gen_tcp.send(
        http,
        "GET #{context.large_asset_path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
      )

    {:ok, _head} = :gen_tcp.recv(http, 64, 5_000)
    [http_handler] = handlers(context.listener) -- before

    # A socket hung up as soon as it was upgraded.
    {:ok, ws} = :gen_tcp.connect({127, 0, 0, 1}, port, opts)

    :ok =
      :gen_tcp.send(
        ws,
        "GET /ws?protocol=#{HalC2.Web.Protocol.version()}&token=#{HalC2.Web.token()} HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
      )

    {:ok, "HTTP/1.1 101" <> _} = :gen_tcp.recv(ws, 0, 5_000)
    [ws_handler] = handlers(context.listener) -- [http_handler | before]

    dropped = for handler <- [http_handler, ws_handler], do: Process.monitor(handler)
    :ok = :gen_tcp.close(http)
    :ok = :gen_tcp.close(ws)
    Map.put(context, :dropped, dropped)
  end

  step "the MC drops that connection", context do
    for ref <- context.dropped, do: assert_receive({:DOWN, ^ref, :process, _, _}, 5_000)
    assert Process.whereis(HalC2.Web.Listener) == context.listener
    context
  end

  step "every other client keeps being served", context do
    assert {200, _, %{"environmentId" => id}} =
             Mc.request(context.mc, :get, "/.well-known/hal-c2/environment")

    assert id == context.mc.environment

    assert {:ok, client} =
             HalC2.Test.WsClient.connect(context.mc.port, "/ws?token=#{HalC2.Web.token()}")

    client = HalC2.Test.WsClient.send_json(client, %{"t" => "ping"})
    assert {%{"t" => "pong"}, _} = Mc.await(client, &(&1["t"] == "pong"))
    context
  end

  defp handlers(listener) do
    {:ok, pids} = ThousandIsland.connection_pids(listener)
    pids
  end
end
