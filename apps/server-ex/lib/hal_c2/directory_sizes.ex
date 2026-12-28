defmodule HalC2.DirectorySizes do
  @moduledoc """
  What threads keep on disk, for clients (`hal-c2.threadDirectories`): each directory with
  its size and, for a registered one, whether it will go (`HalC2.ThreadDirectories`).

  Looking through a build directory takes minutes, so nobody who asks waits for it: an
  answer has the sizes known by then and says whether more are on their way. This server
  measures one directory at a time, in a task, and keeps what it found for every client
  that asks. One asked for again is measured again when that is five minutes old, or older
  for a directory that takes long, so clients that keep asking do not keep a disk busy.
  Whether a directory goes is judged anew in each answer, but for what looking through it
  told.
  """

  use GenServer

  alias HalC2.{Shell, ThreadDirectories}

  # How long one directory is looked through: past it, it has no size. A drive that hangs
  # does not even let the look see the time, and is given up on a minute later.
  @look_ms :timer.minutes(5)
  @give_up_ms :timer.minutes(6)
  @stale_ms :timer.minutes(5)
  @forget_ms :timer.hours(6)
  # A directory is measured again only after this many times what it took.
  @rest 10

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The directories of `threadId`, or without one every registered directory on this MC. A
  directory without `measuredAt` was not measured yet, and one with it but no `sizeBytes`
  could not be in time. `totalBytes` is there once every size is known.
  """
  @spec read(map) :: {:ok, map} | {:error, String.t()}
  def read(%{"threadId" => id}) when is_binary(id) do
    case Shell.row(node(), id) do
      {"thread", %{"deletedAt" => nil} = row} ->
        {:ok, row |> Map.put("id", id) |> ThreadDirectories.kept() |> answer()}

      _ ->
        {:error, "there is no thread #{id} on this MC"}
    end
  end

  def read(_input),
    do: {:ok, answer(for record <- ThreadDirectories.all(), do: {:registered, record})}

  defp answer(directories) do
    {known, measuring?} = GenServer.call(__MODULE__, {:known, directories})
    entries = Enum.map(directories, &entry(&1, known[key(&1)]))
    sizes = Enum.map(entries, & &1["sizeBytes"])

    put(
      %{"directories" => entries, "measuring" => measuring?},
      "totalBytes",
      if(nil not in sizes, do: Enum.sum(sizes))
    )
  end

  defp entry({:registered, record}, found) do
    %{"path" => record.path, "kind" => "registered", "threadId" => record.thread_id}
    |> measured(found)
    |> judged(ThreadDirectories.kept_because(record, found && found.in_it), found)
  end

  defp entry({kind, id, path}, found) do
    measured(%{"path" => path, "kind" => Atom.to_string(kind), "threadId" => id}, found)
  end

  defp measured(entry, nil), do: entry

  defp measured(entry, found),
    do: entry |> Map.put("measuredAt", found.measured_at) |> put("sizeBytes", found.bytes)

  # What is in a directory may still keep it, so one not looked through is not said to go.
  defp judged(entry, nil, nil), do: entry
  defp judged(entry, nil, _found), do: Map.put(entry, "willGo", true)
  defp judged(entry, why, _), do: Map.merge(entry, %{"willGo" => false, "keptBecause" => why})

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  # Threads that share a worktree share its size. A registration is its directory's, not
  # another's that took its place.
  defp key({:registered, record}), do: record
  defp key({_kind, _id, path}), do: path

  # --- the server --------------------------------------------------------------------------

  # `known` is what was found, by key, `queue` the directories to measure, and `looking` the
  # one being measured, with its task.
  @impl true
  def init(nil) do
    {:ok, tasks} = Task.Supervisor.start_link()
    {:ok, %{tasks: tasks, known: %{}, queue: [], looking: nil}}
  end

  @impl true
  def handle_call({:known, directories}, _from, state) do
    due = directories |> Enum.uniq_by(&key/1) |> Enum.filter(&due?(&1, state))
    state = next(%{state | queue: state.queue ++ due})
    keys = Enum.map(directories, &key/1)
    {:reply, {Map.take(state.known, keys), Enum.any?(keys, &under_way?(&1, state))}, state}
  end

  @impl true
  def handle_info({ref, {bytes, in_it}}, %{looking: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, found(state, bytes, in_it)}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{looking: %{ref: ref}} = state),
    do: {:noreply, found(state, nil, "it could not be looked through")}

  def handle_info({:give_up, ref}, %{looking: %{ref: ref, pid: pid}} = state) do
    Process.demonitor(ref, [:flush])
    Process.exit(pid, :kill)
    {:noreply, found(state, nil, "its drive does not answer")}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp due?(directory, state) do
    key = key(directory)

    not under_way?(key, state) and
      case state.known[key] do
        nil -> true
        found -> now() - found.at >= max(@stale_ms, @rest * found.took)
      end
  end

  defp under_way?(key, state),
    do: (state.looking && state.looking.key) == key or Enum.any?(state.queue, &(key(&1) == key))

  defp found(%{looking: looking} = state, bytes, in_it) do
    now = now()

    found = %{
      bytes: bytes,
      in_it: in_it,
      at: now,
      took: now - looking.began,
      measured_at: DateTime.to_iso8601(DateTime.utc_now(:millisecond))
    }

    known = Map.reject(state.known, fn {_key, found} -> now - found.at > @forget_ms end)
    next(%{state | known: Map.put(known, looking.key, found), looking: nil})
  end

  defp next(%{looking: nil, queue: [directory | queue]} = state) do
    deadline = System.monotonic_time(:millisecond) + @look_ms

    {m, f, a} =
      Application.get_env(:hal_c2, :directory_measure, {ThreadDirectories, :measure, []})

    task = Task.Supervisor.async_nolink(state.tasks, m, f, a ++ [directory, deadline])
    Process.send_after(self(), {:give_up, task.ref}, @give_up_ms)
    looking = %{ref: task.ref, pid: task.pid, key: key(directory), began: now()}
    %{state | queue: queue, looking: looking}
  end

  defp next(state), do: state

  # Milliseconds. Tests set the clock with `:directory_clock`, and what measures a directory
  # with `:directory_measure`, each `{module, function, args}`.
  defp now do
    case Application.get_env(:hal_c2, :directory_clock) do
      {m, f, a} -> apply(m, f, a)
      nil -> System.monotonic_time(:millisecond)
    end
  end
end
