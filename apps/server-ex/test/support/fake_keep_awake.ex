defmodule HalC2.Test.FakeKeepAwake do
  @moduledoc """
  A stand-in for the program that holds off sleep (`HalC2.KeepAwake`): a script that
  takes `systemd-inhibit`'s arguments, runs the command after them and holds nothing.
  It says when that command starts and ends (`await/3`) over a fifo, so also when the VM
  that ran it is gone.
  """

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.KeepAwake

  @enforce_keys [:dir, :reader, :command]
  defstruct @enforce_keys

  @doc "Writes the script into `dir` and listens; `command` is what `:keep_awake` takes."
  def new(dir) do
    File.mkdir_p!(dir)
    fifo = Path.join(dir, "events")
    script = Path.join(dir, "systemd-inhibit")
    {_, 0} = System.cmd("mkfifo", [fifo])

    # Opened for both ends, the fifo never blocks a script whose reader is gone.
    File.write!(script, """
    #!/bin/sh
    if [ -e #{sh(refusal(dir))} ]; then echo "Access denied"; exit 1; fi
    while case "$1" in --*) true ;; *) false ;; esac; do shift; done
    exec 3<>#{sh(fifo)}
    echo "start $$" >&3
    "$@"
    echo "end $$" >&3
    """)

    File.chmod!(script, 0o755)

    # The reader ends with its input, which is this process's port.
    reader =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        line: 200,
        args: ["-c", "exec 3<>\"$1\"; cat <&3 2>/dev/null & cat >/dev/null; kill $!", "sh", fifo]
      ])

    [_systemd_inhibit | args] = KeepAwake.host_command({:unix, :linux})
    %__MODULE__{dir: dir, reader: reader, command: [script | args]}
  end

  @doc "Makes the program refuse to hold sleep off from now on, or hold it again."
  def refuse(%{dir: dir}, true), do: File.touch!(refusal(dir))
  def refuse(%{dir: dir}, false), do: File.rm(refusal(dir))

  @doc "Whether the program refuses, as `refuse/2` left it."
  def refused?(%{dir: dir}), do: File.exists?(refusal(dir))

  @doc """
  Waits for the next `event` (`:start` or `:end`) and returns the script's pid. One
  program's end and the next one's start may come in either order.
  """
  def await(%{reader: reader}, event, timeout \\ 10_000) do
    receive do
      {^reader, {:data, {:eol, "start " <> pid}}} when event == :start -> String.to_integer(pid)
      {^reader, {:data, {:eol, "end " <> pid}}} when event == :end -> String.to_integer(pid)
    after
      timeout -> raise "the hold's #{event} never came"
    end
  end

  @doc "Whether the program started or ended since the last `await/3`."
  def event?(%{reader: reader}) do
    receive do
      {^reader, {:data, _}} -> true
    after
      0 -> false
    end
  end

  @doc "The os pid of the program the service runs, or nil."
  def running do
    port = :sys.get_state(KeepAwake).port

    case port && Port.info(port, :os_pid) do
      {:os_pid, pid} -> pid
      _ -> nil
    end
  end

  @doc "A clock for the service's `schedule`: the timers it sets come to `owner`'s mailbox."
  def schedule(owner \\ self()), do: &send(owner, {:timer, &1, &2})

  defp refusal(dir), do: Path.join(dir, "refuse")
end
