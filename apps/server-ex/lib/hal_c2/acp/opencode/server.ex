defmodule HalC2.Acp.OpenCode.Server do
  @moduledoc """
  The OpenCode server an instance's `serverUrl` names, which the user runs: whether it is
  on this machine, and which version it runs. Only ever asked: HAL-C2 never stops it.
  """

  @timeout_ms 5_000

  @doc """
  Whether `url` is a server on this machine, by its address alone: it was started from the
  OpenCode installed here, so an update of that leaves it on the old one.
  """
  @spec local?(term) :: boolean
  def local?(url) when is_binary(url) do
    case URI.new(String.trim(url)) do
      {:ok, %URI{scheme: scheme, host: host}} when scheme in ["http", "https"] ->
        # A name such as `127.example.com` is another machine's.
        String.downcase(host || "") == "localhost" or
          match?({:ok, {127, _, _, _}}, address(host)) or
          match?({:ok, {0, 0, 0, 0, 0, 0, 0, 1}}, address(host))

      _ ->
        false
    end
  end

  def local?(_url), do: false

  defp address(host) when is_binary(host), do: :inet.parse_strict_address(to_charlist(host))
  defp address(_host), do: :error

  @doc """
  The version the server at `url` runs, nil when it does not say: OpenCode 2 at `/api/info`,
  with its `pid`, and OpenCode 1 at `/global/health`. Each answers the other's path with a
  page of its web client, which is no version.
  """
  @spec version(String.t(), String.t() | nil) :: String.t() | nil
  def version(url, password) do
    auth = if password, do: {:basic, "opencode", password}
    base = url |> String.trim() |> String.trim_trailing("/")
    ask = &HalC2.ProviderUsageLimits.get_json(base <> &1, auth, @timeout_ms)

    case ask.("/api/info") do
      {:ok, 200, %{"version" => version, "pid" => pid}} when is_integer(pid) ->
        said(version)

      {:ok, _status, _page} ->
        with {:ok, 200, %{"healthy" => true, "version" => version}} <- ask.("/global/health"),
             do: said(version),
             else: (_ -> nil)

      {:error, _} ->
        nil
    end
  end

  defp said(version) when is_binary(version),
    do: if(match?({:ok, _}, Version.parse(version)), do: version)

  defp said(_version), do: nil
end
