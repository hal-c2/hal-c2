defmodule HalC2.ThreadFindTest do
  # Uses the MC-wide named Store and Streams.
  use ExUnit.Case, async: false

  alias HalC2.{Streams, ThreadFind}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    commit([{"thread", "t1", %{"s" => %{"id" => "t1"}}}])
    :ok
  end

  test "every match is counted, and its place told by its entry" do
    run("r1", "completed")
    said("m1", "r1", "Deploy, then deploy again")
    said("m2", "r1", "nothing here")
    item("p1", "r1", %{"type" => "proposed_plan", "markdown" => "# Plan\n\ndeploy it"})
    item("c1", "r1", %{"type" => "command_execution", "output" => "deploy"})

    assert %{
             "totalMatches" => 3,
             "activeIndex" => 0,
             "match" => %{"entryId" => "m1", "runId" => "r1", "occurrence" => 0}
           } = find("deploy")

    assert at(find("deploy", %{"index" => 1})) == {1, "m1", 1}
    assert at(find("deploy", %{"index" => 2})) == {2, "p1", 0}
    # Past the last there is the last.
    assert at(find("deploy", %{"index" => 9})) == {2, "p1", 0}

    assert %{"totalMatches" => 0, "activeIndex" => 0, "match" => nil} =
             find("nowhere", %{"index" => 3})
  end

  test "a place moves from its entry, around the ends, and starts over once the entry is gone" do
    run("r1", "completed")
    said("m1", "r1", "deploy deploy")
    said("m2", "r1", "deploy")

    from = fn id, occurrence, offset ->
      place = %{"start" => %{"entryId" => id, "occurrence" => occurrence}, "offset" => offset}
      at(find("deploy", place))
    end

    assert from.("m1", 1, 0) == {1, "m1", 1}
    assert from.("m1", 1, 1) == {2, "m2", 0}
    assert from.("m2", 0, 1) == {0, "m1", 0}
    assert from.("m1", 0, -1) == {2, "m2", 0}
    assert from.("gone", 4, 0) == {0, "m1", 0}
    # The entry says it fewer times than it did: on to the next.
    assert from.("m1", 7, 0) == {2, "m2", 0}
  end

  test "a find starts at an entry without a match, and selects the first one after it" do
    run("r1", "completed")
    run("undone", "rolled_back")
    said("above", "r1", "nothing")
    said("m1", "r1", "deploy deploy")
    item("command", "r1", %{"type" => "command_execution", "output" => "deploy"})
    item("thought", "r1", %{"type" => "reasoning", "text" => "deploy"})
    said("empty", "r1", "")
    said("hidden", "undone", "deploy")
    item("plan", "r1", %{"type" => "proposed_plan", "markdown" => "deploy it"})
    said("below", "r1", "nothing")

    from = fn id, occurrence, offset ->
      place = %{"start" => %{"entryId" => id, "occurrence" => occurrence}, "offset" => offset}
      at(find("deploy", place))
    end

    assert from.("above", 0, 0) == {0, "m1", 0}
    # What a command printed or the agent thought is not looked in, and is still a place to
    # start at.
    assert from.("command", 0, 0) == {2, "plan", 0}
    assert from.("thought", 0, 0) == {2, "plan", 0}
    assert from.("empty", 0, 0) == {2, "plan", 0}
    # None left below: around to the first.
    assert from.("below", 0, 0) == {0, "m1", 0}
    # Not any of its matches either: an occurrence is one of the entry's own.
    assert from.("empty", 5, 0) == {2, "plan", 0}
    assert from.("m1", 2, 0) == {2, "plan", 0}
    assert from.("plan", 1, 0) == {0, "m1", 0}

    # The next and the previous are the selected match's.
    assert from.("empty", 0, 1) == {0, "m1", 0}
    assert from.("empty", 0, -1) == {1, "m1", 1}
    assert from.("below", 0, 1) == {1, "m1", 1}
    assert from.("below", 0, -1) == {2, "plan", 0}

    # A rollback took the entry away: from the top, not from where it was.
    assert from.("hidden", 0, 0) == {0, "m1", 0}

    # `index` is a match's own number, wherever the client is.
    start = %{"start" => %{"entryId" => "empty", "occurrence" => 0}}
    assert at(find("deploy", Map.put(start, "index", 1))) == {1, "m1", 1}
    # The entry it starts at is no match.
    assert %{"totalMatches" => 3} = find("deploy", start)

    assert %{"totalMatches" => 0, "activeIndex" => 0, "match" => nil} = find("nowhere", start)
  end

  # A steer restarts the attempt, and leaves an interrupt result nobody asked for behind.
  test "a find starts at an interrupt result only where the transcript shows it" do
    for {run, n} <- [{"r1", 1}, {"r2", 2}] do
      run(run, "completed", n)

      commit([
        {"run-attempt", "a-#{run}",
         %{"s" => %{"runId" => run, "rootNodeId" => "node", "status" => "superseded"}}}
      ])
    end

    said("m1", "r1", "deploy")
    item("left", "r1", %{"type" => "run_interrupt_result", "nodeId" => "node"})
    item("stop", "r2", %{"type" => "run_interrupt_request"})
    item("stopped", "r2", %{"type" => "run_interrupt_result", "nodeId" => "node"})
    said("m2", "r2", "deploy")

    from = &at(find("deploy", %{"start" => %{"entryId" => &1, "occurrence" => 0}}))
    assert from.("stopped") == {1, "m2", 0}
    assert from.("left") == {0, "m1", 0}
  end

  test "text matches as it reads: letters of any case or accent, whitespace, quotes, Markdown" do
    run("r1", "completed")
    said("m1", "r1", "The CAFÉ is\n  open 🎉 don’t knock")
    assert total("cafe") == 1
    assert total("is open 🎉 don't") == 1

    quoted = "hal-c2-citation://v1/env/th/msg?text=two+words&comment=why+so&prefix=zebra&suffix="
    said("m2", "r1", "See [Assistant quote](#{quoted}&start=0&end=9)")
    assert total("two words") == 1
    assert total("why so") == 1
    assert total("zebra") == 0

    said("m3", "r1", "Run **the big** `mix test` in [the guide](https://example.com/hidden)")
    assert total("run the big mix test in the guide") == 1
    assert total("hidden") == 0

    said("m4", "r1", "pkg/__init__.py\n\n```\n**bold** [a](b)\n```")
    assert total("__init__.py") == 1
    assert total("**bold** [a](b)") == 1
  end

  # A thread imported from T3 Code has that prompt as the message's text.
  test "the prompt an agent got for images without words is nothing the user said" do
    prompt =
      "[User attached one or more files without additional text. Respond using the conversation context and the attached files.]"

    run("r1", "completed")
    said("m1", "r1", prompt, [%{"id" => "a1", "type" => "image", "name" => "shot.png"}])
    said("m2", "r1", "Ultrathink:\n" <> prompt, [%{"id" => "a2", "type" => "image"}])
    assert total("attached files") == 0
    assert total("ultrathink") == 1

    # Said by the user, about nothing attached, it is found.
    said("m3", "r1", prompt)
    assert at(find("attached files")) == {0, "m3", 0}
    assert total("attached files") == 1
  end

  test "an answer is found on its question's card, and its message is not a second match" do
    run("r1", "completed")
    run("r2", "completed")

    card = fn id, run, answers ->
      item(id, run, %{
        "type" => "user_input_request",
        "questionAnswer" => %{"requestId" => "q-#{id}", "answers" => answers}
      })
    end

    card.("card1", "r1", %{"0" => "on Friday"})
    said("async-answer:q-card1", "r1", "When?\non Friday")
    assert at(find("friday")) == {0, "card1", 0}
    assert total("friday") == 1

    # In a turn of its own the answer's message is shown there too.
    card.("card2", "r1", %{"0" => ["Monday", "Tuesday"], "1" => %{"answers" => ["Sunday"]}})
    said("async-answer:q-card2", "r2", "When?\nMonday, Tuesday")
    assert total("monday") == 2
    assert total("sunday") == 1
    # Several to one question read as one text, and each question's on its own.
    assert total("monday, tuesday") == 2
    assert total("tuesday sunday") == 0

    # Context sent with an answer is its label there, not the link.
    card.("card4", "r1", %{
      "0" => "See [PR comment](hal-c2-context://v1/review-comment/ctx_1) **first**"
    })

    assert total("see pr comment **first**") == 1
    assert total("review-comment") == 0

    # A question nobody answered has none.
    item("card3", "r1", %{
      "type" => "user_input_request",
      "questions" => [%{"question" => "Why?"}],
      "messageId" => :null,
      "questionAnswer" => :null
    })

    assert total("why") == 0

    # A field stored as null is one that is not there.
    item("plan1", :null, %{
      "type" => "proposed_plan",
      "messageId" => :null,
      "markdown" => "Rehearse"
    })

    assert %{"entryId" => "plan1", "runId" => nil} = find("rehearse")["match"]
  end

  test "what the thread does not show does not count, in runs read from disk as well" do
    previous = Application.get_env(:hal_c2, :stream_hot_items)
    Application.put_env(:hal_c2, :stream_hot_items, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_hot_items, previous),
        else: Application.delete_env(:hal_c2, :stream_hot_items)
    end)

    for n <- 1..450 do
      run("r#{n}", if(rem(n, 3) == 0, do: "rolled_back", else: "completed"), n)
      said("m#{n}", "r#{n}", "needle #{n}")
      if n == 100, do: said("read", "r#{n}", "nothing to find")
    end

    # Not read back until it is started again.
    stop_supervised!(Streams)
    start_supervised!(Streams)
    assert Streams.state("t1").floor

    assert total("needle") == 300
    assert at(find("needle", %{"index" => 299})) == {299, "m449", 0}

    from = &at(find("needle", %{"start" => %{"entryId" => &1, "occurrence" => 0}}))
    assert Streams.state("t1").entities["turn-item"]["item-read"] == nil
    # Two of three count: "m100" is the 67th, and "m101" the next.
    assert from.("read") == {67, "m101", 0}
    # One a rollback hid is a place no more.
    assert from.("m99") == {0, "m1", 0}
  end

  test "a find that cannot be made says why" do
    for input <- [
          %{"query" => "  "},
          %{"query" => nil},
          %{"query" => String.duplicate("q", 201)},
          %{"query" => "q", "index" => -1},
          %{"query" => "q", "offset" => "1"},
          %{"query" => "q", "start" => %{"entryId" => "m1"}}
        ] do
      assert {:error, "Invalid find: " <> _} = ThreadFind.find(Map.put(input, "threadId", "t1"))
    end

    # Accent marks alone are in no text.
    said("m1", nil, "a b")
    assert total("\u0301 \u0301") == 0

    assert {:error, "This thread is not on this MC."} =
             ThreadFind.find(%{"threadId" => "none", "query" => "q"})

    commit([{"thread", "t1", %{"s" => %{"deletedAt" => "2026-11-01T10:00:00.000Z"}}}])

    assert {:error, "This thread was deleted."} =
             ThreadFind.find(%{"threadId" => "t1", "query" => "a"})
  end

  defp find(query, place \\ %{}) do
    {:ok, found} = ThreadFind.find(Map.merge(%{"threadId" => "t1", "query" => query}, place))
    found
  end

  defp total(query), do: find(query)["totalMatches"]

  defp at(%{"activeIndex" => n, "match" => %{"entryId" => id, "occurrence" => occurrence}}),
    do: {n, id, occurrence}

  defp run(id, status, ordinal \\ 1),
    do: commit([{"run", id, %{"s" => %{"id" => id, "ordinal" => ordinal, "status" => status}}}])

  defp said(id, run, text, attachments \\ []) do
    message = %{
      "id" => id,
      "role" => "user",
      "text" => text,
      "runId" => run,
      "attachments" => attachments
    }

    commit([{"message", id, %{"s" => message}}])

    item("item-#{id}", run, %{
      "type" => "user_message",
      "messageId" => id,
      "inputIntent" => "turn_start"
    })
  end

  defp item(id, run, fields),
    do: commit([{"turn-item", id, %{"s" => Map.merge(%{"id" => id, "runId" => run}, fields)}}])

  defp commit(changes), do: {:ok, _} = Streams.commit("t1", :thread, changes)
end
