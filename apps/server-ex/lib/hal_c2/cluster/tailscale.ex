defmodule HalC2.Cluster.Tailscale do
  @moduledoc """
  Discovery strategy: the online peers on this machine's tailnet, from the local
  daemon's `tailscale status --json` (no API key). Machines without a HAL-C2 MC refuse
  the connection and ones outside the cluster fail the handshake, so every peer is
  worth a try. A daemon that does not answer in time (`HalC2.TailscaleServe.status/0`)
  lists none and is logged; one that is absent or down lists none quietly.
  """

  @behaviour HalC2.Cluster.Discovery

  require Logger

  @impl true
  def addresses do
    case HalC2.TailscaleServe.status() do
      {:ok, status} ->
        peers(status)

      {:error, :timed_out} ->
        Logger.warning("The Tailscale check timed out: `tailscale status` did not answer in time")
        []

      {:error, :too_large} ->
        Logger.warning("The output of `tailscale status` was too large to read")
        []

      :error ->
        []
    end
  end

  @doc "The IPv4 address of each online peer in a `tailscale status --json` document."
  @spec peers(map) :: [String.t()]
  def peers(%{"Peer" => peers}) when is_map(peers) do
    for {_key, %{"Online" => true, "TailscaleIPs" => ips}} <- peers,
        ip = Enum.find(ips, &String.contains?(&1, ".")),
        ip != nil,
        do: ip
  end

  def peers(_status), do: []
end
