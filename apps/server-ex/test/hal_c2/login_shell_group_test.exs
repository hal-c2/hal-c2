defmodule HalC2.LoginShellGroupTest do
  use ExUnit.Case, async: true

  alias HalC2.LoginShell

  # The shell gives its environment, then waits on a child with the stop signals
  # ignored, as a startup that left something running would. procps' `kill`, which
  # Debian and Ubuntu ship, took a bare `-<group>` for a signal and killed nothing.
  @tag :tmp_dir
  test "what the login shell started is killed with it once it has given its environment",
       %{tmp_dir: dir} do
    shell = Path.join(dir, "login-shell")

    File.write!(shell, """
    #!/bin/sh
    trap '' TERM HUP INT
    sleep 1000 &
    echo $! > #{dir}/child
    echo $$ > #{dir}/shell
    /bin/sh -c "$2"
    wait
    """)

    File.chmod!(shell, 0o755)

    env = %{"PATH" => "/usr/bin:/bin", "HOME" => dir, "SHELL" => shell}
    assert {:ok, %{"HOME" => ^dir}} = LoginShell.read(shell, env, 10_000)

    for name <- ["shell", "child"] do
      pid = Path.join(dir, name) |> File.read!() |> String.trim()
      assert killed?(pid), "the login shell's #{name} (#{pid}) is still running"
    end
  end

  # hal-c2/hal-c2#3610: the group was taken after the shell had been let go, so what the
  # shell started by then counted as its own, mark or none. Nothing has been written to
  # the `sh` that becomes the shell when the group is taken, and `sh` waits for that
  # line before it starts the shell.
  @tag :tmp_dir
  test "the MC takes the login shell's group before it lets the shell start",
       %{tmp_dir: dir} do
    shell = Path.join(dir, "login-shell")

    File.write!(shell, """
    #!/bin/sh
    /bin/sh -c "$2"
    """)

    File.chmod!(shell, 0o755)

    env = %{"PATH" => "/usr/bin:/bin", "HOME" => dir, "SHELL" => shell}
    test = self()

    # The port's output is nil once a shell let go has already exited.
    group_taken = fn port, group ->
      send(test, {:group_taken, Port.info(port, :output), group})
    end

    assert {:ok, %{"HOME" => ^dir}} =
             LoginShell.read(shell, env, 10_000, group_taken: group_taken)

    assert_received {:group_taken, output, %{leader: leader, seen: seen}}
    assert output == {:output, 0}, "the shell was let go before its group was taken"
    assert leader != nil and seen != nil, "the group was taken once sh no longer led it"
  end

  # hal-c2/hal-c2#3399: the shell's group was SIGKILLed by its id after the shell was
  # reaped, when nothing showed the group was still the shell's. Here the shell exits at
  # once and a helper gives the environment once the shell is reaped; the helper left
  # behind with the shell's mark is the shell's and goes, one that dropped the mark
  # proves nothing, as a group that took the id would not, and is left alone.
  for {scrubbed, name} <- [{false, "with"}, {true, "without"}] do
    @tag :tmp_dir
    @tag skip: if(File.dir?("/proc/self"), do: false, else: "marks are read from /proc")
    test "a helper #{name} the mark that the shell left once it exited is #{if scrubbed, do: "kept", else: "killed"}",
         %{tmp_dir: dir} do
      shell = Path.join(dir, "login-shell")
      scrub = if unquote(scrubbed), do: "env -u HAL_C2_PROGRAM_ID ", else: ""

      File.write!(shell, """
      #!/bin/sh
      #{scrub}/bin/sh -c 'echo $$ > "$0/child"; while kill -0 "$1" 2>/dev/null; do sleep 0.05; done
      /bin/sh -c "$2"; exec sleep 1000 >/dev/null' "#{dir}" $$ "$2" &
      exit 0
      """)

      File.chmod!(shell, 0o755)

      env = %{"PATH" => "/usr/bin:/bin", "HOME" => dir, "SHELL" => shell}
      assert {:ok, read} = LoginShell.read(shell, env, 10_000)
      assert read["HOME"] == dir
      # The mark is the MC's, not the login shell's.
      refute Map.has_key?(read, "HAL_C2_PROGRAM_ID")

      child = Path.join(dir, "child") |> File.read!() |> String.trim()

      if unquote(scrubbed) do
        refute killed?(child), "the helper without the shell's mark (#{child}) was killed"
        System.cmd("kill", ["-KILL", child])
      else
        assert killed?(child), "the helper with the shell's mark (#{child}) is still running"
      end
    end
  end

  # Gone, a zombie, or with SIGKILL pending.
  defp killed?(pid) do
    case File.read("/proc/#{pid}/status") do
      {:error, _} ->
        true

      {:ok, status} ->
        fields =
          for line <- String.split(status, "\n"),
              [name, value] <- [String.split(line, ":", parts: 2)],
              into: %{},
              do: {name, String.trim(value)}

        String.starts_with?(fields["State"] || "", ["Z", "X"]) or
          Enum.any?(["SigPnd", "ShdPnd"], fn name ->
            Bitwise.band(String.to_integer(fields[name] || "0", 16), 0x100) != 0
          end)
    end
  end
end
