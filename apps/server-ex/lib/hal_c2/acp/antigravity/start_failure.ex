defmodule HalC2.Acp.Antigravity.StartFailure do
  @moduledoc """
  Why Google's Antigravity runtime could not run on this machine, for the causes its own
  words do not explain to a user: no IPv6, a kernel with larger memory pages than the
  runtime was built for, and a SOCKS proxy the runtime has no support for. Each is told in
  a fixed text, so nothing the runtime printed (a Google sign-in address, say) shows.
  """

  @ipv6 "Antigravity needs IPv6 loopback to start, and this machine has none. Enable IPv6 in this environment. On WSL, remove ipv6.disable=1 from .wslconfig and run wsl --shutdown."
  @page_size "Google's Antigravity runtime needs a Linux kernel with 4 KiB memory pages. 16 KiB-page Linux kernels, as on Asahi Linux or a Raspberry Pi 5, are not supported. Use a remote environment or a custom Antigravity executable."
  @socks "Antigravity's runtime is missing its SOCKS proxy dependency (python-socks), which it needs to reach Google through this machine's proxy."

  @doc """
  The text for `reason`, how a connection to the runtime ended or the error it answered a
  call with; nil when the cause is none of these.
  """
  @spec explain(term) :: String.t() | nil
  def explain(%{"ended" => true, "stderr" => said}) when is_binary(said) do
    cond do
      said =~ ~r/\b(?:AF_INET6|enforce_kernel_ipv6_support)\b/ -> @ipv6
      said =~ ~r/page-size\.cc|Compile-time page size does not match/ -> @page_size
      true -> socks(said)
    end
  end

  def explain(%{"message" => message} = error) when is_binary(message) do
    details = with %{"details" => details} when is_binary(details) <- error["data"], do: details
    socks(message) || if(is_binary(details), do: socks(details))
  end

  def explain(_reason), do: nil

  defp socks(said), do: if(said =~ "python-socks is required to use a SOCKS proxy", do: @socks)

  @doc "Whether `message` is one of these texts."
  @spec known?(term) :: boolean
  def known?(message), do: message in [@ipv6, @page_size, @socks]

  @doc "The text for a kernel whose memory pages are too large, from `page_size` in bytes."
  @spec kernel(term) :: :ok | {:error, String.t()}
  def kernel(page_size) when is_integer(page_size) and page_size > 4096, do: {:error, @page_size}
  def kernel(_page_size), do: :ok
end
