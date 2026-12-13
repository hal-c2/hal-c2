defmodule HalC2.ProviderLogRetentionPropTest do
  @moduledoc """
  The provider log retention service (`HalC2.ProviderLog.Retention`) against a model, in a
  scratch home: a check removes exactly the logs older than the age limit that nothing wrote
  to since the check before it, and every other log keeps every record written to it. Writes,
  checks, time passing (a log's age set past the limit), restarts (whose first check spares
  nothing), and a write arriving while a check is under way, which the model takes as the
  check and then the write.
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
        HalC2.Prop.start_services([Retention])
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
        {1, {:call, __MODULE__, :restart, []}}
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
  def next_state(state, _result, {:call, _, :restart, []}), do: checked(unspared(state))

  def next_state(state, _result, {:call, _, :write_during_check, [thread, n]}),
    do: state |> checked() |> written(thread, n)

  def postcondition(state, {:call, _, :write, [thread, n]}, records),
    do: records == written(state, thread, n).files[thread].records

  def postcondition(_state, {:call, _, :age, _}, _result), do: true

  def postcondition(state, {:call, _, :check, []}, {removed, kept}),
    do: removed == removable(state) and kept == kept(checked(state))

  def postcondition(state, {:call, _, :restart, []}, kept),
    do: kept == kept(checked(unspared(state)))

  def postcondition(state, {:call, _, :write_during_check, [thread, n]}, {removed, records}) do
    removed == removable(state) and
      records == (state |> checked() |> written(thread, n)).files[thread].records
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

  # A restart forgets what was written since the last check.
  defp unspared(state),
    do: %{state | files: Map.new(state.files, fn {t, file} -> {t, %{file | spared: false}} end)}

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
  Writes record `n` to `thread`'s log once a check has reached the service and before it runs,
  the write queued behind the check; returns the threads whose logs the check removed, and what `thread`'s log holds after both.
  """
  def write_during_check(thread, n) do
    retention = Process.whereis(Retention)
    :erlang.trace(retention, true, [:receive])
    :sys.suspend(retention)
    check = Task.async(&Retention.check/0)

    receive do
      {:trace, ^retention, :receive, {:"$gen_call", _, :check}} -> :ok
    after
      5_000 -> raise "the check never reached the retention service"
    end

    write = Task.async(fn -> ProviderLog.native(thread, JSON.encode!(%{"n" => n})) end)
    path = ProviderLog.path(thread)

    # The write must queue behind the check at the service that owns both; a write that
    # goes around it can land between the check's look at a log and its removal.
    receive do
      {:trace, ^retention, :receive, {:"$gen_call", _, {:append, ^path, _}}} -> :ok
    after
      5_000 -> raise "the write went around the retention service"
    end

    :erlang.trace(retention, false, [:receive])
    :sys.resume(retention)
    removed = Task.await(check)
    :ok = Task.await(write)
    flush_traces()
    {threads(removed), records(thread)}
  end

  @doc "Restarts the service; returns what every log holds after its first check."
  def restart do
    # Its first check is done before the restart returns.
    HalC2.Prop.restart_service(Retention)
    on_disk()
  end

  defp flush_traces do
    receive do
      {:trace, _, _, _} -> flush_traces()
    after
      0 -> :ok
    end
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
