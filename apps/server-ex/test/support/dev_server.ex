defmodule HalC2.Test.DevServer do
  @moduledoc """
  A stand-in for a dev server, for the preview forward's tests: it listens on
  one address and tells `owner` (a pid on any MC) about its connections. It
  lives in `test/support` so a test can start it on a peer MC as well.

    * `echo/3` sends back every byte it gets. Each connection is reported as
      `{:dev_server, :accepted, conn}`; `send(conn, :close)` closes it from the
      server's side, and one the client closed is reported as
      `{:dev_server, :closed, conn}`.
    * `sink/3` reads nothing until `send(conn, :read)`, which reads all that
      comes and reports `{:dev_server, :closed, conn}` once the connection
      closes: an app that stopped reading. Its connections are reported as
      `{:dev_server, :accepted, conn}`.
    * `websocket/3` answers a page with HTML and a websocket upgrade with an
      echo of each text message. `{:dev_server, :ws_open, conn}` and
      `{:dev_server, :ws_closed, conn}` report each socket, and
      `send(conn, :close)` closes it from the server's side.

  Both return `{port, server}` and stop, with their connections, on `stop/1`
  or when `owner` ends (not when it is only cut off from the server's MC).
  """

  @socket [:binary, active: false, reuseaddr: true, packet: :raw]

  @doc """
  An echo server on `ip` at `port` (0 for a free one). `opts` go to its
  listen socket, such as small `recbuf` and `sndbuf` for an echo that waits
  in its writes after a few KiB.
  """
  def echo(ip, port, owner, opts \\ []),
    do: unreserved(port, fn -> hold(owner, fn -> listen(ip, port, owner, opts, :echo) end) end)

  @doc "A server on `ip` at `port` that reads nothing until told; `opts` as `echo/4`'s."
  def sink(ip, port, owner, opts \\ []),
    do: unreserved(port, fn -> hold(owner, fn -> listen(ip, port, owner, opts, :sink) end) end)

  @doc "An HTTP server with a websocket echo on `ip` at `port` (0 for a free one)."
  def websocket(ip, port, owner) do
    unreserved(port, fn -> websocket_hold(ip, port, owner) end)
  end

  defp websocket_hold(ip, port, owner) do
    hold(owner, fn ->
      {:ok, server} =
        Bandit.start_link(
          plug: {__MODULE__.Plug, owner},
          ip: ip,
          port: port,
          startup_log: false
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      port
    end)
  end

  def stop(server), do: send(server, :stop)

  @doc """
  Calls `start` with a port free at this machine's 127.0.0.1 and ::1, held
  there until `start` returns. A dev server it starts at that port on another
  loopback address can then be forwarded at its own port: one the OS picks
  there may already be taken at 127.0.0.1, by any socket of this machine.
  """
  def on_free_port(start, tries \\ 3) do
    {v4, v6, port} = free_pair()

    try do
      start.(port)
    after
      :gen_tcp.close(v4)
      close_v6(v6)
    end
  rescue
    # Free here, but taken at the dev server's own address: another port.
    error ->
      if tries > 1 and not_started?(error),
        do: on_free_port(start, tries - 1),
        else: reraise(error, __STACKTRACE__)
  end

  @doc """
  Like `on_free_port/1`, but the port stays in use at this machine's 127.0.0.1
  after `start` returns: it gives `{what start returned, listener}` and the
  caller closes the listener. For a test whose point is a port that is in use
  here; one that was free when a step looked and is bound again later can be
  taken in between, by any socket of this machine.
  """
  def on_busy_port(start, tries \\ 3) do
    {v4, v6, port} = free_pair()

    try do
      {start.(port), v4}
    rescue
      error ->
        :gen_tcp.close(v4)
        reraise error, __STACKTRACE__
    after
      close_v6(v6)
    end
  rescue
    # Free here, but taken at the dev server's own address: another port.
    error ->
      if tries > 1 and not_started?(error),
        do: on_busy_port(start, tries - 1),
        else: reraise(error, __STACKTRACE__)
  end

  # `hold/2`'s failure, raised here or on the peer MC an `:erpc` call started it on.
  defp not_started?(%RuntimeError{message: "the dev server did not start" <> _}), do: true
  defp not_started?(%ErlangError{original: {:exception, error, _}}), do: not_started?(error)
  defp not_started?(_error), do: false

  # A port free at 127.0.0.1 and ::1, listened on at both: `{v4, v6, port}`.
  defp free_pair do
    {:ok, v4} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(v4)

    case :gen_tcp.listen(port, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}, ipv6_v6only: true]) do
      {:error, :eaddrinuse} ->
        :gen_tcp.close(v4)
        free_pair()

      v6 ->
        {v4, v6, port}
    end
  end

  defp close_v6(v6), do: with({:ok, socket} <- v6, do: :gen_tcp.close(socket))

  @doc """
  Watches `pid` on this MC from a process of its own, for a test on another MC
  that may be cut off from this one while it ends: `down/1` gives its reason.
  """
  def watch(pid) do
    spawn(fn ->
      ref = Process.monitor(pid)
      reason = receive(do: ({:DOWN, ^ref, :process, _, reason} -> reason))
      receive(do: ({:reason, from} -> send(from, {:reason, reason})))
    end)
  end

  @doc "Waits for the process `watch/1` watches to end, and gives its reason."
  def down(watcher) do
    send(watcher, {:reason, self()})
    receive(do: ({:reason, reason} -> reason))
  end

  # A port the OS picks at one address can be one this MC holds, or held, at another:
  # the cluster tests' distribution listens at 127.0.0.1, and a forward refuses the MC's
  # own ports by number (`HalC2.PreviewForward.Grant.reserved/0`). Each server passed
  # over stays up until one is kept, so the OS cannot hand its port back.
  defp unreserved(0, start), do: pick(start, [])
  defp unreserved(_port, start), do: start.()

  defp pick(start, passed) do
    {port, server} = start.()

    if port in HalC2.PreviewForward.Grant.reserved() do
      pick(start, [server | passed])
    else
      Enum.each(passed, &stop/1)
      {port, server}
    end
  end

  # Runs `start` in a process of its own that outlives the caller (an `:erpc`
  # call's process ends as soon as it returns) and holds what it starts until
  # `owner` ends; its shutdown takes what it linked down with it. A `start` that
  # fails, such as at a port in use, raises here rather than leaving the caller
  # waiting.
  defp hold(owner, start) do
    caller = self()
    ref = make_ref()

    {server, started} =
      spawn_monitor(fn ->
        owned = Process.monitor(owner)
        send(caller, {ref, start.()})

        receive do
          :stop -> :ok
          {:DOWN, ^owned, :process, _, reason} when reason != :noconnection -> :ok
        end

        exit(:shutdown)
      end)

    receive do
      {^ref, port} ->
        Process.demonitor(started, [:flush])
        {port, server}

      {:DOWN, ^started, :process, _, reason} ->
        raise "the dev server did not start: #{inspect(reason)}"
    end
  end

  defp listen(ip, port, owner, opts, serve) do
    {:ok, listen} = :gen_tcp.listen(port, [{:ip, ip} | @socket] ++ opts)
    {:ok, port} = :inet.port(listen)
    spawn_link(fn -> accept(listen, owner, serve) end)
    port
  end

  # Until the server stops, which closes `listen`.
  defp accept(listen, owner, serve) do
    with {:ok, socket} <- :gen_tcp.accept(listen) do
      conn =
        spawn_link(fn ->
          receive(do: ({:socket, socket} -> serve(serve, socket, owner)))
        end)

      :ok = :gen_tcp.controlling_process(socket, conn)
      send(conn, {:socket, socket})
      send(owner, {:dev_server, :accepted, conn})
      accept(listen, owner, serve)
    end
  end

  defp serve(:echo, socket, owner), do: echo(socket, owner)
  defp serve(:sink, socket, owner), do: receive(do: (:read -> drain(socket, owner)))

  defp drain(socket, owner) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, _} -> drain(socket, owner)
      {:error, _} -> send(owner, {:dev_server, :closed, self()})
    end
  end

  defp echo(socket, owner) do
    :ok = :inet.setopts(socket, active: :once)

    receive do
      {:tcp, ^socket, data} ->
        :ok = :gen_tcp.send(socket, data)
        echo(socket, owner)

      {:tcp_closed, ^socket} ->
        send(owner, {:dev_server, :closed, self()})

      :close ->
        :gen_tcp.close(socket)
    end
  end

  defmodule Plug do
    @moduledoc false
    @behaviour Elixir.Plug

    @impl true
    def init(owner), do: owner

    @impl true
    def call(%{request_path: "/ws"} = conn, owner) do
      conn
      |> WebSockAdapter.upgrade(HalC2.Test.DevServer.Socket, owner, [])
      |> Elixir.Plug.Conn.halt()
    end

    def call(conn, _owner) do
      conn
      |> Elixir.Plug.Conn.put_resp_content_type("text/html")
      |> Elixir.Plug.Conn.send_resp(200, "<html>dev server</html>")
    end
  end

  defmodule Socket do
    @moduledoc false
    @behaviour WebSock

    @impl true
    def init(owner) do
      send(owner, {:dev_server, :ws_open, self()})
      {:ok, owner}
    end

    @impl true
    def handle_in({text, opcode: :text}, owner), do: {:push, {:text, text}, owner}
    def handle_in(_frame, owner), do: {:ok, owner}

    @impl true
    def handle_info(:close, owner), do: {:stop, :normal, owner}
    def handle_info(_message, owner), do: {:ok, owner}

    @impl true
    def terminate(_reason, owner) do
      send(owner, {:dev_server, :ws_closed, self()})
      :ok
    end
  end
end
