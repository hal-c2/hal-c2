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
