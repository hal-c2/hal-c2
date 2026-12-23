defmodule HalC2.SingleFileTest do
  @moduledoc "The script of the single-file MC (`rel/hal-c2-mc.sh`), run for a stand-in release."
  use ExUnit.Case, async: true

  alias HalC2.Test.SingleFile

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    log = Path.join(dir, "runs.log")

    files =
      for version <- ["1.3.0", "1.4.0"],
          into: %{},
          do: {version, SingleFile.build(dir, version, log)}

    home = Path.join(dir, "home")
    {_, 0} = SingleFile.run(files["1.4.0"], home, [])
    File.rm!(log)
    %{files: files, home: home, log: log}
  end

  test "a first install starts on the file's own version", %{files: files, tmp_dir: dir, log: log} do
    home = Path.join(dir, "new")
    assert {_, 0} = SingleFile.run(files["1.3.0"], home, ["install"])
    assert SingleFile.runs(log) == ["1.3.0 install"]
    assert SingleFile.next_start(home) == "1.3.0"
    assert SingleFile.launchers(home) == ["1.3.0"]
  end

  # `HalC2.Service.install/2` decides, and moves the release only once it goes ahead.
  test "an install runs as the file's own version and moves nothing itself",
       %{files: files, home: home, log: log} do
    for _ <- 1..2, do: {_, 0} = SingleFile.run(files["1.3.0"], home, ["install", "--lan"])
    assert SingleFile.runs(log) == ["1.3.0 install --lan", "1.3.0 install --lan"]
    assert SingleFile.next_start(home) == "1.4.0"
    assert SingleFile.launchers(home) == ["1.4.0"]
  end

  # The MC updates itself, not the file on PATH, whose `install` is the way to repair the
  # service: only `--allow-downgrade` means the file's own version then.
  test "an install by a file the MC moved on from repairs what is installed",
       %{files: files, home: home, log: log} do
    {_, 0} = SingleFile.run(files["1.3.0"], home, [])
    File.write!(Path.join(SingleFile.root(home), "releases/start_erl.data"), "17.0.5 1.4.0\n")
    File.rm!(log)

    {_, 0} = SingleFile.run(files["1.3.0"], home, ["install", "--lan"])
    {_, 0} = SingleFile.run(files["1.3.0"], home, ["install", "--lan", "--allow-downgrade"])

    assert SingleFile.runs(log) == [
             "1.4.0 install --lan",
             "1.3.0 install --lan --allow-downgrade"
           ]

    assert SingleFile.next_start(home) == "1.4.0"
    assert SingleFile.launchers(home) == ["1.4.0"]
  end

  # What a single file from before launchers were kept leaves.
  test "a start runs on a release whose versions keep no launchers",
       %{files: files, home: home, log: log} do
    File.rm_rf!(Path.join(SingleFile.root(home), "releases/1.4.0/bin"))
    assert {_, 0} = SingleFile.run(files["1.4.0"], home, [])
    assert {_, 0} = SingleFile.run(files["1.4.0"], home, ["install"])
    assert SingleFile.runs(log) == ["1.4.0", "1.4.0 install"]
  end

  test "any other command runs what is installed, whichever file it is asked of",
       %{files: files, home: home, log: log} do
    for args <- [["status"], ["restart"], ["pair", "--tailscale"], ["--help"]] do
      {_, 0} = SingleFile.run(files["1.3.0"], home, args)
      assert List.last(SingleFile.runs(log)) == Enum.join(["1.4.0" | args], " ")
    end

    assert SingleFile.next_start(home) == "1.4.0"
    assert SingleFile.launchers(home) == ["1.4.0"]
  end

  test "a start moves to a file never started before, once",
       %{files: files, home: home, log: log, tmp_dir: dir} do
    {_, 0} = SingleFile.run(files["1.3.0"], home, ["--home-dir", home])
    assert SingleFile.next_start(home) == "1.3.0"
    assert SingleFile.launchers(home) == ["1.3.0"]

    # A directory is an argument of a start too.
    {_, 0} = SingleFile.run(files["1.4.0"], home, [dir])
    assert SingleFile.runs(log) == ["1.3.0 --home-dir #{home}", "1.3.0 #{dir}"]
  end

  # What an older single file, or an install killed after it named the version to start,
  # leaves: a release behind the launchers of another.
  test "any run puts the launchers of the version that starts back",
       %{files: files, home: home} do
    root = SingleFile.root(home)
    File.write!(Path.join(root, "bin/hal_c2"), "# launcher of '1.3.0'\n")
    assert Enum.sort(SingleFile.launchers(home)) == ["1.3.0", "1.4.0"]

    {_, 0} = SingleFile.run(files["1.3.0"], home, ["status"])
    assert SingleFile.launchers(home) == ["1.4.0"]
  end

  # A version `HalC2.Upgrade` or an older single file installed has no launchers of its own.
  test "an install unpacks what the version there lacks",
       %{files: files, home: home, log: log} do
    release = Path.join(SingleFile.root(home), "releases/1.3.0")
    File.mkdir_p!(release)
    File.write!(Path.join(release, "sys.config"), "kept")

    {_, 0} = SingleFile.run(files["1.3.0"], home, ["install"])
    assert SingleFile.runs(log) == ["1.3.0 install"]
    assert File.read!(Path.join(release, "sys.config")) == "kept"
    assert File.exists?(Path.join(release, "bin/hal-c2-service"))
    assert File.ls!(Path.join(home, "data")) == ["release"]
  end
end
