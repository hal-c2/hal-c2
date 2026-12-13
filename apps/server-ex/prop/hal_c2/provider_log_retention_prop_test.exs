defmodule HalC2.ProviderLogRetentionPropTest do
  @moduledoc """
  The provider log retention service (`HalC2.ProviderLog.Retention`) against a model, in a
  scratch home: a check removes exactly the logs older than the age limit that nothing wrote
  to since the check before it, and every other log keeps every record written to it. Writes,
  checks, time passing (a log's age set past the limit), restarts (which forget nothing
  written), a write landing in a check between its plan and its removals, which that check
  keeps and the next spares, and a write landing between a check's claim on a log and its
  removal, which waits out the removal and starts the log again. Each in a check asked for,
  and in the first check of a restarted service; there the plan-time write is one the
  writers' table could not count, known only from the file itself. Writes never go through
  the service.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderLog
  alias HalC2.ProviderLog.Retention

  @threads ~w(a b c)

  property "a check removes only the old logs not written since the last, and loses no write",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.scratch_home("provider-log-retention")
        HalC2.Prop.put_env(:provider_event_log, true)

        HalC2.Prop.start_services([
          {Retention, before_removal: &restart_write/0, removing: &restart_removing/1}
        ])

        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # files: each thread's log there is, by thread: the records it holds in order, whether it
  # is older than the age limit, and whether it was written since the last check.
  # next: the record the next write appends (unique and rising, shrunk or not).
  def initial_state, do: %{files: %{}, next: 0}

  def command(state) do
    thread = elements(@threads)

    frequency(
      [
        {5, {:call, __MODULE__, :write, [thread, state.next]}},
        {3, {:call, __MODULE__, :check, []}},
        {2, {:call, __MODULE__, :write_during_check, [thread, state.next]}},
        {1, {:call, __MODULE__, :restart, []}},
        {2, {:call, __MODULE__, :write_during_restart, [thread, state.next]}},
        {2, {:call, __MODULE__, :write_during_removal, [thread, state.next]}},
        {2, {:call, __MODULE__, :write_during_restart_removal, [thread, state.next]}}
      ] ++
        if(state.files == %{},
          do: [],
          else: [{4, {:call, __MODULE__, :age, [elements(Map.keys(state.files))]}}]
        )
    )
  end

  def precondition(state, {:call, _, :age, [thread]}), do: Map.has_key?(state.files, thread)
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :write, [thread, n]}), do: written(state, thread, n)

  def next_state(state, _result, {:call, _, :age, [thread]}),
    do: update_in(state.files[thread], &%{&1 | old: true})

  def next_state(state, _result, {:call, _, :check, []}), do: checked(state)
  def next_state(state, _result, {:call, _, :restart, []}), do: checked(state)

  def next_state(state, _result, {:call, _, :write_during_check, [thread, n]}),
    do: during_check(state, thread, n)

  def next_state(state, _result, {:call, _, :write_during_restart, [thread, n]}),
    do: state |> during_check(thread, n) |> unspared(thread)

  def next_state(state, _result, {:call, _, :write_during_removal, [thread, n]}),
    do: state |> checked() |> written(thread, n)

  def next_state(state, _result, {:call, _, :write_during_restart_removal, [thread, n]}),
    do: state |> checked() |> written(thread, n)

  def postcondition(state, {:call, _, :write, [thread, n]}, records),
    do: records == written(state, thread, n).files[thread].records

  def postcondition(_state, {:call, _, :age, _}, _result), do: true

  def postcondition(state, {:call, _, :check, []}, {removed, kept}),
    do: removed == removable(state) and kept == kept(checked(state))

  def postcondition(state, {:call, _, :restart, []}, kept),
    do: kept == kept(checked(state))

  # The check planned without the write, yet removes nothing it wrote to.
  def postcondition(state, {:call, _, :write_during_check, [thread, n]}, {removed, records}) do
    removed == MapSet.delete(removable(state), thread) and
      records == during_check(state, thread, n).files[thread].records
  end

  # The write the restarted service's first check took went uncounted: the file shows it.
  def postcondition(state, {:call, _, :write_during_restart, [thread, n]}, {removed, records}) do
    removed == MapSet.delete(removable(state), thread) and
      records == during_check(state, thread, n).files[thread].records
  end

  # The check removes what it planned to; the write waits out the removal and starts the
  # log again, so it loses nothing.
  def postcondition(state, {:call, _, name, [thread, n]}, {removed, records})
      when name in [:write_during_removal, :write_during_restart_removal] do
    removed == removable(state) and
      records ==
        state
        |> checked()
        |> written(thread, n)
        |> Map.fetch!(:files)
        |> Map.fetch!(thread)
        |> Map.fetch!(:records)
  end

  defp written(state, thread, n) do
    file = Map.get(state.files, thread, %{records: [], old: false, spared: false})
    file = %{file | records: file.records ++ [n], old: false, spared: true}
    %{state | files: Map.put(state.files, thread, file), next: max(state.next, n + 1)}
  end

  defp removable(state),
    do: for({thread, %{old: true, spared: false}} <- state.files, into: MapSet.new(), do: thread)

  defp checked(state) do
    gone = removable(state)

    files =
      for {thread, file} <- state.files,
          not MapSet.member?(gone, thread),
          into: %{},
          do: {thread, %{file | spared: false}}

    %{state | files: files}
  end

  # The write is noted after the check took what to spare, so the next check spares it too.
  defp during_check(state, thread, n) do
    state = state |> written(thread, n) |> checked()
    put_in(state.files[thread].spared, true)
  end

  # A write the table could not count leaves its thread unspared.
  defp unspared(state, thread), do: put_in(state.files[thread].spared, false)

  defp kept(state), do: Map.new(state.files, fn {thread, file} -> {thread, file.records} end)

  # --- commands ---------------------------------------------------------------

  @doc "Writes record `n` to `thread`'s log; returns what the log holds."
  def write(thread, n) do
    :ok = ProviderLog.native(thread, JSON.encode!(%{"type" => "record", "n" => n}))
    records(thread)
  end

  @doc "Sets `thread`'s log older than the age limit, as time passing would."
  def age(thread),
    do: File.touch!(ProviderLog.path(thread), System.os_time(:second) - 15 * 86_400)

  @doc "Checks the logs; returns the threads whose logs were removed and what every other holds."
  def check do
    removed = Retention.check()
    {threads(removed), on_disk()}
  end

  @doc """
  Runs a check that writes record `n` to `thread`'s log between its plan and its removals;
  returns the threads whose logs the check removed, and what `thread`'s log holds after.
  """
  def write_during_check(thread, n) do
    write = fn -> :ok = ProviderLog.native(thread, JSON.encode!(%{"n" => n})) end
    removed = Retention.sweep(write)
    {threads(removed), records(thread)}
  end

  @doc """
  Restarts the service, its first check writing record `n` to `thread`'s log between its
  plan and its removals, as a write that ran while the service was down and so noted
  nothing; returns the threads whose logs that check removed, and what `thread`'s log holds.
  """
  def write_during_restart(thread, n) do
    before = on_disk()
    :persistent_term.put({__MODULE__, :restart_write}, {thread, n, self()})
    # Its first check is done before the restart returns.
    HalC2.Prop.restart_service(Retention)
    :persistent_term.erase({__MODULE__, :restart_write})

    receive do
      :restart_wrote -> :ok
    after
      0 -> raise "the restarted service's first check took no write"
    end

    removed = MapSet.new(Map.keys(before)) |> MapSet.difference(MapSet.new(Map.keys(on_disk())))
    {removed, records(thread)}
  end

  @doc false
  # Runs in the restarted service's first check, between its plan and its removals.
  def restart_write do
    case :persistent_term.get({__MODULE__, :restart_write}, nil) do
      {thread, n, test} ->
        :ok = ProviderLog.native(thread, JSON.encode!(%{"n" => n}))
        # Noted nowhere: the table it would note in did not exist when it began.
        :ets.delete(Retention, ProviderLog.path(thread))
        send(test, :restart_wrote)

      nil ->
        :ok
    end
  end

  @doc """
  Runs a check that, once it has claimed `thread`'s log for removal, starts a write of
  record `n` to it; returns the threads whose logs the check removed, and what `thread`'s
  log holds once the write is done. A check that does not remove that log takes the write
  after it.
  """
  def write_during_removal(thread, n) do
    path = ProviderLog.path(thread)

    removing = fn
      ^path -> Process.put({__MODULE__, :held}, held_write(thread, n))
      _other -> :ok
    end

    removed = threads(Retention.sweep(fn -> :ok end, removing))
    finish_write(Process.delete({__MODULE__, :held}), thread, n)
    {removed, records(thread)}
  end

  @doc """
  Restarts the service, its first check starting a write of record `n` to `thread`'s log
  once it has claimed it for removal; returns the threads whose logs that check removed,
  and what `thread`'s log holds once the write is done.
  """
  def write_during_restart_removal(thread, n) do
    before = on_disk()
    :persistent_term.put({__MODULE__, :restart_removing}, {thread, n, self()})
    HalC2.Prop.restart_service(Retention)
    :persistent_term.erase({__MODULE__, :restart_removing})

    writer =
      receive do
        {:restart_held, writer} -> writer
      after
        0 -> nil
      end

    finish_write(writer, thread, n)
    gone = MapSet.new(Map.keys(before)) |> MapSet.difference(MapSet.new(Map.keys(on_disk())))
    removed = if writer, do: MapSet.put(gone, thread), else: gone
    {removed, records(thread)}
  end

  @doc false
  # Runs in the restarted service's first check, with each path it claimed.
  def restart_removing(path) do
    case :persistent_term.get({__MODULE__, :restart_removing}, nil) do
      {thread, n, test} ->
        if path == ProviderLog.path(thread),
          do: send(test, {:restart_held, held_write(thread, n)})

      nil ->
        :ok
    end

    :ok
  end

  # Starts a write of record `n` to `thread`'s log in a process of its own; returns once it
  # is done or waiting out a check's claim on the log.
  defp held_write(thread, n) do
    writer = spawn(fn -> :ok = ProviderLog.native(thread, JSON.encode!(%{"n" => n})) end)
    await_done_or_held(writer)
    writer
  end

  defp await_done_or_held(writer) do
    case Process.info(writer, :current_stacktrace) do
      {:current_stacktrace, stack} ->
        unless Enum.any?(stack, &match?({Retention, f, _, _} when f in [:count_in, :claimed], &1)) do
          :erlang.yield()
          await_done_or_held(writer)
        end

      nil ->
        :ok
    end
  end

  # Waits for the held write to finish, or writes now when no check held one.
  defp finish_write(nil, thread, n),
    do: :ok = ProviderLog.native(thread, JSON.encode!(%{"n" => n}))

  defp finish_write(writer, _thread, _n) do
    ref = Process.monitor(writer)

    receive do
      {:DOWN, ^ref, :process, ^writer, reason} ->
        if reason not in [:normal, :noproc], do: raise("the write failed: #{inspect(reason)}")
    end

    :ok
  end

  @doc "Restarts the service; returns what every log holds after its first check."
  def restart do
    # Its first check is done before the restart returns.
    HalC2.Prop.restart_service(Retention)
    on_disk()
  end

  defp threads(paths) do
    by_path = Map.new(@threads, &{ProviderLog.path(&1), &1})
    MapSet.new(paths, &Map.fetch!(by_path, &1))
  end

  defp on_disk do
    for thread <- @threads, File.exists?(ProviderLog.path(thread)), into: %{} do
      {thread, records(thread)}
    end
  end

  defp records(thread) do
    case File.read(ProviderLog.path(thread)) do
      {:ok, text} ->
        for line <- String.split(text, "\n", trim: true) do
          [_, json] = Regex.run(~r/^\[[^\]]+\] NTIVE: (.*)$/, line)
          JSON.decode!(json)["n"]
        end

      {:error, :enoent} ->
        []
    end
  end
end
