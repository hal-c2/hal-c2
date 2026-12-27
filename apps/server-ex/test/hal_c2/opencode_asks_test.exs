defmodule HalC2.Acp.OpencodeAsksTest do
  # OpenCode 1 sends a subagent's permission ask to nobody and waits for its answer
  # forever (#3139). The MC refuses it over OpenCode's own server, or grants it in Full
  # access, and leaves the main agent's asks, which are in the same place, to the user.
  use ExUnit.Case, async: false

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Acp.OpenCode
  alias HalC2.Acp.OpenCode.Asks
  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Recovery
  alias HalC2.Test.Env

  @moduletag :tmp_dir
  @script Path.expand("../support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "opencode", "model" => "fake/one"}
  @tid "opencode-asks-thread"

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    git_init(work)
    Env.put_app(:home, dir)
    Env.put_app(:settings_check_ms, nil)
    Env.put_app(:opencode_asks_pause_ms, 20)

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Orchestration.TurnWatch)
    start_supervised!(HalC2.Mcp)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    for registry <- [HalC2.Claude.Registry, HalC2.Acp.Registry, HalC2.Pi.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    start_supervised!(HalC2.Acp.UrlAuth)

    HalC2.Acp.forget("opencode")
    on_exit(fn -> HalC2.Acp.forget("opencode") end)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "OpenCode",
        "modelSelection" => @model,
        "runtimeMode" => "approval-required",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    {:ok, fake: install(dir), work: work}
  end

  # What a subagent may ask by OpenCode's own rules, and by the user's.
  for {kind, pattern} <- [
        {"external_directory", "/srv/outside/*"},
        {"read", ".env"},
        {"doom_loop", "grep"},
        {"bash", "git push"},
        {"edit", "lib/a.ex"}
      ] do
    test "a subagent's #{kind} ask is refused, and the turn goes on", %{fake: fake} do
      configure(fake, [child_ask(%{"rule" => unquote(kind), "patterns" => [unquote(pattern)]})])

      assert ended(prompt("m1")) == "completed"

      assert [%{"session" => "ses_child", "reply" => "reject", "message" => message}] =
               replies(fake)

      # Without a message OpenCode stops the subagent instead of telling it.
      assert message =~ "HAL-C2 refused"
      assert [notice] = await(fn -> found(notices()) end)
      assert notice =~ "refused"
      assert notice =~ unquote(kind)
      assert notice =~ unquote(pattern)
      assert StreamState.list(stream(), "runtime-request") == []
    end
  end

  test "an ask made while the event stream was down is refused", %{fake: fake} do
    configure(fake, [child_ask(%{"missed" => true})])

    assert ended(prompt("m1")) == "completed"
    assert [%{"reply" => "reject", "message" => "HAL-C2 refused" <> _}] = replies(fake)
  end

  test "an ask made before the server answers at all is refused", %{fake: fake} do
    failing = %{"session" => [500], "event" => [503, 503], "list" => [500]}
    configure(fake, [child_ask(%{})], %{"asksFail" => failing})

    assert ended(prompt("m1")) == "completed"
    assert [%{"reply" => "reject"}] = replies(fake)
  end

  # Refusing one ends the session's others: whether they are found then or not, nothing
  # hangs and nothing is called a failure.
  test "asks a subagent makes at once are all over with the refusal", %{fake: fake} do
    configure(fake, [child_ask(%{"asks" => 3})])

    assert ended(prompt("m1")) == "completed"
    assert [_, _, _] = replies(fake)
    assert [_ | _] = await(fn -> found(notices()) end)
    refute Enum.any?(notices(), &(&1 =~ "keeps trying"))
  end

  for missed <- [false, true] do
    test "the main agent's own ask is the user's to answer (stream down: #{missed})",
         %{fake: fake} do
      push = %{"toolCallId" => "bash-1", "name" => "bash", "title" => "git push"}
      own = %{"permission" => push, "rule" => "bash", "missed" => unquote(missed)}
      # The subagent's ask comes after it, so the main agent's was passed over by then.
      configure(fake, [own, child_ask(%{"rule" => "read"})])

      prompt("m1")
      %{"id" => id} = await(fn -> request("pending") end)

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "runtime-request.respond",
          "commandId" => "respond-1",
          "threadId" => @tid,
          "requestId" => id,
          "decision" => "accept"
        })

      assert ended("m1") == "completed"
      assert [%{"session" => "ses_child", "permission" => "read"}] = replies(fake)
      assert Enum.any?(log(fake), &(get_in(&1, ~w(recv result outcome optionId)) == "once"))
    end
  end

  test "an answer the server fails is told of, and sent again", %{fake: fake} do
    configure(fake, [child_ask(%{})], %{"asksFail" => %{"reply" => [503]}})

    assert ended(prompt("m1")) == "completed"
    assert [%{"reply" => "reject"}] = replies(fake)
    assert [failed, refused] = await(fn -> if(match?([_, _ | _], notices()), do: notices()) end)
    assert failed =~ "keeps trying"
    assert failed =~ "HTTP 503"
    assert refused =~ "external_directory"
  end

  # A server that is up but not ready: more failures in a row than upstream once gave up at.
  test "an ask waits out a server that fails many times in a row", %{fake: fake} do
    Env.put_app(:opencode_asks_pause_ms, 1)
    failing = %{"session" => List.duplicate(503, 8)}
    configure(fake, [child_ask(%{})], %{"asksFail" => failing})

    assert ended(prompt("m1")) == "completed"
    assert [%{"reply" => "reject"}] = replies(fake)
  end

  test "a server that cannot be reached is told of while a subagent works", %{fake: fake} do
    # A wrapper that drops the flags the server is asked for with.
    program(fake, "exec python3 -u #{sh(@script)} acp")
    configure(fake, [])
    assert ended(prompt("m1")) == "completed"

    # Nobody waits on it: nothing to tell.
    %{conn: conn} = runtime()
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    send(pid, {:opencode_asks, conn, {:failed, "OpenCode is out."}})
    runtime()
    assert notices() == []

    configure(fake, [child_ask(%{})])
    prompt("m2")
    assert [notice] = await(fn -> found(notices()) end)
    assert notice =~ "waits without an answer"
    assert notice =~ "stop it"

    # Once a turn, however often it is tried.
    send(pid, {:opencode_asks, conn, {:failed, "OpenCode is out."}})
    runtime()
    assert [_] = notices()
  end

  test "an OpenCode that says no release's version has its subagents' asks refused", %{
    fake: fake
  } do
    configure(fake, [child_ask(%{})], %{"version" => "0.0.0-dev"})

    assert ended(prompt("m1")) == "completed"
    assert [%{"reply" => "reject"}] = replies(fake)
  end

  # Work outside the project is allowed there, by OpenCode's own rule; the rest may ask.
  for {kind, pattern} <- [{"read", ".env"}, {"doom_loop", "grep"}, {"bash", "git push"}] do
    test "in Full access a subagent's #{kind} ask is granted once", %{fake: fake} do
      mode("full-access")

      # Two at once, and then two found by the list, as the event stream ended.
      ask = %{"rule" => unquote(kind), "patterns" => [unquote(pattern)], "asks" => 2}
      configure(fake, [child_ask(ask), child_ask(Map.put(ask, "missed", true))])

      assert ended(prompt("m1")) == "completed"
      assert [_, _, _, _] = replies(fake)

      for reply <- replies(fake) do
        assert %{"session" => "ses_child", "permission" => unquote(kind)} = reply
        assert %{"reply" => "once", "message" => nil} = reply
      end

      # The runtime has handled whatever the watcher told it.
      runtime()
      assert notices() == []
      assert StreamState.list(stream(), "runtime-request") == []
    end
  end

  test "a grant the server fails is told of as that, and sent again", %{fake: fake} do
    mode("full-access")
    configure(fake, [child_ask(%{"rule" => "read"})], %{"asksFail" => %{"reply" => [503]}})

    assert ended(prompt("m1")) == "completed"
    assert [%{"reply" => "once"}] = replies(fake)
    assert [failed] = await(fn -> found(notices()) end)
    assert failed =~ "could not grant"
  end

  # The agent and its watcher are of one mode, and the next mode has its own.
  test "asks go by the mode the thread changed to", %{fake: fake} do
    configure(fake, [child_ask(%{"rule" => "read"})])

    for {mode, reply} <- [
          {"full-access", "once"},
          {"approval-required", "reject"},
          {"full-access", "once"},
          {"auto-accept-edits", "reject"}
        ],
        reduce: nil do
      old ->
        mode(mode)
        before = length(replies(fake))
        assert ended(prompt("m-#{before}")) == "completed"
        assert [%{"reply" => ^reply}] = Enum.drop(replies(fake), before)

        # The old agent's watcher is gone with it, and the new one's is the only one.
        if old, do: assert_receive({:DOWN, ^old, _, _, _}, HalC2.Test.Wait.ms())
        assert [watcher] = watchers()
        Process.monitor(watcher)
    end
  end

  # OpenCode 1 goes on in the folder the session was started in, and keeps its asks there.
  test "a thread that moved has its subagents' asks refused", %{fake: fake, tmp_dir: dir} do
    configure(fake, [])
    assert ended(prompt("m1")) == "completed"

    moved = Path.join(dir, "moved % here")
    File.mkdir_p!(moved)
    git_init(moved)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => "move-1",
        "threadId" => @tid,
        "worktreePath" => moved
      })

    configure(fake, [child_ask(%{})])
    assert ended(prompt("m2")) == "completed"
    assert [%{"reply" => "reject"}] = replies(fake)
  end

  test "an ask made while the MC was gone is refused once it is back", %{fake: fake} do
    assert [%{"reply" => "reject"}] = back(fake, & &1)
  end

  test "one of an agent in Full access is granted once the MC is back", %{fake: fake} do
    mode("full-access")

    # What the thread is set to by then is for its next agent.
    assert [%{"reply" => "once"}] =
             back(fake, fn state ->
               mode("approval-required")
               state
             end)
  end

  test "one of an agent whose mode is not known is refused once the MC is back", %{fake: fake} do
    mode("full-access")
    assert [%{"reply" => "reject"}] = back(fake, &%{&1 | mode: nil})
  end

  # The answers to a subagent that asks for a read while the MC is gone, and is adopted
  # with the state `change` makes of the one it left.
  defp back(fake, change) do
    Env.put_app(:durable_programs, true)
    Env.put_app(:durable_look_seconds, 1)
    on_exit(fn -> Recovery.leaving(false) end)

    [opened | rest] = child_ask(%{"rule" => "read"})
    configure(fake, [opened, %{"waitFile" => "gone"} | rest])
    prompt("m1")
    await(fn -> found(StreamState.list(stream(), "subagent")) end)

    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    ref = Process.monitor(:sys.get_state(pid).conn)
    Recovery.leaving(true)
    GenServer.stop(pid, :shutdown)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    Recovery.leaving(false)
    File.write!(Path.join(fake, "gone"), "")

    survivor = Map.fetch!(HalC2.Subprocess.Durable.survivors_peek(), @tid)
    survivor = update_in(survivor.snapshot.state, change)
    :ok = HalC2.Acp.ThreadRuntime.adopt(@tid, survivor)

    assert ended("m1") == "completed"
    answered = replies(fake)

    # Not leaving now, so its program goes with it.
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    ref = Process.monitor(:sys.get_state(pid).conn)
    GenServer.stop(pid, :shutdown)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    answered
  end

  # --- the watcher ---------------------------------------------------------------

  describe "watch/4" do
    test "refuses the asks waiting already, but none of the thread's own" do
      own = %{"id" => "per_own", "sessionID" => "ses_own", "permission" => "bash"}
      child = %{"id" => "per/child", "sessionID" => "ses_child", "permission" => "read"}

      test = self()

      {conn, log} =
        watch(%{
          "/session/ses_own" => {200, %{"directory" => "/srv/a b"}},
          "/event" => &events(&1, test, [~s({"type":"server.connected"})]),
          "/permission" => {200, [own, %{"id" => 1}, child]},
          "/permission/per%2Fchild/reply" => {200, true}
        })

      assert_receive {:opencode_asks, ^conn, {:refused, ^child}}, 5_000

      assert [%{"body" => body}] =
               Enum.filter(HalC2.Test.FakeHttp.requests(log), &(&1["method"] == "POST"))

      assert %{"reply" => "reject", "message" => _} = JSON.decode!(body)
      refute_received {:opencode_asks, _, _}
    end

    test "grants only for an agent in Full access" do
      ask = %{"id" => "per_1", "sessionID" => "ses_child", "permission" => "read"}
      test = self()

      for mode <- ["full-access", "approval-required", "auto-accept-edits", "auto", nil] do
        watch(
          %{
            "/session/ses_own" => {200, %{"directory" => "/srv/a"}},
            "/event" => &events(&1, test, [~s({"type":"server.connected"})]),
            "/permission" => {200, [ask]},
            "/permission/per_1/reply" => fn conn ->
              send(test, {:reply, mode, JSON.decode!(conn.assigns.fake_http_body)["reply"]})
              {200, true}
            end
          },
          mode
        )

        expected = if mode == "full-access", do: "once", else: "reject"
        assert_receive {:reply, ^mode, ^expected}, 5_000
      end
    end

    test "says why it cannot follow the server, and ends with the agent" do
      {conn, _log} = watch(%{"/session/ses_own" => {200, %{"directory" => "/srv/a"}}})

      assert_receive {:opencode_asks, ^conn, {:failed, reason}}, 5_000
      assert reason == "OpenCode could not follow its events (HTTP 404)"
      assert_receive {:opencode_asks, ^conn, {:failed, _}}, 5_000

      watcher = Process.get(:watcher)
      ref = Process.monitor(watcher)
      # Its answer says the monitor is in place, which the agent's end could overtake.
      assert Process.info(watcher, :status)
      Process.exit(conn, :kill)
      assert_receive {:DOWN, ^ref, _, _, :normal}, 5_000
    end
  end

  # The steps alone, with the calls answered here.
  describe "the pause before the next try" do
    setup do
      Env.put_app(:opencode_asks_pause_ms, 1_000)
      {:call, _, state} = Asks.step(watcher(), :timeout)
      {:ok, state: state}
    end

    test "doubles with each failure in a row, up to 30 seconds", %{state: state} do
      {pauses, _state} = Enum.map_reduce(1..40, state, fn _, state -> failed(state) end)

      assert Enum.take(pauses, 6) == [1_000, 2_000, 4_000, 8_000, 16_000, 30_000]
      assert Enum.uniq(Enum.drop(pauses, 5)) == [30_000]
    end

    test "is the first again once the server said what works", %{state: state} do
      {_pauses, state} = Enum.map_reduce(1..4, state, fn _, state -> failed(state) end)

      for sessions <- [nil, %{}] do
        {:receive, _, _, state} =
          Asks.step(%{state | doing: {:working, 0}}, {:called, {:ok, sessions}})

        assert {1_000, _} = failed(%{state | doing: :list})
      end

      # The list of asks alone does not say the server is well: what works comes after it.
      {:receive, _, _, state} = Asks.step(%{state | doing: :list}, {:called, {:ok, []}})
      assert {16_000, _} = failed(%{state | doing: {:working, 0}})
    end
  end

  # An MC upgraded in place keeps the watchers of #4092's version, which knew no mode and
  # noted a refusal under way as `{:refuse, ask}`. Each goes on from the state it was in.
  describe "a watcher the version before left" do
    for doing <- [:idle, :listing, :refusing] do
      test "goes on and refuses, found #{doing}" do
        [left, new] =
          for id <- ["per_left", "per_new"],
              do: %{"id" => id, "sessionID" => "ses_child", "permission" => "read"}

        test = self()
        asked = JSON.encode!(%{"type" => "permission.asked", "properties" => new})

        {url, log} =
          HalC2.Test.FakeHttp.start(%{
            "/event" => &events(&1, test, [asked]),
            "/permission" => {200, [left]},
            "/permission/per_left/reply" => {200, true},
            "/permission/per_new/reply" => {200, true}
          })

        server = %{url: url, password: "pw"}
        conn = start_supervised!({Agent, fn -> nil end}, restart: :temporary)

        {action, asks} =
          case unquote(doing) do
            :idle ->
              tags = %{tcp: true, tcp_closed: true, tcp_error: true, DOWN: true}
              {&{:receive, tags, 60_000, %{&1 | doing: nil}}, [new]}

            :listing ->
              call = {OpenCode, :asks, [server, "/srv/a"]}
              {&{:call, call, %{&1 | doing: :list}}, [left, new]}

            :refusing ->
              call = {OpenCode, :refuse, [server, "/srv/a", "per_left", "Refused."]}
              {&{:call, call, %{&1 | doing: {:refuse, left}}}, [left, new]}
          end

        spawn_link(fn ->
          Process.monitor(conn)
          {:ok, stream} = OpenCode.listen(server, "/srv/a")

          state = %{
            runtime: test,
            conn: conn,
            server: server,
            session: "ses_own",
            folder: "/srv/a",
            stream: stream,
            buffer: "",
            todo: [],
            doing: nil
          }

          HalC2.Pump.resume(Asks, action.(state))
        end)

        for ask <- asks, do: assert_receive({:opencode_asks, ^conn, {:refused, ^ask}}, 5_000)

        replies =
          for %{"method" => "POST", "body" => body} <- HalC2.Test.FakeHttp.requests(log),
              do: JSON.decode!(body)["reply"]

        assert replies == Enum.map(asks, fn _ -> "reject" end)
      end
    end
  end

  # What a call that fails has the watcher do: how long it waits, and its next call's state.
  defp failed(state) do
    {:receive, %{DOWN: true}, pause, state} = Asks.step(state, {:called, {:error, "HTTP 503"}})
    {:call, _, state} = Asks.step(state, :timeout)
    {pause, state}
  end

  # A watcher's state, as the version before left it: it counted no failures.
  defp watcher do
    %{
      runtime: self(),
      conn: self(),
      server: %{url: "http://127.0.0.1:1", password: "pw"},
      session: "ses_own",
      grants: false,
      folder: "/srv/a",
      stream: nil,
      buffer: "",
      todo: [],
      doing: nil,
      activity: %HalC2.Acp.OpenCode.Activity{}
    }
  end

  # A watcher of a server with `routes`, of a connection that is only a process.
  defp watch(routes, mode \\ "approval-required") do
    {url, log} = HalC2.Test.FakeHttp.start(routes)
    conn = start_supervised!({Agent, fn -> nil end}, restart: :temporary, id: make_ref())
    Process.put(:watcher, Asks.watch(%{url: url, password: "pw"}, conn, "ses_own", mode))
    {conn, log}
  end

  # An event stream of `events`, left open until the test, `test`, is over.
  defp events(conn, test, events) do
    ref = Process.monitor(test)
    conn = Plug.Conn.send_chunked(conn, 200)
    {:ok, conn} = Plug.Conn.chunk(conn, Enum.map(events, &"data: #{&1}\n\n"))

    receive do
      {:DOWN, ^ref, _, _, _} -> conn
    after
      HalC2.Test.Wait.ms() -> conn
    end
  end

  # --- the fake ------------------------------------------------------------------

  defp install(dir) do
    fake = Path.join(dir, "fake-opencode")
    File.mkdir_p!(fake)
    program(fake, "exec python3 -u #{sh(@script)} \"$@\"")
    HalC2.PersistentTerm.put({HalC2.Acp, "opencode", :loading}, true)
    bin = Path.join(fake, "opencode")

    {:ok, _} =
      HalC2.Settings.put(
        %{"providers" => %{"opencode" => %{"enabled" => true, "binaryPath" => bin}}},
        elem(HalC2.Settings.get(), 1)
      )

    fake
  end

  defp program(fake, body) do
    bin = Path.join(fake, "opencode")
    File.write!(bin, "#!/bin/sh\nexport FAKE_DIR=#{sh(fake)}\n#{body}\n")
    File.chmod!(bin, 0o755)
  end

  # Every turn takes `steps`, then ends.
  defp configure(fake, steps, extra \\ %{}) do
    config = %{
      "version" => "1.19.0",
      "turns" => [%{"steps" => List.flatten(steps) ++ [%{"text" => "Done."}]}]
    }

    File.write!(Path.join(fake, "config.json"), JSON.encode!(Map.merge(config, extra)))
  end

  # A `task` call whose subagent asks, waiting for the answer before it ends.
  defp child_ask(ask) do
    [
      %{
        "update" => %{
          "sessionUpdate" => "tool_call",
          "toolCallId" => "task-1",
          "title" => "task",
          "kind" => "other",
          "status" => "in_progress",
          "rawInput" => %{"description" => "Explore", "prompt" => "Explore the codebase"}
        }
      },
      Map.merge(
        %{"permission" => call(), "rule" => "external_directory", "child" => true},
        ask
      ),
      %{
        "update" => %{
          "sessionUpdate" => "tool_call_update",
          "toolCallId" => "task-1",
          "status" => "completed",
          "content" => [
            %{"type" => "content", "content" => %{"type" => "text", "text" => "Not allowed."}}
          ]
        }
      }
    ]
  end

  defp call do
    %{
      "toolCallId" => "read-1",
      "name" => "read",
      "title" => "read notes.txt",
      "kind" => "read",
      "rawInput" => %{"filePath" => "/srv/outside/notes.txt"}
    }
  end

  # The answers OpenCode got over HTTP, in order.
  defp replies(fake), do: for(%{"reply" => reply} <- log(fake), do: reply)

  defp log(fake) do
    path = Path.join(fake, "log.jsonl")
    if File.exists?(path), do: path |> File.stream!() |> Enum.map(&JSON.decode!/1), else: []
  end

  # --- the thread ----------------------------------------------------------------

  defp prompt(id) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => id,
        "text" => "go",
        "attachments" => [],
        "modelSelection" => @model,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    id
  end

  defp mode(mode) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => @tid,
        "runtimeMode" => mode
      })
  end

  # How the run of message `id` ended.
  defp ended(id) do
    await(fn ->
      run = Enum.find(StreamState.list(stream(), "run"), &(&1["userMessageId"] == id))
      if run["status"] in ~w(completed interrupted failed), do: run["status"]
    end)
  end

  defp request(status),
    do: Enum.find(StreamState.list(stream(), "runtime-request"), &(&1["status"] == status))

  # The runtime's state, once it handled what it was sent before.
  defp runtime do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    :sys.get_state(pid)
  end

  # The processes of the runtime that watch its agent's connection.
  defp watchers do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    %{conn: conn} = :sys.get_state(pid)
    {:links, links} = Process.info(pid, :links)

    for link <- links,
        is_pid(link),
        {:monitors, monitors} <- [Process.info(link, :monitors)],
        {:process, conn} in monitors,
        do: link
  end

  defp notices do
    for %{"type" => "system_notice", "message" => message} <-
          StreamState.list(stream(), "turn-item"),
        do: message
  end

  defp found([]), do: nil
  defp found(list), do: list

  defp stream, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  # What `fun` returns once it returns something, waiting on the thread's own events.
  defp await(fun) do
    fun.() ||
      receive do
        {:hal_c2_stream, _, _} -> await(fun)
      after
        10_000 -> flunk("timed out")
      end
  end

  defp git_init(dir) do
    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: dir, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])
  end
end
