defmodule HalC2.SearchBackfillTest do
  # Uses the MC-wide named Store and Streams.
  use ExUnit.Case, async: false

  alias HalC2.{Search, Store}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    :ok
  end

  defp thread(id) do
    message = %{"s" => %{"id" => "m-#{id}", "role" => "user", "text" => "said in #{id}"}}

    {:ok, _} =
      Store.append([
        {:thread, id, [{"thread", id, %{"s" => %{"id" => id}}}, {"message", "m-#{id}", message}]}
      ])
  end

  defp indexed?(id), do: Store.search_messages(Store.path(), "%said in #{id}%", 10) != []

  defp open?(id), do: Registry.lookup(HalC2.Streams.Registry, id) != []

  # Entities come back from JSON, so a typed message can carry explicit nulls
  # (`:null`) for the fields that would make it not typed. It still indexes as
  # typed.
  test "a typed message with stored nulls indexes as typed" do
    # As `:json.decode` gives a stored entity: explicit nulls are `:null`.
    message =
      :json.decode("""
      {"id": "m-th-null", "role": "user", "text": "said with nulls",
       "createdAt": "2026-11-01", "senderThreadId": null,
       "scheduledTaskId": null, "notification": null}
      """)

    state =
      Enum.reduce(
        [{"thread", %{"id" => "th-null"}}, {"message", message}],
        HalC2.StreamState.new(),
        fn {kind, entity}, state ->
          HalC2.StreamState.apply_event(state, %{
            seq: 1,
            kind: kind,
            entity: entity["id"],
            patch: %{"s" => entity},
            at: 1_788_256_800_000
          })
        end
      )

    {:ok, _} =
      Store.append([
        {:thread, "th-null", [{"thread", "th-null", %{"s" => %{"id" => "th-null"}}}]}
      ])

    :ok = Search.index_thread("th-null", state)
    _ = :sys.get_state(Store)

    assert [{"th-null", "2026-11-01", 1}] = Store.typed_messages_since(Store.path(), "2000-01-01")

    assert Search.read?()
    unread()
    refute Search.read?()
  end

  # As the version before left them: every message searchable, a quote as its link.
  test "what an older MC indexed is read again: what is hidden goes, a quote reads as shown" do
    quote_link =
      "[Assistant quote](hal-c2-citation://v1/env/thread/msg?text=two+words&comment=why+so" <>
        "&start=0&end=9&prefix=zebra&suffix=giraffe)"

    {:ok, _} =
      Store.append([
        {:thread, "th-old",
         [
           {"thread", "th-old", %{"s" => %{"id" => "th-old"}}},
           {"run", "r1", %{"s" => %{"id" => "r1", "ordinal" => 1, "status" => "rolled_back"}}},
           {"run", "r2", %{"s" => %{"id" => "r2", "ordinal" => 2, "status" => "cancelled"}}},
           {"run", "r3", %{"s" => %{"id" => "r3", "ordinal" => 3, "status" => "queued"}}},
           said("m1", "r1", "needle rewound"),
           said("m2", "r2", "needle cancelled"),
           said("m3", "r3", "needle queued"),
           said("m4", nil, "see #{quote_link}")
         ]}
      ])

    old =
      for {id, text} <- [
            {"m1", "needle rewound"},
            {"m2", "needle cancelled"},
            {"m3", "needle queued"},
            {"m4", "see #{quote_link}"}
          ],
          do: {id, "user", text, "2026-11-01", true}

    Store.index_messages("th-old", old)
    unread()
    refute Search.read?()

    :ok = Search.backfill()

    assert texts("needle") == ["needle queued"]
    assert texts("two words") == ["see two words\nComment: why so"]
    assert texts("why so") == texts("two words")
    for hidden <- ~w(zebra giraffe citation assistant), do: assert(texts(hidden) == [])

    assert Search.read?()
  end

  # A thread imported from T3 Code has that prompt as the message's text.
  test "the prompt an agent got for images without words is not indexed" do
    prompt =
      "[User attached one or more files without additional text. Respond using the conversation context and the attached files.]"

    {"message", id, %{"s" => message}} = said("m1", nil, prompt)
    images = Map.put(message, "attachments", [%{"id" => "a1", "type" => "image"}])

    {:ok, _} =
      Store.append([
        {:thread, "th-images",
         [
           {"thread", "th-images", %{"s" => %{"id" => "th-images"}}},
           {"message", id, %{"s" => images}},
           said("m2", nil, "needle")
         ]}
      ])

    :ok =
      HalC2.StreamState.load_read(
        Store.path(),
        "th-images",
        &Search.index_thread("th-images", &1)
      )

    _ = :sys.get_state(Store)
    assert texts("needle") == ["needle"]
    assert texts("attached files") == []
  end

  # A rewind of a thread nobody has open, whose runs are on disk by then.
  test "what a rewind hides is not found, and is again once it is brought back" do
    {:ok, _} =
      Store.append([
        {:thread, "th-1",
         [
           {"thread", "th-1", %{"s" => %{"id" => "th-1"}}},
           {"run", "r1", %{"s" => %{"id" => "r1", "ordinal" => 1, "status" => "completed"}}},
           said("m1", "r1", "needle asked")
         ]}
      ])

    :ok = Search.backfill()
    refute open?("th-1")

    for {status, found} <- [{"rolled_back", []}, {"completed", ["needle asked"]}] do
      {:ok, _} =
        HalC2.Streams.commit("th-1", :thread, [{"run", "r1", %{"s" => %{"status" => status}}}])

      _ = :sys.get_state(Store)
      assert texts("needle") == found
    end
  end

  # The backfill indexes the thread as it read it, over what was indexed meanwhile.
  test "a rewind while the backfill reads its thread is not undone by what it read" do
    ids = for n <- 1..2_000, do: "m#{n}"

    {:ok, _} =
      Store.append([
        {:thread, "th-1",
         [
           {"thread", "th-1", %{"s" => %{"id" => "th-1"}}},
           {"run", "r1", %{"s" => %{"id" => "r1", "ordinal" => 1, "status" => "completed"}}}
           | for(id <- ids, do: said(id, "r1", "needle asked"))
         ]}
      ])

    backfill = held_backfill("th-1", ids)

    {:ok, _} =
      HalC2.Streams.commit("th-1", :thread, [
        {"run", "r1", %{"s" => %{"status" => "rolled_back"}}}
      ])

    _ = :sys.get_state(Store)
    true = :erlang.resume_process(backfill.pid)
    :ok = Task.await(backfill, 60_000)
    _ = :sys.get_state(Store)
    assert texts("needle") == []
  end

  # The backfill reads what changed in a thread and then the thread, which may have rewound
  # past that and moved it to disk in between.
  test "a message is indexed again as hidden when only the disk still has it" do
    keep_in_memory(1)

    {:ok, _} = HalC2.Streams.commit("th-1", :thread, [{"thread", "th-1", %{"s" => %{}}}])

    for n <- 1..6 do
      {:ok, _} =
        HalC2.Streams.commit("th-1", :thread, [
          {"run", "r#{n}", %{"s" => %{"id" => "r#{n}", "ordinal" => n, "status" => "completed"}}},
          said("m#{n}", "r#{n}", "needle #{n}"),
          {"turn-item", "i#{n}",
           %{"s" => %{"type" => "user_message", "messageId" => "m#{n}", "runId" => "r#{n}"}}}
        ])
    end

    {:ok, _} = HalC2.Streams.commit("th-1", :thread, [status("r1", "rolled_back")])
    stop_supervised!(HalC2.Streams)

    for changed <- [%{kind: "message", entity: "m1"}, %{kind: "turn-item", entity: "i1"}] do
      Store.index_messages("th-1", [{"m1", "user", "needle 1", "2026-11-01", true}])

      HalC2.StreamState.load_read(Store.path(), "th-1", fn state ->
        refute is_map_key(HalC2.StreamState.get(state, "message"), "m1")
        :ok = Search.reindex("th-1", [changed], state, Store)
      end)

      _ = :sys.get_state(Store)
      refute "needle 1" in texts("needle"), "still found after its #{changed.kind} changed"
    end
  end

  test "a message cancelled and moved to disk while the backfill reads what changed stays hidden" do
    keep_in_memory(1)
    {word, changed, state} = cancelled_between(1)

    assert changed == [{"message", "m1"}]
    refute is_map_key(HalC2.StreamState.get(state, "message"), "m1")
    refute is_map_key(HalC2.StreamState.get(state, "turn-item"), "i1")
    assert texts(word) == []
  end

  # The index follows commits, so a stop between the two leaves it behind the log, as an
  # older MC does that hides a run: it writes no message then.
  test "the next start indexes what was committed and never indexed" do
    asked("th-1", "r1")
    asked("th-2", "r2")
    :ok = Search.backfill()
    assert length(texts("needle")) == 2

    stop_supervised!(HalC2.Streams)
    {:ok, _} = Store.append([{:thread, "th-1", [status("r1", "rolled_back")]}])
    {:ok, _} = Store.append([{:thread, "th-2", [said("m2", "r2", "needle more")]}])
    restart()

    assert Enum.sort(texts("needle")) == ["needle in th-2", "needle more"]
  end

  test "what the store refused to index is indexed by the next start" do
    asked("th-1", "r1")
    :ok = Search.backfill()

    refusing(fn ->
      {:ok, _} = HalC2.Streams.commit("th-1", :thread, [status("r1", "rolled_back")])
    end)

    # A later batch that is taken does not make up for it.
    {:ok, _} = HalC2.Streams.commit("th-1", :thread, [said("m2", nil, "needle after")])
    restart()

    assert texts("needle") == ["needle after"]
  end

  test "a start whose reading the store refused is made up for by the next" do
    asked("th-1", "r1")
    refusing(&Search.backfill/0)
    assert texts("needle") == []

    restart()
    assert texts("needle") == ["needle in th-1"]
  end

  # A stream that stops says what it committed had nothing to index, so a start after a clean
  # stop reads no thread's log.
  test "a clean stop leaves no thread for the next start to read" do
    asked("th-1", "r1")
    asked("th-2", "r2")
    :ok = Search.backfill()

    # A run's start shows no message and hides none.
    {:ok, _} = HalC2.Streams.commit("th-1", :thread, [said("m2", "r1", "needle two")])
    {:ok, _} = HalC2.Streams.commit("th-1", :thread, [status("r1", "running")])
    _ = :sys.get_state(Store)
    assert [{"th-1", _}] = Store.unread_threads(Store.path())

    stop_supervised!(HalC2.Streams)
    _ = :sys.get_state(Store)
    assert Store.unread_threads(Store.path()) == []
  end

  defp asked(thread, run) do
    {:ok, _} =
      Store.append([
        {:thread, thread,
         [
           {"thread", thread, %{"s" => %{"id" => thread}}},
           {"run", run, %{"s" => %{"id" => run, "ordinal" => 1, "status" => "completed"}}},
           said("m-#{thread}", run, "needle in #{thread}")
         ]}
      ])
  end

  defp status(run, status), do: {"run", run, %{"s" => %{"status" => status}}}

  # The MC again, over the same store.
  defp restart do
    path = Store.path()
    for child <- [HalC2.Streams, Store], do: stop_supervised(child)
    start_supervised!({Store, path: path})
    start_supervised!(HalC2.Streams)
    :ok = Search.backfill()
    _ = :sys.get_state(Store)
  end

  # `fun` with every new message, and every change to one, refused by the store.
  defp refusing(fun) do
    for {name, on} <- [refuse_new: "INSERT", refuse_change: "UPDATE"] do
      sql("""
      CREATE TRIGGER #{name} BEFORE #{on} ON messages
      BEGIN SELECT RAISE(ABORT, 'refused'); END
      """)
    end

    fun.()
    _ = :sys.get_state(Store)
    for name <- ~w(refuse_new refuse_change), do: sql("DROP TRIGGER #{name}")
  end

  defp sql(sql) do
    {:ok, db} = Exqlite.Sqlite3.open(Store.path())
    :ok = Exqlite.Sqlite3.execute(db, "PRAGMA busy_timeout = 5000")
    :ok = Exqlite.Sqlite3.execute(db, sql)
    :ok = Exqlite.Sqlite3.close(db)
  end

  # As an older MC leaves every thread.
  defp unread do
    _ = :sys.get_state(Store)
    sql("UPDATE streams SET searched = NULL")
  end

  # A thread's queued message, changed since it was indexed, that is cancelled and moved to
  # disk after the backfill found it changed and before it read the thread: the word the
  # message says, what was found changed and the thread as read. Tried on another thread when
  # the backfill read this one before it was held.
  defp cancelled_between(try) when try <= 50 do
    {thread, word} = {"th-#{try}", "needle-#{try}-"}

    turn = fn n, status, text ->
      [
        {"run", "r#{n}", %{"s" => %{"id" => "r#{n}", "ordinal" => n, "status" => status}}},
        said("m#{n}", "r#{n}", text),
        {"turn-item", "i#{n}",
         %{
           "s" => %{
             "type" => "user_message",
             "inputIntent" => "queued_turn",
             "messageId" => "m#{n}",
             "runId" => "r#{n}"
           }
         }}
      ]
    end

    commit = &({:ok, _} = HalC2.Streams.commit(thread, :thread, &1))
    commit.([{"thread", thread, %{"s" => %{"id" => thread}}}])
    commit.(turn.(1, "queued", word) ++ turn.(2, "completed", "another"))
    refusing(fn -> commit.([said("m1", "r1", "#{word} changed")]) end)

    backfill = backfill_task()
    held? = hold_at(backfill, {HalC2.StreamState, :load_read, 3})

    # The third turn is one more than memory keeps, so the first goes to disk.
    commit.([status("r1", "cancelled") | turn.(3, "completed", "another")])
    _ = :sys.get_state(Store)

    :erlang.trace_pattern({Search, :reindex, 5}, true, [:local])
    if held?, do: :erlang.resume_process(backfill.pid)
    :ok = Task.await(backfill, 60_000)
    :erlang.trace_pattern({Search, :reindex, 5}, false, [:local])

    receive do
      {:trace, _, :call, {Search, :reindex, [^thread, changed, state | _]}} ->
        if HalC2.StreamState.get(state, "run")["r1"]["status"] == "cancelled",
          do: {word, Enum.map(changed, &{&1.kind, &1.entity}), state},
          else: cancelled_between(try + 1)
    after
      0 -> cancelled_between(try + 1)
    end
  end

  # A backfill stopped with `thread` read and none of its messages `ids` indexed yet.
  defp held_backfill(thread, ids) do
    unread()
    backfill = backfill_task()
    held? = hold_at(backfill, {Search, :index_thread, 3})
    _ = :sys.get_state(Store)

    if held? and texts("needle") == [] do
      :erlang.trace(backfill.pid, false, [:call])
      backfill
    else
      # It was quicker than the hold, or done before it.
      if held?, do: :erlang.resume_process(backfill.pid)
      :ok = Task.await(backfill, 60_000)
      Store.index_messages(thread, for(id <- ids, do: {id, :deleted}))
      held_backfill(thread, ids)
    end
  end

  # A backfill that starts once it is sent `:go`.
  defp backfill_task do
    Task.async(fn ->
      receive do
        :go -> Search.backfill()
      after
        30_000 -> :never_started
      end
    end)
  end

  # Starts `backfill` and suspends it when it calls `function`, or soon after: whether it was
  # still there to suspend. Its calls stay traced. A module not loaded yet has none to trace.
  defp hold_at(backfill, {module, name, arity} = function) do
    Code.ensure_loaded!(module)
    :erlang.trace_pattern(function, true, [:local])
    :erlang.trace(backfill.pid, true, [:call])
    send(backfill.pid, :go)
    assert_receive {:trace, _, :call, {^module, ^name, args}} when length(args) == arity, 30_000
    held? = hold(backfill.pid)
    :erlang.trace_pattern(function, false, [:local])
    held?
  end

  # Turn items a stream keeps in memory.
  defp keep_in_memory(items) do
    previous = Application.get_env(:hal_c2, :stream_hot_items)
    Application.put_env(:hal_c2, :stream_hot_items, items)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_hot_items, previous),
        else: Application.delete_env(:hal_c2, :stream_hot_items)
    end)
  end

  # Whether `pid` was there to suspend.
  defp hold(pid) do
    :erlang.suspend_process(pid)
  rescue
    ArgumentError -> false
  end

  defp said(id, run, text) do
    {"message", id,
     %{
       "s" => %{
         "id" => id,
         "role" => "user",
         "runId" => run,
         "text" => text,
         "createdAt" => "2026-11-01"
       }
     }}
  end

  defp texts(word),
    do: for({_, _, _, text, _} <- Store.search_messages(Store.path(), "%#{word}%", 10), do: text)

  # A stream opened on a thread its import has not finished would keep the part
  # stored so far: the import writes the rest to the store, past the open stream.
  # Neither is opened: a boot reads idle threads from disk.
  test "the boot backfill leaves a thread an import has not finished to the import" do
    thread("th-done")
    thread("th-importing")
    :ok = Store.put_meta("import.thread.th-importing", "events:project-1")

    :ok = Search.backfill()

    assert indexed?("th-done")
    refute indexed?("th-importing")
    refute open?("th-done")
    refute open?("th-importing")
  end
end
