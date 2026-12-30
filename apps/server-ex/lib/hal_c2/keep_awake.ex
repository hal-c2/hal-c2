defmodule HalC2.KeepAwake do
  @moduledoc """
  Keeps the computer from going to sleep on its own while agents work
  (`keepAwakeWhileAgentsWork`, on unless turned off).

  One hold serves the whole MC. It is taken when a thread of this MC has a run being
  prepared, starting or working, and let go a minute after the last such run ended or
  began waiting for an answer or an approval; a run inside that minute keeps it. Runs
  are followed from the sidebar's rows, so no turn waits for the hold.

  The hold is a program that keeps the system awake for as long as the `cat` it runs
  does: `systemd-inhibit` on Linux, `caffeinate` on macOS. `cat` ends when its input
  does, which is this MC's port, so the system lets go however the MC stops. Other
  systems have no hold.

  On Linux the hold is on `sleep`, not on `idle`, which reads like the closer match and
  is not. `idle` tells the desktop that someone is at the computer: hypridle and
  swayidle then never lock the screen, and KDE keeps it on but suspends all the same.
  `sleep` leaves dimming, blanking and locking alone. It also refuses a sleep the user
  picks, until the setting is off or the hold is let go.

  logind allows `sleep` only to a user with a session at the computer. Refused, the same
  try goes on to `idle`, which is allowed to everyone and holds off logind's own
  `IdleAction`, but only while nobody is logged in to a desktop: an MC started over SSH
  is refused `sleep` even when the user is also logged in at the screen, which has to go
  on locking. Somebody may log in later, so a hold on `idle` is let go and taken anew,
  `sleep` first, every 10 minutes.

  A program that is missing or refused (a container, say) is logged once and tried
  again after a growing wait while agents work.

  `config :hal_c2, keep_awake:` is the commands to run instead of the system's
  (`host_commands/1`), or `false` for none, as in tests.
  """

  use GenServer

  require Logger

  @grace 60_000
  @first_retry 5_000
  @longest_retry 600_000

  # `cat` lets go of the program's output, which would otherwise stay open once the
  # program alone was killed, and its port would never say that it ended.
  @until_input_ends ["sh", "-c", "exec cat >/dev/null 2>&1"]

  # Becomes the command in its arguments unless somebody is logged in to a desktop: a
  # graphical session, or any on a seat, as a desktop started from a console login keeps
  # the type `tty`. A session still `closing` is of somebody who logged out. `$0` is
  # loginctl.
  @unless_desktop """
  sessions=$("$0" list-sessions --no-legend --no-pager) || exit 1
  echo "$sessions" | while read -r id _; do
    case $("$0" show-session "$id" -p Class -p State) in
      *State=closing*) continue ;;
      *Class=user*) ;;
      *) continue ;;
    esac
    case $("$0" show-session "$id" -p Type -p Seat) in
      *=x11* | *=wayland* | *=mir* | *=seat*)
        echo "Somebody is logged in at a screen, which holding idle could keep from locking."
        exit 1
        ;;
    esac
  done || exit 1
  exec "$@"
  """

  @doc """
  Options: `schedule`, called with a message for this service and the milliseconds to
  send it after (tests drive the time with it).
  """
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Whether the program holding off sleep runs, once every row put so far is counted."
  @spec holding?() :: boolean
  def holding? do
    :ok = HalC2.Shell.sync()
    GenServer.call(__MODULE__, :holding?)
  end

  @doc """
  The commands that hold off idle sleep on `os` (as `:os.type/0`), best first: each is
  for when the one before it was refused, which it says by exiting with status 1.
  """
  @spec host_commands({atom, atom}) :: [[String.t()]]
  def host_commands({:unix, :linux}) do
    [inhibit("sleep"), ["sh", "-c", @unless_desktop, "loginctl" | inhibit("idle")]]
  end

  def host_commands({:unix, :darwin}), do: [["caffeinate", "-i" | @until_input_ends]]
  def host_commands(_os), do: []

  defp inhibit(what) do
    ["systemd-inhibit", "--what=#{what}", "--mode=block", "--who=HAL-C2"] ++
      ["--why=Agents are working" | @until_input_ends]
  end

  @impl true
  def init(opts) do
    :ok = HalC2.Shell.subscribe(self())
    :ok = HalC2.Settings.watch(self())

    state = %{
      # No scheduler is the real one (`timer/3`): a stored anonymous fun would
      # point into the code a hot load purges and die with it.
      schedule: Keyword.get(opts, :schedule),
      on: on?(HalC2.Settings.settings()),
      working: working(),
      port: nil,
      # The commands left to try should the running one be refused.
      rest: [],
      # The timer that counts, by the ref in its message; one replaced is ignored.
      grace: nil,
      retry: nil,
      failures: 0,
      logged: false,
      # What the programs of this try printed, for the log when it fails.
      said: ""
    }

    {:ok, update(state)}
  end

  # A state from before the scheduler had a default holds an anonymous fun of the
  # code this load purges; calling it would crash the server. One named by its
  # module and function survives a purge and is kept.
  @impl true
  def code_change(_old, state, _extra),
    do: {:ok, Map.put(state, :schedule, HalC2.Upgrade.kept_fun(state[:schedule]))}

  @impl true
  def handle_call(:holding?, _from, state), do: {:reply, state.port != nil, state}

  @impl true
  def handle_info({:hal_c2_shell, {:rows, mc, rows}}, state) when mc == node() do
    working =
      for {id, {"thread", row}} <- rows, reduce: state.working do
        working ->
          if working?(row), do: MapSet.put(working, id), else: MapSet.delete(working, id)
      end

    if working == state.working,
      do: {:noreply, state},
      else: {:noreply, update(%{state | working: working})}
  end

  def handle_info({:hal_c2_settings, _mc, settings}, state),
    do: {:noreply, update(%{state | on: on?(settings)})}

  def handle_info({:grace, ref}, %{grace: ref} = state), do: {:noreply, release(state)}

  # Letting go forgets the retry, so one that comes is for a hold still wanted. What runs
  # now is a second choice, and goes before the first is tried again.
  def handle_info({:retry, ref}, %{retry: ref} = state),
    do: {:noreply, hold(%{stop(state) | retry: nil})}

  def handle_info({port, {:data, data}}, %{port: port} = state),
    do: {:noreply, %{state | said: String.slice(state.said <> data, 0, 500)}}

  def handle_info({port, {:exit_status, 1}}, %{port: port, rest: [_ | _]} = state),
    do: {:noreply, %{state | port: nil} |> timer(:retry, @longest_retry) |> run(state.rest)}

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    reason = "the program exited with status #{status} #{inspect(state.said)}"
    {:noreply, failed(%{state | port: nil}, reason)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Working, the hold is wanted at once; idle, what is held stays for the grace; off,
  # nothing is.
  defp update(%{on: false} = state), do: release(state)

  defp update(state) do
    cond do
      MapSet.size(state.working) > 0 -> hold(%{state | grace: nil})
      state.grace != nil -> state
      state.port == nil and state.retry == nil -> state
      true -> timer(state, :grace, @grace)
    end
  end

  defp hold(%{port: nil, retry: nil} = state), do: run(%{state | said: ""}, commands())
  defp hold(state), do: state

  defp run(state, []), do: state

  defp run(state, [[program | args] | rest]) do
    case open(program, args) do
      {:ok, port} -> %{state | port: port, rest: rest}
      {:error, reason} -> failed(state, reason)
    end
  end

  defp release(state), do: %{stop(state) | grace: nil, retry: nil, failures: 0}

  defp stop(state) do
    if state.port, do: close(state.port)
    %{state | port: nil}
  end

  defp failed(state, reason) do
    unless state.logged do
      Logger.warning("could not keep the computer awake while agents work: #{reason}")
    end

    wait = min(@first_retry * Integer.pow(2, min(state.failures, 10)), @longest_retry)
    timer(%{state | failures: state.failures + 1, logged: true}, :retry, wait)
  end

  defp timer(state, name, after_ms) do
    ref = make_ref()

    if state.schedule,
      do: state.schedule.({name, ref}, after_ms),
      else: Process.send_after(self(), {name, ref}, after_ms)

    Map.put(state, name, ref)
  end

  defp open(program, args) do
    case HalC2.Executable.find(program) do
      nil ->
        {:error, "#{program} is not installed"}

      path ->
        env =
          for {name, value} <- HalC2.Subprocess.Env.overlay(),
              do: {to_charlist(name), to_charlist(value)}

        {:ok,
         Port.open({:spawn_executable, path}, [
           :binary,
           :exit_status,
           :stderr_to_stdout,
           args: args,
           env: env
         ])}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp close(port) do
    Port.close(port)
  catch
    :error, :badarg -> :ok
  end

  defp commands do
    case Application.get_env(:hal_c2, :keep_awake) do
      nil -> host_commands(:os.type())
      false -> []
      commands -> commands
    end
  end

  # Older settings files do not have the key.
  defp on?(settings), do: settings["keepAwakeWhileAgentsWork"] != false

  defp working do
    for {{_mc, id}, {"thread", row}} <-
          HalC2.Shell.query(mc: :local, kind: "thread", present: "activeRunId"),
        working?(row),
        into: MapSet.new(),
        do: id
  end

  defp working?(row),
    do:
      row["activeRunId"] != nil and row["pendingRuntimeRequest"] == nil and
        row["deletedAt"] == nil
end
