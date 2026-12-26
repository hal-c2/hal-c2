defmodule HalC2.ClusterTest do
  # Starts a second BEAM MC with its own store and joins it to this one.
  use ExUnit.Case, async: false

  alias HalC2.Test.PeerEnv
  alias HalC2.Test.WsClient

  @moduletag :tmp_dir
  @moduletag :cluster

  setup %{tmp_dir: dir} do
    unless Node.alive?() do
      {_, 0} = System.cmd("epmd", ["-daemon"])
      # Unique names, so the test never collides with MCs running on this machine.
      {:ok, _} =
        Node.start(:"hal_c2_test#{System.unique_integer([:positive])}@127.0.0.1", :longnames)
    end

    Application.put_env(:hal_c2, :home, Path.join(dir, "a"))
    Application.put_env(:hal_c2, :port, 0)
    :persistent_term.erase({HalC2.Web, :token})
    start_supervised!({HalC2.Store, path: Path.join([dir, "a", "hal-c2.sqlite"])})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    web = start_supervised!(HalC2.Web)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(web)

    {:ok, peer, b} =
      :peer.start_link(%{
        name: :"hal_c2_peer#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        args: code_path_args()
      })

    PeerEnv.start_mc(&:erpc.call(b, &1, &2, &3),
      start_mc: true,
      home: Path.join(dir, "b"),
      port: 0
    )

    %{port: port, web: web, peer: peer, b: b}
  end

  defp code_path_args, do: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])

  # A peer MC boots with the tests' settings, not a user's: it runs no login shell,
  # no systemd user scope and no durable program, reaches no provider CLI or update
  # check, and reads none of the developer's sign-ins. The MC tests job lost its
  # runner in this file's first peer boot once every MC ran the login shell (#2675).
  test "a peer MC runs with the tests' settings", %{b: b, tmp_dir: dir} do
    for name <- ["GH_CONFIG_DIR", "CLAUDE_CONFIG_DIR", "CODEX_HOME"],
        do: assert(:erpc.call(b, System, :get_env, [name]) =~ dir, name)

    for {key, value} <- [
          login_shell: false,
          scope_runner: :disabled,
          durable_programs: false,
          provider_update_checks: false,
          text_claude_command: "hal-c2-test-no-claude"
        ],
        do: assert(:erpc.call(b, Application, :get_env, [:hal_c2, key]) == value, "#{key}")
  end

  # A plugin that defers to its peers learns that an MC from before `Host.peer/3`
  # named its machine does not run it, rather than counting it as out of reach.
  test "an older MC that does not run a plugin says so to its peers", %{b: b} do
    old = """
    defmodule HalC2.Plugins.Host do
      def peer(_id, _function, _args), do: :none
    end
    """

    :erpc.call(b, Code, :compile_string, [old])

    answers = HalC2.Plugins.Host.peers("code-review", :version, [])
    assert %{"result" => :none, "node" => to_string(b)} in answers
  end

  test "a subscriber on another MC is fed through a relay, which the stream never waits for",
       %{b: b} do
    alias HalC2.Streams

    thread = [{"thread", "local-th", %{"s" => %{"id" => "local-th", "title" => "On a"}}}]
    {:ok, _} = Streams.commit("local-th", :thread, thread)

    # A process on MC b that passes what it is sent on to this test.
    subscriber = Node.spawn(b, Streams.Relay, :loop, [self()])
    :ok = Streams.subscribe("local-th", subscriber, nil)
    assert_receive {:hal_c2_stream, "local-th", {:snapshot, seq, _at, [_thread], :done}}, 1_000
    assert_receive {:hal_c2_stream, "local-th", {:live, ^seq}}, 1_000

    %{relays: %{^subscriber => relay}} = :sys.get_state(Streams.ensure("local-th"))

    # A connection that takes nothing more stops the relay, as a busy one does a sender.
    true = :erlang.suspend_process(relay)
    item = fn text -> [{"turn-item", "i1", %{"a" => %{"text" => text}}}] end
    {:ok, first} = Streams.commit("local-th", :thread, item.("one"))
    {:ok, second} = Streams.commit("local-th", :thread, item.("two"))
    assert Streams.Server.state(Streams.ensure("local-th")).seq == second

    true = :erlang.resume_process(relay)
    assert_receive {:hal_c2_stream, "local-th", {:events, [%{seq: ^first}]}}, 1_000
    assert_receive {:hal_c2_stream, "local-th", {:events, [%{seq: ^second}]}}, 1_000

    ref = Process.monitor(relay)
    :ok = Streams.unsubscribe("local-th", subscriber)
    assert_receive {:DOWN, ^ref, :process, ^relay, _}, 1_000
    assert :sys.get_state(Streams.ensure("local-th")).relays == %{}

    # A stream that stops takes its relays with it, whatever they are in the middle of.
    :ok = Streams.subscribe("local-th", subscriber, nil)
    stream = Streams.ensure("local-th")
    %{relays: %{^subscriber => relay}} = state = :sys.get_state(stream)
    ref = Process.monitor(relay)
    :ok = GenServer.stop(stream)
    assert_receive {:DOWN, ^ref, :process, ^relay, :killed}, 1_000

    # A stream from before relays gives the subscribers it already has one, and sends
    # them their messages under its id as it did.
    subscribers = Map.new(state.subscribers, fn {pid, sub} -> {pid, Map.delete(sub, :name)} end)

    {:ok, %{relays: %{^subscriber => relay}, subscribers: %{^subscriber => %{name: "local-th"}}}} =
      Streams.Server.code_change(1, %{Map.delete(state, :relays) | subscribers: subscribers}, nil)

    send(relay, {:hal_c2_stream, "local-th", :passed_on})
    assert_receive {:hal_c2_stream, "local-th", :passed_on}, 1_000
    Process.exit(relay, :kill)
  end

  test "a client on another MC is sent its view and its pages through its relay, in order",
       %{b: b} do
    alias HalC2.Streams

    run = fn n -> {"run", "run-#{n}", %{"s" => %{"id" => "run-#{n}", "ordinal" => n}}} end

    item = fn n ->
      fields = %{"id" => "item-#{n}", "runId" => "run-#{n}", "ordinal" => n, "text" => ""}
      {"turn-item", "item-#{n}", %{"s" => fields}}
    end

    changes = for n <- 1..2, change <- [run.(n), item.(n)], do: change
    {:ok, seq} = Streams.commit("windowed-th", :thread, changes)

    subscriber = Node.spawn(b, Streams.Relay, :loop, [self()])
    :ok = Streams.subscribe("windowed-th", subscriber, nil, %{window: {:items, 1}})

    assert_receive {:hal_c2_stream, "windowed-th",
                    {:snapshot, ^seq, _at, rows, :done, %{floor: 2, handle: handle}}},
                   1_000

    assert for({"turn-item", id, _} <- rows, do: id) == ["item-2"]
    assert_receive {:hal_c2_stream, "windowed-th", {:live, ^seq, ^handle}}, 1_000

    # A change and then a page, while the connection takes nothing: the page is the
    # stream as of the change, so it must not overtake it.
    %{relays: %{^subscriber => relay}} = :sys.get_state(Streams.ensure("windowed-th"))
    true = :erlang.suspend_process(relay)
    append = [{"turn-item", "item-2", %{"a" => %{"text" => "x"}}}]
    {:ok, next} = Streams.commit("windowed-th", :thread, append)
    :ok = Streams.more("windowed-th", subscriber, 1)
    # The stream has taken both before the relay passes anything on.
    %{subscribers: %{^subscriber => %{view: %{window: %{floor: nil}}}}} =
      :sys.get_state(Streams.ensure("windowed-th"))

    true = :erlang.resume_process(relay)
    assert_receive {:hal_c2_stream, "windowed-th", first}, 1_000
    assert {:events, [%{entity: "item-2"}], ^next} = first
    assert_receive {:hal_c2_stream, "windowed-th", {:page, ^next, page, nil, :done}}, 1_000
    assert for({"turn-item", id, _} <- page, do: id) == ["item-1"]
  end

  # The tagged path across MCs: the socket's late `more` and the page it must
  # not produce both travel the relay, whose order (initial first, then what
  # it is sent) is what the socket's argument rests on.
  test "a more carrying an old tag does not page a tagged subscription through its relay",
       %{b: b} do
    alias HalC2.Streams

    run = fn n -> {"run", "run-#{n}", %{"s" => %{"id" => "run-#{n}", "ordinal" => n}}} end

    item = fn n ->
      fields = %{"id" => "item-#{n}", "runId" => "run-#{n}", "ordinal" => n, "text" => ""}
      {"turn-item", "item-#{n}", %{"s" => fields}}
    end

    changes = for n <- 1..3, change <- [run.(n), item.(n)], do: change
    {:ok, seq} = Streams.commit("tagged-th", :thread, changes)

    subscriber = Node.spawn(b, Streams.Relay, :loop, [self()])
    old = {node(), make_ref()}
    new = {node(), make_ref()}

    :ok = Streams.subscribe("tagged-th", subscriber, nil, %{window: {:items, 1}, tag: old})
    assert_receive {:hal_c2_stream, {"tagged-th", ^old}, {:snapshot, ^seq, _, _, :done, _}}, 1_000
    assert_receive {:hal_c2_stream, {"tagged-th", ^old}, {:live, ^seq, _}}, 1_000

    # The right tag pages through the relay.
    :ok = Streams.more("tagged-th", subscriber, 1, old)
    assert_receive {:hal_c2_stream, {"tagged-th", ^old}, {:page, ^seq, page, 2, :done}}, 1_000
    assert for({"turn-item", id, _} <- page, do: id) == ["item-2"]

    :ok = Streams.unsubscribe("tagged-th", subscriber, old)
    :ok = Streams.subscribe("tagged-th", subscriber, nil, %{window: {:items, 1}, tag: new})
    assert_receive {:hal_c2_stream, {"tagged-th", ^new}, {:snapshot, ^seq, _, _, :done, _}}, 1_000
    assert_receive {:hal_c2_stream, {"tagged-th", ^new}, {:live, ^seq, _}}, 1_000

    :ok = Streams.more("tagged-th", subscriber, 2, old)
    :ok = Streams.more("tagged-th", subscriber, 2, new)
    assert_receive {:hal_c2_stream, {"tagged-th", ^new}, {:page, ^seq, page, nil, :done}}, 1_000
    assert for({"turn-item", id, _} <- page, do: id) == ["item-1", "item-2"]

    # The old tag's ask produced no page before this one (same relay, in order).
    refute_received {:hal_c2_stream, {"tagged-th", _}, {:page, _, _, _, _}}
  end

  # Found by proof/hal_c2/stream_relay_proof_test.exs.
  test "a relay that failed before its subscriber left does not take the stream down",
       %{b: b} do
    alias HalC2.Streams

    {:ok, _} = Streams.commit("left-th", :thread, [{"note", "n1", %{"s" => %{"v" => 1}}}])
    subscriber = Node.spawn(b, Streams.Relay, :loop, [self()])
    :ok = Streams.subscribe("left-th", subscriber, nil)
    assert_receive {:hal_c2_stream, "left-th", {:live, _}}, 1_000
    stream = Streams.ensure("left-th")
    %{relays: %{^subscriber => relay}} = :sys.get_state(stream)

    # The subscriber leaves, and its relay fails before the stream gets to it.
    :ok = :sys.suspend(stream)
    :ok = Streams.unsubscribe("left-th", subscriber)
    ref = Process.monitor(relay)
    Process.exit(relay, :failed)
    assert_receive {:DOWN, ^ref, :process, ^relay, :failed}
    # Taken while suspended: the relay's exit is in the stream's mailbox now.
    %{relays: %{^subscriber => ^relay}} = :sys.get_state(stream)
    :ok = :sys.resume(stream)

    assert %{relays: relays, subscribers: subscribers} = :sys.get_state(stream)
    assert relays == %{} and subscribers == %{}
    assert Streams.ensure("left-th") == stream
  end

  # Found by proof/hal_c2/stream_relay_proof_test.exs.
  test "a client whose relay fails is told to resync, and follows the thread again",
       %{port: port, b: b} do
    {:ok, _} = :erpc.call(b, HalC2.Streams, :commit, ["relayed-th", :thread, [note("n1")]])
    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 1_000)
    shape = %{"type" => "stream", "mc" => Atom.to_string(b), "stream" => "relayed-th"}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {%{"t" => "live"}, _, client} = WsClient.recv_until(client, &(&1["t"] == "live"), 30_000)

    stream = :erpc.call(b, HalC2.Streams, :ensure, ["relayed-th"])
    [relay] = Map.values(:erpc.call(b, :sys, :get_state, [stream]).relays)
    true = :erpc.call(b, Process, :exit, [relay, :failed])
    {resync, _, client} = WsClient.recv_until(client, &(&1["t"] == "resync"), 30_000)
    assert resync == %{"t" => "resync", "id" => 1}
    assert :erpc.call(b, HalC2.Streams, :ensure, ["relayed-th"]) == stream

    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {%{"t" => "live"}, _, client} = WsClient.recv_until(client, &(&1["t"] == "live"), 30_000)
    {:ok, seq} = :erpc.call(b, HalC2.Streams, :commit, ["relayed-th", :thread, [note("n2")]])
    {events, _, _client} = WsClient.recv_until(client, &(&1["t"] == "events"), 30_000)
    assert [[^seq, "note", "n2", _, _at]] = events["events"]
  end

  defp note(id), do: {"note", id, %{"s" => %{"v" => 1}}}

  # Found by proof/hal_c2/stream_relay_proof_test.exs. A suspended socket still takes
  # the messages sent to it. The follow runs in a process the socket spawns, so its
  # answer is seen as that process sends it: a suspended process's receive trace waits
  # until something makes it handle its signals.
  test "a client whose follow is answered as the MCs part and meet again is told it failed",
       %{tmp_dir: dir, port: port, peer: second} do
    {peer, c} = pair(second, dir)
    true = Node.connect(c)
    {:ok, _} = :peer.call(peer, HalC2.Streams, :commit, ["split-th", :thread, [note("n1")]])
    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 1_000)

    # The socket, found by a stream here it follows.
    {:ok, _} = HalC2.Streams.commit("here-th", :thread, [note("n1")])
    here = %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => "here-th"}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => here})
    {%{"t" => "live"}, _, client} = WsClient.recv_until(client, &(&1["t"] == "live"), 30_000)
    [socket] = Map.keys(:sys.get_state(HalC2.Streams.ensure("here-th")).subscribers)

    # The stream on c holds the follow until the socket waits for its answer.
    stream = :erpc.call(c, HalC2.Streams, :ensure, ["split-th"])
    tracer = Node.spawn(c, HalC2.Test.Forward, :loop, [self()])
    1 = :erpc.call(c, :erlang, :trace, [stream, true, [:receive, {:tracer, tracer}]])
    :ok = :erpc.call(c, :sys, :suspend, [stream])
    :erlang.trace(socket, true, [:send, :set_on_spawn])
    shape = %{"type" => "stream", "mc" => Atom.to_string(c), "stream" => "split-th"}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 2, "shape" => shape})

    assert_receive {:trace, ^stream, :receive, {:"$gen_call", _, {:subscribe, ^socket, _, _}}},
                   5_000

    # The answer lands, and the MCs part and meet again, before the socket reads it.
    true = :erlang.suspend_process(socket)
    :ok = :erpc.call(c, :sys, :resume, [stream])
    assert_receive {:trace, _follow, :send, {:hal_c2_followed, _, {:ok, _}}, ^socket}, 5_000
    part_let_go(peer, c, :from_stream, [stream])
    true = Node.connect(c)
    assert :erpc.call(c, :sys, :get_state, [stream]).subscribers == %{}
    true = :erlang.resume_process(socket)
    :erlang.trace(socket, false, [:send, :set_on_spawn])

    {error, _, client} = WsClient.recv_until(client, &(&1["id"] == 2), 30_000)
    assert %{"t" => "error", "id" => 2} = error

    client = WsClient.send_json(client, %{"t" => "sub", "id" => 2, "shape" => shape})
    {%{"t" => "live"}, _, client} = WsClient.recv_until(client, &(&1["t"] == "live"), 30_000)
    {:ok, seq} = :erpc.call(c, HalC2.Streams, :commit, ["split-th", :thread, [note("n2")]])
    {events, _, _client} = WsClient.recv_until(client, &(&1["t"] == "events"), 30_000)
    assert [[^seq, "note", "n2", _, _at]] = events["events"]
  end

  test "one socket sees and follows threads on every MC", %{port: port, peer: peer, b: b} do
    b_name = Atom.to_string(b)
    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 1_000)

    # A thread created on MC b shows up in MC a's shell.
    {:ok, _} =
      :erpc.call(b, HalC2.Streams, :commit, [
        "remote-th",
        :thread,
        [{"thread", "remote-th", %{"s" => %{"id" => "remote-th", "title" => "On b"}}}]
      ])

    client =
      WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => %{"type" => "shell"}})

    # Node b's row arrives in the first shell frame or, if b is still computing it, just after.
    has_remote_row? = fn
      %{"t" => "shell", "rows" => rows} ->
        Enum.any?(rows, &match?([^b_name, "remote-th", "thread", %{"title" => "On b"}], &1))

      %{"t" => "shell.rows", "mc" => ^b_name, "rows" => rows} ->
        Enum.any?(rows, &match?(["remote-th", "thread", %{"title" => "On b"}], &1))

      _ ->
        false
    end

    {_, _, client} = WsClient.recv_until(client, has_remote_row?)

    # Following it from MC a streams events committed on MC b.
    shape = %{"type" => "stream", "mc" => b_name, "stream" => "remote-th"}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 2, "shape" => shape})

    {%{"t" => "live"}, _, client} =
      WsClient.recv_until(client, &(&1["t"] == "live" and &1["id"] == 2), 30_000)

    {:ok, seq} =
      :erpc.call(b, HalC2.Streams, :commit, [
        "remote-th",
        :thread,
        [{"turn-item", "i1", %{"s" => %{"text" => "from b"}}}]
      ])

    {events, _, client} =
      WsClient.recv_until(client, &(&1["t"] == "events" and &1["id"] == 2), 30_000)

    assert [[^seq, "turn-item", "i1", %{"s" => %{"text" => "from b"}}, _at]] = events["events"]

    # Node a describes the whole cluster and serves MC b's config by environment id.
    {:ok, _} = Application.ensure_all_started(:inets)

    {:ok, {{_, 200, _}, _, body}} =
      :httpc.request(~c"http://127.0.0.1:#{port}/.well-known/hal-c2/environment")

    b_env = :erpc.call(b, HalC2.Environment, :id, [])
    assert %{"cluster" => cluster} = JSON.decode!(to_string(body))
    assert Enum.any?(cluster, &(&1["environmentId"] == b_env))

    client =
      WsClient.send_json(client, %{
        "t" => "sub",
        "id" => 3,
        "shape" => %{"type" => "config", "environment" => b_env}
      })

    {config, _, client} = WsClient.recv_until(client, &(&1["t"] == "config"), 30_000)

    assert %{"mc" => ^b_name, "config" => %{"environment" => %{"environmentId" => ^b_env}}} =
             config

    :peer.stop(peer)
    {down, _, client} = WsClient.recv_until(client, &(&1["t"] == "shell.mc"), 5_000)

    assert down == %{
             "t" => "shell.mc",
             "id" => 1,
             "mc" => b_name,
             "online" => false,
             "trying" => true
           }

    assert Enum.any?(HalC2.Shell.rows(), &match?({{^b, "remote-th"}, _}, &1))

    # Removed from the cluster, it is gone with its rows, for clients too.
    HalC2.Shell.forget(b_env)
    {removed, _, _client} = WsClient.recv_until(client, &(&1["t"] == "shell.mc"), 5_000)
    assert %{"mc" => ^b_name, "online" => false, "removed" => true} = removed
    refute Enum.any?(HalC2.Shell.rows(), &match?({{^b, _}, _}, &1))
    refute List.keymember?(HalC2.Shell.environments(), b, 0)
  end

  # A member this test can still reach while the two MCs are apart: its control
  # connection is its standard io, not the cluster's.
  defp member(dir, name \\ :"hal_c2_peer#{System.unique_integer([:positive])}") do
    {:ok, peer, c} =
      :peer.start_link(%{
        name: name,
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: code_path_args() ++ [~c"-setcookie", ~c"#{Node.get_cookie()}"]
      })

    # A boot on a busy machine takes longer than the call's own 5 seconds.
    PeerEnv.start_mc(&:peer.call(peer, &1, &2, &3, :infinity),
      start_mc: true,
      home: Path.join(dir, "c"),
      port: 0
    )

    {peer, c}
  end

  defp put_thread(peer, id, title) do
    change = {"thread", id, %{"s" => %{"id" => id, "title" => title}}}
    {:ok, _} = :peer.call(peer, HalC2.Streams, :commit, [id, :thread, [change]])
    # Its row is put now, and the member's shell has taken it once it answers.
    :ok = :peer.call(peer, HalC2.Streams, :flush_shell, [id])
    {_epoch, _rev} = :peer.call(peer, HalC2.Shell, :version, [])
  end

  # The rows of `mc` this MC's clients are told of until `id` is among them, as
  # `{rows, version}` per message.
  defp rows_until(mc, id, acc \\ []) do
    assert_receive {:hal_c2_shell, {:rows, ^mc, rows, version}}, 5_000
    acc = [{rows, version} | acc]
    if List.keymember?(rows, id, 0), do: Enum.reverse(acc), else: rows_until(mc, id, acc)
  end

  test "a member that comes back sends only the rows that changed while it was away",
       %{tmp_dir: dir} do
    {peer, c} = member(dir)
    HalC2.Shell.subscribe(self(), %{})
    true = Node.connect(c)
    put_thread(peer, "th-1", "One")
    put_thread(peer, "th-2", "Two")
    rows_until(c, "th-2")

    true = Node.disconnect(c)
    assert_receive {:hal_c2_shell, {:mc, ^c, :down}}, 5_000
    put_thread(peer, "th-2", "Renamed")
    true = Node.connect(c)

    sent = rows_until(c, "th-2")
    assert Enum.all?(sent, fn {_rows, version} -> version.reset == false end)
    assert [{"th-2", {"thread", %{"title" => "Renamed"}}}] = Enum.flat_map(sent, &elem(&1, 0))
  end

  test "a member whose shell started again sends its rows whole", %{tmp_dir: dir} do
    {peer, c} = member(dir)
    HalC2.Shell.subscribe(self(), %{})
    true = Node.connect(c)
    put_thread(peer, "th-1", "One")
    put_thread(peer, "th-2", "Two")
    [{_, %{epoch: epoch}} | _] = rows_until(c, "th-2")

    shell = :peer.call(peer, Process, :whereis, [HalC2.Shell])
    true = :peer.call(peer, Process, :exit, [shell, :kill])

    # What this MC held of it counted another run's changes: all of it is replaced.
    {rows, version} = List.last(rows_until(c, "th-2"))
    assert version.reset
    assert version.epoch != epoch
    assert for({id, {"thread", _}} <- rows, do: id) |> Enum.sort() == ~w(th-1 th-2)
  end

  test "a plugin topic watched on a member is followed again once the MCs meet again",
       %{tmp_dir: dir, port: port, peer: second} do
    {peer, c} = pair(second, dir)
    true = Node.connect(c)
    id = topic_plugin(peer)
    publish(peer, id, "before")

    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 1_000)
    shape = %{"type" => "plugin", "mc" => Atom.to_string(c), "id" => id, "topic" => "watched"}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {first, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert %{"t" => "plugin", "value" => "before"} = first

    part_let_go(peer, c, :from_topic, [id, "watched"])
    publish(peer, id, "while parted")
    true = Node.connect(c)

    {resync, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert resync == %{"t" => "resync", "id" => 1}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {now, _, client} = WsClient.recv_until(client, &(&1["t"] == "plugin"), 30_000)
    assert now["value"] == "while parted"

    publish(peer, id, "after")
    {later, _, _client} = WsClient.recv_until(client, &(&1["t"] == "plugin"), 30_000)
    assert later["value"] == "after"
  end

  # Reloading keeps sockets up, so one may hold watches a parting ended before it could hear of it.
  test "a socket from before it heard MCs come back follows again what a parting ended as it is upgraded",
       %{tmp_dir: dir, port: port, web: web, peer: second} do
    {peer, c} = pair(second, dir)
    true = Node.connect(c)
    id = topic_plugin(peer)
    publish(peer, id, "before")

    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 1_000)
    shape = %{"type" => "plugin", "mc" => Atom.to_string(c), "id" => id, "topic" => "watched"}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {first, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert %{"t" => "plugin", "value" => "before"} = first

    socket = as_v12(web)
    part_let_go(peer, c, :from_topic, [id, "watched"])
    publish(peer, id, "while parted")
    true = Node.connect(c)
    # Any message after the upgrade is the first its new code handles.
    send(socket, :after_upgrade)

    {resync, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert resync == %{"t" => "resync", "id" => 1}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {now, _, client} = WsClient.recv_until(client, &(&1["t"] == "plugin"), 30_000)
    assert now["value"] == "while parted"

    publish(peer, id, "after")
    {later, _, _client} = WsClient.recv_until(client, &(&1["t"] == "plugin"), 30_000)
    assert later["value"] == "after"
  end

  # Older code kept `unreached` and stopped node news as its last lost terminal came back.
  test "a socket back from older code follows again what a parting ended as it is upgraded",
       %{tmp_dir: dir, port: port, web: web, peer: second} do
    {peer, c} = pair(second, dir)
    true = Node.connect(c)
    id = topic_plugin(peer)
    publish(peer, id, "before")

    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 1_000)
    shape = %{"type" => "plugin", "mc" => Atom.to_string(c), "id" => id, "topic" => "watched"}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {first, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert %{"t" => "plugin", "value" => "before"} = first

    deafen(web)
    part_let_go(peer, c, :from_topic, [id, "watched"])
    publish(peer, id, "while parted")
    true = Node.connect(c)

    # An HTTP/2 connection has no clause for a message it doesn't know.
    http2 = http2_connection(port)
    assert {:ok, _changes} = HalC2.Upgrade.Tree.sync()

    {resync, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert resync == %{"t" => "resync", "id" => 1}
    # It answers once it has handled whatever the install sent it.
    assert {_socket, _state} = :sys.get_state(http2, 30_000)

    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {now, _, client} = WsClient.recv_until(client, &(&1["t"] == "plugin"), 30_000)
    assert now["value"] == "while parted"

    publish(peer, id, "after")
    {later, _, _client} = WsClient.recv_until(client, &(&1["t"] == "plugin"), 30_000)
    assert later["value"] == "after"
  end

  # The code installed hears no nodeup until the install ends, and the MC may be back by then.
  test "a terminal lost while its socket was deaf is attached again as the install ends",
       %{tmp_dir: dir, port: port, web: web, peer: second} do
    {_peer, c} = pair(second, dir)
    true = Node.connect(c)

    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 1_000)
    input = %{"threadId" => "deaf-th", "terminalId" => "term-1", "cwd" => dir}
    shape = %{"type" => "terminal", "mc" => Atom.to_string(c), "input" => input}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {first, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert %{"t" => "terminal", "event" => %{"type" => "snapshot"}} = first

    deafen(web)
    cookie = Node.get_cookie()
    Node.set_cookie(c, :elsewhere)
    on_exit(fn -> Node.set_cookie(c, cookie) end)
    part(c)
    {lost, _, client} = WsClient.recv_until(client, &(&1["event"]["type"] == "error"), 30_000)
    assert lost["event"]["message"] =~ "reattaching when it is back"

    Node.set_cookie(c, cookie)
    true = Node.connect(c) or Node.connect(c)
    assert {:ok, _changes} = HalC2.Upgrade.Tree.sync()

    {resync, _, client} = WsClient.recv_until(client, &(&1["t"] == "resync"), 30_000)
    assert resync == %{"t" => "resync", "id" => 1}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {again, _, _client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert %{"t" => "terminal", "event" => %{"type" => "snapshot"}} = again
  end

  test "a plugin topic asked for while its MC was away is asked again once it has started",
       %{tmp_dir: dir, port: port, peer: second} do
    {peer, c} = pair(second, dir)
    true = Node.connect(c)
    id = topic_plugin(peer)
    publish(peer, id, "now")

    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 1_000)
    shape = %{"type" => "plugin", "mc" => Atom.to_string(c), "id" => id, "topic" => "watched"}
    # Asked for and let go, so the socket knows the member before it goes away.
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {_, _, client} = WsClient.recv_until(client, &(&1["t"] == "plugin"), 30_000)
    client = WsClient.send_json(client, %{"t" => "unsub", "id" => 1})

    cookie = Node.get_cookie()
    Node.set_cookie(c, :elsewhere)
    on_exit(fn -> Node.set_cookie(c, cookie) end)
    part(c)
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 2, "shape" => shape})
    {error, _, client} = WsClient.recv_until(client, &(&1["t"] == "error"), 30_000)
    assert %{"id" => 2, "reason" => "MC unavailable: noconnection"} = error

    # Still starting: it is not asked until its services are up.
    :ok = :peer.call(peer, :sys, :suspend, [HalC2.Supervisor])
    Node.set_cookie(c, cookie)
    # The failed watch's let-go dialled too, maybe with the wrong cookie still: the
    # first connect can only wait for that attempt to end.
    true = Node.connect(c) or Node.connect(c)
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, before, client} = WsClient.recv_until(client, &(&1["t"] == "pong"), 30_000)
    refute Enum.any?(before, &(&1["t"] == "resync"))

    :ok = :peer.call(peer, :sys, :resume, [HalC2.Supervisor])
    {resync, _, client} = WsClient.recv_until(client, &(&1["t"] == "resync"), 30_000)
    assert resync == %{"t" => "resync", "id" => 2}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 2, "shape" => shape})
    {now, _, _client} = WsClient.recv_until(client, &(&1["t"] == "plugin"), 30_000)
    assert now["value"] == "now"
  end

  test "a first watch that fails as a member starts is asked again once it has started",
       %{tmp_dir: dir, port: port, peer: second} do
    {peer, c} = pair(second, dir)
    id = topic_plugin(peer)
    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 1_000)

    :ok = :peer.call(peer, Supervisor, :terminate_child, [HalC2.Supervisor, HalC2.Plugins])
    :ok = :peer.call(peer, :sys, :suspend, [HalC2.Supervisor])
    true = Node.connect(c)
    # The socket has heard it come back, watching nothing of it yet.
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, _, client} = WsClient.recv_until(client, &(&1["t"] == "pong"), 30_000)

    shape = %{"type" => "plugin", "mc" => Atom.to_string(c), "id" => id, "topic" => "watched"}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {error, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert %{"t" => "error"} = error

    :ok = :peer.call(peer, :sys, :resume, [HalC2.Supervisor])
    {:ok, _} = :peer.call(peer, Supervisor, :restart_child, [HalC2.Supervisor, HalC2.Plugins])
    {resync, _, client} = WsClient.recv_until(client, &(&1["t"] == "resync"), 30_000)
    assert resync == %{"t" => "resync", "id" => 1}

    publish(peer, topic_plugin(peer), "now")
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {now, _, _client} = WsClient.recv_until(client, &(&1["t"] == "plugin"), 30_000)
    assert now["value"] == "now"
  end

  test "a desktop's browser offered to a member is used again once the MCs meet again",
       %{tmp_dir: dir, port: port, peer: second} do
    {peer, c} = pair(second, dir)
    true = Node.connect(c)
    {client, connection} = port |> hello() |> offer_browser(c)

    part_let_go(peer, c, :from_browser_hosts, [])
    assert browser_hosts(peer) == []
    true = Node.connect(c)

    # Told once, and what it offers again is the only registration.
    {resync, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert resync == %{"t" => "resync", "id" => 1}
    {client, again} = offer_browser(client, c)
    assert again != connection
    client = agent_uses_browser(peer, client, again)
    assert [%{connection_id: ^again}] = browser_hosts(peer)

    # Parting a second time is no different.
    part_let_go(peer, c, :from_browser_hosts, [])
    true = Node.connect(c)
    {resync, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert resync == %{"t" => "resync", "id" => 1}
    {client, third} = offer_browser(client, c)
    client = agent_uses_browser(peer, client, third)
    assert {[], _client} = settled(client)
  end

  test "a desktop's browser is used again once a member's preview service has restarted",
       %{tmp_dir: dir, port: port, peer: second} do
    {peer, c} = pair(second, dir)
    true = Node.connect(c)
    {client, connection} = port |> hello() |> offer_browser(c)

    broker = :peer.call(peer, Process, :whereis, [HalC2.PreviewAutomation])
    true = :peer.call(peer, Process, :exit, [broker, :kill])

    # Offered again by the MC the desktop is connected to: the desktop does nothing.
    {again, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert %{"t" => "previewAutomation", "event" => %{"type" => "connected"} = event} = again
    assert event["connectionId"] != connection
    client = agent_uses_browser(peer, client, event["connectionId"])
    assert {[], _client} = settled(client)
  end

  test "a desktop's browser is used again once a member has restarted",
       %{tmp_dir: dir, port: port, peer: second} do
    {peer, c} = pair(second, dir)
    true = Node.connect(c)
    {client, _connection} = port |> hello() |> offer_browser(c)

    :ok = :peer.stop(peer)
    [name, _host] = c |> Atom.to_string() |> String.split("@")
    {peer, ^c} = member(dir, String.to_atom(name))
    true = Node.connect(c)

    {resync, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert resync == %{"t" => "resync", "id" => 1}
    {client, again} = offer_browser(client, c)
    client = agent_uses_browser(peer, client, again)
    assert {[], _client} = settled(client)
  end

  test "a browser no longer offered as the MCs part is not offered again as they meet",
       %{tmp_dir: dir, port: port, peer: second} do
    {peer, c} = pair(second, dir)
    true = Node.connect(c)
    {client, _connection} = port |> hello() |> offer_browser(c)
    {other, _connection} = port |> hello() |> offer_browser(c, "desk-2")

    part_let_go(peer, c, :from_browser_hosts, [])
    client = WsClient.send_json(client, %{"t" => "unsub", "id" => 1})
    # Answered once the unsubscribe before it has been taken.
    {[], client} = settled(client)
    true = Node.connect(c)

    # The other desktop's socket has heard the MC come back; this one asks for nothing.
    {%{"t" => "resync"}, _, _other} = WsClient.recv_until(other, &(&1["id"] == 1), 30_000)
    assert {[], _client} = settled(client)
    assert browser_hosts(peer) == []
  end

  defp hello(port) do
    {:ok, client} = WsClient.connect(port, "/ws?token=#{HalC2.Web.token()}")
    {%{"t" => "hello"}, client} = WsClient.recv(client, 1_000)
    client
  end

  # Offers the client's browser to `mc` as subscription 1, once it is registered there.
  defp offer_browser(client, mc, client_id \\ "desk-1") do
    host = %{"clientId" => client_id, "environmentId" => "env-desktop"}
    shape = %{"type" => "previewAutomation", "mc" => Atom.to_string(mc), "host" => host}
    client = WsClient.send_json(client, %{"t" => "sub", "id" => 1, "shape" => shape})
    {first, _, client} = WsClient.recv_until(client, &(&1["id"] == 1), 30_000)
    assert %{"t" => "previewAutomation", "event" => %{"type" => "connected"} = event} = first
    {client, event["connectionId"]}
  end

  # An agent on the member asks the client's browser for its status and is answered.
  defp agent_uses_browser(peer, client, connection) do
    ask = [%{thread_id: "th-agent", instance: "codex"}, "status", %{}]
    asked = Task.async(fn -> :peer.call(peer, HalC2.PreviewAutomation, :invoke, ask, 60_000) end)
    request? = &(&1["event"]["type"] == "request")
    {%{"event" => event}, _, client} = WsClient.recv_until(client, request?, 30_000)
    assert event["connectionId"] == connection

    answer = %{
      "clientId" => "desk-1",
      "connectionId" => connection,
      "requestId" => event["request"]["requestId"],
      "ok" => true,
      "result" => %{"tabId" => "tab-1"}
    }

    :ok = :peer.call(peer, HalC2.PreviewAutomation, :respond, [answer])
    assert {:ok, %{"tabId" => "tab-1"}} = Task.await(asked, 60_000)
    client
  end

  defp browser_hosts(peer),
    do: Map.values(:peer.call(peer, :sys, :get_state, [HalC2.PreviewAutomation]).clients)

  # The frames for subscription 1 that reach the client before its ping is answered.
  defp settled(client) do
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, before, client} = WsClient.recv_until(client, &(&1["t"] == "pong"), 30_000)
    {Enum.filter(before, &(&1["id"] == 1)), client}
  end

  # A plugin of the member's that may publish, as a running one does.
  defp topic_plugin(peer) do
    # It may still be starting its plugins.
    state = :peer.call(peer, :sys, :get_state, [HalC2.Plugins, 30_000], 30_000)
    {id, _plugin} = Enum.at(state.plugins, 0)
    :ok = :peer.call(peer, HalC2.Test.RunningPlugin, :mark, [id])
    id
  end

  # A member with no third MC: parting one of three from another leaves an overlap,
  # which `global` cuts whenever it gets to it, after they have met again too.
  defp pair(second, dir) do
    :ok = :peer.stop(second)
    member(dir)
  end

  # The process serving an HTTP/2 connection of the test's, once it has answered the preface.
  defp http2_connection(port) do
    test = self()
    event = [:thousand_island, :connection, :start]
    on_start = fn _, _, _, _ -> send(test, {:accepted, self()}) end
    :ok = :telemetry.attach({__MODULE__, test}, event, on_start, nil)
    {:ok, tcp} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    assert_receive {:accepted, pid}, 30_000
    :ok = :telemetry.detach({__MODULE__, test})
    empty_settings = <<0::24, 4, 0, 0::32>>
    :ok = :gen_tcp.send(tcp, ["PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", empty_settings])
    assert {:ok, <<_::24, 4, _::binary>>} = :gen_tcp.recv(tcp, 0, 30_000)
    pid
  end

  # The test's one socket as older code leaves it: deaf to MCs, its state kept.
  defp deafen(web) do
    socket = WsClient.server_socket(web)

    :sys.replace_state(socket, fn state ->
      :ok = :net_kernel.monitor_nodes(false, node_type: :all)
      state
    end)
  end

  # The test's one socket as version 12 kept it: deaf to MCs coming back.
  defp as_v12(web) do
    socket = WsClient.server_socket(web)

    :sys.replace_state(socket, fn {io, %{connection: connection} = handler} ->
      :ok = :net_kernel.monitor_nodes(false, node_type: :all)
      old = connection.websock_state |> Map.delete(:unreached) |> Map.put(:v, 12)
      {io, %{handler | connection: %{connection | websock_state: old}}}
    end)

    socket
  end

  defp part(c) do
    _ = Node.disconnect(c)
    refute c in Node.list()
  end

  # Parted from `c`'s side, and not back until `c` has let go of what this MC watched.
  defp part_let_go(peer, c, from, args) do
    true = Node.monitor(c, true)
    :ok = :peer.call(peer, HalC2.Test.Parting, from, [node() | args], 60_000)
    assert_receive {:nodedown, ^c}, 30_000
  end

  defp publish(peer, id, value) do
    :ok = :peer.call(peer, HalC2.Plugins, :publish, [id, "watched", value])
    # Told once the host answers.
    _ = :peer.call(peer, :sys, :get_state, [HalC2.Plugins])
    :ok
  end
end
