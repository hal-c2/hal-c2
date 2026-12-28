defmodule HalC2.Steps.Timeline.ScrollingAndLinks do
  @moduledoc """
  Steps for the `@mc` scenarios of `features/timeline/scrolling-and-links.feature`:
  a client following a thread stream over the WebSocket. The agent's writing is
  committed straight to the thread's stream, as the turn writer does, while the
  MC's socket process for the client is held with `:sys.suspend/1` so that a burst
  lands in its mailbox before it can send anything, as it does behind a slow client.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc, as: TestMc
  alias HalC2.Test.Mc.World

  @history 300
  # The turn items a client asks for at a time.
  @window 150
  @reply "message:live-reply"

  step "the user is looking at a long thread in {string}", %{args: [project]} = context do
    context =
      if Map.has_key?(context.projects, project),
        do: context,
        else: World.create_project(context, project)

    context =
      context
      |> World.create_thread("Current thread", project)
      |> Map.put(:current, "Current thread")

    id = World.thread_id(context, "Current thread")
    at = HalC2.Orchestration.Entities.now()

    history =
      for n <- 1..@history do
        {"message", "message:history-#{n}",
         %{"s" => message(id, "message:history-#{n}", "Earlier reply #{n}.", at)}}
      end

    {:ok, _} = HalC2.Streams.commit(id, :thread, history)

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"message", @reply, %{"s" => message(id, @reply, "", at)}}
      ])

    context
  end

  step "a client is following the thread", context do
    follow(context)
  end

  step "a client is following a thread whose agent streams faster than the client reads",
       context do
    follow(context)
  end

  step "the agent writes more of its reply", context do
    deltas = for n <- 1..20, do: "word#{n} "
    seq = burst(context, deltas)
    Map.merge(context, %{written: Enum.join(deltas), last_seq: seq})
  end

  step "the client receives the new text without asking again", context do
    {frames, client} = frames_until(context.follower, context.sub_id, context.last_seq)
    reply = Enum.reduce(events(frames), context.reply, &apply_event(&2, &1))
    assert reply["text"] == context.written
    Map.merge(context, %{follower: client, received: frames})
  end

  step "a burst of streamed text arrives as one update", context do
    assert [%{"offset" => offset, "events" => [[_seq, "message", @reply, patch, _at]]}] =
             context.received

    assert offset == context.last_seq
    assert patch == %{"a" => %{"text" => context.written}}
    context
  end

  step "the client falls too far behind", context do
    # Nine 1 MB pieces: past the 8 MB a socket holds for one subscription.
    chunk = String.duplicate("x", 1024 * 1024)
    deltas = for n <- 1..9, do: "#{n}:" <> chunk
    seq = burst(context, deltas)
    Map.merge(context, %{written: Enum.join(deltas), last_seq: seq})
  end

  step "the client is told to resync", context do
    {frame, client} =
      TestMc.await(
        context.follower,
        &(&1["id"] == context.sub_id and &1["t"] in ~w(events resync)),
        5_000
      )

    # Nothing of the burst was sent: the client resumes from what it last had.
    assert %{"t" => "resync", "offset" => offset} = frame
    assert offset == context.offset
    Map.put(context, :follower, client)
  end

  step "it receives everything since its last position without gaps", context do
    client =
      sub(context.follower, context.sub_id, context.shape, context.offset)

    {frames, client} = frames_until(client, context.sub_id, context.last_seq, 10_000)

    {live, client} =
      TestMc.await(client, &(&1["id"] == context.sub_id and &1["t"] == "live"), 5_000)

    assert live["offset"] == context.last_seq

    # A replay from the offset, not a fresh snapshot, and it ends at the newest event.
    assert Enum.all?(frames, &(&1["t"] == "events"))
    assert List.last(frames)["offset"] == context.last_seq
    reply = Enum.reduce(events(frames), context.reply, &apply_event(&2, &1))
    assert reply["text"] == context.written
    Map.put(context, :follower, client)
  end

  # --- a last turn of many tool calls ----------------------------------------------------
  # What the MC answers a client that opens the thread, through its paged history or with a
  # window on its stream; folding the work is the client's.

  step "the last turn of {string} ran {int} tool calls after the user's message",
       %{args: [thread, count]} = context do
    context =
      context
      |> World.create_thread(thread)
      |> World.numbered_run(thread, 1, "completed", %{"userMessageId" => "msg-first"})
      |> user_message(thread, "msg-first", "run-1", "why does the login fail?")
      |> World.numbered_run(thread, 2, "completed", %{"userMessageId" => "msg-last"})
      |> user_message(thread, "msg-last", "run-2", "fix the login")

    id = World.thread_id(context, thread)
    {:ok, _} = HalC2.Streams.commit(id, :thread, for(n <- 1..count, do: tool(id, "run-2", n)))
    Map.put(context, :current, thread)
  end

  step "the user's last message is shown", context do
    assert [%{"text" => "fix the login"}] = opened(context, "message")

    assert ["turn-item:user:msg-last"] =
             for(%{"type" => "user_message", "id" => id} <- opened(context, "turn-item"), do: id)

    {window, _client} = open_window(context, @window)
    assert [%{"text" => "fix the login"}] = entities(window, "message")
    Map.put(context, :window, window)
  end

  step "the turn's work is shown folded, with up to {int} of its items loaded",
       %{args: [most]} = context do
    work =
      for %{"type" => "command_execution", "id" => id} <- opened(context, "turn-item"), do: id

    assert length(work) in 1..most
    assert "tool-600" in work
    # The rest is there to load.
    assert is_binary(context.history["cursor"])

    # On the stream: the newest calls, in full, and how many of the turn's are not there.
    assert tools(context.window) == Enum.map((600 - most + 1)..600, &"tool-#{&1}")
    assert %{"run" => "run-2", "items" => 450} = context.window["cut"]
    context
  end

  # --- earlier turns of a thread an agent started --------------------------------------------

  @calls 400

  step "a long thread was started by an agent with no user turn and has earlier messages and work rows",
       context do
    context =
      context
      |> World.create_thread("Nightly audit")
      |> World.numbered_run("Nightly audit", 1, "completed", %{})
      |> Map.put(:current, "Nightly audit")

    id = World.thread_id(context, "Nightly audit")
    at = HalC2.Orchestration.Entities.now()

    # The agent says something after every hundredth call.
    work =
      for n <- 1..@calls, entity <- [tool(id, "run-1", n) | note(id, "run-1", n, at)], do: entity

    {:ok, _} = HalC2.Streams.commit(id, :thread, work)
    context
  end

  step "the user clicks {string} from the initial snapshot", context do
    {window, client} = open_window(context, @window)
    # The initial snapshot starts inside the one turn there is.
    assert length(tools(window)) < @calls
    assert %{"run" => "run-1"} = window["cut"]

    # One click, which a client answers with a page after another until the turn starts.
    {pages, _client} = earlier_pages(client, window, [])
    Map.merge(context, %{window: window, pages: pages})
  end

  step "the MC resolves the cursor against the unfolded rows and returns the adjacent earlier page without dropping middle messages",
       context do
    # From the oldest page to the snapshot, every row once and in its place.
    parts = Enum.reverse([context.window | context.pages])
    assert length(parts) > 2
    assert Enum.flat_map(parts, &tools/1) == Enum.map(1..@calls, &"tool-#{&1}")

    for kind <- ["message", "turn-item"] do
      notes = for part <- parts, %{"id" => "note-" <> n} <- entities(part, kind), do: n
      assert notes == ["100", "200", "300", "400"]
    end

    for page <- context.pages, do: assert(length(entities(page, "turn-item")) <= @window)
    context
  end

  # --- a citation in the checkout the agent entered ----------------------------------------
  # The client finds the checkout: it reads the `cd` in the agent's command and asks the MC
  # for the file there once the project has none of that name.

  step "the agent changed into another checkout and cited a relative file found only there",
       context do
    title = "Citing thread"
    # Outside the scenario's home: the MC keeps clients out of its own folders.
    checkout = Path.join(System.tmp_dir!(), "elsewhere-#{System.unique_integer([:positive])}")
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(checkout) end)
    File.mkdir_p!(Path.join(checkout, "notes"))
    World.git!(checkout, ~w(init -q -b main))
    File.write!(Path.join(checkout, "notes/plan.md"), "# The plan\n")
    context = context |> World.working_thread(title) |> Map.put(:current, title)
    refute checkout in HalC2.Projects.roots()

    cite = %{"type" => "agentMessage", "id" => "cite", "text" => "See [the plan](notes/plan.md)."}

    World.codex_notify(context, title, "item/completed", %{
      "item" => %{
        "type" => "commandExecution",
        "id" => "enter",
        "command" => "cd #{checkout} && cat notes/plan.md",
        "status" => "completed",
        "exitCode" => 0,
        "aggregatedOutput" => "# The plan\n"
      }
    })

    World.codex_notify(context, title, "item/started", %{"item" => %{cite | "text" => ""}})
    World.codex_notify(context, title, "item/completed", %{"item" => cite})

    World.await_state(context, title, fn state ->
      Enum.any?(HalC2.StreamState.list(state, "turn-item"), &(&1["text"] == cite["text"]))
    end)

    Map.put(context, :checkout, checkout)
  end

  step "the user follows the citation", context do
    title = World.current(context)
    {items, context} = World.timeline(context, title)
    [reply] = for %{"text" => "See " <> _ = text} <- items, do: text
    [_, cited] = Regex.run(~r/\]\(([^)]+)\)/, reply)

    [entered] =
      for %{"type" => "command_execution", "input" => "cd " <> rest} <- items,
          do: rest |> String.split(" && ") |> hd()

    root = World.project(context).root
    {reply, context} = read_file(context, root, cited)
    assert {:error, _, %{"_tag" => "ProjectReadFileError"}} = reply

    {reply, context} = read_file(context, entered, cited)
    Map.put(context, :followed, reply)
  end

  step "the file opens from that checkout even if it is not registered as a project",
       context do
    assert {:ok, %{"contents" => "# The plan\n"}} = context.followed
    refute context.checkout in HalC2.Projects.roots()
    context
  end

  defp read_file(context, cwd, path),
    do: World.call(context, "projects.readFile", %{"cwd" => cwd, "relativePath" => path})

  # --- helpers -----------------------------------------------------------------------

  defp user_message(context, thread, id, run, text) do
    context
    |> World.add_message(thread, "user", text, nil, %{"id" => id, "runId" => run})
    |> World.add_item(thread, "turn-item:user:#{id}", "user_message", run, %{"messageId" => id})
  end

  defp opened(context, kind), do: entities(context.history, kind)

  defp entities(%{"rows" => rows}, kind), do: for([^kind, _id, entity] <- rows, do: entity)

  defp tools(part), do: for(%{"id" => "tool-" <> _ = id} <- entities(part, "turn-item"), do: id)

  defp tool(thread_id, run, n) do
    at = HalC2.Orchestration.Entities.now()

    item = %{
      "id" => "tool-#{n}",
      "threadId" => thread_id,
      "runId" => run,
      "type" => "command_execution",
      "status" => "completed",
      "ordinal" => 1_000_000 + n,
      "startedAt" => at,
      "completedAt" => at,
      "updatedAt" => at
    }

    {"turn-item", item["id"], %{"s" => item}}
  end

  defp note(thread_id, run, n, at) when rem(n, 100) == 0 do
    id = "note-#{n}"
    text = "Checked #{n}."
    message = Map.put(message(thread_id, id, text, at), "runId", run)
    {_, _, %{"s" => item}} = tool(thread_id, run, n)
    said = %{"id" => id, "type" => "assistant_message", "messageId" => id, "text" => text}
    [{"message", id, %{"s" => message}}, {"turn-item", id, %{"s" => Map.merge(item, said)}}]
  end

  defp note(_thread_id, _run, _n, _at), do: []

  # Opens the current thread's stream with a window of `items` that may start inside a turn:
  # the snapshot, as one frame, and the client that follows it.
  defp open_window(context, items) do
    id = World.thread_id(context, World.current(context))

    client =
      HalC2.Test.WsClient.send_json(TestMc.connect(context.mc), %{
        "t" => "sub",
        "id" => 1,
        "shape" => %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => id},
        "offset" => nil,
        "window" => %{"items" => items, "partial" => true}
      })

    {window, client} = whole(client, "snapshot", [])
    {_live, client} = TestMc.await(client, &(&1["id"] == 1 and &1["t"] == "live"), 5_000)
    {window, client}
  end

  # The pages before `part`, newest first, until nothing of the thread is left.
  defp earlier_pages(client, %{"floor" => nil}, pages), do: {pages, client}

  defp earlier_pages(client, _part, pages) do
    more = %{"t" => "more", "id" => 1, "items" => @window}
    {page, client} = client |> HalC2.Test.WsClient.send_json(more) |> whole("page", [])
    earlier_pages(client, page, pages ++ [page])
  end

  # A snapshot or a page, its parts put together.
  defp whole(client, type, rows) do
    {frame, client} = TestMc.await(client, &(&1["id"] == 1 and &1["t"] == type), 5_000)
    rows = rows ++ frame["rows"]
    if frame["done"], do: {%{frame | "rows" => rows}, client}, else: whole(client, type, rows)
  end

  defp message(thread_id, id, text, at) do
    %{
      "id" => id,
      "threadId" => thread_id,
      "role" => "assistant",
      "text" => text,
      "attachments" => [],
      "createdAt" => at,
      "updatedAt" => at
    }
  end

  defp sub(client, id, shape, offset),
    do:
      HalC2.Test.WsClient.send_json(client, %{
        "t" => "sub",
        "id" => id,
        "shape" => shape,
        "offset" => offset
      })

  # Subscribes a fresh socket to the current thread and reads its snapshot to `live`.
  defp follow(context) do
    id = World.thread_id(context, World.current(context))
    shape = %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => id}
    client = TestMc.connect(context.mc) |> sub(1, shape, nil)
    {rows, client} = snapshot(client, 1, [])
    {live, client} = TestMc.await(client, &(&1["id"] == 1 and &1["t"] == "live"), 5_000)

    messages = for ["message", _id, entity] <- rows, do: entity
    assert length(messages) == @history + 1
    reply = Enum.find(messages, &(&1["id"] == @reply))

    Map.merge(context, %{
      follower: client,
      sub_id: 1,
      shape: shape,
      offset: live["offset"],
      reply: reply,
      socket: socket_pid(id)
    })
  end

  defp snapshot(client, id, rows) do
    {frame, client} = TestMc.await(client, &(&1["id"] == id and &1["t"] == "snapshot"), 5_000)
    rows = rows ++ frame["rows"]
    if frame["done"], do: {rows, client}, else: snapshot(client, id, rows)
  end

  # The MC's socket process for the follower: the stream's one subscriber that is
  # not this test process.
  defp socket_pid(stream_id) do
    %{subscribers: subscribers} = :sys.get_state(HalC2.Streams.ensure(stream_id))
    assert [pid] = Map.keys(subscribers) -- [self()]
    pid
  end

  # Appends each delta to the reply as its own commit while the socket cannot run, so
  # every commit is waiting in its mailbox when it wakes. Returns the last seq.
  defp burst(context, deltas) do
    id = World.thread_id(context, World.current(context))
    :ok = :sys.suspend(context.socket)

    seq =
      try do
        Enum.reduce(deltas, nil, fn delta, _ ->
          {:ok, seq} =
            HalC2.Streams.commit(id, :thread, [{"message", @reply, %{"a" => %{"text" => delta}}}])

          seq
        end)
      after
        :sys.resume(context.socket)
      end

    seq
  end

  # The `events` frames for subscription `id` up to the one that reaches `seq`.
  defp frames_until(client, id, seq, timeout \\ 5_000, acc \\ []) do
    {frame, client} =
      TestMc.await(client, &(&1["id"] == id and &1["t"] in ~w(events snapshot resync)), timeout)

    acc = acc ++ [frame]

    if frame["t"] == "events" and frame["offset"] < seq,
      do: frames_until(client, id, seq, timeout, acc),
      else: {acc, client}
  end

  defp events(frames), do: Enum.flat_map(frames, &Map.get(&1, "events", []))

  defp apply_event(entity, [_seq, "message", @reply, patch, _at]),
    do: HalC2.Patch.apply(entity, patch)

  defp apply_event(entity, _event), do: entity
end
