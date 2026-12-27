defmodule HalC2.SecretFiles do
  @moduledoc """
  The private files secrets are handed to an agent's commands in: one file per secret
  under `<data>/secrets/files`, a folder only the user's account can enter, never in a
  project. Each goes 24 hours after it was made.

  A file's name starts with the time it was made (`<unix ms>-<random>`), and that name is
  the only record there is. So a file whose MC stopped before anything else knew of it
  still goes on time, and a restart, a clock change or a missed timer cannot lose one: a
  sweep when the MC starts, and every few minutes while there are files, decides from the
  names. A name that says no usable time is removed at once.

  The value never passes through this process, whose crash would log it: callers write
  their own file (`save/1`).
  """

  use GenServer

  require Logger

  @keep_ms :timer.hours(24)
  # A name from further ahead than this was made under a wrong clock, so it cannot say
  # when the file is due.
  @skew_ms :timer.minutes(5)
  @every_ms :timer.minutes(5)

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Saves `value` exactly as it is to a new file only the user's account can read. `now` is
  the time it counts from, in Unix milliseconds.
  """
  # The name is this module's own; `:exclusive` refuses a file, or a link, already there.
  # sobelow_skip ["Traversal.FileModule"]
  @spec save(binary, integer) ::
          {:ok, %{path: Path.t(), expires_at: String.t()}} | {:error, File.posix() | :not_private}
  def save(value, now \\ System.os_time(:millisecond)) when is_binary(value) do
    random = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    path = Path.join(root(), "#{now}-#{random}")
    # Before the file is there, so no caller can die between the two.
    GenServer.cast(__MODULE__, :made)

    with :ok <- private_root(),
         {:ok, file} <- File.open(path, [:write, :exclusive, :binary, :raw]) do
      written =
        try do
          with :ok <- File.chmod(path, 0o600), do: :file.write(file, value)
        after
          File.close(file)
        end

      case written do
        :ok ->
          {:ok, %{path: path, expires_at: iso(now + @keep_ms)}}

        {:error, reason} ->
          delete(path)
          {:error, reason}
      end
    end
  end

  @doc "Whether `path` is a file of `save/2` that is still there and not due yet."
  @spec live?(term, integer) :: boolean
  def live?(path, now \\ System.os_time(:millisecond)) do
    is_binary(path) and Path.dirname(path) == root() and not due?(Path.basename(path), now) and
      match?({:ok, %{type: :regular}}, File.lstat(path))
  end

  @doc "Removes a file of `save/2`; any other path is left alone."
  # Only a file directly in the MC's own folder.
  # sobelow_skip ["Traversal.FileModule"]
  @spec delete(Path.t()) :: :ok
  def delete(path) do
    with true <- Path.dirname(path) == root(),
         {:error, reason} when reason != :enoent <- File.rm(path),
         do:
           Logger.warning("could not remove a private secret file: #{:file.format_error(reason)}")

    :ok
  end

  @doc "Removes every file that is due at `now` and answers how many are left."
  # Names listed in the MC's own folder; removing one does not follow a link.
  # sobelow_skip ["Traversal.FileModule"]
  @spec sweep(integer) :: non_neg_integer
  def sweep(now \\ System.os_time(:millisecond)) do
    with {:ok, %{type: :directory}} <- File.lstat(root()),
         {:ok, names} <- File.ls(root()) do
      for name <- names, due?(name, now), do: root() |> Path.join(name) |> delete()

      case File.ls(root()) do
        {:ok, left} -> length(left)
        {:error, _} -> 0
      end
    else
      _ -> 0
    end
  end

  @doc "The folder the files are in."
  def root, do: Path.join([HalC2.Paths.data_dir(), "secrets", "files"])

  defp due?(name, now) do
    with [made, _random] <- String.split(name, "-"),
         {made, ""} <- Integer.parse(made) do
      now >= made + @keep_ms or made > now + @skew_ms
    else
      _ -> true
    end
  end

  # A link in the folder's place would take the files somewhere else.
  # Only the MC's own folder, never a path from a caller.
  # sobelow_skip ["Traversal.FileModule"]
  defp private_root do
    HalC2.Paths.mkdir_private!(root())

    case File.lstat(root()) do
      {:ok, %{type: :directory}} -> File.chmod(root(), 0o700)
      _ -> {:error, :not_private}
    end
  rescue
    error in File.Error -> {:error, error.reason}
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  # The state is the next sweep's timer, nil while there is no file.
  @impl true
  def init(nil), do: {:ok, nil, {:continue, :sweep}}

  @impl true
  def handle_continue(:sweep, timer), do: {:noreply, swept(timer)}

  @impl true
  def handle_info(:sweep, _timer), do: {:noreply, swept(nil)}

  @impl true
  def handle_cast(:made, nil), do: {:noreply, wait()}
  def handle_cast(:made, timer), do: {:noreply, timer}

  defp swept(timer) do
    if timer, do: Process.cancel_timer(timer)
    if sweep() > 0, do: wait()
  end

  defp wait, do: Process.send_after(self(), :sweep, @every_ms)
end
