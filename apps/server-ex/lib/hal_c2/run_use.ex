defmodule HalC2.RunUse do
  @moduledoc """
  Marks a thread whose agent, with everything it started, keeps using a lot of the machine
  (hal-c2/hal-c2#1482): `heavyUse` on the thread and its sidebar row, `%{"used", "total"}`
  for each of `cpu` (cores), `memory` (bytes) and `processes` that is heavy, absent when none
  is. `HalC2.RunUse.Level` decides, `HalC2.RunUse.Host` reads.

  The run is the thread's agent program, not its turn: a dev server an idle agent left going
  counts. One read every 15 seconds covers all of them, and none is taken while no agent
  runs: `HalC2.Subprocess` tells of each start (`started/0`) and end (`ended/0`).

  Only a crossing is written, so clients hear nothing of the numbers in between; those are
  process diagnostics' (`HalC2.Diagnostics`). The write is quiet (`HalC2.Patch`): a mark is no
  activity of the thread.

  A mark never outlives its program: the end of a marked one clears it, a program started
  later begins with no samples, and one an earlier MC left is cleared at boot, to be measured
  anew if its program still runs.
  """

  use GenServer

  require Logger

  alias HalC2.LocalServers
  alias HalC2.Orchestration
  alias HalC2.RunUse.{Host, Level}

  @field "heavyUse"
  @every 15_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "An agent program started: they are sampled from now on."
  @spec started() :: :ok
  def started, do: GenServer.cast(__MODULE__, :started)

  @doc "An agent program ended: the mark it leaves goes now, not at the next sample."
  @spec ended() :: :ok
  def ended, do: GenServer.cast(__MODULE__, :ended)

  @doc "`thread` without its mark, for a copy its agent does not run."
  @spec dropped(map) :: map
  def dropped(thread), do: Map.delete(thread, @field)

  @impl true
  def init(_), do: {:ok, %{timer: nil, last: nil, levels: %{}, marked: %{}}, {:continue, :boot}}

  # `levels` are the programs' by thread and key, `marked` what each thread's record says.
  @impl true
  def handle_continue(:boot, state) do
    marked =
      for {{_mc, id}, {"thread", %{@field => mark}}} <-
            HalC2.Shell.query(mc: :local, kind: "thread"),
          into: %{},
          do: {id, mark}

    {:noreply, %{state | marked: marked} |> record() |> arm()}
  end

  @impl true
  def handle_cast(:started, state), do: {:noreply, arm(state)}

  def handle_cast(:ended, %{marked: marked} = state) when marked == %{}, do: {:noreply, state}

  def handle_cast(:ended, state) do
    now = Host.read(agents(), state.last)
    {:noreply, %{state | levels: Map.filter(state.levels, &running?(&1, now))} |> record()}
  end

  @impl true
  def handle_info(:sample, state) do
    state = %{state | timer: cancel(state.timer)}

    case agents() do
      [] ->
        {:noreply, record(%{state | last: nil, levels: %{}})}

      agents ->
        now = Host.read(agents, state.last)
        readings = Host.readings(now, state.last)

        levels =
          for %{thread: thread} = agent <- agents,
              reading = readings[Host.key(agent)],
              id = {thread, Host.key(agent)},
              into: %{},
              do: {id, Level.observe(Map.get(state.levels, id, Level.new()), reading)}

        {:noreply, %{state | last: now, levels: levels} |> record() |> arm()}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A plugin's program that names no thread has none to mark.
  defp agents, do: Enum.filter(LocalServers.Host.agents(), &is_binary(&1.thread))

  defp running?({{_thread, key}, _level}, now), do: is_map_key(now.programs, key)

  defp arm(%{timer: nil} = state),
    do: %{state | timer: Process.send_after(self(), :sample, @every)}

  defp arm(state), do: state

  defp cancel(nil), do: nil

  defp cancel(timer) do
    Process.cancel_timer(timer)
    nil
  end

  # Writes the marks that changed. One that could not be written is tried again at the next
  # sample, as `marked` still says what the record does.
  defp record(state) do
    marks =
      state.levels
      |> Enum.group_by(fn {{thread, _key}, _} -> thread end, &elem(&1, 1))
      |> Enum.flat_map(fn {thread, levels} ->
        if mark = Level.mark(levels), do: [{thread, mark}], else: []
      end)
      |> Map.new()

    changed =
      for thread <- Enum.uniq(Map.keys(marks) ++ Map.keys(state.marked)),
          marks[thread] != state.marked[thread],
          do: thread

    marked =
      Enum.reduce(changed, state.marked, fn thread, marked ->
        case {write(thread, marks[thread]), marks[thread]} do
          {:error, _mark} -> marked
          {:ok, nil} -> Map.delete(marked, thread)
          {:ok, mark} -> Map.put(marked, thread, mark)
        end
      end)

    %{state | marked: marked}
  end

  defp write(thread_id, mark) do
    HalC2.Streams.transact(thread_id, :thread, fn stream ->
      change =
        Orchestration.upsert(stream, "thread", thread_id, fn
          nil -> nil
          thread when mark == nil -> dropped(thread)
          # A thread that went to another machine, or was deleted, has no run here.
          %{"movedTo" => %{}} -> nil
          %{"deletedAt" => at} when at != nil -> nil
          thread -> Map.put(thread, @field, mark)
        end)

      {for({kind, id, patch} <- List.wrap(change), do: {kind, id, Map.put(patch, "q", true)}),
       :ok}
    end)
  catch
    :exit, reason ->
      Logger.warning("could not record what #{thread_id} uses: #{inspect(reason)}")
      :error
  end
end
