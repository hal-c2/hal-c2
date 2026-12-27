defmodule HalC2.PullRequests.LinesByKind do
  @moduledoc """
  A pull request's added and removed lines split by what the changed files are
  (`PullRequestChangeBreakdown` in `packages/contracts`), told from their paths alone.
  """

  @kinds ~w(code tests mocks generated docs)

  @generated_files ~w(bun.lock bun.lockb cargo.lock composer.lock deno.lock flake.lock gemfile.lock
                      go.sum gradle.lockfile mix.lock npm-shrinkwrap.json package-lock.json
                      packages.lock.json pipfile.lock pnpm-lock.yaml podfile.lock poetry.lock
                      pubspec.lock uv.lock yarn.lock)
  @generated_name ~r/(\.generated\.|\.gen\.|\.g\.dart$|\.pb\.go$|_pb2(_grpc)?\.py$|\.pb\.(cc|h)$|\.min\.(js|css)$|\.(js|css)\.map$)/
  @generated_dirs ~w(__generated__ _generated generated)

  @mock_name ~r/(\.snap$|\.(mocks?|fixtures?|stubs?|fakes?)\.[^.]+$|^(mocks?|fixtures?|stubs?|fakes?)([-_.A-Z]|$))/
  @mock_dirs ~w(__fixtures__ __mocks__ __snapshots__ fakes fixture fixtures mock mocks stubs testdata)

  @test_name ~r/(\.(test|spec|e2e|eval)\.[^.]+$|_(test|spec)\.[^.]+$|^test_.+\.py$|^conftest\.py$|^(vitest|jest)\.setup\.[^.]+$)/i
  # Case-sensitive: `FooTest.java` is a test class, `Latest.java` is not.
  @test_class ~r/(Tests?|Spec)\.(java|kt|kts|scala|groovy|cs|php|swift|m)$/
  @test_dirs ~w(__tests__ __test__ cypress e2e evals spec specs test tests)

  @docs_name ~r/\.(md|mdx|markdown|rst|adoc|txt)$/i
  # Plain-text files that tools read as config or input, not prose.
  @not_docs_name ~r/^(requirements.*|constraints.*|CMakeLists|robots|llms)\.txt$/i

  @doc """
  The kind of the file at `path`: `"generated"`, `"mocks"`, `"tests"`, `"docs"` or
  `"code"`, the first that fits. Lockfiles and build output are generated; fixtures,
  stubs and snapshots are mocks, wherever they are.
  """
  def kind(path) do
    {name, dirs} = path |> String.replace("\\", "/") |> String.split("/") |> List.pop_at(-1)
    dirs = Enum.map(dirs, &String.downcase/1)

    cond do
      String.downcase(name) in @generated_files or name =~ @generated_name or
          within?(dirs, @generated_dirs) ->
        "generated"

      name =~ @mock_name or within?(dirs, @mock_dirs) ->
        "mocks"

      name =~ @test_name or name =~ @test_class or within?(dirs, @test_dirs) ->
        "tests"

      name =~ @docs_name and not (name =~ @not_docs_name) ->
        "docs"

      true ->
        "code"
    end
  end

  @doc """
  The lines of `files` (`[{path, additions, deletions}]`) per kind, or nil when they do
  not add up to `total` (`{additions, deletions}`): the host left some of them out.
  """
  def split(files, total) do
    split =
      Enum.reduce(files, Map.new(@kinds, &{&1, {0, 0}}), fn {path, additions, deletions}, split ->
        Map.update!(split, kind(path), fn {a, d} -> {a + additions, d + deletions} end)
      end)

    if sum(split) == total,
      do: Map.new(split, fn {kind, {a, d}} -> {kind, %{"additions" => a, "deletions" => d}} end)
  end

  defp sum(split),
    do: Enum.reduce(split, {0, 0}, fn {_kind, {a, d}}, {added, gone} -> {added + a, gone + d} end)

  defp within?(dirs, names), do: Enum.any?(dirs, &(&1 in names))
end
