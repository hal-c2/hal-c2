defmodule HalC2.FakeAcpAgentPathsTest do
  @moduledoc """
  `HalC2.Test.FakeAcp.install/4` writes a shell wrapper with the fake's folder and script
  in it. ExUnit keeps `'`, `$(...)` and backquotes in a test's directory, so the wrapper
  must read them as the characters they are.
  """
  use ExUnit.Case, async: false

  alias HalC2.Test.{FakeAcp, Mc, Storage}

  @moduletag :tmp_dir

  test "the fake's wrapper runs from a folder holding ' $(pwn) and `pwn`", %{tmp_dir: dir} do
    assert dir =~ "'"
    assert dir =~ "$(pwn)"
    mc = Mc.start(dir)

    # What a path read as shell text would run: it says so in `pwned`.
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    pwn = Path.join(bin, "pwn")
    File.write!(pwn, "#!/bin/sh\ntouch \"${0%/*}/../pwned\"\n")
    File.chmod!(pwn, 0o755)

    script = Path.join(dir, "probe.py")
    File.write!(script, "import os\nprint(os.environ['FAKE_DIR'])\n")
    context = FakeAcp.install(%{mc: mc}, "pi", %{}, script: script)

    path = bin <> ":" <> System.get_env("PATH")
    {out, status} = System.cmd(context.fakes["pi"].bin, [], env: [{"PATH", path}])

    assert status == 0
    assert String.trim(out) == context.fakes["pi"].dir
    refute File.exists?(Path.join(dir, "pwned"))
  end

  # The double-quoted sites: `"$(pwn)"` inside double quotes still runs the command.
  test "a fake service manager logs from a folder holding ' $(pwn) and `pwn`", %{tmp_dir: dir} do
    assert dir =~ "$(pwn)"
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    pwn = Path.join(bin, "pwn")
    File.write!(pwn, "#!/bin/sh\ntouch \"${0%/*}/../pwned\"\n")
    File.chmod!(pwn, 0o755)
    Storage.fake_service_manager(bin)

    path = bin <> ":" <> System.get_env("PATH")

    {_, status} =
      System.cmd(Path.join(bin, "systemctl"), ["--user", "start", "x"], env: [{"PATH", path}])

    assert status == 0
    refute File.exists?(Path.join(dir, "pwned"))
    assert File.read!(Path.join(bin, "calls.log")) =~ "systemctl --user start x"
  end
end
