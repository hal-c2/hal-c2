defmodule HalC2.ProviderLogRetentionPropTest do
  @moduledoc """
  The provider log retention service (`HalC2.ProviderLog.Retention`) against a model, in a
  scratch home: a check removes exactly the files older than the age limit, never a log
  written to since the check before it, and every other file keeps every record written to
  it. A thread's log has backups: a log grown past its rotation size moves to `.1` on its
  next write (and `.1` to `.2`, and so on). Writes, growth, checks, time passing (a log's or
  its backups' age set past the limit), restarts (which forget nothing written), a write
  landing in a check between its plan and its removals, which that check keeps (with its
  family) and the next spares, a write (and so a rotation) landing between a check's claim
  on a log's family and its removal of any file in it, which waits out the removals, each
  in a check asked for and in the first check of a restarted service, and a write that
  began before the writers' table existed (the MC starting, or upgrading from a release
  without it) still under way when the service starts. Writes never go through the service.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ProviderLog
  alias HalC2.ProviderLog.Retention

  @threads ~w(a b c)
  # What a log rotates at (`HalC2.ProviderLog`).
  @rotate_at 10 * 1024 * 1024

  property "a check removes only the old files not written since the last, and loses no write",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("provider-log-retention")
            HalC2.Prop.put_env(:provider_event_log, true)

            HalC2.Prop.start_services([
              HalC2.Heir,
              {Retention, removing: &restart_removing/1}
            ])

            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # files: each thread's family by thread. Its log (nil once removed): the records it holds
  # in order, whether it is older than the age limit, whether it was written since the last
  # check, and whether it has grown past the rotation size. Its backups by number: their
  # records and whether they are older than the age limit.
  # next: the record the next write appends (unique and rising, shrunk or not).
  def initial_state, do: %{files: %{}, next: 0}

  def command(state) do
    thread = elements(@threads)
    logs = for {thread, %{log: log}} when log != nil <- state.files, do: thread
    backed = for {thread, %{backups: b}} when b != %{} <- state.files, do: thread

    frequency(
      [
        {5, {:call, __MODULE__, :write, [thread, state.next]}},
        {3, {:call, __MODULE__, :check, []}},
        {2, {:call, __MODULE__, :write_during_check, [thread, state.next]}},
        {1, {:call, __MODULE__, :restart, []}},
        {3, {:call, __MODULE__, :write_during_removal, [thread, state.next]}},
        {2, {:call, __MODULE__, :write_during_restart_removal, [thread, state.next]}},
        {2, {:call, __MODULE__, :write_across_upgrade, [thread, state.next]}}
      ] ++
        if(logs == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :age, [elements(logs)]}},
            {3, {:call, __MODULE__, :grow, [elements(logs)]}}
          ]
        ) ++
        if(backed == [],
          do: [],
          else: [{3, {:call, __MODULE__, :age_backups, [elements(backed)]}}]
        )
    )
  end

  def precondition(state, {:call, _, name, [thread]}) when name in [:age, :grow],
    do: get_in(state.files, [thread, :log]) != nil

  def precondition(state, {:call, _, :age_backups, [thread]}),
    do: Map.get(state.files, thread, %{backups: %{}}).backups != %{}

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :write, [thread, n]}), do: written(state, thread, n)

  def next_state(state, _result, {:call, _, :age, [thread]}),
    do: update_in(state.files[thread].log, &%{&1 | old: true})

  def next_state(state, _result, {:call, _, :grow, [thread]}),
    do: update_in(state.files[thread].log, &%{&1 | old: false, big: true})

  def next_state(state, _result, {:call, _, :age_backups, [thread]}) do
    update_in(state.files[thread].backups, fn backups ->
      Map.new(backups, fn {k, backup} -> {k, %{backup | old: true}} end)
    end)
  end

  def next_state(state, _result, {:call, _, name, []}) when name in [:check, :restart],
    do: checked(state)

  # The write lands within the check, which leaves the whole family alone.
  def next_state(state, _result, {:call, _, :write_during_check, [thread, n]}),
    do: state |> checked(thread) |> written(thread, n)

  # A new table has noted nothing.
  def next_state(state, _result, {:call, _, :write_across_upgrade, [thread, n]}),
    do: state |> unspared() |> checked(thread) |> written(thread, n)

  # The write waits out the removals, then writes (and rotates) what is left.
  def next_state(state, _result, {:call, _, name, [thread, n]})
      when name in [:write_during_removal, :write_during_restart_removal],
      do: state |> checked() |> written(thread, n)

  def postcondition(state, {:call, _, :write, [thread, n]}, family),
    do: family == kept(written(state, thread, n), thread)

  def postcondition(_state, {:call, _, name, _}, _result)
      when name in [:age, :grow, :age_backups],
      do: true

  def postcondition(state, {:call, _, :check, []}, {removed, kept}),
    do: removed == removable(state) and kept == kept(checked(state))

  def postcondition(state, {:call, _, :restart, []}, kept),
    do: kept == kept(checked(state))

  # The check planned without the write, yet removes nothing of its family.
  def postcondition(state, {:call, _, :write_during_check, [thread, n]}, {removed, kept}),
    do:
      removed == removable(state, thread) and
        kept == kept(checked(state, thread) |> written(thread, n))

  def postcondition(state, {:call, _, :write_across_upgrade, [thread, n]}, {removed, kept}) do
    state = unspared(state)

    removed == removable(state, thread) and
      kept == kept(checked(state, thread) |> written(thread, n))
  end

  # The check removes what it planned to; the write waits out the removals, so neither it
  # nor the rotation it makes loses anything.
  def postcondition(state, {:call, _, name, [thread, n]}, {removed, kept})
      when name in [:write_during_removal, :write_during_restart_removal] do
    removed == removable(state) and kept == kept(state |> checked() |> written(thread, n))
  end

  defp written(state, thread, n) do
    family = Map.get(state.files, thread, %{log: nil, backups: %{}})

    family =
      case family.log do
        %{big: true} = log -> rotated(family, log)
        _ -> family
      end

    log = family.log || %{records: [], old: false, spared: false, big: false}
    log = %{log | records: log.records ++ [n], old: false, spared: true}

    %{
      state
      | files: Map.put(state.files, thread, %{family | log: log}),
        next: max(state.next, n + 1)
    }
  end

  # `HalC2.Traces.rotate/3`: the ninth backup goes, the rest move up one, the log becomes
  # the first.
  defp rotated(family, log) do
    backups =
      for {k, backup} <- family.backups,
          k < 9,
          into: %{1 => Map.take(log, [:records, :old])},
          do: {k + 1, backup}

    %{family | log: nil, backups: backups}
  end

  # What a check removes, but none of `spared_thread`'s family.
  defp removable(state, spared_thread \\ nil) do
    for {thread, family} <- state.files,
        thread != spared_thread,
        {k, file} <- family_files(family),
        file.old and not Map.get(file, :spared, false),
        into: MapSet.new(),
        do: {thread, k}
  end

  defp family_files(family) do
    log = if family.log, do: [{0, family.log}], else: []
    log ++ Enum.to_list(family.backups)
  end

  defp checked(state, spared_thread \\ nil) do
    gone = removable(state, spared_thread)

    files =
      for {thread, family} <- state.files, into: %{} do
        log =
          cond do
            family.log == nil -> nil
            MapSet.member?(gone, {thread, 0}) -> nil
            true -> %{family.log | spared: false}
          end

        backups = Map.reject(family.backups, fn {k, _} -> MapSet.member?(gone, {thread, k}) end)
        {thread, %{log: log, backups: backups}}
      end
      |> Map.reject(fn {_thread, family} -> family.log == nil and family.backups == %{} end)

    %{state | files: files}
  end

  defp unspared(state) do
    files =
      Map.new(state.files, fn
        {thread, %{log: nil} = family} -> {thread, family}
        {thread, family} -> {thread, put_in(family.log.spared, false)}
      end)

    %{state | files: files}
  end

  defp kept(state) do
    for {thread, family} <- state.files, {k, file} <- family_files(family), into: %{} do
      {{thread, k}, file.records}
    end
  end

  defp kept(state, thread), do: Map.filter(kept(state), fn {{t, _}, _} -> t == thread end)

  # --- commands ---------------------------------------------------------------

  @doc "Writes record `n` to `thread`'s log; returns what its family holds."
  def write(thread, n) do
    :ok = ProviderLog.native(thread, JSON.encode!(%{"type" => "record", "n" => n}))
    Map.filter(on_disk(), fn {{t, _}, _} -> t == thread end)
  end

  @doc "Sets `thread`'s log older than the age limit, as time passing would."
  def age(thread), do: File.touch!(ProviderLog.path(thread), old())

  @doc "Sets every backup of `thread`'s log older than the age limit."
  def age_backups(thread) do
    for {{^thread, k}, _} <- on_disk(), k > 0, do: File.touch!(path(thread, k), old())
    :ok
  end

  defp old, do: System.os_time(:second) - 15 * 86_400

  @doc "Grows `thread`'s log past the rotation size (a sparse file), written just now."
  def grow(thread) do
    path = ProviderLog.path(thread)
    {:ok, file} = :file.open(path, [:read, :write, :raw])
    {:ok, _} = :file.position(file, @rotate_at)
    :ok = :file.truncate(file)
    :ok = :file.close(file)
    File.touch!(path)
  end

  @doc "Checks the logs; returns the files removed and what every other holds."
  def check do
    removed = Retention.check()
    {files(removed), on_disk()}
  end

  @doc """
  Runs a check that writes record `n` to `thread`'s log between its plan and its removals;
  returns the files the check removed, and what every file holds after.
  """
  def write_during_check(thread, n) do
    write = fn -> :ok = ProviderLog.native(thread, JSON.encode!(%{"n" => n})) end
    removed = Retention.sweep(write)
    {files(removed), on_disk()}
  end

  @doc """
  Runs a check that, once it has claimed `thread`'s family and is about to remove a file of
  it, starts a write of record `n` to its log (rotating it when it has grown); returns the
  files the check removed, and what every file holds once the write is done. A check that
  removes nothing of that family takes the write after it.
  """
  def write_during_removal(thread, n) do
    removing = fn path ->
      if family(path) == ProviderLog.path(thread) and
           Process.get({__MODULE__, :held}) == nil,
         do: Process.put({__MODULE__, :held}, held_write(thread, n))

      :ok
    end

    removed = files(Retention.sweep(fn -> :ok end, removing))
    finish_write(Process.delete({__MODULE__, :held}), thread, n)
    {removed, on_disk()}
  end

  @doc """
  Restarts the service, its first check starting a write of record `n` to `thread`'s log
  once it has claimed its family and is about to remove a file of it; returns the files
  that check removed, and what every file holds once the write is done.
  """
  def write_during_restart_removal(thread, n) do
    :persistent_term.put({__MODULE__, :restart}, {self(), {thread, n}})
    HalC2.Prop.restart_service(Retention)
    :persistent_term.erase({__MODULE__, :restart})
    {removed, writer} = restart_removals(MapSet.new(), nil)
    finish_write(writer, thread, n)
    {removed, on_disk()}
  end

  @doc """
  Stops the service and drops the writers' table, as before an upgrade from a release
  without it (or the MC starting), then starts a write to `thread`'s log, and starts the
  service while the write is under way, which then appends record `n`. Returns the files
  the service's first check removed, and what every file holds once the write is done.
  """
  def write_across_upgrade(thread, n) do
    HalC2.Prop.stop_service(Retention)
    if :ets.whereis(Retention) != :undefined, do: :ets.delete(Retention)
    test = self()

    writer =
      spawn(fn ->
        Retention.writing(ProviderLog.path(thread), fn ->
          send(test, {:under_way, self()})

          receive do
            :go -> :ok = ProviderLog.native(thread, JSON.encode!(%{"n" => n}))
          end
        end)
      end)

    receive do
      {:under_way, ^writer} -> :ok
    end

    :persistent_term.put({__MODULE__, :restart}, {self(), nil})
    HalC2.Prop.start_service(Retention)
    :persistent_term.erase({__MODULE__, :restart})
    {removed, nil} = restart_removals(MapSet.new(), nil)
    send(writer, :go)
    finish_write(writer, thread, n)
    {removed, on_disk()}
  end

  # What the restarted service's first check removed, and the write it held, if any.
  defp restart_removals(removed, writer) do
    receive do
      {:restart_removing, path} -> restart_removals(MapSet.union(removed, files([path])), writer)
      {:restart_held, held} -> restart_removals(removed, held)
    after
      0 -> {removed, writer}
    end
  end

  @doc false
  # Runs in the restarted service's first check, with each path whose family it claimed,
  # just before it removes it.
  def restart_removing(path) do
    case :persistent_term.get({__MODULE__, :restart}, nil) do
      {test, hold} ->
        send(test, {:restart_removing, path})

        with {thread, n} <- hold,
             true <- family(path) == ProviderLog.path(thread),
             nil <- Process.get({__MODULE__, :held}) do
          Process.put({__MODULE__, :held}, true)
          send(test, {:restart_held, held_write(thread, n)})
        end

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

  @doc "Restarts the service; returns what every file holds after its first check."
  def restart do
    # Its first check is done before the restart returns.
    HalC2.Prop.restart_service(Retention)
    on_disk()
  end

  defp family(path), do: String.replace(path, ~r/\.log\.\d+$/, ".log")

  defp path(thread, 0), do: ProviderLog.path(thread)
  defp path(thread, k), do: ProviderLog.path(thread) <> ".#{k}"

  defp files(paths) do
    by_path = for t <- @threads, k <- 0..10, into: %{}, do: {path(t, k), {t, k}}
    MapSet.new(paths, &Map.fetch!(by_path, &1))
  end

  defp on_disk do
    for thread <- @threads, k <- 0..10, File.exists?(path(thread, k)), into: %{} do
      {{thread, k}, records(path(thread, k))}
    end
  end

  # The records at the start of a file; a grown file is zeros after them.
  defp records(path) do
    {:ok, file} = :file.open(path, [:read, :raw, :binary])

    text =
      case :file.read(file, 256 * 1024) do
        {:ok, text} -> text
        :eof -> ""
      end

    :ok = :file.close(file)

    for line <- String.split(text, "\n", trim: true),
        [_, json] <- [Regex.run(~r/^\[[^\]]+\] NTIVE: (.*)$/, line)] do
      JSON.decode!(json)["n"]
    end
  end
end
