defmodule HalC2.Steps.Orchestration.Search do
  @moduledoc """
  Steps for `features/mc/orchestration/search.feature`: messages are committed to
  thread streams (which indexes the finished ones), and clients search over the
  socket (`orchestration.searchThreads`), or find in one thread
  (`orchestration.searchThread`). Threads are named by id (`"t1"`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.{Checkpoint, StreamState}
  alias HalC2.Projection.Timeline
  alias HalC2.Test.Mc.World

  # --- threads and messages ------------------------------------------------------------

  step "thread {string} has an assistant message {string}", %{args: [thread, text]} = context do
    context |> ensure_thread(thread) |> World.add_message(thread, "assistant", text)
  end

  step "thread {string} has a user message {string}", %{args: [thread, text]} = context do
    context |> ensure_thread(thread) |> World.add_message(thread, "user", text)
  end

  step "thread {string} has a user message:", %{args: [thread]} = context do
    context |> ensure_thread(thread) |> World.add_message(thread, "user", context.docstring)
  end

  step "thread {string} has a message {string}", %{args: [thread, text]} = context do
    context |> ensure_thread(thread) |> World.add_message(thread, "user", text)
  end

  step "thread {string} has a user message and an assistant message both containing {string}",
       %{args: [thread, word]} = context do
    context
    |> ensure_thread(thread)
    |> World.add_message(thread, "user", "please look at the #{word} layer")
    # The assistant answered later, so it is the newest match in the thread.
    |> World.add_message(thread, "assistant", "the #{word} layer is fixed")
  end

  step "an archived thread's message contains {string}", %{args: [word]} = context do
    context = context |> ensure_thread("t1") |> World.add_message("t1", "user", word)
    context = World.command(context, %{"type" => "thread.archive", "threadId" => "t1"})
    assert {:ok, _} = context.reply
    World.await_row("t1", & &1["archivedAt"])
    context
  end

  step "a deleted thread's message contains {string}", %{args: [word]} = context do
    context = context |> ensure_thread("t1") |> World.add_message("t1", "user", word)
    context = World.command(context, %{"type" => "thread.delete", "threadId" => "t1"})
    assert {:ok, _} = context.reply
    assert World.thread(context, "t1")["deletedAt"]
    context
  end

  step "an assistant message still streaming contains {string}", %{args: [word]} = context do
    context
    |> ensure_thread("t1")
    |> World.add_message("t1", "assistant", word, nil, %{"streaming" => true})
  end

  step "a tool call's output contains {string}", %{args: [word]} = context do
    context
    |> ensure_thread("t1")
    |> World.add_item("t1", "item-tool", "command", nil, %{"input" => "grep", "output" => word})
  end

  step "threads {string} and {string} both mention {string} and {string} was active more recently",
       %{args: [old, new, word, new]} = context do
    context =
      context
      |> ensure_thread(old)
      |> World.add_message(old, "user", "#{word} the api")
      |> ensure_thread(new)
      |> World.add_message(new, "user", "#{word} the web")

    assert epoch(World.row(context, new)) > epoch(World.row(context, old))
    context
  end

  step "thread {string} has a 2,000 character message with {string} in the middle",
       %{args: [thread, word]} = context do
    # Words split by runs of spaces and newlines, which the snippet collapses.
    half = "lorem  ipsum\n dolor " |> String.duplicate(60) |> String.slice(0, 997)
    text = half <> word <> String.reverse(half)
    assert String.length(text) == 2_000

    context
    |> ensure_thread(thread)
    |> World.add_message(thread, "assistant", text)
    |> Map.put(:word, word)
  end

  step "threads written by an MC that had no search index", context do
    context =
      context
      |> ensure_thread("t1")
      |> World.add_message("t1", "user", "migrate the ledger")
      |> ensure_thread("t2")
      |> World.add_message("t2", "assistant", "the ledger is migrated")

    # The index as an older MC left it: no rows and never backfilled.
    settle(context)
    {:ok, db} = Exqlite.Sqlite3.open(context.mc.store)
    :ok = Exqlite.Sqlite3.execute(db, "PRAGMA busy_timeout = 5000")
    :ok = Exqlite.Sqlite3.execute(db, "DELETE FROM messages")
    :ok = Exqlite.Sqlite3.execute(db, "UPDATE streams SET searched = NULL")
    :ok = Exqlite.Sqlite3.close(db)

    {reply, context} = search(context, %{"query" => "ledger"})
    assert {:ok, %{"matches" => []}} = reply
    context
  end

  # What hides it is what the user does: a rewind to the first of two turns, or taking a
  # message out of the queue. Another thread says the word too and hides nothing.
  step ~r/^a thread contains (?<hidden>a message from a turn after a checkpoint rollback|a queued message that was cancelled before running) containing "(?<word>[^"]+)"$/,
       %{args: [hidden, word]} = context do
    context =
      context
      |> ensure_thread("shown")
      |> World.add_message("shown", "user", "the #{word} everyone sees")
      |> hide(hidden, "find the #{word}")

    [message] =
      for message <- World.entities(context, "hidden", "message"),
          message["role"] == "user" and message["text"] =~ word,
          do: message

    run = StreamState.get(World.state(context, "hidden"), "run")[message["runId"]]
    assert run["status"] in ["rolled_back", "cancelled"]
    context
  end

  step "a message reads {string}", %{args: [text]} = context do
    context |> ensure_thread("t1") |> World.add_message("t1", "user", text)
  end

  # As the prompt's @ menu writes it: the file's name, leading to its path.
  step "a message mentions {string}", %{args: [path]} = context do
    context = context |> World.providers() |> World.named_thread("t1")
    turns(context, "t1", ["Look at [#{Path.basename(path)}](#{path}) please"])
    context
  end

  # Both ways a client searches: every thread's messages, and one thread's text.
  step "the user searches for {string}", %{args: [query]} = context do
    {{:ok, found}, context} = find(context, "t1", query)
    {reply, context} = search(context, %{"query" => query})
    Map.merge(context, %{reply: reply, in_thread: found, query: query})
  end

  step "the message matches with the underscores intact", context do
    assert %{"totalMatches" => 1, "match" => %{"occurrence" => 0}} = context.in_thread
    assert [%{"source" => "user", "snippet" => snippet}] = found(context, "t1")
    assert snippet =~ context.query

    # The underscores count: the name without them is not in the message.
    without = String.replace(context.query, "_", "")
    assert {{:ok, %{"totalMatches" => 0}}, context} = find(context, "t1", without)
    context
  end

  step "a message in {string} quotes {string} with the comment {string}",
       %{args: [thread, quoted, comment]} = context do
    query =
      URI.encode_query(
        [
          text: quoted,
          comment: comment,
          start: 6,
          end: 6 + String.length(quoted),
          prefix: "zebra ",
          suffix: " giraffe"
        ],
        :www_form
      )

    context
    |> ensure_thread(thread)
    |> World.add_message(
      thread,
      "user",
      "See [Assistant quote](hal-c2-citation://v1/env/source-thread/source-message?#{query})"
    )
    |> Map.put(:around_quote, ["zebra", "giraffe", "source-thread", "Assistant"])
  end

  # --- one thread to find in ------------------------------------------------------------

  step "thread {string} was forked from {string}, whose messages mention {string} twice",
       %{args: [fork, source, word]} = context do
    context = context |> World.providers() |> World.named_thread(source)
    turns(context, source, ["#{word} the api", "#{word} the web"])
    context = World.fork(context, source, 2, fork)
    assert {:ok, _} = context.reply
    context |> Map.put(:thread, fork) |> Map.put(:word, word)
  end

  step "{string} mentions {string} three times since the fork",
       %{args: [thread, word]} = context do
    turns(context, thread, for(place <- ~w(first second third), do: "#{word} the #{place}"))
    assert {{:ok, %{"totalMatches" => 5}}, context} = find(context, thread, word)
    context
  end

  # Two turns came with the fork and two of its own stay.
  step "{string} was rolled back past one of them", %{args: [thread]} = context do
    context = World.rollback(context, thread, 4, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    assert {{:ok, %{"totalMatches" => 4}}, context} = find(context, thread, context.word)
    context
  end

  step "a cancelled queued message in {string} mentions {string}",
       %{args: [thread, word]} = context do
    context |> World.running_turn(thread) |> cancel_queued(thread, "#{word} it all")
  end

  # Asked without waiting (Codex's async questions), so the answer goes to the running turn
  # as a message, which the question's card shows as its answer. The fake Codex takes it
  # without a reply, which would quote it.
  step "the user answered a question in {string} with {string}",
       %{args: [thread, answer]} = context do
    context = context |> World.open_gate("queue-steer") |> World.running_turn(thread)
    {_, runtime} = World.codex_runtime(context, thread)

    World.codex_notify(context, thread, "item/completed", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "item" => %{
        "type" => "agentMessage",
        "id" => "asked",
        "delivery" => "async",
        "text" => "",
        "questions" => [%{"title" => "When do we ship?", "options" => []}]
      }
    })

    World.await_value(context, thread, fn state ->
      Enum.find(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
    end)

    context = World.answer_questions(context, thread, answer)
    assert {:ok, _} = context.reply

    message =
      World.await_value(
        context,
        thread,
        &StreamState.fetch(&1, "message", "async-answer:#{context.request}")
      )

    assert message["text"] =~ answer
    context
  end

  step "a client found {string} 3 times in {string}", %{args: [word, thread]} = context do
    context = context |> World.providers() |> World.named_thread(thread)
    turns(context, thread, ["#{word} the api, then #{word} the web", "is the #{word} done"])
    assert {{:ok, %{"totalMatches" => 3}}, context} = find(context, thread, word)
    context
  end

  step "a turn in {string} adds a message mentioning {string}",
       %{args: [thread, word]} = context do
    turns(context, thread, ["#{word} it again"])
    context
  end

  step "a message in {string} says {string}", %{args: [thread, text]} = context do
    context = context |> World.providers() |> World.named_thread(thread)
    turns(context, thread, [text])
    context
  end

  step ~r/^(?:a|the) client finds "(?<query>[^"]+)" in "(?<thread>[^"]+)"(?: again)?$/,
       %{args: [query, thread]} = context do
    {reply, context} = find(context, thread, query)
    Map.put(context, :reply, reply)
  end

  # The reply is one the thread shows, beside the app: clients draw it as "(empty response)".
  step "a turn has an empty assistant text reply alongside an inline HTML render or MCP app",
       context do
    context = context |> World.providers() |> World.named_thread("rendered")
    prompt = "show the mcp app without a word"

    assert %{"status" => "completed", "id" => run} =
             World.finish_turn(context, "rendered", prompt)

    state = World.state(context, "rendered")

    shown =
      for item <- Timeline.visible_items(state, fn _ -> nil end), item["runId"] == run, do: item

    assert Enum.any?(shown, &match?(%{"mcpApp" => %{"attachmentId" => _}}, &1))
    assert [%{"messageId" => reply}] = Enum.filter(shown, &(&1["type"] == "assistant_message"))
    assert %{"text" => "", "streaming" => false} = StreamState.fetch(state, "message", reply)
    Map.merge(context, %{rendered_run: run, prompt: prompt})
  end

  step "the user searches the thread for {string}", %{args: [query]} = context do
    {reply, context} = find(context, context.thread, query)
    Map.put(context, :reply, reply)
  end

  step "that turn is not matched as {string}", %{args: [placeholder]} = context do
    assert {:ok, %{"totalMatches" => 0, "match" => nil}} = context.reply
    # Nor by the placeholder as it is drawn, in a turn a find does look in.
    assert {{:ok, %{"totalMatches" => 0}}, context} = find(context, context.thread, placeholder)
    assert {{:ok, %{"match" => match}}, context} = find(context, context.thread, context.prompt)
    assert match["runId"] == context.rendered_run
    context
  end

  # --- searching -----------------------------------------------------------------------

  step "the user searches messages or an agent calls hal_c2_thread_search for {string}",
       %{args: [word]} = context do
    {reply, context} = search(context, %{"query" => word})
    agent = World.mcp_tool(context, "shown", "hal_c2_thread_search", %{"query" => word})
    Map.merge(context, %{reply: reply, agent_reply: agent})
  end

  # The MC has no full-text index: every search scans the messages.
  step "the user searches messages for {string} without a full-text index",
       %{args: [query]} = context do
    {reply, context} = search(context, %{"query" => query})
    Map.put(context, :reply, reply)
  end

  step "the user searches threads for {string}", %{args: [query]} = context do
    {reply, context} = search(context, %{"query" => query})
    Map.put(context, :reply, reply)
  end

  step "a client searches for {string}", %{args: [query]} = context do
    {reply, context} = search(context, %{"query" => query})
    Map.put(context, :reply, reply)
  end

  step "a client searches for a query of {int} characters", %{args: [length]} = context do
    {reply, context} = search(context, %{"query" => String.duplicate("q", length)})
    Map.put(context, :reply, reply)
  end

  step "a client searches for a query of only accent marks", context do
    {reply, context} = search(context, %{"query" => "\u0301 \u0301"})
    Map.put(context, :reply, reply)
  end

  step "a client searches for {string} with limit {int}", %{args: [query, limit]} = context do
    {reply, context} = search(context, %{"query" => query, "limit" => limit})
    Map.put(context, :reply, reply)
  end

  # --- outcomes ------------------------------------------------------------------------

  step "{string} is found with an assistant match", %{args: [thread]} = context do
    assert [%{"source" => "assistant"}] = found(context, thread)
    context
  end

  step "{string} is found", %{args: [thread]} = context do
    assert [_] = found(context, thread)
    context
  end

  step "{string} is found once, with its user message as the match",
       %{args: [thread]} = context do
    assert [%{"source" => "user", "snippet" => snippet}] = found(context, thread)
    assert snippet =~ "please look"
    context
  end

  step "that hidden message is not returned in the search results", context do
    for reply <- [context.reply, context.agent_reply] do
      assert {:ok, %{"matches" => [%{"threadId" => "shown", "snippet" => snippet}]}} = reply
      assert snippet =~ "everyone sees"
    end

    context
  end

  step "the results include {string} with its original punctuation", %{args: [text]} = context do
    assert text in Enum.map(matches(context), & &1["snippet"])
    context
  end

  step "the MC answers with {string}", %{args: [thread]} = context do
    assert [%{"snippet" => snippet}] = found(context, thread)
    for hidden <- context.around_quote, do: refute(snippet =~ hidden)
    context
  end

  step "searching for {string} finds it too", %{args: [query]} = context do
    {reply, context} = search(context, %{"query" => query})
    assert {:ok, %{"matches" => [%{"threadId" => thread}]}} = reply
    assert thread == context.thread
    context
  end

  step "a word from the text around the quote, which the message never showed, does not find it",
       context do
    for word <- context.around_quote do
      assert {{:ok, %{"matches" => []}}, _} = search(context, %{"query" => word})
    end

    context
  end

  step ~r/^the MC answers with (?<count>\d+) match(?:es)?$/, %{args: [count]} = context do
    assert {:ok, %{"totalMatches" => total}} = context.reply
    assert total == String.to_integer(count)
    context
  end

  step "the answer names the selected match without any message text", context do
    assert {:ok, answer} = context.reply

    first =
      Enum.find(World.entities(context, context.thread, "message"), &(&1["text"] =~ context.word))

    assert %{"entryId" => first["id"], "runId" => first["runId"], "occurrence" => 0} ==
             answer["match"]

    assert answer["activeIndex"] == 0

    assert answer |> Map.keys() |> Enum.sort() ==
             ~w(activeIndex match snapshotSequence totalMatches)

    refute JSON.encode!(answer) =~ context.word
    context
  end

  step "the match is the question card", context do
    assert {:ok, %{"totalMatches" => 1, "match" => match}} = context.reply

    [card] =
      for item <- World.entities(context, context.thread, "turn-item"),
          item["type"] == "user_input_request",
          do: item

    assert match == %{"entryId" => card["id"], "runId" => card["runId"], "occurrence" => 0}
    context
  end

  step "nothing is found", context do
    assert matches(context) == []
    context
  end

  step "only {string} is found", %{args: [thread]} = context do
    assert Enum.map(matches(context), & &1["threadId"]) == [thread]
    context
  end

  step "{string} comes before {string}", %{args: [first, second]} = context do
    # A search's matches, or another listing of names (`context.listing`,
    # as the linked-threads steps leave it).
    ids =
      case context.reply do
        {:ok, %{"matches" => _}} -> Enum.map(matches(context), & &1["threadId"])
        _ -> context.listing
      end

    assert Enum.find_index(ids, &(&1 == first)) < Enum.find_index(ids, &(&1 == second))
    context
  end

  step "{int} matches are returned", %{args: [count]} = context do
    assert length(matches(context)) == count
    context
  end

  step "asking with limit {int} returns {int}", %{args: [limit, count]} = context do
    {reply, context} = search(context, %{"query" => "deploy", "limit" => limit})
    assert {:ok, %{"matches" => matches}} = reply
    assert length(matches) == count
    context
  end

  step "the snippet is at most {int} characters with whitespace collapsed",
       %{args: [max]} = context do
    assert [%{"snippet" => snippet}] = matches(context)
    assert String.length(snippet) <= max
    refute snippet =~ ~r/\s\s|\n/
    context
  end

  step "it starts shortly before {string} and is marked with ellipses on both cut ends",
       %{args: [word]} = context do
    assert [%{"snippet" => snippet}] = matches(context)
    assert String.starts_with?(snippet, "…") and String.ends_with?(snippet, "…")
    {at, _} = :binary.match(snippet, word)
    offset = snippet |> binary_part(0, at) |> String.length()
    assert offset in 1..100, "#{word} starts #{offset} characters into #{inspect(snippet)}"
    context
  end

  step "the snippet reads {string}", %{args: [text]} = context do
    assert [%{"snippet" => ^text}] = matches(context)
    context
  end

  step "the snippet reads:", context do
    text = context.docstring
    assert [%{"snippet" => ^text}] = matches(context)
    context
  end

  step "their finished messages can be searched", context do
    {reply, context} = search(context, %{"query" => "ledger"})
    assert {:ok, %{"matches" => matches}} = reply
    assert matches |> Enum.map(& &1["threadId"]) |> Enum.sort() == ["t1", "t2"]
    context
  end

  step "the request is rejected as invalid", context do
    assert {:error, error, _} = context.reply, "expected a refusal, got #{inspect(context.reply)}"
    assert error =~ "Invalid"
    context
  end

  # --- helpers -------------------------------------------------------------------------

  defp ensure_thread(context, thread) do
    if (context[:threads] || %{})[thread],
      do: context,
      else: World.named_thread(context, thread)
  end

  defp hide(context, "a message from a turn after" <> _, text) do
    context = context |> World.providers() |> World.named_thread("hidden")

    for said <- ["hello", text],
        do: assert(%{"status" => "completed"} = World.finish_turn(context, "hidden", said))

    assert_found(context, "hidden", text)
    scope = Checkpoint.scope_id(World.thread_id(context, "hidden"))

    {reply, context} =
      World.dispatch(context, %{
        "type" => "checkpoint.rollback",
        "threadId" => World.thread_id(context, "hidden"),
        "scopeId" => scope,
        "checkpointId" => Checkpoint.checkpoint_id(scope, 1),
        "restoreFiles" => false
      })

    assert {:ok, _} = reply
    context
  end

  defp hide(context, "a queued message that was cancelled" <> _, text) do
    context |> World.running_turn("hidden") |> cancel_queued("hidden", text)
  end

  # Queues `text` behind the thread's running turn and takes it out again.
  defp cancel_queued(context, thread, text) do
    context = World.queue_message(context, thread, text)
    assert_found(context, thread, text)

    context =
      World.command(context, %{
        "type" => "queued-run.cancel",
        "threadId" => World.thread_id(context, thread),
        "runId" => List.last(context.queued)
      })

    assert {:ok, _} = context.reply
    context
  end

  defp turns(context, thread, texts) do
    for text <- texts,
        do: assert(%{"status" => "completed"} = World.finish_turn(context, thread, text))
  end

  defp find(context, thread, query) do
    input = %{"threadId" => World.thread_id(context, thread), "query" => query}
    World.call(context, "orchestration.searchThread", input)
  end

  # Before it was hidden search found it, so what is asked later is what hiding does.
  defp assert_found(context, thread, text) do
    assert {{:ok, %{"matches" => matches}}, _} = search(context, %{"query" => text})
    assert World.thread_id(context, thread) in Enum.map(matches, & &1["threadId"])
  end

  # Searches once every committed message is indexed and every sidebar row is written.
  defp search(context, input) do
    settle(context)
    World.call(context, "orchestration.searchThreads", input)
  end

  defp settle(context) do
    for {_, id} <- context[:threads] || %{}, do: :ok = HalC2.Streams.flush_shell(id)
    :sys.get_state(HalC2.Shell)
    :sys.get_state(HalC2.Store)
  end

  defp matches(context) do
    assert {:ok, %{"matches" => matches}} = context.reply
    matches
  end

  defp found(context, thread), do: Enum.filter(matches(context), &(&1["threadId"] == thread))

  defp epoch(row), do: HalC2.Projection.JS.epoch_ms(row["updatedAt"])
end
