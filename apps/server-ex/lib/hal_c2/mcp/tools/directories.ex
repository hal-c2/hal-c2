defmodule HalC2.Mcp.Tools.Directories do
  @moduledoc """
  MCP tools that say what a thread keeps on disk and what may go (`HalC2.Mcp.Tools`): its
  worktree, its temporary folder and the directories it registered
  (`HalC2.ThreadDirectories`), and the free space of the drives that hold them
  (`HalC2.Drives`). No tool here deletes anything.
  """

  import HalC2.Mcp.Tools,
    only: [kept_to_project?: 1, live: 1, named_thread: 3, reaches?: 3, unrestricted: 2]

  alias HalC2.{Drives, ThreadDirectories}

  @tools ~w(hal_c2_directory_register hal_c2_directory_unregister hal_c2_directory_list
            hal_c2_drive_list hal_c2_drive_watch)
  # The sizes one list measures share this long; what is left has none.
  @measure_ms 30_000
  @max_paths 50
  # Less is a number meant in another unit than bytes.
  @min_limit 100_000_000

  def tools, do: @tools

  # A registered directory may be deleted later by the MC, outside any sandbox or approval
  # the agent works under, so only an agent that could delete it itself may register one.
  def run("hal_c2_directory_register", %{"path" => path}, %{row: me} = caller) do
    with :ok <-
           unrestricted(caller, "Registering a directory needs a full-access/default thread."),
         :ok <- live(caller),
         :ok <- uncontained(me),
         {:ok, path} <- ThreadDirectories.register(me["id"], path) do
      {:ok, %{"path" => path, "registered" => true}}
    else
      {:error, reason} -> refused("#{inspect(path)} was not registered: #{reason}.")
      error -> error
    end
  end

  def run("hal_c2_directory_unregister", %{"path" => path}, %{row: me} = caller) do
    with :ok <- live(caller),
         {:ok, path} <- ThreadDirectories.unregister(me["id"], path) do
      {:ok, %{"path" => path, "registered" => false}}
    else
      {:error, reason} -> refused("Nothing was taken back for #{inspect(path)}: #{reason}.")
      error -> error
    end
  end

  # What a thread keeps on disk is read as its configuration is (`:read`), so an agent kept
  # to its project sees no other project's: `:look` would let it.
  def run("hal_c2_directory_list", %{"paths" => [_ | _] = paths}, %{row: me}) do
    if length(paths) <= @max_paths and Enum.all?(paths, &absolute?/1),
      do: listed(for path <- paths, do: asked(path, me)),
      else: refused("paths takes up to #{@max_paths} absolute paths.")
  end

  def run("hal_c2_directory_list", %{"allThreads" => true}, %{row: me}) do
    listed(
      for record <- ThreadDirectories.all(),
          reaches?(me, record.thread_id, :read),
          do: {:registered, record}
    )
  end

  def run("hal_c2_directory_list", args, %{row: me}) do
    with {:ok, row} <- named_thread(me, args["threadId"], :read) do
      own =
        for {kind, path} <- ThreadDirectories.own(row),
            File.dir?(path),
            do: {kind, row["id"], path}

      listed(own ++ for(record <- ThreadDirectories.of(row["id"]), do: {:registered, record}))
    end
  end

  # As with directories, an agent kept to its project hears of no other project's drives.
  def run("hal_c2_drive_list", _args, %{row: me}) do
    {drives, silent, limits} = Drives.list(me["id"], &reaches?(me, &1, :read))

    {:ok,
     %{
       "drives" => for(drive <- drives, do: drive(drive, limits[drive.mount])),
       "unread" => for(mount <- silent, do: %{"mount" => mount, "limitBytes" => limits[mount]})
     }}
  end

  def run("hal_c2_drive_watch", %{"path" => path, "limitBytes" => limit}, %{row: me} = caller) do
    with :ok <- live(caller),
         {:path, true} <- {:path, absolute?(path)},
         {:limit, true} <- {:limit, limit == nil or (is_integer(limit) and limit >= @min_limit)},
         {:ok, on} <- allowed(me, path),
         {:ok, answer} <- watch(me["id"], on, limit) do
      {:ok, answer}
    else
      {:path, false} -> refused("path must be an absolute path.")
      {:limit, false} -> refused("limitBytes must be at least #{@min_limit} bytes, or null.")
      {:error, reason} -> refused("The watch of #{inspect(path)} is as it was: #{reason}.")
      error -> error
    end
  end

  def run("hal_c2_drive_watch", _args, _caller), do: refused("path and limitBytes are required.")
  def run(_name, _args, _caller), do: refused("path is required.")

  # An agent kept to its project watches only what `hal_c2_drive_list` shows it. Any other
  # path is refused unread, so the refusal does not tell whether it exists.
  defp allowed(me, path) do
    shown =
      if kept_to_project?(me),
        do: Drives.shown(me["id"], path, &reaches?(me, &1, :read)),
        else: path

    if shown,
      do: {:ok, shown},
      else:
        {:error,
         "this agent may name only a folder of its project's threads, or the mount of a " <>
           "drive hal_c2_drive_list shows it"}
  end

  defp watch(thread_id, path, nil) do
    with {:ok, mount} <- Drives.unwatch(thread_id, path),
         do: {:ok, %{"mount" => mount, "limitBytes" => nil}}
  end

  defp watch(thread_id, path, limit) do
    with {:ok, drive} <- Drives.watch(thread_id, path, limit), do: {:ok, drive(drive, limit)}
  end

  defp drive(drive, limit) do
    %{
      "mount" => drive.mount,
      "filesystem" => drive.filesystem,
      "totalBytes" => drive.total,
      "freeBytes" => drive.free,
      "limitBytes" => limit,
      "belowLimit" => limit != nil and drive.free < limit
    }
  end

  defp refused(message), do: {:error, "invalid_request", message}

  defp absolute?(path),
    do: is_binary(path) and String.valid?(path) and Path.type(path) == :absolute

  defp uncontained(me) do
    if HalC2.Mcp.Tools.Secrets.contained?(me),
      do: {:error, "capability_denied", "An agent in a sandbox cannot register a directory."},
      else: :ok
  end

  # Whose directory `path` is in, as far as the caller may know.
  defp asked(path, me) do
    known = fn held, kind, id ->
      if reaches?(me, id, :read), do: held, else: {:elsewhere, kind, path}
    end

    case ThreadDirectories.holder(path) do
      nil -> {:unknown, path}
      {:registered, record} = held -> known.(held, :registered, record.thread_id)
      {kind, id, _dir} = held -> known.(held, kind, id)
    end
  end

  defp listed(items) do
    deadline = System.monotonic_time(:millisecond) + @measure_ms
    entries = Enum.map(items, &entry(&1, deadline))
    sizes = for %{"sizeBytes" => size} when is_integer(size) <- entries, do: size
    {:ok, %{"directories" => entries, "totalBytes" => Enum.sum(sizes)}}
  end

  defp entry({:registered, record}, deadline) do
    {size, reason} = ThreadDirectories.judge(record, deadline)

    %{
      "path" => record.path,
      "kind" => "registered",
      "threadId" => record.thread_id,
      "sizeBytes" => size,
      "willGo" => reason == nil,
      "keptBecause" => reason
    }
  end

  defp entry({:elsewhere, kind, path}, _deadline) do
    %{
      "path" => path,
      "kind" => Atom.to_string(kind),
      "heldBy" => "a thread of another project, which this agent does not reach"
    }
  end

  defp entry({:unknown, path}, _deadline) do
    %{
      "path" => path,
      "kind" => "unknown",
      "willGo" => false,
      "keptBecause" => "no thread registered it"
    }
  end

  defp entry({kind, id, path}, deadline) do
    %{
      "path" => path,
      "kind" => Atom.to_string(kind),
      "threadId" => id,
      "sizeBytes" => ThreadDirectories.size(path, deadline)
    }
  end
end
