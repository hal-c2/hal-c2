defmodule HalC2.SearchVisibilityPropTest do
  @moduledoc """
  Whatever becomes of the runs its messages are in, and whenever the search index is made
  again, search finds exactly the messages a thread shows that hold the word.

  A case sends and queues messages, starts, steers, edits, cancels, cuts off and deletes them,
  rewinds past turns and brings those back, and among it starts the MC again, reads every
  thread again, does that beside the commits, or hands the store to an older MC, which knows
  nothing of hidden messages. Threads keep almost nothing in memory, so most of what a rewind
  hides is on disk.

  The reference says of each message what the user did to it. The transcript
  (`HalC2.Projection.Timeline.visible_items/2`) is asked the same, so the two agree on what
  hidden means, and finding in the thread (`HalC2.ThreadFind`) finds what the transcript has.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.{Patch, Search, Store, Streams, StreamState}
  alias HalC2.Projection.Timeline

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "t1"
  @at "2026-11-01T10:00:00.000Z"

  setup do
    previous = Application.get_env(:hal_c2, :stream_hot_items)
    Application.put_env(:hal_c2, :stream_hot_items, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_hot_items, previous),
        else: Application.delete_env(:hal_c2, :stream_hot_items)
    end)
  end

  property "search finds exactly the messages the thread shows",
    numtests: HalC2.Prop.numtests(150),
    max_size: 30 do
    forall steps <- steps() do
      HalC2.Prop.explain(
        fn ->
          HalC2.Prop.scratch_home("search-visibility")
          HalC2.Prop.start_services([{Store, path: Store.home_path()}, Streams, HalC2.Shell])

          try do
            commit([{"thread", @thread, %{"s" => thread()}}])
            :ok = Search.backfill()
            holds?(steps)
          after
            HalC2.Prop.stop_services()
          end
        end,
        fn -> %{steps: steps} end
      )
    end
  end

  # `n` picks one of the messages a step can be about, counted round them.
  defp steps do
    non_empty(
      list(
        frequency([
          {5, :send},
          {4, :queue},
          {3, {:start, nat()}},
          {2, {:steer, nat()}},
          {2, {:edit, nat()}},
          {4, {:cancel, nat()}},
          {1, {:cut_off, nat()}},
          {1, {:delete, nat()}},
          {4, {:rewind, nat()}},
          {2, :unrewind},
          {1, :restart},
          {1, :read_again},
          {1,
           {:read_beside,
            resize(5, list(oneof([:send, :queue, {:cancel, nat()}, {:rewind, nat()}])))}},
          {1,
           {:older_mc,
            resize(4, list(oneof([:send, :queue, {:cancel, nat()}, {:rewind, nat()}])))}}
        ])
      )
    )
  end

  defp holds?(steps) do
    model = Enum.reduce(steps, %{}, &step/2)
    words = for {_, %{words: words}} <- model, word <- words, do: word
    shown = for {_, m} <- model, not m.hidden, do: List.last(m.words)
    Streams.flush_shell(@thread)
    _ = {:sys.get_state(HalC2.Shell), :sys.get_state(Store)}

    found = for word <- words, match?({:ok, %{"matches" => [_]}}, search(word)), do: word
    transcript = transcript(model, queued())

    in_thread = for word <- words, count = find(word), count > 0, do: {word, count}
    in_transcript = for word <- transcript(model, []), do: {word, 1}

    law(:search, Enum.sort(found), Enum.sort(shown)) and
      law(:transcript, Enum.sort(transcript), Enum.sort(shown)) and
      law(:find, Enum.sort(in_thread), Enum.sort(in_transcript))
  end

  defp search(word), do: Search.threads(%{"query" => word})

  defp find(word) do
    {:ok, found} = HalC2.ThreadFind.find(%{"threadId" => @thread, "query" => word})
    found["totalMatches"]
  end

  defp queued do
    for %{"status" => "queued", "id" => id} <- StreamState.list(Streams.state(@thread), "run"),
        do: id
  end

  # The words of the messages the transcript shows, or the queue with its runs `queued`.
  defp transcript(model, queued) do
    state = Streams.state(@thread)

    items =
      for %{"messageId" => id} <- Timeline.visible_items(state, fn _ -> nil end), do: id

    for {id, m} <- model,
        m.state != :deleted,
        id in items or m.run in queued,
        do: List.last(m.words)
  end

  # --- the steps -----------------------------------------------------------------
  # model: message id => %{n, run, state, words, hidden}, `n` the order it was said in and
  # the ordinal of the run made for it, `words` all it ever said, the last being what it says.

  defp step(:send, model), do: say(model, "completed", "turn_start")
  defp step(:queue, model), do: say(model, "queued", nil)

  defp step({:start, n}, model) do
    change(model, n, :queued, fn id, m ->
      commit([run(m.run, %{"status" => "running"}), item(id, m.run, "queued_turn")])
      %{m | state: :started_queued}
    end)
  end

  # The message leaves its queued run, which is cancelled, for the one it steers.
  defp step({:steer, n}, model) do
    case for({_, %{state: :sent, hidden: false, run: run}} <- model, do: run) do
      [] ->
        model

      runs ->
        target = Enum.max(runs)

        change(model, n, :queued, fn id, m ->
          commit([
            run(m.run, %{"status" => "cancelled"}),
            {"message", id, %{"s" => %{"runId" => target}}},
            item(id, target, "steer")
          ])

          %{m | run: target, state: :steered}
        end)
    end
  end

  defp step({:edit, n}, model) do
    change(model, n, :queued, fn id, m ->
      word = "edit#{pad(m.n)}n#{length(m.words)}z"
      commit([{"message", id, %{"s" => %{"text" => word}}}])
      %{m | words: m.words ++ [word]}
    end)
  end

  defp step({:cancel, n}, model) do
    change(model, n, :queued, fn _id, m ->
      commit([run(m.run, %{"status" => "cancelled"})])
      %{m | state: :cancelled, hidden: true}
    end)
  end

  # A started turn is cancelled: only one that came from the queue takes its message along.
  defp step({:cut_off, n}, model) do
    change(model, n, :started_queued, fn _id, m ->
      commit([run(m.run, %{"status" => "cancelled"})])
      %{m | state: :cancelled, hidden: true}
    end)
  end

  defp step({:delete, n}, model) do
    case Enum.sort_by(model, fn {_, m} -> m.n end) do
      [] ->
        model

      messages ->
        {id, m} = Enum.at(messages, rem(n, length(messages)))
        commit([{"message", id, Patch.delete()}, {"turn-item", item_id(id), Patch.delete()}])
        # What it said is still asked for, and nothing says it.
        Map.put(model, id, %{m | hidden: true, state: :deleted})
    end
  end

  # Every run after one of them that is no longer waiting, as a rewind to its checkpoint does.
  defp step({:rewind, n}, model) do
    ran = for {_, m} <- model, m.state in [:sent, :started_queued], uniq: true, do: m.run
    dropped = ran |> Enum.sort() |> Enum.drop(rem(n, max(length(ran), 1)))
    if dropped != [], do: commit(for run <- dropped, do: run(run, %{"status" => "rolled_back"}))

    Map.new(model, fn {id, m} ->
      if m.run in dropped and m.state in [:sent, :started_queued, :steered],
        do: {id, %{m | hidden: true, state: {:rewound, m.state}}},
        else: {id, m}
    end)
  end

  defp step(:unrewind, model) do
    runs = for {_, %{state: {:rewound, _}, run: run}} <- model, uniq: true, do: run
    if runs != [], do: commit(for run <- runs, do: run(run, %{"status" => "completed"}))

    Map.new(model, fn
      {id, %{state: {:rewound, state}} = m} -> {id, %{m | hidden: false, state: state}}
      kept -> kept
    end)
  end

  defp step(:restart, model) do
    restart(fn -> :ok end)
    model
  end

  defp step(:read_again, model) do
    :ok = Search.read_again()
    :ok = Search.backfill()
    model
  end

  # A backfill reads the thread while its stream commits.
  defp step({:read_beside, steps}, model) do
    :ok = Search.read_again()
    backfill = Task.async(&Search.backfill/0)
    model = Enum.reduce(steps, model, &step/2)
    :ok = Task.await(backfill, :infinity)
    model
  end

  # An older MC runs on the store: it indexes as it did, and never says what is hidden. Its
  # last write is after what it hides, and the next start of this one is told by it.
  defp step({:older_mc, steps}, model) do
    model = Enum.reduce(steps ++ [:send], model, &step/2)
    _ = :sys.get_state(Store)

    restart(fn ->
      sql("""
      INSERT OR REPLACE INTO messages (stream, id, role, text, created_at, typed, folded)
      SELECT stream, id, role, text, created_at, typed, folded FROM messages
      """)
    end)

    model
  end

  defp say(model, status, intent) do
    # One the thread kept no message of still had its number.
    n = map_size(model) + 1
    {id, run} = {"m#{pad(n)}", "r#{pad(n)}"}
    word = "word#{pad(n)}"

    message = %{"id" => id, "role" => "user", "text" => word, "runId" => run, "createdAt" => @at}

    commit(
      [
        run(run, %{"id" => run, "ordinal" => n, "status" => status}),
        {"message", id, %{"s" => message}}
      ] ++ if(intent, do: [item(id, run, intent)], else: [])
    )

    state = if intent, do: :sent, else: :queued
    Map.put(model, id, %{n: n, run: run, state: state, words: [word], hidden: false})
  end

  defp change(model, n, state, fun) do
    case model |> Enum.filter(&(elem(&1, 1).state == state)) |> Enum.sort() do
      [] ->
        model

      messages ->
        {id, m} = Enum.at(messages, rem(n, length(messages)))
        Map.put(model, id, fun.(id, m))
    end
  end

  # --- the store ------------------------------------------------------------------

  defp thread do
    %{
      "id" => @thread,
      "projectId" => "p1",
      "title" => "Search",
      "createdAt" => @at,
      "updatedAt" => @at
    }
  end

  defp run(id, fields), do: {"run", id, %{"s" => fields}}

  defp item(message, run, intent) do
    {"turn-item", item_id(message),
     %{
       "s" => %{
         "id" => item_id(message),
         "threadId" => @thread,
         "type" => "user_message",
         "messageId" => message,
         "runId" => run,
         "inputIntent" => intent
       }
     }}
  end

  defp item_id(message), do: "turn-item:user:#{message}"
  defp pad(n), do: String.pad_leading("#{n}", 4, "0")

  defp commit(changes), do: {:ok, _} = Streams.commit(@thread, :thread, changes)

  # The backfill an MC runs as it starts (`HalC2.Application`) included.
  defp restart(while_stopped) do
    Enum.each([HalC2.Shell, Streams, Store], &HalC2.Prop.stop_service/1)
    while_stopped.()
    Enum.each([Store, Streams, HalC2.Shell], &HalC2.Prop.start_service/1)
    :ok = Search.backfill()
  end

  defp sql(sql) do
    {:ok, db} = Exqlite.Sqlite3.open(Store.home_path())
    :ok = Exqlite.Sqlite3.execute(db, sql)
    :ok = Exqlite.Sqlite3.close(db)
  end

  defp law(_law, same, same), do: true

  defp law(law, got, expected) do
    IO.puts("law broken: #{inspect(law)}\n  got #{inspect(got)}\n  expected #{inspect(expected)}")
    false
  end
end
