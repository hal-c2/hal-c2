defmodule HalC2.Service.Notify do
  @moduledoc """
  What the MC tells the systemd unit that runs it (`Type=notify`, `HalC2.Service`): a
  `STATUS=` line while it waits for the MC holding its home (`HalC2.HomeLock`), and
  `READY=1` once it holds the home and listens (`HalC2.Application.children/0`), so
  systemd calls the service active only when clients can reach it (hal-c2/hal-c2#2826).

  Boot takes `NOTIFY_SOCKET` out of the MC's environment (`claim/0`), so nothing the MC
  starts can speak for it; the release's wrapper keeps it for the MC it starts next.
  Without a socket (launchd, a terminal, a desktop app's MC) every message is dropped.
  """

  @key {__MODULE__, :socket}

  @doc "Takes the unit's socket, if any, out of the environment for this MC's messages."
  def claim do
    case System.get_env("NOTIFY_SOCKET") do
      nil ->
        :ok

      socket ->
        HalC2.PersistentTerm.put(@key, socket)
        System.delete_env("NOTIFY_SOCKET")
    end
  end

  @doc "Tells systemd the MC is up: it holds its home and its listener is bound."
  def ready, do: notify("READY=1")

  @doc "Tells systemd what the MC is doing, for `systemctl status`."
  def status(text), do: notify("STATUS=" <> text)

  @doc "Drops the claimed socket, for tests."
  def forget do
    :persistent_term.erase(@key)
    :ok
  end

  # A datagram per message, as sd_notify(3) sends it; a socket that is gone is ignored.
  defp notify(message) do
    with socket when is_binary(socket) <- :persistent_term.get(@key, nil),
         {:ok, sock} <- :socket.open(:local, :dgram) do
      try do
        _ = :socket.sendto(sock, message, %{family: :local, path: address(socket)})
      after
        :socket.close(sock)
      end
    end

    :ok
  end

  # `@name` is a socket in the abstract namespace.
  defp address("@" <> name), do: <<0, name::binary>>
  defp address(path), do: path
end
