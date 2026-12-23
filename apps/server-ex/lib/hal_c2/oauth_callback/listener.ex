defmodule HalC2.OAuthCallback.Listener do
  @moduledoc """
  One loopback-only HTTP callback listener on an MC for a pending OAuth
  sign-in.

  Binds the exact callback port on loopback (`127.0.0.1` and, for `localhost`,
  also `::1` when available), never on wildcard addresses and never on this
  MC's reserved ports. Each incoming connection is handled in a short-lived
  `HalC2.Pump` worker process so the listener never blocks while a callback is
  forwarded to the coordinator (which may live on another cluster MC) and hot
  code upgrades never find a process waiting inside this module.

  Stops automatically when the coordinator exits or its cluster node goes away.

  A coordinator on this MC owns the listening sockets, so it can close them
  itself when the listener dies without `terminate/2`.
  """

  use GenServer, restart: :temporary

  alias HalC2.OAuthCallback.Coordinator
  alias HalC2.PreviewForward.Grant

  @socket [:binary, active: false, reuseaddr: true, packet: :raw]
  @max_connections 16
  @max_request_bytes 16_384
  @read_timeout 5_000
  @socket_tags %{socket: true}
  @transient_accept_errors [:econnaborted, :econnreset, :emfile, :enfile, :enobufs]

  def start_link(spec), do: GenServer.start_link(__MODULE__, spec)

  def port(pid) do
    GenServer.call(pid, :port, 5_000)
  catch
    :exit, _ -> {:error, :closed}
  end

  @impl true
  def init(spec) do
    Process.flag(:trap_exit, true)

    with :ok <- check_port(spec.port),
         {:ok, sockets, bound} <- listen(spec.host, spec.port) do
      hand_over(sockets, spec.coordinator)
      for socket <- sockets, do: acceptor(socket)

      {:ok,
       %{
         coordinator: spec.coordinator,
         coordinator_mon: Process.monitor(spec.coordinator),
         host: spec.host,
         port: bound,
         path: spec.path,
         expected_state: spec.state,
         sockets: sockets,
         workers: %{}
       }}
    else
      {:error, reason} -> {:stop, {:shutdown, reason}}
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, {:ok, state.port}, state}

  @impl true
  def handle_info({:accepted, socket}, state) when map_size(state.workers) >= @max_connections do
    :gen_tcp.close(socket)
    {:noreply, state}
  end

  def handle_info({:accepted, socket}, state) do
    config = %{
      listener: self(),
      coordinator: state.coordinator,
      host: state.host,
      port: state.port,
      path: state.path,
      expected_state: state.expected_state,
      read_timeout: read_timeout()
    }

    worker = HalC2.Pump.spawn(__MODULE__, {:await_socket, config})
    mon = Process.monitor(worker)

    case :gen_tcp.controlling_process(socket, worker) do
      :ok ->
        send(worker, {:socket, socket})
        entry = %{mon: mon, delivering: false}
        {:noreply, %{state | workers: Map.put(state.workers, worker, entry)}}

      {:error, _} ->
        :gen_tcp.close(socket)
        Process.demonitor(mon, [:flush])
        Process.exit(worker, :kill)
        {:noreply, state}
    end
  end

  def handle_info({:delivering, worker}, state) do
    case Map.fetch(state.workers, worker) do
      {:ok, entry} ->
        {:noreply,
         %{state | workers: Map.put(state.workers, worker, %{entry | delivering: true})}}

      :error ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, %{coordinator_mon: mon} = state) do
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, _mon, :process, pid, _reason}, state)
      when is_map_key(state.workers, pid) do
    {:noreply, %{state | workers: Map.delete(state.workers, pid)}}
  end

  def handle_info({:DOWN, _mon, :process, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({:EXIT, _acceptor, reason}, state) do
    {:stop, {:shutdown, {:acceptor, reason}}, state}
  end

  @impl true
  def terminate(_reason, state) do
    for socket <- state.sockets, do: :gen_tcp.close(socket)

    # Terminate workers still reading or idling so slow clients cannot pin
    # sockets open after cancel/expiry. Workers already delivering a matched
    # callback are left alone to finish writing their HTML reply and close.
    for {worker, %{delivering: false}} <- state.workers do
      Process.exit(worker, :kill)
    end

    :ok
  end

  @doc false
  def step({:accept, socket, _listener} = s, :start) do
    {:call, {:gen_tcp, :accept, [socket]}, s}
  end

  def step({:accept, socket, listener} = s, {:called, {:ok, conn}}) do
    case :gen_tcp.controlling_process(conn, listener) do
      :ok -> send(listener, {:accepted, conn})
      {:error, _} -> :gen_tcp.close(conn)
    end

    {:call, {:gen_tcp, :accept, [socket]}, s}
  end

  def step({:accept, _socket, _listener}, {:called, {:error, :closed}}) do
    {:done, :ok}
  end

  def step({:accept, socket, _listener} = s, {:called, {:error, reason}})
      when reason in @transient_accept_errors do
    {:call, {:gen_tcp, :accept, [socket]}, s}
  end

  def step({:accept, _socket, _listener}, {:called, {:error, reason}}) do
    exit({:shutdown, reason})
  end

  def step({:await_socket, config} = s, :start) do
    {:receive, @socket_tags, config.read_timeout, s}
  end

  def step({:await_socket, config}, {:message, {:socket, socket}}) do
    deadline = System.monotonic_time(:millisecond) + config.read_timeout
    recv_next(socket, <<>>, deadline, config)
  end

  def step({:await_socket, _config}, :timeout), do: {:done, :ok}

  def step({:read_headers, socket, acc, deadline, config}, {:called, {:ok, chunk}}) do
    next = acc <> chunk

    cond do
      byte_size(next) > @max_request_bytes ->
        send_html(
          socket,
          431,
          "Request Header Fields Too Large",
          "Request too large",
          "Return to HAL-C2."
        )

        :gen_tcp.close(socket)
        {:done, :ok}

      :binary.match(next, "\r\n\r\n") != :nomatch ->
        serve_raw(socket, next, config)
        :gen_tcp.close(socket)
        {:done, :ok}

      true ->
        recv_next(socket, next, deadline, config)
    end
  end

  def step({:read_headers, socket, _acc, _deadline, _config}, {:called, {:error, _reason}}) do
    :gen_tcp.close(socket)
    {:done, :ok}
  end

  defp recv_next(socket, acc, deadline, config) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      :gen_tcp.close(socket)
      {:done, :ok}
    else
      {:call, {:gen_tcp, :recv, [socket, 0, remaining]},
       {:read_headers, socket, acc, deadline, config}}
    end
  end

  defp read_timeout do
    Application.get_env(:hal_c2, :oauth_callback_read_timeout, @read_timeout)
  end

  defp check_port(0), do: :ok

  defp check_port(port) when is_integer(port) and port in 1..65_535 do
    if port in Grant.reserved(), do: {:error, :reserved}, else: :ok
  end

  defp check_port(_), do: {:error, :invalid}

  defp listen("127.0.0.1", port) do
    with {:ok, v4} <- :gen_tcp.listen(port, [{:ip, {127, 0, 0, 1}} | @socket]),
         {:ok, bound} <- :inet.port(v4) do
      {:ok, [v4], bound}
    end
  end

  defp listen("::1", port) do
    with {:ok, v6} <-
           :gen_tcp.listen(port, [
             :inet6,
             {:ip, {0, 0, 0, 0, 0, 0, 0, 1}},
             {:ipv6_v6only, true} | @socket
           ]),
         {:ok, bound} <- :inet.port(v6) do
      {:ok, [v6], bound}
    end
  end

  defp listen("localhost", port) do
    with {:ok, v4} <- :gen_tcp.listen(port, [{:ip, {127, 0, 0, 1}} | @socket]),
         {:ok, bound} <- :inet.port(v4) do
      case :gen_tcp.listen(bound, [
             :inet6,
             {:ip, {0, 0, 0, 0, 0, 0, 0, 1}},
             {:ipv6_v6only, true} | @socket
           ]) do
        {:ok, v6} ->
          {:ok, [v4, v6], bound}

        # Another process holds ::1 at this port: a browser trying ::1 first
        # would land on it instead.
        {:error, :eaddrinuse} ->
          :gen_tcp.close(v4)
          {:error, :eaddrinuse}

        # IPv6 loopback is unavailable on this machine.
        {:error, _} ->
          {:ok, [v4], bound}
      end
    end
  end

  # A socket is a port, which only a process on its own node can own.
  defp hand_over(sockets, coordinator) when node(coordinator) == node() do
    for socket <- sockets, do: :gen_tcp.controlling_process(socket, coordinator)
  end

  defp hand_over(_sockets, _coordinator), do: :ok

  defp acceptor(socket) do
    HalC2.Pump.spawn_link(__MODULE__, {:accept, socket, self()})
  end

  defp serve_raw(socket, raw, config) do
    case parse_request_line(raw) do
      {:ok, method, target} ->
        handle_request(socket, method, target, config)

      {:error, _} ->
        :ok
    end
  end

  defp parse_request_line(raw) do
    case String.split(raw, "\r\n", parts: 2) do
      [line | _] ->
        case String.split(line, " ", parts: 3) do
          [method, target, "HTTP/" <> _] when target != "" -> {:ok, method, target}
          _ -> {:error, :bad_request}
        end

      _ ->
        {:error, :bad_request}
    end
  end

  defp handle_request(socket, method, _target, _config) when method != "GET" do
    send_html(socket, 405, "Method Not Allowed", "Method not allowed", "Return to HAL-C2.")
  end

  defp handle_request(socket, "GET", target, config) do
    uri = URI.parse(target)
    path = if uri.path in [nil, ""], do: "/", else: uri.path
    raw_query = uri.query || ""

    if path != config.path do
      send_html(socket, 404, "Not Found", "Not found", "Waiting for the OAuth callback.")
    else
      validate_and_deliver(socket, path, raw_query, config)
    end
  end

  defp validate_and_deliver(socket, path, raw_query, config) do
    with {:ok, params} <- decode_query(raw_query),
         [state] <- param_values(params, "state"),
         true <- secure_compare(state, config.expected_state),
         true <- has_oauth_answer?(params) do
      host_part = if config.host == "::1", do: "[::1]", else: config.host
      callback_url = "http://#{host_part}:#{config.port}#{path}?#{raw_query}"
      send(config.listener, {:delivering, self()})

      case Coordinator.deliver(config.coordinator, callback_url) do
        :ok ->
          send_html(
            socket,
            200,
            "OK",
            "Signed in",
            "You can close this tab and return to HAL-C2."
          )

        {:pending, message} ->
          send_html(
            socket,
            200,
            "OK",
            "Callback received",
            message
          )

        {:error, message} ->
          send_html(
            socket,
            400,
            "Bad Request",
            "Sign-in did not complete",
            message
          )
      end
    else
      _ ->
        send_html(
          socket,
          400,
          "Bad Request",
          "Invalid callback",
          "This callback does not match the active HAL-C2 sign-in."
        )
    end
  end

  defp decode_query(raw_query) do
    {:ok, raw_query |> URI.query_decoder() |> Enum.to_list()}
  rescue
    ArgumentError -> :error
  end

  defp param_values(params, key), do: for({^key, v} <- params, v != "", do: v)

  defp has_oauth_answer?(params) do
    codes = param_values(params, "code")
    errors = param_values(params, "error")
    match?([_], codes) or match?([_], errors)
  end

  defp secure_compare(a, b) when is_binary(a) and is_binary(b) do
    byte_size(a) == byte_size(b) and :crypto.hash_equals(a, b)
  end

  defp send_html(socket, status, reason, title, detail) do
    body = """
    <!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>#{escape_html(title)} — HAL-C2</title>
      <style>
        :root { color-scheme: light dark; }
        body { font-family: system-ui, -apple-system, sans-serif; display: grid; place-items: center; min-height: 100vh; margin: 0; padding: 24px; }
        main { max-width: 440px; text-align: center; }
        h1 { font-size: 1.25rem; margin: 0 0 0.5rem; }
        p { opacity: 0.75; margin: 0; line-height: 1.5; }
      </style>
    </head>
    <body>
      <main>
        <h1>#{escape_html(title)}</h1>
        <p>#{escape_html(detail)}</p>
      </main>
    </body>
    </html>
    """

    response =
      "HTTP/1.1 #{status} #{reason}\r\n" <>
        "Content-Type: text/html; charset=utf-8\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Cache-Control: no-store\r\n" <>
        "X-Content-Type-Options: nosniff\r\n" <>
        "Connection: close\r\n\r\n" <>
        body

    :gen_tcp.send(socket, response)
  end

  defp escape_html(text) do
    text
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
  end
end
