defmodule HalC2.Orchestration.TurnWriterTest do
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.TurnWriter
  alias HalC2.StreamState

  @moduletag :tmp_dir

  test "only whole paragraphs and closed code fences are ready" do
    assert TurnWriter.split_ready("First") == {"", "First"}
    assert TurnWriter.split_ready("First\n\nSec") == {"First\n\n", "Sec"}
    assert TurnWriter.split_ready("Intro\n\n```ts\nx()\n\n") == {"Intro\n\n", "```ts\nx()\n\n"}
    assert TurnWriter.split_ready("```ts\nx()\n```\nrest") == {"```ts\nx()\n```\n", "rest"}
    # A block right under a paragraph ends it.
    assert TurnWriter.split_ready("Run:\n```sh\nls\n") == {"Run:\n", "```sh\nls\n"}
    # A no-break space is content, not a blank line.
    assert TurnWriter.split_ready("a\n \nb") == {"", "a\n \nb"}
  end

  test "a line that starts with inline triple-backtick code opens no fence" do
    text = "```x()``` runs it.\n\nThen more.\n\n"
    assert TurnWriter.split_ready(text) == {text, ""}
    # Longer runs too; a run with no other backtick after it still opens a block.
    assert TurnWriter.split_ready("````x```` y\n\nz") == {"````x```` y\n\n", "z"}
    assert TurnWriter.split_ready("```js title\n\nz") == {"", "```js title\n\nz"}
    # A tilde fence may hold backticks in its first line, and such a line is code inside one.
    assert TurnWriter.split_ready("~~~ a`b\n\nz") == {"", "~~~ a`b\n\nz"}

    assert TurnWriter.split_ready("```\n```x()``` y\n\n```\nz") ==
             {"```\n```x()``` y\n\n```\n", "z"}
  end

  test "a section title waits for the text under it" do
    # A heading or a bold-only line is held until a block follows it.
    assert TurnWriter.split_ready("Intro\n\n## Plan\n\n") == {"Intro\n\n", "## Plan\n\n"}

    assert TurnWriter.split_ready("Intro\n\n**Risks**\n\nNone") ==
             {"Intro\n\n", "**Risks**\n\nNone"}

    assert TurnWriter.split_ready("## Plan\n\nFirst step.\n\n") ==
             {"## Plan\n\nFirst step.\n\n", ""}

    # Found by the paragraph streaming property: the title waits for its paragraph to
    # be ready, not only for its first line.
    assert TurnWriter.split_ready("**Risks**\n\nSome text.\n") ==
             {"", "**Risks**\n\nSome text.\n"}

    # A run of titles waits as one, and a heading right under a paragraph ends it.
    assert TurnWriter.split_ready("# A\n\n## B\n\n") == {"", "# A\n\n## B\n\n"}
    assert TurnWriter.split_ready("Intro\n## Plan\n\n") == {"Intro\n", "## Plan\n\n"}
    # A title above a code block ships with the whole block.
    assert TurnWriter.split_ready("## Code\n\n```\nx\n") == {"", "## Code\n\n```\nx\n"}
    assert TurnWriter.split_ready("## Code\n\n```\nx\n```\n") == {"## Code\n\n```\nx\n```\n", ""}
    # Not titles: a heading inside a fence, a bold line continuing a paragraph, bold
    # text with more after it, a rule, a hash without a space.
    assert TurnWriter.split_ready("```\n## x\n```\n") == {"```\n## x\n```\n", ""}
    assert TurnWriter.split_ready("Text\n**more**\n\n") == {"Text\n**more**\n\n", ""}
    # Found by the paragraph streaming property: a bold line that continues a paragraph
    # is paragraph text, so the bold line under it continues the paragraph too.
    assert TurnWriter.split_ready("Some text.\n**Risks**\n**Risks**\n\n") ==
             {"Some text.\n**Risks**\n**Risks**\n\n", ""}

    assert TurnWriter.split_ready("**Bold** and more\n\n") == {"**Bold** and more\n\n", ""}
    assert TurnWriter.split_ready("A\n\n****\n\n") == {"A\n\n****\n\n", ""}
    assert TurnWriter.split_ready("#tag\n\n") == {"#tag\n\n", ""}
    assert TurnWriter.split_ready("**Risk *by* area**\n\n") == {"", "**Risk *by* area**\n\n"}
  end

  describe "timed flushes" do
    setup %{tmp_dir: dir} do
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)
      start_supervised!(HalC2.Orchestration.CommandTail)

      {:ok, _} =
        HalC2.Streams.commit("t1", :thread, [
          {"turn-item", "i1", %{"s" => %{"id" => "i1", "text" => ""}}},
          {"turn-item", "i2", %{"s" => %{"id" => "i2", "output" => ""}}}
        ])

      :ok
    end

    defp state(mode) do
      %{
        thread_id: "t1",
        turn: %{streaming_mode: mode},
        items: %{
          "a" => %{id: "i1", message: nil, kind: :assistant},
          "c" => %{id: "i2", node: "n2", message: nil, kind: :command}
        },
        buffer: %{},
        flush_timer: nil
      }
    end

    defp text(id) do
      StreamState.get(HalC2.Streams.Server.state(HalC2.Streams.ensure("t1")), "turn-item")[id]
    end

    test "paragraph mode writes finished paragraphs; the rest waits for the item's end" do
      state =
        state("paragraph")
        |> TurnWriter.buffer("a", "text", "First\n\nSec")
        |> TurnWriter.buffer("c", "output", "$ ls\n")
        |> TurnWriter.flush(:timer)

      assert text("i1")["text"] == "First\n\n"
      # Command output is not held back, and does not go to the log.
      assert HalC2.Orchestration.CommandTail.get("t1", "i2") == "$ ls\n"
      assert text("i2")["output"] == ""
      assert text("i2")["outputSize"] == 5

      state = state |> TurnWriter.buffer("a", "text", "ond\n\nThi") |> TurnWriter.flush(:timer)
      # Within 400 ms of the last paragraph nothing more is written.
      assert text("i1")["text"] == "First\n\n"

      _ = TurnWriter.flush(state)
      assert text("i1")["text"] == "First\n\nSecond\n\nThi"
    end

    # Upstream #28221: the last paragraph before a pause stayed hidden until the next began.
    test "a paused agent's last paragraph is written once, and goes on where it stopped" do
      state = state("paragraph") |> TurnWriter.buffer("a", "text", "First\n\nSecond.")
      state = TurnWriter.flush(state, :timer)
      assert text("i1")["text"] == "First\n\n"

      # Its next look is the throttle's, and one just before the pause is over shows nothing.
      assert Process.read_timer(state.flush_timer) in 1..400
      state = state |> later(700) |> TurnWriter.flush(:timer)
      assert text("i1")["text"] == "First\n\n"
      assert Process.read_timer(state.flush_timer) in 1..100

      state = state |> later(100) |> TurnWriter.flush(:timer)
      assert text("i1")["text"] == "First\n\nSecond."
      # Nothing is held, so nothing ticks.
      assert %{buffer: buffer, flush_timer: nil} = state
      assert buffer == %{}

      # It was not over: the rest is appended, held as any unfinished paragraph is.
      state = state |> TurnWriter.buffer("a", "text", " More") |> later(700)
      state = TurnWriter.flush(state, :timer)
      assert text("i1")["text"] == "First\n\nSecond."
      state = state |> TurnWriter.buffer("a", "text", ".\n\nThi") |> TurnWriter.flush(:timer)
      assert text("i1")["text"] == "First\n\nSecond. More.\n\n"

      state = TurnWriter.flush(state)
      assert text("i1")["text"] == "First\n\nSecond. More.\n\nThi"
      assert state.flush_timer == nil
    end

    test "a pause does not show a title or an open code block, and does not look again" do
      for {pending, shown} <- [{"One.\n\n## Plan", "One.\n\n"}, {"\n\n```ts\nx()", "\n\n"}] do
        before = text("i1")["text"]

        state =
          state("paragraph")
          |> TurnWriter.buffer("a", "text", pending)
          |> later(800)
          |> TurnWriter.flush(:timer)

        assert text("i1")["text"] == before <> shown
        assert state.buffer != %{}
        assert state.flush_timer == nil

        # More text has it looked at again.
        state = TurnWriter.buffer(state, "a", "text", "\n")
        assert Process.cancel_timer(state.flush_timer)
      end
    end

    test "a command that keeps printing does not hold back a paused paragraph" do
      _ =
        state("paragraph")
        |> TurnWriter.buffer("a", "text", "Running it.")
        |> later(800)
        |> TurnWriter.buffer("c", "output", "1\n")
        |> TurnWriter.flush(:timer)

      assert text("i1")["text"] == "Running it."
    end

    test "a pause shows nothing in turn mode" do
      state = state("turn") |> TurnWriter.buffer("a", "text", "One.\n\n") |> later(5_000)
      state = TurnWriter.flush(state, :timer)
      assert text("i1")["text"] == ""
      assert state.flush_timer == nil
    end

    # `ms` pass: what the writer keeps of its clock is that much older.
    defp later(state, ms) do
      if state.flush_timer, do: Process.cancel_timer(state.flush_timer)
      state = Map.update!(state, :heard_at, &Map.new(&1, fn {key, at} -> {key, at - ms} end))
      if state[:text_at], do: Map.update!(state, :text_at, &(&1 - ms)), else: state
    end

    test "a running command keeps its last 64K and the thread none of it" do
      alias HalC2.Orchestration.CommandTail
      line = String.duplicate("x", 1023) <> "\n"
      state = state("paragraph")

      for n <- 1..100 do
        state |> TurnWriter.buffer("c", "output", line) |> TurnWriter.flush(:timer)
        assert text("i2")["outputSize"] == n * 1024
      end

      assert byte_size(CommandTail.get("t1", "i2")) == CommandTail.limit()
      assert text("i2")["output"] == ""

      {:ok, _} = HalC2.Streams.commit("t1", :thread, [{"node", "n2", %{"s" => %{"id" => "n2"}}}])
      _ = TurnWriter.finish_item(state, "c", "completed", & &1)
      # The thread keeps what was printed last, and the tail is gone.
      assert byte_size(text("i2")["output"]) == CommandTail.limit()
      assert CommandTail.get("t1", "i2") == nil
    end

    # Regression: the 64K a running command keeps started wherever 64K before its end was,
    # so what was left of a colour code or a character showed as stray characters.
    test "a cut inside a colour code or a character leaves nothing of it" do
      alias HalC2.Orchestration.CommandTail
      limit = CommandTail.limit()

      for {unit, inside} <- [
            {"\e[38;5;196m", 1..10},
            {"\e]0;a title\a", 1..11},
            {"日", 1..2}
          ],
          into <- inside do
        id = "cut-#{byte_size(unit)}-#{into}"
        rest = String.duplicate("x", limit - (byte_size(unit) - into))
        CommandTail.append("t1", id, "before" <> unit)
        CommandTail.append("t1", id, rest)
        assert {id, CommandTail.get("t1", id)} == {id, rest}

        # The same when it all came at once, and for what the thread keeps.
        assert CommandTail.cut("before" <> unit <> rest, limit) == rest
      end

      # A cut before one keeps it whole.
      rest = String.duplicate("x", limit - 5)
      assert CommandTail.cut("before\e[31m" <> rest, limit) == "\e[31m" <> rest
    end

    test "a colour code or a character printed in part is held back until it is whole" do
      alias HalC2.Orchestration.CommandTail

      for {unit, name} <- [
            {"\e[38;5;196m", "colour"},
            {"\e]0;a title\a", "title"},
            {"日", "character"}
          ],
          into <- 1..(byte_size(unit) - 1) do
        id = "#{name}-#{into}"
        <<start::binary-size(^into), rest::binary>> = unit
        CommandTail.append("t1", id, "before" <> start)
        assert {id, CommandTail.get("t1", id)} == {id, "before"}
        CommandTail.append("t1", id, rest <> "after")
        assert {id, CommandTail.get("t1", id)} == {id, "before" <> unit <> "after"}
      end
    end

    test "an escape sequence longer than what is kept shows none of its inside" do
      alias HalC2.Orchestration.{CommandScreen, CommandTail}
      picture = String.duplicate("QUJD", div(CommandTail.limit(), 4))
      CommandTail.append("t1", "picture", "before\e]1337;File=:" <> picture)
      assert CommandTail.get("t1", "picture") == ""
      CommandTail.append("t1", "picture", "QUJD")
      assert CommandTail.get("t1", "picture") == ""
      CommandTail.append("t1", "picture", "QUJD\aafter")
      assert CommandScreen.render(CommandTail.get("t1", "picture")) == "after"
    end

    test "a command the turn stopped keeps what it printed and frees its tail" do
      alias HalC2.Orchestration.CommandTail
      {:ok, _} = HalC2.Streams.commit("t1", :thread, [{"node", "n2", %{"s" => %{"id" => "n2"}}}])

      {:ok, _} =
        HalC2.Streams.commit("t1", :thread, [
          {"turn-item", "i2", %{"s" => %{"status" => "running"}}}
        ])

      state = state("paragraph")
      state |> TurnWriter.buffer("c", "output", "partial\n") |> TurnWriter.flush(:timer)

      _ = TurnWriter.close_open_items(state, "interrupted")
      assert text("i2")["output"] == "partial\n"
      assert CommandTail.get("t1", "i2") == nil

      # A run that ends with a command still running leaves no tail either.
      CommandTail.append("t1", "i9", "left")
      CommandTail.append("t1", "i10", "in the background")
      CommandTail.append("t2", "i9", "another thread's")
      CommandTail.drop_thread("t1", ["i10"])
      assert CommandTail.get("t1", "i9") == nil
      assert CommandTail.get("t1", "i10") == "in the background"
      CommandTail.drop_thread("t1")
      assert CommandTail.get("t1", "i10") == nil
      assert CommandTail.get("t2", "i9") == "another thread's"
    end

    test "a retry item left open is retitled by how the turn ended" do
      retry = %{"attempt" => 1, "maxAttempts" => 5, "retryDelayMs" => nil}

      {:ok, _} =
        HalC2.Streams.commit("t1", :thread, [
          {"turn-item", "i3",
           %{
             "s" => %{
               "id" => "i3",
               "status" => "running",
               "title" => "Provider retry",
               "retry" => retry
             }
           }},
          {"node", "n3", %{"s" => %{"id" => "n3", "status" => "running"}}}
        ])

      state = %{
        state("paragraph")
        | items: %{"r" => %{id: "i3", node: "n3", message: nil, kind: :error}}
      }

      for {status, title} <- [
            {"completed", "Provider recovered"},
            {"failed", "Provider error"},
            {"interrupted", "Provider retry stopped"}
          ] do
        {:ok, _} =
          HalC2.Streams.commit("t1", :thread, [
            {"turn-item", "i3", %{"s" => %{"status" => "running", "title" => "Provider retry"}}}
          ])

        _ = TurnWriter.close_open_items(state, status)
        assert text("i3")["title"] == title
        assert text("i3")["status"] == status
        assert text("i3")["retry"] == retry
      end
    end

    # Upstream #32177, and hal-c2#3141 for every provider: a search the turn ended
    # without its outcome.
    test "a web search left open is cancelled by a completed turn, else ends with it" do
      state = %{
        state("paragraph")
        | items: %{
            "w" => %{id: "i4", node: "n4", message: nil, kind: :web},
            "t" => %{id: "i5", node: "n5", message: nil, kind: :tool}
          }
      }

      for {status, web, tool} <- [
            {"completed", "cancelled", "completed"},
            {"failed", "failed", "failed"},
            {"interrupted", "interrupted", "interrupted"}
          ] do
        running([{"i4", "n4"}, {"i5", "n5"}])

        _ = TurnWriter.close_open_items(state, status)
        assert text("i4")["status"] == web
        assert node_of("n4")["status"] == web
        assert text("i5")["status"] == tool
      end
    end

    # hal-c2#3141: its end came in just before the turn's.
    test "a web search whose end was reported stays as reported when the turn completes" do
      for status <- ["completed", "failed"] do
        running([{"i4", "n4"}])

        %{
          state("paragraph")
          | items: %{"w" => %{id: "i4", node: "n4", message: nil, kind: :web}}
        }
        |> TurnWriter.finish_item("w", status, & &1)
        |> TurnWriter.close_open_items("completed")

        assert text("i4")["status"] == status
        assert node_of("n4")["status"] == status
      end
    end

    defp running(items) do
      {:ok, _} =
        HalC2.Streams.commit(
          "t1",
          :thread,
          for {item, node} <- items,
              {type, id} <- [{"turn-item", item}, {"node", node}] do
            {type, id, %{"s" => %{"id" => id, "status" => "running"}}}
          end
        )
    end

    defp node_of(id) do
      StreamState.get(HalC2.Streams.Server.state(HalC2.Streams.ensure("t1")), "node")[id]
    end

    test "turn mode writes assistant text only at a boundary" do
      state =
        state("turn") |> TurnWriter.buffer("a", "text", "One\n\nTwo") |> TurnWriter.flush(:timer)

      assert text("i1")["text"] == ""
      _ = TurnWriter.flush(state)
      assert text("i1")["text"] == "One\n\nTwo"
    end

    test "a completed command whose output says it failed is marked failed" do
      {:ok, _} = HalC2.Streams.commit("t1", :thread, [{"node", "n2", %{"s" => %{"id" => "n2"}}}])

      for {output, failed} <- [
            {"zsh: command not found: vpx\n", true},
            {"cat: x: No such file or directory\n", true},
            {"Process exited with exit code 1\n", true},
            {"Cannot find path 'C:\\x' because it does not exist.", true},
            {"Process exited with exit code 0\n", nil},
            {"ok\n", nil}
          ] do
        _ =
          TurnWriter.finish_item(
            state("paragraph"),
            "c",
            "completed",
            &Map.put(&1, "output", output)
          )

        assert text("i2")["outputIndicatesFailure"] == failed, output

        HalC2.Streams.commit("t1", :thread, [
          {"turn-item", "i2", %{"u" => ["outputIndicatesFailure"]}}
        ])
      end
    end
  end

  describe "a turn's first output" do
    setup %{tmp_dir: dir} do
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)

      {:ok, _} =
        HalC2.Streams.commit("t1", :thread, [
          {"provider-thread", "pt",
           %{"s" => %{"id" => "pt", "threadId" => "t1", "unconfirmedRunId" => "run-2"}}}
        ])

      :ok
    end

    # Pi never says it started a turn, so its output is what confirms one.
    defp writer(run, driver \\ "pi") do
      ids = %{
        thread: "t1",
        run: run,
        root_node: "node-#{run}",
        provider_thread: "pt",
        driver: driver
      }

      %{thread_id: "t1", turn: %{ids: ids}, items: %{}, buffer: %{}, flush_timer: nil}
    end

    defp mark do
      state = HalC2.Streams.Server.state(HalC2.Streams.ensure("t1"))
      StreamState.get(state, "provider-thread")["pt"]["unconfirmedRunId"]
    end

    # An older run's output arriving after a newer run handed history over says nothing
    # of whether that handoff reached the provider (#1233).
    test "confirms only its own run's handoff, however late it arrives" do
      _ = TurnWriter.ensure_item(writer("run-1"), "late", :assistant)
      assert mark() == "run-2"

      _ = TurnWriter.ensure_item(writer("run-2"), "answer", :assistant)
      assert mark() == nil
    end

    # A provider that says when it starts the turn confirms the run then
    # (`TurnWriter.confirmed/2`): an item before it can be left over from earlier work.
    test "confirms nothing for a provider that says when it starts the turn" do
      for driver <- ~w(codex claudeAgent muse) do
        _ = TurnWriter.ensure_item(writer("run-2", driver), "output-#{driver}", :assistant)
        assert mark() == "run-2"
      end
    end
  end

  # Codex, Muse or an ACP agent found the conversation to resume gone and opened a new
  # one, which gets the whole thread (#1233).
  describe "a fresh start" do
    setup %{tmp_dir: dir} do
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)

      changes =
        for {kind, entity} <- [
              {"run", %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}},
              {"message",
               %{
                 "id" => "user-1",
                 "runId" => "run-1",
                 "role" => "user",
                 "text" => "the first ask",
                 "createdAt" => "2026-10-01T10:01:00Z"
               }},
              {"run",
               %{"id" => "run-2", "ordinal" => 2, "status" => "running", "sentTokens" => 3}},
              {"provider-thread",
               %{
                 "id" => "pt",
                 "threadId" => "t1",
                 "lastRunOrdinal" => 2,
                 "nativeSinceRunOrdinal" => 1,
                 "contextUsage" => %{"usedTokens" => 90_000, "maxTokens" => 100_000}
               }}
            ],
            do: {kind, entity["id"], %{"s" => entity}}

      {:ok, _} = HalC2.Streams.commit("t1", :thread, changes)
      :ok
    end

    test "hands over the whole thread and marks the run until the provider confirms it" do
      ids = %{thread: "t1", run: "run-2", provider_thread: "pt", driver: "codex"}

      turn = %{
        ids: ids,
        text: "next",
        fresh: %{thread: "t1", ordinal: 2, merged: nil, moved: nil, restart: nil, text: "next"}
      }

      {state, turn} = HalC2.Orchestration.Handoff.fresh_start(%{fresh_start: true}, turn)
      refute Map.has_key?(state, :fresh_start)
      assert turn.text =~ "the first ask"
      assert String.ends_with?(turn.text, "next")
      assert turn.handed_history

      stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("t1"))
      provider_thread = StreamState.get(stream, "provider-thread")["pt"]

      assert %{"unconfirmedRunId" => "run-2", "unconfirmedSince" => 0} = provider_thread
      assert provider_thread["nativeSinceRunOrdinal"] == 2
      refute Map.has_key?(provider_thread, "contextUsage")
      assert StreamState.get(stream, "run")["run-2"]["sentTokens"] > 3
    end

    # Upstream #28195: the thread did not say that its agent went on from a summary.
    test "marks the message the new conversation starts with, in place of its model change" do
      message = %{
        "id" => "turn-item:user:m-2",
        "runId" => "run-2",
        "ordinal" => 4,
        "type" => "user_message",
        "selectionChange" => "High → Low"
      }

      planned = %{
        "id" => "context-handoff:run-2",
        "strategy" => "delta_since_target_last_seen",
        "summaryText" => "a part"
      }

      {:ok, _} =
        HalC2.Streams.commit("t1", :thread, [
          {"turn-item", message["id"], %{"s" => message}},
          {"context-handoff", planned["id"], %{"s" => planned}}
        ])

      fresh = %{thread: "t1", ordinal: 2, merged: nil, moved: nil, restart: nil, text: "next"}
      ids = %{thread: "t1", run: "run-2", provider_thread: "pt", driver: "codex", message: "m-2"}

      for turn <- [
            %{ids: ids, text: "next", fresh: fresh},
            %{ids: ids, text: "next", run_ordinal: 2, fork: %{carried: true, fallback: "history"}}
          ] do
        if turn[:fresh],
          do: HalC2.Orchestration.Handoff.fresh_start(%{fresh_start: true}, turn),
          else: HalC2.Orchestration.Handoff.not_carried(turn)

        stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("t1"))
        items = StreamState.get(stream, "turn-item")
        assert [mark] = for({_, %{"type" => "handoff"} = item} <- items, do: item)
        assert %{"ordinal" => 4, "runId" => "run-2", "toProviderThreadId" => "pt"} = mark
        assert mark["id"] < message["id"]
        refute Map.has_key?(items[message["id"]], "selectionChange")

        assert %{"strategy" => "full_thread_summary", "summaryText" => text} =
                 StreamState.get(stream, "context-handoff")[mark["contextHandoffId"]]

        assert text =~ "the first ask"

        # The run is taken by its provider after it, as another model's.
        for {"turn-item", _, patch} <- HalC2.Orchestration.run_taken(stream, "run-2"),
            do: refute(is_map_key(patch["s"], "selectionChange"))

        drop = [
          {"turn-item", mark["id"], %{"d" => true}},
          {"turn-item", message["id"], %{"s" => message}}
        ]

        {:ok, _} = HalC2.Streams.commit("t1", :thread, drop)
      end
    end

    test "says a thread with nothing to hand over was handed nothing" do
      {:ok, _} =
        HalC2.Streams.commit("t2", :thread, [
          {"run", "run-1", %{"s" => %{"id" => "run-1", "ordinal" => 1, "status" => "running"}}}
        ])

      turn = %{
        ids: %{thread: "t2", run: "run-1", provider_thread: "pt", driver: "codex"},
        text: "next",
        fresh: %{thread: "t2", ordinal: 1, merged: "", moved: nil, restart: nil, text: "next"}
      }

      {_state, turn} = HalC2.Orchestration.Handoff.fresh_start(%{fresh_start: true}, turn)
      assert %{text: "next", handed_history: false} = turn
    end

    # A migrated thread's messages from before its runs were in the lost conversation too
    # (#3184).
    test "hands over a migrated thread's imported history with it" do
      {:ok, _} =
        HalC2.Streams.commit("t1", :thread, [
          {"thread", "t1", %{"s" => %{"id" => "t1", "historyOrigin" => "v1_import"}}},
          {"turn-item", "item-1",
           %{
             "s" => %{
               "id" => "item-1",
               "ordinal" => 1,
               "type" => "user_message",
               "text" => "Fix the cart"
             }
           }}
        ])

      turn = %{
        ids: %{thread: "t1", run: "run-2", provider_thread: "pt", driver: "codex"},
        text: "next",
        fresh: %{thread: "t1", ordinal: 2, merged: nil, moved: nil, restart: nil, text: "next"}
      }

      {_state, turn} = HalC2.Orchestration.Handoff.fresh_start(%{fresh_start: true}, turn)
      assert turn.text =~ ~r/Fix the cart.*the first ask.*next\z/s
    end

    # A start that outlived its caller's timeout opens its conversation after the next
    # run was planned for the old one. That run waits behind the start and goes on in the
    # new conversation, which holds none of the thread, so its own mark says too little:
    # the start's mark stands for the whole thread, and the run after hands it over.
    test "a fresh start a later run overtook marks the whole thread unconfirmed" do
      mark = %{"lastRunOrdinal" => 3, "unconfirmedRunId" => "run-3", "unconfirmedSince" => 1}
      {:ok, _} = HalC2.Streams.commit("t1", :thread, [{"provider-thread", "pt", %{"s" => mark}}])
      ids = %{thread: "t1", run: "run-2", provider_thread: "pt", driver: "codex"}

      turn = %{
        ids: ids,
        text: "next",
        fresh: %{thread: "t1", ordinal: 2, merged: nil, moved: nil, restart: nil, text: "next"}
      }

      {_state, _turn} = HalC2.Orchestration.Handoff.fresh_start(%{fresh_start: true}, turn)

      stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("t1"))

      assert %{"lastRunOrdinal" => 3, "unconfirmedRunId" => "run-2", "unconfirmedSince" => 0} =
               StreamState.get(stream, "provider-thread")["pt"]
    end
  end

  describe "a finished command" do
    setup %{tmp_dir: dir} do
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)
      start_supervised!(HalC2.Orchestration.CommandTail)

      {:ok, _} =
        HalC2.Streams.commit("t1", :thread, [
          {"turn-item", "i1", %{"s" => %{"id" => "i1", "output" => ""}}},
          {"node", "n1", %{"s" => %{"id" => "n1"}}}
        ])

      :ok
    end

    defp finish(status, output, fields \\ %{}) do
      %{
        thread_id: "t1",
        items: %{"c" => %{id: "i1", node: "n1", message: nil, kind: :command}},
        buffer: %{},
        flush_timer: nil
      }
      |> TurnWriter.finish_item("c", status, fn item ->
        item |> Map.put("output", output) |> Map.merge(fields)
      end)

      StreamState.get(HalC2.Streams.Server.state(HalC2.Streams.ensure("t1")), "turn-item")["i1"]
    end

    for output <- [
          "cat: x: No such file or directory",
          "zsh: command not found: foo",
          "/bin/bash: line 1: foo: command not found",
          "./run.sh: line 3: foo: command not found",
          "/usr/bin/env: 'python': No such file or directory",
          "<exited with exit code 1>",
          "Cannot find path 'C:\\x' because it does not exist."
        ] do
      test "is marked failed when the provider finished it but its output says #{inspect(output)}" do
        assert finish("completed", unquote(output))["outputIndicatesFailure"] == true
      end
    end

    test "is marked failed when a long output ends in a non-zero exit code" do
      output = String.duplicate("compiling lib/a.ex\n", 4_000) <> "Exit code 1\n"
      assert finish("completed", output)["outputIndicatesFailure"] == true
    end

    for output <- [
          "# handles ENOENT gracefully\n",
          "  if (!found) throw new Error(\"command not found\")\n",
          "lib/a.ex:12:  # no such file is fine here\n",
          "12:  # no such file is fine here\n",
          "Makefile:12: no such file is fine here\n",
          "lib/foo.ex:      {:error, :enoent} -> :ok\n",
          "src/a.ts: // no such file here\n"
        ] do
      test "stays a success when its output only mentions #{inspect(output)}" do
        refute Map.has_key?(finish("completed", unquote(output)), "outputIndicatesFailure")
      end
    end

    test "stays a success when its output only mentions a zero exit code" do
      refute Map.has_key?(
               finish("completed", "exited with exit code 0"),
               "outputIndicatesFailure"
             )
    end

    for output <- ["ENOENT: no such file or directory", "exit code 2"] do
      test "a reported exit code of 0 settles it, whatever its output says: #{inspect(output)}" do
        refute Map.has_key?(
                 finish("completed", unquote(output), %{"exitCode" => 0}),
                 "outputIndicatesFailure"
               )
      end
    end

    test "a reported exit code of 0 clears a failure an earlier completion marked" do
      refute Map.has_key?(
               finish("completed", "ENOENT: no such file or directory", %{
                 "exitCode" => 0,
                 "outputIndicatesFailure" => true
               }),
               "outputIndicatesFailure"
             )
    end
  end

  describe "a pull request a command opened" do
    setup %{tmp_dir: dir} do
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)
      start_supervised!(HalC2.Orchestration.CommandTail)

      command = %{
        "id" => "i1",
        "type" => "command_execution",
        "status" => "running",
        "input" => "git push && gh pr create --fill",
        "output" => ""
      }

      {:ok, _} =
        HalC2.Streams.commit("t1", :thread, [
          {"thread", "t1", %{"s" => %{"id" => "t1", "title" => "t1"}}},
          {"turn-item", "i1", %{"s" => command}},
          {"node", "n1", %{"s" => %{"id" => "n1"}}}
        ])

      :ok
    end

    @opened "https://github.com/acme/shop/pull/43"

    defp opened_links do
      stream = HalC2.Streams.Server.state(HalC2.Streams.ensure("t1"))

      for link <- HalC2.Projection.PullRequests.of(StreamState.get(stream, "thread")["t1"]),
          do: {link["number"], link["source"]}
    end

    test "is linked as the command ends in its turn" do
      %{
        thread_id: "t1",
        items: %{"c" => %{id: "i1", node: "n1", message: nil, kind: :command}},
        buffer: %{},
        flush_timer: nil
      }
      |> TurnWriter.finish_item("c", "completed", &Map.put(&1, "output", @opened <> "\n"))

      assert opened_links() == [{43, "created"}]
    end

    test "is linked as a command left running ends after its turn" do
      state = %{thread_id: "t1"}
      TurnWriter.end_item(state, "i1", "n1", "completed", &Map.put(&1, "output", @opened <> "\n"))
      assert opened_links() == [{43, "created"}]
    end

    test "is not linked from the output of a command that only reads" do
      TurnWriter.end_item(%{thread_id: "t1"}, "i1", "n1", "completed", fn item ->
        Map.merge(item, %{"input" => "gh pr view 43 --json url", "output" => @opened <> "\n"})
      end)

      assert opened_links() == []
    end
  end

  describe "a run nothing drives" do
    setup %{tmp_dir: dir} do
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)
      :ok
    end

    defp item(id),
      do: StreamState.get(HalC2.Streams.state("t1"), "turn-item")[id]

    # hal-c2#2935: a run nothing drives any more (`TurnWatch`) ended its open retry entry
    # but kept its "Provider retry" title, as if the turn were still retrying.
    for {status, title} <- [
          {"failed", "Provider error"},
          {"interrupted", "Provider retry stopped"}
        ] do
      test "an abandoned run's open retry entry is retitled as it ended (#{status})" do
        retry = %{"attempt" => 2, "maxAttempts" => 5, "retryDelayMs" => 4_000}
        run = "run-#{unquote(status)}"

        {:ok, _} =
          HalC2.Streams.commit("t1", :thread, [
            {"run", run,
             %{
               "s" => %{
                 "id" => run,
                 "threadId" => "t1",
                 "status" => "running",
                 "ordinal" => 1,
                 "providerInstanceId" => "codex",
                 "rootNodeId" => "node-root"
               }
             }},
            {"node", "n4", %{"s" => %{"id" => "n4", "runId" => run, "status" => "running"}}},
            {"turn-item", "i4",
             %{
               "s" => %{
                 "id" => "i4",
                 "runId" => run,
                 "nodeId" => "n4",
                 "type" => "error",
                 "ordinal" => 0,
                 "status" => "running",
                 "title" => "Provider retry",
                 "retry" => retry
               }
             }}
          ])

        assert :ok = TurnWriter.abandon("t1", run, unquote(status), "The runtime went")
        assert %{"status" => unquote(status), "title" => unquote(title)} = item("i4")
        assert item("i4")["retry"] == retry
      end
    end

    # hal-c2#4185: decided from what the runtime says of the prompt, or from a run that has
    # no start in a runtime that records it before it sends, never from the status alone.
    test "a run that ends unfinished keeps that its prompt never reached the agent" do
      started = %{"startedAt" => "2026-10-01T10:02:00Z"}

      for {status, driver, start, said, unsent} <- [
            {"failed", "codex", %{}, true, true},
            {"failed", "codex", started, :refused, true},
            {"failed", "codex", %{}, nil, nil},
            {"failed", "pi", %{}, nil, true},
            {"failed", "pi", started, nil, nil},
            {"interrupted", "codex", %{}, :refused, true},
            {"interrupted", "pi", started, nil, nil}
          ] do
        id = "t-#{System.unique_integer([:positive])}"

        run =
          Map.merge(
            %{
              "id" => "run-1",
              "threadId" => id,
              "status" => "starting",
              "ordinal" => 1,
              "providerInstanceId" => driver,
              "rootNodeId" => "node-root",
              "activeAttemptId" => "attempt-1"
            },
            start
          )

        {:ok, _} =
          HalC2.Streams.commit(id, :thread, [
            {"run", "run-1", %{"s" => run}},
            {"run-attempt", "attempt-1",
             %{
               "s" => %{"id" => "attempt-1", "runId" => "run-1", "providerInstanceId" => driver}
             }}
          ])

        assert :ok = TurnWriter.abandon(id, "run-1", status, "It went", unsent: said)
        ended = HalC2.StreamState.get(HalC2.Streams.state(id), "run")["run-1"]

        assert {status, driver, start, said, ended["status"], ended["unsent"]} ==
                 {status, driver, start, said, status, unsent}
      end
    end

    # An abandoned turn held no start or model of its own, so its metric said it took no
    # time and named no model: both are what its attempt and run recorded.
    defp abandoned_turn_metric(run_fields, attempt_fields) do
      test = self()
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:hal_c2, :provider, :turn, :stop],
          fn _event, measurements, meta, _config -> send(test, {:turn, measurements, meta}) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      run =
        Map.merge(
          %{
            "id" => "run-1",
            "threadId" => "t1",
            "status" => "running",
            "ordinal" => 1,
            "providerInstanceId" => "codex",
            "rootNodeId" => "node-root",
            "activeAttemptId" => "attempt-1"
          },
          run_fields
        )

      {:ok, _} =
        HalC2.Streams.commit("t1", :thread, [
          {"run", "run-1", %{"s" => run}},
          {"run-attempt", "attempt-1",
           %{"s" => Map.merge(%{"id" => "attempt-1", "runId" => "run-1"}, attempt_fields)}}
        ])

      assert :ok = TurnWriter.abandon("t1", "run-1", "failed", "The runtime went")

      receive do
        {:turn, measurements, meta} -> {measurements, meta}
      after
        0 -> nil
      end
    end

    defp ago(ms),
      do: DateTime.utc_now() |> DateTime.add(-ms, :millisecond) |> DateTime.to_iso8601()

    test "an abandoned turn is counted from its attempt's start, with its model's family" do
      {%{duration: duration}, meta} =
        abandoned_turn_metric(
          %{"startedAt" => ago(600_000), "modelSelection" => %{"model" => "gpt-5.4"}},
          %{"startedAt" => ago(60_000)}
        )

      elapsed = System.convert_time_unit(duration, :native, :millisecond)
      assert elapsed >= 60_000 and elapsed < 120_000
      assert %{provider: "codex", model_family: "gpt", outcome: "failure"} = meta
    end

    test "an abandoned turn is counted from its run's start when its attempt has none" do
      {%{duration: duration}, _meta} =
        abandoned_turn_metric(%{"startedAt" => ago(60_000)}, %{})

      assert System.convert_time_unit(duration, :native, :millisecond) >= 60_000
    end

    test "an abandoned turn nothing says the start of is left out of the metric" do
      assert abandoned_turn_metric(%{}, %{}) == nil
    end
  end
end
