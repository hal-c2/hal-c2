defmodule HalC2.ProviderLog.Retention do
  @moduledoc """
  Keeps the provider event logs (`HalC2.ProviderLog`) within 14 days and 512 MiB in all.

  Every hour, and when asked with `check/0`, it removes the files older than 14 days, then
  the oldest until the rest fit. A file written since the previous check, or within the
  last hour, is a thread's current log and is spared; one that has not been written since
  falls under the limits like any other, so a finished thread's log is reclaimed without a
  restart.

  Writes never wait on the service and never call it. A write runs inside `writing/2`, which
  counts it in for its log's family (the log and its backups, keyed by the log's path; a
  write may rotate any of them) in a public table, `{family, writers, writes}`, and out again
  after. A check removes files only from a family it has claimed: an atomic swap from no
  writers and the writes it saw when it began to `{:removing, check_pid}`, held across the
  removals it planned in that family. A family with a write under way when the check began
  is left alone, so every write the check did not see began after it, and its claim fails.
  A write that finds its family claimed yields until the claim is gone (a few unlinks in
  the folder it is about to write in) or the claiming process has died, then writes. So no
  check removes a file a write or rotation touched after the check listed it, and none
  touches a family a write is in.

  The table outlives the service: `start_link/1` runs in its supervisor, and the first write
  to find no table makes it and hands it to the root heir (`HalC2.Heir`), so a restarted
  service, its first check included, sees the writes under way and those made while it was
  down. A write that finds neither the table nor the root heir runs uncounted, and no check
  can run then: the root heir starts before anything that runs a provider and stops after
  this service, and a release upgrade from a version without this table loads this code
  while the root heir is running, so the first write after it makes the table before this
  service is added (`HalC2.Upgrade.Tree`). A write the upgrade found under way runs the
  code before it, which counts nowhere: while any process runs that code, a check removes
  nothing.
  """
  use GenServer

  require Logger

  @table __MODULE__
  @every :timer.hours(1)
  @max_age_s 14 * 24 * 3600
  @max_total 512 * 1024 * 1024

  @doc """
  Starts the service, whose first check runs before this returns. `before_removal: fun`
  runs in that check between its plan and its removals; `removing: fun` runs with each
  path whose family the check has claimed, just before it removes it. A test's write lands there.

  Runs in the supervisor, so the writers' table, made here unless a write made it first,
  outlives the service.
  """
  def start_link(opts) do
    :ok = table()
    hooks = {Keyword.get(opts, :before_removal), Keyword.get(opts, :removing)}
    GenServer.start_link(__MODULE__, hooks, name: __MODULE__)
  end

  # Makes the writers' table if it is not there, held by the root heir when one runs (its
  # maker, a write, may end at any time), else by the caller. The heir is named as the
  # table is made, so a maker that ends before handing it over still leaves the table, and
  # every claim in it, with the heir.
  defp table do
    if :ets.whereis(@table) == :undefined do
      heir = HalC2.Heir.option(HalC2.Heir)
      table = :ets.new(@table, [:named_table, :public, :set, write_concurrency: true] ++ heir)
      with [{:heir, pid, _}] <- heir, do: :ets.give_away(table, pid, nil)
    end

    :ok
  rescue
    # Another process made it first.
    ArgumentError -> :ok
  end

  @doc """
  Runs `fun`, which writes `path` (a log, which it may rotate), counted in as one of its
  family's writers, and returns its result. No check removes a file of the family while
  `fun` runs, nor one listed before a write of it. Never calls the service: when neither the
  table nor the root heir is there (the MC is starting or stopping, and nothing removes
  files) `fun` runs uncounted.
  """
  def writing(path, fun) do
    family = family(path)
    counted = count_in(family)

    try do
      fun.()
    after
      if counted, do: count_out(family)
    end
  end

  # The log a file belongs to: itself, or the log it is a backup of (`HalC2.Traces.rotate/3`).
  defp family(path), do: String.replace(path, ~r/\.log\.\d+$/, ".log")

  defp count_in(family) do
    :ets.update_counter(@table, family, [{2, 1}, {3, 1}], {family, 0, 0})
    true
  rescue
    # Not a count: a check holds the family, or there is no table.
    ArgumentError -> claimed(family)
  end

  defp claimed(family) do
    case :ets.lookup(@table, family) do
      [{^family, {:removing, check}, writes} = claim] ->
        if Process.alive?(check) do
          :erlang.yield()
        else
          # The check died holding it: its removals are never coming.
          :ets.select_replace(@table, [{claim, [], [{{family, 0, writes}}]}])
        end

        count_in(family)

      _released ->
        count_in(family)
    end
  rescue
    ArgumentError -> missing(family)
  end

  # No table: make it, unless the MC is not up, and then nothing checks.
  defp missing(family) do
    if Process.whereis(HalC2.Heir) do
      :ok = table()
      count_in(family)
    else
      false
    end
  end

  defp count_out(family) do
    :ets.update_counter(@table, family, {2, -1})
  rescue
    # The table went, and the one there now never counted this write.
    ArgumentError -> :ok
  end

  @doc "Checks the logs now; returns the files removed."
  def check, do: GenServer.call(__MODULE__, :check, 60_000)

  @doc """
  Which of `files` (`{path, modified_s, size}`) to remove at `now_s`: those older than the
  age limit, then the oldest until the rest fit in `max_total`, never one in `spared`.
  """
  def plan(files, now_s, spared, max_age_s \\ @max_age_s, max_total \\ @max_total) do
    {old, kept} =
      Enum.split_with(files, fn {path, modified, _size} ->
        not MapSet.member?(spared, path) and now_s - modified > max_age_s
      end)

    total = kept |> Enum.map(&elem(&1, 2)) |> Enum.sum()

    {excess, _total} =
      kept
      |> Enum.reject(fn {path, _, _} -> MapSet.member?(spared, path) end)
      |> Enum.sort_by(fn {path, modified, _} -> {modified, path} end)
      |> Enum.reduce({[], total}, fn {path, _, size}, {removed, total} ->
        if total > max_total, do: {[path | removed], total - size}, else: {removed, total}
      end)

    Enum.map(old, &elem(&1, 0)) ++ Enum.reverse(excess)
  end

  @impl true
  def init({before_removal, removing}) do
    # Only this service claims families: whatever is claimed now, an earlier one died holding.
    :ets.select_replace(@table, [
      {{:"$1", {:removing, :_}, :"$2"}, [], [{{:"$1", 0, :"$2"}}]}
    ])

    # A folder that cannot be made turns the logs off for this run, not the MC.
    # With it off there is nothing to check, and the folder is already warned about.
    case HalC2.ProviderLog.prepare() do
      :ok ->
        sweep(before_removal || fn -> :ok end, removing)
        Process.send_after(self(), :check, @every)
        {:ok, :on}

      {:error, _reason} ->
        {:ok, :off}
    end
  end

  @impl true
  def handle_call(:check, _from, :off), do: {:reply, [], :off}
  def handle_call(:check, _from, state), do: {:reply, sweep(), state}

  @impl true
  def handle_info(:check, state) do
    sweep()
    Process.send_after(self(), :check, @every)
    {:noreply, state}
  end

  @doc false
  # One check, run by the service. `before_removal` runs between the plan and the removals,
  # `removing` with each path in a claimed family just before it is removed: a test's write
  # lands there.
  def sweep(before_removal \\ fn -> :ok end, removing \\ nil) do
    # Taken before the listing, so the listing shows every write counted here that is done,
    # and a family with one under way is left alone. Only this service claims, so there are
    # only counts. The table it reads is the one it claims in: one made after it never is.
    # A write still in the code before this one (an upgrade's relup purges softly) may
    # count nowhere, and no check removes anything while one could. Once that code is
    # purged, nothing can run it again.
    table = if :code.soft_purge(HalC2.ProviderLog), do: :ets.whereis(@table), else: :undefined
    seen = if table == :undefined, do: [], else: :ets.tab2list(table)
    busy = for {family, writers, _writes} <- seen, writers > 0, into: MapSet.new(), do: family
    writes = Map.new(seen, fn {family, _writers, writes} -> {family, writes} end)
    now = System.os_time(:second)
    listed = listing()

    # What was written up to now is spared this once; written again, it is spared again.
    spared =
      for({path, modified, _size} <- listed, modified >= now - div(@every, 1000), do: path)
      |> MapSet.new()
      |> MapSet.union(for {family, n} <- writes, n > 0, into: MapSet.new(), do: family)

    candidates =
      listed
      |> plan(now, spared)
      |> Enum.reject(&MapSet.member?(busy, family(&1)))

    before_removal.()
    removing = removing || fn _path -> :ok end

    removed =
      candidates
      |> Enum.group_by(&family/1)
      |> Enum.flat_map(fn {family, paths} ->
        remove(table, family, Map.get(writes, family, 0), paths, removing)
      end)

    for {family, n} <- writes, n > 0, do: forget(table, family, n)
    removed
  end

  defp forget(table, family, seen) do
    :ets.update_counter(table, family, {3, -seen})
    # A family nothing writes and no check holds needs no row.
    :ets.select_delete(table, [{{family, 0, 0}, [], [true]}])
  rescue
    ArgumentError -> :ok
  end

  # Removes `paths` of `family` once it holds the family: no write under way, and none since
  # the check began (`seen` writes). Writers wait out the claim, so none starts meanwhile.
  # `paths` come from listing the provider log directory (`listing/0`).
  # sobelow_skip ["Traversal.FileModule"]
  defp remove(table, family, seen, paths, removing) do
    if claim(table, family, seen) do
      try do
        Enum.filter(paths, fn path ->
          removing.(path)
          File.rm(path) == :ok
        end)
      after
        if seen == 0, do: :ets.delete(table, family), else: :ets.insert(table, {family, 0, seen})
      end
    else
      []
    end
  end

  defp claim(:undefined, _family, _seen), do: false

  defp claim(table, family, seen) do
    claim = {:removing, self()}

    (seen == 0 and :ets.insert_new(table, {family, claim, 0})) or
      :ets.select_replace(table, [{{family, 0, seen}, [], [{{family, {:const, claim}, seen}}]}]) ==
        1
  rescue
    ArgumentError -> false
  end

  defp stat(path), do: File.stat(path, time: :posix)

  defp listing do
    dir = HalC2.ProviderLog.dir()

    for name <- File.ls!(dir),
        String.starts_with?(name, "events."),
        path = Path.join(dir, name),
        {:ok, %{type: :regular, mtime: mtime, size: size}} <- [stat(path)],
        do: {path, mtime, size}
  rescue
    error in File.Error ->
      if error.reason != :enoent,
        do: Logger.warning("Failed to check the provider logs: #{Exception.message(error)}")

      []
  end
end
