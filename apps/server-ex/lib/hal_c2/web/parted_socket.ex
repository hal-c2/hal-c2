defmodule HalC2.Web.PartedSocket do
  @moduledoc """
  The connection of a client that takes large frames in parts (`HalC2.Web.Parts`):
  `HalC2.Web.Socket`, with what it sends paced on the way out. Clients that do not ask for
  parts are served by `HalC2.Web.Socket` itself.

  It lives in the socket's process, so a connection that closes takes its unsent parts
  with it.
  """

  @behaviour WebSock

  alias HalC2.Web.{Parts, Protocol, Socket}

  @impl true
  def init(opts), do: opts |> Socket.init() |> out(%Parts{})

  @impl true
  def handle_in({frame, _opts} = message, {parts, socket}),
    do: message |> Socket.handle_in(socket) |> out(ended(parts, frame))

  @impl true
  def handle_info(message, {parts, socket}),
    do: message |> Socket.handle_info(socket) |> out(parts)

  @impl true
  def handle_control({payload, opcode: :pong}, {parts, socket}) do
    {frames, parts} = Parts.pong(parts, payload, now())
    {:push, frames, {parts, socket}}
  end

  def handle_control(_ping, state), do: {:ok, state}

  @impl true
  def terminate(reason, {_parts, socket}), do: Socket.terminate(reason, socket)

  defp out({:ok, socket}, parts), do: {:ok, {parts, socket}}

  defp out({:push, frames, socket}, parts) do
    {frames, parts} = Parts.push(parts, List.wrap(frames), now())
    {:push, frames, {parts, socket}}
  end

  defp out({:stop, reason, code, socket}, parts), do: {:stop, reason, code, {parts, socket}}

  # A subscription the client ended is owed nothing more. Its frame is read here only
  # while an answer is unfinished.
  defp ended(parts, frame) do
    with true <- Parts.unfinished?(parts),
         {:ok, {:unsub, id}} <- Protocol.decode(frame, []) do
      Parts.drop(parts, id)
    else
      _ -> parts
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
