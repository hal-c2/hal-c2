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
  # What the MC answers a client that opens the thread through its paged history; folding
  # the work is the client's.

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
    at = HalC2.Orchestration.Entities.now()

    tools =
      for n <- 1..count do
        item = %{
          "id" => "tool-#{n}",
          "threadId" => id,
          "runId" => "run-2",
          "type" => "command_execution",
          "status" => "completed",
          "ordinal" => 1_000_000 + n,
          "startedAt" => at,
          "completedAt" => at,
          "updatedAt" => at
        }

        {"turn-item", item["id"], %{"s" => item}}
      end

    {:ok, _} = HalC2.Streams.commit(id, :thread, tools)
    context
  end

  step "the user's last message is shown", context do
    assert [%{"text" => "fix the login"}] = opened(context, "message")

    assert ["turn-item:user:msg-last"] =
             for(%{"type" => "user_message", "id" => id} <- opened(context, "turn-item"), do: id)

    context
  end

  step "the turn's work is shown folded, with up to {int} of its items loaded",
       %{args: [most]} = context do
    work =
      for %{"type" => "command_execution", "id" => id} <- opened(context, "turn-item"), do: id

    assert length(work) in 1..most
    assert "tool-600" in work
    # The rest is there to load.
    assert is_binary(context.history["cursor"])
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

  defp opened(context, kind),
    do: for([^kind, _id, entity] <- context.history["rows"], do: entity)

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
