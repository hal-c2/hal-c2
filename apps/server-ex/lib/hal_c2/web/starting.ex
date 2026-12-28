defmodule HalC2.Web.Starting do
  @moduledoc """
  Stands in at the listener's address while the store migrates, which on a slow machine
  takes minutes in which the port would refuse everyone and the MC would look dead.

  It answers one request, the environment probe, with 503 and `Retry-After`: whoever asks
  whether an MC is there learns that one is on its way. Any other connection is closed
  without an answer, as good as the refused one it would otherwise be: nothing reads or
  writes a store that is not ready, and no client takes an answer for its credential's.

  `HalC2.Application` opens it only when migrations are pending, and closes it right before
  `HalC2.Web` takes the address.
  """

  use ThousandIsland.Handler

  require Logger

  alias ThousandIsland.Socket

  @probe "/.well-known/hal-c2/environment"
  @retry_after 5
  # The longest request it reads: the probe has a line and a few headers.
  @most 16_384

  @doc """
  Listens where the listener of `web` (`HalC2.Web.child_spec/1`) is going to. An address it
  cannot have is `HalC2.Web`'s to report: the store migrates all the same.
  """
  @spec open(Supervisor.child_spec()) :: :ok
  def open(%{start: {Bandit, :start_link, [opts]}}) do
    transport = Keyword.get(opts[:thousand_island_options], :transport_options, [])

    # A listener that cannot start would take its caller, the MC's own start, along.
    trapped = Process.flag(:trap_exit, true)

    started =
      ThousandIsland.start_link(
        handler_module: __MODULE__,
        port: opts[:port],
        transport_options: [ip: opts[:ip]] ++ transport,
        num_acceptors: 2,
        num_connections: 64,
        read_timeout: 5_000,
        shutdown_timeout: 1_000,
        supervisor_options: [name: __MODULE__]
      )

    Process.flag(:trap_exit, trapped)

    with {:error, reason} <- started,
         do: Logger.warning("nobody is told that the MC is starting: #{inspect(reason)}")

    :ok
  end

  @doc "Leaves the address to `HalC2.Web`, as a child of the MC's that runs nothing."
  @spec close() :: :ignore
  def close do
    if pid = Process.whereis(__MODULE__), do: Supervisor.stop(pid)
    :ignore
  end

  @impl ThousandIsland.Handler
  def handle_connection(_socket, _state), do: {:continue, ""}

  # The whole head is read before the answer: closing on unread bytes resets the
  # connection, and the client may lose the answer with it.
  @impl ThousandIsland.Handler
  def handle_data(data, socket, read) do
    read = read <> data

    cond do
      String.contains?(read, "\r\n\r\n") ->
        if probe?(read), do: Socket.send(socket, answer())
        {:close, read}

      byte_size(read) > @most ->
        {:close, read}

      true ->
        {:continue, read}
    end
  end

  defp probe?(request) do
    case :erlang.decode_packet(:http_bin, request, []) do
      {:ok, {:http_request, :GET, {:abs_path, path}, _version}, _rest} ->
        path |> String.split("?") |> hd() == @probe

      _ ->
        false
    end
  end

  # No body: a client that reads one takes it for the MC's descriptor.
  defp answer do
    "HTTP/1.1 503 Service Unavailable\r\nretry-after: #{@retry_after}\r\n" <>
      "content-length: 0\r\ncache-control: no-store\r\nconnection: close\r\n\r\n"
  end
end
