defmodule HalC2.McpBridgeTest do
  @moduledoc """
  The ACP-facing MCP pieces that need no thread: the stdio bridge's
  ordering, the terminal call, the server forms `AcpServers` builds, and
  the runtime instructions. Behaviour against a real thread is in
  `features/mc/orchestration/mcp-server.feature`.
  """
  use ExUnit.Case, async: false

  alias HalC2.Mcp.{AcpServers, Bridge, BridgeCli, Instructions}

  defp collect_bridge(post) do
    {:ok, lines} = Agent.start_link(fn -> [] end)

    # Supervised rather than linked (and never restarted): the test's exit could kill a
    # linked one between an on_exit's alive check and its stop.
    bridge =
      start_supervised!(
        {Bridge,
         endpoint: "http://mc.invalid/mcp",
         authorization: "Bearer test",
         post: post,
         out: fn line -> Agent.update(lines, &[line | &1]) end},
        id: make_ref(),
        restart: :temporary
      )

    {bridge, fn -> Agent.get(lines, &Enum.reverse/1) end}
  end

  # #1040: a crash report or `:sys.get_status/1` must not carry the bearer either
  # MCP carrier holds in its state, nor the states `:sys.log/2` records. What
  # `format_status/1` shapes is the status's last part, which a crash report
  # prints too; the raw sys debug log beside it is the one the caller switched on
  # and could read with `:sys.get_state/1` anyway.
  defp formatted_status(pid) do
    {:status, ^pid, _module, [_pdict, _sys, _parent, _debug, formatted]} = :sys.get_status(pid)
    inspect(formatted, limit: :infinity)
  end

  test "the bridge and the ACP carrier keep their credential out of their status" do
    post = fn _e, _h, _b, _emit -> {:ok, 200, %{}} end
    {bridge, _lines} = collect_bridge(post)
    :ok = :sys.log(bridge, true)
    :ok = Bridge.flush(bridge)
    status = formatted_status(bridge)
    assert status =~ "Logged events"
    refute status =~ "Bearer"
    assert status =~ ":redacted"

    carrier =
      start_supervised!(
        {HalC2.Mcp.OverAcp,
         endpoint: "http://mc.invalid/mcp",
         authorization: "Bearer t0ken",
         post: post,
         delete: fn _e, _h -> :ok end},
        restart: :temporary
      )

    :ok = :sys.log(carrier, true)
    assert HalC2.Mcp.OverAcp.connection_count(carrier) == 0
    assert {:ok, [_ | _]} = :sys.log(carrier, :get)
    status = formatted_status(carrier)
    assert status =~ "Logged events"
    refute status =~ "Bearer"
    assert status =~ ":redacted"
  end

  test "the bridge replays the session and protocol version the MC gave it" do
    {:ok, seen} = Agent.start_link(fn -> [] end)

    post = fn _e, headers, body, emit ->
      Agent.update(seen, &[headers | &1])
      request = JSON.decode!(body)

      if request["method"] == "initialize" do
        emit.(%{
          "jsonrpc" => "2.0",
          "id" => request["id"],
          "result" => %{"protocolVersion" => "2025-03-26"}
        })

        {:ok, 200, %{"mcp-session-id" => "s1"}}
      else
        if request["id"], do: emit.(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => %{}})
        {:ok, 200, %{}}
      end
    end

    {bridge, _lines} = collect_bridge(post)
    Bridge.line(bridge, ~s({"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}))
    Bridge.line(bridge, ~s({"jsonrpc":"2.0","id":2,"method":"ping"}))
    Bridge.flush(bridge)

    assert [_, second] = Agent.get(seen, &Enum.reverse/1)
    assert second["mcp-session-id"] == "s1"
    assert second["mcp-protocol-version"] == "2025-03-26"
  end

  test "an unreadable line is a parse error and the bridge keeps going" do
    post = fn _e, _h, body, emit ->
      %{"id" => id} = JSON.decode!(body)
      emit.(%{"jsonrpc" => "2.0", "id" => id, "result" => %{}})
      {:ok, 200, %{}}
    end

    {bridge, lines} = collect_bridge(post)
    Bridge.line(bridge, "not json")
    Bridge.line(bridge, ~s({"jsonrpc":"2.0","id":7,"method":"ping"}))
    Bridge.flush(bridge)

    assert [error, answer] = lines.()
    assert %{"error" => %{"code" => -32700, "message" => "Parse error"}} = JSON.decode!(error)
    assert %{"id" => 7, "result" => %{}} = JSON.decode!(answer)
  end

  # A client of MCP 2026-07-28 on stdio writes no headers, and the endpoint refuses its
  # request without them.
  test "the bridge says in headers what a 2026-07-28 client's request says" do
    test = self()

    post = fn _e, headers, _body, _emit ->
      send(test, {:headers, headers})
      {:ok, 200, %{}}
    end

    {bridge, _lines} = collect_bridge(post)

    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    call = %{
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => "søk", "_meta" => meta}
    }

    Bridge.line(bridge, JSON.encode!(call))
    Bridge.flush(bridge)

    assert_received {:headers, headers}
    assert %{"mcp-method" => "tools/call", "mcp-name" => "=?base64?" <> _} = headers
    assert HalC2.Mcp.Protocol.check(call, headers) == :ok
  end

  test "the bridge passes on the endpoint's own refusal and adds none to it" do
    refusal = %{"id" => 1, "error" => %{"code" => -32_022, "message" => "no"}}

    post = fn _e, _h, _body, emit ->
      emit.(refusal)
      {:ok, 400, %{}}
    end

    {bridge, lines} = collect_bridge(post)
    Bridge.line(bridge, JSON.encode!(%{"id" => 1, "method" => "server/discover"}))
    Bridge.flush(bridge)
    assert Enum.map(lines.(), &JSON.decode!/1) == [refusal]
  end

  test "run_bridge feeds its input lines through the post hook and writes answers with out" do
    {:ok, seen} = Agent.start_link(fn -> [] end)
    {:ok, written} = Agent.start_link(fn -> [] end)

    post = fn _endpoint, _headers, body, emit ->
      Agent.update(seen, &[body | &1])
      %{"id" => id} = JSON.decode!(body)
      emit.(%{"jsonrpc" => "2.0", "id" => id, "result" => %{}})
      {:ok, 200, %{}}
    end

    separator = <<0x2028::utf8>>

    call =
      ~s({"jsonrpc":"2.0","id":99,"method":"tools/call","params":{"name":"x","arguments":{"text":"a) <>
        separator <> ~s(b"}}})

    {:ok, io} = StringIO.open(call <> "\n")

    assert :ok =
             BridgeCli.run_bridge(
               "http://mc.invalid/mcp",
               "Bearer [REDACTED]",
               IO.stream(io, :line),
               fn line -> Agent.update(written, &[line | &1]) end,
               post: post
             )

    assert [body] = Agent.get(seen, &Enum.reverse/1)
    assert get_in(JSON.decode!(body), ["params", "arguments", "text"]) == "a" <> separator <> "b"

    assert [answer] = Agent.get(written, &Enum.reverse/1)
    assert %{"id" => 99, "result" => %{}} = JSON.decode!(answer)
  end

  test "a terminal call prints the tool result and nothing without its environment" do
    assert {:error, 2, message} = BridgeCli.command("acp-mcp-call", ["ping", "{}"], %{})
    assert message =~ "HAL_C2_ACP_MCP_ENDPOINT"

    assert {:error, 2, _} =
             BridgeCli.command("acp-mcp-bridge", [], %{
               "HAL_C2_ACP_MCP_ENDPOINT" => "http://x/mcp"
             })

    post = fn _e, _h, body, emit ->
      request = JSON.decode!(body)

      if request["id"] do
        result =
          if request["method"] == "initialize",
            do: %{"protocolVersion" => "2025-06-18"},
            else: %{"content" => [], "structuredContent" => %{"ok" => true}}

        emit.(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
      end

      {:ok, 200, %{}}
    end

    assert {:ok, %{"structuredContent" => %{"ok" => true}}} =
             Bridge.call_tool("http://mc.invalid/mcp", "Bearer t", "some_tool", %{}, post)
  end

  test "a terminal call prints a structured result once and keeps everything else" do
    structured = %{"taskId" => "task-1", "status" => "failed"}
    said = %{"type" => "text", "text" => "The command failed."}
    image = %{"type" => "image", "data" => "aW1n", "mimeType" => "image/png"}
    copy = %{"type" => "text", "text" => JSON.encode!(structured)}

    printed = fn result ->
      {base, _log} =
        HalC2.Test.FakeHttp.start(%{
          "/mcp" => fn conn ->
            case JSON.decode!(conn.assigns.fake_http_body) do
              %{"id" => id, "method" => "initialize"} ->
                {200, %{"jsonrpc" => "2.0", "id" => id, "result" => %{}}}

              %{"id" => id} ->
                {200, %{"jsonrpc" => "2.0", "id" => id, "result" => result}}

              _ ->
                {202, %{}}
            end
          end
        })

      env = %{
        "HAL_C2_ACP_MCP_ENDPOINT" => base <> "/mcp",
        "HAL_C2_ACP_MCP_AUTHORIZATION" => "Bearer t"
      }

      assert {:ok, output} = BridgeCli.command("acp-mcp-call", ["task_status", "{}"], env)
      JSON.decode!(output)
    end

    result = %{
      "structuredContent" => structured,
      "content" => [copy, said, image],
      "isError" => true
    }

    assert printed.(result) == %{result | "content" => [said, image]}

    # Text alone is the answer, whatever it looks like.
    assert printed.(%{"content" => [copy]}) == %{"content" => [copy]}
    other = %{"structuredContent" => %{"ok" => true}, "content" => [copy]}
    assert printed.(other) == other
  end

  test "the server forms an ACP agent is given" do
    server = %{url: "http://127.0.0.1:9/mcp", authorization: "Bearer sekrit"}

    http = AcpServers.build(%{"mcpCapabilities" => %{"http" => true, "acp" => true}}, server)

    assert [
             %{"type" => "http", "url" => "http://127.0.0.1:9/mcp"},
             %{"type" => "acp", "serverId" => "hal-c2"}
           ] = http.servers

    env = Map.new(http.env)
    assert env["HAL_C2_ACP_MCP_AUTHORIZATION"] == "Bearer sekrit"
    assert env["HAL_C2_ACP_MCP_NODE"] != ""

    stdio = AcpServers.build(%{"mcpCapabilities" => %{}}, server)
    assert [only] = stdio.servers
    assert "acp-mcp-bridge" in only["args"]
    refute Enum.join([only["command"] | only["args"]], " ") =~ "sekrit"

    assert Enum.any?(
             only["env"],
             &(&1["name"] == "HAL_C2_ACP_MCP_AUTHORIZATION" and &1["value"] == "Bearer sekrit")
           )

    assert AcpServers.build(%{}, nil) == %{servers: [], env: []}
  end

  test "runtime instructions name the harness, model and effort, and omit an automatic model" do
    text = Instructions.runtime(%{harness: "Claude Code", model: "Opus", effort: "high"})
    assert text =~ "through the Claude Code harness, as Opus with high reasoning effort"
    assert text =~ "No need to mention this otherwise"
    assert text =~ "embed images and videos"
    assert text =~ "link_pull_request"

    auto = Instructions.runtime(%{harness: "Cursor", model: "auto"})
    assert auto =~ "through the Cursor harness."
    refute auto =~ "as auto"
  end

  test "ACP prompts carry instructions only when they change, never before a slash command" do
    state = %{interaction_mode: "default", has_mcp: true, capabilities: MapSet.new(["preview"])}
    first = Instructions.acp_prompt("hello", state, nil)
    assert first =~ "HAL-C2 orchestration"
    assert Instructions.acp_prompt("again", state, state) == "again"

    plan = %{state | interaction_mode: "plan"}
    assert Instructions.acp_prompt("plan it", plan, state) =~ "interaction mode: Plan"
    assert Instructions.acp_prompt("/compact", state, nil) == "/compact"
  end

  test "first-run and system-prompt delivery" do
    assert Instructions.first_run_prompt("hi", 1, true) =~ "<user_request>\nhi\n</user_request>"
    assert Instructions.first_run_prompt("hi", 2, true) == "hi"
    assert Instructions.first_run_prompt("hi", 1, false) == "hi"
    assert Instructions.system_prompt(true) == Instructions.orchestration()
    assert Instructions.system_prompt(false) == nil
  end

  # Upstream #29727: an event framed by a lone CR was lost or merged into the next.
  describe "the HTTP transport's event stream" do
    alias HalC2.Mcp.Bridge.Http

    defp stream(chunks) do
      {payloads, state} =
        Enum.flat_map_reduce(chunks, nil, fn chunk, state -> Http.events(state, chunk) end)

      payloads ++ Http.finish(state)
    end

    test "events end at a blank line whatever their line endings" do
      for ending <- ["\n", "\r", "\r\n"] do
        body =
          "event: message#{ending}data: {\"id\":1}#{ending}#{ending}data: {\"id\":2}#{ending}#{ending}"

        assert stream([body]) == [%{"id" => 1}, %{"id" => 2}], inspect(ending)
      end
    end

    test "each event is given as soon as its blank line arrives" do
      {first, state} = Http.events(nil, "data: {\"id\":1}\r\n\r\ndata: {\"id\"")
      assert first == [%{"id" => 1}]
      assert {[%{"id" => 2}], _} = Http.events(state, ":2}\r\n\r\n")
    end

    test "a CRLF split across chunks is one line end, not two" do
      assert stream(["data: {\"id\":1}\r", "\n\r", "\ndata: {\"id\":2}\r\n\r\n"]) ==
               [%{"id" => 1}, %{"id" => 2}]

      # An empty chunk between the CR and the LF changes nothing.
      {[], state} = Http.events(nil, "data: {\"id\":1}\r")
      {[], state} = Http.events(state, "")
      assert {[%{"id" => 1}], _} = Http.events(state, "\n\r\n")

      # A lone CR ending a chunk still ends its line at once.
      {[], state} = Http.events(nil, "data: {\"id\":1}\r")
      assert {[%{"id" => 1}], _} = Http.events(state, "\r")
    end

    test "a plain JSON body, or a last event with no blank line, is given at the end" do
      assert stream(["{\"id\":", "3}"]) == [%{"id" => 3}]
      assert stream(["data: {\"id\":4}\n"]) == [%{"id" => 4}]
      assert stream([": keep-alive\n\n", "data: not json\n\n"]) == []
    end
  end

  # Upstream #25661: only Codex was told to drive devices through the device tools.
  test "session instructions carry the device section only with the device capability" do
    with_device = Instructions.for_session(capabilities: MapSet.new(["device"]))
    without = Instructions.for_session(capabilities: MapSet.new(["preview"]))

    assert with_device =~ Instructions.device()
    assert Instructions.device() =~ "device_open"
    refute without =~ "device_open"

    assert Instructions.codex_context(capabilities: MapSet.new(["device"]))["hal_c2_tools"][
             "value"
           ] =~ "device_open"

    refute Map.has_key?(Instructions.codex_context(capabilities: MapSet.new()), "hal_c2_tools")
  end

  describe "capabilities search" do
    alias HalC2.Mcp.Tools.Threads

    @codex %{"instanceId" => "codex", "driver" => "codex", "displayName" => "Codex"}
    @models [
      %{"slug" => "gpt-5.5", "name" => "GPT-5.5"},
      %{"slug" => "gpt-code-1", "name" => "GPT Code"},
      %{"slug" => "gpt-5.3-codex-spark", "name" => "GPT-5.3 Codex Spark", "isLegacy" => true}
    ]

    defp found(query),
      do: for(m <- Threads.search(@models, @codex, query, &(!&1["isLegacy"])), do: m["slug"])

    test "every word must match, legacy models included" do
      assert found("gpt 5") == ["gpt-5.5", "gpt-5.3-codex-spark"]
      assert found("SPARK gpt") == ["gpt-5.3-codex-spark"]
      assert found("gpt nothing") == []
    end

    # Upstream #26502 and #26448.
    test "a word naming the provider matches its models; one inside its name still filters" do
      assert found("codex") == ["gpt-5.5", "gpt-code-1"]
      assert found("Codex gpt 5") == ["gpt-5.5", "gpt-5.3-codex-spark"]
      assert found("code") == ["gpt-code-1", "gpt-5.3-codex-spark"]
      assert found(nil) == ["gpt-5.5", "gpt-code-1"]
    end

    # Upstream #18109.
    test "a switched-off provider is reported only as switched off" do
      off = %{
        "enabled" => false,
        "installed" => false,
        "auth" => %{"status" => "unauthenticated"}
      }

      assert Threads.constraints(off) == ["Provider instance is disabled."]
      assert Threads.constraints(%{off | "enabled" => true}) |> length() == 2
    end
  end
end
