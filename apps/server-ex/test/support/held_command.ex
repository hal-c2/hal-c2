defmodule HalC2.Test.HeldCommand do
  @moduledoc """
  A stand-in for a program the MC runs (`:git_command`, `:ripgrep`) that reads as the
  program does, then keeps its answer until the test lets it go: a slow disk, without one.
  """

  @doc """
  Holds every run of `program` (named by the app env `key`) with the argument `argument`
  from here on. Files go in `dir`. Returns the gate.
  """
  def hold(dir, key, program, argument) do
    gate = Path.join(dir, "#{program}-gate")
    {_, 0} = System.cmd("mkfifo", [gate])
    command = Path.join(dir, "held-#{program}")
    real = System.find_executable(program)

    File.write!(command, """
    #!/bin/sh
    case " $* " in *" #{argument} "*)
      if [ -p '#{gate}' ]; then
        '#{real}' "$@" > '#{gate}'.$$
        status=$?
        read _ < '#{gate}'
        cat '#{gate}'.$$
        exit $status
      fi;;
    esac
    exec '#{real}' "$@"
    """)

    File.chmod!(command, 0o755)
    HalC2.Test.Mc.World.put_app_env(key, command)
    gate
  end

  @doc "Waits until a run is held. Later ones no longer are, this one until `let_go/1` on the result."
  def await_held(gate) do
    # Opening a fifo to write waits for its reader.
    {:ok, held} = :file.open(gate, [:write, :raw])
    File.rm!(gate)
    held
  end

  def let_go(held), do: :ok = :file.close(held)

  @doc "Lets every run go on, those held and those to come."
  def release(gate) do
    {:ok, fifo} = :file.open(gate, [:read, :write, :raw])
    File.rm!(gate)
    :ok = :file.write(fifo, String.duplicate("\n", 50))
    # The ones held read their line from it, so it stays open for as long as the test runs.
    fifo
  end
end
