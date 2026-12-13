defmodule HalC2.ProjectRepositoryPropTest do
  @moduledoc """
  The repository a checkout is grouped under (`HalC2.Projects.repository_identity/1`),
  whatever remotes it has: the `upstream` remote, else `origin`, else the first by
  name, never one that is a folder; the grouping key ignores the capitals the remote
  writes while the repository's name and owner keep them. Pure over a scratch repo, so
  a plain `forall`.
  """

  use ExUnit.Case, async: false
  use PropCheck

  @names ~w(origin upstream alpha zeta fork)
  @folders [
    "/srv/git/shop",
    "../shared",
    ".",
    "~/git/shop",
    "file:///srv/git/shop",
    "C:\\git\\shop"
  ]

  property "the chosen remote is upstream, else origin, else the first by name, never a folder",
    numtests: HalC2.Prop.numtests(100),
    max_size: 12 do
    forall remotes <- remotes() do
      home = HalC2.Prop.scratch_home("project_repository")
      root = Path.join(home, "checkout")
      File.mkdir_p!(root)
      git!(root, ~w(init -q))

      for {name, url} <- remotes, do: git!(root, ["remote", "add", name, url])

      hosted = for {name, "https://" <> _ = url} <- remotes, do: {name, url}
      expected = Enum.find(["upstream", "origin"], &List.keymember?(hosted, &1, 0))
      expected = expected || hosted |> Enum.map(&elem(&1, 0)) |> Enum.sort() |> List.first()

      identity = HalC2.Projects.repository_identity(root)

      if expected do
        {_, url} = List.keyfind(hosted, expected, 0)

        [owner, name] =
          url |> String.split("/") |> Enum.take(-2) |> Enum.map(&String.replace(&1, ".git", ""))

        identity["locator"]["remoteName"] == expected and
          identity["canonicalKey"] == String.downcase("github.com/#{owner}/#{name}") and
          {identity["owner"], identity["name"]} == {owner, name}
      else
        identity == nil
      end
    end
  end

  defp git!(cwd, args) do
    {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
  end

  defp remotes do
    let names <- resize(5, list(oneof(@names))) do
      let urls <- vector(length(Enum.uniq(names)), url()) do
        Enum.zip(Enum.uniq(names), urls)
      end
    end
  end

  defp url do
    oneof([
      let({owner, repo} <- {part(), part()}, do: "https://github.com/#{owner}/#{repo}.git"),
      oneof(@folders)
    ])
  end

  defp part, do: oneof(~w(acme Acme shop Shop Zed))
end
