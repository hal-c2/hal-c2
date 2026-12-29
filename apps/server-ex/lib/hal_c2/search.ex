defmodule HalC2.Search do
  @moduledoc """
  Thread search (`orchestration.searchThreads`): finished user and assistant
  messages whose text contains the query, one match per active thread, preferring
  what the user wrote. Messages are indexed in `HalC2.Store` as they finish, with whether
  a person typed them and whether the transcript shows them (`HalC2.Projection.Timeline`):
  a rollback or a cancelled queued message hides what was said, and changes only its run.
  Quotes are indexed as the words the reader sees, not as the link.

  The index is written after the commit, so it can miss one: the MC is killed between the
  two, the store refuses a batch, or an older MC or an import with no MC running wrote the
  log. Each batch says which changes it is, and the store keeps how far into its log each
  thread has got (`HalC2.Store.index_messages/4`). A start reads on from there in the threads
  that are behind, and no others (`backfill/0`).
  """

  alias HalC2.{Store, StreamState}
  alias HalC2.Orchestration.SideChat
  alias HalC2.Projection.Timeline

  @roles ["user", "assistant"]
  @snippet 240
  # How many turn items are read together.
  @page 200
  @not_typed ~w(senderThreadId scheduledTaskId notification delegatedCompletion providerWake)
  # What a run's change can hide or show, and what the index is made from.
  @kinds ~w(message turn-item run)

  @doc """
  Indexes what `events` changed, from the stream `before` them and once they are committed:
  the messages they finished or deleted, and whether those of a run they rolled back or
  cancelled, or brought back from that, are still shown. `searched` is how far the last call
  got, and this answers how far it did: most commits have nothing to index and leave it
  (`caught_up/3`).

  A run rolled back or brought back has its messages read here, from disk for an older run,
  while the stream waits: a rewind past many turns takes that long. Read after the commit was
  answered and told to the clients, what they were told is gone would be found until then.
  """
  @spec index(String.t(), [map], StreamState.t(), StreamState.t(), non_neg_integer) ::
          non_neg_integer
  def index(stream_id, events, before, stream, searched) do
    messages = StreamState.get(stream, "message")
    thread = StreamState.get(stream, "thread")[stream_id]

    entries =
      for %{kind: "message", entity: id} <- events,
          entry = entry(id, messages[id], thread),
          uniq: true,
          do: entry

    {was, runs} = {StreamState.get(before, "run"), StreamState.get(stream, "run")}

    changed =
      for %{kind: "run", entity: id} <- events,
          was[id]["status"] != runs[id]["status"],
          Timeline.hides?(was[id]) or Timeline.hides?(runs[id]),
          do: id

    touched =
      for %{kind: kind, entity: id} when kind in ["message", "turn-item"] <- events,
          do: {kind, StreamState.get(stream, kind)[id]}

    case entries ++ shown(stream, changed ++ hiding(touched, stream)) do
      [] ->
        searched

      entries ->
        Store.index_messages(Store, stream_id, entries, {searched, stream.seq})
        stream.seq
    end
  end

  @doc """
  Says that what a stream committed after `searched` had nothing to index, as it stops, so the
  next start does not look for it.
  """
  @spec caught_up(String.t(), StreamState.t(), non_neg_integer) :: :ok
  def caught_up(_stream_id, %{seq: seq}, seq), do: :ok

  def caught_up(stream_id, stream, searched),
    do: Store.index_messages(Store, stream_id, [], {searched, stream.seq})

  # Whether the messages of `runs` are shown, for the index.
  defp shown(state, runs) do
    for {id, visible?} <- Timeline.visible_messages(state, Enum.uniq(runs)),
        do: {id, :hidden, not visible?}
  end

  # The runs that hide messages, among those of `entities` (`{kind, entity}`): messages, and
  # the turn items that show them.
  defp hiding(entities, state) do
    runs = StreamState.get(state, "run")

    for {kind, %{"runId" => run} = entity} <- entities,
        kind == "message" or entity["type"] == "user_message",
        Timeline.hides?(runs[run]),
        do: run
  end

  @doc """
  Indexes the messages among `changed` (`%{kind: kind, entity: id}`) and of its runs as
  `state` has them, and forgets those it has no finished text of: for a stream that lost
  changes the index was made with (`HalC2.StreamState.load/3`), and for one that has more than
  the index (`backfill/0`), whose `range` of the log `changed` is.
  """
  @spec reindex(
          String.t(),
          [map],
          StreamState.t(),
          GenServer.server(),
          nil | {non_neg_integer, non_neg_integer}
        ) :: :ok
  def reindex(stream_id, changed, state, store, range \\ nil) do
    ids = for %{kind: "message", entity: id} <- changed, uniq: true, do: id
    messages = StreamState.lookup(state, Enum.map(ids, &{"message", &1}))
    thread = StreamState.get(state, "thread")[stream_id]

    entries = for id <- ids, do: entry(id, messages[{"message", id}], thread) || {id, :deleted}
    runs = for %{kind: "run", entity: id} <- changed, do: id

    # What changed can be on disk by now. A page at a time, as an item can hold a lot.
    items = for %{kind: "turn-item", entity: id} <- changed, uniq: true, do: {"turn-item", id}

    hiding =
      items
      |> Enum.chunk_every(@page)
      |> Enum.flat_map(&hiding(entities(StreamState.lookup(state, &1)), state))

    entries = entries ++ shown(state, runs ++ hiding(entities(messages), state) ++ hiding)
    if entries != [] or range, do: Store.index_messages(store, stream_id, entries, range)
    :ok
  end

  defp entities(found), do: for({{kind, _id}, entity} <- found, do: {kind, entity})

  @doc """
  Indexes what the index does not have yet: every message of the threads this version never
  read, and what changed since in those it is behind on. Returns once the store has written it.
  """
  def backfill do
    path = Store.path()

    case unread(path) do
      [] ->
        :ok

      threads ->
        long = MapSet.new(Store.legacy_streams(path, StreamState.max_legacy()))

        for {id, seq} <- threads do
          long? = id in long
          # Nothing indexed yet is all to index, and whole takes one read of the log, not two.
          if seq in [nil, 0],
            do: index_stored(path, id, long?),
            else: catch_up(path, id, seq, long?)
        end

        # The index is written by casts, which are done once a call after them is answered.
        _ = Store.change_metas([])
        :ok
    end
  end

  # A thread an import has not finished is left to it: the import indexes it when it lands,
  # and a stream opened on it now would miss the rest it then writes.
  defp unread(path) do
    with [_ | _] = threads <- Store.unread_threads(path) do
      unfinished = HalC2.Import.PreviousInstall.unfinished(path)
      Enum.reject(threads, fn {id, _seq} -> id in unfinished end)
    end
  end

  # What a thread's stream commits while it is read here may be indexed first and then
  # written over with what was read, so what changed since is indexed again until nothing has.
  defp index_stored(path, id, long?) do
    seq = read(path, id, long?, &{index_thread(id, &1), &1.seq}) |> elem(1)
    catch_up(path, id, seq, long?)
  end

  defp catch_up(path, id, seq, long?) do
    changed = &[Map.take(&1, [:kind, :entity]) | &2]

    case Store.reduce_stream(path, id, seq, [], changed, kinds: @kinds) do
      [] ->
        :ok

      changed ->
        index = &{reindex(id, changed, &1, Store, {seq, &1.seq}), &1.seq}
        catch_up(path, id, read(path, id, long?, index) |> elem(1), long?)
    end
  end

  # `fun` of a thread's state, read from disk without opening its stream: opening
  # every thread at boot is what this read must not do. Only a `long` one, whose older
  # MC's whole snapshot is too big to read at once, is read through its stream, which
  # migrates it a page at a time (and `HalC2.Streams.Migrations` opens at boot anyway).
  defp read(path, id, long?, fun) do
    if long? and Process.whereis(HalC2.Streams) != nil,
      do: HalC2.Streams.read(id, fun),
      else: StreamState.load_read(path, id, fun)
  end

  @doc """
  Indexes all of a thread's messages from its loaded `state`, in place of what the index had
  of it, as an import needs.
  """
  def index_thread(id, state, store \\ Store) do
    thread = StreamState.get(state, "thread")[id]

    entries =
      for message <- StreamState.all(state, "message"),
          entry = entry(message["id"], message, thread),
          do: entry

    hiding = for run <- StreamState.list(state, "run"), Timeline.hides?(run), do: run["id"]
    Store.index_messages(store, id, entries ++ shown(state, hiding), {nil, state.seq})
  end

  @doc """
  Whether the index says who typed every message, so turns can be counted from it. What an
  older MC wrote does not say until it is read (`backfill/0`).
  """
  def read?, do: not Enum.any?(unread(Store.path()), &match?({_id, nil}, &1))

  defp entry(id, nil, _thread), do: {id, :deleted}

  defp entry(id, %{"role" => role} = message, thread) when role in @roles do
    if message["streaming"] != true,
      do: {id, role, text(message), message["createdAt"], typed?(message, thread)}
  end

  defp entry(_id, _message, _thread), do: nil

  defp text(%{"text" => text} = message) when is_binary(text) do
    text
    |> HalC2.ComposerContext.as_sent(message["attachments"])
    |> HalC2.ComposerContext.plain_citations()
  end

  defp text(_message), do: ""

  @doc """
  Whether the user typed `message` in `thread`. What an agent, a schedule or the MC sent has
  the role of a user's message too, and so does what a fork copied from its source, which
  keeps the time it was first sent.
  """
  @spec typed?(map, map) :: boolean
  def typed?(%{"role" => "user"} = message, thread) do
    not Enum.any?(@not_typed, &(message[&1] not in [nil, :null])) and
      not (get_in(thread, ["lineage", "relationshipToParent"]) == "fork" and
             message["createdAt"] < thread["createdAt"])
  end

  def typed?(_message, _thread), do: false

  @doc """
  Searches with `query` (trimmed, 2 to 200 characters) for up to `limit` (1 to 50,
  default 50) threads, as the contract's `OrchestrationSearchThreadsInput` allows.
  """
  @spec threads(map) :: {:ok, map} | {:error, String.t()}
  def threads(input) do
    query = if is_binary(input["query"]), do: String.trim(input["query"])
    limit = Map.get(input, "limit", 50)

    cond do
      # Measured once folded too: a query of accent marks alone has no words left to look for.
      query == nil or String.length(query) > 200 or
          String.length(Enum.join(words(query), " ")) < 2 ->
        {:error, "Invalid search: the query must be 2 to 200 characters."}

      not is_integer(limit) or limit not in 1..50 ->
        {:error, "Invalid search: the limit must be 1 to 50."}

      true ->
        {:ok, %{"matches" => matches(query, limit)}}
    end
  end

  defp matches(query, limit, checked \\ []) do
    patterns =
      for word <- words(query), do: "%" <> String.replace(word, ~r/[!%_]/, "!\\0") <> "%"

    active =
      for {{_mc, id}, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
          row["archivedAt"] == nil and row["deletedAt"] == nil,
          not SideChat.side_chat?(row),
          into: %{},
          do: {id, row}

    Store.path()
    |> Store.search_messages(patterns, 2_000)
    |> Enum.filter(fn {thread_id, _, _, _, _} -> Map.has_key?(active, thread_id) end)
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.map(fn {thread_id, found} ->
      # Newest first already; a user message wins over an assistant one.
      {_, id, role, text, at} = Enum.find(found, &(elem(&1, 2) == "user")) || hd(found)
      thread = active[thread_id]

      {thread["updatedAt"] || "", {thread_id, id, text},
       %{
         "threadId" => thread_id,
         "projectId" => thread["projectId"],
         "source" => role,
         "messageCreatedAt" => at
       }}
    end)
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Enum.take(limit)
    |> current(query, limit, checked)
  end

  # The index follows commits, so it still has a message as it was before its rows were
  # damaged, until its thread is loaded (`HalC2.StreamState.load/3`). A thread no stream
  # has open is loaded now if the message found in it has such a row, and then searched
  # again: `checked` threads are not looked at twice.
  defp current(found, query, limit, checked) do
    asked = for {_, {thread_id, id, _}, _} <- found, thread_id not in checked, do: {thread_id, id}

    case stale(asked) do
      [] ->
        # Only the kept matches pay for a snippet.
        for {_, {_, _, text}, match} <- found, do: Map.put(match, "snippet", snippet(text, query))

      stale ->
        Enum.each(stale, &HalC2.Streams.read(&1, fn _ -> :ok end))
        matches(query, limit, Enum.map(asked, &elem(&1, 0)) ++ checked)
    end
  end

  defp stale(asked) do
    closed =
      for {id, _} = one <- asked, Registry.lookup(HalC2.Streams.Registry, id) == [], do: one

    path = Store.path()

    for {thread_id, id} <- closed,
        path
        |> Store.reduce_stream(
          thread_id,
          Store.snapshot_seq(path, thread_id),
          [],
          &[&1 | &2],
          kinds: ["message"],
          entities: [id]
        )
        |> Enum.reverse()
        |> StreamState.damaged?(),
        do: thread_id
  end

  # The words of a query, folded: a message matches when it holds every one, in any order,
  # so a short word such as "в" is checked on its own and not as part of the whole phrase.
  defp words(query), do: query |> HalC2.TextFold.fold() |> String.split()

  # The text around the first match, cut to fit, without the markup HAL-C2
  # wraps around what it hands an agent (a delegated task's result, with its
  # task and thread ids), so a reader sees words, never ids.
  defp snippet(text, query) do
    text = text |> unwrap() |> String.replace(~r/\s+/u, " ") |> String.trim()

    if String.length(text) <= @snippet do
      text
    else
      body = @snippet - 4
      folded = HalC2.TextFold.fold(text)
      # The whole phrase if it is there as written, else its longest word.
      needle =
        if :binary.match(folded, HalC2.TextFold.fold(query)) != :nomatch,
          do: HalC2.TextFold.fold(query),
          else: query |> words() |> Enum.max_by(&String.length/1)

      index = :binary.match(folded, needle)

      match =
        case index do
          {byte, _} -> folded |> binary_part(0, byte) |> String.length()
          :nomatch -> 0
        end

      start = min(max(match - 72, 0), String.length(text) - body)
      cut = String.slice(text, start, body)

      "#{if start > 0, do: "…"}#{cut}#{if start + body < String.length(text), do: "…"}"
    end
  end

  # Drops the tags HAL-C2 wraps around what it hands an agent (a delegated
  # task's result, a composer's context envelope), opening and closing, and
  # leaves every other tag, such as `<a href="…">` or `Vec<String>`, as written.
  defp unwrap(text) do
    Regex.replace(
      ~r{</?(?:delegated_task_result|hal_c2_context|context)(?:\s+[\w:-]+="[^"]*")*\s*/?>}u,
      text,
      " "
    )
  end
end
