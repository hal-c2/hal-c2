defmodule HalC2.Acp.OpenCodeTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.OpenCode
  alias HalC2.Test.FakeHttp

  defp message(id, role), do: %{"info" => %{"id" => id, "role" => role}, "parts" => []}

  @source [
    %{"info" => %{"id" => "msg_1", "role" => "user"}, "parts" => []},
    %{"info" => %{"id" => "msg_2", "role" => "assistant"}, "parts" => []},
    %{"info" => %{"id" => "msg_3", "role" => "user"}, "parts" => []},
    %{"info" => %{"id" => "msg_4", "role" => "user"}, "parts" => []},
    %{"info" => %{"id" => "msg_5", "role" => "assistant"}, "parts" => []}
  ]

  defp server(routes) do
    {url, log} = FakeHttp.start(routes)
    {%{url: url, password: "pw"}, log}
  end

  # OpenCode's `?limit=n`: the newest n, oldest first.
  defp newest(list), do: fn conn -> {200, limit(list, conn.query_string)} end
  defp limit(list, "limit=" <> n), do: Enum.take(list, -String.to_integer(n))
  defp limit(list, _), do: list

  test "a fork maps each kept message to its copy, cut before the boundary" do
    {server, log} =
      server(%{
        "/session/ses_a/message" => newest(@source),
        "/session/ses_a/fork" => {200, %{"id" => "ses_b"}},
        "/session/ses_b/message" =>
          newest([message("msg_6", "user"), message("msg_7", "assistant")])
      })

    assert {:ok, "ses_b", %{"msg_1" => "msg_6", "msg_2" => "msg_7"}} =
             OpenCode.fork(server, "ses_a", "msg_3")

    fork = Enum.find(FakeHttp.requests(log), &(&1["path"] == "/session/ses_a/fork"))
    assert JSON.decode!(fork["body"]) == %{"messageID" => "msg_3"}
    assert fork["authorization"] == "Basic " <> Base.encode64("opencode:pw")
  end

  test "a boundary the session no longer has, or a fork that lost messages, is refused" do
    {server, log} =
      server(%{
        "/session/ses_a/message" => newest(@source),
        "/session/ses_a/fork" => {200, %{"id" => "ses_b"}},
        "/session/ses_b/message" => newest([message("msg_6", "user")])
      })

    assert {:error, "The OpenCode rewind boundary is no longer available."} =
             OpenCode.fork(server, "ses_a", "msg_gone")

    refute Enum.any?(FakeHttp.requests(log), &(&1["path"] == "/session/ses_a/fork"))

    assert {:error, "OpenCode did not preserve the requested rewind boundary."} =
             OpenCode.fork(server, "ses_a", "msg_3")
  end

  test "a fork the server failed at, or never answered, is asked for once more" do
    for status <- [500, 503] do
      calls = :counters.new(1, [])

      {server, log} =
        server(%{
          "/session/ses_a/message" => newest(@source),
          "/session/ses_a/fork" => fn _conn ->
            :counters.add(calls, 1, 1)
            if :counters.get(calls, 1) == 1, do: {status, %{}}, else: {200, %{"id" => "ses_b"}}
          end,
          "/session/ses_b/message" => newest(Enum.take(@source, 2))
        })

      assert {:ok, "ses_b", _copies} = OpenCode.fork(server, "ses_a", "msg_3")
      forks = Enum.filter(FakeHttp.requests(log), &(&1["path"] == "/session/ses_a/fork"))
      assert length(forks) == 2
    end
  end

  test "a session is gone only when the server says so" do
    {server, _log} =
      server(%{
        "/session/ses_a" => {200, %{"id" => "ses_a"}},
        "/session/ses_gone" => {404, %{}},
        "/session/ses_broken" => {500, %{}}
      })

    refute OpenCode.gone?(server, "ses_a")
    assert OpenCode.gone?(server, "ses_gone")
    refute OpenCode.gone?(server, "ses_broken")
    refute OpenCode.gone?(%{server | url: "http://127.0.0.1:1"}, "ses_gone")
  end

  test "a session is titled over PATCH, and a refusal says why" do
    {server, log} =
      server(%{
        "/session/ses_a" => {200, %{"id" => "ses_a", "title" => "Fix login"}},
        "/session/ses_gone" => {404, %{"data" => %{"message" => "no such session"}}}
      })

    assert OpenCode.retitle(server, "ses_a", "Fix login") == :ok
    assert [%{"method" => "PATCH", "body" => body} | _] = FakeHttp.requests(log)
    assert JSON.decode!(body) == %{"title" => "Fix login"}

    assert {:error, "OpenCode could not title the session (HTTP 404): no such session"} =
             OpenCode.retitle(server, "ses_gone", "Fix login")
  end

  test "a session is deleted, and a refusal says why" do
    {server, log} =
      server(%{
        "/session/ses_a" => {200, true},
        "/session/ses_gone" => {404, %{"data" => %{"message" => "no such session"}}}
      })

    assert OpenCode.delete(server, "ses_a") == :ok
    assert [%{"method" => "DELETE"} | _] = FakeHttp.requests(log)

    assert {:error, "OpenCode could not delete the session (HTTP 404): no such session"} =
             OpenCode.delete(server, "ses_gone")
  end

  test "a turn's message is the first user message after the leaf it started from" do
    {server, _} =
      server(%{
        "/session/ses_a/message" => newest(@source),
        "/session/ses_empty/message" => {200, []},
        "/session/ses_gone/message" => {404, %{"data" => %{"message" => "no such session"}}}
      })

    assert OpenCode.leaf(server, "ses_a") == {:ok, "msg_5"}
    assert OpenCode.leaf(server, "ses_empty") == {:ok, nil}

    assert {:error, "OpenCode could not read the session (HTTP 404): no such session"} =
             OpenCode.leaf(server, "ses_gone")

    assert OpenCode.turn_message(server, "ses_a", "msg_2") == "msg_3"
    assert OpenCode.turn_message(server, "ses_a", nil) == "msg_1"
    assert OpenCode.turn_message(server, "ses_a", "msg_5") == nil
  end

  test "a turn's message asked for among the newest few is not looked for further back" do
    {server, log} = server(%{"/session/ses_a/message" => newest(@source)})

    assert OpenCode.turn_message(server, "ses_a", "msg_3", %{recent: 3}) == "msg_4"
    assert OpenCode.turn_message(server, "ses_a", "msg_2", %{recent: 3}) == nil
    assert length(FakeHttp.requests(log)) == 2
  end

  # A full page may start after the turn's own message, at one that was steered in.
  test "a full page does not say which message a session's first turn started with" do
    {server, log} = server(%{"/session/ses_a/message" => newest(@source)})

    assert OpenCode.turn_message(server, "ses_a", nil, %{recent: 3}) == nil
    assert OpenCode.turn_message(server, "ses_a", nil, %{recent: 100}) == "msg_1"
    assert length(FakeHttp.requests(log)) == 2

    long =
      for n <- 1..150,
          do: %{
            "info" => %{
              "id" => "msg_#{n}",
              "role" => if(rem(n, 2) == 1, do: "user", else: "assistant")
            }
          }

    {server, _} = server(%{"/session/ses_a/message" => newest(long)})
    assert OpenCode.turn_message(server, "ses_a", nil, %{recent: 10}) == nil
    assert OpenCode.turn_message(server, "ses_a", nil) == "msg_1"
  end

  test "a read of the session that hangs is given up after its timeout" do
    {:ok, silent} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(silent)
    server = %{url: "http://127.0.0.1:#{port}", password: "secret"}

    assert OpenCode.turn_message(server, "ses_a", nil, %{timeout: 50}) == nil
  end

  test "a session's folder and the asks waiting there are read, and a refusal says why" do
    asks = [%{"id" => "per_1", "sessionID" => "ses_child"}]
    folder = fn conn -> Plug.Conn.get_req_header(conn, "x-opencode-directory") end
    here = &if(folder.(&1) == ["%2Fsrv%2Fa%20b%25"], do: {200, asks}, else: {200, []})

    {server, _log} =
      server(%{
        "/session/ses_a" => {200, %{"id" => "ses_a", "directory" => "/srv/a b%"}},
        "/permission" => here
      })

    assert OpenCode.folder(server, "ses_a") == {:ok, "/srv/a b%"}
    assert OpenCode.asks(server, "/srv/a b%") == {:ok, asks}
    assert OpenCode.asks(server, "/srv/b") == {:ok, []}

    assert OpenCode.folder(server, "ses_gone") ==
             {:error, "OpenCode could not read the session (HTTP 404)"}

    {server, _log} = server(%{"/permission" => {500, %{}}})

    assert OpenCode.asks(server, "/srv/b") ==
             {:error, "OpenCode could not list the permission requests (HTTP 500)"}
  end

  test "an ask is refused with a message, unless it waits no more" do
    {server, log} =
      server(%{
        "/permission/per_1/reply" => {200, true},
        "/permission/per_2/reply" => {503, %{}}
      })

    assert OpenCode.refuse(server, "/srv/a", "per_1", "Not here.") == :ok
    assert [%{"method" => "POST", "body" => body}] = FakeHttp.requests(log)
    assert JSON.decode!(body) == %{"reply" => "reject", "message" => "Not here."}

    assert OpenCode.refuse(server, "/srv/a", "per_gone", "Not here.") == :gone

    assert OpenCode.refuse(server, "/srv/a", "per_2", "Not here.") ==
             {:error, "OpenCode could not refuse the permission request (HTTP 503)"}
  end

  test "an ask is granted for one time only" do
    {server, log} =
      server(%{
        "/permission/per_1/reply" => {200, true},
        "/permission/per_2/reply" => {503, %{}}
      })

    assert OpenCode.grant(server, "/srv/a", "per_1") == :ok
    assert [%{"method" => "POST", "body" => body}] = FakeHttp.requests(log)
    assert JSON.decode!(body) == %{"reply" => "once"}

    assert OpenCode.grant(server, "/srv/a", "per_gone") == :gone

    assert OpenCode.grant(server, "/srv/a", "per_2") ==
             {:error, "OpenCode could not grant the permission request (HTTP 503)"}
  end

  describe "whether a program has a server" do
    # A command no other test uses: what is known of one is kept for the MC.
    defp command, do: ["/opencode-#{System.unique_integer([:positive])}", "acp"]
    defp died(said \\ "Unrecognized flag: --port"), do: {:shutdown, {:exited, 1, said}}

    test "is asked until its version says" do
      command = command()
      assert OpenCode.serves?(command) == nil

      assert {asked, env, %{url: url, password: password}} =
               OpenCode.serve(command, [{"KEEP", "1"}])

      assert ["--port", port, "--hostname", "127.0.0.1"] = asked -- command
      assert url == "http://127.0.0.1:#{port}"
      assert {"OPENCODE_SERVER_PASSWORD", password} in env and {"KEEP", "1"} in env

      # Told the command as it was started, flags and all, it is the same program.
      assert OpenCode.learn(asked, "2.0.0") == false
      assert OpenCode.serves?(command) == false
      assert OpenCode.serve(command, [{"KEEP", "1"}]) == {command, [{"KEEP", "1"}], nil}

      assert OpenCode.learn(command, "1.14.19") == true
      assert {_, _, %{url: _}} = OpenCode.serve(command, [])
    end

    test "is not told by a version that is no release's" do
      command = command()

      for version <- [nil, "", "local", "0.0.0-dev", "0.0.0-main-202612010000"],
          do: assert(OpenCode.learn(command, version) == nil)

      assert OpenCode.serves?(command) == nil
      assert OpenCode.learn(command, "v2.4.5-beta.1") == false
      assert OpenCode.learn(command, "0.0.0-dev") == nil
      assert OpenCode.serves?(command) == false
    end

    test "is told by its death when it was asked, once" do
      command = command()
      OpenCode.serve(command, [])
      refute OpenCode.refused?({:timeout, "initialize"})
      assert OpenCode.serves?(command) == nil

      OpenCode.serve(command, [])
      assert OpenCode.refused?(died())
      assert OpenCode.serves?(command) == false

      # Started without one, it died of something else.
      OpenCode.serve(command, [])
      refute OpenCode.refused?(died())
      refute OpenCode.refused?(died())
    end

    test "is not told by a death of its configuration" do
      command = command()
      OpenCode.serve(command, [])
      refute OpenCode.refused?(died("Error: Configuration is invalid at /w/opencode.json"))
      OpenCode.serve(command, [])

      refute OpenCode.refused?(
               died("Error: Config file at /w/opencode.json is not valid JSON(C)")
             )

      assert OpenCode.serves?(command) == nil
    end

    test "is not told by a database another OpenCode holds, which is tried again thrice" do
      command = command()
      locked = died("Error: Unexpected error\n\ndatabase is locked")

      for again <- 0..2 do
        OpenCode.serve(command, [])
        assert HalC2.Acp.failover("opencode", nil, locked, again) == :again
      end

      OpenCode.serve(command, [])
      assert HalC2.Acp.failover("opencode", nil, locked, 3) == :none
      # The words are gone with that start: a later death is not put down to being asked.
      refute OpenCode.refused?(died())
      assert OpenCode.serves?(command) == nil

      assert OpenCode.locked?(died("SQLITE_BUSY: database is busy"))
      # An answer that says so came from an OpenCode that runs.
      refute OpenCode.locked?(%{"code" => -32_603, "message" => "database is locked"})
      refute OpenCode.locked?({:timeout, "initialize"})
    end

    test "without one, a session cannot be deleted through it" do
      command = command()
      OpenCode.learn(command, "2.4.5")
      {_, _, server} = OpenCode.serve(command, [])
      assert {:error, "OpenCode could not delete the session" <> _} = OpenCode.delete(server, "s")
    end

    test "is kept for each program apart" do
      {one, two} = {command(), command()}
      OpenCode.learn(one, "2.4.5")
      assert OpenCode.serves?(two) == nil
      assert {_, _, %{url: _}} = OpenCode.serve(two, [])
    end
  end

  test "text it keeps from the user is told by an audience of one" do
    said = fn annotations ->
      %{"content" => %{"type" => "text", "text" => "x", "annotations" => annotations}}
    end

    assert OpenCode.hidden?(said.(%{"audience" => ["assistant"]}))
    assert OpenCode.hidden?(said.(%{"audience" => ["user"]}))

    for shown <- [nil, %{}, %{"audience" => nil}, %{"audience" => ["user", "assistant"]}],
        do: refute(OpenCode.hidden?(said.(shown)))

    # A tool call's content is a list.
    refute OpenCode.hidden?(%{"content" => [%{"type" => "content"}]})
    refute OpenCode.hidden?(%{"sessionUpdate" => "plan"})
  end

  describe "a turn's token usage" do
    @usage %{"inputTokens" => 10, "outputTokens" => 3, "cachedReadTokens" => 5}

    test "is complete only for a turn OpenCode 2 counted to its end" do
      status = &OpenCode.turn_usage(@usage, &1, &2)["usageStatus"]

      assert status.(2, "completed") == "complete"
      assert status.(2, "interrupted") == "partial"
      assert status.(2, "failed") == "partial"
      assert status.(1, "completed") == "partial"
      # A runtime an upgrade carried does not know the version.
      assert status.(nil, "completed") == "partial"
    end

    test "counts the cache as input and the reasoning as output" do
      usage = Map.merge(@usage, %{"cachedWriteTokens" => 2, "thoughtTokens" => 4})

      assert OpenCode.turn_usage(usage, 2, "completed") == %{
               "usageScope" => "main_agent",
               "usageStatus" => "complete",
               "inputTokens" => 17,
               "cachedInputTokens" => 5,
               "cacheCreationTokens" => 2,
               "outputTokens" => 7,
               "reasoningTokens" => 4
             }
    end

    test "is unavailable when the reply has none that can be read" do
      for usage <- [nil, %{}, %{"inputTokens" => 1}, %{@usage | "outputTokens" => -1}, "10"] do
        assert OpenCode.turn_usage(usage, 2, "completed") ==
                 %{"usageScope" => "main_agent", "usageStatus" => "unavailable"}
      end
    end
  end

  describe "a turn" do
    defp turn(fields), do: Map.merge(%{ids: %{driver: "opencode"}, text: "hi"}, fields)
    defp file(path), do: %{type: "file", name: "notes.txt", path: path}

    test "needs text or a file the MC still has" do
      refused = {:error, "OpenCode turns require text or at least one valid attachment"}

      assert OpenCode.check_turn(turn(%{})) == :ok
      assert OpenCode.check_turn(turn(%{text: " \n"})) == refused
      assert OpenCode.check_turn(turn(%{text: nil})) == refused
      assert OpenCode.check_turn(turn(%{text: "", attachments: [file(nil)]})) == refused
      assert OpenCode.check_turn(turn(%{text: "", attachments: [file("/w/notes.txt")]})) == :ok

      # What the MC says for a message of files and no words is not the user's text.
      wordless = HalC2.ComposerContext.for_provider("", nil, [%{"type" => "file"}])
      assert OpenCode.check_turn(turn(%{text: wordless, attachments: [file(nil)]})) == refused

      assert OpenCode.check_turn(turn(%{text: wordless, attachments: [file("/w/notes.txt")]})) ==
               :ok
    end

    test "needs a model named by its provider, or none" do
      for model <- [nil, "", "default", "anthropic/sonnet", "openrouter/meta/llama"],
          do: assert(OpenCode.check_turn(turn(%{model: model})) == :ok)

      for model <- ["sonnet", "/sonnet", "anthropic/"] do
        assert OpenCode.check_turn(turn(%{model: model})) ==
                 {:error, "OpenCode model '#{model}' must use provider/model format"}
      end
    end

    test "of another agent is not checked" do
      for driver <- ["cursor", "grok", "antigravity"] do
        turn = turn(%{ids: %{driver: driver}, text: "", model: "sonnet"})
        assert OpenCode.check_turn(turn) == :ok
      end
    end
  end
end
