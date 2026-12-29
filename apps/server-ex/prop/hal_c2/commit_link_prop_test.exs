defmodule HalC2.CommitLinkPropTest do
  @moduledoc """
  What comes out of a web address (`HalC2.SourceControl.CommitLink.find/2`) is safe to give
  git and to act on, whatever the address: the hash is hexadecimal and stands in the address,
  and the remote is one the checkout has, of the repository the address names. An address a host
  writes for a commit of a remote's repository is always found, and with that remote gone it
  is not. Pure, so plain `forall`s.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.RepositoryKey
  alias HalC2.SourceControl.CommitLink

  property "only a hash and a remote of the checkout come out of an address",
    numtests: HalC2.Prop.numtests(1_000) do
    forall {url, remotes} <- asked() do
      link = CommitLink.find(url, remotes)

      (link == nil or
         (link.sha =~ ~r/\A[0-9a-f]{7,64}\z/ and
            String.contains?(String.downcase(url), link.sha) and
            Enum.any?(remotes, fn {name, remote} ->
              name == link.remote and RepositoryKey.of(remote) == link.repository
            end) and names?(url, link.repository) and
            (link.pull_request == nil or link.pull_request in 1..999_999_999)))
      |> when_fail(IO.inspect({url, remotes, link}, label: "link"))
      |> collect(link != nil)
    end
  end

  property "a commit's address is found by its remote alone",
    numtests: HalC2.Prop.numtests(500) do
    forall {{host, owner, name}, sha, others} <- {repository(), sha(), remotes()} do
      forall {remote, {path, number}} <-
               {remote(host, owner, name), oneof(routes(host, sha))} do
        url = "https://#{host}/#{owner}/#{name}/#{path}"
        mine = RepositoryKey.of(remote)
        others = for {n, r} <- others, RepositoryKey.of(r) != mine, do: {n, r}

        found = CommitLink.find(url, others ++ [{"mine", remote}])

        (found == %{
           sha: String.downcase(sha),
           remote: "mine",
           repository: mine,
           pull_request: number
         } and CommitLink.find(url, others) == nil)
        |> when_fail(IO.inspect({url, remote, others, found}, label: "link"))
      end
    end
  end

  # The names generated need no escapes, so a repository stands in its address as it is.
  defp names?(url, repository) do
    [host, path] = String.split(repository, "/", parts: 2)
    url = url |> String.downcase() |> String.replace(~r"/+", "/")
    String.contains?(url, host) and String.contains?(url, "/#{path}/")
  end

  @hosts ~w(github.com gitlab.com git.cafe codeberg.org bitbucket.org git.corp.test)

  # Names that read as a part of a route are the ones a pattern would take apart wrongly.
  defp repository,
    do: {oneof(@hosts), oneof(~w(acme commit pull)), oneof(~w(shop commit commits pull -x))}

  defp remote(host, owner, name) do
    oneof([
      "https://#{host}/#{owner}/#{name}.git",
      "https://me@#{host}/#{owner}/#{name}",
      "git@#{host}:#{owner}/#{name}.git",
      "ssh://git@#{host}:2222/#{owner}/#{name}"
    ])
  end

  defp remotes do
    let count <- integer(0, 3) do
      for n <- 1..count//1 do
        let {host, owner, name} <- repository() do
          let(remote <- remote(host, owner, name), do: {"remote#{n}", remote})
        end
      end
    end
  end

  defp sha do
    let length <- oneof([7, 12, 40, 64]) do
      let digits <- vector(length, oneof(String.graphemes("0123456789abcdefABCDEF"))),
          do: Enum.join(digits)
    end
  end

  defp routes("gitlab.com", sha),
    do: [{"-/commit/#{sha}", nil}, {"-/merge_requests/7/diffs?commit_id=#{sha}", 7}]

  defp routes("bitbucket.org", sha),
    do: [{"commits/#{sha}", nil}, {"pull-requests/7/commits/#{sha}", 7}]

  defp routes(_host, sha),
    do: [{"commit/#{sha}", nil}, {"commit/#{sha}#L1", nil}, {"pull/7/commits/#{sha}", 7}]

  # An address, and remotes that are often its repository's too.
  defp asked do
    let {host, owner, name} = repository <- repository() do
      let {url, mine, others} <- {address(repository), remote(host, owner, name), remotes()} do
        {url, oneof([others, others ++ [{"mine", mine}]])}
      end
    end
  end

  # Pieces of an address in any order, so most are nearly one.
  defp address({host, owner, name}) do
    let sha <- sha() do
      known = for {path, _} <- routes(host, sha), do: "https://#{host}/#{owner}/#{name}/#{path}"

      frequency([
        {2, oneof(known)},
        {3,
         let(
           {url, piece, at} <- {oneof(known), piece(sha), integer(0, 120)},
           do: String.slice(url, 0, at) <> piece <> String.slice(url, at..-1//1)
         )},
        {2, let(pieces <- list(piece(sha)), do: "https://" <> host <> Enum.join(pieces))},
        {1, utf8()}
      ])
    end
  end

  defp piece(sha) do
    oneof(
      ["/", "//", "@", "?", "#", "\\", "\n", " ", "%2F", "%0a", "..", "-", "--output=x", ":80"] ++
        ["/commit/", "/commits/", "/-/", "/pull/0/", "/pull/9/", "commit_id=", "é", <<0>>] ++
        ["acme", "shop", sha, sha <> "g"]
    )
  end
end
