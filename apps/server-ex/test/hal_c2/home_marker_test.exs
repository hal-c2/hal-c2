defmodule HalC2.HomeMarkerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias HalC2.{HomeMarker, Paths}

  @moduletag :tmp_dir
  @kinds [:config, :data, :state, :cache]

  defp dirs(root), do: Map.new(@kinds, &{&1, Path.join(root, to_string(&1))})

  test "an MC marks each of its directories, a home it had already too", %{tmp_dir: dir} do
    dirs = dirs(dir)
    File.mkdir_p!(dirs.data)
    File.write!(Path.join(dirs.data, "access-token"), "secret")

    Paths.ensure!(dirs)

    for {_kind, path} <- dirs do
      marker = Path.join(path, ".hal-c2-mc")
      assert "This folder belongs to a HAL-C2 MC.\n" <> _ = text = File.read!(marker)
      refute text =~ "secret"
      assert Bitwise.band(File.stat!(marker).mode, 0o777) == 0o600
      assert HomeMarker.in?(path)
    end

    refute HomeMarker.in?(dir)
  end

  test "one directory for all four has one marker, written once", %{tmp_dir: dir} do
    dirs = Map.new(@kinds, &{&1, dir})
    Paths.ensure!(dirs)
    marker = Path.join(dir, ".hal-c2-mc")
    File.touch!(marker, 1_000_000_000)
    Paths.ensure!(dirs)
    assert File.stat!(marker, time: :posix).mtime == 1_000_000_000
    assert Enum.sort(File.ls!(dir)) == [".hal-c2-mc", "secrets"]
  end

  test "one that is not a marker is written over, and its link's target left", %{tmp_dir: dir} do
    target = Path.join(dir, "target")
    File.write!(target, "the user's")
    home = Path.join(dir, "home")
    File.mkdir_p!(home)
    File.ln_s!(target, Path.join(home, ".hal-c2-mc"))
    refute HomeMarker.in?(home)
    assert :ok = HomeMarker.write(home)
    assert HomeMarker.in?(home)
    assert File.read!(target) == "the user's"
  end

  test "one that cannot be written is logged, and the MC starts", %{tmp_dir: dir} do
    dirs = dirs(dir)
    # A folder with something in it is not written over, whoever the test runs as.
    File.mkdir_p!(Path.join(dirs.state, ".hal-c2-mc/x"))

    log = capture_log(fn -> Paths.ensure!(dirs) end)
    assert log =~ "could not mark #{dirs.state} as this MC's"
    refute HomeMarker.in?(dirs.state)
    assert HomeMarker.in?(dirs.cache)
  end
end
