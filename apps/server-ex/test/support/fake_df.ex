defmodule HalC2.Test.FakeDf do
  @moduledoc """
  `df` over drives a test sets, for `HalC2.Drives`. The table outlives a restart of the
  service and is the calling process's, so it goes with the test.
  """

  @kib 1024

  @doc """
  Answers for `df` from now on, with nothing mounted but `drives` (`put/2`), and for the
  clock, which stands still (`pass/1`). The caller puts the settings it returns
  (`:drives_df`, `:drives_mounts` and `:drives_clock`), its own way to restore them.
  """
  def start(drives) do
    :ets.new(__MODULE__, [:named_table, :public, :ordered_set])
    for {mount, drive} <- drives, do: put(mount, drive)
    :ets.insert(__MODULE__, {:clock, 0})

    [
      drives_df: {__MODULE__, :run, []},
      drives_mounts: ["/" | Map.keys(drives)],
      drives_clock: {:ets, :lookup_element, [__MODULE__, :clock, 2]}
    ]
  end

  @doc "Lets `minutes` pass."
  def pass(minutes),
    do: :ets.update_counter(__MODULE__, :clock, :timer.minutes(minutes))

  @doc """
  Sets what is at `mount`: a drive's `{free, total}` in bytes, `:unmounted` for a folder with
  no drive on it, `:gone` for no folder, or `:hung`.
  """
  def put(mount, drive), do: :ets.insert(__MODULE__, {{:mount, mount}, drive})

  @doc "The paths of each run since the last call, in the order they were asked for."
  def runs do
    for {{:run, n}, paths} <- :ets.tab2list(__MODULE__) do
      :ets.delete(__MODULE__, {:run, n})
      paths
    end
  end

  @doc false
  def run(["-Pk", "--" | paths], options) do
    [{"LC_ALL", "C"}] = options[:env]
    :ets.insert(__MODULE__, {{:run, System.unique_integer([:monotonic])}, paths})
    found = Enum.map(paths, &on(&1, mounts()))

    if :hung in found do
      {:error, {:timed_out, "'df' timed out after #{options[:timeout]} ms"}}
    else
      lines = for {mount, {free, total}} <- found, do: line(mount, free, total)
      code = if :gone in found, do: 1, else: 0
      out = Enum.join(["Filesystem 1024-blocks Used Available Capacity Mounted on" | lines], "\n")
      {:ok, %{code: code, stdout: out <> "\n", stderr: ""}}
    end
  end

  defp mounts do
    for {{:mount, mount}, drive} <- :ets.tab2list(__MODULE__), do: {mount, drive}
  end

  # The deepest mount `path` is in; a folder with nothing mounted on it is on the drive
  # around it.
  defp on(path, mounts) do
    mounts
    |> Enum.filter(fn {mount, drive} ->
      drive != :unmounted and HalC2.Workspace.within?(mount, path)
    end)
    |> Enum.max_by(fn {mount, _} -> byte_size(mount) end, fn -> nil end)
    |> case do
      nil -> :gone
      {_mount, drive} when is_atom(drive) -> drive
      found -> found
    end
  end

  defp line(mount, free, total) do
    used = div(total - free, @kib)

    "/dev/fake#{mount} #{div(total, @kib)} #{used} #{div(free, @kib)} #{div(100 * used, div(total, @kib))}% #{mount}"
  end
end
