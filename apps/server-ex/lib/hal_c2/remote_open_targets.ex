defmodule HalC2.RemoteOpenTargets do
  @moduledoc """
  The SSH names this machine advertises (`remoteOpenTargets`) for a client elsewhere to
  open a workspace in its own editor over SSH, most reachable first: the tailnet name
  works from anywhere on the tailnet, `<hostname>.local` only on the same LAN. Whether a
  name resolves from the client's machine only the client can find out; with no SSH
  server listening here none can work, so none are named. One that listens on the
  machine's tailnet address alone, or Tailscale's own, is reached by the tailnet name only.
  """

  @ssh_port 22
  @budget_ms 1_000

  @doc "The names, or none when finding them takes longer than a client should wait."
  @spec targets() :: [map]
  def targets do
    budget = Application.get_env(:hal_c2, :remote_open_budget_ms, @budget_ms)
    task = Task.async(&resolve/0)

    case Task.yield(task, budget) || Task.shutdown(task, :brutal_kill) do
      {:ok, targets} -> targets
      _ -> []
    end
  end

  defp resolve do
    # sshd can be bound to one address family only.
    local? = listening?(["127.0.0.1", "::1"])
    status = HalC2.TailscaleServe.status()

    cond do
      local? -> tailnet(status) ++ mdns()
      tailnet_ssh?(status) -> tailnet(status)
      true -> []
    end
  end

  # A daemon that was taken down still tells the machine's name and addresses.
  defp tailnet_ssh?(status) do
    case status do
      {:ok, %{"BackendState" => state}} when state != "Running" -> false
      {:ok, %{"Self" => %{"TailscaleIPs" => [_ | _] = ips}}} -> listening?(ips) or ssh?()
      {:ok, _} -> ssh?()
      _ -> false
    end
  end

  defp ssh?, do: HalC2.TailscaleServe.ssh?()

  defp listening?(addresses) do
    port = Application.get_env(:hal_c2, :remote_open_ssh_port, @ssh_port)

    Enum.any?(addresses, fn address ->
      case :inet.parse_strict_address(to_charlist(address)) do
        {:ok, ip} -> answers?(ip, port)
        _ -> false
      end
    end)
  end

  defp answers?(address, port) do
    case :gen_tcp.connect(address, port, [], 200) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      _ ->
        false
    end
  end

  # Tailscale absent or down is the common case.
  defp tailnet(status) do
    case HalC2.TailscaleServe.magic_dns_name(status) do
      {:ok, name} -> [%{"kind" => "tailscale", "host" => name}]
      {:error, _} -> []
    end
  end

  # The hostname may already be a full name (macOS's often is `Name.local`).
  defp mdns do
    {:ok, hostname} = :inet.gethostname()

    case hostname |> List.to_string() |> String.split(".") |> hd() |> String.trim() do
      "" -> []
      short -> [%{"kind" => "mdns", "host" => short <> ".local"}]
    end
  end
end
