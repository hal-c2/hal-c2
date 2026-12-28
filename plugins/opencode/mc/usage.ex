defmodule HalC2Plugins.Opencode.Usage do
  @moduledoc """
  OpenCode's own history as usage sources (`HalC2.Plugins.UsageSource`): one source for
  each data folder an instance or OpenCode itself uses, however many share it.

  An instance's folder is the one its environment names in `OPENCODE_DATA_DIR` (several,
  parted by commas) or `XDG_DATA_HOME`, else the MC's own, else
  `~/.local/share/opencode`. The databases there (`opencode.db`, and one for each release
  channel) are only ever read, on every scan: SQLite leaves everything but the counts of
  each reply behind. A reply counts once, though a fork copies it under a new id, and so
  does what OpenCode 2 spent on a compaction, which it keeps on a message of its own.

  OpenCode writes a cost of zero for a paid plan and an unknown rate alike, so only a cost
  above zero, or the zero of its gateways' free models, is what a reply cost; the MC prices
  the rest. The reseller OpenCode Go has rates of its own in the MC's price table, under
  `opencode_go/`. History from before OpenCode kept a database is not read.
  """

  alias Exqlite.Sqlite3

  @folder_variables ~w(OPENCODE_DATA_DIR XDG_DATA_HOME)
  @database ~r/\Aopencode(?:-[a-zA-Z0-9_-]+)?\.db\z/
  # As far back as the usage page reads any history (`HalC2.Usage`).
  @retention_ms 90 * 24 * 60 * 60 * 1000
  @gateways ~w(opencode opencode-go)
  # Free models of the gateways whose names do not end in `-free`.
  @free ~w(opencode/big-pickle opencode-go/beam-contributor)

  # What each table keeps a model's spend in.
  @tables %{
    "message" => "json_extract(data, '$.role') = 'assistant'",
    "session_message" => "type IN ('assistant', 'compaction')"
  }

  @doc "The sources of the instances in `settings`, those of the MC's settings document."
  def sources(settings) do
    since = System.system_time(:millisecond) - @retention_ms

    {sources, _counted} =
      for folder <- folders(settings),
          databases = databases(folder),
          databases != [],
          reduce: {[], MapSet.new()} do
        {sources, counted} ->
          {source, counted} = source(folder, databases, since, counted)
          {[source | sources], counted}
      end

    Enum.reverse(sources)
  end

  # History in the default folder counts too when every instance was moved elsewhere.
  defp folders(settings) do
    own =
      for {_id, %{"driver" => "opencode"} = instance} <- settings["providerInstances"] || %{},
          do: variables(instance["environment"])

    mc = for name <- @folder_variables, value = System.get_env(name), into: %{}, do: {name, value}

    [%{} | own]
    |> Enum.flat_map(&(named(&1) || named(mc) || [default()]))
    |> Enum.map(&(HalC2.Paths.canonical(&1) || &1))
    |> Enum.uniq()
  end

  defp variables(variables) do
    for %{"name" => name, "value" => value} when name in @folder_variables and is_binary(value) <-
          List.wrap(variables),
        into: %{},
        do: {name, value}
  end

  defp named(variables) do
    home = HalC2.Paths.user_home()

    folders =
      for folder <- String.split(variables["OPENCODE_DATA_DIR"] || "", ","),
          folder = String.trim(folder),
          folder != "",
          do: folder |> HalC2.Paths.expand_home(home) |> Path.expand()

    data = String.trim(variables["XDG_DATA_HOME"] || "")

    cond do
      folders != [] -> folders
      Path.type(data) == :absolute -> [Path.join(data, "opencode")]
      true -> nil
    end
  end

  defp default, do: Path.join([HalC2.Paths.user_home(), ".local", "share", "opencode"])

  # A folder an instance names in its settings, only ever read.
  # sobelow_skip ["Traversal.FileModule"]
  defp databases(folder) do
    case File.ls(folder) do
      {:ok, names} ->
        for name <- Enum.sort(names),
            name =~ @database,
            path = Path.join(folder, name),
            File.regular?(path),
            do: path

      _ ->
        []
    end
  end

  defp source(folder, databases, since, counted) do
    {records, failed, counted} =
      Enum.reduce(databases, {[], [], counted}, fn path, {records, failed, counted} ->
        case read(path, since) do
          {:ok, rows} ->
            {records, counted} = Enum.reduce(rows, {records, counted}, &count/2)
            {records, failed, counted}

          {:error, _reason} ->
            {records, [Path.basename(path) | failed], counted}
        end
      end)

    source = %{"id" => folder, "label" => "OpenCode", "records" => Enum.reverse(records)}

    {if(failed == [],
       do: source,
       else:
         Map.put(
           source,
           "error",
           "#{failed |> Enum.reverse() |> Enum.join(", ")} could not be read; usage is incomplete."
         )
     ), counted}
  end

  # A copy a fork made has another id, and the time, model and counts of the reply.
  defp count([id, session, created, data], {records, counted}) do
    with {:ok, message} <- JSON.decode(data),
         %{} = record <- record(message, session, created) do
      copy = Map.delete(record, "session")

      if id in counted or copy in counted,
        do: {records, counted},
        else: {[record | records], counted |> MapSet.put(id) |> MapSet.put(copy)}
    else
      _ -> {records, counted}
    end
  end

  defp record(message, session, created) do
    named = map(message["model"])
    model = text(named["id"]) || text(named["modelID"]) || text(message["modelID"])
    provider = text(named["providerID"]) || text(message["providerID"])
    used = map(message["tokens"])
    cache = map(used["cache"])
    reasoning = tokens(used["reasoning"])
    started = map(message["time"])["created"]
    cost = message["cost"]
    paid? = is_number(cost) and cost > 0

    counts = %{
      "inputTokens" => tokens(used["input"]),
      "cachedInputTokens" => tokens(cache["read"]),
      "cacheCreationTokens" => tokens(cache["write"]),
      # OpenCode counts reasoning beside the output.
      "outputTokens" => tokens(used["output"]) + reasoning,
      "reasoningTokens" => reasoning
    }

    with true <- model != nil and (paid? or Enum.any?(counts, fn {_, n} -> n > 0 end)),
         {:ok, at} <-
           DateTime.from_unix(if(is_integer(started), do: started, else: created), :millisecond) do
      Map.merge(counts, %{
        "at" => DateTime.to_iso8601(at),
        "session" => session,
        "model" => model,
        "rateModel" =>
          if(provider == "opencode-go" and not String.contains?(model, "/"),
            do: "opencode_go/" <> model
          ),
        "costUsd" => if(paid? or (cost == 0 and free?(provider, model)), do: cost)
      })
    else
      _ -> nil
    end
  end

  defp free?(provider, model),
    do:
      provider in @gateways and
        (String.ends_with?(model, "-free") or "#{provider}/#{model}" in @free)

  # `[id, session id, creation time, JSON]` of each message that may hold spend.
  defp read(path, since) do
    with {:ok, db} <- Sqlite3.open(path, mode: :readonly) do
      try do
        # A database OpenCode holds locked is read at the next scan, not waited for.
        with :ok <- Sqlite3.execute(db, "PRAGMA busy_timeout = 100"),
             {:ok, tables} <-
               rows(db, "SELECT name FROM sqlite_master WHERE type = 'table'", []) do
          case for [name] <- tables, is_map_key(@tables, name), do: name do
            [] -> {:error, :no_messages}
            tables -> messages(db, tables, since)
          end
        end
      after
        Sqlite3.close(db)
      end
    end
  end

  defp messages(db, tables, since) do
    Enum.reduce_while(tables, {:ok, []}, fn table, {:ok, read} ->
      # Bodies can be hundreds of megabytes, so SQLite takes the counts out of them.
      sql = """
      SELECT id, session_id, time_created, json_object(
        'tokens', data -> '$.tokens', 'cost', data -> '$.cost', 'model', data -> '$.model',
        'modelID', data -> '$.modelID', 'providerID', data -> '$.providerID',
        'time', data -> '$.time')
      FROM #{table}
      WHERE time_created >= ?1 AND CASE WHEN json_valid(data) THEN #{@tables[table]} END
      ORDER BY time_created, id
      """

      case rows(db, sql, [since]) do
        {:ok, rows} -> {:cont, {:ok, read ++ rows}}
        error -> {:halt, error}
      end
    end)
  end

  defp rows(db, sql, values) do
    with {:ok, statement} <- Sqlite3.prepare(db, sql) do
      try do
        with :ok <- Sqlite3.bind(statement, values), do: Sqlite3.fetch_all(db, statement)
      after
        Sqlite3.release(db, statement)
      end
    end
  end

  defp tokens(n) when is_number(n) and n > 0, do: trunc(n)
  defp tokens(_), do: 0

  defp text(text) when is_binary(text) and text != "", do: text
  defp text(_), do: nil

  defp map(%{} = map), do: map
  defp map(_), do: %{}
end
