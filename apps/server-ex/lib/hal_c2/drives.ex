defmodule HalC2.Drives do
  @moduledoc """
  The free space of the drives that hold threads' files (issue #3996): their worktrees,
  their temporary folders and the directories they registered (`HalC2.ThreadDirectories`).

  A thread asks to be woken when a drive falls below a limit (`watch/3`). It is woken once
  a fall: again only after the drive has been a tenth above the limit, so one hovering
  around it says so once. Watches are rows of the store's `meta` table, by thread and
  mount, and outlive a restart, as does whether the thread was told. The drives are read
  every minute, and only while some thread watches one.

  A network mount whose server is gone hangs whatever touches it. So only `df` ever does,
  one for each mount and stopped after 10 seconds, and never in this server: it keeps the
  watches and answers at once. A `df` the system cannot stop stays behind until the mount
  answers, so a mount that did not is asked again ever more seldom, down to once an hour.
  """

  use GenServer

  alias HalC2.{Command, MachineFiles, Shell, Store, Workspace}
  alias HalC2.Orchestration.{Entities, Wake}

  @prefix "drive_watch:"
  @check_ms :timer.minutes(1)
  @df_ms 10_000
  # The most looks a mount that does not answer is left out of.
  @rest 59

  # `told` once the thread knows of the fall, by a wake or because the drive was below
  # the limit when it asked. `wake` is the message of the fall it is being told of.
  @type watch :: %{
          thread: String.t(),
          mount: String.t(),
          limit: pos_integer,
          told: boolean,
          wake: String.t() | nil
        }

  @type drive :: %{
          filesystem: String.t(),
          mount: String.t(),
          total: non_neg_integer,
          free: non_neg_integer
        }

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The drives that hold HAL-C2's folders or the files of a thread `known?` answers true to,
  and those `thread_id` watches, by mount, the mounts among them that did not answer, and
  the thread's limits (`limits/1`) as they were when it asked.
  """
  @spec list(String.t(), (String.t() -> boolean)) ::
          {[drive], [String.t()], %{String.t() => pos_integer}}
  def list(thread_id, known? \\ fn _id -> true end) do
    limits = limits(thread_id)
    watched = Map.keys(limits)
    {drives, silent} = read(folders(known?) ++ watched)

    silent =
      for({mount, _paths} <- silent, do: mount) ++ (watched -- Enum.map(drives, & &1.mount))

    {Enum.sort_by(drives, & &1.mount), silent |> Enum.uniq() |> Enum.sort(), limits}
  end

  @doc "The limits of `thread_id` in bytes, by the drive's mount."
  @spec limits(String.t()) :: %{String.t() => pos_integer}
  def limits(thread_id),
    do: for(%{thread: ^thread_id} = watch <- watches(), into: %{}, do: {watch.mount, watch.limit})

  @doc """
  Wakes `thread_id` when the drive `path` is on falls below `limit` bytes free. A drive
  below it already counts as told: the drive this answers with says so. A new limit takes
  the place of the thread's last one for the drive.
  """
  @spec watch(String.t(), String.t(), pos_integer) :: {:ok, drive} | {:error, String.t()}
  def watch(thread_id, path, limit) do
    with {:ok, drive} <- drive_of(path),
         # Asked by its mount from now on, which a name `df` cannot print does not find.
         {:named, {:ok, %{mount: mount}}} when mount == drive.mount <-
           {:named, if(path == drive.mount, do: {:ok, drive}, else: drive_of(drive.mount))},
         :ok <- reachable(drive, limit),
         :ok <- GenServer.call(__MODULE__, {:watch, thread_id, drive, limit}) do
      {:ok, drive}
    else
      {:named, _} -> {:error, "the name of its mount cannot be read"}
      error -> error
    end
  end

  @doc """
  Stops `thread_id`'s watch of the drive `path` is on, if it has one, and answers the
  drive's mount. The mount itself works as `path` for a drive that is gone or hangs.
  """
  @spec unwatch(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def unwatch(thread_id, path) do
    with {:ok, %{mount: mount}} <-
           if(limits(thread_id)[path], do: {:ok, %{mount: path}}, else: drive_of(path)),
         :ok <- GenServer.call(__MODULE__, {:unwatch, thread_id, mount}),
         do: {:ok, mount}
  end

  @doc "Looks at the watched drives now, and returns once the threads to wake are being woken."
  @spec check() :: :ok
  def check do
    asked = GenServer.call(__MODULE__, :next)
    {drives, silent} = read(asked)

    GenServer.call(
      __MODULE__,
      {:seen, asked, drives, for({_, paths} <- silent, path <- paths, do: path)}
    )
  end

  # A drive counts as recovered a tenth above the limit, which it must be able to hold.
  defp reachable(%{total: total}, limit) when limit * 11 <= total * 10, do: :ok
  defp reachable(%{total: total}, _limit), do: {:error, "it holds only #{gb(total)}"}

  defp drive_of(path) do
    case read([path]) do
      {[drive | _], _} -> {:ok, drive}
      {[], []} -> {:error, "there is nothing at that path"}
      {[], _silent} -> {:error, "the drive did not answer"}
    end
  end

  # --- the server --------------------------------------------------------------------------

  # `look` is the timer's look under way, `telling` the wakes on their way, each with
  # its task, `silent` how many looks in a row a mount did not answer and how many it is
  # still left out of.
  @impl true
  def init(nil) do
    {:ok, tasks} = Task.Supervisor.start_link()
    {:ok, schedule(%{tasks: tasks, timer: nil, look: nil, telling: %{}, silent: %{}})}
  end

  @impl true
  def handle_call({:watch, thread_id, drive, limit}, _from, state) do
    watch = %{
      thread: thread_id,
      mount: drive.mount,
      limit: limit,
      told: drive.free < limit,
      wake: nil
    }

    case save(watch) do
      :ok -> {:reply, :ok, schedule(state)}
      _ -> {:reply, {:error, "it could not be saved"}, state}
    end
  end

  def handle_call({:unwatch, thread_id, mount}, _from, state) do
    case Store.delete_meta(key(thread_id, mount)) do
      :ok -> {:reply, :ok, state}
      _ -> {:reply, {:error, "it could not be saved"}, state}
    end
  end

  def handle_call(:next, _from, state) do
    mounts = for(watch <- watches(), standing(watch) == :here, do: watch.mount) |> Enum.uniq()
    silent = Map.take(state.silent, mounts)
    {resting, asked} = Enum.split_with(mounts, &match?({_, left} when left > 0, silent[&1]))
    rest = fn mount, silent -> Map.update!(silent, mount, fn {times, n} -> {times, n - 1} end) end
    {:reply, asked, %{state | silent: Enum.reduce(resting, silent, rest)}}
  end

  def handle_call({:seen, asked, drives, unanswered}, _from, state) do
    # One that has ended was sent, or was given up and is tried again.
    telling = Map.filter(state.telling, fn {_wake, pid} -> Process.alive?(pid) end)
    by_mount = Map.new(drives, &{&1.mount, &1})
    # Any answer ends the wait, one that it is not mounted too.
    silent = Map.drop(state.silent, asked -- unanswered)

    silent =
      for mount <- unanswered, into: silent do
        {times, _} = Map.get(silent, mount, {0, 0})
        {mount, {times + 1, min(2 ** min(times, 6), @rest + 1) - 1}}
      end

    state =
      Enum.reduce(watches(), %{state | silent: silent, telling: telling}, fn watch, state ->
        case standing(watch) do
          :here -> look(watch, by_mount[watch.mount], state)
          :away -> state
          :gone -> tap(state, fn _ -> Store.delete_meta(key(watch.thread, watch.mount)) end)
        end
      end)

    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:told, wake}, state) do
    for %{wake: ^wake} = watch <- watches(), do: save(%{watch | told: true})
    {:noreply, state}
  end

  @impl true
  def handle_info(:look, state) do
    look = Task.Supervisor.async_nolink(state.tasks, __MODULE__, :check, [])
    {:noreply, %{state | timer: nil, look: look.ref}}
  end

  # The next look waits for this one, so looks never pile up.
  def handle_info({ref, :ok}, %{look: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, schedule(%{state | look: nil})}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{look: ref} = state),
    do: {:noreply, schedule(%{state | look: nil})}

  def handle_info(_other, state), do: {:noreply, state}

  defp schedule(%{timer: nil, look: nil} = state) do
    every = Application.get_env(:hal_c2, :drives_check_ms, @check_ms)

    if is_integer(every) and watches() != [],
      do: %{state | timer: Process.send_after(self(), :look, every)},
      else: state
  end

  defp schedule(state), do: state

  # Whether the watch's thread can be woken: not while it is archived or has moved to
  # another machine, and never again once it is deleted. An empty sidebar has not been read
  # yet, and every thread would look gone.
  defp standing(%{thread: id}) do
    case Shell.row(node(), id) do
      {"thread", %{"deletedAt" => at}} when at != nil -> :gone
      {"thread", %{"archivedAt" => at}} when at != nil -> :away
      {"thread", %{"movedTo" => %{}}} -> :away
      {"thread", _row} -> :here
      _ -> if Shell.query(limit: 1) == [], do: :away, else: :gone
    end
  end

  # Not mounted now: it may come back.
  defp look(_watch, nil, state), do: state

  defp look(watch, drive, state) do
    cond do
      is_map_key(state.telling, watch.wake) ->
        state

      (watch.told or watch.wake != nil) and drive.free * 10 >= watch.limit * 11 ->
        save(%{watch | told: false, wake: nil})
        state

      watch.told or drive.free >= watch.limit ->
        state

      true ->
        tell(%{watch | wake: watch.wake || Entities.new_id("message")}, drive, state)
    end
  end

  # The message is noted before it is sent and `told` after, so an MC that stops in between
  # sends the same one again, which the engine takes once.
  defp tell(watch, drive, state) do
    with :ok <- save(watch),
         {:ok, pid} <-
           Wake.deliver(watch.thread, message(watch, drive),
             message_id: watch.wake,
             on_sent: fn -> GenServer.cast(__MODULE__, {:told, watch.wake}) end
           ) do
      put_in(state.telling[watch.wake], pid)
    else
      _ -> state
    end
  end

  defp message(watch, drive) do
    name = name(drive.mount)

    %{
      "text" =>
        "#{name} has #{gb(drive.free)} free of #{gb(drive.total)}, below the limit of " <>
          "#{gb(watch.limit)} this thread asked to be told of. hal_c2_drive_list shows it, " <>
          "and hal_c2_directory_list what this thread keeps on disk. Delete only what this " <>
          "thread made. You are told again only after the drive has recovered.",
      "createdBy" => "system",
      "creationSource" => "server",
      "notification" => %{
        "source" => %{"kind" => "background_task"},
        "outcome" => "failed",
        "summary" => "#{name} is low: #{gb(drive.free)} free"
      }
    }
  end

  # Whoever names a drive writes its mount, so only a plain path goes into a message: no
  # spaces or line breaks, which text for the agent would need.
  defp name(mount) do
    if mount =~ ~r/\A\/[\p{L}\p{N}._\/-]{0,99}\z/u,
      do: "The drive at #{mount}",
      else: "A drive this thread watches"
  end

  @doc "Bytes as people read them on a drive: `40 GB`."
  @spec gb(non_neg_integer) :: String.t()
  def gb(bytes) do
    number = :erlang.float_to_binary(bytes / 1.0e9, decimals: 1)
    String.replace_suffix(number, ".0", "") <> " GB"
  end

  # --- watches ----------------------------------------------------------------------------

  defp key(thread_id, mount), do: @prefix <> thread_id <> "\0" <> mount

  defp save(watch) do
    fields = %{"limitBytes" => watch.limit, "told" => watch.told, "wake" => watch.wake}
    Store.put_meta(key(watch.thread, watch.mount), JSON.encode!(fields))
  end

  @spec watches() :: [watch]
  defp watches do
    for {@prefix <> key, json} <- Store.metas(Store.path(), @prefix) do
      [thread_id, mount] = String.split(key, "\0", parts: 2)
      %{"limitBytes" => limit, "told" => told, "wake" => wake} = JSON.decode!(json)
      %{thread: thread_id, mount: mount, limit: limit, told: told, wake: wake}
    end
  end

  # --- drives -----------------------------------------------------------------------------

  defp folders(known?) do
    worktrees =
      for {{_mc, id}, {"thread", %{"worktreePath" => "/" <> _ = path} = row}} <-
            Shell.query(mc: :local, kind: "thread", present: "worktreePath"),
          row["deletedAt"] == nil and known?.(id),
          do: path

    registered =
      for %{path: path, thread_id: id} <- HalC2.ThreadDirectories.all(), known?.(id), do: path

    HalC2.WorktreeLocation.roots() ++ HalC2.Scratch.roots() ++ worktrees ++ registered
  end

  # The drives of those of `paths` that are there, and the mounts that did not answer with
  # the paths asked for on them.
  @spec read([String.t()]) :: {[drive], [{String.t(), [String.t()]}]}
  defp read(paths) do
    mounts = Application.get_env(:hal_c2, :drives_mounts) || MachineFiles.Helper.mount_points()
    asked = paths |> Enum.uniq() |> Enum.group_by(&mount(&1, mounts))

    {drives, silent} =
      asked
      |> Task.async_stream(fn {_mount, paths} -> df(paths) end,
        max_concurrency: max(map_size(asked), 1),
        timeout: :infinity
      )
      |> Enum.zip(asked)
      |> Enum.split_with(&match?({{:ok, {:ok, _}}, _}, &1))

    {Enum.uniq_by(for({{:ok, {:ok, found}}, _} <- drives, drive <- found, do: drive), & &1.mount),
     for({_, asked} <- silent, do: asked)}
  end

  # The mount `path` is in by its name alone, or where the system does not list its mounts
  # what tells one drive from another there (`/Volumes/Name`).
  defp mount(path, []), do: path |> Path.split() |> Enum.take(3) |> Path.join()

  defp mount(path, mounts) do
    mounts
    |> Enum.filter(&Workspace.within?(&1, path))
    |> Enum.max_by(&byte_size/1, fn -> "/" end)
  end

  # It fails when one path is not there, and still answers for the rest. Tests answer for it
  # with `:drives_df`, `{module, function, args}` in place of `Command.run("df", ...)`, and
  # for the mounts with `:drives_mounts`.
  defp df(paths) do
    {m, f, a} = Application.get_env(:hal_c2, :drives_df, {Command, :run, ["df"]})
    options = [env: [{"LC_ALL", "C"}], timeout: @df_ms]

    with {:ok, %{stdout: out}} <- apply(m, f, a ++ [["-Pk", "--" | paths], options]),
         do: {:ok, parse(out)}
  end

  # `Filesystem 1024-blocks Used Available Capacity Mounted on`, where the first and the
  # last may hold spaces. A drive filled past what it keeps for root has less than none.
  @doc false
  @spec parse(String.t()) :: [drive]
  def parse(out) do
    columns = ~r/^(.+?)\s+(\d+)\s+\d+\s+(-?\d+)\s+(?:\d+%|-)\s+(\/.*)$/u

    for line <- String.split(out, "\n"),
        [_, filesystem, total, free, mount] <- [Regex.run(columns, line)] do
      %{
        filesystem: filesystem,
        mount: mount,
        total: String.to_integer(total) * 1024,
        free: max(String.to_integer(free), 0) * 1024
      }
    end
  end
end
