defmodule HalC2.Checkpoint.Restores do
  @moduledoc """
  The checkouts a restore is putting files back in right now, so a turn starting in
  one of them waits for the restore instead of working on files about to change
  under it (upstream #23671).

  Checkouts are compared by real path, and one inside another counts as the same: a
  thread reaching the checkout through a symlink, a parent folder or a folder inside it
  waits too. A rollback `hold/2`s its checkout from the restore through the provider's
  rewind, and each `HalC2.Checkpoint.restore/2` holds it for the guard that stops its
  git; a turn `await/1`s its own before its provider starts. A hold ends when its
  function returns or raises, or when its owner dies, so a failed or killed restore
  never leaves a turn waiting, and a restore whose caller was killed holds on until
  its guard has stopped the git still writing files.
  """

  use GenServer

  @doc false
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Runs `fun` with `cwd` held: turns starting in an overlapping checkout wait until it
  returns, or until `owner` dies if `fun` never returns (its caller killed). With no
  registry running (an MC without one, a test) `fun` runs as it is; a registry that goes
  away as the hold starts (restarting) could not hold it, so `fun` does not run and the
  restore fails saying so, rather than change files under a turn that would not wait.
  """
  @spec hold(Path.t(), (-> result), pid) :: result | {:error, String.t()} when result: var
  def hold(cwd, fun, owner \\ self()) do
    case register(cwd, owner) do
      nil ->
        fun.()

      :restarting ->
        {:error,
         "the checkout could not be marked as being restored (the registry was restarting); try again"}

      {server, ref} ->
        try do
          fun.()
        after
          GenServer.cast(server, {:release, ref})
        end
    end
  end

  defp register(cwd, owner) do
    with server when is_pid(server) <- Process.whereis(__MODULE__),
         do: {server, GenServer.call(server, {:hold, real(cwd), owner})}
  catch
    :exit, _ -> :restarting
  end

  @doc """
  Returns once no restore holds a checkout overlapping `cwd`. A turn that has to wait
  emits `[:hal_c2, :checkpoint, :restore_wait]` with the `path` it waits on; each hold
  that ends emits `[:hal_c2, :checkpoint, :restore_released]` with its `path`, once the
  turns it no longer blocks are on their way. A registry that goes away holds nothing.
  """
  @spec await(Path.t() | nil) :: :ok
  def await(nil), do: :ok

  def await(cwd) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      server -> GenServer.call(server, {:await, real(cwd)}, :infinity)
    end
  catch
    :exit, _ -> :ok
  end

  @doc "Whether one of two real paths is the other or a folder inside it."
  @spec overlap?(Path.t(), Path.t()) :: boolean
  def overlap?(a, b), do: a == b or inside?(a, b) or inside?(b, a)

  defp inside?(path, dir), do: String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")

  @doc """
  `path` with its symlinks resolved (macOS temp paths go through /var -> /private/var).
  Components resolve in order as realpath(3) does: a link first, then a `..` after it
  steps out of where the link led.
  """
  @spec real(Path.t()) :: Path.t()
  def real(path), do: path |> Path.absname() |> Path.split() |> walk("/", 40)

  # `hops` is one budget for the whole path, spent on each link followed, so a cycle
  # ends the way the kernel's ELOOP does and links naming links cost one hop each; a
  # link left once it runs out is taken as a folder.
  defp walk([], dir, _hops), do: dir
  defp walk(["/" | rest], _dir, hops), do: walk(rest, "/", hops)
  defp walk(["." | rest], dir, hops), do: walk(rest, dir, hops)
  defp walk([".." | rest], dir, hops), do: walk(rest, Path.dirname(dir), hops)

  defp walk([part | rest], dir, hops) do
    next = Path.join(dir, part)

    case hops > 0 and :file.read_link_all(next) do
      {:ok, target} -> walk(Path.split(to_string(target)) ++ rest, dir, hops - 1)
      _ -> walk(rest, next, hops)
    end
  end

  @impl true
  def init(nil), do: {:ok, %{holds: %{}, waiters: []}}

  @impl true
  def handle_call({:hold, path, pid}, _from, state) do
    ref = Process.monitor(pid)
    {:reply, ref, put_in(state.holds[ref], path)}
  end

  def handle_call({:await, path}, from, state) do
    if held?(state, path) do
      :telemetry.execute([:hal_c2, :checkpoint, :restore_wait], %{}, %{path: path})
      {:noreply, %{state | waiters: [{from, path} | state.waiters]}}
    else
      {:reply, :ok, state}
    end
  end

  @impl true
  def handle_cast({:release, ref}, state) do
    Process.demonitor(ref, [:flush])
    {:noreply, release(state, ref)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, release(state, ref)}

  defp release(state, ref) do
    case Map.pop(state.holds, ref) do
      {nil, _} ->
        state

      {held, holds} ->
        state = %{state | holds: holds}

        {free, waiting} =
          Enum.split_with(state.waiters, fn {_from, path} -> not held?(state, path) end)

        for {from, _path} <- free, do: GenServer.reply(from, :ok)
        :telemetry.execute([:hal_c2, :checkpoint, :restore_released], %{}, %{path: held})
        %{state | waiters: waiting}
    end
  end

  defp held?(state, path), do: Enum.any?(Map.values(state.holds), &overlap?(&1, path))
end
