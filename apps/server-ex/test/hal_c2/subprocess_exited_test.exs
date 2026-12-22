defmodule HalC2.SubprocessExitedTest do
  # A program that ended before its owner got to it, as one the spawner could not exec
  # does at once: its owner may already hold the exit status (`exit_status/2`, which
  # `HalC2.Claude.Session` takes from every message) when it asks for the pid or stops
  # the program.
  use ExUnit.Case, async: true

  alias HalC2.Subprocess

  # Its output has ended and its exit status is in: the program is gone.
  defp ended_program do
    {:ok, sub} = Subprocess.start(["sh", "-c", "exit 125"], scope: false)
    assert_receive {:subprocess_eof, _reader}, 5_000
    assert {:ok, 125} = Subprocess.exited(sub, 5_000)
    sub
  end

  # The Pi turn of hal-c2/hal-c2#2792 failed on the badmatch instead of naming the
  # binary path.
  test "a program that has exited has no pid" do
    sub = ended_program()
    assert Subprocess.os_pid(sub) == nil
    Subprocess.stop(sub)
  end

  # The Claude turn of hal-c2/hal-c2#2792 crashed stopping its session, which replaced
  # the reason it stopped with.
  test "a program whose exit status its owner took stops" do
    sub = ended_program()
    assert Subprocess.stop(sub) == :exited
  end

  # hal-c2/hal-c2#3444: with its output not yet taken, the reader holds stdout and
  # Exile's process stays, so the stop waited out its timeout for a status already taken.
  # Tests run no systemd scopes (`:scope_runner` is disabled), so the scoped stop runs
  # here on a handle that names one.
  for scope <- [nil, "halc2-agent-test.scope"] do
    test "a program whose exit its owner took stops at once while its output waits (scope: #{inspect(scope)})" do
      {:ok, sub} = Subprocess.start(["sh", "-c", "echo said"], scope: false)
      reader = sub.reader
      assert_receive {:subprocess_lines, ^reader, ["said"]}, 5_000
      assert {:ok, 0} = Subprocess.exited(sub, 5_000)

      started = System.monotonic_time(:millisecond)
      assert Subprocess.stop(%{sub | scope: unquote(scope)}, 30_000) == :exited
      assert System.monotonic_time(:millisecond) - started < 1_000
    end
  end

  # A program the MC keeps across its own stop reports its status in its folder, which
  # the Claude turn names when the program dies (Upstream #26086).
  @tag :tmp_dir
  test "a kept program's exit status is the one it reported", %{tmp_dir: dir} do
    sub = %Subprocess{proc: nil, reader: nil, durable: %{dir: dir}}
    assert Subprocess.exited(sub, 0) == :unknown

    File.write!(Path.join(dir, "status"), "134\n")
    assert Subprocess.exited(sub, 0) == {:ok, 134}
  end
end
