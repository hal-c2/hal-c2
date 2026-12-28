defmodule HalC2.Web.SocketTest do
  use ExUnit.Case, async: false

  alias HalC2.Test.{LateUnsubscribe, WsClient}
  alias HalC2.Terminal.OutputWindow

  @moduletag :tmp_dir

  # How long a frame the socket owes may take: generous but finite, so a missing one
  # fails with WsClient's diagnostic, while a loaded machine's late one still passes
  # (#76). recv_until/4 waits as long by default.
  @frame 30_000

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :port, 0)
    :persistent_term.erase({HalC2.Web, :token})
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(start_supervised!(HalC2.Web))
    %{port: port}
  end

  defp connect(port, query \\ "") do
    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}#{query}")
    {%{"t" => "hello", "protocol" => 3}, client} = WsClient.recv(client, @frame)
    client
  end

  test "rejects connections without the access token", %{port: port} do
    assert {:error, 401} = WsClient.connect(port, "/ws?token=wrong")
  end

  # #1782: subscribing to `serverUpdate` starts the same upgrade as
  # `server.updateServer`, so the shape asks for that RPC's scopes — a session
  # holding only `orchestration:operate` is refused before anything starts.
  test "the serverUpdate shape asks for the update RPC's scopes" do
    {:push, _hello, state} = HalC2.Web.Socket.init([])

    frame =
      {JSON.encode!(%{
         "t" => "sub",
         "id" => 7,
         "shape" => %{
           "type" => "serverUpdate",
           "mc" => Atom.to_string(node()),
           "input" => %{}
         }
       }), [opcode: :text]}

    for {scopes, missing} <- [
          {["orchestration:operate"], "access:write is required"},
          {["access:write"], "terminal:operate is required"}
        ] do
      assert {:push, {:text, reply}, _state} =
               HalC2.Web.Socket.handle_in(frame, Map.put(state, :scopes, scopes))

      assert %{"t" => "error", "id" => 7, "reason" => ^missing} =
               reply |> IO.iodata_to_binary() |> JSON.decode!()
    end
  end

  # #3383: a grant of `terminal:read` watches terminals, and every call that changes one
  # still needs `terminal:operate`; a watch asking to open one in a folder only watches.
  test "a connection that may only read terminals is refused each way of changing one",
       %{tmp_dir: dir} do
    start_supervised!({Registry, keys: :unique, name: HalC2.Terminal.Registry})

    start_supervised!(
      {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one}
    )

    start_supervised!(HalC2.Terminal.Hub)
    {:push, _hello, state} = HalC2.Web.Socket.init([])
    state = Map.put(state, :scopes, ~w(orchestration:read terminal:read))
    me = Atom.to_string(node())
    session = %{"threadId" => "th-ro", "terminalId" => "term-1"}
    input = Map.merge(session, %{"cwd" => dir, "cols" => 40, "rows" => 10})

    for {method, payload} <- [
          {"terminal.open", input},
          {"terminal.write", Map.put(session, "data", "x")},
          {"terminal.resize", input},
          {"terminal.clear", session},
          {"terminal.restart", input},
          {"terminal.close", session}
        ] do
      frame = %{"t" => "rpc", "id" => 1, "environment" => "e", "method" => method}
      frame = {JSON.encode!(Map.put(frame, "payload", payload)), [opcode: :text]}
      assert {:ok, _state} = HalC2.Web.Socket.handle_in(frame, state)

      assert_receive {:rpc_reply, 1,
                      {:error,
                       %{
                         "_tag" => "EnvironmentScopeRequiredError",
                         "requiredPermission" => "terminal:operate"
                       }}},
                     @frame,
                     method
    end

    sub = fn scopes ->
      frame = %{
        "t" => "sub",
        "id" => 2,
        "shape" => %{"type" => "terminal", "mc" => me, "input" => input}
      }

      {:push, {:text, reply}, _state} =
        HalC2.Web.Socket.handle_in(
          {JSON.encode!(frame), [opcode: :text]},
          Map.put(state, :scopes, scopes)
        )

      reply |> IO.iodata_to_binary() |> JSON.decode!()
    end

    # Its watch of a terminal that is not there opens none.
    assert %{"t" => "error", "detail" => %{"_tag" => "TerminalSessionLookupError"}} =
             sub.(state.scopes)

    assert Registry.lookup(HalC2.Terminal.Registry, {"th-ro", "term-1"}) == []

    # Without `terminal:read` there is no watching at all.
    assert %{"t" => "error", "reason" => "terminal:read is required"} =
             sub.(~w(orchestration:read settings:write))
  end

  test "recv_until's expiry names the caller's budget, not the remainder", %{port: port} do
    client = connect(port)

    assert_raise RuntimeError, "no frame within 200 ms", fn ->
      WsClient.recv_until(client, &(&1["t"] == "never-sent"), 200)
    end
  end

  test "shell lists threads and pushes changes", %{port: port} do
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Streams.commit("th-1", :thread, [
        {"thread", "th-1", %{"s" => %{"id" => "th-1", "title" => "First"}}}
      ])

    assert_receive {:hal_c2_shell, {:rows, _, [{"th-1", _}]}}, @frame

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => %{"type" => "shell"}})

    {shell, client} = WsClient.recv(client, @frame)
    me = Atom.to_string(node())

    assert %{
             "t" => "shell",
             "rows" => [[^me, "th-1", "thread", %{"title" => "First"}]],
             "mcs" => [
               %{"mc" => ^me, "online" => true, "environment" => %{"environmentId" => _}}
             ]
           } = shell

    {:ok, _} =
      HalC2.Streams.commit("th-1", :thread, [
        {"thread", "th-1", %{"s" => %{"title" => "Renamed"}}}
      ])

    assert {%{"t" => "shell.rows", "rows" => [["th-1", "thread", %{"title" => "Renamed"}]]}, _} =
             WsClient.recv(client, @frame)
  end

  # A socket following the shell, held with `:sys.suspend/1` while `messages` queue up
  # behind each other as they do when it falls behind. Returns every frame it then
  # sends for them.
  defp shell_frames(port, messages) do
    subscribers = fn -> for {pid, _} <- :ets.tab2list(HalC2.Shell.Subscribers), do: pid end
    before = subscribers.()

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => %{"type" => "shell"}})

    {%{"t" => "shell"}, client} = WsClient.recv(client, @frame)
    [socket] = subscribers.() -- before

    :ok = :sys.suspend(socket)
    for message <- messages, do: send(socket, {:hal_c2_shell, message})
    :ok = :sys.resume(socket)

    # The ping goes after the first frame, so it lands behind the socket's own flush.
    {first, client} = WsClient.recv(client, @frame)
    client = WsClient.send_json(client, %{"t" => "ping"})
    {%{"t" => "pong"}, frames, _client} = WsClient.recv_until(client, &(&1["t"] == "pong"))
    [first | frames]
  end

  defp rows(rev, rows, epoch \\ "e1", reset? \\ false),
    do: {:rows, node(), rows, %{epoch: epoch, rev: rev, reset: reset?}}

  defp row(id, title), do: {id, {"thread", %{"title" => title}}}

  test "a burst of row changes is one frame per MC, the latest row winning in the order rows last changed",
       %{port: port} do
    frames =
      shell_frames(port, [
        rows(1, [row("th-2", "Second")]),
        rows(2, [row("th-1", "First"), row("th-3", "Third")]),
        rows(3, [row("th-2", "Renamed")])
      ])

    me = Atom.to_string(node())

    assert [
             %{
               "t" => "shell.rows",
               "id" => 1,
               "mc" => ^me,
               "epoch" => "e1",
               "rev" => 3,
               "reset" => false,
               "rows" => [
                 ["th-1", "thread", %{"title" => "First"}],
                 ["th-3", "thread", %{"title" => "Third"}],
                 ["th-2", "thread", %{"title" => "Renamed"}]
               ]
             }
           ] = frames
  end

  test "a reset drops the rows before it, and rows after it keep the frame a reset", %{
    port: port
  } do
    frames =
      shell_frames(port, [
        rows(4, [row("th-1", "Before")]),
        rows(0, [row("th-2", "Whole")], "e2", true),
        rows(1, [row("th-3", "After"), row("th-2", "Changed")], "e2")
      ])

    assert [
             %{
               "t" => "shell.rows",
               "epoch" => "e2",
               "rev" => 1,
               "reset" => true,
               "rows" => [
                 ["th-3", "thread", %{"title" => "After"}],
                 ["th-2", "thread", %{"title" => "Changed"}]
               ]
             }
           ] = frames
  end

  # A client with a settled limit is told, with the rows sent whole, how many it was
  # not sent; rows merged on top of the reset keep the counts, and other frames have none.
  test "a reset carries the settled threads left out", %{port: port} do
    counts = %{"shop" => 3, {:plugin, "docs"} => 2}
    left_out = %{epoch: "e2", rev: 0, reset: true, settled_left_out: counts}

    assert [
             %{
               "reset" => true,
               "rev" => 1,
               "settledLeftOut" => %{"shop" => 3},
               "settledPluginLeftOut" => %{"docs" => 2}
             },
             %{"rev" => 2} = later
           ] =
             shell_frames(port, [
               {:rows, node(), [row("th-2", "Whole")], left_out},
               rows(1, [row("th-3", "After")], "e2"),
               {:environment, node(), %{"environmentId" => "env"}},
               rows(2, [row("th-3", "Later")], "e2")
             ])
             |> Enum.filter(&(&1["t"] == "shell.rows"))

    refute Map.has_key?(later, "settledLeftOut")
  end

  test "a reset with no rows still goes out", %{port: port} do
    assert [%{"t" => "shell.rows", "reset" => true, "rows" => []}] =
             shell_frames(port, [rows(0, [], "e2", true)])
  end

  test "other shell messages do not overtake the rows sent before them", %{port: port} do
    environment = %{"environmentId" => "env-1"}

    frames =
      shell_frames(port, [
        rows(1, [row("th-1", "One")]),
        {:environment, node(), environment},
        rows(2, [row("th-1", "Two")]),
        {:mc, node(), :down},
        rows(3, [row("th-1", "Three")])
      ])

    assert [
             %{"t" => "shell.rows", "rev" => 1, "rows" => [[_, _, %{"title" => "One"}]]},
             %{"t" => "shell.environment", "environment" => ^environment},
             %{"t" => "shell.rows", "rev" => 2, "rows" => [[_, _, %{"title" => "Two"}]]},
             %{"t" => "shell.mc", "online" => false},
             %{"t" => "shell.rows", "rev" => 3, "rows" => [[_, _, %{"title" => "Three"}]]}
           ] = frames
  end

  test "a stream snapshot, then live tokens, then a resume that merges what was missed", %{
    port: port
  } do
    {:ok, _} =
      HalC2.Streams.commit("th-2", :thread, [{"turn-item", "i1", %{"s" => %{"text" => ""}}}])

    me = Atom.to_string(node())
    shape = %{"type" => "stream", "mc" => me, "stream" => "th-2"}
    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 7, "shape" => shape})

    {%{"t" => "live", "offset" => offset}, [snapshot], client} =
      WsClient.recv_until(client, &(&1["t"] == "live"))

    assert %{
             "t" => "snapshot",
             "part" => 0,
             "done" => true,
             "rows" => [["turn-item", "i1", %{"text" => ""}]]
           } = snapshot

    last =
      Enum.reduce(~w(Hel lo , world), 0, fn tok, _ ->
        {:ok, seq} =
          HalC2.Streams.commit("th-2", :thread, [{"turn-item", "i1", %{"a" => %{"text" => tok}}}])

        seq
      end)

    {frames, _client} = collect_events(client, last, [])

    patches =
      for %{"events" => events} <- frames,
          [_seq, "turn-item", "i1", patch, _at] <- events,
          do: patch

    assert Enum.reduce(patches, %{"text" => ""}, &HalC2.Patch.apply(&2, &1))["text"] ==
             "Hello,world"

    # A new connection resuming from the first offset gets only what it missed, merged.
    resumed =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape, "offset" => offset})

    {%{"t" => "live", "offset" => ^last}, skipped, _} =
      WsClient.recv_until(resumed, &(&1["t"] == "live"))

    assert [
             %{
               "t" => "events",
               "events" => [[^last, "turn-item", "i1", %{"a" => %{"text" => "Hello,world"}}, _at]]
             }
           ] = skipped
  end

  # Regression: superseded progress stayed charged to the subscription's byte budget
  # while held, so a burst of large output from one command cost the client a resync.
  test "a busy socket's burst of large tool progress is held as its latest, not resynced", %{
    port: port
  } do
    previous = Application.fetch_env(:hal_c2, :socket_max_buffered)
    Application.put_env(:hal_c2, :socket_max_buffered, 256 * 1024)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, :socket_max_buffered, value)
        :error -> Application.delete_env(:hal_c2, :socket_max_buffered)
      end
    end)

    tool = fn detail ->
      {"turn-item", "tool",
       %{"s" => %{"type" => "command_execution", "status" => "running", "detail" => detail}}}
    end

    {:ok, _} = HalC2.Streams.commit("th-burst", :thread, [tool.("")])
    shape = %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => "th-burst"}
    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
    {%{"t" => "live"}, _, client} = WsClient.recv_until(client, &(&1["t"] == "live"))

    [socket] = Map.keys(:sys.get_state(HalC2.Streams.ensure("th-burst")).subscribers)
    :ok = :sys.suspend(socket)

    # Together twice the budget; each update alone a sixteenth of it.
    outputs = for n <- 1..32, do: String.duplicate(<<?a + rem(n, 26)>>, 16 * 1024)

    seq =
      Enum.reduce(outputs, 0, fn output, _ ->
        {:ok, seq} = HalC2.Streams.commit("th-burst", :thread, [tool.(output)])
        seq
      end)

    :ok = :sys.resume(socket)
    latest = List.last(outputs)

    {frame, skipped, _client} =
      WsClient.recv_until(client, fn frame ->
        frame["t"] == "resync" or
          (frame["t"] == "events" and List.last(frame["events"]) |> hd() == seq)
      end)

    assert [] = for(%{"t" => "resync"} = resync <- [frame | skipped], do: resync)

    assert [_seq, "turn-item", "tool", %{"s" => %{"detail" => ^latest}}, _at] =
             List.last(frame["events"])
  end

  # Regression: composing held progress moved an entity's earlier update to its later
  # seq, and the resync offset was read off the buffer's last event, past the earlier
  # update. The client resumed after it and lost the output it appended.
  test "a resync during held progress resumes before the oldest update composed away", %{
    port: port
  } do
    previous = Application.fetch_env(:hal_c2, :socket_max_buffered)
    Application.put_env(:hal_c2, :socket_max_buffered, 64 * 1024)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, :socket_max_buffered, value)
        :error -> Application.delete_env(:hal_c2, :socket_max_buffered)
      end
    end)

    stream = "th-held-resync"
    running = %{"type" => "command_execution", "status" => "running", "detail" => ""}
    append = fn tool, text -> {"turn-item", tool, %{"a" => %{"detail" => text}}} end

    {:ok, _} = HalC2.Streams.commit(stream, :thread, [{"turn-item", "a", %{"s" => running}}])
    {:ok, _} = HalC2.Streams.commit(stream, :thread, [{"turn-item", "b", %{"s" => running}}])
    shape = %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => stream}
    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
    {%{"t" => "live"}, _, client} = WsClient.recv_until(client, &(&1["t"] == "live"))

    [socket] = Map.keys(:sys.get_state(HalC2.Streams.ensure(stream)).subscribers)
    :ok = :sys.suspend(socket)

    # `a` reports twice around `b`, so its first append is composed into its second;
    # then one update past the budget drops the subscription while all of it is held.
    {:ok, absorbed} = HalC2.Streams.commit(stream, :thread, [append.("a", "one ")])
    {:ok, _} = HalC2.Streams.commit(stream, :thread, [append.("b", "two ")])
    {:ok, _} = HalC2.Streams.commit(stream, :thread, [append.("a", "three ")])

    {:ok, _} =
      HalC2.Streams.commit(stream, :thread, [append.("b", String.duplicate("x", 96 * 1024))])

    :ok = :sys.resume(socket)

    {resync, skipped, _client} = WsClient.recv_until(client, &(&1["t"] == "resync"))
    assert [] = for(%{"t" => "events"} = frame <- skipped, do: frame)
    assert resync["offset"] <= absorbed - 1
  end

  test "a stream named by environment resumes on the MC serving it; an unknown one fails",
       %{port: port} do
    {:ok, first} =
      HalC2.Streams.commit("th-3", :thread, [{"turn-item", "i1", %{"s" => %{"text" => "a"}}}])

    {:ok, next} =
      HalC2.Streams.commit("th-3", :thread, [{"turn-item", "i2", %{"s" => %{"text" => "b"}}}])

    shape = %{"type" => "stream", "environment" => HalC2.Environment.id(), "stream" => "th-3"}

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape, "offset" => first})

    {%{"t" => "live", "offset" => ^next}, [%{"t" => "events", "events" => events}], client} =
      WsClient.recv_until(client, &(&1["t"] == "live"))

    assert [[^next, "turn-item", "i2", _patch, _at]] = events

    missing = %{shape | "environment" => "env-missing"}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 2, "shape" => missing})

    assert {%{"t" => "error", "id" => 2, "reason" => "unknown environment"}, _} =
             WsClient.recv(client, @frame)
  end

  test "command output and file diffs stay on the MC", %{port: port} do
    command = %{"id" => "c1", "type" => "command_execution", "output" => "x", "exitCode" => nil}
    change = %{"id" => "f1", "type" => "file_change", "path" => "a.ex", "diffStr" => "@@"}

    {:ok, _} =
      HalC2.Streams.commit("th-3", :thread, [
        {"turn-item", "c1", %{"s" => command}},
        {"turn-item", "f1", %{"s" => change}}
      ])

    shape = %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => "th-3"}
    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
    {_live, [%{"rows" => rows}], client} = WsClient.recv_until(client, &(&1["t"] == "live"))

    assert [["turn-item", "c1", sent_command], ["turn-item", "f1", sent_change]] = Enum.sort(rows)
    refute Map.has_key?(sent_command, "output")
    assert sent_change == Map.delete(change, "diffStr")

    # Output streamed after the snapshot is trimmed too; only the failure survives.
    {:ok, _} =
      HalC2.Streams.commit("th-3", :thread, [{"turn-item", "c1", %{"a" => %{"output" => "more"}}}])

    {:ok, last} =
      HalC2.Streams.commit("th-3", :thread, [
        {"turn-item", "c1", %{"a" => %{"output" => "boom"}, "s" => %{"exitCode" => 1}}}
      ])

    {frames, _} = collect_events(client, last, [])

    assert [[^last, "turn-item", "c1", patch, _]] =
             Enum.flat_map(frames, & &1["events"])

    assert patch == %{"s" => %{"exitCode" => 1, "outputIndicatesFailure" => true}}
  end

  # A client changing a thread's window asks for a page, leaves, and follows again,
  # in one packet: the page answers the subscription that asked, so the new one
  # starts with its snapshot and no page, and pages from its own floor when asked.
  test "a more, unsub and sub in one packet do not page the new subscription", %{port: port} do
    run = fn n ->
      {"run", "run-#{n}",
       %{"s" => %{"id" => "run-#{n}", "ordinal" => n, "status" => "completed"}}}
    end

    item = fn n, r ->
      {"turn-item", "item-#{n}",
       %{
         "s" => %{
           "id" => "item-#{n}",
           "ordinal" => n,
           "runId" => "run-#{r}",
           "type" => "assistant_message"
         }
       }}
    end

    changes = for r <- 1..3, change <- [run.(r), item.(r * 2 - 1, r), item.(r * 2, r)], do: change
    {:ok, seq} = HalC2.Streams.commit("th-page", :thread, changes)
    shape = %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => "th-page"}
    window = %{"items" => 2}

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape, "window" => window})

    {%{"t" => "live", "id" => 1, "offset" => ^seq}, [%{"t" => "snapshot", "floor" => 3}], client} =
      WsClient.recv_until(client, &(&1["t"] == "live"))

    # The stale ask differs from the fresh one below (1 item against 3), so a
    # stale page — item-3 and item-4 under a non-nil floor — cannot pass as
    # the fresh page this test awaits if the bad interleaving happens.
    client =
      WsClient.send_json_many(client, [
        %{"t" => "more", "id" => 1, "items" => 1},
        %{"t" => "unsub", "id" => 1},
        %{"t" => "sub", "id" => 2, "shape" => shape, "window" => window}
      ])

    {%{"t" => "live", "id" => 2, "offset" => ^seq}, before_live, client} =
      WsClient.recv_until(client, &(&1["t"] == "live" and &1["id"] == 2))

    assert [%{"t" => "snapshot", "id" => 2, "floor" => 3}] = before_live

    client = WsClient.send_json(client, %{"t" => "more", "id" => 2, "items" => 3})
    {page, _, _client} = WsClient.recv_until(client, &(&1["t"] == "page"))

    assert %{"id" => 2, "offset" => ^seq, "floor" => nil, "rows" => rows} = page
    assert for(["turn-item", id, _] <- rows, do: id) == ~w(item-1 item-2 item-3 item-4)
  end

  # Members name their own streams: every one has a `flows`, and a client showing the
  # cluster's flows follows it on each over one socket. Each subscription hears its own
  # member's, and ending one leaves the other.
  test "the same stream id followed on two members is two subscriptions" do
    {:push, _hello, state} = HalC2.Web.Socket.init([])
    other = :"other-member@127.0.0.1"
    here = {node(), make_ref()}
    there = {other, make_ref()}

    state = %{
      state
      | subs: %{2 => {:stream, node(), "flows"}, 3 => {:stream, other, "flows"}},
        by_stream: %{{node(), "flows"} => {2, here}, {other, "flows"} => {3, there}},
        buffers: %{
          2 => %{events: [], bytes: 0, replay: true},
          3 => %{events: [], bytes: 0, replay: true}
        }
    }

    live = fn tag, state ->
      {:push, [{:text, frame}], state} =
        HalC2.Web.Socket.handle_info({:hal_c2_stream, {"flows", tag}, {:live, 1, "h"}}, state)

      {frame |> IO.iodata_to_binary() |> JSON.decode!(), state}
    end

    assert {%{"t" => "live", "id" => 3}, state} = live.(there, state)
    assert {%{"t" => "live", "id" => 2}, state} = live.(here, state)

    {:ok, state} =
      HalC2.Web.Socket.handle_in({~s({"t":"unsub","id":2}), [opcode: :text]}, state)

    assert state.by_stream == %{{other, "flows"} => {3, there}}
    assert {%{"t" => "live", "id" => 3}, _} = live.(there, state)
  end

  # Protocol 3, "cut": a client says it understands a run held in part, is told where its
  # window cuts one, and names that cut as it was sent when it comes back.
  test "a window that cuts a run is told and named again, to a client that asks", %{port: port} do
    changes =
      [{"thread", "th-cut", %{"s" => %{"id" => "th-cut", "title" => "t"}}}] ++
        [{"run", "run-1", %{"s" => %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}}}] ++
        for n <- 1..6 do
          item = %{"id" => "i-#{n}", "runId" => "run-1", "type" => "command_execution"}
          {"turn-item", "i-#{n}", %{"s" => item}}
        end

    {:ok, _} = HalC2.Streams.commit("th-cut", :thread, changes)
    shape = %{"type" => "stream", "mc" => to_string(node()), "stream" => "th-cut"}
    sub = fn id, fields -> Map.merge(%{"t" => "sub", "id" => id, "shape" => shape}, fields) end
    items = fn rows -> for ["turn-item", id, _] <- rows, do: id end

    client =
      WsClient.send_json(
        connect(port),
        sub.(1, %{"window" => %{"items" => 2, "partial" => true}})
      )

    {%{"t" => "live", "handle" => handle}, [snapshot], client} =
      WsClient.recv_until(client, &(&1["t"] == "live"))

    assert %{"floor" => 1, "cut" => %{"run" => "run-1", "items" => 4} = cut} = snapshot
    assert items.(snapshot["rows"]) == ~w(i-5 i-6)

    client = WsClient.send_json(client, %{"t" => "unsub", "id" => 1})
    patch = %{"s" => %{"status" => "failed"}}

    {:ok, _} =
      HalC2.Streams.commit(
        "th-cut",
        :thread,
        for(n <- [1, 6], do: {"turn-item", "i-#{n}", patch})
      )

    window = %{"floor" => 1, "cut" => cut, "partial" => true}
    resume = %{"offset" => snapshot["offset"], "handle" => handle, "window" => window}
    client = WsClient.send_json(client, sub.(2, resume))
    {%{"t" => "live"}, [events], client} = WsClient.recv_until(client, &(&1["t"] == "live"))
    assert %{"t" => "events", "events" => [[_, "turn-item", "i-6", _, _]]} = events

    client = WsClient.send_json(client, %{"t" => "more", "id" => 2, "items" => 3})
    {page, _, client} = WsClient.recv_until(client, &(&1["t"] == "page"))
    assert %{"floor" => 1, "cut" => %{"items" => 1}} = page
    assert items.(page["rows"]) == ~w(i-2 i-3 i-4)

    client = WsClient.send_json(client, %{"t" => "more", "id" => 2, "items" => 3})
    {page, _, client} = WsClient.recv_until(client, &(&1["t"] == "page"))
    assert page["floor"] == nil and not is_map_key(page, "cut")

    # One that does not say so is answered as it always was.
    client = WsClient.send_json(client, %{"t" => "unsub", "id" => 2})
    client = WsClient.send_json(client, sub.(3, %{"window" => %{"items" => 2}}))
    {%{"t" => "live"}, [snapshot], _client} = WsClient.recv_until(client, &(&1["t"] == "live"))
    assert length(items.(snapshot["rows"])) == 6
    assert snapshot["floor"] == nil and not is_map_key(snapshot, "cut")
  end

  # A page can only answer a `more` sent once live: while a subscription is still
  # replaying what it starts from, a page is the one before it's and is dropped.
  test "a page arriving before live is dropped, and one after it is sent" do
    {:push, _hello, state} = HalC2.Web.Socket.init([])
    tag = {node(), make_ref()}

    state = %{
      state
      | subs: %{2 => {:stream, node(), "th-x"}},
        by_stream: %{{node(), "th-x"} => {2, tag}},
        buffers: %{2 => %{events: [], bytes: 0, replay: true}}
    }

    page = {:hal_c2_stream, {"th-x", tag}, {:page, 1, [], nil, :done}}
    assert {:ok, ^state} = HalC2.Web.Socket.handle_info(page, state)

    assert {:push, [{:text, live}], state} =
             HalC2.Web.Socket.handle_info(
               {:hal_c2_stream, {"th-x", tag}, {:live, 1, "h"}},
               state
             )

    assert %{"t" => "live", "id" => 2} = live |> IO.iodata_to_binary() |> JSON.decode!()
    assert {:push, [{:text, frame}], _state} = HalC2.Web.Socket.handle_info(page, state)
    assert %{"t" => "page", "id" => 2} = frame |> IO.iodata_to_binary() |> JSON.decode!()
  end

  # The other half of the drop above: no `more` is forwarded while the
  # subscription is replaying, so its floor never moves for a page that
  # would be dropped — but the ask is held and forwarded at `live`, since
  # the client asks once and waits (it does not re-ask on `live`). The
  # stream server here is the test itself, so a forwarded ask lands in
  # this mailbox as its cast.
  test "a more while replaying is held and forwarded on live" do
    {:push, _hello, state} = HalC2.Web.Socket.init([])
    tag = {node(), make_ref()}

    state = %{
      state
      | subs: %{2 => {:stream, node(), "th-x"}},
        by_stream: %{{node(), "th-x"} => {2, tag}},
        monitors: %{make_ref() => {2, self()}},
        buffers: %{2 => %{events: [], bytes: 0, replay: true}}
    }

    me = self()
    ask = {JSON.encode!(%{"t" => "more", "id" => 2, "items" => 3}), [opcode: :text]}
    assert {:ok, state} = HalC2.Web.Socket.handle_in(ask, state)
    refute_received {:"$gen_cast", {:more, _, _, _}}

    # A snapshot part in between resets the buffer but keeps the held ask.
    assert {:push, _snapshot, state} =
             HalC2.Web.Socket.handle_info(
               {:hal_c2_stream, {"th-x", tag}, {:snapshot, 1, "at", [], :done, %{handle: "h"}}},
               state
             )

    refute_received {:"$gen_cast", {:more, _, _, _}}

    assert {:push, [{:text, live}], state} =
             HalC2.Web.Socket.handle_info(
               {:hal_c2_stream, {"th-x", tag}, {:live, 1, "h"}},
               state
             )

    assert %{"t" => "live", "id" => 2} = live |> IO.iodata_to_binary() |> JSON.decode!()
    assert_received {:"$gen_cast", {:more, ^me, 3, ^tag}}

    # Once live, an ask goes straight out, as before.
    assert {:ok, _} = HalC2.Web.Socket.handle_in(ask, state)
    assert_received {:"$gen_cast", {:more, ^me, 3, ^tag}}
  end

  defp collect_events(client, last, acc) do
    {frame, client} = WsClient.recv(client, @frame)
    acc = [frame | acc]

    if frame["offset"] == last,
      do: {Enum.reverse(acc), client},
      else: collect_events(client, last, acc)
  end

  test "a terminal shape attaches a shell that RPCs drive; metadata follows it", %{
    port: port,
    tmp_dir: dir
  } do
    start_supervised!({Registry, keys: :unique, name: HalC2.Terminal.Registry})

    start_supervised!(
      {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one}
    )

    start_supervised!(HalC2.Terminal.Hub)
    [{_mc, %{"environmentId" => environment}}] = HalC2.Shell.environments()
    me = Atom.to_string(node())
    input = %{"threadId" => "th-t", "terminalId" => "term-1", "cwd" => dir}

    client =
      connect(port)
      |> WsClient.send_json(%{
        "t" => "sub",
        "id" => 1,
        "shape" => %{"type" => "terminals", "mc" => me}
      })
      |> WsClient.send_json(%{
        "t" => "sub",
        "id" => 2,
        "shape" => %{"type" => "terminal", "mc" => me, "input" => input}
      })

    {%{"t" => "terminals", "id" => 1, "event" => %{"type" => "snapshot", "terminals" => []}},
     client} =
      WsClient.recv(client, @frame)

    {%{"t" => "terminal", "id" => 2, "event" => %{"type" => "snapshot", "snapshot" => snapshot}},
     _, client} =
      WsClient.recv_until(client, &(&1["t"] == "terminal"))

    assert %{"status" => "running", "threadId" => "th-t"} = snapshot

    client =
      WsClient.send_json(client, %{
        "t" => "rpc",
        "id" => 3,
        "environment" => environment,
        "method" => "terminal.write",
        "payload" => Map.put(input, "data", "echo over-the-wire\n")
      })

    {_, _, client} =
      WsClient.recv_until(client, fn frame ->
        frame["t"] == "terminal" and frame["event"]["type"] == "output" and
          frame["event"]["data"] =~ "over-the-wire"
      end)

    # A contract error comes back with its tag and fields.
    client =
      WsClient.send_json(client, %{
        "t" => "rpc",
        "id" => 4,
        "environment" => environment,
        "method" => "terminal.write",
        "payload" => %{"threadId" => "th-t", "terminalId" => "term-9", "data" => "x"}
      })

    {error, _, _client} = WsClient.recv_until(client, &(&1["t"] == "rpc.error"))

    assert %{
             "id" => 4,
             "detail" => %{"_tag" => "TerminalSessionLookupError", "terminalId" => "term-9"}
           } = error
  end

  # The terminals run `cat`, which prints nothing of its own: a real shell's prompt comes
  # whenever it has started, into a test that says exactly what the terminal told it.
  defp start_terminals do
    previous_shell = System.get_env("SHELL")
    System.put_env("SHELL", System.find_executable("cat"))

    on_exit(fn ->
      if previous_shell,
        do: System.put_env("SHELL", previous_shell),
        else: System.delete_env("SHELL")
    end)

    start_supervised!({Registry, keys: :unique, name: HalC2.Terminal.Registry})

    start_supervised!(
      {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one}
    )

    start_supervised!(HalC2.Terminal.Hub)
  end

  defp terminal_shape(input),
    do: %{"type" => "terminal", "mc" => Atom.to_string(node()), "input" => input}

  defp terminal_snapshot(client, id) do
    {frame, _skipped, client} =
      WsClient.recv_until(
        client,
        &(&1["t"] == "terminal" and &1["id"] == id and &1["event"]["type"] == "snapshot")
      )

    {frame["event"]["snapshot"], client}
  end

  # The terminal output frames sent before the pong answering a ping sent now, as
  # `{id, text}`: the terminal has flushed by then (`await_terminal/1` first), and
  # the socket reads what it was sent before the ping's frame.
  defp terminal_output(client) do
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, frames, client} = WsClient.recv_until(client, &(&1["t"] == "pong"))

    output =
      for %{"t" => "terminal", "id" => id, "event" => %{"type" => "output", "data" => data}} <-
            frames,
          do: {id, data}

    {output, client}
  end

  defp await_terminal(input) do
    [{pid, _}] =
      Registry.lookup(HalC2.Terminal.Registry, {input["threadId"], input["terminalId"]})

    # Answered once the terminal has taken everything sent it so far, its pending
    # output included: ask it to flush, then read its state back.
    send(pid, :output)
    :sys.get_state(pid)
    pid
  end

  defp print_terminal(input, text) do
    pid = await_terminal(input)
    send(pid, {:stdout, :sys.get_state(pid).os_pid, text})
    await_terminal(input)
  end

  # Two pages of one client watching one terminal: both are told its output, and
  # either going leaves the other attached.
  test "two subscriptions to one terminal on a socket both follow it", %{
    port: port,
    tmp_dir: dir
  } do
    start_terminals()
    input = %{"threadId" => "th-twice", "terminalId" => "term-1", "cwd" => dir}

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => terminal_shape(input)})
      |> WsClient.send_json(%{"t" => "sub", "id" => 2, "shape" => terminal_shape(input)})

    {%{"status" => "running"}, client} = terminal_snapshot(client, 1)
    {%{"status" => "running"}, client} = terminal_snapshot(client, 2)

    print_terminal(input, "for-both\r\n")
    assert {output, client} = terminal_output(client)
    assert Enum.sort(output) == [{1, "for-both\r\n"}, {2, "for-both\r\n"}]

    # Nothing answers an unsub. The socket reads frames in order, so its pong says it has.
    client = WsClient.send_json(client, %{"t" => "unsub", "id" => 1})
    assert {[], client} = terminal_output(client)
    print_terminal(input, "for-second\r\n")
    assert {output, _client} = terminal_output(client)
    assert output == [{2, "for-second\r\n"}]
  end

  # A slow client on one socket leaves the one beside it alone: the shell is not paused,
  # the acking subscription is held at the limit and gets a snapshot once it catches up.
  test "a terminal subscription that stops acknowledging is held until it catches up", %{
    port: port,
    tmp_dir: dir
  } do
    start_terminals()
    input = %{"threadId" => "th-slow", "terminalId" => "term-1", "cwd" => dir}
    line = String.duplicate("x", 40_000)

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => terminal_shape(input)})

    {%{"status" => "running"}, client} = terminal_snapshot(client, 1)

    client =
      WsClient.send_json(client, %{
        "t" => "sub",
        "id" => 2,
        "shape" => terminal_shape(input),
        "acks" => true
      })

    {%{"sequence" => first}, client} = terminal_snapshot(client, 2)

    print_terminal(input, line <> "\r\n")
    assert {[{1, _}, {2, _}], client} = sorted_output(client)
    print_terminal(input, line <> "\r\n")
    {output, client} = sorted_output(client)
    assert [{1, _}, {2, _}] = output
    print_terminal(input, "held\r\n")
    assert {[{1, "held\r\n"}], client} = terminal_output(client)

    # A partial ack does not catch it up; acknowledging all it was sent does.
    client = WsClient.send_json(client, %{"t" => "ack", "id" => 2, "sequence" => first})
    print_terminal(input, "still-held\r\n")
    assert {[{1, "still-held\r\n"}], client} = terminal_output(client)

    seq = :sys.get_state(await_terminal(input)).seq
    client = WsClient.send_json(client, %{"t" => "ack", "id" => 2, "sequence" => seq})
    {%{"history" => history, "sequence" => caught_up}, client} = terminal_snapshot(client, 2)
    assert history =~ "still-held"

    client = WsClient.send_json(client, %{"t" => "ack", "id" => 2, "sequence" => caught_up})

    {_pong, _frames, client} =
      client |> WsClient.send_json(%{"t" => "ping"}) |> WsClient.recv_until(&(&1["t"] == "pong"))

    print_terminal(input, "live-again\r\n")
    assert {[{1, "live-again\r\n"}, {2, "live-again\r\n"}], _client} = sorted_output(client)
  end

  # Counting a snapshot's history against the window held the next output of a busy
  # shell whenever the history was past the limit, and its ack brought another snapshot:
  # a client keeping up saw nothing but snapshots.
  test "output after a large snapshot reaches the client before it acknowledges", %{
    port: port,
    tmp_dir: dir
  } do
    start_terminals()
    input = %{"threadId" => "th-large", "terminalId" => "term-1", "cwd" => dir}

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => terminal_shape(input)})

    {%{"status" => "running"}, client} = terminal_snapshot(client, 1)

    print_terminal(input, String.duplicate("x", 2 * OutputWindow.limit()) <> "\r\n")
    {[{1, _}], client} = sorted_output(client)

    client =
      WsClient.send_json(client, %{
        "t" => "sub",
        "id" => 2,
        "shape" => terminal_shape(input),
        "acks" => true
      })

    {%{"history" => history, "sequence" => sequence}, client} = terminal_snapshot(client, 2)
    assert byte_size(history) > OutputWindow.limit()

    print_terminal(input, "busy\r\n")
    assert {[{1, "busy\r\n"}, {2, "busy\r\n"}], client} = sorted_output(client)

    client = WsClient.send_json(client, %{"t" => "ack", "id" => 2, "sequence" => sequence})

    {_pong, frames, client} =
      client |> WsClient.send_json(%{"t" => "ping"}) |> WsClient.recv_until(&(&1["t"] == "pong"))

    assert frames == []

    print_terminal(input, "still-busy\r\n")
    assert {[{1, "still-busy\r\n"}, {2, "still-busy\r\n"}], _client} = sorted_output(client)
  end

  # Dropping the window of a subscription whose catch-up attach failed sent it everything
  # from then on, with a gap where it was held and nothing to say so.
  test "a held terminal subscription whose catch-up attach fails starts over", %{
    port: port,
    tmp_dir: dir
  } do
    start_terminals()
    input = %{"threadId" => "th-failed", "terminalId" => "term-1", "cwd" => dir}
    line = String.duplicate("x", 40_000)

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => terminal_shape(input)})

    {_snapshot, client} = terminal_snapshot(client, 1)

    client =
      WsClient.send_json(client, %{
        "t" => "sub",
        "id" => 2,
        "shape" => terminal_shape(input),
        "acks" => true
      })

    {_snapshot, client} = terminal_snapshot(client, 2)
    print_terminal(input, line <> "\r\n")
    {[{1, _}, {2, _}], client} = sorted_output(client)
    print_terminal(input, line <> "\r\n")
    {[{1, _}, {2, _}], client} = sorted_output(client)
    print_terminal(input, "held\r\n")
    {[{1, "held\r\n"}], client} = terminal_output(client)

    # The attach the catch-up makes times out.
    terminal = await_terminal(input)
    seq = :sys.get_state(terminal).seq
    Application.put_env(:hal_c2, :remote_timeout, 50)
    on_exit(fn -> Application.delete_env(:hal_c2, :remote_timeout) end)
    :sys.suspend(terminal)
    client = WsClient.send_json(client, %{"t" => "ack", "id" => 2, "sequence" => seq})

    assert {%{"t" => "resync", "id" => 2}, _, client} =
             WsClient.recv_until(client, &(&1["t"] == "resync"))

    :sys.resume(terminal)
    print_terminal(input, "after\r\n")
    assert {[{1, "after\r\n"}], _client} = terminal_output(client)
  end

  defp sorted_output(client) do
    {output, client} = terminal_output(client)
    {Enum.sort(output), client}
  end

  # A terminal whose MC left the cluster for a moment dropped the socket as it
  # went: what was typed still reached the shell, but nothing came back. The
  # socket says so in the terminal and has the client attach again once the MC
  # is back.
  test "a terminal lost with its MC is attached again when the MC is back", %{
    port: port,
    tmp_dir: dir
  } do
    start_terminals()
    input = %{"threadId" => "th-lost", "terminalId" => "term-1", "cwd" => dir}

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => terminal_shape(input)})

    {_snapshot, client} = terminal_snapshot(client, 1)
    [socket] = Map.keys(:sys.get_state(await_terminal(input)).subscribers)
    away = :"hal-c2@away"
    send(socket, {:hal_c2_terminal_down, away, {"th-lost", "term-1"}, :noconnection})

    {%{"id" => 1, "event" => %{"type" => "error", "message" => message}}, _, client} =
      WsClient.recv_until(client, &(&1["t"] == "terminal"))

    assert message =~ "lost the connection to hal-c2@away"

    send(socket, {:nodeup, away, []})

    assert {%{"t" => "resync", "id" => 1}, _, client} =
             WsClient.recv_until(client, &(&1["t"] == "resync"))

    # Attaching again follows the terminal as before.
    client =
      WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => terminal_shape(input)})

    {%{"status" => "running"}, client} = terminal_snapshot(client, 1)
    print_terminal(input, "back\r\n")
    assert {[{1, "back\r\n"}], _client} = terminal_output(client)
  end

  # The terminal's monitor sits beside those of the socket's streams; ending a
  # stream subscription finds its own and leaves the terminal followed.
  test "a stream followed and let go beside a terminal leaves the terminal followed", %{
    port: port,
    tmp_dir: dir
  } do
    start_terminals()
    input = %{"threadId" => "th-beside", "terminalId" => "term-1", "cwd" => dir}
    {:ok, _} = HalC2.Streams.commit("th-beside", :thread, [{"thread", "th-beside", %{}}])
    stream = %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => "th-beside"}

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => terminal_shape(input)})

    {_snapshot, client} = terminal_snapshot(client, 1)

    {_live, _, client} =
      client
      |> WsClient.send_json(%{"t" => "sub", "id" => 2, "shape" => stream})
      |> WsClient.recv_until(&(&1["t"] == "live"))

    client = WsClient.send_json(client, %{"t" => "unsub", "id" => 2})
    print_terminal(input, "still\r\n")
    assert {[{1, "still\r\n"}], _client} = terminal_output(client)
  end

  # Output the terminal's timer flushed while the socket waited on the new
  # subscription's attach is in that subscription's snapshot: it is not then sent
  # again under the new id, and what follows still arrives.
  test "output flushed while resubscribing to a terminal is not repeated", %{
    port: port,
    tmp_dir: dir
  } do
    start_terminals()
    input = %{"threadId" => "th-repeat", "terminalId" => "term-1", "cwd" => dir}

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => terminal_shape(input)})

    {_snapshot, client} = terminal_snapshot(client, 1)
    pid = await_terminal(input)
    os_pid = :sys.get_state(pid).os_pid

    # The output, its flush, the detach and the new attach queue at the terminal
    # in that order, as the timer firing just before the attach lands them.
    :ok = :sys.suspend(HalC2.Terminal.Hub)
    :ok = :sys.suspend(pid)
    send(pid, {:stdout, os_pid, "just-once\r\n"})
    send(pid, :output)

    client =
      WsClient.send_json_many(client, [
        %{"t" => "unsub", "id" => 1},
        %{"t" => "sub", "id" => 2, "shape" => terminal_shape(input)}
      ])

    :ok = WsClient.await_mailbox(pid, 4)
    :ok = :sys.resume(pid)
    :ok = :sys.resume(HalC2.Terminal.Hub)

    {snapshot, client} = terminal_snapshot(client, 2)
    assert snapshot["history"] =~ "just-once\r\n"

    print_terminal(input, "after\r\n")
    assert {output, _client} = terminal_output(client)
    assert output == [{2, "after\r\n"}]
  end

  # A subscription is told only the terminal events after the snapshot it was
  # sent: one at or below its sequence is already in that snapshot.
  test "a terminal event at or below the snapshot's sequence is not sent" do
    {:push, _hello, state} = HalC2.Web.Socket.init([])
    key = {"th-x", "term-1"}

    state = %{
      state
      | subs: %{2 => {:terminal, node(), key}},
        by_terminal: %{key => %{2 => 5}}
    }

    old = {:hal_c2_terminal, key, %{"type" => "output", "data" => "x", "sequence" => 5}}
    assert {:ok, ^state} = HalC2.Web.Socket.handle_info(old, state)

    # An error's message is in no snapshot, so one at the snapshot's sequence
    # (a shell that failed to start while attaching) is still told.
    error = {:hal_c2_terminal, key, %{"type" => "error", "message" => "m", "sequence" => 5}}
    assert {:push, [{:text, frame}], _} = HalC2.Web.Socket.handle_info(error, state)
    assert %{"t" => "terminal", "id" => 2} = frame |> IO.iodata_to_binary() |> JSON.decode!()

    new = {:hal_c2_terminal, key, %{"type" => "output", "data" => "y", "sequence" => 6}}
    assert {:push, [{:text, frame}], state} = HalC2.Web.Socket.handle_info(new, state)
    assert %{"t" => "terminal", "id" => 2} = frame |> IO.iodata_to_binary() |> JSON.decode!()
    assert {:ok, ^state} = HalC2.Web.Socket.handle_info(new, state)

    # A `started` event goes out as a snapshot event whose sequence sits only
    # inside its snapshot; at the floor it is held, above it is told (and the
    # same for a restart, which carries both).
    nested = fn seq ->
      {:hal_c2_terminal, key,
       %{"type" => "snapshot", "snapshot" => %{"sequence" => seq, "history" => "y"}}}
    end

    assert {:ok, ^state} = HalC2.Web.Socket.handle_info(nested.(6), state)

    restarted =
      {:hal_c2_terminal, key,
       %{"type" => "restarted", "sequence" => 6, "snapshot" => %{"sequence" => 6}}}

    assert {:ok, ^state} = HalC2.Web.Socket.handle_info(restarted, state)
    assert {:push, [{:text, frame}], state} = HalC2.Web.Socket.handle_info(nested.(7), state)
    assert %{"t" => "terminal", "id" => 2} = frame |> IO.iodata_to_binary() |> JSON.decode!()

    # A snapshot below the floor is a recreated terminal (its sequence
    # restarted): the subscription restarts from it instead of being
    # starved until the sequence climbs back past the old floor.
    assert {:push, [{:text, frame}], state} = HalC2.Web.Socket.handle_info(nested.(2), state)
    assert %{"t" => "terminal", "id" => 2} = frame |> IO.iodata_to_binary() |> JSON.decode!()

    after_reopen = {:hal_c2_terminal, key, %{"type" => "output", "data" => "z", "sequence" => 3}}

    assert {:push, [{:text, frame}], _state} =
             HalC2.Web.Socket.handle_info(after_reopen, state)

    assert %{"t" => "terminal", "id" => 2} = frame |> IO.iodata_to_binary() |> JSON.decode!()
  end

  # A shell that fails to start while attaching explains itself once per
  # subscription: the error is fanned out under the plain tag only.
  test "a shell that cannot start sends one error frame to its subscription", %{
    port: port,
    tmp_dir: dir
  } do
    start_terminals()
    previous_shell = System.get_env("SHELL")
    System.put_env("SHELL", "/nonexistent/sh")
    Application.put_env(:hal_c2, :terminal_shells, [])

    on_exit(fn ->
      if previous_shell, do: System.put_env("SHELL", previous_shell)
      Application.delete_env(:hal_c2, :terminal_shells)
    end)

    input = %{"threadId" => "th-noshell", "terminalId" => "term-1", "cwd" => dir}

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => terminal_shape(input)})

    {snapshot, client} = terminal_snapshot(client, 1)
    assert snapshot["status"] == "error"

    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, frames, _client} = WsClient.recv_until(client, &(&1["t"] == "pong"))

    errors =
      for %{"t" => "terminal", "id" => 1, "event" => %{"type" => "error"}} <- frames, do: 1

    assert errors == [1]
  end

  # Teardown threads each unsubscribe through the last one's state: of two
  # subscriptions sharing a terminal and two sharing an MC's config, the
  # terminal is detached and the settings watch ended (each exactly once is
  # the end state the other side is left in; the casts have no receipt, so
  # the wait for them is bounded and fails with what it found).
  test "terminate ends a shared terminal attach and a shared config watch", %{tmp_dir: dir} do
    start_terminals()
    start_supervised!(HalC2.Settings)
    key = {"th-end", "term-1"}
    {:ok, _} = HalC2.Terminal.attach(terminal_input(key, dir), self())
    :ok = HalC2.Settings.watch(self())

    {:push, _hello, state} = HalC2.Web.Socket.init([])

    state = %{
      state
      | subs: %{
          1 => {:terminal, node(), key},
          2 => {:terminal, node(), key},
          3 => {:config, node()},
          4 => {:config, node()}
        },
        by_terminal: %{key => %{1 => nil, 2 => nil}, {:settings, node()} => %{3 => nil, 4 => nil}}
    }

    assert :ok = HalC2.Web.Socket.terminate(:normal, state)

    await_let_go(key)
  end

  # Upgraded in place and closed before its next message: `terminate/2` is the first to
  # migrate the state, which must reach the version it reads in that one call.
  test "a socket opened before an update in place lets go of what it followed as it closes",
       %{tmp_dir: dir} do
    start_terminals()
    start_supervised!(HalC2.Settings)
    key = {"th-end", "term-1"}
    {:ok, _} = HalC2.Terminal.attach(terminal_input(key, dir), self())
    :ok = HalC2.Settings.watch(self())

    {:push, _hello, state} = HalC2.Web.Socket.init([])

    # Version 7, without the keys later versions added.
    v7 =
      state
      |> Map.take(~w(scopes by_stream monitors buffers shell flush_scheduled)a)
      |> Map.merge(%{
        v: 7,
        session: "session-1",
        subs: %{1 => {:terminal, node(), key}, 2 => {:config, node()}},
        by_terminal: %{key => %{1 => nil}, {:settings, node()} => [2]}
      })

    assert :ok = HalC2.Web.Socket.terminate(:remote, v7)
    await_let_go(key)
  end

  defp terminal_input({thread_id, terminal_id}, dir),
    do: %{"threadId" => thread_id, "terminalId" => terminal_id, "cwd" => dir}

  # Neither the terminal nor the settings hold this process any more.
  defp await_let_go(key) do
    [{session, _}] = Registry.lookup(HalC2.Terminal.Registry, key)

    await_true(
      fn ->
        :sys.get_state(session).subscribers == %{} and
          not Map.has_key?(:sys.get_state(HalC2.Settings).watchers, self())
      end,
      fn ->
        "subscribers=#{inspect(:sys.get_state(session).subscribers)} " <>
          "watchers=#{inspect(Map.keys(:sys.get_state(HalC2.Settings).watchers))}"
      end
    )
  end

  # Bounded condition wait for an end state no receipt announces.
  defp await_true(fun, describe, attempts \\ 200) do
    cond do
      fun.() ->
        :ok

      attempts <= 0 ->
        flunk("the awaited end state never arrived: #{describe.()}")

      true ->
        receive do
        after
          5 -> await_true(fun, describe, attempts - 1)
        end
    end
  end

  # A wedged manual run answers at its run cap with the timed-out task, so
  # its RPC gets that budget: even with a tiny general RPC timeout, the
  # client sees the failed task, not "scheduledTasks.runNow timed out".
  test "a wedged scheduledTasks.runNow answers its client with the timed-out task",
       %{port: port} do
    start_supervised!(HalC2.ScheduledTasks)
    start_supervised!(HalC2.Flows.Supervisor)
    Application.put_env(:hal_c2, :rpc_timeout, 10)
    Application.put_env(:hal_c2, :scheduled_tasks_run_timeout_ms, 200)

    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ ->
      receive do
        :never -> {:ok, %{}}
      end
    end)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :rpc_timeout)
      Application.delete_env(:hal_c2, :scheduled_tasks_run_timeout_ms)
      Application.delete_env(:hal_c2, :scheduled_tasks_fire)
    end)

    {:ok, %{"task" => %{"id" => id}}} =
      HalC2.ScheduledTasks.upsert(%{
        "title" => "Wedged",
        "prompt" => "go",
        "enabled" => false,
        "schedule" => %{"type" => "interval", "everyMs" => 60_000},
        "projectId" => "p1"
      })

    [{_mc, %{"environmentId" => environment}}] = HalC2.Shell.environments()

    client =
      connect(port)
      |> WsClient.send_json(%{
        "t" => "rpc",
        "id" => 9,
        "environment" => environment,
        "method" => "scheduledTasks.runNow",
        "payload" => %{"id" => id}
      })

    {reply, _, _client} = WsClient.recv_until(client, &(&1["t"] == "rpc.result"))

    assert %{
             "id" => 9,
             "result" => %{
               "task" => %{
                 "lastRunStatus" => "failed",
                 "lastRunError" => "The run timed out."
               }
             }
           } = reply
  end

  test "a closed socket's diagrams still waiting for their turn are not drawn", %{port: port} do
    test = self()

    draw = fn request ->
      send(test, {:drawing, request.source, self()})

      receive do
        {:outcome, outcome} -> outcome
      end
    end

    mermaid = start_supervised!({HalC2.Mermaid, draw: draw, limit: 1})
    [{_mc, %{"environmentId" => environment}}] = HalC2.Shell.environments()

    render = fn client, id, source ->
      WsClient.send_json(client, %{
        "t" => "rpc",
        "id" => id,
        "environment" => environment,
        "method" => "mermaid.render",
        "payload" => %{"source" => source}
      })
    end

    open = connect(port) |> render.(1, "first")
    assert_receive {:drawing, "first", drawer}, 5_000

    closing = connect(port) |> render.(1, "a") |> render.(2, "b")
    await_queued(mermaid, ["a", "b"])
    Mint.HTTP.close(closing.conn)
    await_queued(mermaid, [])

    send(drawer, {:outcome, {:ok, %{"status" => "drawn", "svg" => "<svg/>"}}})
    {reply, _, _open} = WsClient.recv_until(open, &(&1["t"] == "rpc.result"))
    assert %{"id" => 1, "result" => %{"status" => "drawn"}} = reply
    :sys.get_state(mermaid)
    refute_received {:drawing, _, _}
  end

  # Each request runs in a task of its own, so nothing says when the server has it: the
  # test looks, a bounded number of times.
  defp await_queued(mermaid, sources, attempts \\ 400) do
    queued =
      for {_, %{source: source}, _} <- :queue.to_list(:sys.get_state(mermaid).queued),
          do: source

    cond do
      Enum.sort(queued) == sources -> :ok
      attempts <= 0 -> flunk("queued #{inspect(queued)}, never #{inspect(sources)}")
      true -> receive after: (5 -> await_queued(mermaid, sources, attempts - 1))
    end
  end

  test "a request that raises is logged and still answered", %{port: port} do
    [{_mc, %{"environmentId" => environment}}] = HalC2.Shell.environments()
    client = connect(port)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        client =
          WsClient.send_json(client, %{
            "t" => "rpc",
            "id" => 1,
            "environment" => environment,
            "method" => "hal-c2.threadRows",
            # Not a thread id, so reading the thread raises.
            "payload" => %{"threadId" => %{}}
          })

        {error, _, _client} = WsClient.recv_until(client, &(&1["t"] == "rpc.error"))
        assert %{"id" => 1} = error
        # The crash term goes to the log, not to the user.
        refute inspect(error) =~ "** ("
      end)

    assert log =~ "[error] hal-c2.threadRows failed: ** ("
  end

  test "an MC without a feature fails that subscription, not the socket", %{port: port} do
    # No terminal hub runs here, as on an MC from before terminals.
    client =
      connect(port)
      |> WsClient.send_json(%{
        "t" => "sub",
        "id" => 1,
        "shape" => %{"type" => "terminals", "mc" => Atom.to_string(node())}
      })

    {%{"t" => "error", "id" => 1}, client} = WsClient.recv(client, @frame)
    client = WsClient.send_json(client, %{"t" => "ping"})
    assert {%{"t" => "pong"}, _} = WsClient.recv(client, @frame)
  end

  test "config sends usage-limit sources after the snapshot, then on every change", %{
    port: port
  } do
    start_supervised!(HalC2.Settings)

    client =
      connect(port)
      |> WsClient.send_json(%{
        "t" => "sub",
        "id" => 3,
        "shape" => %{"type" => "config", "mc" => Atom.to_string(node())}
      })

    # The id is in the predicate so another subscription's frame is skipped, not
    # matched and then failed on.
    usage_frame = &(&1["t"] == "config.usageLimitSources" and &1["id"] == 3)

    {%{"id" => 3, "sources" => []}, [%{"t" => "config"}, %{"t" => "config.themes"}], client} =
      WsClient.recv_until(client, usage_frame)

    source = %{"id" => "hub", "kind" => "cliproxy", "label" => "Hub", "accounts" => []}
    HalC2.Settings.notify_usage_limit_sources([source])

    assert {%{"t" => "config.usageLimitSources", "id" => 3, "sources" => [^source]}, _, _} =
             WsClient.recv_until(client, &(usage_frame.(&1) and &1["sources"] == [source]))
  end

  # #280: a settings page closed and opened again; the unwatch's :erpc.cast may reach
  # HalC2.Settings only after the new page's watch.
  test "a config unwatch landing after the next subscribe leaves that one watching", %{
    port: port
  } do
    start_supervised!(HalC2.Settings)
    gate = LateUnsubscribe.install(HalC2.Settings)
    on_exit(fn -> LateUnsubscribe.uninstall(gate) end)
    shape = %{"type" => "config", "mc" => Atom.to_string(node())}

    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
    {_, _, client} = WsClient.recv_until(client, &(&1["t"] == "config.usageLimitSources"))

    LateUnsubscribe.arm(gate)
    client = WsClient.send_json(client, %{"t" => "unsub", "id" => 1})
    assert_receive :unsubscribe_held, 5_000

    client = WsClient.send_json(client, %{"t" => "sub", "id" => 2, "shape" => shape})
    {_, _, client} = WsClient.recv_until(client, &(&1["t"] == "config.usageLimitSources"))

    source = %{"id" => "hub", "kind" => "cliproxy", "label" => "Hub", "accounts" => []}
    HalC2.Settings.notify_usage_limit_sources([source])

    assert {%{"t" => "config.usageLimitSources", "id" => 2, "sources" => [^source]}, _} =
             WsClient.recv(client, @frame)
  end

  # #273: one socket, two pages showing pull requests.
  test "two subscriptions to pull request refreshes on one socket each follow until their own unsub",
       %{port: port} do
    start_supervised!(HalC2.PullRequests.Refreshes)
    shape = %{"type" => "pullRequestRefreshes", "mc" => Atom.to_string(node())}

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
      |> WsClient.send_json(%{"t" => "sub", "id" => 2, "shape" => shape})

    {[{1, 0}, {2, 0}], client} = refresh_frames(client)

    HalC2.PullRequests.Refreshes.bump()
    assert {[{1, 1}, {2, 1}], client} = refresh_frames(client)

    # One page going leaves the other watching.
    {[], client} = client |> WsClient.send_json(%{"t" => "unsub", "id" => 1}) |> refresh_frames()
    HalC2.PullRequests.Refreshes.bump()
    assert {[{2, 2}], client} = refresh_frames(client)

    {[], client} = client |> WsClient.send_json(%{"t" => "unsub", "id" => 2}) |> refresh_frames()
    HalC2.PullRequests.Refreshes.bump()
    assert {[], _} = refresh_frames(client)
  end

  # #280: the unsub's :erpc.cast may land after the next page's subscribe.
  test "a pull request refreshes unsubscribe landing after the next subscribe leaves that one watching",
       %{port: port} do
    start_supervised!(HalC2.PullRequests.Refreshes)
    gate = LateUnsubscribe.install(HalC2.PullRequests.Refreshes)
    on_exit(fn -> LateUnsubscribe.uninstall(gate) end)
    shape = %{"type" => "pullRequestRefreshes", "mc" => Atom.to_string(node())}

    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
    {[{1, 0}], client} = refresh_frames(client)

    LateUnsubscribe.arm(gate)
    client = WsClient.send_json(client, %{"t" => "unsub", "id" => 1})
    assert_receive :unsubscribe_held, 5_000

    client = WsClient.send_json(client, %{"t" => "sub", "id" => 2, "shape" => shape})
    {[{2, 0}], client} = refresh_frames(client)

    HalC2.PullRequests.Refreshes.bump()
    assert {[{2, 1}], _} = refresh_frames(client)
  end

  # A bump sent for the closed page, still in the socket's mailbox, is older than the new
  # page's snapshot.
  test "a pull request refresh sent before a resubscribe does not follow its snapshot", %{
    port: port
  } do
    start_supervised!(HalC2.PullRequests.Refreshes)
    gate = LateUnsubscribe.install(HalC2.PullRequests.Refreshes)
    on_exit(fn -> LateUnsubscribe.uninstall(gate) end)
    shape = %{"type" => "pullRequestRefreshes", "mc" => Atom.to_string(node())}

    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
    {[{1, 0}], client} = refresh_frames(client)

    LateUnsubscribe.arm(gate, hold: true)
    client = WsClient.send_json(client, %{"t" => "unsub", "id" => 1})
    assert_receive :unsubscribe_held, 5_000

    client = WsClient.send_json(client, %{"t" => "sub", "id" => 2, "shape" => shape})
    assert_receive :subscribe_held, 5_000

    HalC2.PullRequests.Refreshes.bump()
    LateUnsubscribe.release(gate)
    assert {[{2, 1}], _} = refresh_frames(client)
  end

  # An MC that does not answer: the socket watching a service there waits on it once,
  # for one `remote_timeout`, not once to find the service's server and again to watch
  # it (#2283). The peer's socket module holds every call made of it.
  test "a watched service on an MC that does not answer costs one remote timeout", %{
    port: port
  } do
    {_peer, mc} = HalC2.Test.OldMc.start(self())

    [_] =
      :erpc.call(mc, Code, :compile_string, [
        ~S"""
        defmodule HalC2.Web.Socket do
          def service(name), do: hold({:service, name})
          def watch_service(name, fun, args), do: hold({:watch_service, name, fun, args})
          def calls, do: :counters.get(:persistent_term.get(:held), 1)

          def observe(observer) do
            :persistent_term.put(:held, :counters.new(1, []))
            :persistent_term.put(:observer, observer)
          end

          defp hold(call) do
            :counters.add(:persistent_term.get(:held), 1, 1)
            send(:persistent_term.get(:observer), {:remote_call_held, call})
            receive do: (:never -> nil)
          end
        end
        """
      ])

    :ok = :erpc.call(mc, HalC2.Web.Socket, :observe, [self()])
    Application.put_env(:hal_c2, :remote_timeout, 50)
    on_exit(fn -> Application.delete_env(:hal_c2, :remote_timeout) end)

    shape = %{"type" => "pullRequestRefreshes", "mc" => Atom.to_string(mc)}
    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})

    assert_receive {:remote_call_held,
                    {:watch_service, HalC2.PullRequests.Refreshes, :subscribe, [_socket, _ref]}},
                   5_000

    assert {%{"id" => 1, "reason" => "MC unavailable: timeout"}, _, _client} =
             WsClient.recv_until(client, &(&1["t"] == "error"))

    assert :erpc.call(mc, HalC2.Web.Socket, :calls, []) == 1
  end

  # A cluster member whose update failed stays on the release before watched services
  # took a ref.
  test "a watched service on an MC from before refs is followed without one", %{port: port} do
    {_peer, old} = HalC2.Test.OldMc.start(self())
    shape = %{"type" => "pullRequestRefreshes", "mc" => Atom.to_string(old)}

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
      |> WsClient.send_json(%{"t" => "sub", "id" => 2, "shape" => shape})

    assert {[{1, 0}, {2, 0}], client} = pong_refresh_frames(client)
    [socket] = HalC2.Test.OldMc.watchers(old)

    HalC2.Test.OldMc.bump(old)
    assert {[{1, 1}, {2, 1}], client} = pong_refresh_frames(client)

    # The two share the one watch the old MC keeps, let go of with the last. The bump
    # waits for the pong that says the socket has taken the unsub.
    client = WsClient.send_json(client, %{"t" => "unsub", "id" => 1})
    assert {[], client} = pong_refresh_frames(client)
    HalC2.Test.OldMc.bump(old)
    assert {[{2, 2}], client} = pong_refresh_frames(client)

    client |> WsClient.send_json(%{"t" => "unsub", "id" => 2}) |> pong_refresh_frames()
    assert_receive {:old_mc_unsubscribed, ^socket}, 5_000
    assert HalC2.Test.OldMc.watchers(old) == []
  end

  # localServers' shape carries its addresses, `{:local_servers, mc, urls}`, unlike the
  # other services': a restart of the service alone is followed all the same (#2283).
  test "a localServers watch hears from the service again after it restarts alone",
       %{port: port} do
    # Nothing listening, so a scan does not probe this machine's ports while the test
    # asks the restarted server for its state.
    Application.put_env(:hal_c2, :local_servers_listeners, [])
    on_exit(fn -> Application.delete_env(:hal_c2, :local_servers_listeners) end)
    start_supervised!(HalC2.LocalServers)
    shape = %{"type" => "localServers", "mc" => Atom.to_string(node())}
    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
    local_servers? = &(&1["t"] == "localServers" and &1["id"] == 1)
    {_frame, _, client} = WsClient.recv_until(client, local_servers?)

    pid = Process.whereis(HalC2.LocalServers)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000

    # The socket watches the new server: its list is the next frame, and it knows the socket.
    {_frame, _, _client} = WsClient.recv_until(client, local_servers?)
    restarted = Process.whereis(HalC2.LocalServers)
    assert restarted not in [nil, pid]
    assert map_size(:sys.get_state(restarted).watchers) == 1
  end

  # An MC from before `watch_service/3` is watched as before, without a monitor.
  test "a watched service on an MC from before watch_service is followed", %{port: port} do
    {_peer, old} = HalC2.Test.OldMc.start(self())

    [_] =
      :erpc.call(old, Code, :compile_string, [
        ~S"""
        defmodule HalC2.Web.Socket do
          def before_watch_service, do: true
        end
        """
      ])

    shape = %{"type" => "pullRequestRefreshes", "mc" => Atom.to_string(old)}
    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})

    assert {[{1, 0}], client} = pong_refresh_frames(client)
    [socket] = HalC2.Test.OldMc.watchers(old)

    HalC2.Test.OldMc.bump(old)
    assert {[{1, 1}], client} = pong_refresh_frames(client)

    client |> WsClient.send_json(%{"t" => "unsub", "id" => 1}) |> pong_refresh_frames()
    assert_receive {:old_mc_unsubscribed, ^socket}, 5_000
  end

  # HAL-C2 #1760: the unsubscribe is sent by a cast of its own process, so it may land
  # after the client offered its browser again.
  test "a browser offered again stays offered when the earlier offer's end lands late",
       %{port: port} do
    broker = start_supervised!(HalC2.PreviewAutomation)
    1 = :erlang.trace(broker, true, [:receive])
    {client, _connection} = port |> connect() |> offer_browser(1, node())
    assert :connect = elem(next_request(broker), 0)
    client = WsClient.send_json(client, %{"t" => "unsub", "id" => 1})
    let_go = next_request(broker)
    assert :disconnect = elem(let_go, 0)

    {client, connection} = offer_browser(client, 2, node())
    GenServer.cast(broker, let_go)
    assert [%{connection_id: ^connection}] = Map.values(:sys.get_state(broker).clients)

    # And its own end drops it.
    WsClient.send_json(client, %{"t" => "unsub", "id" => 2})
    assert :connect = elem(next_request(broker), 0)
    assert ^let_go = next_request(broker)
    assert :disconnect = elem(next_request(broker), 0)
    assert :sys.get_state(broker).clients == %{}
  end

  test "a browser the MC dropped as gone quiet is offered again by its client", %{port: port} do
    broker = start_supervised!(HalC2.PreviewAutomation)
    {client, connection} = port |> connect() |> offer_browser(1, node())
    caller = %{thread_id: "th-1", instance: "codex"}
    call = Task.async(fn -> HalC2.PreviewAutomation.invoke(caller, "status", %{}) end)
    request? = &(&1["event"]["type"] == "request")
    {%{"id" => 1, "event" => event}, _, client} = WsClient.recv_until(client, request?)
    send(broker, {:timeout, event["request"]["requestId"]})
    {%{"id" => 1, "event" => event}, _, client} = WsClient.recv_until(client, request?)
    send(broker, {:probe_timeout, connection, event["request"]["requestId"]})
    assert {:error, _} = Task.await(call)

    assert {%{"t" => "end", "id" => 1}, [], client} =
             WsClient.recv_until(client, &(&1["id"] == 1))

    {_client, again} = offer_browser(client, 1, node())
    assert [%{connection_id: ^again}] = Map.values(:sys.get_state(broker).clients)
  end

  # A cluster member whose update failed: its broker knows a browser by the socket alone,
  # sends its events bare, and drops whichever one the socket offered last. So letting go
  # is over before the socket reads its client's next frame. This process is the socket.
  test "a browser is offered to an MC from before refs, and let go of before anything else" do
    {_peer, old} = HalC2.Test.OldMc.start(self())

    [_] =
      :erpc.call(old, Code, :compile_string, [
        ~S"""
        defmodule HalC2.PreviewAutomation do
          def connect(host, socket) do
            event = %{"type" => "connected", "connectionId" => "conn-old"}
            send(socket, {:hal_c2_preview_automation, node(), host["clientId"], event})
            {:ok, "conn-old"}
          end

          def disconnect(client_id, socket) do
            send(socket, {:let_go, client_id})
            :ok
          end
        end
        """
      ])

    {:push, _hello, state} = HalC2.Web.Socket.init([])
    offer = {JSON.encode!(offer(1, old)), [opcode: :text]}
    unsub = {JSON.encode!(%{"t" => "unsub", "id" => 1}), [opcode: :text]}
    assert {:ok, state} = HalC2.Web.Socket.handle_in(offer, state)
    assert_receive {:hal_c2_preview_automation, ^old, "desk-1", _connected} = message
    assert {:push, frames, state} = HalC2.Web.Socket.handle_info(message, state)

    assert [%{"t" => "previewAutomation", "id" => 1, "event" => %{"connectionId" => "conn-old"}}] =
             decoded(frames)

    assert {:ok, state} = HalC2.Web.Socket.handle_in(unsub, state)
    assert_received {:let_go, "desk-1"}
    assert state.subs == %{}
  end

  # Upgraded in place: the hosts version 14 kept by client alone, offered without refs.
  test "a browser offered before an update in place still answers agents and can be let go of" do
    start_supervised!(HalC2.PreviewAutomation)
    {:push, _hello, state} = HalC2.Web.Socket.init([])
    host = %{"clientId" => "desk-1", "environmentId" => "env"}
    {:ok, connection} = HalC2.PreviewAutomation.connect(host, self())
    assert_receive {:hal_c2_preview_automation, _, "desk-1", %{"type" => "connected"}} = message
    key = {:preview_automation, node(), "desk-1"}
    v14 = %{state | v: 14, subs: %{1 => key}, by_terminal: %{key => 1}}

    assert {:push, frames, state} = HalC2.Web.Socket.handle_info(message, v14)

    assert [%{"t" => "previewAutomation", "id" => 1, "event" => %{"connectionId" => ^connection}}] =
             decoded(frames)

    unsub = {JSON.encode!(%{"t" => "unsub", "id" => 1}), [opcode: :text]}
    assert {:ok, state} = HalC2.Web.Socket.handle_in(unsub, state)
    assert state.subs == %{}
    assert state.by_terminal == %{}
    assert :sys.get_state(HalC2.PreviewAutomation).clients == %{}
  end

  test "a browser offered before an update in place is offered again when its MC comes back" do
    {_peer, mc} = HalC2.Test.OldMc.start(self())
    :ok = HalC2.Test.OldMc.start_supervisor(mc)
    :ok = HalC2.Test.OldMc.start_broker(mc, self())
    {:push, _hello, state} = HalC2.Web.Socket.init([])
    key = {:preview_automation, mc, "desk-1"}
    v14 = %{state | v: 14, subs: %{1 => key}, by_terminal: %{key => 1}}

    # The install's end has it ask again after every MC here: one may have come back unheard.
    assert {:ok, state} = HalC2.Web.Socket.handle_info(:hal_c2_code_installed, v14)
    assert_receive {:nodeup, ^mc, []}

    assert {:push, frames, state} = HalC2.Web.Socket.handle_info({:hal_c2_mc_ready, mc}, state)
    assert [%{"t" => "resync", "id" => 1}] = decoded(frames)
    assert state.subs == %{}
    assert_receive {:browser_let_go, {:disconnect, "desk-1", _socket, nil}}, 5_000
  end

  defp decoded(frames) do
    for {:text, text} <- List.wrap(frames),
        do: text |> IO.iodata_to_binary() |> JSON.decode!()
  end

  # Offers the client's browser to agents on `mc`, once it is registered there.
  defp offer_browser(client, id, mc) do
    client = WsClient.send_json(client, offer(id, mc))
    {frame, _, client} = WsClient.recv_until(client, &(&1["id"] == id))
    assert %{"t" => "previewAutomation", "event" => %{"type" => "connected"} = event} = frame
    {client, event["connectionId"]}
  end

  defp offer(id, mc) do
    host = %{"clientId" => "desk-1", "environmentId" => "env"}
    shape = %{"type" => "previewAutomation", "mc" => Atom.to_string(mc), "host" => host}
    %{"t" => "sub", "id" => id, "shape" => shape}
  end

  # A service slow to be sent the subscribe (Vcs.Watch starting its server first) takes
  # it after the socket gave up waiting; an unsubscribe sent when it did lands first.
  test "a subscribe taken after the socket gave up on it is let go of after it", %{port: port} do
    start_supervised!(HalC2.PullRequests.Refreshes)
    server = Process.whereis(HalC2.PullRequests.Refreshes)
    gate = LateUnsubscribe.install(HalC2.PullRequests.Refreshes)
    on_exit(fn -> LateUnsubscribe.uninstall(gate) end)
    Application.put_env(:hal_c2, :remote_timeout, 50)
    on_exit(fn -> Application.delete_env(:hal_c2, :remote_timeout) end)
    1 = :erlang.trace(server, true, [:receive])

    LateUnsubscribe.arm(gate, hold: :alone)
    shape = %{"type" => "pullRequestRefreshes", "mc" => Atom.to_string(node())}
    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
    assert_receive :subscribe_held, 5_000
    {%{"id" => 1}, _, _client} = WsClient.recv_until(client, &(&1["t"] == "error"))

    LateUnsubscribe.release(gate)
    assert {:subscribe, socket, ref} = next_request(server)
    assert {:unsubscribe, ^socket, ^ref} = next_request(server)
    assert :sys.get_state(server).watchers == %{}
  end

  # The next call or cast `server` was sent, in the order it was sent them (traced).
  defp next_request(server) do
    receive do
      {:trace, ^server, :receive, {:"$gen_call", _from, request}} -> request
      {:trace, ^server, :receive, {:"$gen_cast", request}} -> request
      {:trace, ^server, :receive, _other} -> next_request(server)
    after
      5_000 -> flunk("#{inspect(server)} was sent nothing more")
    end
  end

  # The pull request refresh frames before the pong answering a ping, as {id, revision}.
  defp pong_refresh_frames(client) do
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, frames, client} = WsClient.recv_until(client, &(&1["t"] == "pong"))

    {for(%{"t" => "pullRequestRefreshes", "id" => id, "revision" => r} <- frames, do: {id, r})
     |> Enum.sort(), client}
  end

  # The pull request refresh frames before the pong answering a ping sent once
  # HalC2.PullRequests.Refreshes has handled what it was sent, as {id, revision}.
  defp refresh_frames(client) do
    :sys.get_state(HalC2.PullRequests.Refreshes)
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, frames, client} = WsClient.recv_until(client, &(&1["t"] == "pong"))

    {for(%{"t" => "pullRequestRefreshes", "id" => id, "revision" => r} <- frames, do: {id, r})
     |> Enum.sort(), client}
  end

  @tag :capture_log
  test "two subscriptions to Slack on one socket each follow it until their own unsub", %{
    port: port
  } do
    :ok = HalC2.Test.FakeSlack.start()
    start_supervised!(HalC2.Slack)
    shape = %{"type" => "slack", "mc" => Atom.to_string(node())}

    client =
      connect(port)
      |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
      |> WsClient.send_json(%{"t" => "sub", "id" => 2, "shape" => shape})

    {[{1, "off"}, {2, "off"}], client} = slack_frames(client)

    {:ok, _} =
      HalC2.Slack.connect(%{
        "botToken" => HalC2.Test.FakeSlack.bot_token(),
        "appToken" => HalC2.Test.FakeSlack.app_token()
      })

    {frames, client} = slack_frames(client)

    assert Enum.sort(frames) == [
             {1, "connected"},
             {1, "connecting"},
             {2, "connected"},
             {2, "connecting"}
           ]

    # One page going leaves the other watching.
    {[], client} = client |> WsClient.send_json(%{"t" => "unsub", "id" => 1}) |> slack_frames()
    {:ok, _} = HalC2.Slack.disconnect()
    assert {[{2, "off"}], client} = slack_frames(client)

    {[], client} = client |> WsClient.send_json(%{"t" => "unsub", "id" => 2}) |> slack_frames()

    {:error, _} =
      HalC2.Slack.connect(%{"botToken" => "xoxb-revoked", "appToken" => "xapp-revoked"})

    assert {[], _} = slack_frames(client)
  end

  # A page closed and opened again: the unsub's :erpc.cast may reach HalC2.Slack only
  # after the new page's subscribe, and must not stop that one being told.
  @tag :capture_log
  test "a Slack unsubscribe landing after the next subscribe leaves that one watching", %{
    port: port
  } do
    :ok = HalC2.Test.FakeSlack.start()
    start_supervised!(HalC2.Slack)
    gate = LateUnsubscribe.install(HalC2.Slack)
    on_exit(fn -> LateUnsubscribe.uninstall(gate) end)
    shape = %{"type" => "slack", "mc" => Atom.to_string(node())}

    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
    {[{1, "off"}], client} = slack_frames(client)

    LateUnsubscribe.arm(gate)
    {[], client} = client |> WsClient.send_json(%{"t" => "unsub", "id" => 1}) |> slack_frames()
    assert_receive :unsubscribe_held, 5_000

    client = WsClient.send_json(client, %{"t" => "sub", "id" => 2, "shape" => shape})
    {[{2, "off"}], client} = slack_frames(client)

    {:ok, _} =
      HalC2.Slack.connect(%{
        "botToken" => HalC2.Test.FakeSlack.bot_token(),
        "appToken" => HalC2.Test.FakeSlack.app_token()
      })

    assert {[{2, "connecting"}, {2, "connected"}], _} = slack_frames(client)
  end

  # A page closed and opened again while Slack connects: the changes the socket was sent
  # for the closed page, still in its mailbox, are older than the new page's snapshot.
  @tag :capture_log
  test "a Slack status sent before a resubscribe does not follow its snapshot", %{port: port} do
    :ok = HalC2.Test.FakeSlack.start()
    start_supervised!(HalC2.Slack)
    gate = LateUnsubscribe.install(HalC2.Slack)
    on_exit(fn -> LateUnsubscribe.uninstall(gate) end)
    shape = %{"type" => "slack", "mc" => Atom.to_string(node())}

    client = connect(port) |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => shape})
    {[{1, "off"}], client} = slack_frames(client)

    LateUnsubscribe.arm(gate, hold: true)
    {[], client} = client |> WsClient.send_json(%{"t" => "unsub", "id" => 1}) |> slack_frames()
    assert_receive :unsubscribe_held, 5_000

    client = WsClient.send_json(client, %{"t" => "sub", "id" => 2, "shape" => shape})
    assert_receive :subscribe_held, 5_000

    {:ok, _} =
      HalC2.Slack.connect(%{
        "botToken" => HalC2.Test.FakeSlack.bot_token(),
        "appToken" => HalC2.Test.FakeSlack.app_token()
      })

    LateUnsubscribe.release(gate)
    assert {[{2, "connected"}], _} = slack_frames(client)
  end

  # #23758 upstream: a large answer in one frame outlasted a slow client's liveness check.
  describe "a client that takes large messages in parts" do
    setup do
      start_supervised!(HalC2.Settings)
      text = String.duplicate("þ", 60_000)
      {:ok, _} = HalC2.Settings.update(&Map.put(&1, "threadTitleInstructions", text))
      %{text: text, shape: %{"type" => "config", "mc" => Atom.to_string(node())}}
    end

    test "gets another answer while a large one is on its way", context do
      client = connect(context.port, "&frameParts=1")

      # In one packet, so the MC has both before the client can answer a part.
      client =
        WsClient.send_json_many(client, [
          %{"t" => "sub", "id" => 1, "shape" => context.shape},
          %{"t" => "ping"}
        ])

      assert {%{"t" => "pong"}, client} = WsClient.recv(client, @frame)
      assert {%{"t" => "config", "id" => 1} = frame, client} = WsClient.recv(client, @frame)
      assert frame["config"]["settings"]["threadTitleInstructions"] == context.text
      assert client.parts == %{}
      assert Enum.all?(client.heard, fn {_, size} -> size < HalC2.Web.Parts.part_size() + 100 end)
    end

    test "and one that does not is sent the same message in one frame", context do
      answer = fn query ->
        client =
          context.port
          |> connect(query)
          |> WsClient.send_json(%{"t" => "sub", "id" => 1, "shape" => context.shape})

        {config, client} = WsClient.recv(client, @frame)
        {config["config"]["settings"], client.heard}
      end

      {settings, heard} = answer.("")
      assert settings["threadTitleInstructions"] == context.text
      assert [size] = for({"config", size} <- heard, do: size)
      assert size > 100_000
      assert {^settings, heard} = answer.("&frameParts=1")
      assert Enum.count(heard, &match?({"part", _size}, &1)) > 5
      assert List.keyfind(heard, "config", 0) == nil
    end

    test "leaves nothing behind when it goes away halfway", context do
      before = sockets()
      client = connect(context.port, "&frameParts=1")
      [socket] = sockets() -- before
      ref = Process.monitor(socket)
      client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => context.shape})

      # The first part is here, and the MC waits for the client to say so.
      wire = Mint.HTTP.get_socket(client.conn)
      assert_receive {:tcp, ^wire, _part}, @frame
      Mint.HTTP.close(client.conn)
      assert_receive {:DOWN, ^ref, :process, ^socket, _reason}, @frame
    end

    test "loses its connection with its session" do
      {:push, _hello, state} = HalC2.Web.PartedSocket.init([])
      {parts, socket} = state
      state = {parts, %{socket | session: "s-1"}}

      assert {:stop, :normal, {4401, "session revoked"}, ^state} =
               HalC2.Web.PartedSocket.handle_info({:hal_c2_session_revoked, "s-1"}, state)
    end
  end

  defp sockets do
    {:ok, pids} = ThousandIsland.connection_pids(Process.whereis(HalC2.Web.Listener))
    pids
  end

  # The Slack frames that came before the pong answering a ping sent now, as
  # {id, state}. HalC2.Slack may answer a change before it tells the socket, so the
  # ping waits for it to finish the change first.
  defp slack_frames(client) do
    HalC2.Slack.status()
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, frames, client} = WsClient.recv_until(client, &(&1["t"] == "pong"))

    {for(%{"t" => "slack", "id" => id, "status" => status} <- frames, do: {id, status["state"]}),
     client}
  end
end
