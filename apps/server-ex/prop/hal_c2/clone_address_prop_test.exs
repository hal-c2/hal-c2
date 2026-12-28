defmodule HalC2.CloneAddressPropTest do
  @moduledoc """
  Switching an address between SSH and HTTPS (`HalC2.SourceControl.CloneAddress`) never
  names another repository: `HalC2.RepositoryKey` has one key for both addresses, and
  switching back gives the first address again. An address is HTTPS, as a browser writes
  its path, or the SSH one made from it; Azure DevOps' differ in more than the protocol.
  Pure, so a plain `forall`.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.RepositoryKey
  alias HalC2.SourceControl.CloneAddress

  property "a switched address names the same repository, and switches back",
    numtests: HalC2.Prop.numtests(1_000),
    max_size: 20 do
    forall https <- address() do
      with {:ok, ssh} <- CloneAddress.over(https, "ssh"),
           {:ok, back} <- CloneAddress.over(ssh, "https") do
        (back == https and RepositoryKey.of(ssh) == RepositoryKey.of(https) and
           CloneAddress.over(ssh, "ssh") == {:ok, ssh})
        |> when_fail(IO.inspect({https, ssh, back}, label: "addresses"))
        |> collect(ssh |> String.split(["@", ":"]) |> hd())
      else
        refused ->
          IO.inspect({https, refused}, label: "refused")
          false
      end
    end
  end

  property "a path in ssh's own form names the same repository over HTTPS",
    numtests: HalC2.Prop.numtests(500),
    max_size: 20 do
    forall {host, names} <- {host(), [name(), name()]} do
      ssh = "git@#{host}:#{Enum.join(names, "/")}"
      {:ok, https} = CloneAddress.over(ssh, "https")

      (RepositoryKey.of(ssh) == RepositoryKey.of(https))
      |> when_fail(IO.inspect({ssh, https}, label: "addresses"))
    end
  end

  defp address do
    let {host, one, two, rest} <- {host(), name(), name(), oneof([[], [name()]])} do
      [one, two | rest] = Enum.map([one, two | rest], &escape/1)

      oneof([
        "https://#{host}/#{Enum.join([one, two | rest], "/")}.git",
        "https://dev.azure.com/acme/#{one}/_git/#{two}",
        "https://acme.visualstudio.com/#{one}/_git/#{two}"
      ])
    end
  end

  defp host, do: oneof(["github.com", "git.example.org", "gitserver", "[2001:db8::1]"])

  # A leading `~` or `:` means something else to ssh, and whitespace around is trimmed.
  defp name do
    let {first, middle, last} <- {edge(), list(character()), edge()},
        do: Enum.join([first | middle] ++ [last])
  end

  defp edge, do: oneof(~w(a B 1 - _ é))

  defp character,
    do:
      frequency([
        {4, edge()},
        {2, oneof(["%", "%20", "?", "#", " ", ":", "@", "+", "&", "~", ".", "[", "語"])}
      ])

  defp escape(name),
    do: URI.encode(name, &(URI.char_unreserved?(&1) or &1 in ~c"!$&'()*+,;=:@"))
end
