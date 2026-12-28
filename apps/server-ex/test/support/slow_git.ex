defmodule HalC2.Test.SlowGit do
  @moduledoc """
  A stand-in for `git` (`:git_command`) whose reads of a checkout's remotes wait until the
  test lets them go. Everything else goes straight to git.
  """

  @doc "Holds every `git config --get-regexp` from here on. Files go in `dir`. Returns the gate."
  def hold(dir) do
    gate = Path.join(dir, "gate")
    {_, 0} = System.cmd("mkfifo", [gate])
    git = Path.join(dir, "slow-git")

    File.write!(git, """
    #!/bin/sh
    case " $* " in *" --get-regexp "*) [ -p '#{gate}' ] && read _ < '#{gate}';; esac
    exec '#{System.find_executable("git")}' "$@"
    """)

    File.chmod!(git, 0o755)
    HalC2.Test.Mc.World.put_app_env(:git_command, git)
    gate
  end

  @doc "Waits until a read is held. Only that one is still held, until `File.close/1` on the result."
  def await_held(gate) do
    # Opening a fifo to write waits for its reader.
    {:ok, held} = :file.open(gate, [:write, :raw])
    File.rm!(gate)
    held
  end

  @doc "Lets every read go on, those held and those to come."
  def release(gate) do
    {:ok, fifo} = :file.open(gate, [:read, :write, :raw])
    File.rm!(gate)
    :ok = :file.write(fifo, String.duplicate("\n", 50))
    # The ones held read their line from it, so it stays open for as long as the test runs.
    fifo
  end
end
