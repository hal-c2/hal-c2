defmodule HalC2.Usage do
  @moduledoc """
  Usage reporting (`server.getUsageSummary`, `server.refreshUsageRates`): token
  totals and API-equivalent cost per day or hour, provider, and model, read from the
  provider CLIs' own transcripts so turns driven outside HAL-C2 count too.

  Each provider home in settings (and its `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, or
  `GROK_HOME` override) is one source, fingerprinted by host, real path, and
  `device:inode` so clients drop a directory two environments both read. Parsed
  records are kept per file by size and mtime, in memory and in
  `<home>/usage-scan-cache.bin`, so a repeat scan parses only files that changed,
  and a file that only grew parses only its new lines. Cached files count for 90
  days even after the CLI cleans the transcript up.

  Usage-source plugins (`HalC2.Plugins.UsageSource`) add sources of their own, read
  on every scan: a proxy's requests, say, under the plugin's id as the provider.

  Scans run one at a time in this process; identical requests that arrived during a
  scan share its reply, and any other request that waited finds the cache warm. A request
  with `"provisional"` does not wait for one: it is answered with the totals the last scans
  saved (`HalC2.Usage.Saved`), marked as refreshing, and the client asks again without it
  for the exact ones.
  """

  use GenServer

  alias HalC2.Usage.{Aggregator, Models, Pricing, Saved, Transcripts}
  require Logger

  @contract_version 6
  # Files are filtered by mtime; a session whose last write lands just before local
  # midnight on the first day still counts.
  @mtime_slack_ms 36 * 60 * 60 * 1000
  @max_hourly_window_ms 24 * 60 * 60 * 1000
  @retention_ms 90 * 24 * 60 * 60 * 1000
  # 3: Claude advisor calls are records of their own, which no older Claude entry holds.
  # 4: records carry the speed that served them, which no older entry read.
  # 5: a Codex request whose counter went back counts, which older parses dropped.
  # 6: records carry the hour-long part of their cache writes, Claude's hold the fullest
  #    copy, Codex's identified requests count by their id, and Grok's keys name the time.
  @cache_version 6
  # The tier HAL-C2 asked Codex for, by Codex turn id (`asked_codex_tier/2`).
  @asked_tier "usage.codexTier:"
  # A price table not fetched by the time transcripts are read counts as failed.
  @rates_timeout_ms 10_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "`server.getUsageSummary`."
  def summary(input), do: summary(input, HalC2.Settings.settings())

  @doc false
  # `summary/1` under the given settings.
  def summary(input, settings) do
    with {:ok, window} <- window(input, settings) do
      saved = if input["provisional"] == true, do: Saved.answer(window, settings)

      if saved,
        do: {:ok, saved},
        else: GenServer.call(__MODULE__, {:summary, window, settings}, :timer.minutes(5))
    end
  end

  @doc false
  def rates_timeout_ms, do: @rates_timeout_ms

  @doc "`server.refreshUsageRates`: refetches the rate table ahead of its daily TTL."
  def refresh_rates(_input), do: {:ok, GenServer.call(__MODULE__, :refresh_rates, 30_000)}

  defp window(%{"sinceDay" => since, "untilDay" => until, "timeZone" => zone} = input, settings)
       when is_binary(since) and is_binary(until) and is_binary(zone) do
    with {:ok, since_date} <- day(since, "sinceDay"),
         {:ok, _} <- day(until, "untilDay"),
         true <- since <= until || invalid("sinceDay '#{since}' is after untilDay '#{until}'"),
         {:ok, hours} <- hours(input),
         {:ok, filter} <- model_filter(input, settings) do
      start = DateTime.new!(since_date, ~T[00:00:00]) |> DateTime.to_unix(:millisecond)

      {:ok,
       %{
         zone: zone,
         since: since,
         until: until,
         hours: hours,
         filter: filter,
         files_since: elem(hours || {start, nil}, 0) - @mtime_slack_ms
       }}
    end
  end

  defp window(_, _), do: invalid("sinceDay, untilDay, and timeZone are required")

  # The request's own filter, else the one in settings; one there that cannot be read is
  # no filter.
  defp model_filter(%{"modelFilter" => asked}, _settings) when asked != nil do
    with :error <- Models.filter(asked),
         do: invalid("modelFilter must list models to include or exclude")
  end

  defp model_filter(_input, settings) do
    with :error <- Models.filter(settings["usageModelFilter"]), do: {:ok, nil}
  end

  defp day(value, field) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      _ -> invalid("#{field} '#{value}' is not a valid date")
    end
  end

  defp hours(%{"resolution" => "hour"} = input) do
    with {:ok, since} <- instant(input["sinceTime"]),
         {:ok, until} <- instant(input["untilTime"]) do
      if until - since > 0 and until - since <= @max_hourly_window_ms,
        do: {:ok, {since, until}},
        else: invalid("Hourly usage window must be greater than zero and at most 24 hours")
    else
      _ -> invalid("Hourly usage requires valid sinceTime and untilTime instants")
    end
  end

  defp hours(_), do: {:ok, nil}

  defp instant(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} -> {:ok, DateTime.to_unix(at, :millisecond)}
      error -> error
    end
  end

  defp instant(_), do: :error

  defp invalid(detail), do: read_error("invalidWindow", detail)

  defp read_error(reason, detail),
    do:
      {:error,
       %{
         "_tag" => "UsageReadError",
         "reason" => reason,
         "detail" => detail,
         "message" => "Usage read failed (#{reason}): #{detail}"
       }}

  @impl true
  def init(nil), do: {:ok, fresh(), :hibernate}

  # Records and rates of another version have another shape. The saved scan names its
  # version, and the price table is parsed again from its snapshot, so either version
  # starts over from those.
  @impl true
  def code_change({:down, _}, _state, _extra), do: {:ok, Map.delete(fresh(), :checked)}
  def code_change(_old, _state, _extra), do: {:ok, fresh()}

  defp fresh do
    %{
      files: %{},
      sources: %{},
      loaded: false,
      dirty: false,
      rates: Pricing.empty(),
      # The models a new price table was fetched for and still had no price for.
      checked: MapSet.new()
    }
  end

  @impl true
  def handle_call(:refresh_rates, _from, state) do
    rates = Pricing.load(state.rates, true)
    {:reply, Pricing.describe(rates), %{state | rates: rates}, :hibernate}
  end

  def handle_call({:summary, window, settings} = request, _from, state) do
    {reply, state} =
      try do
        scan(window, settings, state)
      rescue
        _ -> {read_error("scanFailed", "Transcripts could not be scanned."), state}
      end

    answer_waiting(request, reply)
    {:reply, reply, state, :hibernate}
  end

  # A rates load that outlived a failed scan.
  @impl true
  def handle_info(_message, state), do: {:noreply, state}

  # Requests identical to the one just scanned (same window, same settings, so the same
  # prices) that arrived while it ran share its reply instead of scanning again. The
  # scan belongs to this process, so a caller that left does not stop it for the rest.
  defp answer_waiting(request, reply) do
    receive do
      {:"$gen_call", from, ^request} ->
        GenServer.reply(from, reply)
        answer_waiting(request, reply)
    after
      0 -> :ok
    end
  end

  defp scan(window, settings, state) do
    # Tests hold a scan in flight here.
    with gate when is_function(gate, 0) <- Application.get_env(:hal_c2, :usage_scan_gate),
         do: gate.()

    started = System.system_time(:millisecond)
    cutoff = started - @retention_ms
    state = load_cache(state)

    # Rates load while transcripts stream, so a slow fetch does not add to the scan.
    previous = state.rates

    rates = load_rates(previous, false)

    {dirs, state} = resolve_dirs(settings, state, cutoff)
    {dirs, state} = Enum.map_reduce(dirs, state, &parse_dir(&1, &2, window.files_since))
    plugins = HalC2.Plugins.usage_sources()
    overrides = Pricing.overrides(settings)
    aliases = Models.aliases(settings)
    models = dirs |> models(plugins, state.files, cutoff) |> priced_as(aliases, overrides)

    state =
      %{state | rates: loaded_rates(rates, previous)} |> check_unlisted(models, overrides)

    aggregator =
      Aggregator.new(
        time_zone: window.zone,
        since_day: window.since,
        until_day: window.until,
        window: window.hours,
        rates: state.rates.table,
        overrides: overrides,
        filter: window.filter,
        aliases: aliases,
        asked_tiers: asked_tiers(cutoff)
      )

    host = host_id()

    {sources, aggregator} =
      Enum.map_reduce(dirs, aggregator, &aggregate(&1, &2, state.files, cutoff, host))

    {plugin_sources, aggregator} =
      Enum.map_reduce(plugins, aggregator, &aggregate_plugin(&1, &2, host))

    state = state |> prune(cutoff) |> persist()
    finished = System.system_time(:millisecond)

    summary = %{
      "contractVersion" => @contract_version,
      "readAt" => iso(finished),
      "timeZone" => window.zone,
      "sinceDay" => window.since,
      "untilDay" => window.until,
      "buckets" => Aggregator.finish(aggregator),
      "sources" => sources ++ plugin_sources,
      "pricing" => Pricing.describe(state.rates),
      "scanDurationMs" => max(0, finished - started)
    }

    summary =
      if window.filter, do: Map.put(summary, "modelFilter", window.filter), else: summary

    Saved.put(window, settings, summary)
    {{:ok, summary}, state}
  end

  defp load_rates(previous, force) do
    Task.async(fn ->
      try do
        Pricing.load(previous, force)
      rescue
        _ -> Pricing.failed(previous)
      end
    end)
  end

  # A table still not fetched by now counts as a failed fetch.
  defp loaded_rates(task, previous) do
    timeout = Application.get_env(:hal_c2, :usage_rates_timeout_ms, @rates_timeout_ms)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, rates} -> rates
      _ -> Pricing.failed(previous)
    end
  end

  # Fetches prices ahead of the daily refresh for a model the table does not list, which
  # may have come out since. Once for each model: one a new table does not list either
  # waits for the daily refresh.
  defp check_unlisted(state, models, overrides) do
    unlisted =
      for model <- models,
          not is_map_key(overrides, String.trim(model)),
          Pricing.unlisted?(state.rates.table, model),
          model not in state.checked,
          do: model

    if unlisted == [] do
      state
    else
      rates = state.rates |> load_rates(true) |> loaded_rates(state.rates)

      checked =
        if Pricing.just_fetched?(rates),
          do: MapSet.union(state.checked, MapSet.new(unlisted)),
          else: state.checked

      %{state | rates: rates, checked: checked}
    end
  end

  # The models used, each with the name the price table lists its rates under.
  defp models(dirs, plugins, files, cutoff) do
    used =
      for dir <- dirs,
          entry <- entries(dir, files, cutoff),
          records <- [entry.records, entry.tail],
          record <- records,
          into: MapSet.new(),
          do: {elem(record, 1), elem(record, 1)}

    for {_plugin, source} <- plugins,
        %{"model" => model} = record when is_binary(model) <- source["records"],
        into: used,
        do: {String.trim(model), rate_model(record) || String.trim(model)}
  end

  # The names their prices are looked up by (`HalC2.Usage.Aggregator`).
  defp priced_as(models, aliases, overrides) do
    for {model, rate_model} <- models, into: MapSet.new() do
      aliases[model] || if(is_map_key(overrides, model), do: model, else: rate_model)
    end
  end

  # One transcript directory per provider home, however many accounts share it.
  # Disabled accounts count: they still have history. So does the provider's default home
  # when no account uses it any more, while there is history in it.
  defp resolve_dirs(settings, state, cutoff) do
    instances = map(settings["providerInstances"])

    for driver <- ["claudeAgent", "codex", "grok"],
        instance <-
          for({_, %{"driver" => ^driver} = i} <- instances, do: i) ++
            if(Map.has_key?(instances, driver),
              do: [],
              else: [%{"config" => get_in(settings, ["providers", driver])}]
            ) ++ [:default],
        reduce: {[], state} do
      {dirs, state} ->
        provider = if driver == "claudeAgent", do: "claude", else: driver
        subdir = if provider == "claude", do: "projects", else: "sessions"

        home =
          if instance == :default,
            do: home(driver, %{}, []),
            else: home(driver, map(instance["config"]), instance["environment"])

        directory = Path.expand(subdir, home)
        previous = state.sources[{provider, directory}]

        # A removed directory keeps its last real path and identity while its
        # retained history still counts.
        dir =
          case real_path(directory) do
            {:ok, dir} -> dir
            _ -> if previous, do: elem(previous, 0), else: directory
          end

        current = volume_id(dir)

        volume =
          case previous do
            {^dir, volume} when volume != "" ->
              if current == "" or retained?(state.files, provider, dir, cutoff),
                do: volume,
                else: current

            _ ->
              current
          end

        state =
          if previous == {dir, volume},
            do: state,
            else: %{
              state
              | sources: Map.put(state.sources, {provider, directory}, {dir, volume}),
                dirty: true
            }

        # Nor does a default home fail the scan when it cannot be read and nobody uses it.
        unused? =
          instance == :default and match?({:error, _}, File.ls(dir)) and
            not retained?(state.files, provider, dir, cutoff)

        if unused? or Enum.any?(dirs, &(&1.provider == provider and &1.dir == dir)),
          do: {dirs, state},
          else: {dirs ++ [%{provider: provider, dir: dir, volume: volume}], state}
    end
  end

  # A shadow home's sessions are those of the home it is made over, as
  # `HalC2.Codex.Home.env/1` makes it: the instance's own `CODEX_HOME`, else its
  # `homePath`, else `~/.codex` (upstream #35912).
  defp home("codex", %{"shadowHomePath" => shadow} = config, variables)
       when is_binary(shadow) and shadow != "" do
    home = trim(own_env(variables)["CODEX_HOME"])
    home = if home == "", do: trim(config["homePath"]), else: home
    expand_home(home, ".codex")
  end

  defp home("codex", config, variables) do
    home = trim(config["homePath"])
    home = if home == "", do: trim(env(variables)["CODEX_HOME"]), else: home
    expand_home(home, ".codex")
  end

  defp home("claudeAgent", config, variables) do
    home = trim(config["homePath"])
    home = if home == "", do: trim(env(variables)["CLAUDE_CONFIG_DIR"]), else: home
    expand_home(home, ".claude")
  end

  defp home("grok", _config, variables),
    do: expand_home(trim(env(variables)["GROK_HOME"]), ".grok")

  # `$HOME` (`HalC2.Paths.user_home/0`), as the provider CLIs read it, not the home the VM
  # started with.
  defp expand_home("", default), do: Path.join(HalC2.Paths.user_home(), default)
  defp expand_home("~", _default), do: HalC2.Paths.user_home()
  defp expand_home("~/" <> rest, _default), do: Path.join(HalC2.Paths.user_home(), rest)
  defp expand_home(home, _default), do: Path.expand(home)

  defp env(variables), do: Map.merge(System.get_env(), own_env(variables))

  defp own_env(variables) when is_list(variables) do
    for %{"name" => name, "value" => value} <- variables,
        is_binary(name) and is_binary(value),
        into: %{},
        do: {name, value}
  end

  defp own_env(_), do: %{}

  defp retained?(files, provider, dir, cutoff) do
    Enum.any?(files, fn {path, entry} ->
      entry.provider == provider and entry.mtime_ms >= cutoff and
        (entry.records != [] or entry.tail != []) and of_source?(path, provider, dir)
    end)
  end

  defp of_source?(path, provider, dir), do: Enum.any?(roots(provider, dir), &within?(path, &1))

  defp within?(path, dir), do: String.starts_with?(path, dir <> "/")

  # Parses the directory's files that changed since they were cached, in parallel.
  defp parse_dir(%{provider: provider, dir: dir} = source, state, files_since) do
    listing = File.ls(dir)

    # The source root only: one that vanished since it was resolved is missing, not a
    # failure, but one that exists and cannot be listed fails the scan, since reading it
    # as empty would drop its usage from the total silently. Unreadable folders below the
    # root are not checked here.
    with {:error, reason} when reason != :enoent <- listing,
         do: raise("cannot list #{dir}: #{reason}")

    if listing != {:error, :enoent} do
      name = if provider == "grok", do: "updates.jsonl"
      files = Enum.flat_map(roots(provider, dir), &Transcripts.list(&1, files_since, name))

      changed =
        Enum.flat_map(files, fn file ->
          case state.files[file.path] do
            %{provider: ^provider, size: size, mtime_ms: mtime}
            when size == file.size and mtime == file.mtime_ms ->
              []

            # Only a file that grew may resume; a rewrite parses whole.
            %{provider: ^provider, size: size, position: position} when file.size > size ->
              [{file, position}]

            _ ->
              [{file, nil}]
          end
        end)

      state =
        changed
        |> Task.async_stream(
          fn {file, position} -> {file, Transcripts.read(file.path, provider, position)} end,
          max_concurrency: System.schedulers_online(),
          timeout: :infinity
        )
        |> Enum.reduce({state, 0}, fn {:ok, {file, parsed}}, {state, unreadable} ->
          {cache(state, file, provider, parsed), unreadable + if(parsed, do: 0, else: 1)}
        end)

      {state, unreadable} = state
      state = if provider == "codex", do: drop_archived(state, dir, files), else: state
      {Map.merge(source, %{paths: Enum.map(files, & &1.path), unreadable: unreadable}), state}
    else
      {Map.merge(source, %{paths: nil, unreadable: 0}), state}
    end
  end

  # Codex moves the sessions it archives to a folder beside the others'.
  defp roots("codex", dir), do: [dir, Path.join(Path.dirname(dir), "archived_sessions")]
  defp roots(_provider, dir), do: [dir]

  # A rollout keeps its name when Codex archives or compresses it. Once the new file is
  # read, what was saved of the old one is a second count of the same requests, made by
  # older rules perhaps, and its warnings are out of date.
  defp drop_archived(state, dir, files) do
    live = MapSet.new(files, & &1.path)
    read = for file <- files, state.files[file.path], into: MapSet.new(), do: rollout(file.path)

    stale =
      for {path, %{provider: "codex"}} <- state.files,
          path not in live and rollout(path) in read,
          of_source?(path, "codex", dir) and not File.exists?(path),
          do: path

    if stale == [],
      do: state,
      else: %{state | files: Map.drop(state.files, stale), dirty: true}
  end

  defp rollout(path), do: path |> Path.basename() |> String.replace_suffix(".zst", "")

  # A read failure is not an empty transcript; the cached parse (if any) stays.
  defp cache(state, _file, _provider, nil), do: state

  defp cache(state, file, provider, parsed) do
    {base, malformed} =
      case state.files[file.path] do
        %{records: records, malformed: malformed} when parsed.resumed -> {records, malformed}
        _ -> {[], 0}
      end

    entry = %{
      size: file.size,
      mtime_ms: file.mtime_ms,
      provider: provider,
      records: merge_copies(base ++ parsed.records),
      # Read again next time, so it is not merged into the records it may repeat.
      tail: parsed.tail,
      malformed: malformed + parsed.malformed,
      position: parsed.position
    }

    %{state | files: Map.put(state.files, file.path, entry), dirty: true}
  end

  # Most copies repeat within one file, so entries are cached with each request once, where
  # its first copy was.
  defp merge_copies(records) do
    merged =
      for record <- records, key = elem(record, 5), reduce: %{} do
        merged -> Map.update(merged, key, record, &Aggregator.merge(&1, record))
      end

    {kept, _} =
      Enum.flat_map_reduce(records, merged, fn record, merged ->
        case elem(record, 5) do
          nil ->
            {[record], merged}

          key ->
            case Map.pop(merged, key) do
              {nil, merged} -> {[], merged}
              {record, merged} -> {[record], merged}
            end
        end
      end)

    kept
  end

  # The parsed transcripts that count for a source: the ones there now, and the ones the
  # CLI has cleaned up while their parse is retained. A transcript unreadable on its first
  # read has no entry; `source.unreadable` reports it.
  defp entries(%{provider: provider, dir: dir, paths: paths}, files, cutoff) do
    live = paths || []
    live_set = MapSet.new(live)

    retained =
      for {path, entry} <- files,
          entry.provider == provider and entry.mtime_ms >= cutoff,
          not MapSet.member?(live_set, path) and of_source?(path, provider, dir),
          do: path

    for path <- live ++ retained, entry = files[path], entry != nil, do: entry
  end

  defp aggregate(
         %{provider: provider, dir: dir, paths: paths} = source,
         aggregator,
         files,
         cutoff,
         host
       ) do
    entries = entries(source, files, cutoff)

    {scanned, skipped, sessions, aggregator} =
      Enum.reduce(entries, {0, 0, MapSet.new(), aggregator}, &add_file(&1, provider, &2))

    malformed = Enum.sum(for entry <- entries, do: entry.malformed)

    # Usage is incomplete while a transcript could not be read (its saved parse, if
    # any, still counts) or records inside one could not be understood.
    status =
      cond do
        paths == nil and scanned == 0 -> "missing"
        source.unreadable > 0 or malformed > 0 -> "partial"
        true -> "ok"
      end

    message =
      [
        paths == nil && "No transcript directory on this environment.",
        source.unreadable > 0 &&
          "#{count(source.unreadable, "transcript")} could not be read; usage is incomplete.",
        malformed > 0 &&
          "#{count(malformed, "record")} could not be understood; usage is incomplete."
      ]
      |> Enum.filter(& &1)
      |> Enum.join(" ")

    {%{
       "fingerprint" => fingerprint(host, provider, dir, source.volume),
       "status" => status,
       "scannedFiles" => scanned,
       "skippedFiles" => skipped,
       "malformedRecords" => malformed,
       "distinctSessions" => MapSet.size(sessions),
       "message" => if(message != "", do: message)
     }, aggregator}
  end

  # A directory on a Windows PC's own disks, or in one of its WSL distros, is one a
  # Windows MC and a WSL MC on that PC can both read, under different paths and with
  # different inodes (upstream #24319). It is fingerprinted by the PC
  # (`windows_machine/0`) and its Windows path instead, which both work out alike, so
  # clients count it once. Anything else, or a PC that cannot be named, keeps this
  # MC's host and the directory's inode.
  defp fingerprint(host, provider, dir, volume) do
    os = Application.get_env(:hal_c2, :os_type, :os.type())

    {host, dir, volume} =
      with path when is_binary(path) <- windows_path(dir, os, HalC2.Wsl.wsl?()),
           machine when is_binary(machine) <- windows_machine(os) do
        {"windows:" <> machine, path, ""}
      else
        _ -> {host, dir, volume}
      end

    %{"hostId" => host, "provider" => provider, "resolvedHomePath" => dir, "volumeId" => volume}
  end

  @doc ~S"""
  `dir`'s path as Windows names it, or nil when it has none: on Windows (`os`) a drive
  or network path as Windows writes it, under WSL (`wsl?`) a drive mounted at
  `/mnt/<letter>` as that drive's, and anything else as `wslpath -w` gives it (a
  distro's own files are `\\wsl.localhost\<distro>\...`). The drive letter is upper
  case and `\\wsl$\` is written `\\wsl.localhost\`, so both sides write it alike.
  """
  def windows_path(dir, os, wsl?)

  def windows_path(dir, {:win32, _}, _wsl?) do
    case String.replace(dir, "/", "\\") do
      <<drive, ":", rest::binary>> when drive in ?a..?z or drive in ?A..?Z ->
        String.upcase(<<drive>>) <> ":" <> rest

      "\\\\" <> share ->
        "\\\\" <> Regex.replace(~r/\Awsl\$(?=\\|\z)/i, share, "wsl.localhost")

      # Windows writes every path it expands with a drive or a share; another is a
      # stand-in host's, which keeps its folders under the real one's (tests).
      "\\" <> _ = path ->
        path

      _ ->
        nil
    end
  end

  def windows_path(dir, {:unix, :linux}, true) do
    case Regex.run(~r{\A/mnt/([a-zA-Z])(/.*)?\z}s, dir) do
      [_, drive | rest] -> windows_path(drive <> ":" <> Enum.join(rest), {:win32, :nt}, false)
      nil -> wslpath(dir)
    end
  end

  def windows_path(_dir, _os, _wsl?), do: nil

  # `wslpath` is found on the PATH and given a fixed flag and the path as one argument.
  # sobelow_skip ["CI.System"]
  defp wslpath(dir) do
    with exe when is_binary(exe) <- System.find_executable("wslpath"),
         {out, 0} <- System.cmd(exe, ["-w", dir], stderr_to_stdout: true),
         out when out != "" <- String.trim(out) do
      windows_path(out, {:win32, :nt}, false)
    else
      _ -> nil
    end
  end

  # The PC's own id, the `MachineGuid` Windows keeps in its registry, which a Windows MC
  # reads with `reg` and a WSL MC with Windows' `reg.exe`. Kept once read; nil while it
  # cannot be, so a later scan asks again.
  # sobelow_skip ["CI.System"]
  defp windows_machine(os) do
    with nil <- :persistent_term.get({__MODULE__, :windows_machine}, nil),
         exe when is_binary(exe) <-
           System.find_executable(if(os == {:unix, :linux}, do: "reg.exe", else: "reg")),
         {out, 0} <-
           System.cmd(
             exe,
             ["query", "HKLM\\SOFTWARE\\Microsoft\\Cryptography", "/v", "MachineGuid"],
             stderr_to_stdout: true
           ),
         [_, id] <- Regex.run(~r/MachineGuid\s+REG_SZ\s+(\S+)/, out) do
      id = String.downcase(id)
      HalC2.PersistentTerm.put({__MODULE__, :windows_machine}, id)
      id
    else
      id when is_binary(id) -> id
      _ -> nil
    end
  end

  # A usage-source plugin's source (`HalC2.Plugins.UsageSource`): its records bucket
  # under the plugin's id, and the source is fingerprinted by what the plugin read.
  # What each account named in the records used in the window goes along with the
  # source: one row an account, however many hours and models it used.
  @doc false
  def aggregate_plugin({plugin, source}, aggregator, host) do
    none = %{malformed: 0, accounts: %{}, sessions: MapSet.new()}

    {aggregator, %{malformed: malformed, accounts: accounts, sessions: sessions}} =
      Enum.reduce(source["records"], {aggregator, none}, fn record, {aggregator, seen} ->
        with {record, count, account} <- plugin_record(record),
             {true, aggregator} <- Aggregator.add(aggregator, plugin, record, count) do
          cost = Aggregator.cost(aggregator, plugin, record, count)

          {aggregator,
           %{
             seen
             | accounts: add_account(seen.accounts, account, record, count, cost),
               sessions: MapSet.put(seen.sessions, elem(record, 2))
           }}
        else
          nil -> {aggregator, %{seen | malformed: seen.malformed + 1}}
          {false, aggregator} -> {aggregator, seen}
        end
      end)

    error = if is_binary(source["error"]), do: String.trim(source["error"]), else: ""

    message =
      [
        error != "" && error,
        malformed > 0 &&
          "#{count(malformed, "record")} could not be understood; usage is incomplete."
      ]
      |> Enum.filter(& &1)
      |> Enum.join(" ")

    label = if is_binary(source["label"]), do: String.trim(source["label"]), else: ""

    {%{
       "fingerprint" => %{
         "hostId" => host,
         "provider" => plugin,
         "resolvedHomePath" => source["id"],
         "volumeId" => ""
       },
       "status" => if(message == "", do: "ok", else: "partial"),
       "scannedFiles" => 0,
       "skippedFiles" => 0,
       "malformedRecords" => malformed,
       "distinctSessions" => sessions |> MapSet.delete("") |> MapSet.size(),
       "message" => if(message != "", do: message),
       "label" => if(label == "", do: plugin, else: label),
       "countsInTotals" => source["countsInTotals"] != false,
       "accounts" =>
         accounts
         |> Enum.sort_by(fn {name, {_, tokens, _}} -> {-tokens, name} end)
         |> Enum.map(fn {name, {requests, tokens, cost}} ->
           %{
             "account" => name,
             "requests" => requests,
             "totalTokens" => tokens,
             "costUsd" => cost
           }
         end)
     }, aggregator}
  end

  defp add_account(accounts, nil, _record, _count, _cost), do: accounts

  defp add_account(accounts, account, record, count, cost) do
    {uncached, cached, creation, output, _reasoning} = elem(record, 3)
    tokens = uncached + cached + creation + output

    Map.update(accounts, account, {count, tokens, cost}, fn {r, t, c} ->
      {r + count, t + tokens, c + cost}
    end)
  end

  defp plugin_record(%{"at" => at, "model" => model} = record)
       when is_binary(at) and is_binary(model) do
    with {:ok, time, _} <- DateTime.from_iso8601(at),
         model when model != "" <- String.trim(model) do
      totals =
        {tokens(record["inputTokens"]), tokens(record["cachedInputTokens"]),
         tokens(record["cacheCreationTokens"]), tokens(record["outputTokens"]),
         tokens(record["reasoningTokens"])}

      cost = record["costUsd"]
      cost = if is_number(cost) and cost >= 0, do: cost

      account = if is_binary(record["account"]), do: String.trim(record["account"])
      rate_model = rate_model(record)
      model = if rate_model, do: {model, rate_model}, else: model

      {{DateTime.to_unix(time, :millisecond), model, trim(record["session"]), totals, cost, nil,
        nil, 0}, if(is_integer(record["requests"]), do: max(record["requests"], 0), else: 1),
       if(account != "", do: account)}
    else
      _ -> nil
    end
  end

  defp plugin_record(_record), do: nil

  defp rate_model(record), do: with("" <- trim(record["rateModel"]), do: nil)

  defp tokens(n) when is_integer(n) and n > 0, do: n
  defp tokens(_n), do: 0

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  defp add_file(
         %{provider: provider, records: records, tail: tail},
         provider,
         {scanned, skipped, sessions, aggregator}
       )
       when records != [] or tail != [] do
    {_, sessions, aggregator} =
      Enum.reduce(records ++ tail, {%{}, sessions, aggregator}, fn record,
                                                                   {occurrences, sessions, agg} ->
        {record, occurrences} = codex_key(provider, record, occurrences)
        {added, agg} = Aggregator.add(agg, provider, record)
        session = elem(record, 2)
        sessions = if added and session != "", do: MapSet.put(sessions, session), else: sessions
        {occurrences, sessions, agg}
      end)

    {scanned + 1, skipped, sessions, aggregator}
  end

  defp add_file(_entry, _provider, {scanned, skipped, sessions, aggregator}),
    do: {scanned, skipped + 1, sessions, aggregator}

  # A moved or copied rollout repeats its events; the nth equal event of a session
  # is the same event in every copy, while repeats within one rollout stay distinct.
  defp codex_key("codex", {ts, model, session, totals, _, nil, _, _} = record, occurrences)
       when session != "" do
    event = {session, ts, model, totals}
    n = Map.get(occurrences, event, 0) + 1
    {put_elem(record, 5, {event, n}), Map.put(occurrences, event, n)}
  end

  defp codex_key(_provider, record, occurrences), do: {record, occurrences}

  defp prune(state, cutoff) do
    files =
      for {path, entry} <- state.files, entry.mtime_ms >= cutoff, into: %{}, do: {path, entry}

    if map_size(files) == map_size(state.files),
      do: state,
      else: %{state | files: files, dirty: true}
  end

  @doc """
  The machine identity in source fingerprints: `HAL_C2_HOST_ID` when the operator set
  one, else the one saved in `<data>/usage-host-id` the first time, so a container
  recreated with a new hostname over the same HAL-C2 home keeps it.
  """
  def host_id do
    case trim(System.get_env("HAL_C2_HOST_ID")) do
      "" -> saved_host_id(Path.join(HalC2.Paths.data_dir(), "usage-host-id"))
      id -> id
    end
  end

  # `path` is `host_id/0`'s `<data>/usage-host-id`, this MC's own file.
  # sobelow_skip ["Traversal.FileModule"]
  defp saved_host_id(path) do
    with {:ok, text} <- File.read(path), id when id != "" <- String.trim(text) do
      id
    else
      _ ->
        {:ok, name} = :net.gethostname()
        name = to_string(name)
        tmp = "#{path}.#{System.unique_integer([:positive])}"

        # Linked into place whole, so another first scan's identity is never replaced.
        with :ok <- File.mkdir_p(Path.dirname(path)),
             :ok <- File.write(tmp, name <> "\n") do
          _ = :file.make_link(tmp, path)
          File.rm(tmp)
        end

        case File.read(path) do
          {:ok, text} when byte_size(text) > 0 -> String.trim(text)
          _ -> name
        end
    end
  end

  @doc """
  The scan cache this MC writes. Each cache version from 4 on has a file of its own, so
  this MC never overwrites an older one: an MC rolled back to an older release reads
  its own cache, history of deleted transcripts included, and a fresh one starts from
  the newest older cache there is.
  """
  def cache_path, do: cache_path(@cache_version)

  defp cache_path(version) when version < 4,
    do: Path.join(HalC2.Paths.cache_dir(), "usage-scan-cache.bin")

  defp cache_path(version),
    do: Path.join(HalC2.Paths.cache_dir(), "usage-scan-cache.v#{version}.bin")

  defp load_cache(%{loaded: true} = state), do: state

  defp load_cache(state) do
    # The newest cache file there is; versions below 4 share one.
    read =
      Enum.find_value(@cache_version..3//-1, {:error, :enoent}, fn version ->
        case File.read(cache_path(version)) do
          {:error, :enoent} -> nil
          read -> read
        end
      end)

    case read do
      {:ok, binary} ->
        case :erlang.binary_to_term(binary, [:safe]) do
          %{version: version, files: %{} = files, sources: %{} = sources}
          when version in 2..@cache_version ->
            # An entry that is not a parsed transcript is dropped, so that one
            # transcript is read from the start while the rest stay cached.
            files =
              for {path, entry} <- files,
                  valid_entry?(path, entry),
                  into: %{},
                  do: {path, upgrade_entry(entry, version)}

            %{state | files: files, sources: sources, loaded: true}

          _ ->
            %{state | loaded: true}
        end

      _ ->
        %{state | loaded: true}
    end
  rescue
    _ -> %{state | loaded: true}
  end

  defp valid_entry?(path, %{
         size: size,
         mtime_ms: mtime,
         provider: provider,
         records: records,
         tail: tail,
         malformed: malformed,
         position: position
       })
       when is_binary(path) and is_integer(size) and is_integer(mtime) and is_binary(provider) and
              is_list(records) and is_list(tail) and is_integer(malformed) and
              (is_nil(position) or is_tuple(position)),
       do: Enum.all?(records ++ tail, &(is_tuple(&1) and tuple_size(&1) in 6..8))

  defp valid_entry?(_path, _entry), do: false

  # An entry counted by older rules is read again from the start while its transcript is
  # there; one the CLI deleted keeps counting what it held, what older entries lacked at
  # the standard speed and the 5-minute cache rate.
  defp upgrade_entry(entry, @cache_version), do: entry

  defp upgrade_entry(entry, _version) do
    upgrade = &(&1 |> widen() |> timed_key(entry.provider))

    %{
      entry
      | records: Enum.map(entry.records, upgrade),
        tail: Enum.map(entry.tail, upgrade),
        size: -1,
        position: nil
    }
  end

  defp widen(record) when tuple_size(record) == 6, do: Tuple.insert_at(record, 6, nil) |> widen()
  defp widen(record) when tuple_size(record) == 7, do: Tuple.insert_at(record, 7, 0)
  defp widen(record), do: record

  # Grok's keys had no time, so a copy of the same turn read now would not match.
  defp timed_key({ts, model, _, _, _, key, _, _} = record, "grok") when is_binary(key),
    do: put_elem(record, 5, String.replace_suffix(key, ":#{model}", ":#{ts}:#{model}"))

  defp timed_key(record, _provider), do: record

  @doc """
  Remembers that HAL-C2 asked Codex to run `turn` (Codex's turn id) at `tier`, which
  prices the turn when Codex's rollout records no tier for it. Standard is not kept.

  Always `:ok`: the caller is handing over a turn Codex already took, which a price
  must never hold up. A store that is not there is not waited for, and a write that
  fails is logged and the turn priced as its rollout says.
  """
  def asked_codex_tier(turn, tier) when is_binary(turn) do
    with speed when speed != "standard" <- Transcripts.tier(tier),
         store when is_pid(store) <- Process.whereis(HalC2.Store),
         :ok <-
           HalC2.Store.put_meta(
             store,
             @asked_tier <> turn,
             "#{speed} #{System.system_time(:millisecond)}"
           ) do
      :ok
    else
      "standard" -> :ok
      other -> asked_tier_lost(turn, other)
    end
  catch
    kind, reason -> asked_tier_lost(turn, {kind, reason})
  end

  def asked_codex_tier(_turn, _tier), do: :ok

  defp asked_tier_lost(turn, reason) do
    Logger.warning(
      "usage: the tier asked for Codex turn #{turn} was not kept: #{inspect(reason)}"
    )

    :ok
  end

  # The asked tiers by turn; ones older than the retained history are dropped.
  defp asked_tiers(cutoff) do
    {tiers, stale} =
      for {@asked_tier <> turn = key, value} <-
            HalC2.Store.metas(HalC2.Store.path(), @asked_tier),
          reduce: {%{}, []} do
        {tiers, stale} ->
          with [speed, at] <- String.split(value, " "),
               {at, ""} when at >= cutoff <- Integer.parse(at) do
            {Map.put(tiers, turn, speed), stale}
          else
            _ -> {tiers, [{key, nil} | stale]}
          end
      end

    if stale != [], do: HalC2.Store.change_metas(stale)
    tiers
  catch
    # No store on this node (a test that starts usage alone).
    :exit, _ -> %{}
  end

  # Cleared only once the write lands, so a failed write is retried next scan.
  defp persist(%{dirty: false} = state), do: state

  defp persist(state) do
    path = cache_path()
    tmp = path <> ".tmp"

    binary =
      :erlang.term_to_binary(%{
        version: @cache_version,
        files: state.files,
        sources: state.sources
      })

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, binary),
         :ok <- File.rename(tmp, path) do
      %{state | dirty: false}
    else
      _ -> state
    end
  end

  defp real_path(path, depth \\ 0) do
    [root | parts] = Path.split(path)

    Enum.reduce_while(parts, {:ok, root}, fn part, {:ok, prefix} ->
      next = Path.join(prefix, part)

      case :file.read_link_all(next) do
        {:ok, target} when depth < 32 ->
          case real_path(Path.expand(to_string(target), prefix), depth + 1) do
            {:ok, resolved} -> {:cont, {:ok, resolved}}
            error -> {:halt, error}
          end

        {:ok, _} ->
          {:halt, {:error, :eloop}}

        {:error, :einval} ->
          {:cont, {:ok, next}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp volume_id(dir) do
    case File.stat(dir) do
      {:ok, %{major_device: device, inode: inode}} -> "#{device}:#{inode}"
      _ -> ""
    end
  end

  defp map(%{} = value), do: value
  defp map(_), do: %{}

  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(_), do: ""

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
