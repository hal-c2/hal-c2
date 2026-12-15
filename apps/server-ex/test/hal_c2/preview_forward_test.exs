defmodule HalC2.PreviewForwardTest do
  # Most cases forward to this MC itself, which takes the same path as another
  # MC (`:erpc` to the node, its grant, its pipes) without starting one; the
  # dev server listens on a loopback address of its own (127.0.0.2), as the
  # thread's MC is told to dial, so this MC's 127.0.0.1 and ::1 stay free.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.PreviewForward
  alias HalC2.Test.DevServer

  @dev {127, 0, 0, 2}
  @thread "th-forward"
  @registry HalC2.PreviewForward.Registry

  setup do
    start_supervised!(HalC2.Preview)
    start_supervised!(HalC2.PreviewForward)
    Application.put_env(:hal_c2, :preview_forward_loopback, [@dev])
    on_exit(fn -> Application.delete_env(:hal_c2, :preview_forward_loopback) end)
    :ok
  end

  describe "refusals" do
    test "a port none of the thread's tabs names is not forwarded" do
      {port, _} = DevServer.echo(@dev, 0, self())
      tab(port + 1)
      tab(port, "th-other")
      assert PreviewForward.forward(node(), @thread, port) == {:error, :not_open}
      assert PreviewForward.listening() == []
    end

    test "the MC's own ports are not forwarded, though a tab names them" do
      HalC2.Test.Env.put_app(:port, 3781)

      for port <- [HalC2.Web.port(), HalC2.Cluster.dist_port()] do
        tab(port)
        assert PreviewForward.forward(node(), @thread, port) == {:error, :reserved}
      end

      assert PreviewForward.listening() == []
    end

    test "an MC that does not answer is unavailable" do
      assert PreviewForward.forward(:nobody@nowhere, @thread, 3000) == {:error, :unavailable}
      assert PreviewForward.listening() == []
    end

    test "only loopback URLs at the port name it" do
      assert PreviewForward.loopback?("http://localhost:3000/cart?x=1#y", 3000)
      assert PreviewForward.loopback?("https://127.0.0.1:3000", 3000)
      assert PreviewForward.loopback?("http://[::1]:3000/", 3000)
      assert PreviewForward.loopback?("http://localhost/", 80)
      refute PreviewForward.loopback?("http://localhost:3001/", 3000)
      assert PreviewForward.loopback?("http://LOCALHOST:3000/", 3000)
      assert PreviewForward.loopback?("http://127.8.9.10:3000/", 3000)
      assert PreviewForward.loopback?("http://[::ffff:7f00:1]:3000/", 3000)
      refute PreviewForward.loopback?("http://example.com:3000/", 3000)
      # A DNS name that only looks like a loopback address is a website.
      refute PreviewForward.loopback?("http://127.example.com:3000/", 3000)
      refute PreviewForward.loopback?("http://127.0.0.1.nip.io:3000/", 3000)
      refute PreviewForward.loopback?("http://[::ffff:c0a8:114]:3000/", 3000)
      refute PreviewForward.loopback?("file://localhost:3000/", 3000)
      refute PreviewForward.loopback?(nil, 3000)
    end
  end

  describe "listening" do
    test "on the dev server's port of this machine's loopback when it is free" do
      {port, _} = DevServer.on_free_port(&DevServer.echo(@dev, &1, self()))
      tab(port)
      assert PreviewForward.forward(node(), @thread, port) == {:ok, port}
      # Asked again, the same forward.
      assert PreviewForward.forward(node(), @thread, port) == {:ok, port}
      assert [{{_, @thread, ^port}, ^port}] = PreviewForward.listening()

      for socket <- :sys.get_state(listener(port)).sockets do
        {:ok, {ip, ^port}} = :inet.sockname(socket)
        assert ip in [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]
      end

      assert round_trip(port, "hello") == "hello"
    end

    test "on another free port when this machine's is taken" do
      # In use here from before the dev server starts, so no other socket of
      # this machine takes the port first.
      {{port, _}, busy} = DevServer.on_busy_port(&DevServer.echo(@dev, &1, self()))
      tab(port)
      assert {:ok, other} = PreviewForward.forward(node(), @thread, port)
      assert other != port
      assert round_trip(other, "hello") == "hello"
      :gen_tcp.close(busy)
    end
  end

  # A port free at 127.0.0.1 and ::1 can be taken at the dev server's own address. Its start
  # used to wait on that forever, until the test's time ran out.
  describe "a dev server at a port in use" do
    setup do
      {:ok, taken} = :gen_tcp.listen(0, ip: @dev)
      {:ok, port} = :inet.port(taken)
      on_exit(fn -> :gen_tcp.close(taken) end)
      %{taken: port}
    end

    test "fails to start, and says so", %{taken: port} do
      for start <- [&DevServer.echo/3, &DevServer.websocket/3] do
        assert_raise RuntimeError, ~r/the dev server did not start/, fn ->
          start.(@dev, port, self())
        end
      end
    end

    test "is started again at another port", %{taken: taken} do
      # The first port offered is taken at the dev server's address; the next is not.
      start = fn port ->
        tried = Process.get(:tried, [])
        Process.put(:tried, [port | tried])
        DevServer.websocket(@dev, if(tried == [], do: taken, else: port), self())
      end

      {{port, _}, busy} = DevServer.on_busy_port(start)
      assert [^port, _first] = Process.get(:tried)
      :gen_tcp.close(busy)

      Process.delete(:tried)
      assert {port, _} = DevServer.on_free_port(start)
      assert [^port, _first] = Process.get(:tried)
    end

    test "is the only failure started again" do
      Process.put(:tried, 0)

      start = fn _port ->
        raise ArgumentError, "tried #{Process.put(:tried, Process.get(:tried) + 1)}"
      end

      assert_raise ArgumentError, fn -> DevServer.on_busy_port(start) end
      assert_raise ArgumentError, fn -> DevServer.on_free_port(start) end
      assert Process.get(:tried) == 2
    end
  end

  # A forward listens at the dev server's port only when that is free on this
  # machine's loopback, so the tests below use the port it gives.
  describe "connections" do
    setup do
      {port, _} = DevServer.echo(@dev, 0, self())
      tab(port)
      {:ok, local} = PreviewForward.forward(node(), @thread, port)
      %{port: port, local: local}
    end

    test "carry bytes both ways, many chunks at a time", %{local: local} do
      socket = connect(local)
      data = :crypto.strong_rand_bytes(3 * 1024 * 1024 + 17)
      # Sent while the echo is read, or both ends' buffers fill.
      sender = Task.async(fn -> :gen_tcp.send(socket, data) end)
      assert {:ok, ^data} = :gen_tcp.recv(socket, byte_size(data), 10_000)
      assert Task.await(sender) == :ok
    end

    # The browser's socket kept the listener's buffer, so one read could be several
    # chunks and put more than the window on the way at once.
    test "the browser's socket is read a chunk at a time", %{port: port, local: local} do
      socket = connect(local)
      assert_receive {:dev_server, :accepted, _}
      [pipe] = Map.keys(:sys.get_state(listener(port)).pipes)
      %{socket: browser} = :sys.get_state(pipe)
      assert {:ok, [buffer: 65_536]} = :inet.getopts(browser, [:buffer])
      :gen_tcp.close(socket)
    end

    test "closed by the browser close at the dev server", %{local: local} do
      socket = connect(local)
      assert_receive {:dev_server, :accepted, conn}
      :gen_tcp.close(socket)
      assert_receive {:dev_server, :closed, ^conn}
    end

    test "closed by the dev server close at the browser, after what it sent", %{local: local} do
      socket = connect(local)
      assert_receive {:dev_server, :accepted, conn}
      :ok = :gen_tcp.send(socket, "last")
      assert {:ok, "last"} = :gen_tcp.recv(socket, 4, 5_000)
      send(conn, :close)
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, 5_000)
      # The forward goes on.
      assert round_trip(local, "again") == "again"
    end

    # Found by proof/hal_c2/preview_forward_proof_test.exs: a pipe that ended when its
    # app refused a chunk lost what the app wrote before it closed.
    test "a chunk an app that has closed refuses is dropped, and the pipe reads on" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
      {:ok, port} = :inet.port(listen)
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      :ok = :gen_tcp.close(socket)
      me = self()
      writer = HalC2.Pump.spawn_link(HalC2.PreviewForward.Pipe, {socket, me, me})

      send(writer, {:write, "x"})
      assert_receive {:preview_forward, :ack}
      send(writer, :close)
      assert_receive {:preview_forward, :flushed}
    end
  end

  # One pipe, the test playing its other end: an app that writes before it reads (an
  # echo, a big response) leaves the pipe's write waiting until the pipe reads, so
  # a pipe that waited in its own `:gen_tcp.send` read nothing and took no acks,
  # and the pair stalled for good (#2621).
  describe "a pipe" do
    setup do
      # Small buffers, so a write waits after a few KiB whatever the machine's are.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, ip: @dev, active: false, recbuf: 4096])
      {:ok, port} = :inet.port(listen)
      pipe = start_supervised!({HalC2.PreviewForward.Pipe, {:dial, port, self()}})
      {:ok, app} = :gen_tcp.accept(listen, 5_000)
      :gen_tcp.close(listen)
      :ok = :inet.setopts(:sys.get_state(pipe).socket, sndbuf: 4096)
      %{pipe: pipe, app: app}
    end

    test "reads its app and takes acks while a write to it waits", %{pipe: pipe, app: app} do
      # The window full of the app's chunks, each read before the next is written.
      for chunk <- ~w(a b c d) do
        :ok = :gen_tcp.send(app, chunk)
        assert_receive {:preview_forward, :data, ^chunk}, 5_000
      end

      # Far more than the buffers hold, which the app does not read yet.
      chunk = :binary.copy("x", 65_536)
      for _ <- 1..4, do: send(pipe, {:preview_forward, :data, chunk})
      :ok = :gen_tcp.send(app, "ping")
      send(pipe, {:preview_forward, :ack})
      assert_receive {:preview_forward, :data, "ping"}, 5_000

      # What waited is all written, in order, each chunk acked once.
      assert {:ok, written} = :gen_tcp.recv(app, 4 * 65_536, 5_000)
      assert written == :binary.copy(chunk, 4)
      for _ <- 1..4, do: assert_receive({:preview_forward, :ack}, 5_000)
      refute_received {:preview_forward, :ack}
    end
  end

  # #2633: a pipe's write to an app that read nothing waited for as long as the app kept
  # its socket open, and the pipe with it, though its other end was gone.
  describe "an app that stops reading" do
    setup do
      HalC2.Test.Env.put_app(:preview_forward_send_timeout, 500)
      {port, _} = DevServer.sink(@dev, 0, self(), recbuf: 4096)
      tab(port)
      {:ok, local} = PreviewForward.forward(node(), @thread, port)
      %{port: port, local: local}
    end

    test "closes its connection, and says why", %{port: port, local: local} do
      socket = connect(local)
      assert_receive {:dev_server, :accepted, dev}
      [accept] = Map.keys(:sys.get_state(listener(port)).pipes)
      %{peer: dial} = :sys.get_state(accept)
      %{writer: writer} = :sys.get_state(dial)
      refs = for pid <- [accept, dial, writer], do: Process.monitor(pid)

      log =
        capture_log(fn ->
          # The browser writes until every buffer on the way is full, and leaves.
          :ok = :inet.setopts(socket, send_timeout: 100)
          fill(socket, :binary.copy("x", 65_536))
          :gen_tcp.close(socket)
          for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 5_000)
        end)

      assert log =~ "closing a connection whose app read nothing for 500 ms"
      # The app's socket closed with the pipe.
      send(dev, :read)
      assert_receive {:dev_server, :closed, ^dev}, 5_000
    end
  end

  describe "a forward closes" do
    test "with the thread's last tab at the port, and its connections with it" do
      {port, _} = DevServer.echo(@dev, 0, self())
      first = tab(port)
      second = tab(port)
      {:ok, local} = PreviewForward.forward(node(), @thread, port)
      ref = Process.monitor(listener(port))
      socket = connect(local)
      assert_receive {:dev_server, :accepted, _}

      {:ok, nil} = HalC2.Preview.close(%{"threadId" => @thread, "tabId" => first})
      # The grant has seen the close: it was sent before `close/1` returned.
      _ = :sys.get_state(grant())
      assert round_trip(local, "still") == "still"

      {:ok, nil} = HalC2.Preview.close(%{"threadId" => @thread, "tabId" => second})
      assert_receive {:DOWN, ^ref, :process, _, _}
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, 5_000)
      # Its listening sockets closed with it. No connect checks that: once free,
      # the port can be any other socket's.
      assert PreviewForward.listening() == []
    end

    test "when the last tab at the port navigates elsewhere" do
      {port, _} = DevServer.echo(@dev, 0, self())
      tab = tab(port)
      {:ok, _} = PreviewForward.forward(node(), @thread, port)
      ref = Process.monitor(listener(port))
      url = "http://localhost:#{port + 1}/"
      {:ok, _} = HalC2.Preview.navigate(%{"threadId" => @thread, "tabId" => tab, "url" => url})
      assert_receive {:DOWN, ^ref, :process, _, _}
      assert PreviewForward.forward(node(), @thread, port) == {:error, :not_open}
    end
  end

  describe "with the thread on another MC" do
    @describetag :tmp_dir
    @describetag :cluster

    setup %{tmp_dir: dir} do
      unless Node.alive?() do
        {_, 0} = System.cmd("epmd", ["-daemon"])
        name = :"hal_c2_test#{System.unique_integer([:positive])}@127.0.0.1"
        {:ok, _} = Node.start(name, :longnames)
      end

      # Controlled over its standard io, so it can be cut off and still stopped.
      {:ok, peer, mc} =
        :peer.start_link(%{
          name: :"hal_c2_peer#{System.unique_integer([:positive])}",
          host: ~c"127.0.0.1",
          longnames: true,
          connection: :standard_io,
          args:
            Enum.flat_map(:code.get_path(), &[~c"-pa", &1]) ++
              [~c"-setcookie", ~c"#{Node.get_cookie()}"]
        })

      HalC2.Test.PeerEnv.start_mc(&:peer.call(peer, &1, &2, &3, :infinity),
        start_mc: true,
        home: Path.join(dir, "peer"),
        port: 0,
        preview_forward_loopback: [@dev]
      )

      {port, _} = :peer.call(peer, DevServer, :echo, [@dev, 0, self()])
      url = "http://localhost:#{port}/"
      {:ok, _} = :peer.call(peer, HalC2.Preview, :open, [%{"threadId" => @thread, "url" => url}])
      {:ok, local} = PreviewForward.forward(mc, @thread, port)
      ref = Process.monitor(listener(port, mc))
      socket = connect(local)
      assert_receive {:dev_server, :accepted, _}, 5_000
      %{peer: peer, mc: mc, local: local, ref: ref, socket: socket}
    end

    test "it closes, with its connections, when the MC stops", context do
      %{peer: peer, local: local, ref: ref, socket: socket} = context
      assert round_trip(local, "hello") == "hello"
      :peer.stop(peer)
      assert_receive {:DOWN, ^ref, :process, _, _}, 10_000
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, 5_000)
      assert PreviewForward.listening() == []
    end

    test "it closes on both MCs when they are cut apart", context do
      %{peer: peer, mc: mc, ref: ref, socket: socket} = context

      [{_, grant, _, _}] =
        :peer.call(peer, DynamicSupervisor, :which_children, [HalC2.PreviewForward.Grants])

      watcher = :peer.call(peer, DevServer, :watch, [grant])
      true = Node.disconnect(mc)
      assert_receive {:DOWN, ^ref, :process, _, {:shutdown, {:grant, :noconnection}}}, 10_000
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, 5_000)
      # The thread's MC dropped its half too, and the connection it dialed.
      assert :peer.call(peer, DevServer, :down, [watcher]) == {:shutdown, {:down, :noconnection}}
      assert_receive {:dev_server, :closed, _}, 5_000
    end
  end

  defp tab(port, thread \\ @thread) do
    url = "http://localhost:#{port}/"
    {:ok, %{"tabId" => tab}} = HalC2.Preview.open(%{"threadId" => thread, "url" => url})
    tab
  end

  defp listener(port, mc \\ node()) do
    [{pid, _}] = Registry.lookup(@registry, {mc, @thread, port})
    pid
  end

  defp grant do
    [{_, pid, _, _}] = DynamicSupervisor.which_children(HalC2.PreviewForward.Grants)
    pid
  end

  defp connect(port) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    socket
  end

  defp fill(socket, chunk) do
    with :ok <- :gen_tcp.send(socket, chunk), do: fill(socket, chunk)
  end

  defp round_trip(port, data) do
    socket = connect(port)
    :ok = :gen_tcp.send(socket, data)
    {:ok, echoed} = :gen_tcp.recv(socket, byte_size(data), 5_000)
    :gen_tcp.close(socket)
    echoed
  end
end
