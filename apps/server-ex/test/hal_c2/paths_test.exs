defmodule HalC2.PathsTest do
  use ExUnit.Case, async: true

  alias HalC2.Paths

  @moduletag :tmp_dir

  describe "create_private!/1" do
    # Two writers could both find a log missing; the second used to truncate what the
    # first had appended.
    test "creates a file owner-only, and leaves one already there as it is", %{tmp_dir: dir} do
      path = Path.join(dir, "events.log")

      assert :ok = Paths.create_private!(path)
      assert File.read!(path) == ""
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600

      File.write!(path, "a line\n", [:append])
      File.chmod!(path, 0o640)

      assert :ok = Paths.create_private!(path)
      assert File.read!(path) == "a line\n"
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o640
    end
  end

  describe "write_replace/3" do
    test "replaces the file whole, with its mode, and leaves nothing beside it", %{tmp_dir: dir} do
      path = Path.join(dir, "state.json")
      File.write!(path, "old")

      assert :ok = Paths.write_replace(path, "new", 0o600)
      assert File.read!(path) == "new"
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
      assert File.ls!(dir) == ["state.json"]
    end

    # Another writer's file at the name this one picked is not this call's to remove.
    test "a temporary name already taken is passed over and left alone", %{tmp_dir: dir} do
      path = Path.join(dir, "state.json")
      taken = path <> ".taken.tmp"
      File.write!(taken, "another writer's")

      assert {:error, :eexist} = Paths.write_replace(path, "new", 0o600, [taken])
      assert File.read!(taken) == "another writer's"
      refute File.exists?(path)

      assert :ok = Paths.write_replace(path, "new", 0o600, [taken, path <> ".mine.tmp"])
      assert File.read!(taken) == "another writer's"
      assert File.read!(path) == "new"
      assert Enum.sort(File.ls!(dir)) == ["state.json", "state.json.taken.tmp"]
    end

    test "a file it wrote but could not rename into place is removed", %{tmp_dir: dir} do
      # A directory with something in it cannot be renamed over.
      path = Path.join(dir, "busy")
      File.mkdir_p!(Path.join(path, "inside"))

      assert {:error, _} = Paths.write_replace(path, "new", 0o600, [path <> ".mine.tmp"])
      assert File.ls!(dir) == ["busy"]
    end
  end

  describe "read_regular/3" do
    @describetag :tmp_dir

    test "a file is read up to the limit, and not past it", %{tmp_dir: dir} do
      path = Path.join(dir, "file")
      for text <- ["", "1234"], do: assert(read(path, text) == {:ok, text})
      assert read(path, "12345") == {:error, :too_big}
      assert Paths.read_regular(Path.join(dir, "none"), 4) == {:error, :enoent}
    end

    # What a link in a repository may lead to. The size a file of /proc claims is 0.
    test "what is no file, or claims another size than it has, is refused", %{tmp_dir: dir} do
      link = Path.join(dir, "link")
      pipe = Path.join(dir, "pipe")
      {_, 0} = System.cmd("mkfifo", [pipe])

      for {target, why} <- [
            {"/dev/zero", :not_regular},
            {pipe, :not_regular},
            {dir, :not_regular}
          ] do
        File.ln_s!(target, link)
        assert Paths.read_regular(link, 4) == {:error, why}
        File.rm!(link)
      end

      if File.exists?("/proc/version"),
        do: assert(Paths.read_regular("/proc/version", 4) == {:error, :too_big})

      File.ln_s!(Path.join(dir, "file"), link)
      read(Path.join(dir, "file"), "1234")
      assert Paths.read_regular(link, 4) == {:ok, "1234"}
      assert Paths.read_regular(link, 4, File.lstat(link)) == {:error, :not_regular}
    end

    defp read(path, text) do
      File.write!(path, text)
      Paths.read_regular(path, 4)
    end
  end

  describe "remove_tree/1" do
    # `File.rm_rf/1` stops at a folder its owner may not list or write.
    test "removes folders closed to their owner, and nothing a link in one leads to",
         %{tmp_dir: dir} do
      kept = Path.join(dir, "kept")
      File.write!(kept, "kept")
      File.chmod!(kept, 0o400)
      tree = Path.join(dir, "tree")
      hidden = Path.join(tree, "read-only/hidden")
      File.mkdir_p!(hidden)
      File.write!(Path.join(hidden, "file"), "x")
      File.ln_s!(kept, Path.join(hidden, "link"))
      File.chmod!(hidden, 0o000)
      File.chmod!(Path.dirname(hidden), 0o500)

      assert Paths.remove_tree(tree) == :ok
      assert File.ls!(dir) == ["kept"]
      assert Bitwise.band(File.stat!(kept).mode, 0o777) == 0o400
      assert Paths.remove_tree(tree) == :ok
    end
  end

  describe "ensure!/1" do
    test "a directory left readable by everyone is tightened to its owner", %{tmp_dir: dir} do
      File.chmod!(dir, 0o755)
      dirs = Map.new(~w(config data state cache)a, &{&1, Path.join(dir, Atom.to_string(&1))})

      for path <- Map.values(dirs) do
        File.mkdir_p!(path)
        File.chmod!(path, 0o755)
      end

      Paths.ensure!(dirs)

      for path <- Map.values(dirs) ++ [Path.join(dirs.data, "secrets")] do
        assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o700
      end

      # The parent the directories share is not the MC's to tighten.
      assert Bitwise.band(File.stat!(dir).mode, 0o077) != 0
    end
  end

  describe "canonical/2 and real/1" do
    # `hop/..` is the parent of where `hop` leads, as the system reads it, not `.`.
    test "resolve a link before the `..` after it", %{tmp_dir: tmp} do
      dir = Paths.canonical(tmp)
      File.mkdir_p!(Path.join([dir, "dotfiles", "subdir"]))
      target = Path.join([dir, "dotfiles", "actual.json"])
      File.write!(target, "{}")
      File.ln_s!("dotfiles/subdir", Path.join(dir, "hop"))
      File.ln_s!("hop/../actual.json", Path.join(dir, "settings.json"))

      assert Paths.canonical(Path.join(dir, "settings.json")) == target
      assert Paths.canonical(Path.join(dir, "hop/../actual.json")) == target
      assert Paths.real(Path.join(dir, "settings.json")) == {:ok, target}
      # A part that does not exist is kept as written, and a `..` that leads back from it
      # into folders that exist still follows the links in them.
      assert Paths.canonical(Path.join(dir, "gone/../dotfiles/x")) ==
               Path.join([dir, "dotfiles", "x"])

      assert Paths.canonical(Path.join(dir, "gone/../hop/x")) ==
               Path.join([dir, "dotfiles", "subdir", "x"])

      # As does a `..` after one of them.
      assert Paths.canonical(Path.join(dir, "gone/../hop/..")) == Path.join(dir, "dotfiles")

      assert Paths.canonical(Path.join(dir, "gone/deep/../../hop/../new/x")) ==
               Path.join([dir, "dotfiles", "new", "x"])
    end
  end

  describe "on_disk/2" do
    @mac {:unix, :darwin}

    test "spells a path as macOS's disk lists it", %{tmp_dir: tmp} do
      dir = Paths.canonical(tmp)
      File.mkdir_p!(Path.join([dir, "Code", "eevee", "src"]))

      assert Paths.on_disk(Path.join(dir, "code/EEVEE/src"), @mac) ==
               Path.join(dir, "Code/eevee/src")

      # A system whose disks tell case apart has no such folder.
      assert Paths.on_disk(Path.join(dir, "code/EEVEE"), {:unix, :linux}) ==
               Path.join(dir, "code/EEVEE")
    end

    test "keeps what is there as written, and what no one folder answers to", %{tmp_dir: tmp} do
      dir = Paths.canonical(tmp)
      for name <- ~w(shop Shop), do: File.mkdir_p!(Path.join(dir, name))

      assert Paths.on_disk(Path.join(dir, "Shop"), @mac) == Path.join(dir, "Shop")
      assert Paths.on_disk(Path.join(dir, "SHOP"), @mac) == Path.join(dir, "SHOP")
      assert Paths.on_disk(Path.join(dir, "gone/x"), @mac) == Path.join(dir, "gone/x")
      assert Paths.on_disk("/", @mac) == "/"
    end
  end

  describe "home_flags/1 and home_args/1" do
    # `--home-dir` is a root as HAL_C2_MC_HOME is, `--base-dir` one as HAL_C2_HOME is.
    test "read either flag, in either form, and give back the rest", %{tmp_dir: dir} do
      assert Paths.home_flags(["install", "--home-dir", dir]) == {:ok, {:mc, dir}, ["install"]}
      assert Paths.home_flags(["--base-dir=" <> dir]) == {:ok, {:root, dir}, []}
      assert Paths.home_flags(["status"]) == {:ok, nil, ["status"]}

      for home <- [{:mc, dir}, {:root, dir}] do
        assert {:ok, ^home, []} = Paths.home_flags(Paths.home_args(home))
      end

      assert Paths.home_args(nil) == []
      assert Paths.home_args(:dev) == []
    end

    test "resolve a relative directory from the current one" do
      assert {:ok, {:mc, dir}, []} = Paths.home_flags(["--home-dir", "scratch/mc"])
      assert dir == Path.join(File.cwd!(), "scratch/mc")

      last = Path.join(File.cwd!(), "last")

      assert {:ok, {:mc, ^last}, []} =
               Paths.home_flags(["--home-dir", "first", "--home-dir", "last"])
    end

    test "refuse both flags, a missing directory, an old home and an unknown flag",
         %{tmp_dir: dir} do
      assert {:error, "Give --home-dir or --base-dir, not both."} =
               Paths.home_flags(["--home-dir", dir, "--base-dir", dir])

      # A repeated flag keeps its last directory, as the release wrapper reads it, so
      # three flags are still the two kinds.
      assert {:error, "Give --home-dir or --base-dir, not both."} =
               Paths.home_flags(["--home-dir", dir, "--base-dir", dir, "--home-dir", dir])

      assert {:error, "--home-dir needs a directory."} = Paths.home_flags(["--home-dir"])
      assert {:error, "--base-dir needs a directory."} = Paths.home_flags(["--base-dir", " "])

      old = Path.join(Paths.user_home(), ".t3")
      assert {:error, "--base-dir " <> rest} = Paths.home_flags(["--base-dir", old])
      assert rest =~ "old home"

      assert {:error, "Unknown argument --home."} = Paths.home_flags(["--home", dir])
    end

    # The release's wrapper reads the flags before the MC does; the two must agree on
    # the home, or refuse together.
    test "agree with the release's wrapper", %{tmp_dir: dir} do
      script = Path.expand("rel/overlays/bin/hal-c2-data-dir")
      home = Paths.user_home()

      cases = [
        ["--home-dir", "/"],
        ["--base-dir", "/"],
        ["--home-dir", dir <> "/"],
        ["--home-dir", dir <> "/a home "],
        ["--base-dir", dir <> "//a/./b/../c"],
        ["--home-dir", "--base-dir", dir],
        ["--home-dir", Path.join(home, "x/../.t3")],
        ["--home-dir", Path.join(home, ".t3/../mc")],
        ["--home-dir", dir, "--base-dir", dir]
      ]

      for args <- cases do
        {out, status} =
          System.cmd(
            "sh",
            [
              "-c",
              ~S|. "$0"; printf '%s\n%s' "${HAL_C2_MC_HOME-}" "${HAL_C2_HOME-}"|,
              script | args
            ],
            env: [{"HAL_C2_MC_HOME", nil}, {"HAL_C2_HOME", nil}],
            stderr_to_stdout: true
          )

        case Paths.home_flags(args) do
          {:ok, {:mc, root}, []} -> assert {out, status} == {root <> "\n", 0}, inspect(args)
          {:ok, {:root, root}, []} -> assert {out, status} == {"\n" <> root, 0}, inspect(args)
          {:error, message} -> assert {out, status} == {message <> "\n", 64}, inspect(args)
        end
      end
    end
  end
end
