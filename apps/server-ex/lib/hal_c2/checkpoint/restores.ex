defmodule HalC2.Checkpoint.Restores do
  @moduledoc """
  The checkouts a rollback is putting files back in right now, so a turn starting in
  one of them waits for the restore instead of working on files about to change
  under it (upstream #23671).

  Checkouts are compared by real path, and one inside another counts as the same: a
  thread reaching the checkout through a symlink, a parent folder or a folder inside it
  waits too. A rollback `hold/2`s its checkout while it restores; a turn `await/1`s its
  own before its provider starts. A hold ends when its function returns or raises, or
  when the process holding it dies, so a failed or killed restore never leaves a turn
  waiting.
  """

  use GenServer

  @doc false
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Runs `fun` with `cwd` held: turns starting in an overlapping checkout wait until it
  returns.
  """
  @spec hold(Path.t(), (-> result)) :: result when result: var
  def hold(cwd, fun) do
    case Process.whereis(__MODULE__) do
      nil ->
        fun.()

      server ->
        ref = GenServer.call(server, {:hold, real(cwd), self()})

        try do
          fun.()
        after
          GenServer.cast(server, {:release, ref})
        end
    end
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

  @doc "`path` with its symlinks resolved (macOS temp paths go through /var -> /private/var)."
  @spec real(Path.t()) :: Path.t()
  def real(path), do: real(path, 40)

  # A link's target is resolved in turn (it may itself pass through links); `hops` bounds
  # a cycle the way the kernel's ELOOP does.
  defp real(path, hops) do
    path
    |> Path.expand()
    |> Path.split()
    |> Enum.reduce("/", fn part, dir ->
      next = Path.join(dir, part)

      case hops > 0 and :file.read_link_all(next) do
        {:ok, target} -> real(Path.expand(to_string(target), dir), hops - 1)
        _ -> next
      end
    end)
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
