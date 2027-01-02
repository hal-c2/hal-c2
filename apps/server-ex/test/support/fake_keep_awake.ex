defmodule HalC2.Test.FakeKeepAwake do
  @moduledoc """
  Stand-ins for the programs that hold off sleep (`HalC2.KeepAwake`): a script that takes
  `systemd-inhibit`'s arguments, runs the command after them and holds nothing, and a
  `loginctl` that knows an SSH login of the user's and the login screen. The first says
  when its command starts and ends (`await/3`) over a fifo, so also when the VM that ran
  it is gone.
  """

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.KeepAwake

  @enforce_keys [:dir, :reader, :commands]
  defstruct @enforce_keys

  @doc "Writes the scripts into `dir` and listens; `commands` is what `:keep_awake` takes."
  def new(dir) do
    File.mkdir_p!(dir)
    fifo = Path.join(dir, "events")
    script = Path.join(dir, "systemd-inhibit")
    loginctl = Path.join(dir, "loginctl")
    {_, 0} = System.cmd("mkfifo", [fifo])

    # Opened for both ends, the fifo never blocks a script whose reader is gone.
    File.write!(script, """
    #!/bin/sh
    cd #{sh(dir)} || exit 1
    : >asked.$$
    while case "$1" in --*) true ;; *) false ;; esac; do
      if [ -e "refuse$1" ]; then echo "Access denied"; exit 1; fi
      echo "$1" >>asked.$$
      shift
    done
    exec 3<>#{sh(fifo)}
    echo "start $$" >&3
    "$@"
    echo "end $$" >&3
    """)

    File.write!(loginctl, """
    #!/bin/sh
    cd #{sh(dir)} || exit 1
    case $1 in
      list-sessions) for session in session.*; do echo " ${session#session.} 1000 me"; done ;;
      show-session) cat "session.$2" ;;
    esac
    """)

    for path <- [script, loginctl], do: File.chmod!(path, 0o755)

    # The reader ends with its input, which is this process's port.
    reader =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        line: 200,
        args: ["-c", "exec 3<>\"$1\"; cat <&3 2>/dev/null & cat >/dev/null; kill $!", "sh", fifo]
      ])

    stand_ins = %{"systemd-inhibit" => script, "loginctl" => loginctl}

    commands =
      for command <- KeepAwake.host_commands({:unix, :linux}),
          do: Enum.map(command, &Map.get(stand_ins, &1, &1))

    fake = %__MODULE__{dir: dir, reader: reader, commands: commands}
    log_in(fake, "ssh", "Class=user\nState=active\nType=tty\nSeat=\n")
    log_in(fake, "greeter", "Class=greeter\nState=active\nType=wayland\nSeat=seat0\n")
    fake
  end

  @doc ~S"""
  Refuses the kinds of hold in `kinds` (`"sleep"`, `"idle"`) from now on, and no other.
  """
  def refuse(%{dir: dir}, kinds) do
    for kind <- ~w(sleep idle) do
      path = refusal(dir, kind)
      if kind in kinds, do: File.touch!(path), else: File.rm(path)
    end
  end

  @doc "Whether a hold of `kind` is refused."
  def refuses?(%{dir: dir}, kind), do: File.exists?(refusal(dir, kind))

  @doc "Opens the session `id`, with what `loginctl show-session` says about it."
  def log_in(%{dir: dir}, id, session), do: File.write!(Path.join(dir, "session.#{id}"), session)

  @doc "Ends the session `id`, if it is open."
  def log_out(%{dir: dir}, id), do: File.rm(Path.join(dir, "session.#{id}"))

  @doc "Whether the session `id` is open."
  def logged_in?(%{dir: dir}, id), do: File.exists?(Path.join(dir, "session.#{id}"))

  @doc "The options that the program `pid` was started with, as in `--what=sleep`."
  def asked(%{dir: dir}, pid),
    do: dir |> Path.join("asked.#{pid}") |> File.read!() |> String.split("\n", trim: true)

  @doc "The kind of hold that the program `pid` was asked for."
  def kind(fake, pid) do
    ["--what=" <> kind] = Enum.filter(asked(fake, pid), &(&1 =~ "--what"))
    kind
  end

  @doc """
  Waits for the next `event` (`:start` or `:end`) and returns the script's pid. One
  program's end and the next one's start may come in either order.
  """
  def await(%{reader: reader}, event, timeout \\ HalC2.Test.Wait.ms()) do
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

  @doc """
  A clock for the service's `schedule`: the timers it sets come to `owner`'s mailbox.
  An external fun, so an upgrade's `code_change/3` keeps it (`HalC2.Upgrade.kept_fun/1`
  replaces anonymous funs of purged code); the latest `owner` is the one told.
  """
  def schedule(owner \\ self()) do
    :persistent_term.put({__MODULE__, :owner}, owner)
    &__MODULE__.tell/2
  end

  @doc "Tells the latest `schedule/1` owner of a timer the service set."
  def tell(message, ms),
    do: send(:persistent_term.get({__MODULE__, :owner}), {:timer, message, ms})

  defp refusal(dir, kind), do: Path.join(dir, "refuse--what=#{kind}")
end
