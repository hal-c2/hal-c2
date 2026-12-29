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
  answers, so a mount that did not is asked again ever more seldom, down to once an hour,
  whoever asks.
  """

  use GenServer

  alias HalC2.{Command, MachineFiles, Shell, Store, Workspace}
  alias HalC2.Orchestration.{Entities, Wake}

  @prefix "drive_watch:"
  # The table of what `low/0` answers: building a client's config never waits for this server.
  @low __MODULE__
  @check_ms :timer.minutes(1)
  @df_ms 10_000
  # The most minutes a mount that does not answer is left alone.
  @rest 60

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

  @doc """
  What to ask for in place of `path` for `thread_id`, when it may hear only of the drives
  `list/2` shows it with the same `known?`: the mount of one, or the folder there that holds
  `path`. Nil for any other path. Only names are compared and `path` itself is never
  touched, so the answer does not tell whether it exists or where a link in it leads.
  """
  @spec shown(String.t(), String.t(), (String.t() -> boolean)) :: String.t() | nil
  def shown(thread_id, path, known?) do
    cond do
      is_map_key(limits(thread_id), path) ->
        path

      folder = deepest(folders(known?), path) ->
        folder

      true ->
        {drives, silent, _limits} = list(thread_id, known?)
        Enum.find(Enum.map(drives, & &1.mount) ++ silent, &(&1 == path))
    end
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
    {drives, _silent} = read(GenServer.call(__MODULE__, :next))
    GenServer.call(__MODULE__, {:seen, drives})
  end

  @doc """
  The drives below a limit a thread on this machine set, by mount, for every client of it,
  each with the highest limit it is below and when it was read. One counts until it is a
  tenth above the limit, as for the thread. A drive the last look could not read is not in
  it: what it has free is not known.
  """
  @spec low() :: [map]
  def low do
    case :ets.lookup(@low, :low) do
      [low: low] -> low
      [] -> []
    end
  rescue
    # The server is not running.
    ArgumentError -> []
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

  # `look` is the timer's look under way, `fresh` the watches made since the last look began,
  # `telling` the wakes on their way, each with its task, `silent` how many times in a row a
  # mount did not answer and when it may be asked again, `read` the drives of the last look
  # and of the watches made since, by mount, each with the time, `heard` the low drives and
  # their limits clients last heard of, nil when that was from another run.
  @impl true
  def init(nil) do
    {:ok, tasks} = Task.Supervisor.start_link()

    :ets.new(@low, [:named_table, :protected])

    {:ok,
     schedule(%{
       tasks: tasks,
       timer: nil,
       look: nil,
       fresh: [],
       telling: %{},
       silent: %{},
       read: %{},
       heard: nil
     })}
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
      :ok ->
        read = Map.merge(state.read, readings([drive]))
        fresh = [{thread_id, drive.mount} | state.fresh]
        {:reply, :ok, schedule(tell_clients(%{state | fresh: fresh, read: read}))}

      _ ->
        {:reply, {:error, "it could not be saved"}, state}
    end
  end

  def handle_call({:unwatch, thread_id, mount}, _from, state) do
    case Store.delete_meta(key(thread_id, mount)) do
      :ok -> {:reply, :ok, tell_clients(state)}
      _ -> {:reply, {:error, "it could not be saved"}, state}
    end
  end

  def handle_call(:next, _from, state) do
    mounts = for(watch <- watches(), standing(watch) == :here, do: watch.mount)
    {:reply, mounts, %{state | fresh: []}}
  end

  def handle_call(:resting, _from, state) do
    now = now()
    {:reply, for({mount, {_times, until}} <- state.silent, now < until, do: mount), state}
  end

  def handle_call({:asked, answered, unanswered}, _from, state) do
    now = now()

    silent =
      for mount <- unanswered, into: Map.drop(state.silent, answered) do
        {times, _} = Map.get(state.silent, mount, {0, 0})
        {mount, {times + 1, now + min(2 ** min(times, 6), @rest) * :timer.minutes(1)}}
      end

    {:reply, :ok, %{state | silent: silent}}
  end

  def handle_call({:seen, drives}, _from, state) do
    # One that has ended was sent, or was given up and is tried again.
    telling = Map.filter(state.telling, fn {_wake, pid} -> Process.alive?(pid) end)
    by_mount = Map.new(drives, &{&1.mount, &1})
    # Its drive may have been read before a watch was made, which the next look judges.
    judged = Enum.reject(watches(), &({&1.thread, &1.mount} in state.fresh))

    state =
      Enum.reduce(judged, %{state | telling: telling}, fn watch, state ->
        case standing(watch) do
          :here -> look(watch, by_mount[watch.mount], state)
          :away -> state
          :gone -> tap(state, fn _ -> Store.delete_meta(key(watch.thread, watch.mount)) end)
        end
      end)

    newer = Map.take(state.read, for({_thread, mount} <- state.fresh, do: mount))
    {:reply, :ok, tell_clients(%{state | read: Map.merge(readings(drives), newer)})}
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

  # From a version whose clients did not hear of drives.
  @impl true
  def code_change(_old, state, _extra) do
    if :ets.whereis(@low) == :undefined, do: :ets.new(@low, [:named_table, :protected])
    {:ok, Map.merge(%{read: %{}, heard: nil}, state)}
  end

  defp readings(drives) do
    at = DateTime.to_iso8601(DateTime.utc_now(:millisecond))
    Map.new(drives, &{&1.mount, {&1, at}})
  end

  # Clients hear when a drive goes below a limit or recovers, not of each byte between.
  defp tell_clients(state) do
    below =
      for watch <- watches(),
          watch.told or watch.wake != nil,
          is_map_key(state.read, watch.mount) and standing(watch) == :here,
          do: watch

    low =
      for {mount, limits} <- Enum.sort(Enum.group_by(below, & &1.mount, & &1.limit)) do
        {drive, at} = state.read[mount]

        %{
          "mount" => mount,
          "freeBytes" => drive.free,
          "totalBytes" => drive.total,
          "limitBytes" => Enum.max(limits),
          "readAt" => at
        }
      end

    :ets.insert(@low, {:low, low})
    heard = for drive <- low, do: {drive["mount"], drive["limitBytes"]}
    if heard != state.heard, do: HalC2.Settings.notify_discovered()
    %{state | heard: heard}
  end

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
      # Also with its wake still on the way: the next fall is another.
      (watch.told or watch.wake != nil) and drive.free * 10 >= watch.limit * 11 ->
        save(%{watch | told: false, wake: nil})
        state

      watch.told or drive.free >= watch.limit or is_map_key(state.telling, watch.wake) ->
        state

      true ->
        tell(%{watch | wake: watch.wake || Entities.new_id("message")}, drive, state)
    end
  end

  # The message is noted before it is sent and `told` after, so an MC that stops in between
  # sends the same one again, which the engine takes once. It is not tried again once the
  # watch is gone or made anew, or the drive has recovered: the note is gone then.
  defp tell(watch, drive, state) do
    key = key(watch.thread, watch.mount)

    with :ok <- save(watch),
         {:ok, pid} <-
           Wake.deliver(watch.thread, message(watch, drive),
             message_id: watch.wake,
             wanted: fn -> match?(%{wake: wake} when wake == watch.wake, noted(key)) end,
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
    for {key, json} <- Store.metas(Store.path(), @prefix), do: watch_of(key, json)
  end

  defp noted(key) do
    json = Store.meta(Store.path(), key)
    json && watch_of(key, json)
  end

  defp watch_of(@prefix <> key, json) do
    [thread_id, mount] = String.split(key, "\0", parts: 2)
    %{"limitBytes" => limit, "told" => told, "wake" => wake} = JSON.decode!(json)
    %{thread: thread_id, mount: mount, limit: limit, told: told, wake: wake}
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

  # The drives of those of `paths` that are there, and the mounts that did not answer, now
  # or so lately that they are not asked again yet, with the paths asked for on them.
  @spec read([String.t()]) :: {[drive], [{String.t(), [String.t()]}]}
  defp read(paths) do
    mounts = Application.get_env(:hal_c2, :drives_mounts) || MachineFiles.Helper.mount_points()
    resting = GenServer.call(__MODULE__, :resting)

    {resting, asked} =
      paths
      |> Enum.uniq()
      |> Enum.group_by(&(deepest(mounts, &1) || mount(&1)))
      |> Enum.split_with(fn {mount, _paths} -> mount in resting end)

    {answers, silent} =
      asked
      |> Task.async_stream(fn {_mount, paths} -> df(paths) end,
        max_concurrency: max(length(asked), 1),
        timeout: :infinity
      )
      |> Enum.zip(asked)
      |> Enum.split_with(&match?({{:ok, {:ok, _}}, _}, &1))

    silent = for {_, asked} <- silent, do: asked
    # An answer that a watched mount is not mounted, which its parent gives, ends its wait too.
    answered = Enum.flat_map(answers, fn {_, {mount, paths}} -> [mount | paths] end)
    :ok = GenServer.call(__MODULE__, {:asked, answered, for({mount, _} <- silent, do: mount)})

    drives = for {{:ok, {:ok, found}}, _} <- answers, drive <- found, do: drive
    {Enum.uniq_by(drives, & &1.mount), silent ++ resting}
  end

  # The deepest of `folders` that `path` is in, by its name alone.
  defp deepest(folders, path) do
    folders
    |> Enum.filter(&Workspace.within?(&1, path))
    |> Enum.max_by(&byte_size/1, fn -> nil end)
  end

  # Where the system does not list its mounts, what tells one drive from another there
  # (`/Volumes/Name`).
  defp mount(path), do: path |> Path.split() |> Enum.take(3) |> Path.join()

  # Milliseconds. Tests set the clock with `:drives_clock`, `{module, function, args}`.
  defp now do
    case Application.get_env(:hal_c2, :drives_clock) do
      {m, f, a} -> apply(m, f, a)
      nil -> System.monotonic_time(:millisecond)
    end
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
