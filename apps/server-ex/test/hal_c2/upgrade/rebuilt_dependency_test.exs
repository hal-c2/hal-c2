defmodule HalC2.Upgrade.RebuiltDependencyTest do
  @moduledoc """
  A dependency the new version has at the version the MC runs, but built again
  (against another version of a library it compiled in, as Mint's `HPAX` defaults
  were, hal-c2#2258): the update installs it beside the one there, as
  `<vsn>+<build>`, and loads its code in place. The release before keeps its own
  directory, so a rollback boots the code it ran.
  """

  use ExUnit.Case, async: false

  alias HalC2.Test.Mc
  alias HalC2.Upgrade

  @moduletag :tmp_dir

  @dep :hal_c2_rebuilt_dep
  @mod :hal_c2_rebuilt_dep_probe

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    from = "0.0.#{System.unique_integer([:positive])}"
    :persistent_term.put({Upgrade, :version}, from)
    root = Mc.release(%{home: dir})

    # The running release has the dependency at 1.0.0, as first built, and runs it.
    HalC2.Test.Release.lib(root, @dep, "1.0.0", [{@mod, probe(1)}])
    HalC2.Test.Release.write(root, from, [], manifest(from), [], [{@dep, "1.0.0"}])
    {:module, @mod} = :code.load_binary(@mod, String.to_charlist(beam(root, "1.0.0")), probe(1))

    on_exit(fn ->
      :code.purge(@mod)
      :code.delete(@mod)
      :code.purge(@mod)
    end)

    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.Upgrade)
    :ok = HalC2.Upgrade.await_pruned()
    %{dir: dir, root: root, from: from, target: from <> "-1"}
  end

  test "a dependency rebuilt at its version goes in beside the old one and runs in place",
       %{dir: dir, root: root, from: from, target: target} do
    update(dir, target, probe(2))

    assert %{"status" => "committed"} = Upgrade.outcome()
    assert Upgrade.version() == target
    assert apply(@mod, :build, []) == 2

    # The new release names the rebuilt build, by its own version and directory.
    assert {@dep, ~c"1.0.0+" ++ build} = dep(root, target)
    tagged = "1.0.0+#{build}"
    assert md5(String.to_charlist(beam(root, tagged))) == md5(probe(2))

    assert {:ok, [{:application, @dep, properties}]} =
             :file.consult(String.to_charlist(app_file(root, tagged)))

    assert properties[:vsn] == String.to_charlist(tagged)
    assert script(root, target) =~ "/#{@dep}-#{tagged}/ebin"
    refute script(root, target) =~ "/#{@dep}-1.0.0/ebin"

    # The release before boots what it ran: its directory and boot script are as they were.
    assert dep(root, from) == {@dep, ~c"1.0.0"}
    assert md5(String.to_charlist(beam(root, "1.0.0"))) == md5(probe(1))
    assert script(root, from) =~ "/#{@dep}-1.0.0/ebin"
  end

  test "a dependency built the same is not installed again", %{
    dir: dir,
    root: root,
    target: target
  } do
    update(dir, target, probe(1))

    assert %{"status" => "committed"} = Upgrade.outcome()
    assert dep(root, target) == {@dep, ~c"1.0.0"}
    assert Path.wildcard(Path.join([root, "lib", "#{@dep}-1.0.0+*"])) == []
  end

  defp update(dir, target, build) do
    archive =
      Mc.bundle(
        %{home: dir},
        target,
        Map.put(manifest(target), "libs", %{@dep => {"1.0.0", [{@mod, build}]}})
      )

    :ok = Upgrade.Source.put(target, Upgrade.platform(), archive)

    assert {:ok, _} = Upgrade.update(%{"targetVersion" => target, "allowDowngrade" => true})
  end

  defp manifest(version) do
    manifest = Mc.manifest(version)

    manifest
    |> put_in(["applications", "#{@dep}"], "1.0.0")
    |> put_in(["dependencies", "#{@dep}"], "1.0.0")
  end

  # `build() -> n.`
  defp probe(n) do
    forms = [
      {:attribute, 1, :module, @mod},
      {:attribute, 1, :export, [build: 0]},
      {:function, 1, :build, 0, [{:clause, 1, [], [], [{:integer, 1, n}]}]}
    ]

    {:ok, @mod, beam} = :compile.forms(forms, [:binary])
    beam
  end

  defp beam(root, vsn), do: Path.join([root, "lib", "#{@dep}-#{vsn}", "ebin", "#{@mod}.beam"])
  defp app_file(root, vsn), do: Path.join([root, "lib", "#{@dep}-#{vsn}", "ebin", "#{@dep}.app"])

  # Of a beam, or of the beam file at a path.
  defp md5(beam) do
    {:ok, {@mod, md5}} = :beam_lib.md5(beam)
    md5
  end

  defp dep(root, vsn) do
    rel = HalC2.Upgrade.Release.rel_file(Path.join(root, "releases"), vsn)
    {:ok, [{:release, _, _, apps}]} = :file.consult(String.to_charlist(rel))
    List.keyfind(apps, @dep, 0)
  end

  defp script(root, vsn), do: File.read!(Path.join([root, "releases", vsn, "start.script"]))
end
