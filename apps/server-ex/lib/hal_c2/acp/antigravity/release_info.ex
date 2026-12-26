defmodule HalC2.Acp.Antigravity.ReleaseInfo do
  @moduledoc """
  The version an Antigravity executable reported when it last started, and the client
  HAL-C2 names itself as to it.

  A check never starts the runtime for its version (each start unpacks a gigabyte), and a
  custom executable has no install record, so what it said at its last start stands until
  the file is replaced.
  """

  alias HalC2.ProviderCli

  @doc "The version `executable` reported, or nil: it never did, or was replaced since."
  @spec version(String.t()) :: String.t() | nil
  def version(executable) do
    with {identity, version} <- :persistent_term.get({__MODULE__, executable}, nil),
         ^identity <- ProviderCli.identity(executable),
         do: version,
         else: (_ -> nil)
  end

  @doc """
  Keeps the version `executable` answered `initialize` with, and returns the one known
  now: an answer without one leaves the version it reported before.
  """
  @spec record(String.t(), map) :: String.t() | nil
  def record(executable, init) do
    known = version(executable)

    with version when is_binary(version) and version not in ["", "unknown", known] <-
           get_in(init, ["agentInfo", "version"]),
         identity when identity != nil <- ProviderCli.identity(executable) do
      HalC2.PersistentTerm.put({__MODULE__, executable}, {identity, version})
      version
    else
      _ -> known
    end
  end

  @doc """
  The `clientInfo` for a runtime of `version`. Google's runtime knows HAL-C2 from 1.5.1
  on; an older one, or one of an unknown version, works only for clients it knows, so it
  is told "zed".
  """
  @spec client(String.t() | nil) :: map
  def client(version) do
    if at_least?(version, [1, 5, 1]),
      do: %{"name" => "hal-c2", "title" => "HAL-C2", "version" => HalC2.Upgrade.version()},
      else: %{"name" => "zed", "version" => "0.0.0"}
  end

  @doc """
  Whether `version` ("1.5.1", or a release's name such as "agy_acp_server_1.1.1") is
  `least` or newer. One that is not known is not.
  """
  @spec at_least?(String.t() | nil, [non_neg_integer]) :: boolean
  def at_least?(version, least) do
    case Regex.run(~r/(\d+)\.(\d+)\.(\d+)/, version || "", capture: :all_but_first) do
      nil -> false
      parts -> Enum.map(parts, &String.to_integer/1) >= least
    end
  end
end
