defmodule HalC2.CommandTurns do
  @moduledoc """
  The turns the MC's git and `gh` commands take, so that many threads asking at once do
  not flood the machine: 8 git and 4 `gh` commands run at a time, and the rest wait in
  line (`run/2`).

  A command someone waits on goes before one the MC runs for itself (`background/1`),
  which gets at most 2 turns of each kind, and the next free one after 16 others went
  first.

  Nothing can wait here for good:

    * a command run for one that holds a turn (the reader of its output runs git) shares
      that turn;
    * a turn goes back when its command ends or its caller does, and a caller that ends
      while it waits leaves the line;
    * a command that runs for over 10 seconds no longer counts. It may be hung, or wait on
      something that itself waits for a turn.

  `HalC2.Git` leaves out the commands that are slow by nature (`HalC2.Git.takes_turn?/1`).
  Without this server running (a test that starts only part of an MC, or while it
  restarts) commands run at once.
  """

  use GenServer

  @limits %{git: 8, gh: 4}
  @background 2
  @in_a_row 16
  @overdue 10_000

  @doc """
  Runs `fun` in the calling process once `kind` (`:git` or `:gh`) has a turn for it, and
  returns what it does. A caller stopped while it waits ends as one stopped while its git
  runs does (`HalC2.Git.within/2`).
  """
  def run(kind, fun) do
    server = GenServer.whereis(__MODULE__)

    turn =
      if server && not marked?({__MODULE__, kind}),
        do: take(server, kind, marked?({__MODULE__, :background}))

    if turn do
      Process.put({__MODULE__, kind}, true)

      try do
        fun.()
      after
        Process.delete({__MODULE__, kind})
        GenServer.cast(server, {:leave, turn})
      end
    else
      fun.()
    end
  end

  @doc """
  Runs `fun`, whose commands nobody waits on, and those of the tasks it starts: they let
  the others go first.
  """
  def background(fun) do
    before = Process.put({__MODULE__, :background}, true)

    try do
      fun.()
    after
      if before == nil, do: Process.delete({__MODULE__, :background})
    end
  end

  @doc "Whether the caller runs in `background/1`, to carry to a process that works for it."
  def background?, do: marked?({__MODULE__, :background})

  # Marked in the dictionary of the caller or of a process it is a task of.
  defp marked?(key) do
    Process.get(key) == true or
      Enum.any?(Process.get(:"$callers", []), fn pid ->
        node(pid) == node() and
          match?({_, true}, :erlang.process_info(pid, {:dictionary, key}))
      end)
  end

  # The turn taken, or nil when the server went away.
  defp take(server, kind, background?) do
    case call(server, {:enter, kind, self(), background?}) do
      {:taken, turn} -> turn
      {:waiting, turn} -> await(server, turn)
      nil -> nil
    end
  end

  # In a task, so a caller stopped meanwhile still runs the cleanups up its stack.
  defp await(server, turn) do
    case HalC2.Git.within(:infinity, fn -> call(server, {:await, turn}) end) do
      {:ok, :taken} -> turn
      _gone -> nil
    end
  catch
    kind, reason ->
      GenServer.cast(server, {:leave, turn})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp call(server, message) do
    GenServer.call(server, message, :infinity)
  catch
    :exit, _gone -> nil
  end

  @doc "Option: `:overdue`, the ms after which a running command no longer counts."
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # Per kind, waiting: the commands in line, first come first, `from` being the caller's
  # `:await`; running: turn => the command and the timer that stops counting it; in_a_row:
  # how many went before a background command that waits. A turn is the monitor of its
  # caller.
  @impl true
  def init(opts) do
    kinds =
      Map.new(@limits, fn {kind, _} -> {kind, %{running: %{}, waiting: [], in_a_row: 0}} end)

    {:ok, %{overdue: opts[:overdue] || @overdue, kinds: kinds}}
  end

  @impl true
  def handle_call({:enter, kind, caller, background?}, _from, state) do
    turn = Process.monitor(caller)
    entry = %{turn: turn, caller: caller, background?: background?, from: nil}
    state = state |> update_in([:kinds, kind, :waiting], &(&1 ++ [entry])) |> grant(kind)
    running? = is_map_key(state.kinds[kind].running, turn)
    {:reply, {if(running?, do: :taken, else: :waiting), turn}, state}
  end

  def handle_call({:await, turn}, from, state) do
    waiting =
      Enum.find_value(state.kinds, fn {kind, %{waiting: waiting}} ->
        index = Enum.find_index(waiting, &(&1.turn == turn))
        index && {kind, index}
      end)

    case waiting do
      {kind, index} ->
        {:noreply, put_in(state, [:kinds, kind, :waiting, Access.at(index), :from], from)}

      # It came up since it was told to wait.
      nil ->
        {:reply, :taken, state}
    end
  end

  @impl true
  def handle_cast({:leave, turn}, state), do: {:noreply, leave(state, turn)}

  @impl true
  def handle_info({:DOWN, turn, :process, _pid, _reason}, state),
    do: {:noreply, leave(state, turn)}

  def handle_info({:overdue, turn}, state), do: {:noreply, leave(state, turn)}
  def handle_info(_other, state), do: {:noreply, state}

  # Takes the turn, or the place in line, from its caller; nothing when it has neither.
  defp leave(state, turn) do
    Process.demonitor(turn, [:flush])

    Enum.reduce(state.kinds, state, fn {kind, lane}, state ->
      {held, running} = Map.pop(lane.running, turn)
      if held, do: Process.cancel_timer(held.timer)
      waiting = Enum.reject(lane.waiting, &(&1.turn == turn))
      state |> put_in([:kinds, kind], %{lane | running: running, waiting: waiting}) |> grant(kind)
    end)
  end

  defp grant(state, kind) do
    lane = state.kinds[kind]

    case map_size(lane.running) < @limits[kind] && next(lane) do
      %{turn: turn} = entry ->
        timer = Process.send_after(self(), {:overdue, turn}, state.overdue)
        if entry.from, do: GenServer.reply(entry.from, :taken)
        waiting = List.delete(lane.waiting, entry)
        passed? = not entry.background? and Enum.any?(waiting, & &1.background?)

        lane = %{
          running: Map.put(lane.running, turn, Map.put(entry, :timer, timer)),
          waiting: waiting,
          in_a_row: if(passed?, do: lane.in_a_row + 1, else: 0)
        }

        state |> put_in([:kinds, kind], lane) |> grant(kind)

      _none ->
        state
    end
  end

  defp next(%{running: running, waiting: waiting, in_a_row: in_a_row}) do
    background =
      if Enum.count(running, fn {_, held} -> held.background? end) < @background,
        do: Enum.find(waiting, & &1.background?)

    if(background && in_a_row >= @in_a_row, do: background) ||
      Enum.find(waiting, &(not &1.background?)) || background
  end
end
