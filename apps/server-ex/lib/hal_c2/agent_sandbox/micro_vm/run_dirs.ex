defmodule HalC2.AgentSandbox.MicroVM.RunDirs do
  @moduledoc """
  The private folder each microVM launch runs in, and the sweep that removes those whose
  launch is over (hal-c2#4066). A launcher removes its own folder when it ends by itself;
  one that is killed, or never starts, cannot, and its folder can hold the launch request
  with the agent's whole environment.

  The sweep runs when the MC starts, for what an earlier one left, and every half minute
  while there are folders. The age of a folder says nothing about its launch, since a
  durable launcher outlives the MC that started it. A folder goes only when all of this
  holds:

    * Nothing in it changed for a minute. A launch is started right after its folder is
      made, so one that has not started by then never will.
    * No process holds a lock on it. A launcher takes an `flock` on the folder itself
      before it reads the request, and the system drops it with the launcher.
    * No process names it in its arguments. That covers a launch still on its way through
      `systemd-run` or a shell, and a launcher from a release that took no lock.

  Whatever cannot be read counts as in use. Only a folder shaped like one of ours, that
  belongs to this user and lies directly in the MC's own root, is ever removed; anything
  else there stays, with one warning. A folder that could not be removed is logged once
  and tried again by the next sweep. No log names anything from a request.

  Each removal ends in `[:hal_c2, :agent_microvm, :removed]` with the folder's `dir`.
  """

  use GenServer

  require Logger

  @unstarted_s 60
  @every_ms 30_000

  @doc false
  # `every_ms` is the time between sweeps.
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Makes a new private folder for a launch, which the sweep removes once it is over."
  @spec make() :: {:ok, Path.t()} | {:error, String.t()}
  def make do
    dir = Path.join(root(), Base.encode16(:crypto.strong_rand_bytes(8), case: :lower))
    # Before the folder is there, so no caller can die between the two.
    GenServer.cast(__MODULE__, :made)
    HalC2.Paths.mkdir_private!(dir)
    {:ok, dir}
  rescue
    error in File.Error -> {:error, Exception.message(error)}
  end

  @doc "Removes the folder of a launch that will not start."
  # `dir` is one `make/0` answered.
  # sobelow_skip ["Traversal.FileModule"]
  @spec remove(Path.t()) :: :ok
  def remove(dir) do
    with {:error, reason, _} <- File.rm_rf(dir), do: Logger.warning(failed("remove", dir, reason))
    :ok
  end

  # `warned` is what the log was told; `timer` the next sweep's, nil while there is
  # nothing to wait for.
  @impl true
  def init(opts) do
    every_ms = Keyword.get(opts, :every_ms, @every_ms)
    {:ok, %{every_ms: every_ms, warned: MapSet.new(), timer: nil}, {:continue, :sweep}}
  end

  @impl true
  def handle_continue(:sweep, state), do: {:noreply, sweep(state)}

  @impl true
  def handle_info(:sweep, state), do: {:noreply, sweep(state)}

  @impl true
  def handle_cast(:made, state), do: {:noreply, wait(state)}

  defp wait(%{timer: nil} = state),
    do: %{state | timer: Process.send_after(self(), :sweep, state.every_ms)}

  defp wait(state), do: state

  defp sweep(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    state = %{state | timer: nil}
    results = sweep_root()
    said = MapSet.new(for {:warn, message} <- results, do: message)
    for message <- MapSet.difference(said, state.warned), do: Logger.warning(message)

    for {:removed, dir} <- results,
        do: :telemetry.execute([:hal_c2, :agent_microvm, :removed], %{}, %{dir: dir})

    state = update_in(state.warned, &MapSet.union(&1, said))
    if Enum.any?(results, &(elem(&1, 0) == :kept)), do: wait(state), else: state
  end

  # `{:kept, dir}` for each folder of a launch still there, `{:removed, dir}` for each
  # removed and `{:warn, message}` for whatever else the log should tell.
  defp sweep_root do
    root = root()

    case File.lstat(root) do
      {:ok, stat} ->
        if own_dir?(stat), do: sweep_entries(root), else: [not_ours(root)]

      {:error, :enoent} ->
        []

      {:error, reason} ->
        [{:warn, failed("read", root, reason)}]
    end
  rescue
    # An MC, and an agent, start without this.
    error ->
      [{:warn, "could not look for left microVM run folders: #{Exception.message(error)}"}]
  end

  # The root is the MC's own, checked by `sweep_root/0`.
  # sobelow_skip ["Traversal.FileModule"]
  defp sweep_entries(root) do
    case File.ls(root) do
      {:ok, names} ->
        {old, results} =
          names |> Enum.map(&entry(root, &1)) |> Enum.split_with(&(elem(&1, 0) == :old))

        results ++ remove_left(old)

      {:error, reason} ->
        [{:warn, failed("read", root, reason)}]
    end
  end

  # A name listed in the MC's own root, looked at without following a link.
  # sobelow_skip ["Traversal.FileModule"]
  defp entry(root, name) do
    path = Path.join(root, name)

    case File.lstat(path, time: :posix) do
      {:ok, stat} ->
        cond do
          not (name =~ ~r/\A[0-9a-f]{16}\z/ and own_dir?(stat)) -> not_ours(path)
          stat.mtime > System.os_time(:second) - @unstarted_s -> {:kept, path}
          true -> {:old, path, stat.inode}
        end

      {:error, :enoent} ->
        {:gone, path}

      {:error, reason} ->
        {:warn, failed("read", path, reason)}
    end
  end

  # The locks are read before the arguments: a launcher takes its lock while its arguments
  # already name the folder.
  defp remove_left(old) do
    locked = if old == [], do: MapSet.new(), else: locked()

    {held, free} =
      Enum.split_with(old, fn {:old, _dir, inode} -> locked == :unknown or inode in locked end)

    named = if free == [], do: "", else: arguments()

    for({:old, dir, _inode} <- held, do: {:kept, dir}) ++
      Enum.flat_map(free, fn {:old, dir, _inode} ->
        # Its name alone: no two folders share one, and the root can be spelled two ways.
        if named == :unknown or String.contains?(named, Path.basename(dir)),
          do: [{:kept, dir}],
          else: remove_dir(dir)
      end)
  end

  # `entry/2` saw a folder of our own here. A link in it goes, not what it names.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove_dir(dir) do
    case File.rm_rf(dir) do
      {:ok, _} -> [{:removed, dir}]
      # Kept, so the next sweep tries again.
      {:error, reason, _} -> [{:kept, dir}, {:warn, failed("remove", dir, reason)}]
    end
  end

  # The inodes `flock`s are held on, on any device: a number shared with another file
  # system keeps a folder a while longer.
  defp locked do
    case File.read("/proc/locks") do
      {:ok, text} ->
        for [inode] <-
              Regex.scan(~r/^\d+: FLOCK .*? [0-9a-f]+:[0-9a-f]+:(\d+) /m, text,
                capture: :all_but_first
              ),
            into: MapSet.new(),
            do: String.to_integer(inode)

      {:error, _} ->
        :unknown
    end
  end

  # The arguments of every process, in one binary; one that ended meanwhile has none.
  # Entries of `/proc` named by a process id.
  # sobelow_skip ["Traversal.FileModule"]
  defp arguments do
    pids = for name <- File.ls!("/proc"), name =~ ~r/\A\d+\z/, do: name

    Enum.reduce_while(pids, "", fn pid, read ->
      case File.read(Path.join(["/proc", pid, "cmdline"])) do
        {:ok, text} -> {:cont, <<read::binary, text::binary, 0>>}
        {:error, reason} when reason in [:enoent, :esrch] -> {:cont, read}
        {:error, _} -> {:halt, :unknown}
      end
    end)
  end

  defp not_ours(path),
    do: {:warn, "left #{path} alone: it is not a microVM run folder of this user"}

  defp failed(what, path, reason),
    do: "could not #{what} #{path}, a microVM run folder: #{:file.format_error(reason)}"

  # The user this MC runs as owns its own entry in `/proc`.
  defp own_dir?(stat),
    do: stat.type == :directory and match?({:ok, %{uid: uid}} when uid == stat.uid, me())

  defp me, do: File.stat("/proc/self")

  # Per data directory, so two MCs of one user never share a root.
  defp root do
    Application.get_env(:hal_c2, :agent_microvm, [])[:run_dir] ||
      Path.join(
        System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!(),
        "hal-c2-mv-" <> hash(HalC2.Paths.data_dir(), 6)
      )
  end

  defp hash(text, size),
    do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower) |> binary_part(0, size)
end
