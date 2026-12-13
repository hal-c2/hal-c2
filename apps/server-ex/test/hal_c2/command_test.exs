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

  # Exile would stop a program 5 s after both its streams close; the runner's deadline
  # is the only limit.
  test "a command that closed its streams runs on past Exile's exit wait" do
    assert {:ok, %{code: 3, stdout: "", stderr: ""}} =
             HalC2.Command.run("sh", ["-c", "exec 1>&- 2>&-; sleep 6; exit 3"], timeout: 20_000)
  end

  test "output past the limit is dropped without being kept" do
    assert {:ok, %{stdout: "abcde", stdout_truncated: true}} =
             HalC2.Command.run("sh", ["-c", "printf abcdefghij; printf klmnop"],
               max_bytes: 5,
               output: :truncate
             )
  end
end
