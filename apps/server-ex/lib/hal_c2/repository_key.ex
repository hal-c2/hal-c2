defmodule HalC2.RepositoryKey do
  @moduledoc """
  One name for a repository, however its address is written: `host/owner/.../name`,
  lowercase, the same for every clone of it (`HalC2.Projects.repository_identity/1`).

  An address is a `ssh`, `http(s)` or `git` URL, or ssh's own `[user@]host:path`. Its
  user, port, query and fragment are not part of the name, nor is one `.git` at the end
  (`my.git.git` is the repository `my.git`), except right under Azure DevOps' `_git`,
  whose addresses carry no suffix of their own.

  A URL's path is compared by what its percent escapes stand for. Git sends the path of
  ssh's own form as it is written, so a `%` there is a character of the name, except to
  Azure DevOps, whose server decodes it. A key's path is escaped one way (`path/1`), as a
  browser writes it, so a key still equals a lowercase pull request address, and an
  escaped `/` never reads as one that separates.
  """

  # Azure DevOps' ssh hosts.
  @azure_ssh ~w(ssh.dev.azure.com vs-ssh.visualstudio.com)

  @doc "`address` as `host/owner/repo`; one without a host and two path segments only trimmed."
  @spec of(String.t()) :: String.t()
  def of(address) do
    case parse(address, &unescape/1, &spell/1) do
      {host, path} -> host <> "/" <> path
      nil -> address |> without_suffixes() |> String.downcase()
    end
  end

  @doc "The host and the path of `address`, the path as it is written there, or nil."
  @spec parts(String.t()) :: {String.t(), String.t()} | nil
  def parts(address), do: parse(address, & &1, & &1)

  @doc "A repository path in the one spelling keys use: lowercase, escaped only where it must be."
  @spec path(String.t()) :: String.t()
  def path(path), do: path |> String.split("/") |> Enum.map_join("/", &segment/1)

  @doc "`host` lowercase, without its port, and an IPv6 address without brackets, the short way."
  @spec host_name(String.t()) :: String.t()
  def host_name(host) do
    host = host |> String.trim() |> String.downcase()
    # Only an address loses its brackets: `[github.com]` is not github.com.
    ipv6(Regex.replace(~r/\A\[([^\]]*)\](:\d*)?\z/, host, "\\1")) ||
      host |> String.split(":") |> hd()
  end

  @doc "`host`, with a port or none, as an address has it: a bare IPv6 one goes in brackets."
  @spec url_host(String.t()) :: String.t()
  def url_host("[" <> _ = host), do: host
  def url_host(host), do: if(host =~ ~r/:.*:/, do: "[#{host}]", else: host)

  # `decode` reads a segment whose escapes stand for characters; `write` spells it as the
  # answer has it.
  defp parse(address, decode, write) do
    with {form, host, path} <- split(String.trim(address)),
         [_, _ | _] = segments <- String.split(path, "/", trim: true) do
      host = host(host)
      read = if form == :url or host in @azure_ssh, do: decode, else: & &1
      {host, segments} = azure(host, Enum.map(segments, read))
      {host, segments |> without_suffix() |> Enum.map_join("/", write)}
    else
      _ -> nil
    end
  end

  # The repository's name is the last segment.
  defp without_suffix(segments) do
    if segments |> Enum.at(-2) |> String.downcase() == "_git",
      do: segments,
      else: List.update_at(segments, -1, &String.replace(&1, ~r/(?<=.)\.git\z/is, ""))
  end

  defp split(address) do
    forms = [
      url: ~r"\A(?:ssh|https?|git)://(?:[^/?#]*@)?(\[[^\]/]*\]|[^/?#:]+)(?::\d*)?(/[^?#]*)"i,
      # ssh's form with an IPv6 address, or a host and port, in brackets.
      ssh: ~r"\A(?:[^/@:\s]+@)?(\[[^\]/]+\]):(.+)\z",
      # ssh's form. Not a Windows drive (one letter), a URL of another scheme, nor a
      # remote helper (`helper::address`).
      ssh: ~r"\A(?:[^/@:\s]+@)?([^/@:\\\s]{2,}):(?!:|//)(.+)\z"
    ]

    Enum.find_value(forms, fn {form, pattern} ->
      with [_, host, path] <- Regex.run(pattern, address), do: {form, host, path}
    end)
  end

  # An IPv6 address loses its brackets and is written the short way.
  defp host("[" <> rest) do
    inner = rest |> String.trim_trailing("]") |> String.replace(~r/\A.*@/, "")

    ipv6(inner) || inner |> String.replace(~r/:\d+\z/, "") |> String.downcase()
  end

  defp host(host), do: String.downcase(host)

  defp ipv6(text) do
    with {:ok, ip} <- :inet.parse_ipv6strict_address(String.to_charlist(text)),
         do: ip |> :inet.ntoa() |> to_string(),
         else: (_ -> nil)
  end

  # Azure DevOps names one repository differently over ssh.
  defp azure(host, [v3, org, project, repo] = segments) when v3 in ["v3", "V3"] do
    case host do
      "ssh.dev.azure.com" ->
        {"dev.azure.com", [org, project, "_git", repo]}

      "vs-ssh.visualstudio.com" ->
        {"#{spell(org)}.visualstudio.com", [project, "_git", repo]}

      _ ->
        {host, segments}
    end
  end

  defp azure(host, segments), do: {host, segments}

  defp segment(text), do: text |> unescape() |> spell()
  defp spell(text), do: text |> String.downcase() |> escape() |> String.downcase()

  # Unescaped once; a `%` that starts no escape stands for itself.
  defp unescape(segment),
    do:
      Regex.replace(~r/%([0-9a-f]{2})/i, segment, fn _, hex -> <<String.to_integer(hex, 16)>> end)

  # As a browser writes it in a path. A dot segment is escaped, so no key holds a `..`.
  defp escape("."), do: "%2E"
  defp escape(".."), do: "%2E%2E"

  defp escape(text),
    do: URI.encode(text, &(URI.char_unreserved?(&1) or &1 in ~c"!$&'()*+,;=:@"))

  defp without_suffixes(address) do
    address
    |> String.trim()
    |> String.replace(~r{/+$}, "")
    |> String.replace(~r/\.git$/i, "")
  end
end
