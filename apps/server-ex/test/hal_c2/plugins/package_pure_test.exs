defmodule HalC2.Plugins.PackagePureTest do
  use ExUnit.Case, async: true

  alias HalC2.Plugins.Package

  @moduletag :tmp_dir

  # A package `pure-demo` declaring `node_type`, with `pure/sum.ex` unless `pure?` is false.
  defp package(dir, node_type, opts \\ []) do
    dir = Path.join(dir, "pure-demo")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    if Keyword.get(opts, :pure?, true) do
      File.mkdir_p!(Path.join(dir, "pure"))
      File.write!(Path.join(dir, "pure/sum.ex"), "defmodule Demo.Sum do\nend\n")
    end

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => "pure-demo",
        "name" => "Pure demo",
        "version" => "1",
        "description" => "Adds numbers in a sandbox.",
        "apiVersion" => 1,
        "permissions" => [%{"id" => "threads:read", "reason" => "The test."}],
        "contributes" => %{
          "nodeTypes" => [Map.merge(%{"type" => "sum", "label" => "Sum"}, node_type)]
        }
      })
    )

    dir
  end

  test "a pure node type names its module in pure/", %{tmp_dir: dir} do
    dir = package(dir, %{"pure" => true, "module" => "Demo.Sum"})

    assert {:ok, manifest, [], _hash} = Package.read(dir)

    assert [%{"pure" => true, "module" => "Demo.Sum"}] =
             manifest.package["contributes"]["nodeTypes"]

    assert Package.pure(dir) == Path.join(dir, "pure")
  end

  test "a package without pure code has no pure directory", %{tmp_dir: dir} do
    assert Package.pure(package(dir, %{}, pure?: false)) == nil
  end

  test "a pure node type without a module, permissions or code is refused, saying why",
       %{tmp_dir: dir} do
    assert {:error, message, _} = Package.read(package(dir, %{"pure" => true}))
    assert message =~ "names no module in pure/"

    assert {:error, message, _} =
             Package.read(package(dir, %{"pure" => true, "module" => "demo"}))

    assert message =~ "must be an Elixir module name"

    assert {:error, message, _} =
             Package.read(
               package(dir, %{
                 "pure" => true,
                 "module" => "Demo.Sum",
                 "permissions" => ["threads:read"]
               })
             )

    assert message =~ "where none apply"

    assert {:error, message, _} =
             Package.read(package(dir, %{"pure" => true, "module" => "Demo.Sum"}, pure?: false))

    assert message =~ "has no pure/*.ex code"

    assert {:error, message, _} = Package.read(package(dir, %{"module" => "Demo.Sum"}))
    assert message =~ "which only a pure node type has"
  end
end
