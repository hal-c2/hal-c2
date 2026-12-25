defmodule HalC2.Doctor do
  @moduledoc """
  `hal-c2-service doctor` (`mix hal_c2.doctor`): checks a home's store with its MC
  stopped and repairs it. It rebuilds projections that no longer match the log
  (`HalC2.Projection.Check`), compacts the log (`HalC2.Store.Compaction`), and
  shrinks the store, switching one made before the MC could give space back while
  running to do so from now on.

  To repair, it stops this home's background service (`HalC2.Service.paused/1`) and
  starts it again afterwards. It changes nothing while anything else has the store
  open: it takes the home's lock
  (`HalC2.HomeLock`), so no MC starts on it meanwhile, and refuses if another
  connection to the store is open, an MC on the same files included. Refused because an
  MC holds the home, it names that MC from its runtime record (`HalC2.RuntimeRecord`).

  Flags: `--fix` makes every recommended repair; `--dry-run` lists them and changes
  nothing, with `--fix` too. With neither, a terminal asks which to make, the
  recommended ones chosen; anything else gets the list. `--home-dir <dir>` and
  `--base-dir <dir>` pick the home as they do for the MC (`HalC2.Paths.home_flags/1`);
  `--store <file>` names a store outside any home's layout, which no service runs.

  Shrinking a large store takes minutes and room for copies of it, so the doctor says
  what it needs before it starts, and names each step as it begins and ends.
  """

  alias Exqlite.Sqlite3
  alias HalC2.{HomeLock, RuntimeRecord, Store, StoreSpace}
  alias HalC2.Projection.Check
  alias HalC2.Store.Compaction

  # The least free space worth shrinking a store that gives space back as it runs.
  @free_bytes 1_000_000

  # `:needs` is what a repair that takes long asks of the machine.
  @type repair :: %{
          required(:id) => :rebuild | :compact | :shrink,
          required(:text) => String.t(),
          required(:recommended) => boolean,
          required(:streams) => [String.t()],
          optional(:needs) => String.t()
        }

  @doc "Runs the doctor on argv and prints its outcome; exits 1 on failure."
  def main(args) do
    case command(args, tty?: tty?(), say: &IO.puts/1) do
      {:ok, text} ->
        IO.puts(text)

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  @doc """
  Runs the doctor as `{:ok, report}` or `{:error, message}`. Options: `:path` the store
  (this home's by default), `:lock` the home's lock, `:record` the home's runtime record
  (this home's when `:path` is not given), `:tty?` whether to ask, `:choose`, given the
  repairs and returning those to make (it asks on the terminal by default), and `:say`,
  given each line about a repair under way (by default they go nowhere).
  """
  @spec command([String.t()], keyword) :: {:ok, String.t()} | {:error, String.t()}
  def command(args, opts \\ []) do
    with {:ok, args, opts} <- target(args, opts) do
      run(args, opts)
    end
  end

  # The store `--store` names, as `:path`, or the home `--home-dir`/`--base-dir` choose,
  # made this VM's (`HalC2.Paths.take_home_flags/1`).
  defp target(args, opts) do
    {store, args} = take(args, "--store")

    cond do
      store == nil ->
        with {:ok, args} <- HalC2.Paths.take_home_flags(args), do: {:ok, args, opts}

      Enum.any?(args, &home_flag?/1) ->
        {:error, "Give --store or a home, not both.
" <> usage()}

      # A store outside any home's layout has no service to pause.
      true ->
        {:ok, args, Keyword.merge([service: false], Keyword.put(opts, :path, Path.expand(store)))}
    end
  end

  defp home_flag?(arg),
    do: arg in ~w(--home-dir --base-dir) or String.starts_with?(arg, ~w(--home-dir= --base-dir=))

  # `flag <value>` taken out of `args`; a flag with no value is left for the usage.
  defp take(args, flag) do
    case Enum.split_while(args, &(&1 != flag)) do
      {before, [^flag, value | rest]} -> {value, before ++ rest}
      _ -> {nil, args}
    end
  end

  defp run(args, opts) do
    path = Keyword.get_lazy(opts, :path, &Store.home_path/0)
    lock = Keyword.get(opts, :lock, HomeLock.path(Path.dirname(path)))
    record = Keyword.get(opts, :record, if(!opts[:path], do: RuntimeRecord.path()))

    with {:ok, mode} <- mode(args, Keyword.get(opts, :tty?, false)),
         true <- File.exists?(path) || {:ok, "No store at #{path}"} do
      # A repair stops this home's background service for as long as it runs.
      pause =
        if mode == :list or Keyword.get(opts, :service, true) == false,
          do: & &1.(),
          else: &HalC2.Service.paused/1

      case pause.(fn -> HomeLock.with_lock(lock, fn -> doctor(path, mode, opts) end) end) do
        {:error, :held} -> {:error, held(path, record)}
        result -> result
      end
    else
      {:ok, _} = done -> done
      {:error, _} = error -> error
    end
  end

  defp mode(args, tty?) do
    case Enum.sort(Enum.uniq(args)) do
      [] -> {:ok, if(tty?, do: :ask, else: :list)}
      ["--dry-run"] -> {:ok, :list}
      ["--dry-run", "--fix"] -> {:ok, :list}
      ["--fix"] -> {:ok, :fix}
      _ -> {:error, usage()}
    end
  end

  defp usage,
    do:
      "usage: hal-c2-service doctor [--fix] [--dry-run] [--home-dir <dir> | --base-dir <dir> | --store <file>]"

  @doc """
  Makes every recommended repair on the store at `path` for a caller that holds its
  home's lock already, as an MC stopping to reclaim space does
  (`HalC2.StoreSpace.run_requested/1`). `{:error, :open}` while another connection has
  the store open.
  """
  @spec fix(String.t()) :: {:ok, String.t()} | {:error, :open | String.t()}
  def fix(path) do
    if open?(path), do: {:error, :open}, else: doctor(path, :fix, [])
  end

  defp doctor(path, mode, opts) do
    say = Keyword.get(opts, :say, fn _line -> :ok end)

    if open?(path) do
      {:error, open(path)}
    else
      repairs = survey(path)

      case {repairs, mode} do
        {[], _} ->
          {:ok, "Nothing to repair"}

        {_, :list} ->
          {:ok, list(repairs) <> "\nNothing was changed. Run with --fix to make these repairs."}

        {_, :fix} ->
          chosen = Enum.filter(repairs, & &1.recommended)
          for %{needs: needs} <- chosen, do: say.(needs)
          {:ok, repair(path, chosen, say)}

        {_, :ask} ->
          case Keyword.get(opts, :choose, &ask/1).(repairs) do
            [] -> {:ok, "Nothing was changed."}
            chosen -> {:ok, repair(path, chosen, say)}
          end
      end
    end
  end

  defp open(path),
    do:
      "The store at #{path} is open: stop the MC, or whatever else has it open, " <>
        "and run the doctor again. Nothing was changed."

  # The home's lock is taken: by a live MC its runtime record names, or by something that
  # leaves none (another repair, an MC still starting).
  defp held(path, record) do
    case record && live(record) do
      %{"pid" => pid, "origin" => origin} ->
        "The store at #{path} belongs to the MC running as process #{pid} (#{origin}): " <>
          "stop it, or the desktop app or background service that started it, " <>
          "and run the doctor again. Nothing was changed."

      nil ->
        open(path)
    end
  end

  defp live(record) do
    RuntimeRecord.live(record)
  rescue
    RuntimeRecord.Unreadable -> nil
  end

  # Another connection to a store in WAL mode holds a lock on it that an exclusive
  # connection cannot get past, whether or not it is reading.
  defp open?(path) do
    {:ok, db} = Sqlite3.open(path)

    try do
      :ok = Sqlite3.execute(db, "PRAGMA locking_mode = EXCLUSIVE")

      case Sqlite3.execute(db, "BEGIN EXCLUSIVE") do
        :ok ->
          :ok = Sqlite3.execute(db, "ROLLBACK")
          false

        {:error, reason} ->
          if reason =~ ~r/locked|busy/i, do: true, else: raise("#{path}: #{reason}")
      end
    after
      Sqlite3.close(db)
    end
  end

  # What is wrong with the store, read without writing anything.
  defp survey(path) do
    problems = Check.run(path)
    removable = Compaction.removable(path)
    space = Store.space(path)

    rebuild =
      if problems != [],
        do: [
          %{
            id: :rebuild,
            recommended: true,
            streams: Check.streams(problems),
            text:
              "Rebuild #{length(Check.streams(problems))} projections from the log:\n" <>
                Enum.map_join(problems, "\n", &("      " <> Check.describe(&1)))
          }
        ],
        else: []

    compact =
      if removable > 0,
        do: [
          %{
            id: :compact,
            recommended: true,
            streams: [],
            text: "Compact the log: #{removable} events no replay needs"
          }
        ],
        else: []

    shrink =
      cond do
        space.vacuum != :incremental ->
          [
            %{
              id: :shrink,
              recommended: true,
              streams: [],
              needs: needs(path, space),
              text:
                "Shrink the store (#{bytes(space.size)}) and let it give space back while the MC runs"
            }
          ]

        # A running MC gives free pages back a few at a time itself, and every store
        # has a few; worth a VACUUM only when a good part of the store is free.
        space.free >= max(@free_bytes, div(space.size, 4)) ->
          [
            %{
              id: :shrink,
              recommended: true,
              streams: [],
              needs: needs(path, space),
              text: "Shrink the store: #{bytes(space.free)} free"
            }
          ]

        true ->
          []
      end

    rebuild ++ compact ++ shrink
  end

  # What shrinking a store with `space` asks of the machine, in proportion to it.
  defp needs(path, space) do
    room =
      path
      |> StoreSpace.room(space.size - space.free)
      |> Enum.map_join(" and ", fn {dir, needed, free} ->
        "up to #{bytes(needed)} of free disk space in #{dir}" <>
          if(free > 0, do: " (#{bytes(free)} is free)", else: "")
      end)

    "Shrinking writes the store's #{bytes(space.size - space.free)} anew: it takes longer " <>
      "the larger the store is, and needs #{room} while it runs."
  end

  defp list(repairs), do: "Repairs:\n" <> Enum.map_join(repairs, "\n", &("  - " <> explain(&1)))

  defp explain(%{needs: needs, text: text}), do: text <> "\n    " <> needs
  defp explain(%{text: text}), do: text

  # Asks for each repair in turn on the terminal, the recommended ones chosen.
  defp ask(repairs) do
    for repair <- repairs,
        answer =
          IO.gets(
            "#{explain(repair)}\n  Make this repair? #{if repair.recommended, do: "[Y/n]", else: "[y/N]"} "
          ),
        is_binary(answer),
        yes?(String.trim(answer), repair.recommended),
        do: repair
  end

  defp yes?("", default), do: default
  defp yes?(answer, _default), do: String.downcase(answer) in ["y", "yes"]

  # Makes the repairs: projections and compaction through a store of the doctor's own,
  # then shrinking on a connection of its own once that store has closed.
  defp repair(path, repairs, say) do
    chosen = MapSet.new(repairs, & &1.id)
    size = size(path)

    {:ok, store} = Store.start_link(path: path, name: nil)

    lines =
      try do
        problems = step(say, "Checking the projections", fn -> Check.run(path) end)

        rebuilt =
          if :rebuild in chosen,
            do:
              step(say, "Rebuilding projections", fn ->
                Check.rebuild(store, Check.streams(problems))
              end),
            else: []

        report =
          if :compact in chosen,
            do: step(say, "Compacting the log", fn -> Compaction.run(store, all: true) end)

        again = step(say, "Checking the projections again", fn -> Check.run(path) end)

        [
          "Checked the projections: #{problems(problems)}" <>
            if(rebuilt != [], do: ", rebuilt #{length(rebuilt)}", else: ""),
          report && "Compacted the log: removed #{report.events} events",
          "Checked the projections again: #{problems(again)}"
        ] ++ Enum.map(again, &("  " <> Check.describe(&1)))
      after
        GenServer.stop(store)
      end

    if :shrink in chosen,
      do: step(say, "Shrinking the store (#{bytes(size(path))})", fn -> shrink(path) end)

    Enum.join(
      Enum.reject(lines, &is_nil/1) ++
        ["Store size: #{bytes(size)} before, #{bytes(size(path))} after"],
      "\n"
    )
  end

  # Says a step as it starts, as the next may take minutes, and how long it took.
  defp step(say, name, fun) do
    say.(name)
    {micros, result} = :timer.tc(fun)
    say.("  done in #{:erlang.float_to_binary(micros / 1_000_000, decimals: 1)} s")
    result
  end

  defp problems([]), do: "they match the log"
  defp problems([_]), do: "1 problem"
  defp problems(problems), do: "#{length(problems)} problems"

  # VACUUM rewrites the store, under the auto_vacuum mode set before it.
  defp shrink(path) do
    {:ok, db} = Sqlite3.open(path)

    try do
      for sql <- ["PRAGMA auto_vacuum = INCREMENTAL", "VACUUM", "PRAGMA wal_checkpoint(TRUNCATE)"],
          do: :ok = Sqlite3.execute(db, sql)
    after
      Sqlite3.close(db)
    end
  end

  defp size(path) do
    for file <- [path, path <> "-wal"],
        {:ok, %{size: size}} <- [File.stat(file)],
        reduce: 0,
        do: (total -> total + size)
  end

  defp bytes(n) when n >= 1_000_000_000, do: "#{Float.round(n / 1_000_000_000, 1)} GB"
  defp bytes(n) when n >= 1_000_000, do: "#{Float.round(n / 1_000_000, 1)} MB"
  defp bytes(n) when n >= 1_000, do: "#{Float.round(n / 1_000, 1)} kB"
  defp bytes(n), do: "#{n} bytes"

  # Standard input is a terminal: a character device, not a pipe or a file.
  defp tty?, do: match?({:ok, %{type: :device}}, File.stat("/dev/stdin"))
end
