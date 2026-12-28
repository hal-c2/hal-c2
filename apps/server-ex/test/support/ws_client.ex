defmodule HalC2.Test.WsClient do
  @moduledoc """
  Minimal blocking WebSocket client for tests, speaking JSON text frames. It answers pings
  and joins the parts of a large message, which the MC sends a socket opened with
  `frameParts=1` (`HalC2.Web.Protocol`).
  """

  @doc """
  Connects and upgrades; `transport_opts` go to the socket (`:gen_tcp`). An MC socket
  (`/ws`) names the protocol the MC speaks, as clients do, unless its path names one.
  """
  def connect(port, path, host \\ "127.0.0.1", transport_opts \\ []),
    do: upgrade(port, with_protocol(path), host, transport_opts)

  @doc "As `connect/4`, with the path as given: a socket that names no protocol."
  def upgrade(port, path, host \\ "127.0.0.1", transport_opts \\ []) do
    {:ok, conn} = Mint.HTTP.connect(:http, host, port, transport_opts: transport_opts)
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, path, [])
    {conn, [{:status, ^ref, status}, {:headers, ^ref, headers} | rest]} = recv_http(conn, [])

    if status == 101 do
      {:ok, conn, ws} = Mint.WebSocket.new(conn, ref, status, headers)
      # The server's first frame can arrive in the same packet as the upgrade response.
      early = for {:data, ^ref, data} <- rest, into: "", do: data
      {:ok, ws, frames} = Mint.WebSocket.decode(ws, early)

      # `parts`: an id's unfinished message so far. `heard`: the `t` and size of every text
      # frame, newest first.
      client = %{conn: conn, ws: ws, ref: ref, inbox: [], parts: %{}, heard: []}
      {:ok, Enum.reduce(frames, client, &hear/2)}
    else
      {:error, status}
    end
  end

  defp with_protocol("/ws" <> rest = path) when rest == "" or binary_part(rest, 0, 1) == "?" do
    if path =~ ~r/[?&]protocol=/,
      do: path,
      else:
        "/ws?" <> URI.encode_query(%{"protocol" => HalC2.Web.Protocol.version()}) <> query(rest)
  end

  defp with_protocol(path), do: path

  defp query(""), do: ""
  defp query("?" <> query), do: "&" <> query

  @doc """
  The process serving the one WebSocket open on `web`, a listener. A program looking for
  dev servers on this machine may have a connection of its own open there.
  """
  def server_socket(web) do
    {:ok, pids} = ThousandIsland.connection_pids(web)

    [socket] =
      Enum.filter(pids, fn pid ->
        try do
          match?({_io, %{connection: %{websock_state: _}}}, :sys.get_state(pid))
        catch
          :exit, _closed -> false
        end
      end)

    socket
  end

  def send_json(client, message) do
    {:ok, ws, data} =
      Mint.WebSocket.encode(
        client.ws,
        {:text, IO.iodata_to_binary(JSON.encode_to_iodata!(message))}
      )

    {:ok, conn} = Mint.WebSocket.stream_request_body(client.conn, client.ref, data)
    %{client | conn: conn, ws: ws}
  end

  @doc """
  Sends every message as its own frame but in one write, so they travel in one
  packet: the server handles every frame of a packet before it reads its mailbox.
  """
  def send_json_many(client, messages) do
    {data, ws} =
      Enum.map_reduce(messages, client.ws, fn message, ws ->
        {:ok, ws, data} =
          Mint.WebSocket.encode(
            ws,
            {:text, IO.iodata_to_binary(JSON.encode_to_iodata!(message))}
          )

        {IO.iodata_to_binary(data), ws}
      end)

    {:ok, conn} = Mint.WebSocket.stream_request_body(client.conn, client.ref, Enum.join(data))
    %{client | conn: conn, ws: ws}
  end

  @doc """
  Waits until `pid`'s mailbox holds at least `count` messages — the receipt
  that frames a client sent have queued at a suspended process, in the order
  a test then resumes it in. Bounded: after `attempts` tries it raises with
  the mailbox it found, so a regression fails instead of hanging.
  """
  def await_mailbox(pid, count, attempts \\ 200) do
    await_queued(pid, count, attempts, fn ->
      {:message_queue_len, len} = Process.info(pid, :message_queue_len) || {:message_queue_len, 0}
      len
    end)
  end

  @doc """
  `await_mailbox/3` counting only the calls (`GenServer.call/3`) that wait on `pid`, for a
  process whose own timers land in its mailbox too.
  """
  def await_calls(pid, count, attempts \\ 200) do
    await_queued(pid, count, attempts, fn ->
      {:messages, messages} = Process.info(pid, :messages) || {:messages, []}
      Enum.count(messages, &match?({:"$gen_call", _, _}, &1))
    end)
  end

  defp await_queued(pid, count, attempts, queued) do
    len = queued.()

    cond do
      len >= count ->
        :ok

      attempts <= 0 ->
        raise "mailbox of #{inspect(pid)} never held #{count} messages " <>
                "(#{len}): #{inspect(Process.info(pid, :messages), limit: 20)}"

      true ->
        receive do
        after
          5 -> await_queued(pid, count, attempts - 1, queued)
        end
    end
  end

  @doc """
  Receives the next decoded JSON frame. `timeout` bounds the whole wait: a
  TCP chunk that completes no frame re-checks the same deadline instead of
  re-arming it, so a fragmented-frame trickle cannot extend the wait.
  """
  def recv(%{inbox: [frame | rest]} = client, _timeout), do: {frame, %{client | inbox: rest}}

  def recv(client, timeout) do
    recv_by(client, System.monotonic_time(:millisecond) + timeout, timeout)
  end

  defp recv_by(%{inbox: [frame | rest]} = client, _deadline, _timeout),
    do: {frame, %{client | inbox: rest}}

  defp recv_by(client, deadline, timeout) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: raise("no frame within #{timeout} ms")
    socket = Mint.HTTP.get_socket(client.conn)

    # Only this connection's socket messages; several clients may share a test process.
    receive do
      {tag, ^socket, _} = message when tag in [:tcp, :ssl] ->
        recv_by(feed(client, message), deadline, timeout)
    after
      remaining -> raise "no frame within #{timeout} ms"
    end
  end

  @doc """
  Decodes one of this connection's socket messages into its inbox, for a test
  process that receives from several sockets (and other processes) at once.
  """
  def feed(client, message) do
    {:ok, conn, [{:data, _, data}]} = Mint.WebSocket.stream(client.conn, message)
    {:ok, ws, frames} = Mint.WebSocket.decode(client.ws, data)
    Enum.reduce(frames, %{client | conn: conn, ws: ws}, &hear/2)
  end

  defp hear({:text, text}, client) do
    [first | rest] = String.split(text, "\n", parts: 2)
    message = JSON.decode!(first)
    client = %{client | heard: [{message["t"], byte_size(text)} | client.heard]}

    case rest do
      [] ->
        %{client | inbox: client.inbox ++ [message]}

      [text] ->
        %{"t" => "part", "id" => id, "part" => n, "done" => done} = message
        {^n, joined} = if n == 0, do: {0, ""}, else: Map.fetch!(client.parts, id)

        if done,
          do: %{
            client
            | parts: Map.delete(client.parts, id),
              inbox: client.inbox ++ [JSON.decode!(joined <> text)]
          },
          else: %{client | parts: Map.put(client.parts, id, {n + 1, joined <> text})}
    end
  end

  # The MC may have closed the connection by now, which the next receive finds.
  defp hear({:ping, payload}, client) do
    {:ok, ws, data} = Mint.WebSocket.encode(client.ws, {:pong, payload})

    case Mint.WebSocket.stream_request_body(client.conn, client.ref, data) do
      {:ok, conn} -> %{client | conn: conn, ws: ws}
      {:error, conn, _reason} -> %{client | conn: conn, ws: ws}
    end
  end

  defp hear(_frame, client), do: client

  @doc """
  Receives frames until one matches `fun`, returning it and the frames skipped.
  `timeout` bounds the whole wait, not each frame: a trickle of non-matching
  frames does not extend it. The default is generous for that total bound, so
  a frame a loaded machine sends late still arrives (#76).
  """
  def recv_until(client, fun, timeout \\ 30_000, skipped \\ []) do
    deadline = System.monotonic_time(:millisecond) + timeout
    recv_until(client, fun, timeout, deadline, skipped)
  end

  defp recv_until(client, fun, timeout, deadline, skipped) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: raise("no frame within #{timeout} ms")

    {frame, client} =
      try do
        recv(client, remaining)
      rescue
        # `recv/2` reports the remainder it was given; the caller's budget is
        # the diagnostic that names the wait that actually expired.
        error in RuntimeError ->
          if error.message =~ "no frame within",
            do: raise("no frame within #{timeout} ms"),
            else: reraise(error, __STACKTRACE__)
      end

    if fun.(frame),
      do: {frame, Enum.reverse(skipped), client},
      else: recv_until(client, fun, timeout, deadline, [frame | skipped])
  end

  # Only this connection's socket messages, so a scenario's other mail (closed
  # sockets of earlier clients, service subscriptions) stays in the mailbox.
  defp recv_http(conn, acc) do
    socket = Mint.HTTP.get_socket(conn)

    # Only this connection's socket messages (data, close, error); the test process
    # also gets shell pushes.
    receive do
      message
      when is_tuple(message) and tuple_size(message) >= 2 and elem(message, 1) == socket ->
        {:ok, conn, responses} = Mint.WebSocket.stream(conn, message)
        acc = acc ++ responses
        if Enum.any?(acc, &match?({:done, _}, &1)), do: {conn, acc}, else: recv_http(conn, acc)

      {tag, ^socket} = message when tag in [:tcp_closed, :ssl_closed] ->
        {:ok, conn, responses} = Mint.WebSocket.stream(conn, message)
        {conn, acc ++ responses}
    end
  end
end
