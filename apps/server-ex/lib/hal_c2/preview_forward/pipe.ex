defmodule HalC2.PreviewForward.Pipe do
  @moduledoc """
  One end of one forwarded connection, owning its socket: the browser's on the
  client's MC (`:accept`), the dev server's on the thread's MC (`:dial`). The
  two ends send each other `{:preview_forward, :data, chunk}` (at most
  `@chunk` bytes) and answer each with `{:preview_forward, :ack}`; an end
  reads its socket only while fewer than `@window` of its chunks are unacked,
  so a slow reader slows the writer instead of filling a mailbox.

  An end writes the chunks it gets from a writer process of its own, which
  acks each once written. An app that writes before it reads (an echo, a big
  response) leaves a write waiting until the end reads, which it must still
  do meanwhile, and take its acks (#2621).

  Each end monitors the other: a socket closed or an end gone closes the other
  socket, after the bytes already sent (distribution keeps a pair's messages
  ahead of the `:DOWN`).

  An app that takes none of a write for `@send_timeout` has stopped reading:
  the write fails and the pipe closes, with a warning.
  Else a pipe whose other end is gone would wait to flush to it for as long as
  the app keeps its socket open (#2633).
  """

  use GenServer, restart: :temporary

  require Logger

  @chunk 65_536
  @window 4
  @dial_timeout 5_000
  # Long enough for an app paused a while (a debugger, a busy event loop) that
  # reads again: a write fails only once the app has taken nothing of a chunk
  # for this long.
  @send_timeout 120_000
  @writer_tags %{write: true, close: true}
  @socket [:binary, active: false, packet: :raw, buffer: @chunk]

  def start_link(side), do: GenServer.start_link(__MODULE__, side)

  @impl true
  def init({:accept, grant}) do
    {:ok,
     %{
       side: :accept,
       grant: grant,
       socket: nil,
       peer: nil,
       writer: nil,
       unacked: 0,
       armed: false,
       closing: false
     }}
  end

  def init({:dial, port, peer}) do
    state = %{
      side: :dial,
      socket: nil,
      peer: peer,
      writer: nil,
      unacked: 0,
      armed: false,
      closing: false
    }

    Process.monitor(peer)
    {:ok, state, {:continue, {:dial, port}}}
  end

  @impl true
  def handle_continue({:dial, port}, state) do
    case dial(port) do
      {:ok, socket} -> {:noreply, arm(writer(%{state | socket: socket}))}
      {:error, _} -> {:stop, :normal, state}
    end
  end

  @impl true
  # The listener hands the browser's socket over once this end owns it. Its
  # reads are a chunk at most, as the dev server's are.
  def handle_info({:socket, socket}, %{side: :accept, grant: grant} = state) do
    _ = :inet.setopts(socket, [buffer: @chunk] ++ sending())
    state = %{state | socket: socket}

    case :erpc.call(node(grant), HalC2.PreviewForward, :dial, [grant, self()], @dial_timeout) do
      {:ok, peer} ->
        Process.monitor(peer)
        {:noreply, arm(writer(%{state | peer: peer}))}

      {:error, _} ->
        {:stop, :normal, state}
    end
  catch
    :error, {:erpc, _} -> {:stop, :normal, state}
    :exit, _ -> {:stop, :normal, state}
  end

  # Once the other end is gone what the app writes has nowhere to go.
  def handle_info({:tcp, socket, _data}, %{socket: socket, closing: true} = state),
    do: {:noreply, arm(%{state | armed: false})}

  # A read is one chunk: the socket's buffer is `@chunk` bytes.
  def handle_info({:tcp, socket, data}, %{socket: socket} = state) do
    send(state.peer, {:preview_forward, :data, data})
    {:noreply, arm(%{state | unacked: state.unacked + 1, armed: false})}
  end

  def handle_info({:preview_forward, :data, chunk}, state) do
    send(state.writer, {:write, chunk})
    {:noreply, state}
  end

  def handle_info({:preview_forward, :ack}, state),
    do: {:noreply, arm(%{state | unacked: state.unacked - 1})}

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state),
    do: {:stop, :normal, state}

  # The writer says so too, when the app stopped reading (`step/2`). What the
  # app did not take is dropped: closing the socket does not wait on it.
  def handle_info({:tcp_error, socket, _}, %{socket: socket} = state) do
    _ = :inet.setopts(socket, linger: {true, 0})
    {:stop, :normal, state}
  end

  # The other end is gone, after all it sent: the writer writes what is left
  # and says so. Meanwhile what the app writes is read and dropped, so an app
  # that writes before it reads gets to read it.
  def handle_info({:DOWN, _ref, :process, _, _}, state) do
    send(state.writer, :close)
    {:noreply, arm(%{state | closing: true})}
  end

  def handle_info({:preview_forward, :flushed}, state), do: {:stop, :normal, state}

  @impl true
  def terminate(_reason, %{socket: nil}), do: :ok

  # A writer still running here has chunks nobody can take: the app closed its
  # socket (`exit_on_close`), or this end is closing it now. It is killed
  # rather than left to write; a normal close flushes first (`:flushed`).
  def terminate(_reason, %{socket: socket, writer: writer}) do
    if writer do
      Process.unlink(writer)
      Process.exit(writer, :kill)
    end

    :gen_tcp.shutdown(socket, :write)
    :gen_tcp.close(socket)
  end

  defp arm(%{armed: false, unacked: unacked, closing: closing, socket: socket} = state)
       when (unacked < @window or closing) and socket != nil do
    # A socket already gone says so only here.
    with {:error, _} <- :inet.setopts(socket, active: :once),
         do: send(self(), {:tcp_closed, socket})

    %{state | armed: true}
  end

  defp arm(state), do: state

  defp writer(%{socket: socket, peer: peer} = state) do
    %{state | writer: HalC2.Pump.spawn_link(__MODULE__, {socket, peer, self()})}
  end

  @doc false
  # The writer, on `HalC2.Pump`: each chunk written to `socket` and acked to
  # `peer`, until `:close`, which it tells `pipe` of once the chunks before it
  # are written. An app that has closed its end refuses a chunk, which is
  # dropped: the pipe ends when it reads the close, after what the app wrote
  # before it (a pipe that ended on the refusal would drop those bytes, such as
  # a dev server's last response). An app that has stopped reading times the
  # chunk out (`sending/0`), which ends the pipe as a socket error does. It
  # waits as long as the pipe lives; the link ends it with the pipe.
  def step(writer, :start), do: {:receive, @writer_tags, :infinity, writer}

  def step({socket, peer, pipe} = writer, {:message, {:write, chunk}}) do
    case :gen_tcp.send(socket, chunk) do
      {:error, :timeout} ->
        Logger.warning(
          "preview forward: closing a connection whose app read nothing for " <>
            "#{send_timeout()} ms"
        )

        send(pipe, {:tcp_error, socket, :timeout})
        {:done, :ok}

      _ ->
        send(peer, {:preview_forward, :ack})
        {:receive, @writer_tags, :infinity, writer}
    end
  end

  def step({_socket, _peer, pipe}, {:message, :close}) do
    send(pipe, {:preview_forward, :flushed})
    {:done, :ok}
  end

  # An app's socket: a write it takes none of for the send timeout fails. The
  # writer says so before the pipe closes the socket, so the pipe says why.
  defp sending, do: [send_timeout: send_timeout()]

  # Tests shorten it.
  defp send_timeout,
    do: Application.get_env(:hal_c2, :preview_forward_send_timeout, @send_timeout)

  # `localhost` on this machine: IPv4 first, as most dev servers bind, then
  # IPv6. Tests running two MCs on one machine give the thread's MC a loopback
  # address of its own.
  defp dial(port) do
    Application.get_env(:hal_c2, :preview_forward_loopback, [
      {127, 0, 0, 1},
      {0, 0, 0, 0, 0, 0, 0, 1}
    ])
    |> Enum.reduce_while({:error, :econnrefused}, fn ip, _error ->
      family = if tuple_size(ip) == 8, do: [:inet6], else: []

      case :gen_tcp.connect(ip, port, family ++ @socket ++ sending(), @dial_timeout) do
        {:ok, socket} -> {:halt, {:ok, socket}}
        {:error, reason} -> {:cont, {:error, reason}}
      end
    end)
  end
end
