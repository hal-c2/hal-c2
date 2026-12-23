defmodule HalC2.RepositoryKey do
  @moduledoc """
  One name for a repository, however its address is written: `host/owner/.../name`,
  lowercase, the same for every clone of it (`HalC2.Projects.repository_identity/1`).

  An address is a `ssh`, `http(s)` or `git` URL, or ssh's own `[user@]host:path`. Its
  user, port, query and fragment are not part of the name, nor is one `.git` at the end
  (`my.git.git` is the repository `my.git`), except on Azure DevOps, whose addresses
  carry no suffix of their own.

  A path is compared by what its percent escapes stand for, and kept escaped one way
  (`path/1`), as a browser writes it, so a key still equals a lowercase pull request
  address, and an escaped `/` never reads as one that separates.
  """

  @doc "`address` as `host/owner/repo`; one without a host and two path segments only trimmed."
  @spec of(String.t()) :: String.t()
  def of(address) do
    case parse(address, &segment/1) do
      {host, path} -> host <> "/" <> path
      nil -> address |> without_suffixes() |> String.downcase()
    end
  end

  @doc "The host and the path of `address`, the path as it is written there, or nil."
  @spec parts(String.t()) :: {String.t(), String.t()} | nil
  def parts(address), do: parse(address, & &1)

  @doc "A repository path in the one spelling keys use: lowercase, escaped only where it must be."
  @spec path(String.t()) :: String.t()
  def path(path), do: path |> String.split("/") |> Enum.map_join("/", &segment/1)

  defp parse(address, spell) do
    with {host, path} <- split(String.trim(address)),
         [_, _ | _] = segments <- String.split(path, "/", trim: true) do
      {host, segments} = azure(host(host), Enum.map(segments, spell))

      # Spelled again, as `...git` without its suffix is a dot segment.
      segments =
        if "_git" in segments,
          do: segments,
          else: List.update_at(segments, -1, &spell.(String.replace(&1, ~r/(?<=.)\.git\z/i, "")))

      {host, Enum.join(segments, "/")}
    else
      _ -> nil
    end
  end

  defp split(address) do
    forms = [
      ~r"\A(?:ssh|https?|git)://(?:[^/?#]*@)?(\[[^\]/]*\]|[^/?#:]+)(?::\d*)?(/[^?#]*)"i,
      # ssh's form with an IPv6 address, or a host and port, in brackets.
      ~r"\A(?:[^/@:\s]+@)?(\[[^\]/]+\]):(.+)\z",
      # ssh's form. Not a Windows drive (one letter), a URL of another scheme, nor a
      # remote helper (`helper::address`).
      ~r"\A(?:[^/@:\s]+@)?([^/@:\\\s]{2,}):(?!:|//)(.+)\z"
    ]

    Enum.find_value(forms, fn form ->
      with [_, host, path] <- Regex.run(form, address), do: {host, path}
    end)
  end

  # An IPv6 address loses its brackets and is written the short way.
  defp host("[" <> rest) do
    inner = rest |> String.trim_trailing("]") |> String.replace(~r/\A.*@/, "")

    case :inet.parse_ipv6strict_address(String.to_charlist(inner)) do
      {:ok, ip} -> ip |> :inet.ntoa() |> to_string()
      _ -> inner |> String.replace(~r/:\d+\z/, "") |> String.downcase()
    end
  end

  defp host(host), do: String.downcase(host)

  # Azure DevOps names one repository differently over ssh.
  defp azure(host, [v3, org, project, repo] = segments) when v3 in ["v3", "V3"] do
    case host do
      "ssh.dev.azure.com" ->
        {"dev.azure.com", [org, project, "_git", repo]}

      "vs-ssh.visualstudio.com" ->
        {"#{String.downcase(org)}.visualstudio.com", [project, "_git", repo]}

      _ ->
        {host, segments}
    end
  end

  defp azure(host, segments), do: {host, segments}

  defp segment(text), do: text |> unescape() |> String.downcase() |> escape() |> String.downcase()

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
