defmodule HalC2.StreamsTest do
  # Uses the MC-wide named Store, Streams, and Shell processes.
  use ExUnit.Case, async: false

  alias HalC2.Streams
  alias HalC2.StreamState

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok
  end

  defp thread(id, fields \\ %{}),
    do: [{"thread", id, HalC2.Patch.diff(nil, Map.merge(%{"id" => id, "title" => "t"}, fields))}]

  defp append(text), do: [{"turn-item", "item-1", %{"a" => %{"text" => text}}}]

  test "a stream whose log holds a patch that sets nothing still loads" do
    {:ok, _} =
      HalC2.Store.append([
        {:thread, "th-1", thread("th-1") ++ [{"turn-item", "item-1", %{"s" => nil}}]}
      ])

    state = Streams.Server.state(Streams.ensure("th-1"))
    assert state.seq == 2
    assert HalC2.StreamState.get(state, "turn-item") == %{}
    assert {:ok, 3} = Streams.commit("th-1", :thread, append("more"))

    # A client catching up from before it is sent only the events that change something.
    :ok = Streams.subscribe("th-1", self(), 1)
    assert_receive {:hal_c2_stream, "th-1", {:events, [%{seq: 3, entity: "item-1"}]}}
    assert_receive {:hal_c2_stream, "th-1", {:live, 3}}
  end

  test "a patch that sets nothing still counts toward a replay being too long" do
    changes =
      thread("th-1") ++
        [{"turn-item", "item-0", %{"s" => nil}}] ++ for(_ <- 1..2_000, do: hd(append("x")))

    {:ok, last} = HalC2.Store.append([{:thread, "th-1", changes}])

    # 2,001 events are behind the client, one more than a replay carries.
    :ok = Streams.subscribe("th-1", self(), 1)
    assert_receive {:hal_c2_stream, "th-1", {:snapshot, ^last, _at, _rows, :done}}
    assert_receive {:hal_c2_stream, "th-1", {:live, ^last}}
    refute_received {:hal_c2_stream, "th-1", {:events, _}}
  end

  test "subscribers get the current state, then live events" do
    {:ok, _} = Streams.commit("th-1", :thread, thread("th-1"))
    :ok = Streams.subscribe("th-1", self(), nil)

    assert_receive {:hal_c2_stream, "th-1",
                    {:snapshot, seq, _at, [{"thread", "th-1", %{"title" => "t"}}], :done}}

    {:ok, next} =
      Streams.commit("th-1", :thread, [{"turn-item", "item-1", %{"s" => %{"text" => "Hel"}}}])

    assert next == seq + 1

    assert_receive {:hal_c2_stream, "th-1",
                    {:events,
                     [%{seq: ^next, kind: "turn-item", patch: %{"s" => %{"text" => "Hel"}}}]}}
  end

  test "a reconnecting subscriber replays only what it missed" do
    {:ok, _} = Streams.commit("th-2", :thread, thread("th-2"))

    {:ok, offset} =
      Streams.commit("th-2", :thread, [{"turn-item", "item-1", %{"s" => %{"text" => "Hel"}}}])

    {:ok, _} = Streams.commit("th-2", :thread, append("lo"))
    {:ok, last} = Streams.commit("th-2", :thread, append(", world"))

    :ok = Streams.subscribe("th-2", self(), offset)
    assert_receive {:hal_c2_stream, "th-2", {:events, events}}

    assert [
             %{patch: %{"a" => %{"text" => "lo"}}},
             %{seq: ^last, patch: %{"a" => %{"text" => ", world"}}}
           ] = events
  end

  test "state survives the stream process stopping and reloads from the log" do
    {:ok, _} = Streams.commit("th-3", :thread, thread("th-3"))

    {:ok, _} =
      Streams.commit("th-3", :thread, [{"turn-item", "item-1", %{"s" => %{"text" => "a"}}}])

    {:ok, _} = Streams.commit("th-3", :thread, append("b"))
    pid = Streams.ensure("th-3")
    ref = Process.monitor(pid)
    GenServer.stop(pid)
    assert_receive {:DOWN, ^ref, _, _, _}

    state = HalC2.Streams.Server.state(Streams.ensure("th-3"))
    assert state.entities["turn-item"]["item-1"]["text"] == "ab"
  end

  test "snapshot rows arrive in creation order" do
    {:ok, _} = Streams.commit("th-6", :thread, thread("th-6"))
    ids = for n <- 1..20, do: "item-#{n}"

    for id <- ids,
        do:
          {:ok, _} =
            Streams.commit("th-6", :thread, [{"turn-item", id, %{"s" => %{"text" => id}}}])

    # Updating an early item must not move it.
    {:ok, _} =
      Streams.commit("th-6", :thread, [{"turn-item", "item-1", %{"a" => %{"text" => "!"}}}])

    :ok = Streams.subscribe("th-6", self(), nil)
    rows = collect_snapshot("th-6", []) |> List.flatten()
    assert for({"turn-item", id, _} <- rows, do: id) == ids
  end

  test "large snapshots arrive in bounded chunks" do
    big = String.duplicate("x", 100_000)
    changes = for i <- 1..10, do: {"turn-item", "item-#{i}", %{"s" => %{"output" => big}}}
    {:ok, _} = Streams.commit("th-5", :thread, changes)
    :ok = Streams.subscribe("th-5", self(), nil)

    chunks = collect_snapshot("th-5", [])
    assert length(chunks) > 1
    assert chunks |> List.flatten() |> length() == 10
    assert Enum.all?(chunks, &(:erlang.external_size(&1) < 400_000))
  end

  defp collect_snapshot(id, acc) do
    receive do
      {:hal_c2_stream, ^id, {:snapshot, _seq, _at, rows, :more}} ->
        collect_snapshot(id, [rows | acc])

      {:hal_c2_stream, ^id, {:snapshot, _seq, _at, rows, :done}} ->
        Enum.reverse([rows | acc])
    after
      1_000 -> flunk("snapshot incomplete")
    end
  end

  # --- clients -----------------------------------------------------------------------

  defp run(n, status \\ "completed"),
    do: {"run", "run-#{n}", %{"s" => %{"id" => "run-#{n}", "ordinal" => n, "status" => status}}}

  defp item(n, run, fields \\ %{}) do
    fields = Map.merge(%{"id" => "item-#{n}", "ordinal" => n, "runId" => "run-#{run}"}, fields)
    {"turn-item", "item-#{n}", %{"s" => Map.put_new(fields, "type", "assistant_message")}}
  end

  # Three runs of two items each, with a node beside every item.
  defp long_thread(id) do
    changes =
      thread(id) ++
        for run <- 1..3, change <- [run(run) | run_items(run)], do: change

    {:ok, seq} = Streams.commit(id, :thread, changes)
    seq
  end

  defp run_items(run) do
    for n <- [run * 2 - 1, run * 2],
        change <- [
          item(n, run),
          {"node", "node-#{n}", %{"s" => %{"id" => "node-#{n}", "runId" => "run-#{run}"}}}
        ],
        do: change
  end

  defp client_snapshot(id, acc \\ []) do
    receive do
      {:hal_c2_stream, ^id, {:snapshot, _seq, _at, rows, :more, _meta}} ->
        client_snapshot(id, [rows | acc])

      {:hal_c2_stream, ^id, {:snapshot, seq, _at, rows, :done, meta}} ->
        {seq, meta, List.flatten(Enum.reverse([rows | acc]))}
    after
      1_000 -> flunk("snapshot incomplete")
    end
  end

  defp ids(rows, kind), do: for({^kind, id, _} <- rows, do: id)

  test "a client is sent entities as clients see them, with the handle to resume by" do
    {:ok, _} = Streams.commit("th-7", :thread, thread("th-7"))

    command = %{"id" => "c1", "type" => "command_execution", "output" => "lots"}
    {:ok, _} = Streams.commit("th-7", :thread, [{"turn-item", "c1", %{"s" => command}}])

    :ok = Streams.subscribe("th-7", self(), nil, %{})
    {seq, meta, rows} = client_snapshot("th-7")
    assert meta == %{handle: Streams.Server.handle()}
    assert [{"turn-item", "c1", item}] = Enum.filter(rows, &(elem(&1, 0) == "turn-item"))
    refute Map.has_key?(item, "output")
    assert_receive {:hal_c2_stream, "th-7", {:live, ^seq, handle}}
    assert handle == meta.handle

    # Output the client never shows is not sent; what is left of the commit is.
    {:ok, _} =
      Streams.commit("th-7", :thread, [{"turn-item", "c1", %{"a" => %{"output" => "x"}}}])

    {:ok, last} =
      Streams.commit("th-7", :thread, [{"turn-item", "c1", %{"s" => %{"exitCode" => 1}}}])

    assert_receive {:hal_c2_stream, "th-7", {:events, [%{seq: ^last, patch: patch}], ^last}}
    assert patch == %{"s" => %{"exitCode" => 1, "outputIndicatesFailure" => true}}
    refute_received {:hal_c2_stream, "th-7", {:events, _, _}}
  end

  test "a client resumes with its handle and is sent the log since, merged per entity" do
    {:ok, _} = Streams.commit("th-8", :thread, thread("th-8"))
    {:ok, offset} = Streams.commit("th-8", :thread, [item(1, 1, %{"text" => "Hel"})])

    {:ok, _} =
      Streams.commit("th-8", :thread, [{"turn-item", "item-1", %{"a" => %{"text" => "lo"}}}])

    {:ok, last} =
      Streams.commit("th-8", :thread, [{"turn-item", "item-1", %{"a" => %{"text" => "!"}}}])

    :ok = Streams.subscribe("th-8", self(), offset, %{handle: Streams.Server.handle()})

    assert_receive {:hal_c2_stream, "th-8",
                    {:events, [%{seq: ^last, patch: %{"a" => %{"text" => "lo!"}}}], ^last}}

    assert_receive {:hal_c2_stream, "th-8", {:live, ^last, _}}
  end

  test "a catch-up that takes several parts is made of whole entities, which may be applied twice" do
    {:ok, offset} =
      Streams.commit("th-20", :thread, thread("th-20") ++ [item(1, 1, %{"text" => ""})])

    big = String.duplicate("x", 100_000)

    for n <- 1..4 do
      append = {"turn-item", "item-1", %{"a" => %{"text" => big}}}
      note = {"note", "n-#{n}", %{"s" => %{"text" => big}}}
      {:ok, _} = Streams.commit("th-20", :thread, [append, note])
    end

    :ok = Streams.subscribe("th-20", self(), offset, %{handle: Streams.Server.handle()})
    assert_receive {:hal_c2_stream, "th-20", {:events, first, ^offset}}
    assert_receive {:hal_c2_stream, "th-20", {:events, _rest, seq}} when seq > offset

    # The reply grew by appends, but a part that was applied and then sent again
    # must not append them twice.
    assert Enum.all?(first, &match?(%{patch: %{"d" => true, "s" => %{}}}, &1))
  end

  test "a store that was running before it kept an id still names its log" do
    id = HalC2.Store.id()
    # As after taking this version's code in place: nothing put the id where it is read.
    key = {:id, {HalC2.Store, HalC2.Store}}
    assert :persistent_term.get(key) == id
    :persistent_term.erase(key)

    assert HalC2.Store.id() == id
    assert Streams.Server.handle() =~ id
  end

  test "an offset kept for other kinds starts over" do
    {:ok, seq} = Streams.commit("th-23", :thread, thread("th-23") ++ [run(1), item(1, 1)])

    runs = %{"run" => %{}}
    :ok = Streams.subscribe("th-23", self(), nil, %{kinds: runs})
    {^seq, %{handle: handle}, rows} = client_snapshot("th-23")
    assert Enum.map(rows, &elem(&1, 0)) == ["run"]
    assert_receive {:hal_c2_stream, "th-23", {:live, ^seq, ^handle}}
    :ok = Streams.unsubscribe("th-23", self())

    # Nothing changed since, but the copy never held the items it now asks for.
    items = %{"turn-item" => %{}}
    :ok = Streams.subscribe("th-23", self(), seq, %{handle: handle, kinds: items})
    assert {^seq, %{handle: other}, [{"turn-item", "item-1", _}]} = client_snapshot("th-23")
    assert other != handle

    # The same kinds resume.
    :ok = Streams.unsubscribe("th-23", self())
    :ok = Streams.subscribe("th-23", self(), seq, %{handle: other, kinds: items})
    assert_receive {:hal_c2_stream, "th-23", {:live, ^seq, ^other}}
    refute_received {:hal_c2_stream, "th-23", {:snapshot, _, _, _, _, _}}
  end

  test "an offset that came with another handle starts over" do
    {:ok, seq} = Streams.commit("th-9", :thread, thread("th-9"))
    :ok = Streams.subscribe("th-9", self(), seq, %{handle: "another-store.1"})
    assert {^seq, _meta, [{"thread", "th-9", _}]} = client_snapshot("th-9")
  end

  test "a client further behind than a replay is sent each changed entity once" do
    {:ok, offset} = Streams.commit("th-10", :thread, thread("th-10") ++ [item(1, 1), item(2, 1)])

    appends = for _ <- 1..2_001, do: {"turn-item", "item-2", %{"a" => %{"text" => "x"}}}

    {:ok, _} =
      Streams.commit("th-10", :thread, appends ++ [{"turn-item", "item-1", HalC2.Patch.delete()}])

    {:ok, last} = Streams.commit("th-10", :thread, [item(3, 1)])

    :ok = Streams.subscribe("th-10", self(), offset, %{handle: Streams.Server.handle()})
    assert_receive {:hal_c2_stream, "th-10", {:events, events, ^last}}

    assert [
             %{entity: "item-2", patch: %{"d" => true, "s" => %{"text" => text}}},
             %{entity: "item-1", patch: %{"d" => true} = gone},
             %{entity: "item-3", seq: ^last, patch: %{"d" => true, "s" => %{}}}
           ] = events

    assert byte_size(text) == 2_001
    assert map_size(gone) == 1
    assert_receive {:hal_c2_stream, "th-10", {:live, ^last, _}}
    refute_received {:hal_c2_stream, "th-10", {:snapshot, _, _, _, _, _}}
  end

  test "a client names the kinds it folds and is sent no others" do
    {:ok, _} = Streams.commit("th-11", :thread, thread("th-11") ++ [run(1), item(1, 1)])

    for {id, role} <- [{"m-user", "user"}, {"m-agent", "assistant"}] do
      message = %{"id" => id, "role" => role, "runId" => "run-1", "text" => ""}
      {:ok, _} = Streams.commit("th-11", :thread, [{"message", id, %{"s" => message}}])
    end

    kinds = %{"turn-item" => %{}, "run" => %{}, "message" => %{"role" => "user"}}
    :ok = Streams.subscribe("th-11", self(), nil, %{kinds: kinds})
    {_seq, _meta, rows} = client_snapshot("th-11")
    assert Enum.map(rows, &elem(&1, 1)) == ~w(run-1 item-1 m-user)

    # The reply's text is the turn item's; its message says the same again.
    {:ok, last} =
      Streams.commit("th-11", :thread, [
        {"turn-item", "item-1", %{"a" => %{"text" => "Hi"}}},
        {"message", "m-agent", %{"a" => %{"text" => "Hi"}}}
      ])

    assert_receive {:hal_c2_stream, "th-11", {:events, [%{entity: "item-1"}], ^last}}
  end

  test "a window holds the newest runs, and pages reach back to the start" do
    seq = long_thread("th-12")
    :ok = Streams.subscribe("th-12", self(), nil, %{window: {:items, 2}})

    {^seq, meta, rows} = client_snapshot("th-12")
    assert meta.floor == 3
    assert ids(rows, "turn-item") == ~w(item-5 item-6)
    assert ids(rows, "node") == ~w(node-5 node-6)
    # What is not a run's own is held whole.
    assert ids(rows, "run") == ~w(run-1 run-2 run-3)
    assert_receive {:hal_c2_stream, "th-12", {:live, ^seq, _}}

    # Nothing is said about entities the client does not hold.
    {:ok, _} =
      Streams.commit("th-12", :thread, [{"turn-item", "item-1", %{"a" => %{"text" => "x"}}}])

    {:ok, last} =
      Streams.commit("th-12", :thread, [{"turn-item", "item-6", %{"a" => %{"text" => "y"}}}])

    assert_receive {:hal_c2_stream, "th-12", {:events, [%{entity: "item-6"}], ^last}}
    refute_received {:hal_c2_stream, "th-12", {:events, [%{entity: "item-1"}], _}}

    :ok = Streams.more("th-12", self(), 3)
    assert_receive {:hal_c2_stream, "th-12", {:page, ^last, page, nil, :done}}
    assert ids(page, "turn-item") == ~w(item-1 item-2 item-3 item-4)
    assert %{"text" => "x"} = Enum.find_value(page, fn {_, id, e} -> if id == "item-1", do: e end)

    # They are the client's now.
    {:ok, next} =
      Streams.commit("th-12", :thread, [{"turn-item", "item-1", %{"a" => %{"text" => "z"}}}])

    assert_receive {:hal_c2_stream, "th-12", {:events, [%{entity: "item-1"}], ^next}}

    :ok = Streams.more("th-12", self(), 3)
    assert_receive {:hal_c2_stream, "th-12", {:page, ^next, [], nil, :done}}
  end

  test "a page is sent before more returns, so it never follows a client into its next subscription" do
    seq = long_thread("th-21")
    :ok = Streams.subscribe("th-21", self(), nil, %{window: {:items, 2}})
    {^seq, _meta, _rows} = client_snapshot("th-21")
    assert_receive {:hal_c2_stream, "th-21", {:live, ^seq, _}}

    :ok = Streams.more("th-21", self(), 3)
    # A client moving to another window leaves with what the old one was sent.
    assert_received {:hal_c2_stream, "th-21", {:page, ^seq, _rows, nil, :done}}

    :ok = Streams.subscribe("th-21", self(), nil, %{window: {:items, 1}})
    assert_received {:hal_c2_stream, "th-21", first}
    assert {:snapshot, ^seq, _at, _rows, :done, %{floor: _}} = first
  end

  # A run of ten commands after a short one, each with its node: the user's message first,
  # and the second command still at work.
  defp long_run(id) do
    said = %{"id" => "said", "role" => "user", "runId" => "run-2", "text" => "Fix it"}

    asked = %{
      "id" => "asked",
      "type" => "user_message",
      "runId" => "run-2",
      "messageId" => "said"
    }

    commands =
      for n <- 1..10 do
        status = if n == 2, do: "running", else: "completed"
        fields = %{"type" => "command_execution", "status" => status, "nodeId" => "at-#{n}"}
        node = %{"id" => "at-#{n}", "runId" => "run-2"}
        [{"node", "at-#{n}", %{"s" => node}}, item(n, 2, fields)]
      end

    changes =
      thread(id) ++
        [run(1), item(0, 1), run(2)] ++
        [{"message", "said", %{"s" => said}}, {"turn-item", "asked", %{"s" => asked}}] ++
        List.flatten(commands)

    {:ok, seq} = Streams.commit(id, :thread, changes)
    seq
  end

  @partial %{partial: true, window: {:items, 3}}

  test "a client that understands it opens inside a long run, and pages reach its start first" do
    seq = long_run("th-40")
    :ok = Streams.subscribe("th-40", self(), nil, @partial)

    {^seq, meta, rows} = client_snapshot("th-40")
    # The user's message and what is still running are held wherever they lie.
    assert ids(rows, "message") == ["said"]
    assert ids(rows, "turn-item") == ~w(asked item-2 item-8 item-9 item-10)
    assert ids(rows, "node") == ~w(at-2 at-8 at-9 at-10)
    assert %{floor: 2, cut: %{run: "run-2", items: 6} = cut} = meta
    assert_receive {:hal_c2_stream, "th-40", {:live, ^seq, _}}

    # Nothing is said of an item that was left out, and all of one that was not.
    {:ok, _} = Streams.commit("th-40", :thread, [item(3, 2, %{"status" => "failed"})])
    {:ok, last} = Streams.commit("th-40", :thread, [item(2, 2, %{"status" => "completed"})])
    assert_receive {:hal_c2_stream, "th-40", {:events, [%{entity: "item-2"}], ^last}}
    refute_received {:hal_c2_stream, "th-40", {:events, _, _}}

    # The rows before the cut, those held already among them to say where the new ones go.
    :ok = Streams.more("th-40", self(), 4)
    assert_receive {:hal_c2_stream, "th-40", {:page, ^last, page, 2, :done, next}}
    assert ids(page, "turn-item") == ~w(asked item-2 item-4 item-5 item-6 item-7)
    assert %{run: "run-2", items: 2} = next
    assert next.from < cut.from

    # Whole again, without a row of the run before it.
    :ok = Streams.more("th-40", self(), 4)
    assert_receive {:hal_c2_stream, "th-40", {:page, ^last, page, 2, :done, nil}}
    assert ids(page, "turn-item") == ~w(asked item-1 item-2 item-3)
    assert Enum.find_value(page, fn {_, id, e} -> id == "item-3" && e["status"] end) == "failed"

    :ok = Streams.more("th-40", self(), 4)
    assert_receive {:hal_c2_stream, "th-40", {:page, ^last, page, nil, :done, nil}}
    assert ids(page, "turn-item") == ~w(item-0)
  end

  test "what a client shows beside a turn's work is held from before the cut" do
    long_run("th-46")
    standing = ~w(subagent error system_notice proposed_plan todo_list)

    {:ok, seq} =
      Streams.commit(
        "th-46",
        :thread,
        for({type, n} <- Enum.with_index(standing, 3), do: item(n, 2, %{"type" => type}))
      )

    :ok = Streams.subscribe("th-46", self(), nil, @partial)

    {^seq, meta, rows} = client_snapshot("th-46")
    assert ids(rows, "turn-item") == ["asked" | for(n <- 2..10, do: "item-#{n}")]
    # Only the command that opened the run is left out.
    assert %{cut: %{items: 1}} = meta
  end

  test "a client that does not say it understands a run held in part is sent whole runs" do
    seq = long_run("th-41")
    :ok = Streams.subscribe("th-41", self(), nil, %{window: {:items, 3}})

    {^seq, meta, rows} = client_snapshot("th-41")
    assert meta == %{handle: Streams.Server.handle(), floor: 2}
    assert length(ids(rows, "turn-item")) == 11
    assert_receive {:hal_c2_stream, "th-41", {:live, ^seq, _}}

    :ok = Streams.more("th-41", self(), 3)
    assert_receive {:hal_c2_stream, "th-41", {:page, ^seq, page, nil, :done}}
    assert ids(page, "turn-item") == ~w(item-0)
  end

  test "a client that holds a run in part resumes with its cut, and lacks what it lacked" do
    seq = long_run("th-42")
    :ok = Streams.subscribe("th-42", self(), nil, @partial)
    {^seq, meta, _rows} = client_snapshot("th-42")
    Streams.unsubscribe("th-42", self())

    {:ok, last} =
      Streams.commit("th-42", :thread, [
        item(3, 2, %{"status" => "failed"}),
        item(9, 2, %{"status" => "failed"}),
        item(11, 2)
      ])

    held = %{partial: true, handle: meta.handle, window: {:floor, meta.floor}, cut: meta.cut}
    :ok = Streams.subscribe("th-42", self(), seq, held)
    assert_receive {:hal_c2_stream, "th-42", {:events, events, ^last}}
    assert Enum.map(events, & &1.entity) == ~w(item-9 item-11)

    # An MC that holds only whole runs would patch rows this client lacks: it does not know
    # the handle, and sends the thread instead.
    refute meta.handle == Streams.Server.handle()

    # And a client whose copy came from such an MC holds its runs whole, and keeps it.
    whole = %{partial: true, handle: Streams.Server.handle(), window: {:floor, 2}, cut: nil}
    :ok = Streams.subscribe("th-42", self(), seq, whole)
    assert_receive {:hal_c2_stream, "th-42", {:events, events, ^last}}
    assert Enum.map(events, & &1.entity) == ~w(item-3 item-9 item-11)
  end

  test "a cut named with another log's handle is not taken: the floor's run is sent whole" do
    seq = long_run("th-45")
    :ok = Streams.subscribe("th-45", self(), nil, @partial)
    {^seq, meta, _rows} = client_snapshot("th-45")
    Streams.unsubscribe("th-45", self())

    held = %{partial: true, handle: "another", window: {:floor, meta.floor}, cut: meta.cut}
    :ok = Streams.subscribe("th-45", self(), seq, held)
    {^seq, sent, rows} = client_snapshot("th-45")
    refute is_map_key(sent, :cut)
    assert length(ids(rows, "turn-item")) == 11
  end

  test "a run held in part leaves the window whole when it is rolled back" do
    _ = long_run("th-43")
    :ok = Streams.subscribe("th-43", self(), nil, @partial)
    {_seq, _meta, rows} = client_snapshot("th-43")

    rolled = [{"run", "run-2", %{"s" => %{"status" => "rolled_back"}}}]
    {:ok, last} = Streams.commit("th-43", :thread, rolled)
    assert_receive {:hal_c2_stream, "th-43", {:events, events, ^last}}

    gone = for %{entity: id, patch: patch} <- events, patch == HalC2.Patch.delete(), do: id
    held = for kind <- ~w(message turn-item node), id <- ids(rows, kind), id != "item-0", do: id
    assert Enum.sort(gone) == Enum.sort(held)

    :ok = Streams.more("th-43", self(), 3)
    assert_receive {:hal_c2_stream, "th-43", {:page, ^last, page, nil, :done, nil}}
    assert ids(page, "turn-item") == ~w(item-0)
  end

  test "a subscription from before runs were held in part pages on as it was" do
    seq = long_run("th-44")
    :ok = Streams.subscribe("th-44", self(), nil, %{window: {:items, 3}})
    {^seq, _meta, _rows} = client_snapshot("th-44")

    server = Streams.ensure("th-44")
    subs = fn subs -> Map.new(subs, fn {pid, sub} -> {pid, Map.delete(sub, :partial)} end) end
    :sys.replace_state(server, &Map.update!(&1, :subscribers, subs))

    :ok = Streams.more("th-44", self(), 3)
    assert_receive {:hal_c2_stream, "th-44", {:page, ^seq, page, nil, :done}}
    assert ids(page, "turn-item") == ~w(item-0)
  end

  # A socket's `more` for a subscription it has since replaced, arriving late:
  # only the tag it carries tells the stream it is not the new one's.
  test "a more carrying an old subscription's tag does not page the new one" do
    seq = long_thread("th-22")
    old = {node(), make_ref()}
    new = {node(), make_ref()}

    :ok = Streams.subscribe("th-22", self(), nil, %{window: {:items, 2}, tag: old})
    assert_receive {:hal_c2_stream, {"th-22", ^old}, {:snapshot, ^seq, _, _, :done, _}}
    assert_receive {:hal_c2_stream, {"th-22", ^old}, {:live, ^seq, _}}

    GenServer.cast(Streams.ensure("th-22"), {:unsubscribe, self(), old})
    :ok = Streams.subscribe("th-22", self(), nil, %{window: {:items, 2}, tag: new})
    assert_receive {:hal_c2_stream, {"th-22", ^new}, {:snapshot, ^seq, _, _, :done, _}}
    assert_receive {:hal_c2_stream, {"th-22", ^new}, {:live, ^seq, _}}

    :ok = Streams.more("th-22", self(), 3, old)
    refute_received {:hal_c2_stream, {"th-22", ^new}, {:page, _, _, _, _}}

    # The new subscription's own `more` still pages, from its own floor.
    :ok = Streams.more("th-22", self(), 3, new)
    assert_receive {:hal_c2_stream, {"th-22", ^new}, {:page, ^seq, page, nil, :done}}
    assert ids(page, "turn-item") == ~w(item-1 item-2 item-3 item-4)
  end

  test "a window never holds a rolled-back run" do
    _ = long_thread("th-13")

    {:ok, _} =
      Streams.commit("th-13", :thread, [{"run", "run-2", %{"s" => %{"status" => "rolled_back"}}}])

    :ok = Streams.subscribe("th-13", self(), nil, %{window: {:items, 3}})
    {_seq, meta, rows} = client_snapshot("th-13")
    assert meta.floor == nil
    assert ids(rows, "turn-item") == ~w(item-1 item-2 item-5 item-6)
  end

  test "an entity that comes into a client's view is sent whole, and one that leaves is deleted" do
    {:ok, _} = Streams.commit("th-16", :thread, thread("th-16"))
    message = %{"id" => "m1", "role" => "assistant", "text" => "Draft"}
    {:ok, _} = Streams.commit("th-16", :thread, [{"message", "m1", %{"s" => message}}])

    :ok = Streams.subscribe("th-16", self(), nil, %{kinds: %{"message" => %{"role" => "user"}}})
    assert {_seq, _meta, []} = client_snapshot("th-16")

    # A patch alone would leave the client with a message made of one field.
    {:ok, entered} =
      Streams.commit("th-16", :thread, [{"message", "m1", %{"s" => %{"role" => "user"}}}])

    assert_receive {:hal_c2_stream, "th-16", {:events, [event], ^entered}}

    assert %{entity: "m1", patch: %{"d" => true, "s" => %{"role" => "user", "text" => "Draft"}}} =
             event

    {:ok, left} =
      Streams.commit("th-16", :thread, [{"message", "m1", %{"s" => %{"role" => "assistant"}}}])

    assert_receive {:hal_c2_stream, "th-16", {:events, [%{entity: "m1", patch: gone}], ^left}}
    assert gone == HalC2.Patch.delete()

    # And nothing more is said of it.
    {:ok, _} = Streams.commit("th-16", :thread, [{"message", "m1", %{"a" => %{"text" => "!"}}}])
    refute_receive {:hal_c2_stream, "th-16", {:events, _, _}}, 50
  end

  test "a run rolled back takes its items out of a window" do
    seq = long_thread("th-17")
    :ok = Streams.subscribe("th-17", self(), nil, %{window: {:items, 4}})
    {^seq, %{floor: 2}, rows} = client_snapshot("th-17")
    assert ids(rows, "turn-item") == ~w(item-3 item-4 item-5 item-6)

    status = fn run, status -> [{"run", "run-#{run}", %{"s" => %{"status" => status}}}] end
    {:ok, rolled} = Streams.commit("th-17", :thread, status.(3, "rolled_back"))
    assert_receive {:hal_c2_stream, "th-17", {:events, events, ^rolled}}

    gone =
      for %{kind: kind, entity: id, patch: %{"d" => true} = patch} <- events,
          map_size(patch) == 1,
          do: {kind, id}

    assert Enum.sort(gone) == [
             {"node", "node-5"},
             {"node", "node-6"},
             {"turn-item", "item-5"},
             {"turn-item", "item-6"}
           ]

    # A run before the window's floor was never held: nothing is said of its items.
    {:ok, earlier} = Streams.commit("th-17", :thread, status.(1, "rolled_back"))

    assert_receive {:hal_c2_stream, "th-17",
                    {:events, [%{kind: "run", entity: "run-1"}], ^earlier}}
  end

  test "a run queued before a window's floor is held until it runs" do
    message = fn run ->
      {"message", "message-#{run}",
       %{"s" => %{"id" => "message-#{run}", "role" => "user", "runId" => "run-#{run}"}}}
    end

    changes =
      thread("th-23") ++
        [run(1), run(2, "queued"), message.(2)] ++
        for(run <- 3..4, change <- [run(run) | run_items(run)], do: change)

    {:ok, seq} = Streams.commit("th-23", :thread, changes)
    :ok = Streams.subscribe("th-23", self(), nil, %{window: {:items, 4}})
    {^seq, %{floor: 3}, rows} = client_snapshot("th-23")
    assert ids(rows, "message") == ["message-2"]

    # Once it runs it is as old as its ordinal, and leaves the window.
    {:ok, started} =
      Streams.commit("th-23", :thread, [{"run", "run-2", %{"s" => %{"status" => "running"}}}])

    assert_receive {:hal_c2_stream, "th-23", {:events, events, ^started}}
    assert %{patch: gone} = Enum.find(events, &(&1.entity == "message-2"))
    assert gone == HalC2.Patch.delete()
  end

  test "a client that was away while a run was rolled back is told its items are gone" do
    seq = long_thread("th-18")
    rolled = [{"run", "run-3", %{"s" => %{"status" => "rolled_back"}}}]
    {:ok, last} = Streams.commit("th-18", :thread, rolled)

    client = %{handle: Streams.Server.handle(), window: {:floor, 2}}
    :ok = Streams.subscribe("th-18", self(), seq, client)
    assert_receive {:hal_c2_stream, "th-18", {:events, events, ^last}}

    gone =
      for %{kind: "turn-item", entity: id, patch: %{"d" => true} = patch} <- events,
          map_size(patch) == 1,
          do: id

    assert Enum.sort(gone) == ~w(item-5 item-6)
  end

  test "a client that was away while a run went back to the queue gets each of its items once, as it is now" do
    {:ok, seq} =
      Streams.commit("th-31", :thread, thread("th-31") ++ [run(1), item(1, 1, %{"text" => "t"})])

    {:ok, last} =
      Streams.commit("th-31", :thread, [
        {"run", "run-1", %{"s" => %{"status" => "queued"}}},
        {"turn-item", "item-1", %{"a" => %{"text" => "a"}}}
      ])

    client = %{handle: Streams.Server.handle(), window: {:floor, 1}}
    :ok = Streams.subscribe("th-31", self(), seq, client)
    assert_receive {:hal_c2_stream, "th-31", {:events, events, ^last}}

    # Sent whole, it already holds the append: the append sent after it showed twice.
    # The offset it moves to is past the append, so a client cut off before `live`
    # is not sent it again.
    assert [%{patch: %{"d" => true, "s" => %{"text" => "ta"}}}] =
             Enum.filter(events, &(&1.entity == "item-1"))
  end

  test "a client that holds no runs is still told a rolled-back run's items are gone" do
    seq = long_thread("th-22")
    rolled = [{"run", "run-3", %{"s" => %{"status" => "rolled_back"}}}]
    {:ok, last} = Streams.commit("th-22", :thread, rolled)

    gone = fn events ->
      for(%{entity: id, patch: patch} <- events, patch == HalC2.Patch.delete(), do: id)
      |> Enum.sort()
    end

    # From the log.
    items_only = %{kinds: %{"turn-item" => %{}}, window: %{floor: 2}}
    handle = Streams.Server.handle(items_only.kinds)
    client = %{handle: handle, kinds: items_only.kinds, window: {:floor, 2}}
    :ok = Streams.subscribe("th-22", self(), seq, client)
    assert_receive {:hal_c2_stream, "th-22", {:events, events, ^last}}
    assert Enum.all?(events, &(&1.kind == "turn-item"))
    assert gone.(events) == ~w(item-5 item-6)

    # And as what changed since, which is what a larger catch-up is made of.
    stream = Streams.Server.state(Streams.ensure("th-22"))
    events = HalC2.Streams.View.changed_since(items_only, stream, seq)
    assert Enum.all?(events, &(&1.kind == "turn-item"))
    assert gone.(events) == ~w(item-5 item-6)
  end

  test "runs rolled back together each take their own items out of a window" do
    seq = long_thread("th-40")
    rolled = for run <- [2, 3], do: {"run", "run-#{run}", %{"s" => %{"status" => "rolled_back"}}}

    gone = fn events ->
      for(
        %{kind: kind, entity: id, patch: patch} <- events,
        patch == HalC2.Patch.delete(),
        do: {kind, id}
      )
      |> Enum.sort()
    end

    all_gone =
      Enum.sort(
        for n <- 3..6, pair <- [{"node", "node-#{n}"}, {"turn-item", "item-#{n}"}], do: pair
      )

    # Live, to a client holding both runs.
    :ok = Streams.subscribe("th-40", self(), nil, %{window: {:items, 4}})
    {^seq, %{floor: 2}, _rows} = client_snapshot("th-40")
    assert_receive {:hal_c2_stream, "th-40", {:live, ^seq, _}}
    {:ok, last} = Streams.commit("th-40", :thread, rolled)
    assert_receive {:hal_c2_stream, "th-40", {:events, events, ^last}}
    assert gone.(events) == all_gone
    :ok = Streams.unsubscribe("th-40", self())

    # Replayed, to a client that was away.
    client = %{handle: Streams.Server.handle(), window: {:floor, 2}}
    :ok = Streams.subscribe("th-40", self(), seq, client)
    assert_receive {:hal_c2_stream, "th-40", {:events, events, ^last}}
    assert gone.(events) == all_gone

    # And as what changed since.
    stream = Streams.Server.state(Streams.ensure("th-40"))
    events = HalC2.Streams.View.changed_since(%{kinds: nil, window: %{floor: 2}}, stream, seq)
    assert gone.(events) == all_gone
  end

  test "a client that kept a window resumes it" do
    seq = long_thread("th-14")

    {:ok, _} =
      Streams.commit("th-14", :thread, [{"turn-item", "item-2", %{"a" => %{"text" => "x"}}}])

    {:ok, last} =
      Streams.commit("th-14", :thread, [{"turn-item", "item-4", %{"a" => %{"text" => "y"}}}])

    client = %{handle: Streams.Server.handle(), window: {:floor, 2}}
    :ok = Streams.subscribe("th-14", self(), seq, client)
    assert_receive {:hal_c2_stream, "th-14", {:events, [%{entity: "item-4"}], ^last}}
    assert_receive {:hal_c2_stream, "th-14", {:live, ^last, _}}
  end

  test "a watcher is told of changes without being sent the stream" do
    {:ok, seq} = Streams.commit("th-15", :thread, thread("th-15"))
    :ok = Streams.watch("th-15", self())
    assert_receive {:hal_c2_stream, "th-15", {:live, ^seq}}
    {:ok, next} = Streams.commit("th-15", :thread, append("x"))
    assert_receive {:hal_c2_stream, "th-15", {:changed, ^next}}
    refute_received {:hal_c2_stream, "th-15", {:snapshot, _, _, _, _}}
  end

  test "a client that holds an MC's rows as the MC started with them is sent none of them again" do
    {:ok, _} = Streams.commit("th-19", :thread, thread("th-19", %{"projectId" => "p"}))
    :ok = Streams.flush_shell("th-19")
    # Started again, the shell reads its rows from the store: they are version 0.
    :ok = stop_supervised(HalC2.Shell)
    start_supervised!(HalC2.Shell)

    name = Atom.to_string(node())

    %{mcs: [%{epoch: epoch, rev: 0, reset: true}], rows: [{_mc, "th-19", "thread", _row}]} =
      HalC2.Shell.subscribe(self(), %{})

    assert %{mcs: [%{rev: 0, reset: false}], rows: []} =
             HalC2.Shell.subscribe(self(), %{name => {epoch, 0}})
  end

  test "a shell that takes this version's code in place gives its rows versions" do
    {:ok, _} = Streams.commit("th-21", :thread, thread("th-21", %{"projectId" => "p"}))
    :ok = Streams.flush_shell("th-21")
    :ok = HalC2.Shell.subscribe(self())

    # Its state as the version before kept it: subscribers by their monitor alone, in
    # the state rather than a table, and no versions.
    :ok = :sys.suspend(HalC2.Shell)
    test = self()

    :sys.replace_state(HalC2.Shell, fn state ->
      :ets.delete(HalC2.Shell.Subscribers)
      :ets.delete(HalC2.Shell.Versions)
      %{online: state.online, subscribers: %{test => make_ref()}}
    end)

    :ok = :sys.change_code(HalC2.Shell, HalC2.Shell, nil, nil)
    :ok = :sys.resume(HalC2.Shell)

    # A member that has not taken it yet is not answered, and does no harm.
    GenServer.cast(HalC2.Shell, {:peer_rows, :"old@127.0.0.1", [{"x", {"thread", %{}}}]})
    GenServer.cast(HalC2.Shell, {:peer_hello, :"old@127.0.0.1"})

    assert {epoch, 0} = HalC2.Shell.version()
    assert is_binary(epoch)

    # The subscriber from before is still told of changes, as it was.
    {:ok, _} =
      Streams.commit("th-21", :thread, [{"thread", "th-21", %{"s" => %{"title" => "new"}}}])

    :ok = Streams.flush_shell("th-21")
    assert_receive {:hal_c2_shell, {:rows, _mc, [{"th-21", {"thread", %{"title" => "new"}}}]}}
    assert {^epoch, 1} = HalC2.Shell.version()
  end

  test "thread changes update the shell row and notify its subscribers" do
    :ok = HalC2.Shell.subscribe(self())
    {:ok, _} = Streams.commit("th-4", :thread, thread("th-4", %{"projectId" => "p"}))

    # Rows are recomputed shortly after a commit, not on every one; the flush is the
    # receipt that this one went out.
    :ok = Streams.flush_shell("th-4")
    assert {mc, {"thread", row}} = shell_row_sent("th-4")
    assert mc == node()
    assert %{"id" => "th-4", "title" => "t", "projectId" => "p", "status" => "idle"} = row

    {:ok, _} =
      Streams.commit("th-4", :thread, [{"thread", "th-4", %{"s" => %{"title" => "Renamed"}}}])

    :ok = Streams.flush_shell("th-4")
    assert {_, {"thread", %{"title" => "Renamed"}}} = shell_row_sent("th-4")

    assert [{"thread", %{"title" => "Renamed"}}] =
             for({{_, "th-4"}, kind_row} <- HalC2.Shell.rows(), do: kind_row)
  end

  # The row reads every message and turn item a thread has in memory, so a flush that
  # left its timer to fire rebuilt it once more for nothing, in the middle of whatever
  # the stream decided next (a control command on a long thread, say).
  test "a flushed sidebar row is not rebuilt when its debounce fires" do
    {:ok, _} = Streams.commit("th-22", :thread, thread("th-22"))
    server = Streams.ensure("th-22")
    :ok = Streams.flush_shell("th-22")

    :erlang.trace_pattern({HalC2.Projection, :row, 3}, true, [])
    on_exit(fn -> :erlang.trace_pattern({HalC2.Projection, :row, 3}, false, []) end)
    :erlang.trace(server, true, [:receive, :call])

    # The debounce the commit set, delivered after the flush and now handled.
    assert_receive {:trace, ^server, :receive, {:shell, _ref}}, 5_000
    _ = :sys.get_state(server)
    :erlang.trace(server, false, [:receive, :call])

    refute_received {:trace, ^server, :call, {HalC2.Projection, :row, _}}
  end

  # The first row of `id` the shell has sent this process, whatever else came with it
  # or before it.
  defp shell_row_sent(id) do
    receive do
      {:hal_c2_shell, {:rows, mc, rows}} ->
        case List.keyfind(rows, id, 0) do
          {^id, kind_row} -> {mc, kind_row}
          nil -> shell_row_sent(id)
        end
    after
      0 -> flunk("the shell sent no row of #{id}")
    end
  end

  # A stream stopping between `Streams.ensure/1` and the call that follows it, as its
  # idle timeout can: the hook stops it, once, as the caller is about to call.
  def stop_once(:ensured, id) do
    unless Process.get(:stopped) do
      Process.put(:stopped, true)
      :ok = GenServer.stop(Streams.ensure(id))
    end
  end

  def stop_once(_stage, _id), do: :ok

  describe "a stream that stops after the caller found it" do
    setup do
      Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :stop_once, []})
      on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)
    end

    test "still takes a commit" do
      assert {:ok, 1} = Streams.commit("th-30", :thread, thread("th-30"))
    end

    test "still takes a transact" do
      assert :done = Streams.transact("th-31", :thread, fn _ -> {thread("th-31"), :done} end)
    end

    test "still takes a subscriber" do
      assert {:ok, server} = Streams.follow("th-32", self(), nil, %{})
      assert Process.alive?(server)
      assert_receive {:hal_c2_stream, "th-32", {:live, _, _}}
    end
  end

  # A stream `Streams.stop/1` stops while the caller's call waits in its mailbox: the
  # hook holds the server, once, and stops it as soon as the call reaches it.
  def shut_down_once(:ensured, id) do
    unless Process.get(:stopped) do
      Process.put(:stopped, true)
      server = Streams.ensure(id)
      caller = self()

      spawn_link(fn ->
        :erlang.trace(server, true, [:receive])
        :ok = :sys.suspend(server)
        send(caller, :held)

        receive do
          {:trace, ^server, :receive, {:"$gen_call", {^caller, _}, _}} -> :ok = Streams.stop(id)
        end
      end)

      receive do: (:held -> :ok)
    end
  end

  def shut_down_once(_stage, _id), do: :ok

  describe "a stream stopped while the caller's call waits on it" do
    setup do
      Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :shut_down_once, []})
      on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)
    end

    test "still takes a commit" do
      assert {:ok, 1} = Streams.commit("th-33", :thread, thread("th-33"))
      assert %{"th-33" => _} = "th-33" |> Streams.state() |> StreamState.get("thread")
    end

    test "still answers a read" do
      assert %StreamState{} = Streams.state("th-34")
    end

    # The supervisor's :shutdown stops it however many subscribers it has.
    test "with a subscriber, still takes a commit" do
      Process.put(:stopped, true)
      :ok = Streams.subscribe("th-35", self(), nil)
      Process.delete(:stopped)

      assert {:ok, 1} = Streams.commit("th-35", :thread, thread("th-35"))
      assert %{"th-35" => _} = "th-35" |> Streams.state() |> StreamState.get("thread")
    end
  end
end
