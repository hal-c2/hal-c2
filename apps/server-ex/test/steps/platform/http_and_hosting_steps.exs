defmodule HalC2.Steps.Platform.HttpAndHosting do
  @moduledoc "Steps for features/mc/platform/http-and-hosting.feature."
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.WsClient

  @fake_gh Path.expand("../../support/fake_gh.py", __DIR__)
  @patch "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-a\n+b\n"

  # A project whose origin is on `remote`, with `gh` answered by `rules` (fake_gh.py).
  defp pull_request_project(context, remote, rules) do
    context = context |> fake_gh(rules) |> World.create_project("widgets")
    root = World.project(context, "widgets").root
    {_, 0} = System.cmd("git", ["remote", "add", "origin", remote], cd: root)
    context
  end

  defp fake_gh(context, rules) do
    home = context.mc.home
    World.put_app_env(:gh_command, @fake_gh)
    System.put_env("FAKE_GH_RULES", Path.join(home, "gh-rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(home, "gh.log"))

    ExUnit.Callbacks.on_exit(fn ->
      System.delete_env("FAKE_GH_RULES")
      System.delete_env("FAKE_GH_LOG")
    end)

    File.write!(Path.join(home, "gh-rules.json"), JSON.encode!(rules))
    context
  end

  defp ask_diff(context, title \\ "widgets") do
    ref = %{
      "projectId" => World.project(context, title).id,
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

  # Several projects, as which machine's row the shell lists first differs from id to id.
  step "two MCs in a cluster hold projects of the same ids, each with checkouts of its own",
       context do
    {mc, peer} = Mc.cluster(context.mc)
    context = Map.merge(context, %{mc: mc, peer: peer, clients: %{}})
    ids = for i <- 1..8, do: "shared-#{i}"

    theirs = Map.new(ids, &{&1, World.git_repo(context, "peer-#{&1}")})
    ours = Map.new(ids, &{&1, World.git_repo(context, "own-#{&1}")})

    for root <- Map.values(theirs) ++ Map.values(ours),
        do: World.git!(root, ~w(remote add origin https://github.com/acme/widgets.git))

    rules =
      for root <- Map.values(theirs) ++ Map.values(ours),
          do: %{"args" => ["pr diff 5"], "cwd" => root, "stdout" => patch_of(root)}

    context = fake_gh(context, rules)

    fake_env = Map.new(~w(FAKE_GH_RULES FAKE_GH_LOG), &{&1, System.fetch_env!(&1)})
    :ok = :erpc.call(peer.name, System, :put_env, [fake_env])
    :ok = :erpc.call(peer.name, Application, :put_env, [:hal_c2, :gh_command, @fake_gh])

    for {id, root} <- theirs do
      {:ok, _} =
        :erpc.call(peer.name, HalC2.Projects, :mutate, [
          %{
            "type" => "project.create",
            "projectId" => id,
            "title" => id,
            "workspaceRoot" => root
          }
        ])

      await_peer_row(peer.name, id)
    end

    context =
      Enum.reduce(ours, context, fn {id, root}, context ->
        World.create_project(context, id, %{"projectId" => id, "workspaceRoot" => root})
      end)

    Map.put(context, :checkouts, ours)
  end

  step "it asks one of them for each project's pull request diff over HTTP", context do
    diffs = Map.new(context.checkouts, fn {id, _root} -> {id, ask_diff(context, id).response} end)
    Map.put(context, :diffs, diffs)
  end

  step "that MC answers each with the diff of its own checkout", context do
    assert map_size(context.diffs) == 8

    for {id, root} <- context.checkouts do
      patch = patch_of(root)
      assert {200, _, %{"patch" => ^patch, "truncated" => false}} = context.diffs[id]
    end

    context
  end

  defp patch_of(root), do: String.replace(@patch, "+b", "+#{Path.basename(root)}")

  defp await_peer_row(peer, id) do
    if HalC2.Shell.row(peer, id) == nil do
      receive do
        {:hal_c2_shell, _} -> await_peer_row(peer, id)
      after
        HalC2.Test.Wait.ms() -> flunk("the shell never heard of #{id} on #{peer}")
      end
    end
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

  # --- orchestration snapshots over HTTP ---------------------------------------

  defp get(context, path), do: Mc.request(context.mc, :get, path, bearer: context.access)

  defp access(context) do
    {200, %{"access_token" => access}} =
      Mc.exchange(context.mc, HalC2.Auth.create_pairing_token(context.mc.store))

    Map.put(context, :access, access)
  end

  # Follows the shell on a socket from the versions an HTTP snapshot answered.
  defp follow_shell(context, %{"mcs" => mcs}) do
    have = Map.new(mcs, &{&1["mc"], [&1["epoch"], &1["rev"]]})

    client =
      context.mc
      |> Mc.connect()
      |> WsClient.send_json(%{
        "t" => "sub",
        "id" => 1,
        "shape" => %{"type" => "shell"},
        "have" => have
      })

    Mc.await(client, &(&1["t"] == "shell"))
  end

  step "it asks for {string}", %{args: [path]} = context do
    context = context |> World.create_project("widgets") |> World.create_thread("Work")
    Map.put(context, :response, get(context, path))
  end

  step "it receives every project and active thread row with the sequence they are at",
       context do
    assert {200, _, %{"mcs" => [%{"mc" => mc, "epoch" => epoch, "rev" => rev}], "rows" => rows}} =
             context.response

    assert mc == Atom.to_string(node()) and is_binary(epoch) and is_integer(rev)
    ids = for [^mc, id, kind, _row] <- rows, do: {kind, id}
    assert {"project", World.project(context, "widgets").id} in ids
    assert {"thread", World.thread_id(context, "Work")} in ids
    context
  end

  step "subscribing to the shell after that sequence sends only what changed since", context do
    {200, _, snapshot} = context.response
    renamed = World.thread_id(context, "Work")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => renamed,
        "title" => "Renamed"
      })

    World.await_row(renamed, &(&1["title"] == "Renamed"))
    {frame, _client} = follow_shell(context, snapshot)
    assert [%{"reset" => false}] = frame["mcs"]
    assert [[_mc, ^renamed, "thread", %{"title" => "Renamed"}]] = frame["rows"]
    context
  end

  step "a project whose repository identity is still being looked up", context do
    context = context |> access() |> World.create_project("widgets")
    root = World.project(context, "widgets").root

    {_, 0} =
      System.cmd("git", ["remote", "add", "origin", "https://github.com/acme/widgets.git"],
        cd: root
      )

    # git answers the project's remotes only once the scenario releases it.
    home = context.mc.home
    [ready, release] = for name <- ~w(ready release), do: Path.join(home, "git-#{name}")
    for fifo <- [ready, release], do: {_, 0} = System.cmd("mkfifo", [fifo])
    # A held git, and the Task waiting on it, must not outlive a failed scenario.
    ExUnit.Callbacks.on_exit(fn -> release(release) end)
    git = Path.join(home, "slow-git")

    File.write!(git, """
    #!/bin/sh
    case " $* " in
      *" --get-regexp "*remote*)
        if [ "$(pwd -P)" = "$(cd #{sh(root)} && pwd -P)" ] && mkdir #{sh(home)}"/git-held" 2>/dev/null; then
          exec 3<>#{sh(release)}
          echo held > #{sh(ready)}
          read _ <&3
        fi ;;
    esac
    exec git "$@"
    """)

    File.chmod!(git, 0o755)
    World.put_app_env(:git_command, git)
    # The lookup the shell runs when it starts.
    Task.start(&HalC2.Projects.identify_repositories/0)
    "held\n" = HalC2.Test.Fifo.read!(ready)
    Map.put(context, :release, release)
  end

  # Lets a held git go. A held git has the fifo open before it says so, and opening it
  # read-write never blocks, so this returns at once whether or not a git is held.
  defp release(fifo),
    do: System.cmd("sh", ["-c", "[ -p \"$1\" ] && echo go 1<>\"$1\"", "sh", fifo])

  step "a client asks for the shell snapshot over HTTP", context do
    Map.put(context, :response, get(context, "/api/orchestration/shell"))
  end

  step "the answer comes at once with that project's repository left empty", context do
    id = World.project(context, "widgets").id
    assert {200, _, %{"rows" => rows}} = context.response
    assert [project] = for([_mc, ^id, "project", row] <- rows, do: row)
    refute Map.has_key?(project, "repositoryIdentity")
    context
  end

  step "the repository arrives later over the socket", context do
    {200, _, snapshot} = context.response
    {_frame, client} = follow_shell(context, snapshot)
    release(context.release)
    id = World.project(context, "widgets").id

    {frame, _client} =
      Mc.await(client, fn frame ->
        frame["t"] == "shell.rows" and
          Enum.any?(frame["rows"], &match?([^id, "project", %{"repositoryIdentity" => _}], &1))
      end)

    assert [[^id, "project", %{"repositoryIdentity" => %{"canonicalKey" => key}}]] =
             for(row = [^id | _] <- frame["rows"], do: row)

    assert key =~ "acme/widgets"
    context
  end

  step "it asks for {string} of an existing thread", %{args: [route]} = context do
    context = context |> World.create_project("widgets") |> World.create_thread("Work")
    id = World.thread_id(context, "Work")
    path = String.replace(route, ":threadId", id)
    Map.put(context, :response, get(context, path))
  end

  step "it receives the whole thread and the sequence it is at", context do
    id = World.thread_id(context, "Work")
    assert {200, _, %{"rows" => rows, "offset" => offset} = answer} = context.response
    refute Map.has_key?(answer, "next")

    assert ["thread", id, %{"title" => "Work"}] in Enum.map(rows, fn [k, i, e] ->
             [k, i, Map.take(e, ["title"])]
           end)

    assert offset == HalC2.Streams.Server.state(HalC2.Streams.ensure(id)).seq
    context
  end

  step "a client asks for a thread over HTTP and the thread does not exist", context do
    context = access(context)
    Map.put(context, :response, get(context, "/api/orchestration/threads/th-missing"))
  end

  step "the MC answers not found with reason {string}", %{args: [reason]} = context do
    assert {404, _, %{"code" => "not_found", "reason" => ^reason, "traceId" => trace}} =
             context.response

    assert is_binary(trace)
    context
  end

  step "a client without orchestration:read", context do
    scopes = HalC2.Auth.standard_scopes() -- ["orchestration:read"]
    {:ok, link} = HalC2.Auth.create_pairing_link(%{"scopes" => scopes, "label" => "Narrow"})
    assert {200, %{"access_token" => access}} = Mc.exchange(context.mc, link["credential"])

    context
    |> Map.put(:access, access)
    |> World.create_project("widgets")
    |> World.create_thread("Work")
  end

  step "it asks for the shell snapshot or a thread over HTTP", context do
    paths = [
      "/api/orchestration/shell",
      "/api/orchestration/threads/" <> World.thread_id(context, "Work")
    ]

    Map.put(context, :responses, for(path <- paths, do: get(context, path)))
  end

  step "the MC refuses the request", context do
    for response <- context.responses,
        do: assert({403, _, %{"_tag" => "EnvironmentScopeRequiredError"}} = response)

    context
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
