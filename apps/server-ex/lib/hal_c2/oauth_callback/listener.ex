defmodule HalC2.OAuthCallback.Listener do
  @moduledoc """
  One loopback-only HTTP callback listener on an MC for a pending OAuth
  sign-in.

  Binds the exact callback port on loopback (`127.0.0.1` and, for `localhost`,
  also `::1` when available), never on wildcard addresses and never on this
  MC's reserved ports. Each incoming connection is handled in a short-lived
  worker process so the listener never blocks while a callback is forwarded to
  the coordinator (which may live on another cluster MC).

  Stops automatically when the coordinator exits or its cluster node goes away.
  """

  use GenServer, restart: :temporary

  alias HalC2.OAuthCallback.Coordinator
  alias HalC2.PreviewForward.Grant

  @socket [:binary, active: false, reuseaddr: true, packet: :raw]
  @max_connections 16
  @max_request_bytes 16_384
  @read_timeout 5_000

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
      coordinator: state.coordinator,
      host: state.host,
      port: state.port,
      path: state.path,
      expected_state: state.expected_state
    }

    {worker, mon} = spawn_monitor(fn -> await_socket(config) end)

    case :gen_tcp.controlling_process(socket, worker) do
      :ok ->
        send(worker, {:socket, socket})
        {:noreply, %{state | workers: Map.put(state.workers, worker, mon)}}

      {:error, _} ->
        :gen_tcp.close(socket)
        Process.demonitor(mon, [:flush])
        Process.exit(worker, :kill)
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
    :ok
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

  defp acceptor(socket) do
    listener = self()
    spawn_link(fn -> accept(socket, listener) end)
  end

  defp accept(socket, listener) do
    case :gen_tcp.accept(socket) do
      {:ok, conn} ->
        :ok = :gen_tcp.controlling_process(conn, listener)
        send(listener, {:accepted, conn})
        accept(socket, listener)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        exit({:shutdown, reason})
    end
  end

  defp await_socket(config) do
    receive do
      {:socket, socket} ->
        try do
          serve(socket, config)
        after
          :gen_tcp.close(socket)
        end
    after
      @read_timeout -> :ok
    end
  end

  defp serve(socket, config) do
    case read_request_line(socket, <<>>) do
      {:ok, method, target} ->
        handle_request(socket, method, target, config)

      {:error, :too_large} ->
        send_html(
          socket,
          431,
          "Request Header Fields Too Large",
          "Request too large",
          "Return to HAL-C2."
        )

      {:error, _} ->
        :ok
    end
  end

  defp read_request_line(socket, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {_pos, _len} ->
        parse_request_line(acc)

      :nomatch ->
        if byte_size(acc) >= @max_request_bytes do
          {:error, :too_large}
        else
          case :gen_tcp.recv(socket, 0, @read_timeout) do
            {:ok, chunk} ->
              next = acc <> chunk

              if byte_size(next) > @max_request_bytes,
                do: {:error, :too_large},
                else: read_request_line(socket, next)

            {:error, reason} ->
              {:error, reason}
          end
        end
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

      case Coordinator.deliver(config.coordinator, callback_url) do
        :ok ->
          send_html(
            socket,
            200,
            "OK",
            "Signed in",
            "You can close this tab and return to HAL-C2."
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
