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
  does, which is this MC's port, so the system lets go however the MC stops. Only idle
  sleep is held off, never the display's, a closed lid's or one the user asks for.
  Other systems have no hold.

  A program that is missing or refused (a container, say) is logged once and tried
  again after a growing wait while agents work.

  `config :hal_c2, keep_awake:` is the command to run instead of the system's, or
  `false` for none, as in tests.
  """

  use GenServer

  require Logger

  @grace 60_000
  @first_retry 5_000
  @longest_retry 600_000

  # `cat` lets go of the program's output, which would otherwise stay open once the
  # program alone was killed, and its port would never say that it ended.
  @until_input_ends ["sh", "-c", "exec cat >/dev/null 2>&1"]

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

  @doc "The command that holds off idle sleep on `os` (as `:os.type/0`), or nil."
  @spec host_command({atom, atom}) :: [String.t()] | nil
  def host_command({:unix, :linux}) do
    ~w(systemd-inhibit --what=idle --mode=block --who=HAL-C2) ++
      ["--why=Agents are working" | @until_input_ends]
  end

  def host_command({:unix, :darwin}), do: ["caffeinate", "-i" | @until_input_ends]
  def host_command(_os), do: nil

  @impl true
  def init(opts) do
    :ok = HalC2.Shell.subscribe(self())
    :ok = HalC2.Settings.watch(self())

    state = %{
      schedule: Keyword.get(opts, :schedule, &Process.send_after(self(), &1, &2)),
      on: on?(HalC2.Settings.settings()),
      working: working(),
      port: nil,
      # The timer that counts, by the ref in its message; one replaced is ignored.
      grace: nil,
      retry: nil,
      failures: 0,
      logged: false,
      # What the program printed, for the log when it stops.
      said: ""
    }

    {:ok, update(state)}
  end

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

  # Letting go forgets the retry, so one that comes is for a hold still wanted.
  def handle_info({:retry, ref}, %{retry: ref} = state),
    do: {:noreply, hold(%{state | retry: nil})}

  def handle_info({port, {:data, data}}, %{port: port} = state),
    do: {:noreply, %{state | said: String.slice(state.said <> data, 0, 500)}}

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

  defp hold(%{port: nil, retry: nil} = state) do
    case command() do
      nil ->
        state

      [program | args] ->
        case open(program, args) do
          {:ok, port} -> %{state | port: port, said: ""}
          {:error, reason} -> failed(state, reason)
        end
    end
  end

  defp hold(state), do: state

  defp release(state) do
    if state.port, do: close(state.port)
    %{state | port: nil, grace: nil, retry: nil, failures: 0}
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
    state.schedule.({name, ref}, after_ms)
    Map.put(state, name, ref)
  end

  defp open(program, args) do
    case System.find_executable(program) do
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

  defp command do
    case Application.get_env(:hal_c2, :keep_awake) do
      nil -> host_command(:os.type())
      false -> nil
      command -> command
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
