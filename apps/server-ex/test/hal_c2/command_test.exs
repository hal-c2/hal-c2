defmodule HalC2.CommandTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  test "a relative path is found in the folder the command runs in", %{tmp_dir: dir} do
    script = Path.join([dir, "bin", "hello"])
    File.mkdir_p!(Path.dirname(script))
    File.write!(script, "#!/bin/sh\necho hello\n")
    File.chmod!(script, 0o755)

    assert {:ok, %{code: 0, stdout: "hello\n"}} = HalC2.Command.run("./bin/hello", [], cd: dir)
    assert {:ok, %{code: 0, stdout: "hello\n"}} = HalC2.Command.run("bin/hello", [], cd: dir)
  end
end
