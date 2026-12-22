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

  test "a caller that traps exits is sent nothing by a command it ran" do
    Process.flag(:trap_exit, true)
    # The task ends some time after its answer: each run gives a late exit another chance.
    for _ <- 1..20, do: assert({:ok, %{code: 0}} = HalC2.Command.run("true", []))
    refute_receive _, 100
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

  # The program writes its pid before it hangs; `kill -0` fails only once it has exited
  # and been reaped, so no wait is needed after `run/3` returns.
  @overruns [{"one that ignores SIGTERM", "trap '' TERM; "}, {"a well-behaved one", ""}]

  for {label, trap} <- @overruns do
    test "a command that overruns is gone when the run returns: #{label}", %{tmp_dir: dir} do
      pid_file = Path.join(dir, "pid")
      script = "#{unquote(trap)}echo $$ >\"$1\"; exec sleep 600"

      assert {:error, {:timed_out, _}} =
               HalC2.Command.run("sh", ["-c", script, "sh", pid_file], timeout: 1_000)

      pid = pid_file |> File.read!() |> String.trim()
      assert {_, code} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
      assert code != 0, "pid #{pid} is still running"
    end
  end

  # The child inherits the ignored SIGTERM, so only SIGKILL to the whole group stops it;
  # it also holds the streams open, so the run ends at its deadline.
  test "a command that overruns has its children gone when the run returns", %{tmp_dir: dir} do
    pid_file = Path.join(dir, "child")
    script = "trap '' TERM; sleep 600 & echo $! >\"$1\"; wait"

    assert {:error, {:timed_out, _}} =
             HalC2.Command.run("sh", ["-c", script, "sh", pid_file], timeout: 1_000)

    pid = pid_file |> File.read!() |> String.trim()
    assert {_, code} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert code != 0, "child #{pid} is still running"
  end

  test "input reaches the command and its output comes back" do
    assert {:ok, %{code: 0, stdout: "hi\n"}} = HalC2.Command.run("cat", [], input: "hi\n")
  end

  # Exile raises on an empty write, which took the caller down with it.
  test "empty input runs the command with its stdin closed" do
    assert {:ok, %{code: 0, stdout: ""}} = HalC2.Command.run("cat", [], input: "")
    assert {:ok, %{code: 0, stdout: ""}} = HalC2.Command.run("cat", [], input: [])
  end

  test "a command that writes past the limit fails and is stopped" do
    assert {:error, {:output_limit, message}} =
             HalC2.Command.run("sh", ["-c", "trap '' TERM; exec yes"], max_bytes: 1_000)

    assert message =~ "more than 1000 bytes to stdout"
  end
end
