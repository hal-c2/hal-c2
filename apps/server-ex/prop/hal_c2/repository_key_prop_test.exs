defmodule HalC2.RepositoryKeyPropTest do
  @moduledoc """
  A repository has one name however its address is written (`HalC2.RepositoryKey`), and
  no two share one. A repository is a host and its path's names, any text at all; an
  address writes it as a URL or in ssh's own form, with or without a user, a port, a
  `.git`, a closing slash, a query and a fragment, in any case, and a URL with any of its
  characters escaped, while ssh's own form has them as they are, a `%` too. A repository
  right under `_git` is Azure DevOps', whose addresses have no `.git` that is not of the
  name. Two addresses have the same key exactly when they name the same
  repository, and the key has as many parts as the repository has names, so no escaped
  `/` or `..` came to mean one.

  Hosts are compared without their port, so two servers on one host are not told apart;
  the property does not claim they are. Pure, so a plain `forall`.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.RepositoryKey

  # Each host with the ways it is written; an IPv6 one goes in brackets.
  @hosts [
    {"github.com", ["github.com", "GitHub.com"]},
    {"git.example.org", ["git.example.org", "GIT.example.org"]},
    {"gitserver", ["gitserver"]},
    {"2001:db8::1", ["[2001:db8::1]", "[2001:DB8:0:0::1]", "[2001:0db8:0:0:0:0:0:1]"]},
    {"2001:db8::2", ["[2001:db8::2]"]}
  ]
  # Never written as they are: they end a name, or the address, or start an escape.
  @escaped ["/", "?", "#", "%", "\n", <<0>>]

  property "two addresses have one key exactly when they name one repository",
    numtests: HalC2.Prop.numtests(1_000),
    max_size: 20 do
    forall {{one, first}, {other, second}} <- pair() do
      keys = {RepositoryKey.of(first), RepositoryKey.of(second)}
      {key, other_key} = keys

      (key == other_key == (named(one) == named(other)) and
         length(String.split(key, "/")) == 1 + length(elem(one, 1)) and
         not Enum.any?(String.split(key, "/"), &(&1 in ["", ".", ".."])) and
         key == String.downcase(key))
      |> when_fail(IO.inspect({one, first, other, second, keys}, label: "keys"))
      |> collect(named(one) == named(other))
    end
  end

  property "a path's spelling is settled: spelling it again changes nothing",
    numtests: HalC2.Prop.numtests(300),
    max_size: 20 do
    forall {_host, names} <- repository() do
      forall written <- written_names(names) do
        path = RepositoryKey.path(Enum.join(written, "/"))
        RepositoryKey.path(path) == path and RepositoryKey.path(String.upcase(path)) == path
      end
    end
  end

  property "an Azure DevOps repository has one key over ssh and https",
    numtests: HalC2.Prop.numtests(200),
    max_size: 12 do
    forall {project, name} <- {name(), name()} do
      forall [ssh_project, ssh_name, project, name] <-
               written_names([project, name, project, name]) do
        ssh = "git@ssh.dev.azure.com:v3/acme/#{ssh_project}/#{ssh_name}"
        https = "https://acme@dev.azure.com/Acme/#{project}/_git/#{name}"
        RepositoryKey.of(ssh) == RepositoryKey.of(https)
      end
    end
  end

  # What a repository is told apart by: hosts and names ignore case.
  defp named({{host, _}, names}), do: {host, Enum.map(names, &String.downcase/1)}

  # Two repositories, each with an address: the same one, one that differs in a single
  # name or the host, or any other.
  defp pair do
    let {host, names} = one <- repository() do
      let other <-
            frequency([
              {3, one},
              {3, let(at <- integer(0, length(names) - 1), do: renamed(one, at))},
              {1, let(host <- oneof(@hosts), do: {host, names})},
              {1, {host, names ++ [name()]}},
              {1, repository()}
            ]) do
        {{one, address(one)}, {other, address(other)}}
      end
    end
  end

  defp renamed({host, names}, at) do
    let change <- oneof([name(), "%2F", "%252f", ".git", " ", "é"]) do
      {host, List.update_at(names, at, &(&1 <> change))}
    end
  end

  defp repository,
    do: {oneof(@hosts), let({a, b, rest} <- {name(), name(), short(name())}, do: [a, b | rest])}

  defp short(type), do: oneof([[], [], [type]])

  defp name,
    do:
      oneof([oneof(["acme", "shop", "my.git", ".git", "..", ".", "v3", "_git", "a%62"]), text()])

  defp text do
    let {first, rest} <- {character(), list(character())}, do: Enum.join([first | rest])
  end

  defp character,
    do:
      frequency([
        {6, oneof(~w(a b C D 1 2 - _ .))},
        {3, oneof(["%", "/", "?", "#", " ", ":", "@", "+", "&", "~", "\\", "[", "]", "|"])},
        {1, oneof(["é", "É", "ß", "語", "\n", <<0>>])}
      ])

  @url_forms [:https, :http, :ssh, :git, :HTTPS]
  @ssh_forms [:scp, :scp_rooted, :bracketed]

  defp address({{_host, spellings}, names}) do
    let form <- oneof(if(as_is?(names), do: @url_forms ++ @ssh_forms, else: @url_forms)) do
      written = if form in @ssh_forms, do: cased_names(names), else: written_names(names)

      let {host, written, suffix, slash, port, user, tail} <-
            {oneof(spellings), written, suffix(names), oneof(["", "/"]),
             oneof(["", ":22", ":8443"]), oneof(["", "git@", "me:t0k@en@"]),
             oneof(["", "?ref=main", "#readme", "?a=b/c.git#d"])} do
        path = Enum.join(written, "/") <> suffix <> slash
        plain_user = if user == "", do: "", else: "git@"

        case form do
          :scp -> "#{plain_user}#{host}:#{path}"
          :scp_rooted -> "#{plain_user}#{host}:/#{path}"
          :bracketed when binary_part(host, 0, 1) != "[" -> "[git@#{host}:22]:#{path}"
          :bracketed -> "#{plain_user}#{host}:#{path}"
          scheme -> "#{scheme}://#{user}#{host}#{port}/#{path}#{tail}"
        end
      end
    end
  end

  # Whether ssh's own form, which escapes nothing, can write these names.
  defp as_is?([first | _] = names) do
    not String.starts_with?(first, ":") and
      Enum.all?(names, &(String.trim(&1) == &1 and not String.contains?(&1, ["/", "\n", <<0>>])))
  end

  # One `.git` at the end is not of the name, so a name that ends in it is always
  # written with another; but right under `_git` whatever is written is the name.
  defp suffix(names) do
    [name, folder | _] = names |> Enum.reverse() |> Enum.map(&String.downcase/1)

    cond do
      folder == "_git" -> ""
      String.ends_with?(name, ".git") -> oneof([".git", ".GIT"])
      true -> oneof(["", ".git"])
    end
  end

  defp cased_names(names) do
    Enum.map(names, fn name ->
      let(upper <- boolean(), do: if(upper, do: String.upcase(name, :ascii), else: name))
    end)
  end

  defp written_names(names), do: Enum.map(names, &written/1)

  defp written(name) do
    characters = String.graphemes(name)
    last = length(characters) - 1

    let ways <- vector(length(characters), oneof([:plain, :plain, :upper, :escape, :ESCAPE])) do
      characters
      |> Enum.zip(ways)
      |> Enum.with_index()
      |> Enum.map_join(fn {{character, way}, at} ->
        # Whitespace around an address, and a `:` that starts a path in ssh's form, are
        # not of the name.
        edge = character in [" ", ":"] and at in [0, last]

        cond do
          character in @escaped or edge or way == :escape -> escape(character, :lower)
          way == :ESCAPE -> escape(character, :upper)
          way == :upper and character =~ ~r/\A[a-z]\z/ -> String.upcase(character)
          true -> character
        end
      end)
    end
  end

  defp escape(character, letters),
    do: for(<<byte <- character>>, into: "", do: "%" <> Base.encode16(<<byte>>, case: letters))
end
