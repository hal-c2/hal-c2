defmodule HalC2.CheckpointLeftOutTest do
  @moduledoc """
  What a checkpoint leaves out (build caches and very large untracked files,
  `HalC2.Checkpoint.LeftOut`), and that a restore never touches it.
  """
  use ExUnit.Case, async: true

  alias HalC2.Checkpoint
  alias HalC2.Checkpoint.LeftOut

  @moduletag :tmp_dir
  @signature "Signature: 8a477f597d28d172789f06886806bc55\n# a cache\n"
  @over 50 * 1024 * 1024 + 1
  @ref "refs/hal-c2/test/left-out"

  setup %{tmp_dir: dir} do
    repository!(dir)
    write!(dir, "a.txt", "one\n")
    commit!(dir, "init")
    %{dir: dir}
  end

  test "an untracked folder with a CACHEDIR.TAG stays out of a capture and survives a restore",
       %{dir: dir} do
    cache!(dir, "target")
    write!(dir, "target/debug/app.o", "built\n")
    write!(dir, "new.txt", "new\n")
    assert :ok = Checkpoint.capture(dir, @ref)
    assert tree(dir, @ref) == ["a.txt", "new.txt"]

    write!(dir, "target/debug/app.o", "built again\n")
    write!(dir, "later.txt", "later\n")
    assert :ok = Checkpoint.restore(dir, @ref)
    assert read(dir, "target/debug/app.o") == "built again\n"
    assert read(dir, "target/CACHEDIR.TAG") == @signature
    refute there?(dir, "later.txt")
  end

  test "an untracked file over 50 MB stays out of a capture and survives a restore",
       %{dir: dir} do
    large!(dir, "data/model.bin")
    write!(dir, "data/small.txt", "small\n")
    assert :ok = Checkpoint.capture(dir, @ref)
    assert tree(dir, @ref) == ["a.txt", "data/small.txt"]

    write!(dir, "data/small.txt", "changed\n")
    assert :ok = Checkpoint.restore(dir, @ref)
    assert size(dir, "data/model.bin") == @over
    assert read(dir, "data/small.txt") == "small\n"
  end

  describe "a tracked file is captured and restored" do
    test "whatever its size, committed or only staged", %{dir: dir} do
      large!(dir, "committed.bin")
      commit!(dir, "large")
      large!(dir, "staged.bin")
      git!(dir, ~w(add staged.bin))
      large!(dir, "loose.bin")
      assert :ok = Checkpoint.capture(dir, @ref)
      assert tree(dir, @ref) == ["a.txt", "committed.bin", "staged.bin"]
      assert Checkpoint.left_out(dir, @ref) == [large: "loose.bin"]

      for name <- ~w(committed.bin staged.bin), do: write!(dir, name, "edited\n")
      assert :ok = Checkpoint.restore(dir, @ref)
      for name <- ~w(committed.bin staged.bin loose.bin), do: assert(size(dir, name) == @over)
    end

    test "inside a tagged folder too, whose other files stay out", %{dir: dir} do
      cache!(dir, "target")
      write!(dir, "target/keep/committed.txt", "one\n")
      git!(dir, ~w(add target/keep/committed.txt))
      git!(dir, ~w(commit -q -m keep))
      write!(dir, "target/keep/staged.txt", "one\n")
      git!(dir, ~w(add target/keep/staged.txt))
      write!(dir, "target/keep/app.o", "built\n")
      write!(dir, "target/keep/committed.txt", "two\n")

      assert :ok = Checkpoint.capture(dir, @ref)
      assert tree(dir, @ref) == ~w(a.txt target/keep/committed.txt target/keep/staged.txt)
      assert Checkpoint.left_out(dir, @ref) == [cache: "target"]

      for name <- ~w(committed.txt staged.txt app.o),
          do: write!(dir, "target/keep/" <> name, "three\n")

      assert :ok = Checkpoint.restore(dir, @ref)
      assert read(dir, "target/keep/committed.txt") == "two\n"
      assert read(dir, "target/keep/staged.txt") == "one\n"
      assert read(dir, "target/keep/app.o") == "three\n"
    end

    # The tag is the project's own file, so its folder is no build's.
    test "in a folder whose tag is tracked, new files as well", %{dir: dir} do
      cache!(dir, "fixtures")
      commit!(dir, "fixtures")
      write!(dir, "fixtures/new.txt", "new\n")
      assert :ok = Checkpoint.capture(dir, @ref)
      assert "fixtures/new.txt" in tree(dir, @ref)
      assert Checkpoint.left_out(dir, @ref) == []
    end
  end

  test "a file of exactly 50 MB is captured", %{dir: dir} do
    large!(dir, "fits.bin", @over - 1)
    assert :ok = Checkpoint.capture(dir, @ref)
    assert "fits.bin" in tree(dir, @ref)
  end

  test "only a CACHEDIR.TAG with the signature, below the workspace, makes a cache", %{dir: dir} do
    write!(dir, "notes/CACHEDIR.TAG", "Signature: something else\n")
    write!(dir, "short/CACHEDIR.TAG", "Signature:")
    File.mkdir_p!(Path.join(dir, "linked"))
    write!(dir, "elsewhere.txt", @signature)
    File.ln_s!("../elsewhere.txt", Path.join(dir, "linked/CACHEDIR.TAG"))
    write!(dir, "notes/CACHEDIR.TAG.txt", @signature)
    # The workspace is the user's work whatever is in it.
    write!(dir, "CACHEDIR.TAG", @signature)
    for folder <- ~w(notes short linked), do: write!(dir, folder <> "/x.txt", "x\n")

    assert :ok = Checkpoint.capture(dir, @ref)
    assert Checkpoint.left_out(dir, @ref) == []
    for folder <- ~w(notes short linked), do: assert((folder <> "/x.txt") in tree(dir, @ref))
  end

  describe "a restore keeps" do
    test "a build cache and a large file that appeared after the checkpoint", %{dir: dir} do
      assert :ok = Checkpoint.capture(dir, @ref)
      cache!(dir, "lib/target")
      write!(dir, "lib/target/app.o", "built\n")
      write!(dir, "lib/other.txt", "later\n")
      large!(dir, "data/model.bin")
      write!(dir, "data/other.txt", "later\n")

      assert {:ok, kept} = Checkpoint.restore_keeping(dir, @ref)
      assert kept == [large: "data/model.bin", cache: "lib/target"]
      assert read(dir, "lib/target/app.o") == "built\n"
      assert size(dir, "data/model.bin") == @over
      refute there?(dir, "lib/other.txt")
      refute there?(dir, "data/other.txt")
    end

    # The checkpoint that would undo the restore could not hold it as it is now.
    test "a file captured small that has grown past the bound since", %{dir: dir} do
      write!(dir, "log.txt", "small\n")
      assert :ok = Checkpoint.capture(dir, @ref)
      large!(dir, "log.txt")
      write!(dir, "a.txt", "two\n")

      assert {:ok, [large: "log.txt"]} = Checkpoint.restore_keeping(dir, @ref)
      assert size(dir, "log.txt") == @over
      assert read(dir, "a.txt") == "one\n"
    end

    test "a file it left out that has shrunk, or was tracked, since", %{dir: dir} do
      large!(dir, "shrunk.bin")
      large!(dir, "tracked.bin")
      cache!(dir, "target")
      write!(dir, "target/tracked.o", "built\n")
      assert :ok = Checkpoint.capture(dir, @ref)

      write!(dir, "shrunk.bin", "small now\n")
      git!(dir, ~w(add tracked.bin target/tracked.o))
      write!(dir, "target/tracked.o", "built again\n")

      assert {:ok, kept} = Checkpoint.restore_keeping(dir, @ref)
      assert kept == [large: "shrunk.bin", cache: "target", large: "tracked.bin"]
      assert read(dir, "shrunk.bin") == "small now\n"
      assert size(dir, "tracked.bin") == @over
      assert read(dir, "target/tracked.o") == "built again\n"
    end

    test "a folder it left out whose tag is gone since", %{dir: dir} do
      cache!(dir, "target")
      write!(dir, "target/app.o", "built\n")
      assert :ok = Checkpoint.capture(dir, @ref)
      File.rm!(Path.join(dir, "target/CACHEDIR.TAG"))
      assert {:ok, [cache: "target"]} = Checkpoint.restore_keeping(dir, @ref)
      assert read(dir, "target/app.o") == "built\n"
    end

    test "a cache or large file where the checkpoint has a file or folder", %{dir: dir} do
      write!(dir, "out", "a file\n")
      write!(dir, "model/part.txt", "in a folder\n")
      write!(dir, "gen/x.txt", "captured\n")
      assert :ok = Checkpoint.capture(dir, @ref)

      for name <- ~w(out model gen), do: File.rm_rf!(Path.join(dir, name))
      cache!(dir, "out")
      write!(dir, "out/app.o", "built\n")
      large!(dir, "model")
      cache!(dir, "gen")
      write!(dir, "gen/x.txt", "built\n")
      write!(dir, "a.txt", "two\n")

      assert {:ok, kept} = Checkpoint.restore_keeping(dir, @ref)
      assert kept == [cache: "gen", large: "model", cache: "out"]
      assert read(dir, "out/app.o") == "built\n"
      assert size(dir, "model") == @over
      assert read(dir, "gen/x.txt") == "built\n"
      assert read(dir, "a.txt") == "one\n"
    end

    # The restore takes the later `.gitignore` away first, and what it hid is then in the
    # way of the clean.
    test "what a .gitignore the restore removes had hidden", %{dir: dir} do
      assert :ok = Checkpoint.capture(dir, @ref)
      write!(dir, "sub/.gitignore", "target/\nmodel.bin\nlater.txt\n")
      cache!(dir, "sub/target")
      write!(dir, "sub/target/app.o", "built\n")
      large!(dir, "sub/model.bin")
      write!(dir, "sub/later.txt", "later\n")

      assert :ok = Checkpoint.restore(dir, @ref)
      assert read(dir, "sub/target/app.o") == "built\n"
      assert size(dir, "sub/model.bin") == @over
      refute there?(dir, "sub/later.txt")
      refute there?(dir, "sub/.gitignore")
    end

    test "names git or a pattern would read as something else", %{dir: dir} do
      names = ["a [b]*", "é ü", "line\nbreak", "-dash", "!not", "back\\slash", " space "]

      for name <- names do
        cache!(dir, name <> "/c")
        write!(dir, name <> "/c/app.o", "built\n")
        large!(dir, name <> "/big.bin")
      end

      assert :ok = Checkpoint.capture(dir, @ref)
      assert tree(dir, @ref) == ["a.txt"]

      expected =
        Enum.sort_by(
          Enum.flat_map(names, &[cache: &1 <> "/c", large: &1 <> "/big.bin"]),
          &elem(&1, 1)
        )

      assert Checkpoint.left_out(dir, @ref) == expected
      for name <- names, do: write!(dir, name <> "/later.txt", "later\n")
      assert {:ok, ^expected} = Checkpoint.restore_keeping(dir, @ref)

      for name <- names do
        assert read(dir, name <> "/c/app.o") == "built\n"
        assert size(dir, name <> "/big.bin") == @over
        refute there?(dir, name <> "/later.txt")
      end
    end
  end

  # Taken before checkpoints said what they left out: every untracked file is in its tree.
  test "a checkpoint without a record restores as before", %{dir: dir} do
    cache!(dir, "target")
    write!(dir, "target/app.o", "built\n")
    git!(dir, ~w(add -A))
    tree = dir |> git!(~w(write-tree)) |> String.trim()
    commit = git!(dir, ["commit-tree", tree, "-m", "hal-c2 checkpoint ref=#{@ref}"])
    git!(dir, ["update-ref", @ref, String.trim(commit)])
    git!(dir, ~w(reset -q))
    File.rm_rf!(Path.join(dir, "target"))
    write!(dir, "a.txt", "two\n")
    write!(dir, "later.txt", "later\n")

    assert Checkpoint.left_out(dir, @ref) == []
    assert {:ok, []} = Checkpoint.restore_keeping(dir, @ref)
    assert read(dir, "target/app.o") == "built\n"
    assert read(dir, "a.txt") == "one\n"
    refute there?(dir, "later.txt")
  end

  test "a workspace in a folder of its repository leaves out its own", %{dir: dir} do
    cwd = Path.join(dir, "packages/app")
    # Its own folder is no cache, whatever is in it.
    cache!(dir, "packages/app")
    write!(cwd, "src.txt", "one\n")
    cache!(cwd, "target")
    write!(cwd, "target/app.o", "built\n")
    large!(cwd, "model.bin")
    large!(dir, "outside.bin")
    write!(dir, "outside.txt", "outside\n")

    assert :ok = Checkpoint.capture(cwd, @ref)
    left = [large: "packages/app/model.bin", cache: "packages/app/target"]
    assert Checkpoint.left_out(cwd, @ref) == left
    assert "packages/app/src.txt" in tree(dir, @ref)
    refute "outside.txt" in tree(dir, @ref)

    write!(cwd, "src.txt", "two\n")
    write!(cwd, "later.txt", "later\n")
    assert {:ok, ^left} = Checkpoint.restore_keeping(cwd, @ref)
    assert read(cwd, "src.txt") == "one\n"
    assert read(cwd, "target/app.o") == "built\n"
    assert size(cwd, "model.bin") == @over
    assert size(dir, "outside.bin") == @over
    refute there?(cwd, "later.txt")
  end

  test "a repository inside the workspace is captured beside what is left out", %{dir: dir} do
    # One with a commit is recorded, one without cannot be.
    repository!(Path.join(dir, "own/born"))
    write!(dir, "own/born/x.txt", "x\n")
    commit!(Path.join(dir, "own/born"), "init")
    repository!(Path.join(dir, "own/unborn"))
    write!(dir, "own/unborn/x.txt", "x\n")
    write!(dir, "own/new.txt", "new\n")
    large!(dir, "own/model.bin")

    assert :ok = Checkpoint.capture(dir, @ref)
    assert tree(dir, @ref) == ~w(a.txt own/born own/new.txt)
    assert Checkpoint.left_out(dir, @ref) == [large: "own/model.bin"]
    assert :ok = Checkpoint.restore(dir, @ref)
    for name <- ~w(born unborn), do: assert(read(dir, "own/#{name}/x.txt") == "x\n")
    assert size(dir, "own/model.bin") == @over
  end

  test "a submodule leaves out its own, on record in the checkpoint around it", %{dir: dir} do
    source = dir <> "-lib"
    on_exit(fn -> File.rm_rf!(source) end)
    repository!(source)
    write!(source, "lib.txt", "lib\n")
    commit!(source, "init")
    git!(dir, ~w(-c protocol.file.allow=always submodule add -q) ++ [source, "vendor/lib"])
    commit!(dir, "lib")
    sub = Path.join(dir, "vendor/lib")
    cache!(sub, "target")
    write!(sub, "target/app.o", "built\n")
    large!(sub, "model.bin")
    write!(sub, "lib.txt", "edited\n")

    assert :ok = Checkpoint.capture(dir, @ref)
    assert tree(sub, @ref) == ["lib.txt"]
    left = [large: "vendor/lib/model.bin", cache: "vendor/lib/target"]
    assert Checkpoint.left_out(dir, @ref) == left

    # Neither tells it was left out by itself any more.
    File.rm!(Path.join(sub, "target/CACHEDIR.TAG"))
    write!(sub, "model.bin", "small now\n")
    write!(sub, "lib.txt", "later\n")
    write!(sub, "later.txt", "later\n")
    assert {:ok, ^left} = Checkpoint.restore_keeping(dir, @ref)
    assert read(sub, "lib.txt") == "edited\n"
    assert read(sub, "target/app.o") == "built\n"
    assert read(sub, "model.bin") == "small now\n"
    refute there?(sub, "later.txt")
  end

  describe "a turn's checkpoint" do
    test "says what it left out, the first twenty and how many", %{dir: dir} do
      assert %{"status" => "ready"} = plain = run!(dir, 1)
      refute Map.has_key?(plain, "leftOut") or Map.has_key?(plain, "leftOutTotal")

      for n <- 10..34, do: cache!(dir, "t#{n}")
      large!(dir, "model.bin")

      assert %{"leftOut" => told, "leftOutTotal" => 26, "files" => []} = run!(dir, 2)
      assert length(told) == 20

      assert [
               %{"path" => "model.bin", "reason" => "large"},
               %{"path" => "t10", "reason" => "cache"} | _
             ] = told

      ref = Checkpoint.ref(Checkpoint.scope_id("t"), 2)
      assert length(Checkpoint.left_out(dir, ref)) == 26
      # The baselines of the run after say it too.
      assert [%{"ordinalWithinScope" => 0}, %{"ordinalWithinScope" => 2} = before] =
               Checkpoint.baselines(dir, Checkpoint.scope_id("t"), 3, "n", "t", "at")

      assert %{"status" => "ready", "leftOut" => ^told, "leftOutTotal" => 26} = before
    end

    # A checkpoint from before they were left out, or one taken while the file was small,
    # holds what the next leaves out: nobody deleted it.
    test "does not call a file it left out deleted, in its list or its patch", %{dir: dir} do
      write!(dir, "log.txt", "small\n")
      write!(dir, "out/app.o", "built\n")
      write!(dir, "out/kept.txt", "one\n")
      git!(dir, ~w(add out/kept.txt))
      write!(dir, "gone.txt", "gone\n")
      first = run!(dir, 1)

      large!(dir, "log.txt")
      cache!(dir, "out")
      write!(dir, "out/kept.txt", "two\n")
      File.rm!(Path.join(dir, "gone.txt"))
      second = run!(dir, 2)
      assert second["leftOutTotal"] == 2
      assert changed(second) == [{"gone.txt", 0, 1}, {"out/kept.txt", 1, 1}]

      state = state(dir, [first, second])
      assert {:ok, %{"diff" => diff}} = Checkpoint.turn_diff(state, "t", 1, 2)
      assert diff =~ "deleted file mode 100644\nindex"
      assert diff =~ "--- a/gone.txt"
      assert diff =~ "+++ b/out/kept.txt"
      refute diff =~ "log.txt"
      refute diff =~ "app.o"
    end

    test "does not call it deleted when nothing else changed", %{dir: dir} do
      write!(dir, "log.txt", "small\n")
      first = run!(dir, 1)
      large!(dir, "log.txt")
      second = run!(dir, 2)
      assert second["files"] == []
      state = state(dir, [first, second])
      assert {:ok, %{"diff" => ""}} = Checkpoint.turn_diff(state, "t", 1, 2)
    end

    test "still says a file deleted that is not there to leave out", %{dir: dir} do
      cache!(dir, "target")
      write!(dir, "src/log.txt", "small\n")
      run!(dir, 1)
      File.rm!(Path.join(dir, "src/log.txt"))
      assert changed(run!(dir, 2)) == [{"src/log.txt", 0, 1}]
    end
  end

  # As a thread move carries it (`HalC2.ThreadArchive`).
  test "the record goes with the checkpoint in a bundle", %{dir: dir} do
    cache!(dir, "target")
    large!(dir, "model.bin")
    assert :ok = Checkpoint.capture(dir, @ref)
    bundle = dir <> ".bundle"
    there = dir <> "-there"
    on_exit(fn -> for path <- [bundle, there], do: File.rm_rf!(path) end)
    git!(dir, ["bundle", "create", "-q", bundle, @ref, "main"])
    git!(dir, ["clone", "-q", bundle, there, "-b", "main"])
    git!(there, ["fetch", "-q", bundle, "#{@ref}:#{@ref}"])

    left = [large: "model.bin", cache: "target"]
    assert Checkpoint.left_out(there, @ref) == left
    # None of it is here, so the restore leaves nothing as it was.
    assert {:ok, []} = Checkpoint.restore_keeping(there, @ref)
    assert read(there, "a.txt") == "one\n"
  end

  test "the first few are named in words, the rest counted" do
    assert LeftOut.describe(cache: "target", large: "a.bin") ==
             "target/ (build cache), a.bin (over 50 MB)"

    many = for n <- 1..7, do: {:large, "#{n}"}
    assert LeftOut.describe(many) =~ ~r/^1 \(over 50 MB\), .*5 \(over 50 MB\) and 2 more$/
  end

  # The checkpoint of run `ordinal` of thread `t`, with a baseline before the first.
  defp run!(dir, ordinal) do
    scope = Checkpoint.scope_id("t")
    if ordinal == 1, do: :ok = Checkpoint.baseline(dir, scope, 0)
    Checkpoint.capture_run(dir, scope, ordinal, "run-#{ordinal}", "n", "t", nil)
  end

  defp changed(checkpoint),
    do: for(file <- checkpoint["files"], do: {file["path"], file["additions"], file["deletions"]})

  defp state(dir, checkpoints) do
    scope = Checkpoint.scope_id("t")

    %HalC2.StreamState{
      entities: %{
        "run" =>
          Map.new(checkpoints, &{&1["runId"], %{"id" => &1["runId"], "status" => "completed"}}),
        "checkpoint" => Map.new(checkpoints, &{&1["id"], &1}),
        "checkpoint-scope" => %{
          scope => Checkpoint.scope("t", "run-1", "n", "pt", dir, "2026-01-01T00:00:00Z")
        }
      }
    }
  end

  defp repository!(dir) do
    File.mkdir_p!(dir)
    git!(dir, ~w(init -q -b main))
    git!(dir, ~w(config user.name t))
    git!(dir, ~w(config user.email t@t))
  end

  defp commit!(dir, message) do
    git!(dir, ~w(add -A))
    git!(dir, ["commit", "-q", "-m", message])
  end

  defp write!(dir, name, text) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp cache!(dir, folder), do: write!(dir, Path.join(folder, "CACHEDIR.TAG"), @signature)

  # A sparse file: `size` bytes that take no room on the disk.
  defp large!(dir, name, size \\ @over) do
    write!(dir, name, "")
    {:ok, file} = :file.open(Path.join(dir, name), [:read, :write, :raw])
    {:ok, _} = :file.position(file, size)
    :ok = :file.truncate(file)
    :ok = :file.close(file)
  end

  defp tree(dir, ref),
    do:
      dir
      |> git!(~w(ls-tree -r -z --name-only --full-tree #{ref}))
      |> String.split(<<0>>, trim: true)

  defp read(dir, name), do: File.read!(Path.join(dir, name))
  defp there?(dir, name), do: match?({:ok, _}, File.lstat(Path.join(dir, name)))
  defp size(dir, name), do: File.stat!(Path.join(dir, name)).size

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", args,
        cd: dir,
        stderr_to_stdout: true,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
      )

    out
  end
end
