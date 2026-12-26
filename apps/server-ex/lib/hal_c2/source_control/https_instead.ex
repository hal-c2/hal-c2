defmodule HalC2.SourceControl.HttpsInstead do
  @moduledoc """
  The one second try of a clone whose SSH key the host refused, over HTTPS (upstream
  #23170). Only for a repository that was looked up on its host, at the HTTPS address the
  host gave for it, and never when the user asked for SSH, by choosing it or by pasting an
  SSH address.
  """

  @doc "The address to try once SSH refuses the key of a clone of `url`, or nil."
  @spec address(map, String.t(), map | nil) :: String.t() | nil
  def address(%{"protocol" => "ssh"}, _url, _repository), do: nil

  def address(_input, url, %{"url" => "https://" <> _ = https, "sshUrl" => url})
      when url != https,
      do: https

  def address(_input, _url, _repository), do: nil

  @doc """
  Whether git's last words (`lines`) say the host refused this machine's SSH key. A host
  whose own key is unknown or has changed is not trusted, whatever it says of ours, and
  what a server says itself (`remote:`) is not ssh's word.
  """
  @spec refused_key?([String.t()]) :: boolean
  def refused_key?(lines) do
    Enum.any?(lines, &(&1 =~ ~r/^(?!remote:).*Permission denied \([^)]*publickey[^)]*\)/)) and
      not Enum.any?(
        lines,
        &(&1 =~
            ~r/host key verification failed|host identification has changed|host key for .* has changed|man-in-the-middle/i)
      )
  end

  @doc "Why neither try cloned."
  @spec both_failed(String.t(), String.t()) :: String.t()
  def both_failed(ssh, https) do
    # The HTTPS reason has to fit what a client shows (`ProjectClones`).
    "#{HalC2.ProjectClones.clamp(ssh, 400)}\nCloning over HTTPS instead also failed: #{https}"
  end
end
