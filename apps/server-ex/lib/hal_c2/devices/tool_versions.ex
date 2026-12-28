defmodule HalC2.Devices.ToolVersions do
  @moduledoc """
  The versions of one device tool in its own folder (`<cache>/tools/<package>`), and the
  removal of the ones nothing uses any more, after an update.

  A version is complete once its folder holds the tool's entry and its `.install-complete`
  names the version. Only complete versions are listed or removed: an unfinished one, a
  staging folder, a symlink and anything not named as a version are left alone.

  A removal keeps the required version, the one installed last before it, and any that a
  process on this machine runs from. It removes nothing until the required version is
  complete, or when it cannot tell what runs. It renames the version first
  (`.removing-<version>`), so one cut off never leaves a version that looks installed; the
  next removal finishes it.

  MCs that share the folder take turns by a lock beside the versions. The lock is the
  operating system's (`HalC2.HomeLock`), so its file stays while nothing holds it.
  """

  require Logger

  alias HalC2.Devices
  alias HalC2.HomeLock

  @version ~r/\A\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?\z/
  @complete ".install-complete"
  @lock ".prune.lock"
  @removing ".removing-"
  # How often, and how far apart, a removal asks for the lock another MC holds.
  @lock_tries 50
  @lock_retry_ms 200
  # A process caught starting or ending has no command line for a moment, and on a busy
  # machine there is often one.
  @process_tries 5

  @doc """
  The complete versions in `root`, oldest number first; `entry` is the tool's entry inside a
  version. `{:error, reason}` when they cannot be read, which is not the same as none.
  """
  # A folder of the MC's own cache.
  # sobelow_skip ["Traversal.FileModule"]
  def list(root, entry) do
    case File.ls(root) do
      {:ok, names} ->
        found = for name <- names, name =~ @version, do: {name, complete(root, entry, name)}

        case Enum.find(found, &match?({_, {:error, _}}, &1)) do
          {_, error} -> error
          nil -> {:ok, for({name, {:ok, true}} <- found, do: name) |> Enum.sort_by(&order/1)}
        end

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, to_string(:file.format_error(reason))}
    end
  end

  @doc "Whether `version` is the name of a version, and so of a folder a tool can be in."
  def version?(version), do: is_binary(version) and version =~ @version

  @doc "Whether `version` is completely installed in `root`."
  def complete?(root, entry, version), do: complete(root, entry, version) == {:ok, true}

  @doc "Marks the install staged in `dir` as a complete `version`."
  # A staging folder of the MC's own.
  # sobelow_skip ["Traversal.FileModule"]
  def mark_complete(dir, version), do: File.write(Path.join(dir, @complete), version <> "\n")

  @doc """
  Removes from `root` the versions nothing uses, `required` being the one the MC runs:
  `{:ok, removed versions}`, or `{:error, reason}` when it cannot tell or cannot remove.
  """
  def prune(root, entry, required) do
    if directory?(root),
      do:
        locked(Path.join(root, @lock), @lock_tries, fn -> remove_old(root, entry, required) end),
      else: {:ok, []}
  rescue
    error -> {:error, Exception.message(error)}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp complete(root, entry, version) do
    dir = Path.join(root, version)

    case File.read(Path.join(dir, @complete)) do
      {:ok, text} ->
        {:ok, String.trim(text) == version and File.exists?(Path.join(dir, entry))}

      {:error, reason} when reason in [:enoent, :enotdir, :eisdir] ->
        {:ok, false}

      {:error, reason} ->
        {:error, "#{version}: #{:file.format_error(reason)}"}
    end
  end

  defp locked(lock, tries, fun) do
    case HomeLock.with_lock(lock, fun) do
      {:error, :held} when tries > 1 ->
        Process.sleep(@lock_retry_ms)
        locked(lock, tries - 1, fun)

      {:error, :held} ->
        {:error, "another MC is still removing versions"}

      result ->
        result
    end
  end

  defp remove_old(root, entry, required) do
    with {:ok, versions} <- list(root, entry) do
      old = Enum.filter(versions -- [required], &directory?(Path.join(root, &1)))
      previous = Enum.max_by(old, &{finished_at(root, &1), order(&1)}, fn -> nil end)
      unfinished = unfinished(root)

      if required in versions and (old -- [previous]) ++ unfinished != [],
        do: remove_unused(root, old -- [previous], unfinished),
        else: {:ok, []}
    end
  end

  defp remove_unused(root, versions, unfinished) do
    with {:ok, running} <- processes(@process_tries) do
      for name <- unfinished, do: File.rm_rf!(Path.join(root, name))

      # Matched from the tool's folder down, whichever way the folders above are spelled.
      gone =
        Enum.reject(versions, fn version ->
          path = "/#{Path.basename(root)}/#{version}/"
          Enum.any?(running, &String.contains?(&1, path))
        end)

      for version <- gone, do: remove(root, version)
      {:ok, gone}
    end
  end

  defp remove(root, version) do
    dir = Path.join(root, version)
    removing = Path.join(root, @removing <> version)
    File.rename!(dir, removing)
    File.rm_rf!(removing)
    Logger.info("removed #{dir}, which nothing uses")
  end

  # What a removal cut off left.
  defp unfinished(root) do
    for @removing <> version = name <- File.ls!(root),
        version =~ @version and directory?(Path.join(root, name)),
        do: name
  end

  defp directory?(path), do: match?({:ok, %{type: :directory}}, File.lstat(path))

  defp finished_at(root, version),
    do: File.lstat!(Path.join([root, version, @complete]), time: :posix).mtime

  defp order(version) do
    [numbers | pre] = String.split(version, "-", parts: 2)
    {numbers |> String.split(".") |> Enum.map(&String.to_integer/1), pre == [], pre}
  end

  # The command line of every process on the machine, or an error when any is unknown.
  defp processes(tries) do
    columns = Enum.flat_map(~w(pid= ppid= stat= args=), &["-o", &1])

    with true <- os() in [:linux, :darwin],
         %{code: 0, stdout: out} <- Devices.run("ps", ["-A", "-ww" | columns]) do
      case command_lines(String.split(out, "\n", trim: true)) do
        :unknown when tries > 1 -> processes(tries - 1)
        :unknown -> {:error, "what some processes run cannot be read"}
        {:ok, lines} -> {:ok, lines}
      end
    else
      false -> {:error, "the running processes cannot be listed on this system"}
      %{code: code} -> {:error, "the running processes cannot be listed (ps exit code #{code})"}
    end
  end

  # `ps` puts the name in brackets for a process whose command line it cannot read (on a Mac
  # in parentheses, which on Linux are a title some processes give themselves). Linux's
  # kernel threads, children of `kthreadd`, and processes that ended have none to read.
  # A list without process 1 hides other processes too.
  defp command_lines(lines) do
    rows =
      Enum.map(
        lines,
        &Regex.run(~r/^\s*(\d+)\s+(\d+)\s+(\S+)\s+(\S.*)$/, &1, capture: :all_but_first)
      )

    kernel = Enum.any?(rows, &match?(["2", _, _, "[kthreadd]"], &1))
    unreadable = if os() == :darwin, do: ~r/^[\[(].*[\])]$/, else: ~r/^\[.*\]$/

    known? = fn
      nil -> false
      [_, _, "Z" <> _, _] -> true
      [pid, ppid, _, _] when kernel and "2" in [pid, ppid] -> true
      [_, _, _, args] -> not (args =~ unreadable)
    end

    if Enum.any?(rows, &match?(["1" | _], &1)) and Enum.all?(rows, known?),
      do: {:ok, Enum.map(rows, &List.last/1)},
      else: :unknown
  end

  defp os, do: elem(Application.get_env(:hal_c2, :os_type, :os.type()), 1)
end
