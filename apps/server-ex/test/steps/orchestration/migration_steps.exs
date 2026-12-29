defmodule HalC2.Steps.Orchestration.Migration do
  @moduledoc """
  Steps for `features/mc/orchestration/migration.feature`. The snapshot is a
  database from an earlier install holding `orchestration_events` (`World.node_log/2`), built
  from `context.snapshot` (oldest first) when the operator imports it. The operator
  runs `mix hal_c2.import` (`Mix.Tasks.HalC2.Import`) while the MC is stopped, and the
  MC starts on the result.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias Exqlite.Sqlite3
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # 2026-09-01T00:00:00Z; each snapshot event is a second after the one before.
  @start 1_788_220_800_000

  # A version 1 thread's linked pull request.
  @v1_pull_request %{
    "projectId" => "p-v1",
    "repository" => "acme/shop",
    "url" => "https://github.com/acme/shop/pull/7",
    "number" => 7
  }

  step "a snapshot of a Node server's database with V2 orchestration history", context do
    context
    |> Map.put(:snapshot, [])
    |> event("project", "p1", "project.created", %{
      "projectId" => "p1",
      "title" => "Demo",
      "workspaceRoot" => "/work/demo",
      "scripts" => []
    })
    |> event("thread", "t1", "thread.created", thread())
    |> event("thread", "t1", "message.updated", %{
      "id" => "m0",
      "threadId" => "t1",
      "role" => "user",
      "text" => "Hello"
    })
  end

  # --- importing ---------------------------------------------------------------------

  step "the operator imports the snapshot into an MC", context do
    import_snapshot(context)
  end

  defp import_snapshot(context) do
    source = snapshot(context)
    dir = Path.dirname(source)
    before = {File.read!(source), File.ls!(dir)}

    # Nothing may write the source: neither the file nor a journal beside it.
    File.chmod!(source, 0o444)
    File.chmod!(dir, 0o555)
    ExUnit.Callbacks.on_exit(fn -> File.chmod(dir, 0o755) end)

    mc = Mc.restart(context.mc, fn -> send(self(), {:imported, import!(source)}) end)
    File.chmod!(dir, 0o755)
    assert_received {:imported, output}

    %{context | mc: mc, clients: %{}}
    |> Map.merge(%{output: output, source: source, before: before})
  end

  step "every project and thread stream of the snapshot exists on the MC", context do
    expected = for {aggregate, id, _, _, _} <- context.snapshot, uniq: true, do: {aggregate, id}

    streams =
      for %{id: id, kind: kind} <- HalC2.Store.list_streams(HalC2.Store.path()), do: {kind, id}

    assert Enum.sort(streams) == Enum.sort(expected)
    for {kind, id} <- expected, do: assert({^kind, _} = HalC2.Shell.row(node(), id))
    context
  end

  step "the operator is told how many streams, events and bytes went in and were kept",
       context do
    streams = context.snapshot |> Enum.uniq_by(&elem(&1, 1)) |> length()

    assert [_, ^streams] =
             Regex.run(~r/^Imported (\d+) streams in \d+ ms into /, context.output)
             |> then(fn [all, n] -> [all, String.to_integer(n)] end)

    assert [_, from, to] = Regex.run(~r/events:\s+(\d+) -> (\d+)/, context.output)
    assert String.to_integer(from) == length(context.snapshot)
    assert String.to_integer(to) == store_count("SELECT COUNT(*) FROM events")
    assert context.output =~ ~r/payload: \d+\.\d MB -> \d+\.\d MB/
    context
  end

  step "the snapshot is opened read-only and is unchanged afterwards", context do
    dir = Path.dirname(context.source)
    assert {File.read!(context.source), File.ls!(dir)} == context.before
    context
  end

  # --- streamed text and re-emits ----------------------------------------------------

  step "the snapshot stored a streamed reply as {int} full copies of the growing message",
       %{args: [copies]} = context do
    Enum.reduce(1..copies, context, fn n, context ->
      event(context, "thread", "t1", "message.updated", reply(n, n < copies))
    end)
    |> Map.put(:copies, copies)
  end

  step "the MC keeps only what changed between the copies", context do
    [first | rest] = for event <- events("t1"), event.entity == "m1", do: event.patch
    assert length(rest) == context.copies - 1
    assert first["s"]["text"] == "word1"

    for {patch, n} <- Enum.with_index(rest, 2) do
      assert patch["a"] == %{"text" => " word#{n}"}
      refute Map.has_key?(patch["s"] || %{}, "text")
    end

    context
  end

  step "the imported message reads the same as in the Node server", context do
    assert entity("t1", "message", "m1") == reply(context.copies, false)
    context
  end

  step "the snapshot records the same thread state twice in a row", context do
    renamed = Map.put(thread(), "title", "Renamed")

    context
    |> event("thread", "t1", "thread.meta-updated", renamed)
    |> event("thread", "t1", "thread.meta-updated", renamed)
  end

  step "only one change is kept for it", context do
    patches = for event <- events("t1"), event.entity == "t1", do: event.patch
    assert [%{"s" => %{"title" => "First"}}, %{"s" => %{"title" => "Renamed"}}] = patches
    context
  end

  # --- provider sessions and threads -------------------------------------------------

  step "the snapshot attaches a provider session to {string}, updates it, detaches it, then updates it again",
       %{args: [thread]} = context do
    session = %{"id" => "ps-1", "status" => "ready"}

    context
    |> event("thread", thread, "provider-session.attached", session)
    |> event("thread", thread, "provider-session.updated", %{session | "status" => "running"})
    |> event("thread", thread, "provider-session.detached", %{
      "providerSessionId" => "ps-1",
      "detachedAt" => iso(@start)
    })
    |> event("thread", thread, "provider-session.updated", %{session | "status" => "stopped"})
  end

  step "the update after detaching does not change {string}", %{args: [thread]} = context do
    sessions = for event <- events(thread), event.kind == "provider-session", do: event.patch

    assert [%{"s" => %{"status" => "ready"}}, %{"s" => %{"status" => "running"}}, %{"d" => true}] =
             sessions

    assert HalC2.StreamState.get(state(thread), "provider-session") == %{}
    context
  end

  step "the snapshot updates provider thread {string} of {string} after {string}",
       %{args: [later, thread, earlier]} = context do
    context
    |> event("thread", thread, "provider-thread.updated", provider_thread(earlier, thread))
    |> event("thread", thread, "provider-thread.updated", provider_thread(later, thread))
  end

  step "{string} has {string} as its active provider thread",
       %{args: [thread, active]} = context do
    assert entity(thread, "thread", thread)["activeProviderThreadId"] == active
    context
  end

  step "the snapshot records a queued placeholder provider thread for {string}",
       %{args: [thread]} = context do
    # Queued for a future run: not loaded, with no run, native thread or session yet.
    placeholder = %{"id" => "queued", "appThreadId" => thread, "status" => "not_loaded"}

    context
    |> event("thread", thread, "provider-thread.updated", provider_thread("p1", thread))
    |> event("thread", thread, "provider-thread.updated", placeholder)
  end

  step "{string} keeps its previous active provider thread", %{args: [thread]} = context do
    assert entity(thread, "provider-thread", "queued")
    assert entity(thread, "thread", thread)["activeProviderThreadId"] == "p1"
    context
  end

  # --- activity ----------------------------------------------------------------------

  step "the snapshot records a visit to {string} after its last activity",
       %{args: [thread]} = context do
    context =
      event(context, "thread", thread, "message.updated", %{
        "id" => "m2",
        "threadId" => thread,
        "role" => "user",
        "text" => "Still there?"
      })

    {_, _, _, _, last} = List.last(context.snapshot)

    context
    |> event("thread", thread, "thread.visited", Map.put(thread(), "lastVisitedAt", iso(last)))
    |> event("thread", thread, "thread.marked-unread", thread())
    |> Map.put(:last_activity, last)
  end

  step "the activity time of {string} is its last real activity", %{args: [thread]} = context do
    assert {"thread", row} = HalC2.Shell.row(node(), thread)
    {:ok, at, 0} = DateTime.from_iso8601(row["updatedAt"])
    assert DateTime.to_unix(at, :millisecond) == context.last_activity
    context
  end

  # --- many threads ------------------------------------------------------------------

  step "the snapshot holds thousands of threads", context do
    ids = for n <- 1..2_000, do: "t-" <> String.pad_leading("#{n}", 4, "0")

    # First active in reverse order of their ids, and their events interleaved.
    context =
      Enum.reduce(Enum.reverse(ids), context, fn id, context ->
        event(context, "thread", id, "thread.created", thread(id))
      end)

    Enum.reduce(ids, context, fn id, context ->
      event(context, "thread", id, "thread.meta-updated", Map.put(thread(id), "title", id))
    end)
  end

  step "the MC imports them in order of first activity, holding one thread in memory at a time",
       context do
    first_active = for {_, id, _, _, _} <- context.snapshot, uniq: true, do: id

    blocks =
      store_rows("""
      SELECT s.id, MIN(e.seq), MAX(e.seq), COUNT(*) FROM events e
      JOIN streams s ON s.key = e.stream GROUP BY s.key ORDER BY MIN(e.seq)
      """)

    assert Enum.map(blocks, &hd/1) == first_active

    # A stream's events are all written before the next stream's first one: the
    # import finishes a thread, and lets it go, before it reads the next.
    for [id, min, max, count] <- blocks, do: assert(max - min + 1 == count, "#{id} was split")
    context
  end

  # --- when imports happen -----------------------------------------------------------

  step "an MC starts next to a Node server's database", context do
    source = Path.join([context.mc.home, "userdata", "state.sqlite"])
    File.mkdir_p!(Path.dirname(source))
    World.node_log(source, context.snapshot)
    %{context | mc: Mc.restart(context.mc), clients: %{}} |> Map.put(:source, source)
  end

  step "nothing is imported until the operator runs the import", context do
    assert HalC2.Store.list_streams(HalC2.Store.path()) == []

    mc = Mc.restart(context.mc, fn -> import!(context.source) end)
    assert Enum.map(HalC2.Store.list_streams(HalC2.Store.path()), & &1.id) == ["p1", "t1"]
    %{context | mc: mc, clients: %{}}
  end

  # --- version 1 threads -------------------------------------------------------------
  # A thread an earlier install never moved to v2 has only version 1 events in the log;
  # the import folds them (`HalC2.Import.V1Thread`) into a thread whose messages sit
  # outside any run.

  step "the snapshot holds a message the user typed in thread {string}",
       %{args: [id]} = context do
    event(context, "thread", id, "message.updated", %{
      "id" => "typed",
      "threadId" => id,
      "role" => "user",
      "text" => "Typed",
      "createdAt" => iso(@start)
    })
  end

  # As in a damaged file: an event that can be read but not understood does not stop the
  # import (below).
  step "the snapshot's thread {string} cannot be read", %{args: [id]} = context do
    context
    |> event("thread", id, "thread.created", thread(id))
    |> Map.put(:unreadable_stream, id)
  end

  step "the operator's import of the snapshot fails partway", context do
    source = snapshot(context)
    id = context.unreadable_stream
    World.break_log(source, id)

    mc =
      Mc.restart(context.mc, fn ->
        error = assert_raise RuntimeError, fn -> import!(source) end
        assert error.message == "#{id} could not be read from its start: malformed JSON"
      end)

    %{context | mc: mc, clients: %{}}
  end

  # A payload cut short in the middle of thread t1, between two it reads, and a thread
  # t2 after it.
  step "one thread payload contains invalid JSON", context do
    garbled = length(context.snapshot) + 1
    message = &%{"id" => &1, "threadId" => "t1", "role" => &2, "text" => &3}

    context
    |> event("thread", "t1", "message.updated", message.("m1", "user", "Lost"))
    |> event("thread", "t1", "message.updated", message.("m2", "assistant", "After"))
    |> event("thread", "t2", "thread.created", thread("t2"))
    |> damage(
      ~s(UPDATE orchestration_events SET payload_json = '{"id": "m1", ' WHERE sequence = ?1),
      [
        garbled
      ]
    )
    |> Map.put(:garbled, garbled)
  end

  step "the MC upgrades thread records", context do
    import_snapshot(context)
  end

  step "the unreadable payload stays untouched and valid records are upgraded", context do
    dir = Path.dirname(context.source)
    assert {File.read!(context.source), File.ls!(dir)} == context.before

    assert %{"text" => "Hello"} = entity("t1", "message", "m0")
    assert %{"text" => "After"} = entity("t1", "message", "m2")
    assert entity("t1", "message", "m1") == nil
    assert {"thread", _} = HalC2.Shell.row(node(), "t2")

    assert context.output =~
             "Left out t1, event #{context.garbled} (message.updated): its payload is not JSON ("

    context
  end

  step "the time of a message of thread {string} cannot be read", %{args: [id]} = context do
    sequence = length(context.snapshot) + 1

    context
    |> event("thread", id, "message.updated", %{
      "id" => "m1",
      "threadId" => id,
      "role" => "user",
      "text" => "Undated"
    })
    |> damage("UPDATE orchestration_events SET occurred_at = 'my-secret' WHERE sequence = ?1", [
      sequence
    ])
    |> Map.put(:undated, sequence)
  end

  step "that message is in thread {string}, and the operator is told which record it was",
       %{args: [id]} = context do
    assert %{"text" => "Undated"} = entity(id, "message", "m1")

    assert context.output =~
             "Kept with another time #{id}, event #{context.undated} (message.updated): its time cannot be read"

    refute context.output =~ "Left out"
    refute context.output =~ "my-secret"
    context
  end

  step "the MC counts {int} turn(s) for the imported thread {string}",
       %{args: [count, id]} = context do
    HalC2.Store.put_meta("test.flush", "1")

    assert [{^id, _day, ^count}] =
             HalC2.Store.path()
             |> HalC2.Store.typed_messages_since("2000-01-01")
             |> Enum.filter(&(elem(&1, 0) == id))

    context
  end

  step "the snapshot holds a thread logged by the version 1 orchestrator", context do
    image = %{"type" => "image", "id" => "img-1", "name" => "cart.png", "mimeType" => "image/png"}

    context
    |> v1_thread([{"user", "Fix the cart", [image]}, {"assistant", "Fixed the cart total", []}])
    |> event("thread", "v1-thread", "thread.meta-updated", %{
      "threadId" => "v1-thread",
      "linkedPullRequest" => %{
        "projectId" => "p-v1",
        "repository" => "acme/shop",
        "url" => "https://github.com/acme/shop/pull/7",
        "number" => 7
      },
      "updatedAt" => iso(@start + 60_000)
    })
  end

  step "the thread is migrated with its transcript, pull request link and attachments",
       context do
    thread = entity("v1-thread", "thread", "v1-thread")
    assert %{"title" => "Legacy work", "historyOrigin" => "v1_import"} = thread
    assert [%{"number" => 7}] = HalC2.Projection.PullRequests.of(thread)

    messages =
      state("v1-thread")
      |> HalC2.StreamState.list("message")
      |> Enum.sort_by(& &1["createdAt"])
      |> Enum.map(&{&1["role"], &1["text"], Enum.map(&1["attachments"], fn a -> a["name"] end)})

    assert messages == [
             {"user", "Fix the cart", ["cart.png"]},
             {"assistant", "Fixed the cart total", []}
           ]

    context
  end

  step "a thread was migrated from the version 1 orchestrator", context do
    context
    |> v1_thread([
      {"user", "Fix the cart", []},
      {"assistant", "Fixed the cart total", []},
      {"user", "Now the discount", []},
      {"assistant", "The discount applies after tax", []}
    ])
    |> import_snapshot()
    |> World.agents()
  end

  step "a migrated version 1 thread whose newest messages already fill most of 32,000 characters",
       context do
    context
    |> v1_thread([
      {"user", "the oldest question", []},
      {"user", Enum.map_join(1..4_000, " ", &"word#{&1}"), []},
      {"assistant", "reply " <> String.duplicate("n", 20_000), []}
    ])
    |> import_snapshot()
    |> World.agents()
  end

  step "the user sends its first message after the migration", context do
    {{:ok, _}, context} = World.send_message(context, "Legacy work", "carry on")
    World.await_runs(context, "Legacy work", ["completed"])
    context
  end

  step "the provider receives the imported conversation as context, keeping the newest messages that fit in 32,000 characters",
       context do
    summary = imported_history(context)
    assert String.length(summary) <= 32_000

    assert summary ==
             Enum.join(
               [
                 "Imported conversation history from the previous HAL-C2 orchestrator. Use it as context; do not repeat it unless the user asks.",
                 "User:\nFix the cart",
                 "Assistant:\nFixed the cart total",
                 "User:\nNow the discount",
                 "Assistant:\nThe discount applies after tax"
               ],
               "\n\n"
             )

    context
  end

  # The fake Codex refuses the turn (`fake_codex.py`), so the agent never answers it.
  # The MC restarts after it: whether a run completed is read from the thread's log.
  step "its first run after the migration failed before the agent answered", context do
    {{:ok, _}, context} = World.send_message(context, "Legacy work", "refuse to start")
    World.await_runs(context, "Legacy work", ["failed"])
    mc = Mc.restart(context.mc)
    %{context | mc: mc, clients: %{}} |> Map.put(:migrated, true)
  end

  # "the user sends another message" (claude_steps.exs owns the line).
  def send_another(context) do
    {{:ok, _}, context} = World.send_message(context, "Legacy work", "carry on")
    World.await_runs(context, "Legacy work", ["failed", "completed"])
    context
  end

  step "the provider receives the imported conversation as context again", context do
    assert [first, second] = imported_histories(context)
    assert first =~ "User:\nFix the cart"
    assert second == first
    context
  end

  step "once a run has completed, later messages no longer carry it", context do
    {{:ok, _}, context} = World.send_message(context, "Legacy work", "and then")
    World.await_runs(context, "Legacy work", ["failed", "completed", "completed"])
    assert [_, _, nil] = imported_histories(context)
    context
  end

  # The MC restarts after it, so the switch is planned from the thread's log.
  step "a run on {string} has completed since the migration", %{args: ["codex"]} = context do
    context = World.log_claude_prompts(context)
    {{:ok, _}, context} = World.send_message(context, "Legacy work", "repeat rounding is next")
    World.await_runs(context, "Legacy work", ["completed"])
    assert World.latest_run(context, "Legacy work")["providerInstanceId"] == "codex"
    assert [history] = imported_histories(context)
    assert history =~ "User:\nFix the cart"
    mc = Mc.restart(context.mc)
    %{context | mc: mc, clients: %{}} |> Map.put(:migrated, true)
  end

  step "the user switches the migrated thread to {string} and sends a message",
       %{args: ["claudeAgent"]} = context do
    context = switch_legacy(context, "claudeAgent", "claude-haiku")
    {{:ok, _}, context} = World.send_message(context, "Legacy work", "repeat rounding is done")
    World.await_runs(context, "Legacy work", ["completed", "completed"])
    assert World.latest_run(context, "Legacy work")["providerInstanceId"] == "claudeAgent"
    context
  end

  step "{string} receives the imported conversation once, ahead of what was said since",
       %{args: ["claudeAgent"]} = context do
    assert [prompt] = World.claude_prompts(context)

    said = [
      "User:\nFix the cart",
      "Assistant:\nFixed the cart total",
      "User:\nNow the discount",
      "Assistant:\nThe discount applies after tax",
      "User: repeat rounding is next",
      "repeat rounding is done"
    ]

    assert for(text <- said, do: length(String.split(prompt, text)) - 1) == [1, 1, 1, 1, 1, 1]
    places = for text <- said, do: prompt |> :binary.match(text) |> elem(0)
    assert places == Enum.sort(places)
    context
  end

  step "switching back to {string} hands over only what {string} missed",
       %{args: ["codex", "codex"]} = context do
    context = switch_legacy(context, "codex", "gpt-5.4")
    {{:ok, _}, context} = World.send_message(context, "Legacy work", "repeat all done")
    World.await_runs(context, "Legacy work", ["completed", "completed", "completed"])

    assert [_, prompt] = World.provider_prompts(context, "codex")
    assert prompt =~ "User: repeat rounding is done"
    refute prompt =~ "rounding is next"
    refute prompt =~ "Fix the cart"
    refute prompt =~ "<imported_history>"
    context
  end

  # `imported_history/1` takes one turn only, so the "/compact" was never sent as one.
  step "the user's next message carries the imported conversation", context do
    {{:ok, _}, context} = World.send_message(context, "Legacy work", "carry on")
    World.await_runs(context, "Legacy work", ["failed", "completed"])

    assert [_header | said] = context |> imported_history() |> String.split("\n\n")

    assert said == [
             "User:\nFix the cart",
             "Assistant:\nFixed the cart total",
             "User:\nNow the discount",
             "Assistant:\nThe discount applies after tax"
           ]

    context
  end

  step "the newest message that no longer fits whole keeps its end, cut at a word, and is marked as cut",
       context do
    summary = imported_history(context)
    assert String.length(summary) <= 32_000

    assert [_header, "User:\n... " <> kept, "Assistant:\nreply " <> _] =
             String.split(summary, "\n\n")

    assert kept =~ ~r/^word\d+ .* word4000$/s
    context |> Map.put(:summary, summary)
  end

  step "messages older than that are left out", context do
    refute context.summary =~ "the oldest question"
    context
  end

  # `features/threads/migration-and-handoffs.feature`: the same migration as the user
  # meets it.
  step "{string} was migrated", %{args: ["Legacy work"]} = context do
    context
    |> Map.put_new(:snapshot, [])
    |> v1_thread([
      {"user", "Fix the cart", []},
      {"assistant", "Fixed the cart total", []}
    ])
    |> import_snapshot()
    |> World.agents()
  end

  step "a new agent session starts", context do
    assert [_] = World.codex_requests(context, "thread/start")
    assert World.codex_requests(context, "thread/resume") == []
    context
  end

  step "the agent receives a trimmed account of the earlier conversation", context do
    summary = imported_history(context)
    assert String.length(summary) <= 32_000
    assert summary =~ "User:\nFix the cart\n\nAssistant:\nFixed the cart total"
    context
  end

  # --- version 1 details ---------------------------------------------------------------
  # A version 1 thread "Legacy work" (`v1-thread`) in a database of its own, migrated by
  # "the thread is migrated" (`HalC2.Steps.Threads`), which reads `context.v2_log`.

  step "a version 1 thread was deleted before the migration", context do
    legacy_db(context, [
      v1("thread.deleted", %{"deletedAt" => iso(@start + 60_000)})
    ])
  end

  step "it is recorded as deleted and is not listed", context do
    assert World.thread(context, "Legacy work")["deletedAt"] == iso(@start + 60_000)
    # Clients list only the rows without `deletedAt`.
    assert {"thread", %{"deletedAt" => deleted}} = HalC2.Shell.row(node(), "v1-thread")
    assert deleted != nil
    context
  end

  step "a version 1 thread has a linked pull request that is also in its list of pull requests",
       context do
    link = %{
      "host" => "github.com",
      "repository" => "acme/shop",
      "number" => 7,
      "url" => "https://github.com/acme/shop/pull/7",
      "source" => "agent",
      "linkedAt" => iso(@start),
      "snapshot" => nil,
      "stack" => nil
    }

    legacy_db(context, [
      v1("thread.pull-request-linked", %{"link" => link}),
      v1("thread.meta-updated", %{"linkedPullRequest" => @v1_pull_request})
    ])
  end

  step "the pull request appears once in the thread's pull requests", context do
    thread = World.thread(context, "Legacy work")
    assert [%{"number" => 7}] = HalC2.Projection.PullRequests.of(thread)
    context
  end

  step ~r/^a version 1 thread has (?<detail>a blank title|no model selection or one that is damaged|a permission mode the MC does not know|an interaction mode other than plan|a blank branch or worktree|a damaged pull request link|damaged attachments on a message|a reply that was still streaming|system or tool messages)$/,
       %{args: [detail]} = context do
    context |> legacy_db(unusable(detail)) |> Map.put(:v1_detail, detail)
  end

  step ~r/^it has (?<default>the title "Untitled thread"|Codex with its default model|full access|the default interaction mode|no branch or worktree|no linked pull request|that message without attachments|that reply marked interrupted|only its user and assistant messages)$/,
       %{args: [default]} = context do
    thread = World.thread(context, "Legacy work")
    state = state("v1-thread")
    messages = state |> HalC2.StreamState.list("message") |> Enum.sort_by(& &1["createdAt"])
    items = HalC2.StreamState.list(state, "turn-item")
    defaults(default, thread, messages, items)
    context
  end

  step "a version 1 message carries one context that can be read and one that cannot",
       context do
    readable = %{
      "version" => 1,
      "contextId" => "ctx-1",
      "label" => "cart.ts",
      "kind" => "mention",
      "path" => "src/cart.ts"
    }

    context = Map.put(context, :readable_context, readable)
    context = Map.put(context, :next_thread, "v1-next")

    legacy_db(context, [
      v1(
        "thread.message-sent",
        message("v1-m9", "user", "With context", %{
          "context" => %{"version" => 1, "records" => [readable, %{"kind" => 7}]}
        })
      ),
      {"thread", "v1-next", "thread.created", v1_created("v1-next", "Next work"), 1},
      {"thread", "v1-next", "thread.message-sent",
       Map.put(message("v1-n1", "user", "Next one", %{}), "threadId", "v1-next"), 1}
    ])
  end

  step "the message keeps its text and the readable context", context do
    message = entity("v1-thread", "message", "v1-m9")
    assert message["text"] == "With context"
    assert message["context"] == %{"version" => 1, "records" => [context.readable_context]}
    context
  end

  step "the migration goes on to the next thread", context do
    assert %{"text" => "Next one"} = entity(context.next_thread, "message", "v1-n1")
    context
  end

  step "a version 1 thread was migrated before pins, snoozes and pull request lists were carried over",
       context do
    at = iso(@start + 30_000)

    # What the earlier install's first migration wrote: the thread without the details
    # added since, except the branch pull request the user cleared afterwards.
    migrated =
      v1_created("v1-thread", "Legacy work")
      |> Map.delete("threadId")
      |> Map.merge(%{"id" => "v1-thread", "historyOrigin" => "v1_import"})

    legacy_db(context, [
      v1("thread.pinned", %{"pinnedAt" => at, "pinOrderKey" => "a1"}),
      v1("thread.snoozed", %{"snoozedUntil" => iso(@start + 86_400_000), "snoozedAt" => at}),
      v1("thread.unsettled", %{"reason" => "user"}),
      v1("thread.meta-updated", %{
        "linkedPullRequest" => @v1_pull_request,
        "branchPullRequest" =>
          Map.merge(@v1_pull_request, %{
            "number" => 8,
            "url" => "https://github.com/acme/shop/pull/8"
          }),
        "activeOrderKey" => "k5"
      }),
      {"thread", "v1-thread", "thread.created", migrated, 2},
      {"thread", "v1-thread", "thread.meta-updated",
       Map.merge(migrated, %{"branchPullRequest" => nil, "updatedAt" => at}), 2}
    ])
  end

  step "the MC imports that database", context do
    {log, [title]} = context.v2_log
    assert {:ok, %{streams: 2}} = HalC2.Import.V2.run(log, HalC2.Store)

    %{context | mc: Mc.restart(context.mc), clients: %{}}
    |> Map.update(:threads, %{title => "v1-thread"}, &Map.put(&1, title, "v1-thread"))
  end

  step "the thread gains its pin, snooze, unsettle time, pull requests and place in the active order from the version 1 data",
       context do
    at = iso(@start + 30_000)
    thread = World.thread(context, "Legacy work")

    assert %{
             "pinnedAt" => ^at,
             "pinOrderKey" => "a1",
             "snoozedAt" => ^at,
             "activeOrderKey" => "k5"
           } = thread

    assert thread["snoozedUntil"] == iso(@start + 86_400_000)
    assert is_binary(thread["unsettledAt"])
    assert [%{"number" => 7}] = HalC2.Projection.PullRequests.of(thread)
    context
  end

  step "a detail the user has changed since the migration is left as it is", context do
    assert World.thread(context, "Legacy work")["branchPullRequest"] == nil
    context
  end

  # --- helpers -----------------------------------------------------------------------

  # A version 1 thread "Legacy work" in a project of its own, with `messages`
  # (`{role, text, attachments}`), oldest first.
  defp v1_thread(context, messages) do
    root = Mc.tmp_dir(context.mc, "legacy-work")

    context =
      context
      |> event("project", "p-v1", "project.created", %{
        "projectId" => "p-v1",
        "title" => "Legacy",
        "workspaceRoot" => root,
        "scripts" => []
      })
      |> event("thread", "v1-thread", "thread.created", %{
        "threadId" => "v1-thread",
        "projectId" => "p-v1",
        "title" => "Legacy work",
        "createdAt" => iso(@start),
        "updatedAt" => iso(@start)
      })

    messages
    |> Enum.with_index(1)
    |> Enum.reduce(context, fn {{role, text, attachments}, n}, context ->
      at = iso(@start + n * 1_000)

      event(context, "thread", "v1-thread", "thread.message-sent", %{
        "threadId" => "v1-thread",
        "messageId" => "v1-m#{n}",
        "role" => role,
        "text" => text,
        "attachments" => attachments,
        "turnId" => nil,
        "streaming" => false,
        "createdAt" => at,
        "updatedAt" => at
      })
    end)
    |> Map.put(:v1_streams, ["v1-thread"])
    |> Map.update(
      :threads,
      %{"Legacy work" => "v1-thread"},
      &Map.put(&1, "Legacy work", "v1-thread")
    )
  end

  # --- what the earlier install chose or settled by itself --------------------------

  # The last activity is the end of the agent's turn, three minutes in; the rename and
  # the idle session closing after it are none.
  step "the snapshot settled {string} automatically at a sweep time long after its last activity",
       %{args: [id]} = context do
    sweep = @start + 5 * 86_400_000
    session = &%{"session" => %{"status" => &1, "activeTurnId" => &2, "updatedAt" => iso(&3)}}

    events = [
      {"thread.created", Map.merge(thread(id), %{"threadId" => id, "updatedAt" => iso(@start)}),
       @start},
      {"thread.message-sent",
       "m1"
       |> message("user", "Hello", %{})
       |> Map.merge(%{
         "createdAt" => iso(@start + 60_000),
         "updatedAt" => iso(@start + 60_000)
       }), @start + 60_000},
      {"thread.session-set", session.("running", "turn-1", @start + 61_000), @start + 61_000},
      {"thread.session-set", session.("ready", nil, @start + 180_000), @start + 180_000},
      {"thread.meta-updated", %{"title" => "Named", "updatedAt" => iso(@start + 600_000)},
       @start + 600_000},
      {"thread.session-set", session.("stopped", nil, @start + 900_000), @start + 900_000},
      {"thread.settled", %{"settledAt" => iso(sweep), "updatedAt" => iso(sweep)}, sweep}
    ]

    # The background's thread has version 2 history, which that install's own
    # repair had already corrected.
    context
    |> Map.update!(:snapshot, fn snapshot ->
      Enum.reject(snapshot, &(elem(&1, 1) == id)) ++
        for {type, payload, at} <- events,
            do: {"thread", id, type, Map.put(payload, "threadId", id), at}
    end)
    |> Map.merge(%{v1_streams: [id], sweep: iso(sweep), last_activity: iso(@start + 180_000)})
    |> damage("ALTER TABLE orchestration_events ADD COLUMN actor_kind TEXT", [])
    |> damage("ALTER TABLE orchestration_events ADD COLUMN command_id TEXT", [])
    |> damage(
      """
      UPDATE orchestration_events
      SET actor_kind = 'server', command_id = 'server:auto-settle:' || stream_id
      WHERE event_type = 'thread.settled' AND stream_id = ?1
      """,
      [id]
    )
  end

  step "{string} is settled at the time of its last user message or turn activity",
       %{args: [id]} = context do
    assert %{"settledOverride" => "settled", "settledAt" => at} = entity(id, "thread", id)
    assert at == context.last_activity
    assert {"thread", %{"settledAt" => ^at}} = HalC2.Shell.row(node(), id)
    Map.put(context, :settled_thread, id)
  end

  step "it is not settled at the sweep time", context do
    id = context.settled_thread
    refute entity(id, "thread", id)["settledAt"] == context.sweep
    context
  end

  # With a second project, whose default the user did set.
  step "the snapshot holds a project whose default model was set only when it was created",
       context do
    automatic = %{"instanceId" => "codex", "model" => "gpt-6-astra"}
    chosen = %{"instanceId" => "claudeAgent", "model" => "opus"}

    ~w(p-automatic p-chosen)
    |> Enum.reduce(context, fn id, context ->
      event(context, "project", id, "project.created", %{
        "projectId" => id,
        "title" => id,
        "workspaceRoot" => Mc.tmp_dir(context.mc, id),
        "scripts" => [],
        "defaultModelSelection" => automatic
      })
    end)
    |> event("project", "p-chosen", "project.meta-updated", %{
      "projectId" => "p-chosen",
      "defaultModelSelection" => chosen
    })
    |> Map.put(:chosen_model, chosen)
  end

  # Its later update is about something else.
  step "the user never changed that default", context do
    event(context, "project", "p-automatic", "project.meta-updated", %{
      "projectId" => "p-automatic",
      "title" => "Renamed"
    })
  end

  step "the project has no default model", context do
    assert %{"title" => "Renamed", "defaultModelSelection" => nil} =
             entity("p-automatic", "project", "p-automatic")

    assert {"project", %{"defaultModelSelection" => nil}} =
             HalC2.Shell.row(node(), "p-automatic")

    context
  end

  step "a project whose default model the user set keeps it", context do
    chosen = context.chosen_model
    assert entity("p-chosen", "project", "p-chosen")["defaultModelSelection"] == chosen

    assert {"project", %{"defaultModelSelection" => ^chosen}} =
             HalC2.Shell.row(node(), "p-chosen")

    context
  end

  # In both forms an earlier install kept: activities on a version 1 thread, and
  # requests on a version 2 one. Nothing in a version 2 log says a request is stale: it
  # stays pending there, its provider gone. The question beside them can be answered.
  step "the snapshot holds an approval request that was already answered or that the provider reported as stale",
       context do
    activity = fn kind, payload ->
      %{"activity" => %{"kind" => kind, "payload" => payload, "createdAt" => iso(@start)}}
    end

    request = fn id, kind, status ->
      %{
        "id" => id,
        "nodeId" => "node-#{id}",
        "kind" => kind,
        "status" => status,
        "responseCapability" => %{"type" => "live", "providerSessionId" => "ps-1"},
        "createdAt" => iso(@start),
        "resolvedAt" => if(status != "pending", do: iso(@start + 1_000))
      }
    end

    context = v1_thread(context, [{"user", "Fix the cart", []}])

    context =
      for {kind, payload} <- [
            {"approval.requested", %{"requestId" => "answered"}},
            {"approval.resolved", %{"requestId" => "answered", "decision" => "accept"}},
            {"approval.requested", %{"requestId" => "stale"}},
            {"provider.approval.respond.failed",
             %{"requestId" => "stale", "detail" => "Unknown pending approval request: stale"}}
          ],
          reduce: context do
        context ->
          event(
            context,
            "thread",
            "v1-thread",
            "thread.activity-appended",
            activity.(kind, payload)
          )
      end

    for {id, kind, status} <- [
          {"answered", "command", "pending"},
          {"answered", "command", "resolved"},
          {"stale", "command", "pending"},
          {"question", "user_input", "pending"}
        ],
        reduce: context do
      context ->
        event(
          context,
          "thread",
          "t1",
          "runtime-request.updated",
          request.(id, kind, status)
        )
    end
  end

  step "an approval answer with no request before it", context do
    context
    |> event("thread", "v1-thread", "thread.approval-response-requested", %{
      "requestId" => "never-asked",
      "decision" => "accept"
    })
    |> event("thread", "t1", "runtime-request.updated", %{
      "id" => "never-asked",
      "nodeId" => "node-never-asked",
      "kind" => "command",
      "status" => "resolved",
      "createdAt" => iso(@start),
      "resolvedAt" => iso(@start)
    })
  end

  step "the thread shows no pending approval for them", context do
    # The history around them came along, so nothing pending is not nothing imported.
    assert World.thread(context, "Legacy work")["historyOrigin"] == "v1_import"
    assert entity("t1", "runtime-request", "answered")["status"] == "resolved"
    assert pending("v1-thread") == []
    assert pending("t1") == ["question"]
    context
  end

  step "its needs-attention count agrees with the approvals it still shows", context do
    for id <- ["v1-thread", "t1"] do
      assert {"thread", row} = HalC2.Shell.row(node(), id)
      # The row lists them only when there are several.
      asked = row["pendingRuntimeRequests"] || List.wrap(row["pendingRuntimeRequest"])
      assert Enum.map(asked, & &1["id"]) == pending(id)
    end

    context
  end

  defp pending(thread_id) do
    for %{"status" => "pending", "id" => id} <-
          HalC2.StreamState.list(state(thread_id), "runtime-request"),
        do: id
  end

  # The events after `thread.created` for each unusable detail.
  defp unusable("a blank title"), do: [v1("thread.meta-updated", %{"title" => "  "})]

  defp unusable("no model selection or one that is damaged"),
    do: [v1("thread.meta-updated", %{"modelSelection" => %{"instanceId" => 5}})]

  defp unusable("a permission mode the MC does not know"),
    do: [v1("thread.runtime-mode-set", %{"runtimeMode" => "yolo"})]

  defp unusable("an interaction mode other than plan"),
    do: [v1("thread.interaction-mode-set", %{"interactionMode" => "chat"})]

  defp unusable("a blank branch or worktree"),
    do: [v1("thread.meta-updated", %{"branch" => " ", "worktreePath" => ""})]

  defp unusable("a damaged pull request link"),
    do: [v1("thread.meta-updated", %{"linkedPullRequest" => %{"url" => "not a link"}})]

  defp unusable("damaged attachments on a message"),
    do: [
      v1(
        "thread.message-sent",
        message("v1-m9", "user", "See attached", %{"attachments" => [%{"type" => "image"}]})
      )
    ]

  defp unusable("a reply that was still streaming"),
    do: [
      v1(
        "thread.message-sent",
        message("v1-m9", "assistant", "Half a rep", %{"streaming" => true})
      )
    ]

  defp unusable("system or tool messages"),
    do: [
      v1("thread.message-sent", message("v1-m8", "system", "You are helpful", %{})),
      v1("thread.message-sent", message("v1-m9", "tool", "ran tests", %{}))
    ]

  defp defaults("the title \"Untitled thread\"", thread, _, _),
    do: assert(thread["title"] == "Untitled thread")

  defp defaults("Codex with its default model", thread, _, _) do
    assert thread["modelSelection"] == %{"instanceId" => "codex", "model" => "gpt-6-astra"}
    assert thread["providerInstanceId"] == "codex"
  end

  defp defaults("full access", thread, _, _), do: assert(thread["runtimeMode"] == "full-access")

  defp defaults("the default interaction mode", thread, _, _),
    do: assert(thread["interactionMode"] == "default")

  defp defaults("no branch or worktree", thread, _, _),
    do: assert({thread["branch"], thread["worktreePath"]} == {nil, nil})

  defp defaults("no linked pull request", thread, _, _) do
    assert thread["linkedPullRequest"] == nil
    assert HalC2.Projection.PullRequests.of(thread) == []
  end

  defp defaults("that message without attachments", _, messages, _),
    do: assert(%{"text" => "See attached", "attachments" => []} = List.last(messages))

  defp defaults("that reply marked interrupted", _, messages, items) do
    assert %{"text" => "Half a rep", "streaming" => false} = List.last(messages)
    assert %{"status" => "interrupted"} = Enum.find(items, &(&1["messageId"] == "v1-m9"))
  end

  defp defaults("only its user and assistant messages", _, messages, items) do
    assert Enum.map(messages, & &1["role"]) == ["user", "assistant"]
    assert length(items) == 2
  end

  # A version 1 thread "Legacy work" with a user and an agent message, then `events`
  # (`{aggregate, stream, type, payload, version}`), in a database the steps of
  # `HalC2.Steps.Threads` migrate.
  defp legacy_db(context, events) do
    path = Path.join(Mc.tmp_dir(context.mc, "v1-db"), "state.sqlite")

    base = [
      {"project", "p-v1", "project.created",
       %{
         "projectId" => "p-v1",
         "title" => "Legacy",
         "workspaceRoot" => Mc.tmp_dir(context.mc, "legacy-work"),
         "scripts" => []
       }, nil},
      {"thread", "v1-thread", "thread.created", v1_created("v1-thread", "Legacy work"), 1},
      v1("thread.message-sent", message("v1-m1", "user", "Fix the cart", %{})),
      v1("thread.message-sent", message("v1-m2", "assistant", "Fixed the cart total", %{}))
    ]

    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      CREATE TABLE orchestration_events (
        sequence INTEGER PRIMARY KEY AUTOINCREMENT, aggregate_kind TEXT, stream_id TEXT,
        event_type TEXT, payload_json TEXT, occurred_at TEXT, application_event_version INTEGER)
      """)

    {:ok, stmt} =
      Sqlite3.prepare(db, """
      INSERT INTO orchestration_events (aggregate_kind, stream_id, event_type, payload_json,
        occurred_at, application_event_version) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
      """)

    for {{aggregate, stream, type, payload, version}, n} <- Enum.with_index(base ++ events) do
      at = iso(@start + n * 1_000)
      payload = Map.put_new(payload, "updatedAt", at)

      payload =
        if type == "thread.message-sent", do: Map.put_new(payload, "createdAt", at), else: payload

      :ok = Sqlite3.bind(stmt, [aggregate, stream, type, JSON.encode!(payload), at, version])
      :done = Sqlite3.step(db, stmt)
    end

    :ok = Sqlite3.release(db, stmt)
    :ok = Sqlite3.close(db)

    streams =
      for {aggregate, stream, _, _, _} <- base ++ events, uniq: true, do: {aggregate, stream}

    context
    |> Map.merge(%{v2_log: {path, ["Legacy work"]}, v2_log_streams: length(streams)})
    |> Map.put(:v1_thread, "v1-thread")
  end

  defp v1(type, payload),
    do: {"thread", "v1-thread", type, Map.put(payload, "threadId", "v1-thread"), 1}

  defp v1_created(id, title),
    do: %{
      "threadId" => id,
      "projectId" => "p-v1",
      "title" => title,
      "createdAt" => iso(@start),
      "updatedAt" => iso(@start)
    }

  defp message(id, role, text, extra) do
    Map.merge(
      %{
        "messageId" => id,
        "role" => role,
        "text" => text,
        "attachments" => [],
        "turnId" => nil,
        "streaming" => false
      },
      extra
    )
  end

  # The imported history ahead of the message the provider got.
  defp imported_history(context) do
    [prompt] = World.provider_prompts(context, "codex")

    assert [_, summary] =
             Regex.run(
               ~r/\A<imported_history>\n(.*)\n<\/imported_history>\n\ncarry on\z/s,
               prompt
             )

    summary
  end

  defp switch_legacy(context, instance, model) do
    context =
      World.command(context, %{
        "type" => "provider.switch",
        "threadId" => World.thread_id(context, "Legacy work"),
        "modelSelection" => %{"instanceId" => instance, "model" => model}
      })

    assert {:ok, _} = context.reply
    context
  end

  # The imported history each turn the provider was asked to start carried, oldest
  # first: nil for one that carried none.
  defp imported_histories(context) do
    for prompt <- World.provider_prompts(context, "codex") do
      case Regex.run(~r/\A<imported_history>\n(.*?)\n<\/imported_history>\n\n/s, prompt) do
        [_, summary] -> summary
        nil -> nil
      end
    end
  end

  defp event(context, aggregate, stream, type, payload) do
    at = @start + length(context.snapshot) * 1_000
    Map.update!(context, :snapshot, &(&1 ++ [{aggregate, stream, type, payload, at}]))
  end

  defp thread(id \\ "t1"),
    do: %{"id" => id, "projectId" => "p1", "title" => "First", "createdAt" => iso(@start)}

  defp reply(n, streaming?) do
    %{
      "id" => "m1",
      "threadId" => "t1",
      "role" => "assistant",
      "text" => Enum.map_join(1..n, " ", &"word#{&1}"),
      "streaming" => streaming?
    }
  end

  defp provider_thread(id, thread) do
    %{
      "id" => id,
      "appThreadId" => thread,
      "status" => "idle",
      "providerSessionId" => "ps-#{id}",
      "firstRunOrdinal" => 1
    }
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp snapshot(context) do
    path = Path.join(Mc.tmp_dir(context.mc, "mc-server"), "state.sqlite")
    World.node_log(path, context.snapshot)
    Enum.each(context[:v1_streams] || [], &version_1(path, &1))
    for {sql, binds} <- context[:damage] || [], do: run_sql(path, sql, binds)
    path
  end

  # An update the snapshot gets once written, as a damaged install's log would read.
  defp damage(context, sql, binds),
    do: Map.update(context, :damage, [{sql, binds}], &(&1 ++ [{sql, binds}]))

  defp run_sql(path, sql, binds) do
    {:ok, db} = Sqlite3.open(path)
    {:ok, stmt} = Sqlite3.prepare(db, sql)
    :ok = Sqlite3.bind(stmt, binds)
    :done = Sqlite3.step(db, stmt)
    :ok = Sqlite3.release(db, stmt)
    :ok = Sqlite3.close(db)
  end

  # Marks a thread's events as logged before an earlier install's v2 orchestrator.
  defp version_1(path, stream) do
    sql = "UPDATE orchestration_events SET application_event_version = 1 WHERE stream_id = ?1"
    run_sql(path, sql, [stream])
  end

  # `mix hal_c2.import` as the operator runs it; returns what it printed, its errors last.
  defp import!(source) do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    try do
      Mix.Tasks.HalC2.Import.run([source])
    after
      Mix.shell(shell)
    end

    assert_received {:mix_shell, :info, [output]}
    Enum.join([output | shell_errors()], "\n")
  end

  defp shell_errors do
    receive do
      {:mix_shell, :error, [line]} -> [line | shell_errors()]
    after
      0 -> []
    end
  end

  defp events(id) do
    HalC2.Store.path() |> HalC2.Store.reduce_stream(id, 0, [], &[&1 | &2]) |> Enum.reverse()
  end

  defp state(id), do: HalC2.StreamState.load(HalC2.Store.path(), id)
  defp entity(stream, kind, id), do: HalC2.StreamState.get(state(stream), kind)[id]

  defp store_count(sql), do: sql |> store_rows() |> hd() |> hd()

  defp store_rows(sql) do
    {:ok, db} = Sqlite3.open(HalC2.Store.path(), mode: :readonly)

    try do
      {:ok, stmt} = Sqlite3.prepare(db, sql)
      {:ok, rows} = Sqlite3.fetch_all(db, stmt)
      rows
    after
      Sqlite3.close(db)
    end
  end
end
