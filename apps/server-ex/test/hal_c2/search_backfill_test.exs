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
  # typed, and a store read under the old mark (`messages_typed`) is read again.
  test "a typed message with stored nulls indexes as typed, and the old mark re-reads" do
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

    # Control: the current mark alone counts as read; the old one does not.
    :ok = Store.put_meta("messages_typed_3", "1")
    assert Search.read?()
    :ok = Store.delete_meta("messages_typed_3")
    :ok = Store.put_meta("messages_typed", "1")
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
    :ok = Store.put_meta("messages_typed_2", "1")
    refute Search.read?()

    :ok = Search.backfill()

    assert texts("needle") == ["needle queued"]
    assert texts("two words") == ["see two words\nComment: why so"]
    assert texts("why so") == texts("two words")
    for hidden <- ~w(zebra giraffe citation assistant), do: assert(texts(hidden) == [])

    assert Search.read?()
    # An older MC run on this store next must read every thread too.
    assert Store.meta(Store.path(), "messages_typed_2") == nil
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

  # A backfill stopped with `thread` read and none of its messages `ids` indexed yet.
  defp held_backfill(thread, ids) do
    :ok = Search.read_again()

    backfill =
      Task.async(fn ->
        receive do
          :go -> Search.backfill()
        after
          30_000 -> :never_started
        end
      end)

    :erlang.trace_pattern({Search, :index_thread, 3}, true, [:local])
    :erlang.trace(backfill.pid, true, [:call, :arity])
    send(backfill.pid, :go)
    assert_receive {:trace, _, :call, {Search, :index_thread, 3}}, 30_000
    true = :erlang.suspend_process(backfill.pid)
    :erlang.trace(backfill.pid, false, [:call, :arity])
    :erlang.trace_pattern({Search, :index_thread, 3}, false, [:local])
    _ = :sys.get_state(Store)

    if texts("needle") == [] do
      backfill
    else
      # It was quicker than the hold.
      true = :erlang.resume_process(backfill.pid)
      :ok = Task.await(backfill, 60_000)
      Store.index_messages(thread, for(id <- ids, do: {id, :deleted}))
      held_backfill(thread, ids)
    end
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
    :ok = Search.read_again()

    :ok = Search.backfill()

    assert indexed?("th-done")
    refute indexed?("th-importing")
    refute open?("th-done")
    refute open?("th-importing")
  end
end
