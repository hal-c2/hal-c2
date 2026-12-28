defmodule HalC2.StreamsColdTest do
  # A stream keeps the turn items, messages and nodes of its older runs on disk
  # (`HalC2.StreamState`, "Hot and cold"). What anyone reads of it, and what clients
  # are sent, is what a whole fold of the log holds.
  use ExUnit.Case, async: false

  alias HalC2.{Store, StreamState, Streams}
  alias HalC2.Projection.Timeline
  alias HalC2.Streams.Server

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :stream_hot_items)
    Application.put_env(:hal_c2, :stream_hot_items, 2)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_hot_items, previous),
        else: Application.delete_env(:hal_c2, :stream_hot_items)
    end)

    path = Path.join(dir, "hal-c2.sqlite")
    start_supervised!({Store, path: path})
    start_supervised!(Streams)
    %{path: path}
  end

  test "older runs go cold and every read still sees the whole thread", %{path: path} do
    for i <- 1..8, do: run("th", i, 3)
    state = Streams.state("th")

    assert state.floor != nil
    assert map_size(StreamState.get(state, "turn-item")) < 24
    assert rows(state) == whole(path, "th")
    assert StreamState.fetch(state, "turn-item", "r1-i1")["text"] == "1.1"

    assert Server.get(Streams.ensure("th"), "message", "r1-m") == %{
             "runId" => "r1",
             "text" => "q1"
           }

    counts = StreamState.item_counts(state)
    assert Enum.all?(1..8, &(counts["r#{&1}"] == 3))
  end

  test "a command of a run gone cold still gives its output" do
    {:ok, _} =
      Streams.commit("th", :thread, [
        {"run", "r0", %{"s" => %{"id" => "r0", "ordinal" => 0, "status" => "running"}}},
        {"turn-item", "r0-cmd",
         %{
           "s" => %{
             "runId" => "r0",
             "threadId" => "th",
             "type" => "command_execution",
             "status" => "completed",
             "output" => "kept\n"
           }
         }}
      ])

    {:ok, _} =
      Streams.commit("th", :thread, [{"run", "r0", %{"s" => %{"status" => "completed"}}}])

    for i <- 1..8, do: run("th", i, 3)
    assert StreamState.get(Streams.state("th"), "turn-item")["r0-cmd"] == nil

    assert {:ok, %{"output" => "kept\n", "running" => false}} =
             HalC2.Orchestration.handle("orchestration.getCommandOutput", %{
               "threadId" => "th",
               "itemId" => "r0-cmd"
             })
  end

  test "a file change of a run gone cold still gives its diff; one that holds text gives none" do
    diff = "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-a\n+b\n"

    change = fn text ->
      %{
        "s" => %{
          "runId" => "r0",
          "threadId" => "th",
          "type" => "file_change",
          "status" => "completed",
          "diffStr" => text
        }
      }
    end

    {:ok, _} =
      Streams.commit("th", :thread, [
        {"run", "r0", %{"s" => %{"id" => "r0", "ordinal" => 0, "status" => "running"}}},
        {"turn-item", "r0-edit", change.(diff)},
        {"turn-item", "r0-old", change.("The file a has been updated.")}
      ])

    {:ok, _} =
      Streams.commit("th", :thread, [{"run", "r0", %{"s" => %{"status" => "completed"}}}])

    for i <- 1..8, do: run("th", i, 3)
    assert StreamState.get(Streams.state("th"), "turn-item")["r0-edit"] == nil

    ask = fn id ->
      HalC2.Orchestration.handle("orchestration.getFileChangeDiff", %{
        "threadId" => "th",
        "itemId" => id
      })
    end

    assert ask.("r0-edit") == {:ok, %{"diff" => diff}}
    assert {:error, %{"message" => "That tool call has no diff in this thread."}} = ask.("r0-old")
    assert {:error, _} = ask.("gone")
  end

  # ACP providers put a running command's output on the item and never write a tail.
  test "a running command with output on the item and no tail gives that output" do
    {:ok, _} =
      Streams.commit("th", :thread, [
        {"run", "r0", %{"s" => %{"id" => "r0", "ordinal" => 0, "status" => "running"}}},
        {"turn-item", "r0-acp",
         %{
           "s" => %{
             "runId" => "r0",
             "threadId" => "th",
             "type" => "command_execution",
             "status" => "running",
             "output" => "building\n"
           }
         }}
      ])

    assert {:ok, %{"output" => "building\n", "running" => true}} =
             HalC2.Orchestration.handle("orchestration.getCommandOutput", %{
               "threadId" => "th",
               "itemId" => "r0-acp"
             })
  end

  # An earlier install kept Claude's whole Bash result as the output for a few days.
  test "only Claude's rows from before October 8, 2026 are read as a Bash result" do
    output = fn id, fields ->
      item =
        Map.merge(
          %{
            "runId" => "r0",
            "threadId" => "th",
            "type" => "command_execution",
            "status" => "completed",
            "startedAt" => "2026-10-07T23:59:59.999Z",
            "nativeItemRef" => %{"driver" => "claudeAgent", "nativeId" => id}
          },
          fields
        )

      {:ok, _} = Streams.commit("th", :thread, [{"turn-item", id, %{"s" => item}}])

      {:ok, %{"output" => output}} =
        HalC2.Orchestration.handle("orchestration.getCommandOutput", %{
          "threadId" => "th",
          "itemId" => id
        })

      output
    end

    result = fn out, err ->
      ~s({"stdout":#{JSON.encode!(out)},"stderr":#{JSON.encode!(err)},"interrupted":false})
    end

    both = result.("built\n", "a warning")

    assert output.("both", %{"output" => both}) == "built\na warning"
    assert output.("out", %{"output" => result.("built\n", " ")}) == "built\n"
    assert output.("err", %{"output" => result.("", "a warning")}) == "a warning"
    assert output.("none", %{"output" => result.("", "")}) == ""

    assert output.("later", %{"output" => both, "startedAt" => "2026-10-08T00:00:00.000Z"}) ==
             both

    assert output.("codex", %{"output" => both, "nativeItemRef" => %{"driver" => "codex"}}) ==
             both

    assert output.("undated", %{"output" => both, "startedAt" => nil}) == both

    # An import keeps the times it was given: the same instant in another offset, or none.
    before = "2026-10-07T23:59:59.999Z"
    zoned = &%{"output" => both, "startedAt" => &1, "updatedAt" => &2}

    assert output.("east", zoned.("2026-10-08T01:59:59+02:00", nil)) == "built\na warning"
    assert output.("west", zoned.("2026-10-07T19:00:00-05:00", before)) == both
    assert output.("blank", zoned.("", before)) == "built\na warning"
    assert output.("no time", zoned.("earlier", "")) == both

    other = ~s({"stdout":"built","requestId":"r-1"}\n)
    assert output.("other", %{"output" => other}) == other
  end

  test "a whole client and a windowed one that pages back hold what a fold holds", %{path: path} do
    for i <- 1..8, do: run("th", i, 3)

    :ok = Streams.subscribe("th", self(), nil, %{kinds: nil})
    assert snapshot() == wire(whole(path, "th"))

    :ok = Streams.subscribe("th", self(), nil, %{kinds: nil, window: {:items, 2}, tag: :w})
    first = snapshot(:w)
    paged = page_all("th", :w)

    expected = for {k, _, _} = row <- wire(whole(path, "th")), k in ~w(turn-item message), do: row
    held = for {k, _, _} = row <- first ++ paged, k in ~w(turn-item message), do: row
    assert Enum.sort(held) == Enum.sort(expected)
  end

  test "a client that holds runs in part pages cold ones back a piece at a time", %{path: path} do
    for i <- 1..4, do: run("th", i, 5)
    assert StreamState.get(Streams.state("th"), "turn-item")["r1-i1"] == nil

    client = %{kinds: nil, window: {:items, 2}, tag: :w, partial: true}
    :ok = Streams.subscribe("th", self(), nil, client)
    first = snapshot(:w)
    assert for({"turn-item", id, _} <- first, do: id) == ~w(r4-i4 r4-i5)

    # Five items two at a time, for each of four runs, less the first open.
    {paged, pages} = page_parts("th", :w, [], 0)
    assert pages == 11

    # A row a later page brings again, to say where the new ones go, is the same row.
    held = Enum.uniq(first ++ paged)
    expected = for {k, _, _} = row <- wire(whole(path, "th")), k in ~w(turn-item message), do: row

    assert Enum.sort(for {k, _, _} = row <- held, k in ~w(turn-item message), do: row) ==
             Enum.sort(expected)
  end

  test "a change to a cold entity reaches clients and outlives a restart", %{path: path} do
    for i <- 1..8, do: run("th", i, 3)
    :ok = Streams.subscribe("th", self(), nil, %{kinds: nil})
    _ = snapshot()

    {:ok, seq} =
      Streams.commit("th", :thread, [
        {"turn-item", "r1-i1", %{"a" => %{"text" => "!"}}},
        {"turn-item", "r1-i2", HalC2.Patch.delete()}
      ])

    assert_receive {:hal_c2_stream, "th", {:events, events, ^seq}}
    assert [%{entity: "r1-i1", patch: %{"a" => %{"text" => "!"}}}, %{entity: "r1-i2"}] = events

    state = Streams.state("th")
    assert StreamState.fetch(state, "turn-item", "r1-i1")["text"] == "1.1!"
    assert StreamState.fetch(state, "turn-item", "r1-i2") == nil
    assert rows(state) == whole(path, "th")

    stop("th")
    restarted = Streams.state("th")
    assert restarted.seq == seq
    assert rows(restarted) == whole(path, "th")
    assert StreamState.fetch(restarted, "turn-item", "r1-i2") == nil
  end

  test "changed_since replays a client from any offset to the whole thread", %{path: path} do
    for i <- 1..6, do: run("th", i, 3)
    {:ok, _} = Streams.commit("th", :thread, [{"turn-item", "r1-i3", HalC2.Patch.delete()}])
    state = Streams.state("th")
    log = Store.reduce_stream(path, "th", 0, [], &[&1 | &2]) |> Enum.reverse()

    for offset <- [0, 5, div(state.seq, 2), state.seq - 1, state.seq] do
      client = log |> Enum.take_while(&(&1.seq <= offset)) |> fold()
      {upserts, deletes} = StreamState.changed_since(state, offset)

      copy =
        Enum.reduce(upserts, entities(client), fn {_, kind, id, entity}, acc ->
          Map.put(acc, {kind, id}, entity)
        end)

      copy = Enum.reduce(deletes, copy, fn {_, kind, id}, acc -> Map.delete(acc, {kind, id}) end)
      assert copy == entities(fold(log))
    end
  end

  test "an older MC's snapshot that fits migrates as it loads", %{path: path} do
    for i <- 1..8, do: run("th", i, 3)
    stop("th")
    whole = whole(path, "th")
    legacy = legacy(path, "th", nil)

    sql!(path, "DELETE FROM hot_snapshots")
    sql!(path, "DELETE FROM cold")
    put_legacy(path, "th", legacy.seq, legacy)

    state = StreamState.load(path, "th", store: Store, max_legacy: 100_000_000)
    assert state.floor != nil
    assert rows(state) == whole
    # Migrated once: the older snapshot is gone and a hot one stands in its place.
    assert {_, %StreamState{v: 5}} = Store.get_snapshot(path, "th")
    assert Store.legacy_snapshot(path, "th", 100_000_000) == nil
    assert rows(StreamState.load(path, "th")) == whole
  end

  test "a long one's hot part is read one entity at a time, as demote leaves it", %{path: path} do
    for i <- 1..8, do: run("th", i, 3)
    legacy = legacy(path, "th", nil)
    blob = :erlang.term_to_binary(legacy, [:compressed])

    {hot, plan} = StreamState.Legacy.hot(blob, StreamState.hot_items(), MapSet.new())
    {demoted, rows} = StreamState.demote(StreamState.migrate(legacy), StreamState.hot_items())

    assert hot.entities == demoted.entities

    assert {hot.floor, hot.tally, hot.created, hot.changed} ==
             {demoted.floor, demoted.tally, demoted.created, demoted.changed}

    cold = fn blob ->
      self = self()
      :ok = StreamState.Legacy.cold(blob, plan, 5, &send(self, {:rows, &1}))

      Stream.repeatedly(fn -> receive(do: ({:rows, r} -> r), after: (0 -> nil)) end)
      |> Enum.take_while(& &1)
      |> Enum.concat()
    end

    assert Enum.sort(cold.(blob)) == Enum.sort(rows)
    # An uncompressed one too.
    assert Enum.sort(cold.(:erlang.term_to_binary(legacy))) == Enum.sort(rows)
  end

  # What still runs in the background decides what may happen to the thread, and
  # `StreamState.list/2`, which decides it, reads memory only.
  test "work still running in the background stays in memory until it ends", %{path: path} do
    work = [
      {"command_execution", "running"},
      {"dynamic_tool", "waiting"},
      {"subagent", "pending"}
    ]

    {:ok, _} =
      Streams.commit("th", :thread, [
        {"run", "r0", %{"s" => %{"id" => "r0", "ordinal" => 0, "status" => "running"}}},
        item("r0", "ended", %{"type" => "command_execution", "status" => "completed"}),
        # Never settled, and nothing that runs on by itself.
        item("r0", "said", %{"type" => "assistant_message", "status" => "running"})
        | for({type, status} <- work, do: item("r0", type, %{"type" => type, "status" => status}))
      ])

    {:ok, _} =
      Streams.commit("th", :thread, [{"run", "r0", %{"s" => %{"status" => "completed"}}}])

    for i <- 1..8, do: run("th", i, 3)
    state = Streams.state("th")

    held = fn state ->
      for %{"runId" => "r0"} = i <- StreamState.list(state, "turn-item"), do: i["type"]
    end

    assert state.floor > 0
    assert Enum.sort(held.(state)) == ~w(command_execution dynamic_tool subagent)
    assert rows(state) == whole(path, "th")
    assert StreamState.item_counts(state)["r0"] == 5

    # The stream loads as it was left, and an older MC's snapshot the same way.
    stop("th")
    assert Enum.sort(held.(StreamState.load(path, "th"))) == Enum.sort(held.(state))
    legacy = legacy(path, "th", nil)
    blob = :erlang.term_to_binary(legacy, [:compressed])
    {hot, plan} = StreamState.Legacy.hot(blob, StreamState.hot_items(), MapSet.new())
    {demoted, rows} = StreamState.demote(StreamState.migrate(legacy), StreamState.hot_items())
    assert Enum.sort(held.(hot)) == Enum.sort(held.(state))

    assert {hot.entities, hot.floor, hot.tally, hot.created, hot.changed} ==
             {demoted.entities, demoted.floor, demoted.tally, demoted.created, demoted.changed}

    test = self()
    :ok = StreamState.Legacy.cold(blob, plan, 1_000, &send(test, {:rows, &1}))
    assert_received {:rows, cold}
    assert Enum.sort(cold) == Enum.sort(rows)

    # Ended, it goes to disk with the rest of its run.
    {:ok, _} =
      Streams.commit(
        "th",
        :thread,
        for(
          {type, _} <- work,
          do: {"turn-item", "r0-#{type}", %{"s" => %{"status" => "completed"}}}
        )
      )

    for i <- 9..16, do: run("th", i, 3)
    state = Streams.state("th")
    assert held.(state) == []
    assert rows(state) == whole(path, "th")
    assert StreamState.item_counts(state)["r0"] == 5
  end

  test "a long one serves at once and writes its cold part in the background", %{path: path} do
    previous = Application.get_env(:hal_c2, :stream_max_legacy_bytes)
    Application.put_env(:hal_c2, :stream_max_legacy_bytes, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_max_legacy_bytes, previous),
        else: Application.delete_env(:hal_c2, :stream_max_legacy_bytes)
    end)

    for i <- 1..8, do: run("th", i, 3)
    # Changed after the older MC's snapshot: it stays in memory for the log to apply to.
    {:ok, last} =
      Streams.commit("th", :thread, [{"turn-item", "r1-i1", %{"a" => %{"text" => "!"}}}])

    stop("th")
    legacy = legacy(path, "th", last - 1)

    sql!(path, "DELETE FROM hot_snapshots")
    sql!(path, "DELETE FROM cold")
    put_legacy(path, "th", legacy.seq, legacy)

    pid = Streams.ensure("th")
    state = Streams.state("th")
    assert StreamState.fetch(state, "turn-item", "r1-i1")["text"] == "1.1!"
    # Read by another process, the cold part is there once it is written.
    assert rows(state) == whole(path, "th")

    # A change to an entity the migration is writing waits for it.
    {:ok, _} = Streams.commit("th", :thread, [{"turn-item", "r2-i1", %{"a" => %{"text" => "?"}}}])
    :ok = Server.await_cold(pid)

    state = Streams.state("th")
    assert StreamState.fetch(state, "turn-item", "r2-i1")["text"] == "2.1?"
    assert rows(state) == whole(path, "th")
    assert StreamState.migration(state) == nil
    assert Store.legacy_snapshot(path, "th", 100_000_000) == nil
    assert {_, %StreamState{v: 5}} = Store.get_snapshot(path, "th")

    stop("th")
    assert rows(Streams.state("th")) == whole(path, "th")
  end

  # hal-c2/hal-c2#3082, hal-c2/hal-c2#3083
  test "a long one with a damaged row after it loses that row alone", %{path: path} do
    previous = Application.get_env(:hal_c2, :stream_max_legacy_bytes)
    Application.put_env(:hal_c2, :stream_max_legacy_bytes, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_max_legacy_bytes, previous),
        else: Application.delete_env(:hal_c2, :stream_max_legacy_bytes)
    end)

    for i <- 1..8, do: run("th", i, 3)

    {:ok, last} =
      Streams.commit("th", :thread, [
        {"message", "r8-m", %{"s" => %{"role" => "user", "text" => "walrus"}}},
        {"message", "r8-m", %{"a" => %{"text" => "!"}}}
      ])

    stop("th")
    legacy = legacy(path, "th", last - 2)

    # The first is no patch, and the second leaves the append no text to add to.
    for {patch, text, damaged} <- [
          {~s({"s":"text"}), "q8!", [last - 1]},
          {~s({"s":{"role":"user","text":2}}), 2, [last]}
        ] do
      sql!(path, "UPDATE events SET patch = '#{patch}' WHERE seq = #{last - 1}")
      sql!(path, "DELETE FROM hot_snapshots")
      sql!(path, "DELETE FROM cold")
      put_legacy(path, "th", legacy.seq, legacy)

      Store.index_messages("th", [
        {"r8-m", "user", "walrus!", "2026-11-01T10:00:00.000Z", true}
      ])

      :sys.get_state(Store)
      assert [{"th", "r8-m", _, _, _}] = Store.search_messages(path, "%walrus%", 10)

      ExUnit.CaptureLog.capture_log(fn ->
        pid = Streams.ensure("th")
        state = Streams.state("th")
        assert StreamState.fetch(state, "message", "r8-m")["text"] == text
        assert state.damaged == damaged
        :ok = Server.await_cold(pid)
        assert Streams.state("th").damaged == damaged
      end)

      # The index has what the load read, not what it held from before.
      :sys.get_state(Store)
      assert Store.search_messages(path, "%walrus%", 10) == []
      stop("th")
    end
  end

  # Boot read every thread with no hot snapshot through its stream, opening idle ones.
  test "the search backfill opens only a thread too long to read at once", %{path: path} do
    previous = Application.get_env(:hal_c2, :stream_max_legacy_bytes)
    Application.put_env(:hal_c2, :stream_max_legacy_bytes, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_max_legacy_bytes, previous),
        else: Application.delete_env(:hal_c2, :stream_max_legacy_bytes)
    end)

    for i <- 1..8, do: run("th", i, 3)
    stop("th")
    legacy = legacy(path, "th", nil)

    {:ok, _} =
      Streams.commit("short", :thread, [
        {"thread", "short", %{"s" => %{"id" => "short", "title" => "Idle"}}},
        {"message", "m1", %{"s" => %{"id" => "m1", "role" => "user", "text" => "quiet one"}}}
      ])

    stop("short")
    sql!(path, "DELETE FROM hot_snapshots")
    sql!(path, "DELETE FROM cold")
    put_legacy(path, "th", legacy.seq, legacy)
    sql!(path, "UPDATE streams SET searched = NULL")

    :ok = HalC2.Search.backfill()

    assert Registry.lookup(HalC2.Streams.Registry, "short") == []
    assert [{"short", _, "user", "quiet one", _}] = Store.search_messages(path, "%quiet%", 10)
    # The long one is read through its stream, which migrates it a page at a time.
    assert [_] = Registry.lookup(HalC2.Streams.Registry, "th")
  end

  # A read that walked the cold rows after a commit brought one back to memory and a
  # snapshot wrote the table again saw it changed, or not at all (#964).
  test "a read walks the cold rows as they were when it took the state", %{path: path} do
    for i <- 1..8, do: run("th", i, 3)
    reader = reader(fn -> Server.read(Streams.ensure("th")) end)
    assert_receive {:took, ^reader, seq}

    {:ok, _} =
      Streams.commit("th", :thread, [
        {"turn-item", "r1-i1", %{"a" => %{"text" => "!"}}},
        {"turn-item", "r1-i2", HalC2.Patch.delete()}
      ])

    # Snapshots write both again: one as the next runs go cold, one on the way out.
    for i <- 9..10, do: run("th", i, 3)
    stop("th")

    send(reader, :walk)
    assert_receive {:walked, ^reader, walked}
    assert walked == whole(path, "th", seq)
    assert {"turn-item", "r1-i2", %{"text" => "1.2"}} = List.keyfind(walked, "r1-i2", 1)
  end

  test "a read taken while the stream migrates walks it as it took it", %{path: path} do
    previous = Application.get_env(:hal_c2, :stream_max_legacy_bytes)
    Application.put_env(:hal_c2, :stream_max_legacy_bytes, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_max_legacy_bytes, previous),
        else: Application.delete_env(:hal_c2, :stream_max_legacy_bytes)
    end)

    start_supervised!(Streams.Migrations)
    for i <- 1..8, do: run("th", i, 3)
    stop("th")
    legacy = legacy(path, "th", nil)
    sql!(path, "DELETE FROM hot_snapshots")
    sql!(path, "DELETE FROM cold")
    put_legacy(path, "th", legacy.seq, legacy)

    # The migration waits for its turn while the read is taken and a commit waits for it.
    test = self()

    holder =
      spawn_link(fn ->
        :ok = Streams.Migrations.turn()
        send(test, :holding)
        receive do: (:release -> :ok)
      end)

    assert_receive :holding
    reader = reader(fn -> Server.read(Streams.ensure("th")) end)
    assert_receive {:took, ^reader, seq}

    committer =
      Task.async(fn ->
        Streams.commit("th", :thread, [{"turn-item", "r1-i2", HalC2.Patch.delete()}])
      end)

    send(holder, :release)
    assert {:ok, _} = Task.await(committer)

    send(reader, :walk)
    assert_receive {:walked, ^reader, walked}
    assert walked == whole(path, "th", seq)
    assert List.keyfind(walked, "r1-i2", 1)
  end

  test "a stream its migration demotes releases what the demotion let go", %{path: path} do
    previous = Application.get_env(:hal_c2, :stream_max_legacy_bytes)
    Application.put_env(:hal_c2, :stream_max_legacy_bytes, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_max_legacy_bytes, previous),
        else: Application.delete_env(:hal_c2, :stream_max_legacy_bytes)
    end)

    start_supervised!(Streams.Migrations)
    for i <- 1..8, do: run("th", i, 3)
    seq = Streams.state("th").seq
    for i <- 9..10, do: run("th", i, 3)
    stop("th")

    # The older MC's snapshot is behind the log: the runs after it load hot on top of
    # it, and the migration's completion is the first compaction to demote them.
    legacy = legacy(path, "th", seq)
    sql!(path, "DELETE FROM hot_snapshots")
    sql!(path, "DELETE FROM cold")
    put_legacy(path, "th", legacy.seq, legacy)

    test = self()

    holder =
      spawn_link(fn ->
        :ok = Streams.Migrations.turn()
        send(test, :holding)
        receive do: (:release -> :ok)
      end)

    assert_receive :holding
    pid = Streams.ensure("th")
    migration = :sys.get_state(pid).migration
    assert is_pid(migration)
    assert StreamState.get(:sys.get_state(pid).stream, "turn-item")["r9-i1"] != nil

    # A floor from before that demotion, and a heap grown well past what the hot
    # state needs but nowhere near half that floor again.
    :sys.replace_state(pid, fn state ->
      garbage = for i <- 1..200_000, do: {i, "item-#{i}", [i, i, i]}
      _ = length(garbage)
      Map.put(state, :gc_floor, 10_000_000)
    end)

    on_release()

    # A read of the cold rows waits for the migration in the stream itself, which
    # requeues the completion behind the migration's exit: the completion is the last
    # message the stream handles. The call trace tells when the stream got there;
    # held there, the completion and the exit both arrive before it looks.
    :erlang.trace_pattern({Server, :await_cold, 1}, true, [:local])
    on_exit(fn -> :erlang.trace_pattern({Server, :await_cold, 1}, false, [:local]) end)
    1 = :erlang.trace(pid, true, [:call])

    reader = Task.async(fn -> Server.get(pid, "turn-item", "r1-i1") end)
    assert_receive {:trace, ^pid, :call, {Server, :await_cold, [^pid]}}
    true = :erlang.suspend_process(pid)
    1 = :erlang.trace(pid, false, [:call])
    ref = Process.monitor(migration)
    send(holder, :release)
    assert_receive {:DOWN, ^ref, :process, ^migration, :normal}
    true = :erlang.resume_process(pid)
    assert %{"text" => "1.1"} = Task.await(reader)

    assert_receive {:hal_c2_stream_released, ^pid, _heap_words}, 2_000
    assert {:memory, memory} = Process.info(pid, :memory)
    assert memory < 4_000_000, "migrated stream still holds #{memory} bytes"
    held = StreamState.get(Streams.state("th"), "turn-item")
    assert held["r9-i1"] == nil
    assert held["r10-i1"] != nil
  end

  test "commits during a legacy migration do not double demote_at", %{path: path} do
    previous = Application.get_env(:hal_c2, :stream_max_legacy_bytes)
    Application.put_env(:hal_c2, :stream_max_legacy_bytes, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_max_legacy_bytes, previous),
        else: Application.delete_env(:hal_c2, :stream_max_legacy_bytes)
    end)

    start_supervised!(Streams.Migrations)
    for i <- 1..8, do: run("th", i, 3)
    seq = Streams.state("th").seq
    for i <- 9..10, do: run("th", i, 3)
    stop("th")

    legacy = legacy(path, "th", seq)
    sql!(path, "DELETE FROM hot_snapshots")
    sql!(path, "DELETE FROM cold")
    put_legacy(path, "th", legacy.seq, legacy)

    test = self()

    holder =
      spawn_link(fn ->
        :ok = Streams.Migrations.turn()
        send(test, :holding)
        receive do: (:release -> :ok)
      end)

    assert_receive :holding
    pid = Streams.ensure("th")
    assert is_pid(:sys.get_state(pid).migration)
    demote_at = :sys.get_state(pid).demote_at

    # Past `demote_at` hot items, while the migration still runs: nothing
    # demotes yet, and the threshold is not doubled for it either. The
    # commit touches an item already hot, so it does not wait on the
    # migration's cold rows.
    {:ok, _} =
      Streams.commit("th", :thread, [{"turn-item", "r9-i1", %{"a" => %{"text" => "!"}}}])

    assert :sys.get_state(pid).demote_at == demote_at

    send(holder, :release)
    :ok = Server.await_cold(pid)
  end

  test "the transcript counts what a whole fold shows, cold items included", %{path: path} do
    for i <- 1..3, do: run("src", i, 3)
    {:ok, _} = Streams.commit("src", :thread, [{"thread", "src", %{"s" => %{"id" => "src"}}}])

    for i <- 1..8, do: run("th", i, 3)

    # Run 2 was steered: its first attempt's interrupt result is noise, unless the user
    # asked for the stop, as in run 3. Run 4 was a queued message, cancelled.
    {:ok, _} =
      Streams.commit("th", :thread, [
        {"thread", "th",
         %{
           "s" => %{
             "id" => "th",
             "forkedFrom" => %{"type" => "run", "threadId" => "src", "runId" => "r2"}
           }
         }},
        {"run-attempt", "a2",
         %{"s" => %{"runId" => "r2", "rootNodeId" => "n2", "status" => "superseded"}}},
        {"run-attempt", "a3",
         %{"s" => %{"runId" => "r3", "rootNodeId" => "n3", "status" => "superseded"}}},
        item("r2", "x2", %{"type" => "run_interrupt_result", "nodeId" => "n2"}),
        item("r3", "x3", %{"type" => "run_interrupt_result", "nodeId" => "n3"}),
        item("r3", "q3", %{"type" => "run_interrupt_request"}),
        item("r4", "u4", %{"type" => "user_message", "inputIntent" => "queued_turn"})
      ])

    for i <- 9..12, do: run("th", i, 3)

    # Statuses change after the items went cold: run 5 is rolled back, run 4 cancelled.
    {:ok, _} =
      Streams.commit("th", :thread, [
        {"run", "r5", %{"s" => %{"status" => "rolled_back"}}},
        {"run", "r4", %{"s" => %{"status" => "cancelled"}}}
      ])

    state = Streams.state("th")
    assert Map.has_key?(StreamState.tally(state), "r2")
    whole = fold(Store.reduce_stream(path, "th", 0, [], &[&1 | &2]) |> Enum.reverse())
    source = Streams.state("src")
    whole_source = fold(Store.reduce_stream(path, "src", 0, [], &[&1 | &2]) |> Enum.reverse())

    assert Timeline.local_count(state) == length(Timeline.local_items(whole))
    assert Timeline.local_items(state) == Timeline.local_items(whole)

    assert Timeline.visible_count(state, fn "src" -> source end) ==
             length(Timeline.visible_items(whole, fn "src" -> whole_source end))

    shell = HalC2.Projection.Shell.thread_shell(state)
    assert shell["itemCount"] == length(Timeline.local_items(whole))
  end

  # A turn the store failed reads what it dropped (`Streams.unrecorded/2`): a cold
  # entity it deleted is gone from every read, cold ones included.
  test "a turn the store failed no longer reads a cold entity it deleted" do
    for i <- 1..8, do: run("th", i, 3)
    assert StreamState.get(Streams.state("th"), "message")["r1-m"] == nil

    Streams.unrecorded("th", fn ->
      {:ok, _} = Streams.commit("th", :thread, [{"message", "r1-m", %{"d" => true}}])
      state = Streams.state("th")

      assert Streams.get("th", "message", "r1-m") == nil
      assert StreamState.fetch(state, "message", "r1-m") == nil
      assert StreamState.lookup(state, [{"message", "r1-m"}]) == %{}
      assert Streams.read("th", &StreamState.fetch(&1, "message", "r1-m")) == nil
    end)

    Streams.forget_unrecorded()
    assert StreamState.fetch(Streams.state("th"), "message", "r1-m")["text"] == "q1"
  end

  # --- helpers ----------------------------------------------------------------

  # One settled run of `n` turn items with its user message, `ordinal` `i`.
  test "cold rows that share a seq are each read once across pages", %{path: path} do
    # An older snapshot's entities carry no creation seq of their own (0), and its
    # migration marks every one changed at the snapshot's seq: more than a page of
    # cold rows can share one seq.
    for i <- 1..8, do: run("th", i, 3)
    stop("th")
    keys = for i <- 1..1_200, do: {"turn-item", "old-#{String.pad_leading("#{i}", 4, "0")}"}

    :ok =
      Store.put_cold(
        "th",
        for({kind, id} <- keys, do: {kind, id, "r1", 0, 7, %{"runId" => "r1"}}),
        false
      )

    state = StreamState.load(path, "th")
    old = MapSet.new(keys)
    read = for {kind, id, _} <- StreamState.rows(state), {kind, id} in old, do: {kind, id}
    assert read == keys

    {changed, _} = StreamState.changed_since(state, state.since)
    assert Enum.count(changed, fn {_, kind, id, _} -> {kind, id} in old end) == 1_200
  end

  defp run(stream, i, n) do
    run = "r#{i}"

    {:ok, _} =
      Streams.commit(stream, :thread, [
        {"run", run, %{"s" => %{"id" => run, "ordinal" => i, "status" => "running"}}},
        {"message", "#{run}-m", %{"s" => %{"runId" => run, "text" => "q#{i}"}}}
        | for(
            j <- 1..n,
            do:
              {"turn-item", "#{run}-i#{j}",
               %{"s" => %{"runId" => run, "threadId" => stream, "text" => "#{i}.#{j}"}}}
          )
      ])

    {:ok, _} =
      Streams.commit(stream, :thread, [{"run", run, %{"s" => %{"status" => "completed"}}}])
  end

  defp item(run, id, fields),
    do:
      {"turn-item", "#{run}-#{id}",
       %{"s" => Map.merge(%{"runId" => run, "threadId" => "th", "id" => "#{run}-#{id}"}, fields)}}

  defp fold(events), do: Enum.reduce(events, StreamState.new(), &StreamState.apply_event(&2, &1))

  defp whole(path, id, seq \\ nil),
    do:
      path
      |> Store.reduce_stream(id, 0, StreamState.new(), fn event, state ->
        if seq == nil or event.seq <= seq, do: StreamState.apply_event(state, event), else: state
      end)
      |> rows()

  # A process that takes a state with `take` (`Server.read/1`), says so, and walks it
  # in `StreamState.read/2` when told to.
  defp reader(take) do
    test = self()

    spawn_link(fn ->
      state = take.()
      send(test, {:took, self(), state.seq})

      StreamState.read(state, fn state ->
        receive do: (:walk -> send(test, {:walked, self(), rows(state)}))
      end)
    end)
  end

  defp rows(state), do: state |> StreamState.rows() |> Enum.to_list()

  defp entities(state),
    do: for({kind, id, entity} <- StreamState.rows(state), into: %{}, do: {{kind, id}, entity})

  defp wire(rows), do: for({k, id, e} <- rows, do: {k, id, HalC2.Web.Wire.entity(k, e)})

  defp snapshot(tag \\ nil, acc \\ []) do
    name = if tag, do: {"th", tag}, else: "th"

    receive do
      {:hal_c2_stream, ^name, {:snapshot, _, _, rows, :more, _}} -> snapshot(tag, acc ++ rows)
      {:hal_c2_stream, ^name, {:snapshot, _, _, rows, :done, _}} -> acc ++ rows
    after
      1_000 -> flunk("no snapshot")
    end
  end

  defp page_all(id, tag, acc \\ []) do
    :ok = Server.more(id, self(), 2, tag)
    {rows, floor} = page(tag, [])
    if floor == nil, do: acc ++ rows, else: page_all(id, tag, acc ++ rows)
  end

  # The pages of a client that holds runs in part, until it has the thread's start.
  defp page_parts(id, tag, acc, pages) do
    :ok = Server.more(id, self(), 2, tag)

    receive do
      {:hal_c2_stream, {^id, ^tag}, {:page, _, rows, nil, :done, nil}} ->
        {acc ++ rows, pages + 1}

      {:hal_c2_stream, {^id, ^tag}, {:page, _, rows, _, :done, _}} ->
        page_parts(id, tag, acc ++ rows, pages + 1)
    after
      1_000 -> flunk("no page")
    end
  end

  defp page(tag, acc) do
    receive do
      {:hal_c2_stream, {"th", ^tag}, {:page, _, rows, _floor, :more}} -> page(tag, acc ++ rows)
      {:hal_c2_stream, {"th", ^tag}, {:page, _, rows, floor, :done}} -> {acc ++ rows, floor}
    after
      1_000 -> flunk("no page")
    end
  end

  defp on_release do
    test = self()
    id = {__MODULE__, test, make_ref()}

    :ok =
      :telemetry.attach(
        id,
        [:hal_c2, :streams, :release_memory],
        fn _event, %{heap_words: words}, %{server: server}, _config ->
          send(test, {:hal_c2_stream_released, server, words})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp stop(id) do
    pid = Streams.ensure(id)
    ref = Process.monitor(pid)
    GenServer.stop(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
  end

  describe "write lock outlasting store retries" do
    setup do
      # Without the service `Migrations.turn/0` answers at once, and a held turn
      # would hold no migrator back.
      start_supervised!(Streams.Migrations)
      store = Process.whereis(Store)
      set_busy_timeout(store, 10)
      on_exit(fn -> if Process.alive?(store), do: set_busy_timeout(store, 5_000) end)
      :ok
    end

    @tag capture_log: true
    test "StreamState.load/3 keeps all entities in memory when the initial snapshot is locked",
         %{path: path} do
      for i <- 1..5, do: run("th", i, 2)
      expected = whole(path, "th")
      stop("th")
      assert :ok = Store.drop_projections("th")

      locker = hold_write_lock(path)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          server = Streams.ensure("th")
          assert Process.alive?(server)
          assert Streams.ensure("th") == server
          assert Streams.read("th", &rows/1) == expected
          assert Store.get_snapshot(path, "th") == nil
        end)

      assert log =~ "skipped snapshot"

      release_write_lock(locker)

      # A subsequent commit clears the backlog and writes the hot snapshot.
      run("th", 6, 2)
      assert {_, _} = Store.get_snapshot(path, "th")
      assert Streams.read("th", &rows/1) == whole(path, "th")
    end

    @tag capture_log: true
    test "StreamState.compact/2 drops nothing from memory when put_snapshot is locked and retries once released",
         %{path: path} do
      for i <- 1..5, do: run("th", i, 2)
      stop("th")
      assert :ok = Store.drop_projections("th")

      # Load without writing a snapshot so memory holds every run eligible to demote.
      state = StreamState.load(path, "th")
      assert state.floor == nil
      assert map_size(StreamState.get(state, "turn-item")) == 10

      locker = hold_write_lock(path)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, "database is locked"} = StreamState.try_compact(state, Store)
          assert StreamState.compact(state, Store) == state
        end)

      assert log =~ "skipped snapshot"
      assert Store.get_snapshot(path, "th") == nil

      release_write_lock(locker)

      assert {:ok, compacted} = StreamState.try_compact(state, Store)
      assert compacted.floor != nil
      assert {_, _} = Store.get_snapshot(path, "th")
      assert rows(compacted) == whole(path, "th")
    end

    @tag capture_log: true
    test "legacy migration survives a locked put_cold and completes after the lock is released",
         %{path: path} do
      previous = Application.get_env(:hal_c2, :stream_max_legacy_bytes)
      Application.put_env(:hal_c2, :stream_max_legacy_bytes, 1)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, :stream_max_legacy_bytes, previous),
          else: Application.delete_env(:hal_c2, :stream_max_legacy_bytes)
      end)

      for i <- 1..5, do: run("th", i, 2)
      expected = whole(path, "th")
      stop("th")
      legacy = legacy(path, "th", nil)
      assert :ok = Store.drop_projections("th")
      put_legacy(path, "th", legacy.seq, legacy)

      turn = hold_migration_turn()
      locker = hold_write_lock(path)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          server = Streams.ensure("th")
          migrator = :sys.get_state(server).migration
          assert is_pid(migrator)
          ref = Process.monitor(migrator)

          release_migration_turn(turn)
          assert_receive {:DOWN, ^ref, :process, ^migrator, :normal}

          # Server stays alive, legacy snapshot remains on disk, and hot reads still work.
          state = :sys.get_state(server)
          assert state.migration == nil
          assert StreamState.migration(state.stream) != nil
          assert Process.alive?(server)
          assert Streams.ensure("th") == server
          assert Store.get_snapshot(path, "th") == nil
          assert Store.legacy_snapshot(path, "th", 100_000_000) != nil
          assert Streams.get("th", "run", "r5")["status"] == "completed"
        end)

      assert log =~ "skipped cold migration"

      release_write_lock(locker)

      # Any read/wait restarts the migration and completes it cleanly.
      server = Streams.ensure("th")
      assert :ok = Server.await_cold(server)
      assert :sys.get_state(server).migration == nil
      assert Store.legacy_snapshot(path, "th", 100_000_000) == nil
      assert {_, _} = Store.get_snapshot(path, "th")
      assert Streams.read("th", &rows/1) == expected
    end

    @tag capture_log: true
    test "legacy migration survives a locked put_snapshot after cold rows land",
         %{path: path} do
      previous = Application.get_env(:hal_c2, :stream_max_legacy_bytes)
      Application.put_env(:hal_c2, :stream_max_legacy_bytes, 1)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, :stream_max_legacy_bytes, previous),
          else: Application.delete_env(:hal_c2, :stream_max_legacy_bytes)
      end)

      for i <- 1..5, do: run("th", i, 2)
      expected = whole(path, "th")
      stop("th")
      legacy = legacy(path, "th", nil)
      assert :ok = Store.drop_projections("th")
      put_legacy(path, "th", legacy.seq, legacy)

      turn = hold_migration_turn()
      server = Streams.ensure("th")
      migrator = :sys.get_state(server).migration
      assert is_pid(migrator)
      ref = Process.monitor(migrator)

      # Pause the stream so the migrator finishes `put_cold` and queues
      # `:hal_c2_cold_migrated` before we acquire the write lock.
      :ok = :sys.suspend(server)
      release_migration_turn(turn)
      assert_receive {:DOWN, ^ref, :process, ^migrator, :normal}

      locker = hold_write_lock(path)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :ok = :sys.resume(server)
          state = :sys.get_state(server)
          assert state.migration == nil
          assert StreamState.migration(state.stream) == nil
          assert Process.alive?(server)
          assert Streams.ensure("th") == server
          # Hot snapshot was skipped; legacy snapshot is still intact on disk,
          # while live reads see every hot and cold entity.
          assert Store.get_snapshot(path, "th") == nil
          assert Store.legacy_snapshot(path, "th", 100_000_000) != nil
          assert Streams.read("th", &rows/1) == expected
        end)

      assert log =~ "skipped migration snapshot"

      release_write_lock(locker)

      # Later commits cross `demote_at` and persist the hot snapshot.
      for i <- 6..7, do: run("th", i, 2)
      assert {_, _} = Store.get_snapshot(path, "th")
      assert Store.legacy_snapshot(path, "th", 100_000_000) == nil
      assert Streams.read("th", &rows/1) == whole(path, "th")
    end

    @tag capture_log: true
    test "shell projection write skips cleanly without crashing Store or Streams.Server when locked",
         %{path: path} do
      start_supervised!(HalC2.Shell)

      {:ok, _} =
        Streams.commit("th", :thread, [
          {"thread", "th", %{"s" => %{"id" => "th", "title" => "hello", "projectId" => "p1"}}}
        ])

      store = Process.whereis(Store)
      server = Streams.ensure("th")
      locker = hold_write_lock(path)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(server, :shell)
          assert :sys.get_state(server).shell_scheduled == false
          assert Process.whereis(Store) == store
          assert Process.alive?(server)
          assert Streams.ensure("th") == server

          # The sidebar has the row all the same; only its stored copy waits.
          Streams.remake_shell("th")
          assert {"thread", %{"title" => "hello"}} = HalC2.Shell.row(node(), "th")
        end)

      assert log =~ "skipped shell row"
      release_write_lock(locker)

      send(server, :shell)
      assert :sys.get_state(server).shell_scheduled == false

      assert [{"th", "thread", %{"id" => "th"}}] =
               for(
                 {id, kind, row} <- Store.list_shell(path),
                 do: {id, kind, Map.take(row, ["id"])}
               )
    end
  end

  defp set_busy_timeout(store, ms) do
    :sys.replace_state(store, fn state ->
      :ok = Exqlite.Sqlite3.execute(state.db, "PRAGMA busy_timeout = #{ms}")
      state
    end)
  end

  defp hold_write_lock(path) do
    parent = self()

    pid =
      spawn_link(fn ->
        {:ok, db} = Exqlite.Sqlite3.open(path)
        :ok = Exqlite.Sqlite3.execute(db, "BEGIN IMMEDIATE")
        send(parent, {:locked, self()})

        receive do
          {:release, from} ->
            :ok = Exqlite.Sqlite3.execute(db, "ROLLBACK")
            Exqlite.Sqlite3.close(db)
            send(from, {:released, self()})
        end
      end)

    assert_receive {:locked, ^pid}
    pid
  end

  defp release_write_lock(pid) do
    send(pid, {:release, self()})
    assert_receive {:released, ^pid}
  end

  defp hold_migration_turn do
    parent = self()

    pid =
      spawn_link(fn ->
        :ok = HalC2.Streams.Migrations.turn()
        send(parent, {:turn_held, self()})

        receive do
          {:release_turn, from} -> send(from, {:turn_released, self()})
        end
      end)

    assert_receive {:turn_held, ^pid}
    pid
  end

  defp release_migration_turn(pid) do
    ref = Process.monitor(pid)
    send(pid, {:release_turn, self()})
    assert_receive {:turn_released, ^pid}
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
  end

  # What an older MC kept of a stream as of `seq` (all of it with `nil`): every entity.
  defp legacy(path, id, seq) do
    legacy =
      path
      |> Store.reduce_stream(id, 0, StreamState.new(), fn event, state ->
        if seq == nil or event.seq <= seq, do: StreamState.apply_event(state, event), else: state
      end)

    legacy = %{Map.from_struct(legacy) | v: 3} |> Map.drop([:floor, :dirty, :src])
    Map.put(legacy, :__struct__, StreamState)
  end

  defp put_legacy(path, id, seq, state) do
    {:ok, db} = Exqlite.Sqlite3.open(path)
    blob = :erlang.term_to_binary(state, [:compressed])

    {:ok, stmt} =
      Exqlite.Sqlite3.prepare(
        db,
        "INSERT INTO snapshots (stream, seq, state) SELECT key, ?2, ?3 FROM streams WHERE id = ?1 ON CONFLICT(stream) DO UPDATE SET seq = excluded.seq, state = excluded.state"
      )

    :ok = Exqlite.Sqlite3.bind(stmt, [id, seq, {:blob, blob}])
    :done = Exqlite.Sqlite3.step(db, stmt)
    :ok = Exqlite.Sqlite3.release(db, stmt)
    Exqlite.Sqlite3.close(db)
  end

  defp sql!(path, sql) do
    {:ok, db} = Exqlite.Sqlite3.open(path)
    :ok = Exqlite.Sqlite3.execute(db, sql)
    Exqlite.Sqlite3.close(db)
  end
end
