defmodule HalC2.Orchestration.HandoffTest do
  # A native fork's plan reads its source's stream (`streams/1`).
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.Handoff

  @header "Imported conversation history from the previous HAL-C2 orchestrator. Use it as context; do not repeat it unless the user asks."

  defp user(text), do: %{"type" => "user_message", "text" => text}
  defp assistant(text), do: %{"type" => "assistant_message", "text" => text}

  # Clients let a started thread change provider when its session says so.
  test "every provider's session says it takes a handoff from another provider" do
    for driver <- ["codex", "claudeAgent", "opencode", "cursor"] do
      session = HalC2.Orchestration.Entities.provider_session("s", "/w", "m", "t", driver, driver)
      assert session["capabilities"]["sessions"]["supportsProviderSwitchingViaHandoff"]
    end
  end

  test "a short imported conversation is kept whole, oldest first" do
    items = [user("hi"), %{"type" => "command_execution", "input" => "ls"}, assistant("hello")]
    assert Handoff.legacy_summary(items) == "#{@header}\n\nUser:\nhi\n\nAssistant:\nhello"
  end

  test "the newest messages win, and the first that does not fit keeps its end cut at a word" do
    words = fn prefix -> Enum.map_join(1..4_000, " ", &"#{prefix}#{&1}") end
    oldest = user("oldest message")
    older = user(words.("w"))
    newest = assistant(String.duplicate("n", 20_000))

    summary = Handoff.legacy_summary([oldest, older, newest])
    assert String.length(summary) <= 32_000
    refute summary =~ "oldest message"

    [@header, "User:\n... " <> kept, "Assistant:\n" <> reply] = String.split(summary, "\n\n")
    assert reply == String.duplicate("n", 20_000)
    # The kept end of the older message starts at a whole word and runs to its end.
    assert [first | _] = String.split(kept, " ")
    assert first =~ ~r/^w\d+$/
    assert String.ends_with?(older["text"], " " <> kept)
  end

  test "a message with no word break inside the budget is cut where the budget ends" do
    body = String.duplicate("x", 40_000)
    summary = Handoff.legacy_summary([user(body)])
    assert String.length(summary) == 32_000
    assert [@header, "User:\n... " <> kept] = String.split(summary, "\n\n")
    assert kept == String.duplicate("x", String.length(kept))
  end

  # Folds `{kind, entity}` pairs into a thread's state, one event each.
  defp state(entities) do
    entities
    |> Enum.with_index(1)
    |> Enum.reduce(HalC2.StreamState.new(), fn {{kind, entity}, seq}, state ->
      HalC2.StreamState.apply_event(state, %{
        seq: seq,
        kind: kind,
        entity: entity["id"],
        patch: %{"s" => entity}
      })
    end)
  end

  # A finished run: its request, a command when given, and its answer.
  defp turn(ordinal, request, answer, command \\ nil) do
    run = "run-#{ordinal}"
    at = fn step -> "2026-10-01T10:0#{ordinal}:0#{step}Z" end

    message = fn role, text, step ->
      {"message",
       %{"id" => "#{role}-#{ordinal}", "runId" => run, "role" => role, "text" => text}
       |> Map.put("createdAt", at.(step))}
    end

    [
      {"run", %{"id" => run, "ordinal" => ordinal, "status" => "completed"}},
      message.("user", request, 0),
      command &&
        {"turn-item",
         Map.merge(
           %{"id" => "command-#{ordinal}", "runId" => run, "type" => "command_execution"},
           Map.put(command, "startedAt", at.(1))
         )},
      message.("assistant", answer, 2)
    ]
    |> Enum.filter(& &1)
  end

  test "a running run counts only when asked, with the commands it has finished" do
    command = %{"input" => "mix test", "exitCode" => 0, "status" => "completed"}

    state =
      1
      |> turn("run the checks", "", command)
      |> Enum.map(fn
        {"run", run} -> {"run", %{run | "status" => "running"}}
        row -> row
      end)
      |> state()

    assert Handoff.transcript(state, 1_000_000) == nil

    assert Handoff.transcript(state, 1_000_000, 0, 8_000, running: true) =~
             "Command: mix test\nExit code: 0"
  end

  test "a command is handed over between its request and the answer, with how it ended" do
    command = %{
      "input" => "mix test",
      "status" => "failed",
      "exitCode" => 2,
      "output" => "1 failure\n"
    }

    running = %{"input" => "sleep 100", "status" => "running"}

    state =
      state(
        turn(1, "run the tests", "one test fails", command) ++
          [
            {"turn-item",
             %{"id" => "c", "runId" => "run-1", "type" => "command_execution"}
             |> Map.merge(running)}
          ]
      )

    assert Handoff.transcript(state, 2) ==
             "## Run 1\n\nUser: run the tests\n\nCommand: mix test\nExit code: 2\n1 failure\n\nAssistant: one test fails"
  end

  test "a command cut short by an interrupt is handed over as interrupted" do
    command = %{"input" => "mix test", "status" => "interrupted", "output" => "Compiling\n"}

    state =
      state(turn(1, "run the tests", "", command))
      |> HalC2.StreamState.apply_event(%{
        seq: 100,
        kind: "run",
        entity: "run-1",
        patch: %{"s" => %{"id" => "run-1", "ordinal" => 1, "status" => "interrupted"}}
      })

    assert Handoff.transcript(state, 2) ==
             "## Run 1 (interrupted)\n\nUser: run the tests\n\nCommand: mix test\nInterrupted before it finished\nCompiling"
  end

  # Found by the Claude session property: a refused `/compact` on an empty thread
  # handed "User: /compact" to the next model, so its `/compact` was not refused.
  test "a bare /compact or /logout is not handed over as conversation" do
    state =
      state(
        turn(1, "/compact", "") ++
          turn(2, " /LOGOUT ", "") ++
          [{"run", %{"id" => "run-1", "ordinal" => 1, "status" => "failed"}}]
      )

    assert Handoff.transcript(state, 3) == nil

    assert Handoff.transcript(state(turn(1, "/compact", "") ++ turn(2, "hi", "hello")), 3) ==
             "## Run 2\n\nUser: hi\n\nAssistant: hello"
  end

  # #3397: a new conversation was handed the history from before a native `/clear`, the
  # conversation the user had cleared.
  test "a handoff starts after the latest Claude /clear, not a Codex one or one rolled back" do
    on = fn rows, instance, status ->
      Enum.map(rows, fn
        {"run", run} ->
          {"run", Map.merge(run, %{"providerInstanceId" => instance, "status" => status})}

        row ->
          row
      end)
    end

    rows =
      on.(turn(1, "before the clear", "noted"), "claudeAgent", "completed") ++
        on.(turn(2, " /clear ", ""), "claudeAgent", "completed") ++
        on.(turn(3, "after the clear", "fresh"), "claudeAgent", "completed") ++
        on.(turn(4, "/clear", "a Codex reply"), "codex", "completed")

    transcript = Handoff.transcript(state(rows), 5)
    assert transcript =~ "User: after the clear"
    assert transcript =~ "User: /clear\n\nAssistant: a Codex reply"
    refute transcript =~ "before the clear"
    refute transcript =~ "## Run 2"

    # The PR writer reads the thread's work, which the `/clear` did not undo.
    assert Handoff.transcript(state(rows), 5, 0, 60_000, cleared: true) =~ "before the clear"

    # A revert past the `/clear` takes it back, and a failed one cleared nothing.
    for status <- ~w(rolled_back failed) do
      rows =
        List.update_at(
          rows,
          Enum.find_index(rows, &match?({"run", %{"ordinal" => 2}}, &1)),
          fn {"run", run} -> {"run", %{run | "status" => status}} end
        )

      assert Handoff.transcript(state(rows), 5) =~ "before the clear"
    end

    # A Claude instance of the settings' own clears too: its provider thread says so.
    work =
      on.(turn(1, "before the clear", "noted"), "claude-work", "completed") ++
        (turn(2, "/clear", "")
         |> on.("claude-work", "completed")
         |> Enum.map(fn
           {"run", run} -> {"run", Map.put(run, "providerThreadId", "pt-work")}
           row -> row
         end)) ++
        [{"provider-thread", %{"id" => "pt-work", "driver" => "claudeAgent"}}] ++
        turn(3, "after the clear", "fresh")

    refute Handoff.transcript(state(work), 4) =~ "before the clear"
  end

  # #3812: a fork's copied runs name a provider thread only the source has, so its `/clear`
  # was read from the account's name. The copy says which driver ran it.
  test "a copied /clear counts by the driver that ran it, not by the account's name" do
    copied = fn instance, driver ->
      for row <-
            turn(1, "before the clear", "noted") ++
              turn(2, "/clear", "") ++ turn(3, "after the clear", "fresh") do
        case row do
          {"run", run} ->
            {"run",
             run
             |> Map.merge(%{
               "providerInstanceId" => instance,
               "providerThreadId" => "the-source's"
             })
             |> Map.merge(driver)}

          row ->
            row
        end
      end
    end

    refute Handoff.transcript(state(copied.("claude-work", %{"driver" => "claudeAgent"})), 4) =~
             "before the clear"

    assert Handoff.transcript(state(copied.("claudeAgent", %{"driver" => "codex"})), 4) =~
             "before the clear"

    # A fork made before copies said so is read by the name, as it was then.
    refute Handoff.transcript(state(copied.("claudeAgent", %{})), 4) =~ "before the clear"
    assert Handoff.transcript(state(copied.("claude-work", %{})), 4) =~ "before the clear"
  end

  # Found by the Claude goal property: a refused `/goal resume` handed "User: /goal
  # resume" to the thread's next turn, which Claude then got wrapped in that history.
  test "a goal control is not handed over as conversation, a goal's objective is" do
    state =
      state(
        turn(1, "/goal resume", "") ++
          turn(2, "/goal", "Goal active: ship it") ++
          turn(3, "/goal Clear", "") ++ turn(4, "/goal ship it", "Working on it")
      )

    assert Handoff.transcript(state, 5) ==
             "## Run 2\n\nAssistant: Goal active: ship it\n\n## Run 4\n\nUser: /goal ship it\n\nAssistant: Working on it"
  end

  test "a message of only images is handed over as the prompt its provider read" do
    image = %{"id" => "a1", "name" => "shot.png", "type" => "image", "mimeType" => "image/png"}

    with_images =
      Enum.map(turn(1, "", "a button"), fn
        {"message", %{"role" => "user"} = message} ->
          {"message", Map.put(message, "attachments", [image])}

        row ->
          row
      end)

    assert Handoff.transcript(state(with_images), 2) ==
             "## Run 1\n\nUser: [User attached one or more files without additional text. Respond using the conversation context and the attached files.]\n\nAssistant: a button"

    # Asked for with ultrathink, its provider read that before the prompt.
    ultrathink =
      Enum.map(with_images, fn
        {"message", %{"role" => "user"} = message} ->
          {"message", %{message | "text" => "Ultrathink:"}}

        row ->
          row
      end)

    assert Handoff.transcript(state(ultrathink), 2) =~
             "User: Ultrathink:\n[User attached one or more files without additional text."

    # Words of its own are replayed as stored.
    worded =
      Enum.map(with_images, fn
        {"message", %{"role" => "user"} = message} -> {"message", %{message | "text" => "see"}}
        row -> row
      end)

    assert Handoff.transcript(state(worded), 2) =~ "User: see\n\nAssistant: a button"
  end

  test "a failed command with no exit code is handed over as failed" do
    command = %{"input" => "mix test", "status" => "failed", "output" => "1 failure\n"}

    assert Handoff.transcript(state(turn(1, "run the tests", "one fails", command)), 2) ==
             "## Run 1\n\nUser: run the tests\n\nCommand: mix test\nFailed\n1 failure\n\nAssistant: one fails"
  end

  test "long command output keeps its end" do
    output = String.duplicate("a", 3_000) <> "\n3 tests, 0 failures"

    command = %{
      "input" => "mix test",
      "status" => "completed",
      "exitCode" => 0,
      "output" => output
    }

    # What was said stays whole, however long.
    {asked, answered} = {String.duplicate("why?", 500), String.duplicate("so ", 500)}

    assert [_, "User: " <> ^asked, "Command: mix test\nExit code: 0\n" <> kept, said] =
             state(turn(1, asked, answered <> "it is", command))
             |> Handoff.transcript(2)
             |> String.split("\n\n")

    assert said == "Assistant: " <> answered <> "it is"
    assert String.length(kept) == 240
    assert String.starts_with?(kept, "... a")
    assert String.ends_with?(kept, "\n3 tests, 0 failures")

    # Output that fits goes whole.
    short = %{command | "output" => String.duplicate("a", 240)}
    whole = Handoff.transcript(state(turn(1, "run", "done", short)), 2)
    assert whole =~ "\nExit code: 0\n" <> short["output"] <> "\n\n"
  end

  test "a history too long keeps every request, the newest run whole, and condenses the oldest" do
    long = String.duplicate("x", 40_000)

    state =
      state(
        turn(1, "the original request", "first " <> long, %{
          "input" => "mix test",
          "status" => "failed",
          "exitCode" => 1
        }) ++
          turn(2, "second request", "second " <> long) ++
          turn(3, "newest request", "done", %{
            "input" => "ls",
            "status" => "completed",
            "exitCode" => 0
          })
      )

    transcript = Handoff.transcript(state, 4)
    assert String.length(transcript) <= 60_000

    assert [note, "## Run 1: condensed", "User: the original request", outcomes, final | rest] =
             String.split(transcript, "\n\n")

    assert note =~ "A run marked condensed keeps what the user said"
    assert outcomes == "Commands, as each last ended:\n- mix test: Exit code: 1"
    # The final answer keeps its start and end, with a mark where it was cut.
    assert "Assistant: first xxx" <> _ = final
    assert final =~ ~r/\[\.\.\. \d+ characters cut here \.\.\.\]/
    assert String.length(final) < 2_100

    assert rest == [
             "## Run 2",
             "User: second request",
             "Assistant: second " <> long,
             "## Run 3",
             "User: newest request",
             "Command: ls\nExit code: 0",
             "Assistant: done"
           ]
  end

  # A newest run whose one step was too long for its share once went request only, and
  # the older run took the room whole: its newest steps, counted as `-0`, were all of them.
  test "the newest run's one long answer goes before an older run's" do
    long = String.duplicate("x", 35_000)

    for {newest, kept} <- [{long, :whole}, {long <> long, :cut}] do
      state =
        state(
          turn(1, "Try three", "oldest-start " <> long) ++
            turn(2, "Try four", newest <> " newest-end")
        )

      transcript = Handoff.transcript(state, 3)
      assert String.length(transcript) <= 60_000

      assert [
               _note,
               "## Run 1: condensed",
               "User: Try three",
               "Assistant: oldest-start x" <> _ | rest
             ] =
               String.split(transcript, "\n\n")

      case kept do
        :whole ->
          assert rest == ["## Run 2", "User: Try four", "Assistant: #{newest} newest-end"]

        :cut ->
          assert ["## Run 2: newest steps only", "User: Try four", answer] = rest

          assert answer =~
                   ~r/\AAssistant: x+\n\[\.\.\. \d+ characters cut here \.\.\.\]\nx+ newest-end\z/

          # It takes what the older run does not need.
          assert String.length(answer) > 50_000
      end
    end
  end

  test "a history exactly its budget long is whole" do
    run = fn ordinal ->
      %{
        ordinal: ordinal,
        provider: nil,
        status: "completed",
        entries: [{:user, "User: hi"}],
        files: []
      }
    end

    whole = "## Run 1\n\nUser: hi\n\n## Run 2\n\nUser: hi"
    assert Handoff.history([run.(1), run.(2)], String.length(whole)) == whole
  end

  # proof/models/handoff_history.maude found it: what was said fitting whole with no room
  # left for the newest run's answer once went whole and hid it, where a smaller budget
  # cut what was said to show it.
  test "a bigger budget never hides the newest run's last step" do
    runs = [
      history_run(1, [{:user, "User: " <> String.duplicate("ask ", 1_000)}]),
      history_run(2, [
        {:user, "User: and now?"},
        {:assistant, "Assistant: " <> String.duplicate("done ", 600)}
      ])
    ]

    for max_chars <- 3_000..7_000//100 do
      history = Handoff.history(runs, max_chars)
      assert String.length(history) <= max_chars
      assert history =~ "Assistant: done", "hidden at #{max_chars}"
    end
  end

  # The property found this: a newest run's one step too short to cut could only be
  # shown with the run in full, its long notice whole, so a budget that kept an older
  # run hid it.
  test "a newest run's one short step is shown without its notices whole" do
    files = for n <- 1..10, do: %{"path" => "f#{n}", "kind" => "modified", "additions" => n}

    runs = [
      history_run(1, [{:user, "User: hi"}]),
      %{history_run(2, [{:user, "User: " <> String.duplicate("x", 725)}]) | files: files},
      history_run(3, [
        {:command, %{text: "Command: ls\nExit code: 0\nx", input: "ls", ended: "Exit code: 0"}},
        {:notice, %{text: "Notice: " <> String.duplicate("x", 347), line: "Notice: restarted"}}
      ])
    ]

    shown =
      for max_chars <- 0..2_000, do: (Handoff.history(runs, max_chars) || "") =~ "Command: ls\n"

    first = Enum.find_index(shown, & &1)
    assert first
    assert Enum.all?(Enum.drop(shown, first))
  end

  # The model found these too: in less room than the note that every run is left out
  # takes, there is no history; and a lone run cut to fit still says it is cut.
  test "a history too small for its note is none, and a lone cut run keeps its note" do
    runs = [history_run(1, [{:user, "User: " <> String.duplicate("ask ", 1_000)}])]
    note = "[This history is condensed to fit. Run 1 is left out.]"

    assert Handoff.history(runs, 0) == nil
    assert Handoff.history(runs, String.length(note) - 1) == nil
    assert Handoff.history(runs, 600) == note

    cut = Handoff.history(runs, 1_000)
    assert String.length(cut) <= 1_000

    assert "[This history is condensed to fit. What the user said is cut where it is marked.]" <>
             "\n\n## Run 1\n\nUser: ask" <> _ = cut
  end

  defp history_run(ordinal, entries),
    do: %{ordinal: ordinal, provider: nil, status: "completed", entries: entries, files: []}

  defp item(ordinal, id, fields),
    do: {"turn-item", Map.merge(%{"id" => id, "runId" => "run-#{ordinal}"}, fields)}

  test "a message the MC sent is a notice, and one another agent sent is said as theirs" do
    message = fn id, fields, at ->
      {"message",
       Map.merge(
         %{"id" => id, "runId" => "run-1", "role" => "user", "createdAt" => at},
         fields
       )}
    end

    state =
      state([
        {"run", %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}},
        message.("m1", %{"text" => "fix the build"}, "2026-10-01T10:00:00Z"),
        message.(
          "m2",
          %{
            "text" => "<delegated_task_result>green</delegated_task_result>",
            "notification" => %{"summary" => "A delegated task finished"}
          },
          "2026-10-01T10:00:01Z"
        ),
        message.(
          "m3",
          %{"text" => "the worker's report", "createdBy" => "agent", "senderThreadId" => "w"},
          "2026-10-01T10:00:02Z"
        )
      ])

    assert Handoff.transcript(state, 2) ==
             Enum.join(
               [
                 "## Run 1",
                 "User: fix the build",
                 "Notice: <delegated_task_result>green</delegated_task_result>",
                 "Sent by another agent: the worker's report"
               ],
               "\n\n"
             )
  end

  # Upstream #32702: a quote reached the next agent as its raw link.
  test "a quote of an earlier reply is handed over as the words it quotes and the comment" do
    query =
      URI.encode_query(
        text: "Cache keys include the tenant.",
        start: 12,
        end: 42,
        prefix: "",
        suffix: "",
        comment: "Too slow?"
      )

    quoted = "Can we fix this? [Assistant quote](hal-c2-citation://v1/env/thread/msg?#{query})"
    read = "Can we fix this? Cache keys include the tenant.\nComment: Too slow?"

    state =
      state([
        {"run", %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}},
        {"message",
         %{
           "id" => "m1",
           "runId" => "run-1",
           "role" => "user",
           "text" => quoted,
           "createdAt" => "2026-10-01T10:00:00Z"
         }}
      ])

    assert Handoff.transcript(state, 2) == "## Run 1\n\nUser: #{read}"
    assert Handoff.legacy_summary([user(quoted)]) == "#{@header}\n\nUser:\n#{read}"
  end

  # #3378: files, terminal excerpts and PR comments reached the next agent as raw links.
  test "a message's references are handed over as their markers and what they captured" do
    long = String.duplicate("e", 5_000)

    context = %{
      "version" => 1,
      "records" => [
        %{
          "contextId" => "ctx_t",
          "kind" => "terminal",
          "terminalLabel" => "Build",
          "lineStart" => 3,
          "lineEnd" => 3,
          "text" => "error: cart total"
        },
        %{
          "contextId" => "ctx_r",
          "kind" => "review-comment",
          "filePath" => "cart.ex",
          "rangeLabel" => "L4",
          "startIndex" => 4,
          "endIndex" => 4,
          "sectionTitle" => "total",
          "text" => long
        }
      ]
    }

    text =
      "Why [Build](hal-c2-context://v1/terminal/ctx_t) and [L4](hal-c2-context://v1/review-comment/ctx_r)?"

    message = %{"role" => "user", "text" => text, "context" => context}

    state =
      state([
        {"run", %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}},
        {"message", Map.merge(message, %{"id" => "m1", "runId" => "run-1"})}
      ])

    transcript = Handoff.transcript(state, 2)
    legacy = Handoff.legacy_summary([Map.put(message, "type", "user_message")])

    for handed <- [transcript, legacy] do
      refute handed =~ "hal-c2-context:"
      assert handed =~ "Why [Terminal: Build; ref=ctx_t] and [Review comment: L4; ref=ctx_r]?"

      assert handed =~
               ~s(<context kind="terminal" id="ctx_t">\nterminal: Build\n3 | error: cart total\n</context>)

      # The comment's 5,000 characters are cut to a share, and say so.
      assert [_, comment] = String.split(handed, ~s(<context kind="review-comment" id="ctx_r">\n))
      assert comment =~ ~r/\[\.\.\. \d+ characters cut here \.\.\.\]/
      assert String.length(comment) < 2_200
    end
  end

  # #3406's review: an earlier install's import keeps a record by its identity alone, and
  # the payload of one without what its kind reads raised, so the thread could not go on.
  test "a damaged record is handed over as unavailable, with the rest of the message" do
    damaged = [
      {"image", %{"name" => %{}}},
      {"file", %{"sizeBytes" => [%{}]}},
      {"terminal", %{"terminalLabel" => "Build"}},
      {"element", %{"htmlPreview" => %{}}},
      {"preview-annotation", %{"elements" => ["div"]}},
      {"review-comment", %{"text" => 3}},
      {"mention", %{"path" => %{}}},
      {"skill", %{"name" => [%{}]}},
      {"thread", %{"title" => %{}}}
    ]

    good = %{"contextId" => "ctx_m", "kind" => "mention", "path" => "lib/cart.ex"}

    for {kind, fields} <- damaged do
      record = Map.merge(%{"version" => 1, "contextId" => "ctx_d", "kind" => kind}, fields)

      message = %{
        "role" => "user",
        "text" =>
          "Why [D](hal-c2-context://v1/#{kind}/ctx_d) in [cart](hal-c2-context://v1/mention/ctx_m)?",
        "context" => %{"version" => 1, "records" => [record, good]}
      }

      state =
        state([
          {"run", %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}},
          {"message", Map.merge(message, %{"id" => "m1", "runId" => "run-1"})}
        ])

      for handed <- [
            Handoff.transcript(state, 2),
            Handoff.legacy_summary([Map.put(message, "type", "user_message")])
          ] do
        assert handed =~ "; ref=ctx_d] in [Mention: cart; ref=ctx_m]?", kind
        assert handed =~ ~s(<context kind="#{kind}" id="ctx_d" unavailable="true"/>), kind
        assert handed =~ ~s(<context kind="mention" id="ctx_m">\npath: lib/cart.ex\n</context>)
      end
    end
  end

  # #3406's review: the PR description writer was handed what a message's references
  # captured, and its words are published.
  test "the PR writer's transcript has a reference's marker without what it captured" do
    record = %{
      "contextId" => "ctx_t",
      "kind" => "terminal",
      "terminalLabel" => "Build",
      "lineStart" => 3,
      "lineEnd" => 3,
      "text" => "AWS_SECRET=hunter2"
    }

    message = %{
      "role" => "user",
      "text" => "Fix [Build](hal-c2-context://v1/terminal/ctx_t)",
      "context" => %{"version" => 1, "records" => [record]}
    }

    state =
      state([
        {"run", %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}},
        {"message", Map.merge(message, %{"id" => "m1", "runId" => "run-1"})}
      ])

    assert Handoff.transcript(state, 2) =~ "AWS_SECRET=hunter2"

    bare = Handoff.transcript(state, 2, 0, 60_000, running: true, captured: false)
    assert bare =~ "User: Fix [Terminal: Build; ref=ctx_t]"
    refute bare =~ "hunter2"
    refute bare =~ "<hal_c2_context"
  end

  test "an imported message too long with its references keeps its words, never only them" do
    long = String.duplicate("log line\n", 1_000)

    context = %{
      "version" => 1,
      "records" =>
        for n <- 1..20 do
          %{
            "contextId" => "ctx_#{n}",
            "kind" => "terminal",
            "terminalLabel" => "Build #{n}",
            "lineStart" => 1,
            "lineEnd" => 1_000,
            "text" => long
          }
        end
    }

    links = Enum.map_join(1..20, " ", &"[B#{&1}](hal-c2-context://v1/terminal/ctx_#{&1})")

    message = %{
      "type" => "user_message",
      "text" => "Why did these fail? " <> links,
      "context" => context
    }

    summary = Handoff.legacy_summary([message])
    assert String.length(summary) <= 32_000
    assert summary =~ "User:\nWhy did these fail? [Terminal: B1; ref=ctx_1]"
    assert summary =~ "[Its references did not fit.]"
    refute summary =~ "<hal_c2_context"
  end

  # #3406's review: the words were told from the references by the envelope's opening in
  # the rendered text, so a message that quoted one was cut there and said its
  # references did not fit.
  test "an imported message too long that holds an envelope's opening keeps its words" do
    pasted = "An earlier handoff:\n\n<hal_c2_context version=\"1\">\n"
    text = pasted <> String.duplicate("word ", 7_000) <> "the end"

    summary = Handoff.legacy_summary([%{"type" => "user_message", "text" => text}])

    assert String.length(summary) <= 32_000
    assert String.ends_with?(summary, "word the end")
    assert summary =~ "User:\n... word"
    refute summary =~ "did not fit"
  end

  test "the user's answers to the agent's questions are handed over with what was asked" do
    state =
      state(
        turn(1, "pick a database", "using postgres") ++
          [
            item(1, "ask", %{
              "type" => "user_input_request",
              "startedAt" => "2026-10-01T10:01:01Z",
              "questions" => [
                %{"id" => "q1", "question" => "Which database?"},
                %{"id" => "q2", "question" => "Which regions?"}
              ],
              "questionAnswer" => %{"answers" => %{"q2" => ["eu", "us"], "q1" => "postgres"}}
            })
          ]
      )

    assert Handoff.transcript(state, 2) ==
             Enum.join(
               [
                 "## Run 1",
                 "User: pick a database",
                 "Asked: Which database?\nAnswered: postgres\nAsked: Which regions?\nAnswered: eu, us",
                 "Assistant: using postgres"
               ],
               "\n\n"
             )
  end

  test "the files a run changed are handed over after it" do
    files =
      for n <- 1..12,
          do: %{
            "path" => "lib/f#{n}.ex",
            "kind" => if(n == 1, do: "added", else: "modified"),
            "additions" => n,
            "deletions" => 0
          }

    state =
      state(
        turn(1, "refactor", "done") ++
          [
            item(1, "cp", %{
              "type" => "checkpoint",
              "files" => files,
              "completedAt" => "2026-10-01T10:01:09Z"
            })
          ]
      )

    assert [_, _, _, "Files changed: lib/f1.ex (added) +1 -0, lib/f2.ex +2 -0" <> rest] =
             String.split(Handoff.transcript(state, 2), "\n\n")

    assert String.ends_with?(rest, "lib/f10.ex +10 -0 and 2 more")
  end

  test "a change reported with an empty list of changes is handed over by its file's name" do
    change = fn id, name, extra ->
      item(
        1,
        id,
        Map.merge(%{"type" => "file_change", "status" => "completed", "fileName" => name}, extra)
      )
    end

    checkpoint =
      item(1, "cp", %{
        "type" => "checkpoint",
        "files" => [%{"path" => "lib/a.ex", "additions" => 2, "deletions" => 1}]
      })

    reported = [
      change.("f1", "report.md", %{"changes" => []}),
      change.("f2", "./report.md", %{}),
      change.("f9", "/work/app/report.md", %{}),
      # The checkpoint found these, whichever way the agent named them.
      change.("f3", "/work/app/lib/a.ex", %{"changes" => []}),
      change.("f4", "lib/a.ex", %{}),
      change.("f7", "./lib/a.ex", %{}),
      # Another file, whose path only ends like one of them.
      change.("f8", "docs/lib/a.ex", %{}),
      change.("f10", "/work/app/docs/lib/a.ex", %{}),
      change.("f11", "/work/other/lib/a.ex", %{}),
      # Not one that failed, nor one whose list the checkpoint answers for.
      change.("f5", "failed.md", %{"changes" => [], "status" => "failed"}),
      change.("f6", "undone.md", %{"changes" => [%{"path" => "undone.md"}]})
    ]

    scope = {"checkpoint-scope", %{"id" => "scope", "cwd" => "/work/app"}}

    files = fn items ->
      state([scope | turn(1, "write it", "done")] ++ items)
      |> Handoff.transcript(2)
      |> String.split("\n\n")
      |> List.last()
    end

    assert files.(reported ++ [checkpoint]) ==
             "Files changed: lib/a.ex +2 -1, report.md, docs/lib/a.ex, /work/other/lib/a.ex"

    assert files.([hd(reported)]) == "Files changed: report.md"
  end

  # The source of a fork at run 1, with run 2 after it on one provider thread.
  # `first` is run 1's native turn id (nil: none was recorded; :gone: its
  # provider turn is not recorded at all).
  defp fork_source(first) do
    turn = fn ordinal, native ->
      {"provider-turn",
       %{
         "id" => "pturn-#{ordinal}",
         "providerThreadId" => "pthread-1",
         "runAttemptId" => "attempt-#{ordinal}",
         "nativeTurnRef" => %{"driver" => "x", "nativeId" => native},
         "ordinal" => ordinal,
         "status" => "completed"
       }}
    end

    state(
      [
        {"run-attempt", %{"id" => "attempt-1", "runId" => "run-1"}},
        {"run-attempt", %{"id" => "attempt-2", "runId" => "run-2"}},
        if(first == :gone, do: nil, else: turn.(1, first)),
        turn.(2, "native-2")
      ]
      |> Enum.filter(& &1)
    )
  end

  @point %{
    "runId" => "run-1",
    "providerThreadRef" => %{"driver" => "x", "nativeId" => "native-thread-1"}
  }

  test "a native fork cuts after the recorded turn" do
    assert Handoff.fork_boundary(fork_source("native-1"), @point, "codex") ==
             {:native, "native-1"}

    assert Handoff.fork_boundary(fork_source("native-1"), @point, "claudeAgent") ==
             {:native, "native-1"}
  end

  test "a fork point whose turn is not recorded cannot be honoured" do
    assert {:error, message} = Handoff.fork_boundary(fork_source(:gone), @point, "codex")
    assert message =~ "Cannot fork Codex thread from that turn"
  end

  test "Codex trims the turns after a fork point it kept no reference for" do
    assert Handoff.fork_boundary(fork_source(nil), @point, "codex") == {:trim, 1, "native-2"}
  end

  test "Claude cannot fork from a turn with no recorded message position" do
    assert {:error, message} = Handoff.fork_boundary(fork_source(nil), @point, "claudeAgent")
    assert message =~ "no message position was recorded"
    # A synthetic turn id is no position either.
    assert {:error, _} = Handoff.fork_boundary(fork_source("turn:1"), @point, "claudeAgent")
  end

  test "turns of runs rolled back since are not after the boundary" do
    source =
      HalC2.StreamState.apply_event(fork_source(nil), %{
        seq: 100,
        kind: "run",
        entity: "run-2",
        patch: %{"s" => %{"id" => "run-2", "ordinal" => 2, "status" => "rolled_back"}}
      })

    assert Handoff.fork_boundary(source, @point, "codex") == {:trim, 0, nil}
    assert Handoff.fork_boundary(source, @point, "claudeAgent") == {:trim, 0, nil}
  end

  # #2511: the cut named run 2's message, which the undo had taken out of the session.
  test "a Pi or OpenCode fork does not cut at a turn the source rolled back" do
    source = fork_source("native-1")
    assert %{before: "native-2"} = Handoff.next_turn(source, %{"nativeId" => "native-1"})

    source =
      HalC2.StreamState.apply_event(source, %{
        seq: 100,
        kind: "run",
        entity: "run-2",
        patch: %{"s" => %{"id" => "run-2", "ordinal" => 2, "status" => "rolled_back"}}
      })

    assert %{before: nil} = Handoff.next_turn(source, %{"nativeId" => "native-1"})
  end

  test "no recorded provider turns at all is unknown, not an error" do
    assert Handoff.fork_boundary(state([]), @point, "codex") == :unknown
  end

  test "the note that messages were left out counts against the budget" do
    # The two runs whole, with their headings and the blank lines between their five
    # parts, are one character over 60,000; condensed, they must fit with the note.
    fixed =
      String.length(
        "## Run 1" <>
          "User: first" <> "Assistant: " <> "## Run 2" <> "User: second" <> "Assistant: "
      ) + 100 + 5 * 2

    answer = String.duplicate("y", 60_001 - fixed)

    state = state(turn(1, "first", String.duplicate("x", 100)) ++ turn(2, "second", answer))

    assert "[This history is condensed to fit." <> _ = transcript = Handoff.transcript(state, 3)
    assert String.length(transcript) <= 60_000
  end

  # A thread a restart left a note on, about the background work its last turn left.
  defp noted do
    state([
      {"thread", %{"id" => "t", "restartNote" => "The server stopped and ended `npm run dev`."}},
      {"provider-thread",
       %{"id" => "pt", "nativeThreadRef" => %{"driver" => "claudeAgent", "nativeId" => "n"}}}
    ])
  end

  defp plan(state, message, run \\ "run-2") do
    ids = %{
      driver: "claudeAgent",
      run: run,
      message: message,
      thread: "t",
      provider_thread: "pt"
    }

    Handoff.plan(
      state,
      HalC2.StreamState.get(state, "provider-thread")["pt"],
      ids,
      2,
      "2026-10-01T10:02:00Z",
      %{text: "", attachments: []}
    )
  end

  # The run takes the note: the thread drops it once the provider confirms the run.
  defp takes_note?(state, changes) do
    state = applied(state, changes)
    ids = %{run: "run-2", thread: "t", provider_thread: "pt"}
    state = applied(state, HalC2.Orchestration.TurnWriter.confirmed(state, ids))
    HalC2.StreamState.get(state, "thread")["t"] == %{"id" => "t"}
  end

  defp applied(state, changes) do
    for {kind, id, patch} <- changes, reduce: state do
      state ->
        event = %{seq: state.seq + 1, kind: kind, entity: id, patch: patch}
        HalC2.StreamState.apply_event(state, event)
    end
  end

  # A provider may never take the run's prompt: it could not be started, or never
  # started a turn for it.
  test "a restart's note is said again until the provider confirms a run that carried it" do
    first = plan(noted(), "message:user-2", "run-2")
    state = applied(noted(), first.changes)

    again = plan(state, "message:user-3", "run-3")
    assert again.context =~ "<server_restart>\nThe server stopped and ended `npm run dev`."
    state = applied(state, again.changes)

    # The run before confirming late is not this one's.
    ids = %{run: "run-2", thread: "t", provider_thread: "pt"}
    assert HalC2.Orchestration.TurnWriter.confirmed(state, ids) == []

    confirmed = HalC2.Orchestration.TurnWriter.confirmed(state, %{ids | run: "run-3"})
    after_it = plan(applied(state, confirmed), "message:user-4", "run-4")
    refute (after_it.context || "") =~ "<server_restart>"
  end

  test "the user's next turn after a restart hears its note, and takes it" do
    plan = plan(noted(), "message:user-2")
    assert plan.context =~ "<server_restart>\nThe server stopped and ended `npm run dev`."
    assert takes_note?(noted(), plan.changes)
  end

  # The continuation says what the restart ended itself; one never sent leaves the note.
  test "the restart's own continuation takes its note without repeating it" do
    plan = plan(noted(), "message:restart-continuation:run-1")
    refute (plan.context || "") =~ "<server_restart>"
    assert takes_note?(noted(), plan.changes)
  end

  # As the user sends one, or with `scheduled?: true` as a scheduled task's prompt.
  defp fresh_session(state, message \\ %{}) do
    ids = %{
      driver: "claudeAgent",
      run: "run-2",
      message: "message:user-2",
      thread: "t",
      provider_thread: "pt"
    }

    Handoff.fresh_session(
      state,
      HalC2.StreamState.get(state, "provider-thread")["pt"],
      ids,
      2,
      "2026-10-01T10:02:00Z",
      Map.merge(%{text: "", attachments: []}, message)
    )
  end

  defp native_thread,
    do:
      {"provider-thread",
       %{"id" => "pt", "nativeThreadRef" => %{"driver" => "claudeAgent", "nativeId" => "n"}}}

  test "a fresh session starts a new conversation holding none of the thread" do
    state = state(turn(1, "first", "answer") ++ [{"thread", %{"id" => "t"}}, native_thread()])
    plan = fresh_session(state)

    assert plan.new_conversation
    assert plan.context == nil
    refute plan.handed_history
    assert plan.changes == []
  end

  # The run starts from either plan, and reads every field of it (`hold` once went missing).
  test "a fresh session plans every field a run's plan has" do
    state = state(turn(1, "first", "answer") ++ [{"thread", %{"id" => "t"}}, native_thread()])
    fresh = fresh_session(state)

    assert Enum.sort(Map.keys(fresh)) ==
             Enum.sort([:fresh_session | Map.keys(plan(state, "message:user-2"))])

    refute fresh.hold
  end

  defp moved_thread do
    state([
      {"thread", %{"id" => "t", "arrived" => %{"from" => "/old", "to" => "/new"}}},
      native_thread()
    ])
  end

  # A scheduled task's later runs are all fresh sessions too, and would never take them.
  test "a scheduled fresh session after a restart or a move takes its note as any run does" do
    assert takes_note?(noted(), fresh_session(noted(), %{scheduled?: true}).changes)

    plan = fresh_session(moved_thread(), %{scheduled?: true})
    assert plan.context =~ "is now at /new"
    refute plan[:fresh_session]
    assert Enum.any?(plan.changes, &match?({"thread", "t", %{"u" => ["arrived"]}}, &1))
  end

  # They are about what the conversation it leaves was told, and must not come later.
  test "a fresh session someone sent settles the thread's notes without telling them" do
    plan = fresh_session(noted())
    assert %{context: nil, new_conversation: true, refusal: nil, fresh_session: true} = plan
    assert takes_note?(noted(), plan.changes)

    plan = fresh_session(moved_thread())
    assert %{context: nil, refusal: nil, fresh_session: true} = plan
    assert Enum.any?(plan.changes, &match?({"thread", "t", %{"u" => ["arrived"]}}, &1))
  end

  describe "what a provider thread missed" do
    # Runs alternate between the provider thread "pt" and another, "po": `{ordinal,
    # provider thread, status, request, extra run fields}`, each answered when completed.
    defp runs(specs) do
      for {ordinal, owner, status, request, extra} <- specs,
          {kind, entity} <- turn(ordinal, request, "answer #{ordinal}"),
          kind != "message" or entity["role"] == "user" or status == "completed" do
        if kind == "run",
          do:
            {kind,
             Map.merge(entity, %{"providerThreadId" => owner, "status" => status})
             |> Map.merge(extra)},
          else: {kind, entity}
      end
    end

    defp provider_thread(fields),
      do:
        {"provider-thread",
         Map.merge(
           %{
             "id" => "pt",
             "nativeThreadRef" => %{"driver" => "claudeAgent", "nativeId" => "n"}
           },
           fields
         )}

    defp plan_run(state, ordinal, owner \\ "pt") do
      ids = %{driver: "claudeAgent", run: "run-#{ordinal}", thread: "t", provider_thread: owner}

      Handoff.plan(
        state,
        HalC2.StreamState.get(state, "provider-thread")[owner],
        ids,
        ordinal,
        "2026-10-01T10:09:00Z",
        %{text: "next", attachments: []}
      )
    end

    # The memory plugin goes on distrusting a conversation that took in outside content
    # (`"handedHistory"`, `HalC2.Plugins.Kinds`).
    test "a plan says whether its conversation is handed the thread's earlier one" do
      other = [{1, "po", "completed", "one", %{}}]
      own = provider_thread(%{"firstRunOrdinal" => 2, "lastRunOrdinal" => 2})
      lost = provider_thread(%{"firstRunOrdinal" => 1, "nativeThreadRef" => nil})
      mine = {1, "pt", "completed", "one", %{}}

      # Another provider's first run in the thread, and one whose conversation is lost.
      assert %{handed_history: true, context: "" <> _} = plan_run(state(runs(other)), 2)
      assert %{handed_history: true} = plan_run(state(runs([mine]) ++ [lost]), 2)

      # Its own conversation goes on, with what another provider's run added to it or not.
      going_on = other ++ [{2, "pt", "completed", "two", %{}}]
      assert %{handed_history: false} = plan_run(state(runs(going_on) ++ [own]), 3)

      delta = going_on ++ [{3, "po", "completed", "three", %{}}]
      assert %{handed_history: false, context: text} = plan_run(state(runs(delta) ++ [own]), 4)
      assert text =~ "User: three"

      # A thread's first run has nothing before it.
      assert %{handed_history: false} = plan_run(state([{"thread", %{"id" => "t"}}]), 1)

      # A fork goes on with its source, also when the source's turns left no text to copy.
      silent = {"run", %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}}

      forked =
        {"context-transfer",
         %{
           "id" => "transfer",
           "type" => "fork",
           "status" => "pending",
           "sourceThreadId" => "source",
           "sourcePoint" => %{"runId" => "run-1"}
         }}

      assert %{handed_history: true, fork: nil, context: nil} =
               plan_run(state([silent, forked]), 2)

      assert %{handed_history: false} = plan_run(state([silent]), 2)
    end

    defp marks(plan),
      do: for({"turn-item", _, %{"s" => %{"type" => "handoff"} = m}} <- plan.changes, do: m)

    defp on(instance, model),
      do: %{"modelSelection" => %{"instanceId" => instance, "model" => model, "options" => []}}

    test "a run handed the thread's history is marked so once, above its message" do
      other = [
        {1, "po", "completed", "one", on("codex", "gpt-5.4")},
        {2, "po", "completed", "two", on("codex", "gpt-5.4")}
      ]

      # The message was shown while its workspace was prepared.
      shown =
        {"turn-item", %{"id" => "turn-item:user:m-3", "ordinal" => 7, "type" => "user_message"}}

      thread = state(runs(other) ++ [shown])

      ids = %{
        driver: "claudeAgent",
        run: "run-3",
        thread: "t",
        provider_thread: "pt",
        message: "m-3"
      }

      message = %{text: "next", attachments: [], model: "opus"}
      plan = Handoff.plan(thread, nil, ids, 3, "2026-10-01T10:09:00Z", message)

      assert [
               %{
                 "id" => "turn-item:handoff:run-3",
                 "runId" => "run-3",
                 "ordinal" => 7,
                 "status" => "completed",
                 "contextHandoffId" => "context-handoff:run-3",
                 "strategy" => "full_thread_summary",
                 "fromProviderThreadIds" => ["po"],
                 "toProviderThreadId" => "pt",
                 "fromProviderInstanceIds" => ["codex"],
                 "fromModelSelections" => [%{"instanceId" => "codex", "model" => "gpt-5.4"}],
                 "toProviderInstanceId" => "claudeAgent",
                 "toModel" => "opus"
               } = mark
             ] = marks(plan)

      refute Map.has_key?(mark, "summary")
      # Of two items in one place, clients show the one whose id is lower first.
      assert mark["id"] < "turn-item:user:m-3"
    end

    test "a run that goes on is marked for what other agents ran, not for its own unread message" do
      mine = {1, "pt", "completed", "one", on("claudeAgent", "opus")}
      own = provider_thread(%{"firstRunOrdinal" => 1, "lastRunOrdinal" => 1})
      theirs = {2, "po", "completed", "two", on("codex", "gpt-5.4")}

      assert [%{"strategy" => "delta_since_target_last_seen"} = mark] =
               marks(plan_run(state(runs([mine, theirs]) ++ [own]), 3))

      assert mark["fromModelSelections"] == [%{"instanceId" => "codex", "model" => "gpt-5.4"}]

      failed = {2, "pt", "failed", "two", on("claudeAgent", "opus")}
      assert %{context: "" <> _} = plan = plan_run(state(runs([mine, failed]) ++ [own]), 3)
      assert marks(plan) == []
      assert marks(plan_run(state(runs([mine]) ++ [own]), 2)) == []
      assert marks(plan_run(state([{"thread", %{"id" => "t"}}]), 1)) == []
    end

    # A wake's turn is the provider thread's own: it answered it itself.
    test "a delta leaves out the provider thread's own completed runs between the ones it missed" do
      state =
        state(
          runs([
            {1, "pt", "completed", "one", %{}},
            {2, "po", "completed", "two", %{}},
            {3, "pt", "completed", "woke", %{}},
            {4, "po", "completed", "four", %{}}
          ]) ++ [provider_thread(%{"lastRunOrdinal" => 1})]
        )

      plan = plan_run(state, 5)
      assert plan.context =~ "User: two"
      assert plan.context =~ "User: four"
      refute plan.context =~ "woke"
      refute plan.new_conversation
      assert plan.unconfirmed_since == 1
    end

    test "a run refused before it reached a provider is in no handoff" do
      state =
        state(
          runs([
            {1, "pt", "completed", "one", %{}},
            {2, "po", "failed", "refused", %{"refused" => true}},
            {3, "po", "completed", "three", %{}}
          ]) ++ [provider_thread(%{"lastRunOrdinal" => 1})]
        )

      plan = plan_run(state, 4)
      assert plan.context =~ "User: three"
      refute plan.context =~ "refused"
      refute Handoff.transcript(state, 4) =~ "refused"
    end

    # A thread imported from T3 Code can hold a run its provider cancelled halfway
    # (Upstream #34016). One cancelled in the queue never reached an agent.
    test "a run cancelled after it started is handed over, one cancelled before is not" do
      started = %{"startedAt" => "2026-10-01T10:02:00Z"}

      rows =
        runs([
          {1, "pt", "completed", "one", %{}},
          {2, "po", "cancelled", "cut short", started},
          {3, "po", "cancelled", "never sent", %{}}
        ]) ++
          [
            {"message",
             %{
               "id" => "half-2",
               "runId" => "run-2",
               "role" => "assistant",
               "text" => "half of it",
               "createdAt" => "2026-10-01T10:02:05Z"
             }}
          ]

      back = plan_run(state(rows ++ [provider_thread(%{"lastRunOrdinal" => 1})]), 4)
      new = plan_run(state(rows), 4)

      for plan <- [back, new] do
        assert plan.context =~ "(cancelled)\n\nUser: cut short\n\nAssistant: half of it"
        refute plan.context =~ "never sent"
      end

      refute back.new_conversation
      refute back.context =~ "User: one"
      # The timeline says which provider thread the history came from.
      assert [%{"strategy" => "full_thread_summary", "fromProviderThreadIds" => from}] =
               for({"context-handoff", _, %{"s" => handoff}} <- new.changes, do: handoff)

      assert "po" in from
    end

    # hal-c2#4060. Every runtime but Claude's leaves the place at the run that never went.
    @unsent %{"unsent" => true, "startedAt" => "2026-10-01T10:02:00Z"}

    for status <- ~w(interrupted failed) do
      test "a run #{status} before its agent got its message goes along with the next, once" do
        ended = [
          {1, "pt", "completed", "one", %{}},
          {2, "pt", unquote(status), "never read", @unsent}
        ]

        state = state(runs(ended) ++ [provider_thread(%{"lastRunOrdinal" => 2})])
        plan = plan_run(state, 3)
        assert plan.context =~ "User: never read"
        refute plan.context =~ "User: one"
        refute plan.new_conversation
        assert plan.unconfirmed_since == 1

        # Run 3 took it along: run 4 on the same agent is not told again.
        told = ended ++ [{3, "pt", "completed", "three", %{}}]
        after_it = state(runs(told) ++ [provider_thread(%{"lastRunOrdinal" => 3})])
        assert plan_run(after_it, 4).context == nil
      end
    end

    # hal-c2#4185: what a failed run was asked may reach the agent some other way.
    test "a failed run's message that is asked or told again is not handed over besides" do
      again = Map.put(@unsent, "askedAgainByRunId", "run-3")
      news = %{"delegatedCompletion" => %{"taskIds" => ["task"]}}

      for {extra, message, third, told?} <- [
            {again, %{}, %{}, false},
            # The run that asked again was refused, so it asked nobody.
            {again, %{}, %{"refused" => true}, true},
            {@unsent, news, %{}, true},
            {Map.put(@unsent, "newsOwed", true), news, %{}, false},
            {@unsent, %{"providerWake" => true}, %{}, false}
          ] do
        rows =
          for {kind, entity} <-
                runs([
                  {1, "pt", "completed", "one", %{}},
                  {2, "pt", "failed", "never read", Map.put(extra, "userMessageId", "user-2")},
                  {3, "pt", "failed", "three", Map.merge(@unsent, third)}
                ]) do
            if kind == "message" and entity["runId"] == "run-2",
              do: {kind, Map.merge(entity, message)},
              else: {kind, entity}
          end

        state = state(rows ++ [provider_thread(%{"lastRunOrdinal" => 3})])
        context = plan_run(state, 4).context || ""
        assert {extra, message, context =~ "never read"} == {extra, message, told?}
      end
    end

    test "several runs in a row that never reached their agent all go along" do
      state =
        state(
          runs([
            {1, "pt", "completed", "one", %{}},
            {2, "pt", "failed", "first unread", @unsent},
            {3, "pt", "interrupted", "second unread", @unsent}
          ]) ++
            [
              # Run 3 handed run 2 over, which went nowhere either.
              provider_thread(%{
                "lastRunOrdinal" => 3,
                "unconfirmedRunId" => "run-3",
                "unconfirmedSince" => 1
              })
            ]
        )

      plan = plan_run(state, 4)
      refute plan.new_conversation
      assert plan.context =~ "User: first unread"
      assert plan.context =~ "User: second unread"
      refute plan.context =~ "User: one"
    end

    # The message alone would have gone on in it too: the provider makes room by compacting.
    test "a full conversation is not left for a message its agent never got" do
      began = %{"startedAt" => "2026-10-01T10:00:00Z", "sentTokens" => 10}
      ran = for n <- 1..3, do: {n, "pt", "completed", "run #{n}.", began}
      own = provider_thread(%{"lastRunOrdinal" => 4})
      unread = fn text -> {4, "pt", "interrupted", text, @unsent} end

      # Three turns nobody reported on fill the window that is assumed.
      plan = plan_run(state(runs(ran ++ [unread.("never read")]) ++ [own]), 5)
      refute plan.new_conversation
      assert {plan.refusal, times(plan, ["run 3.", "never read"])} == {nil, [0, 1]}

      # What another agent did since still needs its room.
      other = {5, "po", "completed", "run 5.", began}
      plan = plan_run(state(runs(ran ++ [unread.("never read"), other]) ++ [own]), 6)
      assert plan.new_conversation
      assert times(plan, ["run 3.", "never read", "run 5."]) == [1, 1, 1]
    end

    test "a run that ended once its agent had read it is not said again" do
      for status <- ~w(interrupted failed),
          extra <- [%{"startedAt" => "2026-10-01T10:02:00Z"}, %{"sentTokens" => 10}] do
        state =
          state(
            runs([
              {1, "pt", "completed", "one", %{}},
              {2, "pt", status, "read", extra}
            ]) ++ [provider_thread(%{"lastRunOrdinal" => 2, "driver" => "codex"})]
          )

        assert plan_run(state, 3).context == nil
      end
    end

    # What an MC before the field recorded: the runtimes that write a run's start before
    # they send its prompt prove it with a run that has none. Codex writes it after.
    test "an earlier MC's run without a start went nowhere, but for a Codex one" do
      for status <- ~w(interrupted failed),
          {driver, told?} <- [{"claudeAgent", true}, {"pi", true}, {"codex", false}] do
        state =
          state(
            runs([
              {1, "pt", "completed", "one", %{}},
              {2, "pt", status, "maybe read", %{"startedAt" => nil}}
            ]) ++ [provider_thread(%{"lastRunOrdinal" => 2, "driver" => driver})]
          )

        context = plan_run(state, 3).context || ""
        assert {status, driver, context =~ "maybe read"} == {status, driver, told?}
      end
    end

    test "a message its agent never got is handed over saying how its run ended" do
      request = fn stop? ->
        {"turn-item",
         %{
           "id" => "turn-item:run:run-2:signal:interrupt-request",
           "runId" => "run-2",
           "ordinal" => 0,
           "type" => "run_interrupt_request",
           "stopDelegated" => stop?
         }}
      end

      steered = Map.put(@unsent, "steeredByRunId", "run-3")

      for {status, extra, items, said} <- [
            {"interrupted", @unsent, [request.(true)], "the user stopped this run"},
            {"interrupted", steered, [request.(false)], "the next message"},
            {"interrupted", @unsent, [request.(false)], "interrupted before"},
            {"failed", @unsent, [], "failed before"}
          ] do
        state =
          state(
            runs([
              {1, "pt", "completed", "one", %{}},
              {2, "pt", status, "never read", extra}
            ]) ++ items ++ [provider_thread(%{"lastRunOrdinal" => 2})]
          )

        # The same agent, and another one's new conversation.
        for plan <- [
              plan_run(state, 3),
              Handoff.plan(
                state,
                nil,
                %{driver: "codex", run: "run-3", thread: "t", provider_thread: "po"},
                3,
                "2026-10-01T10:09:00Z",
                %{text: "next", attachments: []}
              )
            ] do
          assert plan.context =~ said
          assert plan.context =~ "never got"
          assert plan.context =~ "User: never read"
        end
      end
    end

    # Run 4 handed over run 3 and was never answered; background work keeps the
    # conversation from being replaced. Run 2 had what run 1 did.
    defp unconfirmed(report) do
      state(
        runs([
          {1, "po", "completed", "zero", %{}},
          {2, "pt", "completed", "one", %{}},
          {3, "po", "completed", "two", %{}},
          {4, "pt", "interrupted", "three", %{"sentTokens" => 100}}
        ]) ++
          [
            provider_thread(%{
              "lastRunOrdinal" => 4,
              "unconfirmedRunId" => "run-4",
              "unconfirmedSince" => 2,
              "pendingBackgroundTasks" => [%{"taskId" => "task-1", "taskType" => "local_bash"}]
            })
          ] ++ report
      )
    end

    test "an unconfirmed handoff goes again into a busy conversation, only what came after it" do
      plan = plan_run(unconfirmed([]), 5)
      refute plan.new_conversation
      assert plan.refusal == nil
      assert plan.context =~ "User: two"
      assert plan.context =~ "User: three"
      refute plan.context =~ "User: zero"
      refute plan.context =~ "User: one"
      assert plan.unconfirmed_since == 2
    end

    test "an unconfirmed handoff with no room in a busy conversation is refused" do
      full =
        {"provider-turn",
         %{
           "id" => "pturn-1",
           "ordinal" => 2,
           "providerThreadId" => "pt",
           "tokenUsage" => %{"usedTokens" => 120_000, "maxTokens" => 128_000}
         }}

      plan = plan_run(unconfirmed([full]), 5)
      refute plan.new_conversation
      assert %{"code" => "conversation_busy"} = plan.refusal
    end

    # A Codex goal goes on in turns of the same run, the conversation fuller at each:
    # the later turn's report is the newest, whichever order the turns are listed in.
    defp goal_turn(id, started, usage) do
      {"provider-turn",
       %{
         "id" => id,
         "ordinal" => 2,
         "providerThreadId" => "pt",
         "startedAt" => started,
         "tokenUsage" => usage && %{"usedTokens" => usage, "maxTokens" => 128_000}
       }}
    end

    test "a goal's later turn is its run's newest report" do
      for ids <- [~w(pturn-a pturn-b), ~w(pturn-b pturn-a)] do
        [first, second] = ids

        turns = [
          goal_turn(first, "2026-10-01T10:02:00.000Z", 1_000),
          goal_turn(second, "2026-10-01T10:03:00.000Z", 100_000)
        ]

        state = unconfirmed(turns)
        pt = HalC2.StreamState.get(state, "provider-thread")["pt"]
        # Run 4 ended before its turn began: it sent nothing.
        assert Handoff.room(state, pt, %{text: "", attachments: []}).held == 100_000
        assert %{"code" => "conversation_busy"} = plan_run(state, 5).refusal
      end
    end

    test "a goal's turns after its run's newest report each keep the reserve" do
      turns = [
        goal_turn("pturn-a", "2026-10-01T10:02:00.000Z", 1_000),
        goal_turn("pturn-b", "2026-10-01T10:03:00.000Z", nil),
        goal_turn("pturn-c", "2026-10-01T10:04:00.000Z", nil)
      ]

      state = unconfirmed(turns)
      pt = HalC2.StreamState.get(state, "provider-thread")["pt"]

      assert Handoff.room(state, pt, %{text: "", attachments: []}).held == 1_000 + 2 * 32_000
    end

    # The sequence of #1735, with its numbers: run 2 reported 1,050 of a 1,000,000
    # window and left background work running; runs 3 and 4 reached the provider,
    # which never started a turn for either; run 5 was refused for the background
    # work, so run 6 handed it over and was itself never started, unconfirmed.
    # `extra` is merged into runs 3, 4 and 6.
    defp unstarted(extra) do
      at = fn ordinal -> "2026-10-01T10:0#{ordinal}:00Z" end

      sent = fn ordinal, tokens ->
        Map.merge(%{"sentTokens" => tokens, "startedAt" => at.(ordinal)}, extra)
      end

      report =
        {"provider-turn",
         %{
           "id" => "pturn-2",
           "ordinal" => 2,
           "providerThreadId" => "pt",
           "startedAt" => at.(2),
           "tokenUsage" => %{"usedTokens" => 1_050, "maxTokens" => 1_000_000}
         }}

      unreported =
        for ordinal <- [3, 4, 6] do
          {"provider-turn",
           %{
             "id" => "pturn-#{ordinal}",
             "ordinal" => ordinal,
             "providerThreadId" => "pt",
             "startedAt" => at.(ordinal)
           }}
        end

      state(
        runs([
          {2, "pt", "completed", "two", %{}},
          {3, "pt", "failed", "three", sent.(3, 5)},
          {4, "pt", "failed", "four", sent.(4, 5)},
          {5, "pt", "failed", "five", %{}},
          {6, "pt", "failed", "six", sent.(6, 94)}
        ]) ++
          [report] ++
          unreported ++
          [
            provider_thread(%{
              "lastRunOrdinal" => 6,
              "unconfirmedRunId" => "run-6",
              "unconfirmedSince" => 4,
              "pendingBackgroundTasks" => [%{"taskId" => "task-1", "taskType" => "local_bash"}]
            })
          ]
      )
    end

    test "runs the provider never started keep no reserve, so the next handoff still fits" do
      state = unstarted(%{"turnNeverStarted" => true})
      pt = HalC2.StreamState.get(state, "provider-thread")["pt"]

      # What they sent counts; no answer is kept room for.
      assert Handoff.room(state, pt, %{text: "", attachments: []}).held == 1_050 + 5 + 5 + 94

      plan = plan_run(state, 7)
      assert plan.refusal == nil
      refute plan.new_conversation
      # The history run 6 handed over unconfirmed goes into the conversation again.
      assert plan.context =~ "User: five"
      assert plan.context =~ "User: six"
    end

    test "runs that may have started and never reported keep the reserve for their answers" do
      state = unstarted(%{})
      pt = HalC2.StreamState.get(state, "provider-thread")["pt"]

      assert Handoff.room(state, pt, %{text: "", attachments: []}).held ==
               1_050 + 3 * 250_000 + 5 + 5 + 94

      assert %{"code" => "conversation_busy"} = plan_run(state, 7).refusal
    end

    test "an unconfirmed handoff with no background work starts a new conversation" do
      state =
        unconfirmed([])
        |> HalC2.StreamState.apply_event(%{
          seq: 1_000,
          kind: "provider-thread",
          entity: "pt",
          patch: %{"u" => ["pendingBackgroundTasks"]}
        })

      plan = plan_run(state, 5)
      assert plan.new_conversation
      assert plan.context =~ "User: zero"
      assert plan.unconfirmed_since == 0
    end

    # A rewind dropped run 5; the background work an earlier run started still runs.
    test "a rewound run leaves the background work earlier runs started in the way of a new conversation" do
      state =
        unconfirmed(runs([{5, "pt", "rolled_back", "dropped", %{}}]))

      plan = plan_run(state, 6)
      refute plan.new_conversation
      assert plan.context =~ "User: three"
      refute plan.context =~ "dropped"
    end

    # Its last run opened a conversation and failed before saying its id: the session
    # still holds that conversation, which the whole thread would go into again.
    test "a provider thread that lost its conversation's id leaves the session holding one" do
      runs =
        runs([
          {1, "pt", "completed", "one", %{"startedAt" => "2026-10-01T10:01:00Z"}},
          {2, "po", "completed", "two", %{}}
        ])

      lost = provider_thread(%{"nativeThreadRef" => nil, "lastRunOrdinal" => 1})

      plan = plan_run(state(runs ++ [lost]), 3)
      assert plan.new_conversation
      assert plan.context =~ "User: one"
      assert plan.context =~ "User: two"

      busy =
        provider_thread(%{
          "nativeThreadRef" => nil,
          "lastRunOrdinal" => 1,
          "pendingBackgroundTasks" => [%{"taskId" => "task-1", "taskType" => "local_bash"}]
        })

      refute plan_run(state(runs ++ [busy]), 3).new_conversation
    end

    # Its only run ended while its session started for it: the session took no turn,
    # and lets go of nothing; the next run waits behind that start instead of failing
    # on a session too busy to let go.
    test "a provider thread no run began in starts its first conversation in the session" do
      runs = runs([{1, "pt", "interrupted", "one", %{}}])
      unopened = provider_thread(%{"nativeThreadRef" => nil})

      plan = plan_run(state(runs ++ [unopened]), 2)
      refute plan.new_conversation
      assert plan.refusal == nil
    end

    # A thread moved with the provider's session after a handoff that was never
    # confirmed: the session may lack it, and the MC it came from cannot send it again.
    test "a carried session whose handoff is unconfirmed gives way to a new conversation" do
      runs = runs([{1, "po", "completed", "one", %{}}, {2, "pt", "interrupted", "two", %{}}])

      carried = fn fields ->
        provider_thread(
          Map.merge(
            %{
              "nativeThreadRef" => nil,
              "lastRunOrdinal" => 2,
              "carriedSession" => %{"driver" => "claudeAgent", "path" => "/s.jsonl"}
            },
            fields
          )
        )
      end

      assert %{carried: true} = plan_run(state(runs ++ [carried.(%{})]), 3).fork

      # hal-c2#4060: the session goes on here, without the message its agent never got.
      unread =
        runs([{1, "pt", "completed", "one", %{}}, {2, "pt", "interrupted", "two", @unsent}])

      moved = plan_run(state(unread ++ [carried.(%{})]), 3)
      assert %{carried: true} = moved.fork
      assert moved.context =~ "User: two"
      refute moved.context =~ "User: one"

      plan = plan_run(state(runs ++ [carried.(%{"unconfirmedRunId" => "run-2"})]), 3)
      assert plan.fork == nil
      assert plan.context =~ "User: one"
      assert plan.context =~ "User: two"

      assert Enum.any?(plan.changes, fn
               {"provider-thread", "pt", patch} -> inspect(patch) =~ "carriedSession"
               _ -> false
             end)
    end
  end

  # A thread migrated from version 1 (`HalC2.Import.V1Thread`): its earlier messages are
  # turn items outside any run (#3184).
  describe "a migrated thread's imported history" do
    defp migrated(messages) do
      items =
        for {{type, text}, n} <- Enum.with_index(messages, 1),
            do:
              {"turn-item",
               %{"id" => "item-#{n}", "ordinal" => n, "type" => type, "text" => text}}

      [{"thread", %{"id" => "t", "historyOrigin" => "v1_import"}} | items]
    end

    defp cart,
      do: migrated([{"user_message", "Fix the cart"}, {"assistant_message", "Fixed the total"}])

    # How often each of `texts` is in what the run was handed.
    defp times(plan, texts),
      do: for(text <- texts, do: length(String.split(plan.context || "", text)) - 1)

    test "goes to the provider the thread switches to after a completed run" do
      state = state(cart() ++ runs([{1, "po", "completed", "one", %{}}]))

      plan = plan_run(state, 2)
      assert times(plan, ["Fix the cart", "Fixed the total", "User: one"]) == [1, 1, 1]
      assert plan.handed_history

      assert plan.context =~
               ~r/<imported_history>.*Fix the cart.*Fixed the total.*<\/imported_history>.*User: one/s
    end

    @began %{"startedAt" => "2026-10-01T10:00:00Z"}

    # How often the imported messages are in what run `ordinal` was handed, with "pt" as
    # `fields` say.
    defp handed(specs, fields, ordinal) do
      own = provider_thread(Map.merge(%{"firstRunOrdinal" => 1}, fields))
      times(plan_run(state(cart() ++ runs(specs) ++ [own]), ordinal), ["Fix the cart", "Fixed"])
    end

    test "goes on to a third provider, and to one another account or model ran first" do
      specs = [
        {1, "po", "completed", "one", %{"providerInstanceId" => "claudeAgent"}},
        {2, "px", "completed", "two", %{"providerInstanceId" => "codex"}}
      ]

      assert times(plan_run(state(cart() ++ runs(specs)), 3), ["Fix the cart", "User: two"]) ==
               [1, 1]
    end

    test "is not sent again to a provider that ran, whatever its run came to" do
      for status <- ["completed", "failed", "interrupted"] do
        first = {1, "pt", status, "one", @began}
        # The next message on the same provider, another model of it included.
        assert handed([first], %{"lastRunOrdinal" => 1}, 2) == [0, 0]

        # Back on it after another provider ran.
        back = [first, {2, "po", "completed", "two", @began}]
        assert handed(back, %{"lastRunOrdinal" => 1}, 3) == [0, 0]
      end
    end

    # Its session opened, then refused the turn, so it holds none of the thread.
    test "is sent again to a conversation whose only run never began" do
      specs = [{1, "pt", "failed", "one", %{}}]
      assert handed(specs, %{"lastRunOrdinal" => 1}, 2) == [1, 1]
    end

    test "is sent again when the run that carried it may not have reached the provider" do
      specs = [{1, "pt", "failed", "one", @began}]
      mark = %{"unconfirmedRunId" => "run-1", "unconfirmedSince" => 0, "lastRunOrdinal" => 1}
      assert handed(specs, mark, 2) == [1, 1]
    end

    # Background work keeps the conversation, so what the unconfirmed run 3 was handed goes
    # into it again: what came after run 1, or the whole thread when nothing is known held.
    test "goes again into a busy conversation only when it may not hold it" do
      specs = [
        {1, "pt", "completed", "one", @began},
        {2, "po", "completed", "two", @began},
        {3, "pt", "failed", "three", @began}
      ]

      for {since, times} <- [{1, [0, 1]}, {0, [1, 1]}] do
        own =
          provider_thread(%{
            "firstRunOrdinal" => 1,
            "lastRunOrdinal" => 3,
            "unconfirmedRunId" => "run-3",
            "unconfirmedSince" => since,
            "pendingBackgroundTasks" => [%{"taskId" => "task-1", "taskType" => "local_bash"}]
          })

        plan = plan_run(state(cart() ++ runs(specs) ++ [own]), 4)
        refute plan.new_conversation
        assert times(plan, ["Fix the cart", "User: two"]) == times
      end
    end

    test "takes only the room left in a conversation that goes on without it" do
      long = for n <- 1..400, do: {"user_message", "old #{n} " <> String.duplicate("x", 190)}

      full =
        {"provider-turn",
         %{
           "id" => "pturn-1",
           "ordinal" => 1,
           "providerThreadId" => "pt",
           "tokenUsage" => %{"usedTokens" => 90_000, "maxTokens" => 128_000}
         }}

      own = provider_thread(%{"firstRunOrdinal" => 1, "lastRunOrdinal" => 0})
      ran = runs([{1, "pt", "completed", "/compact", @began}])
      plan = plan_run(state(migrated(long) ++ ran ++ [own, full]), 2)

      refute plan.new_conversation
      assert plan.refusal == nil
      assert plan.context =~ "old 400 "
      # 128,000 tokens less the 90,000 it holds and the 32,000 reserve, at 4 characters each.
      assert String.length(plan.context) in 20_000..24_000
    end

    # `/compact` first opens a conversation that was handed nothing.
    test "goes into a conversation a command opened" do
      specs = [{1, "pt", "completed", "/compact", @began}]
      assert handed(specs, %{"lastRunOrdinal" => 0}, 2) == [1, 1]
    end

    # Found by `prop/hal_c2/handoff_legacy_prop_test.exs`: another provider's rewind drops
    # this one's run from the thread, not from its conversation.
    test "is not sent again after another provider's rewind dropped the run it came with" do
      specs = [{1, "pt", "rolled_back", "one", @began}, {2, "po", "rolled_back", "two", @began}]
      assert handed(specs, %{"lastRunOrdinal" => 1}, 3) == [0, 0]
    end

    test "goes again to a provider rewound past every run it took" do
      specs = [{1, "pt", "rolled_back", "one", @began}]
      assert handed(specs, %{"lastRunOrdinal" => nil}, 2) == [1, 1]
    end

    test "is not sent to the agent's own session it was imported from" do
      for fields <- [%{"importedTranscript" => "1:2:3:4"}, %{}] do
        own = provider_thread(Map.merge(%{"firstRunOrdinal" => nil}, fields))
        assert times(plan_run(state(cart() ++ [own]), 1), ["Fix the cart"]) == [0]

        switched = state(cart() ++ runs([{1, "po", "completed", "one", @began}]) ++ [own])
        assert times(plan_run(switched, 2), ["Fix the cart", "User: one"]) == [0, 1]
      end
    end

    # A fork (#3752) copies them, and continues the source's conversation in run 2.
    test "is not sent to the conversation a native fork continues" do
      transfer = fn strategy ->
        {"context-transfer",
         %{
           "id" => "transfer",
           "type" => "fork",
           "status" => "consumed",
           "targetRunId" => "run-2",
           "resolution" => %{"strategy" => strategy}
         }}
      end

      for {strategy, status, fields, times} <- [
            # Codex opened the conversation, then refused the turn.
            {"native_fork", "failed", %{"lastRunOrdinal" => 2}, 0},
            # A rewind took back the fork's own run, and nothing it was forked with.
            {"native_fork", "rolled_back", %{"lastRunOrdinal" => nil}, 0},
            # The conversation could not be forked, and the run that opened another failed.
            {"native_fork", "failed", %{"lastRunOrdinal" => 0}, 1},
            {"native_fork", "failed", %{"lastRunOrdinal" => 2, "nativeSinceRunOrdinal" => 3}, 1},
            # Codex went on in another conversation, and a rewind went back to the fork's.
            {"native_fork", "failed", %{"lastRunOrdinal" => 2, "nativeSinceRunOrdinal" => 2}, 0},
            # The fork took the transcript, not the conversation.
            {"portable_context", "failed", %{"lastRunOrdinal" => 2}, 1}
          ] do
        own = provider_thread(Map.merge(%{"firstRunOrdinal" => 2}, fields))
        ran = runs([{1, "source-pt", "completed", "one", @began}, {2, "pt", status, "two", %{}}])
        plan = plan_run(state(cart() ++ ran ++ [own, transfer.(strategy)]), 3)
        assert {strategy, fields, times(plan, ["Fix the cart"])} == {strategy, fields, [times]}
      end
    end

    # The MC's streams, all empty: a plan then goes by what the fork's own rows say.
    defp streams(dir) do
      start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)
    end

    # What a native fork at the last run of a source is handed: what the fork recorded of
    # the source, whose conversation is that of "pt", how often the first imported message
    # and each of `texts` are in the plan, and the plan.
    defp from_source(specs, fields, texts) do
      own = provider_thread(Map.merge(%{"firstRunOrdinal" => 1, "appThreadId" => "t"}, fields))
      source = state(cart() ++ runs(specs) ++ [own])
      {last, _, _, _, _} = List.last(specs)
      held = Handoff.source_held(source, "pt", last)

      transfer = %{
        "id" => "transfer",
        "type" => "fork",
        "status" => "pending",
        "sourceThreadId" => "source",
        "sourceProviderInstanceId" => "pi",
        "sourceHeld" => held,
        "sourcePoint" => %{
          "runId" => "run-#{last}",
          "providerThreadRef" => %{"driver" => "pi", "nativeId" => "n"},
          "providerTurnRef" => %{"nativeId" => "native-turn"}
        }
      }

      fork = state(cart() ++ runs(specs) ++ [{"context-transfer", transfer}])
      ids = %{driver: "pi", run: "run-#{last + 1}", thread: "t", provider_thread: "fork-pt"}

      plan =
        Handoff.plan(fork, nil, ids, last + 1, "2026-10-01T10:09:00Z", %{
          text: "next",
          attachments: []
        })

      assert %{thread: "n"} = plan.fork
      {held, times(plan, ["Fix the cart" | texts]), plan}
    end

    @command Map.put(@began, "sentTokens", 0)

    # A `/compact` that opens a conversation is sent alone: neither that one nor a native
    # fork of it holds the thread (#3812).
    @tag :tmp_dir
    test "goes once to a native fork of a conversation a command opened", %{tmp_dir: dir} do
      streams(dir)
      compact = {1, "pt", "completed", "/compact", @command}
      assert {held, [1], plan} = from_source([compact], %{"lastRunOrdinal" => 0}, [])
      assert %{"through" => 0, "imported" => false} = held
      # Not confirmed yet, it is owed from the start.
      assert plan.unconfirmed_since == 0

      # Another provider's runs, which it was never handed either, go along.
      ran = [{1, "po", "completed", "User one", @began}, put_elem(compact, 0, 2)]
      assert {_, [1, 1], plan} = from_source(ran, %{"lastRunOrdinal" => 0}, ["User one"])

      assert [{"context-handoff", _, %{"s" => %{"toProviderThreadId" => "fork-pt"}}}] =
               for(
                 {"context-handoff", "context-handoff:run-3", _} = change <- plan.changes,
                 do: change
               )

      # Of an agent's own session, only those.
      session = %{"firstRunOrdinal" => nil, "importedTranscript" => "1:2:3:4"}
      assert {_, [0, 1], _} = from_source(ran, session, ["User one"])
    end

    @tag :tmp_dir
    test "is not sent to a native fork of a conversation that took a run", %{tmp_dir: dir} do
      streams(dir)
      took = {1, "pt", "completed", "one", @began}
      assert {nil, [0, 0], plan} = from_source([took], %{"lastRunOrdinal" => 1}, ["one"])
      assert plan.unconfirmed_since == 1

      # A command after it says nothing, a run of another provider's before that does.
      compact = {3, "pt", "completed", "/compact", @command}
      other = {2, "po", "completed", "User two", @began}
      last = %{"lastRunOrdinal" => 1}
      assert {nil, [0], _} = from_source([took, put_elem(compact, 0, 2)], last, [])
      assert {held, [0, 1], plan} = from_source([took, other, compact], last, ["User two"])
      assert %{"through" => 1, "imported" => true} = held
      assert plan.unconfirmed_since == 1
    end

    # Codex keeps the conversation its rewind took the fork's only turn from.
    test "goes again to a native fork rewound to what a command opened" do
      transfer = %{
        "id" => "transfer",
        "type" => "fork",
        "status" => "consumed",
        "targetRunId" => "run-2",
        "sourceHeld" => %{"through" => 0, "lostBefore" => 0, "imported" => false},
        "resolution" => %{"strategy" => "native_fork"}
      }

      specs = [
        {1, "source-pt", "completed", "/compact", @command},
        {2, "pt", "rolled_back", "two", Map.put(@began, "completedAt", "2026-10-01T10:05:00Z")}
      ]

      entities = cart() ++ runs(specs) ++ [{"context-transfer", transfer}]
      own = provider_thread(%{"firstRunOrdinal" => 2, "lastRunOrdinal" => nil})
      assert times(plan_run(state(entities ++ [own]), 3), ["Fix the cart"]) == [1]

      # Not while the turn that took them stands.
      ran = put_elem(List.last(specs), 2, "completed")
      entities = cart() ++ runs([hd(specs), ran]) ++ [{"context-transfer", transfer}]
      own = provider_thread(%{"firstRunOrdinal" => 2, "lastRunOrdinal" => 2})
      assert times(plan_run(state(entities ++ [own]), 3), ["Fix the cart"]) == [0]
    end

    @rewound Map.put(@began, "completedAt", "2026-10-01T10:05:00Z")

    # The fork run 2 opened "pt" by forking its source's conversation at run 1.
    defp forked(runs, fields), do: forked_and(runs, fields, [])

    defp forked_and(runs, fields, more) do
      transfer = %{
        "id" => "transfer",
        "type" => "fork",
        "status" => "consumed",
        "targetRunId" => "run-2",
        "resolution" => %{"strategy" => "native_fork"}
      }

      own = provider_thread(Map.merge(%{"firstRunOrdinal" => 2}, fields))
      source = {1, "source-pt", "completed", "one", @began}
      state(cart() ++ runs([source | runs]) ++ [{"context-transfer", transfer}, own | more])
    end

    # #3812: Codex refused the fork's first turn once it had forked the conversation, which
    # it says (`forkedRunId`). The next run says what the refused one would have.
    test "is not sent again to a fork whose first turn was refused" do
      state =
        forked([{2, "pt", "failed", "two", %{}}], %{
          "lastRunOrdinal" => 1,
          "forkedRunId" => "run-2"
        })

      plan = plan_run(state, 3)
      refute plan.new_conversation
      assert times(plan, ["Fix the cart", "User: one", "User: two"]) == [0, 0, 1]
    end

    # Found by `prop/hal_c2/handoff_legacy_prop_test.exs`: Claude named the forked session
    # and never got the prompt, so its place is recorded as none and is the fork point.
    test "is not sent again to a fork whose first run never started, after another agent's" do
      specs = [{2, "pt", "failed", "two", %{}}, {3, "po", "failed", "three", @began}]
      plan = plan_run(forked(specs, %{"lastRunOrdinal" => nil}), 4)

      refute plan.new_conversation

      assert times(plan, ["Fix the cart", "User: one", "User: two", "User: three"]) == [
               0,
               0,
               1,
               1
             ]
    end

    # #3815: run 2 was refused before it forked anything, so run 3 opened a conversation of
    # its own, which was handed the whole thread and refused too.
    test "goes to the conversation opened after a fork that never was, refused as well" do
      specs = [{2, "pt", "failed", "two", %{}}, {3, "pt", "failed", "three", %{}}]
      refused = forked([hd(specs)], %{"lastRunOrdinal" => nil, "nativeThreadRef" => nil})

      handed =
        for {"context-handoff", id, %{"s" => row}} <- plan_run(refused, 3).changes,
            do: {"context-handoff", Map.put(row, "id", id)}

      assert Enum.any?(handed, fn {_, row} -> row["strategy"] == "full_thread_summary" end)

      last = plan_run(forked_and(specs, %{"lastRunOrdinal" => nil}, handed), 4)

      assert times(last, ["Fix the cart", "User: one", "User: two", "User: three"]) ==
               [1, 1, 1, 1]
    end

    # #3815: a fork taken back to its start is made again by its next run. The `/clear` it had
    # run itself before then emptied the conversation it had, not the one it has now.
    test "is not sent again to a fork made again after its own /clear" do
      clear = Map.put(@rewound, "driver", "claudeAgent")

      later = %{"startedAt" => "2026-10-01T10:06:00Z"}

      specs = [
        {2, "pt", "rolled_back", "/clear", clear},
        {3, "pt", "failed", "three", later},
        {4, "po", "failed", "four", later}
      ]

      again = %{
        "id" => "transfer",
        "type" => "fork",
        "status" => "consumed",
        "targetRunId" => "run-3",
        "sourcePoint" => %{"runId" => "run-1"},
        "resolution" => %{"strategy" => "native_fork"}
      }

      fields = %{"lastRunOrdinal" => 3, "nativeSinceRunOrdinal" => 3}
      rewound = Map.merge(fields, %{"lastRunOrdinal" => nil})
      at = Map.put(later, "completedAt", "2026-10-01T10:07:00Z")
      taken_back = List.replace_at(specs, 1, {3, "pt", "rolled_back", "three", at})

      for {specs, fields} <- [{specs, fields}, {taken_back, rewound}] do
        plan = plan_run(forked_and(specs, fields, [{"context-transfer", again}]), 5)

        assert times(plan, ["Fix the cart", "User: one", "User: three", "User: four"]) ==
                 [0, 0, 0, 1]
      end
    end

    # Found by the same property: the user then sent a command alone, which nothing hands over.
    test "is not sent again to a fork whose first run never started, after a command" do
      first = {2, "pt", "failed", "two", %{}}
      last = %{"lastRunOrdinal" => nil}
      state = forked([first], last)
      own = HalC2.StreamState.get(state, "provider-thread")["pt"]

      assert [{"provider-thread", "pt", %{"s" => %{"forkedRunId" => "run-2"} = kept}}] =
               Handoff.goes_on(state, own)

      specs = [
        first,
        {3, "pt", "completed", "/compact", @command},
        {4, "po", "completed", "four", @began}
      ]

      plan = plan_run(forked(specs, Map.merge(last, kept)), 5)
      assert times(plan, ["Fix the cart", "User: one", "User: two", "User: four"]) == [0, 0, 1, 1]
    end

    # #3812, found by `prop/hal_c2/handoff_legacy_prop_test.exs`: nothing told a fork's
    # conversation from one that a later run began once the fork's first had not started.
    test "is not sent again to a fork whose first run never started, after a rewind" do
      state = forked([{2, "pt", "failed", "two", %{}}], %{"lastRunOrdinal" => nil})

      # The run that goes on in it keeps that a fork opened it.
      assert [%{"s" => %{"forkedRunId" => "run-2"}}] =
               for({"provider-thread", "pt", patch} <- plan_run(state, 3).changes, do: patch)

      clear = Map.put(@rewound, "driver", "claudeAgent")

      rewound = [
        {2, "pt", "rolled_back", "two", Map.delete(@rewound, "startedAt")},
        {3, "px", "rolled_back", "/clear", clear},
        {4, "pt", "rolled_back", "four", @rewound},
        {5, "po", "rolled_back", "five", @rewound}
      ]

      last = %{"lastRunOrdinal" => 4}
      kept = plan_run(forked(rewound, Map.put(last, "forkedRunId", "run-2")), 6)
      assert times(kept, ["Fix the cart", "User: one"]) == [0, 0]

      # A row from before that was kept is read as it was: once more is better than never.
      assert times(plan_run(forked(rewound, last), 6), ["Fix the cart"]) == [1]
    end

    # #3812: the source's own `/clear` emptied the conversation the fork takes up again. The
    # rewind took that `/clear` back too, and what it dropped with it, as in any thread
    # (#3754).
    @tag :tmp_dir
    test "goes to a fork made again once a rewind took its source's /clear back", %{tmp_dir: dir} do
      streams(dir)

      transfer = %{
        "id" => "transfer",
        "type" => "fork",
        "status" => "pending",
        "sourceThreadId" => "source",
        "sourceProviderInstanceId" => "claudeAgent",
        "sourcePoint" => %{
          "runId" => "run-2",
          "providerThreadRef" => %{"driver" => "claudeAgent", "nativeId" => "source"},
          "providerTurnRef" => %{"nativeId" => "native-turn"}
        }
      }

      for {status, ran, times} <- [{"completed", @began, 0}, {"rolled_back", @rewound, 1}] do
        ran = Map.put(ran, "driver", "claudeAgent")
        ids = %{"lastRunOrdinal" => nil, "nativeThreadRef" => nil}

        specs = [
          {1, "source-pt", status, "one", ran},
          {2, "source-pt", status, "/clear", ran},
          {3, "pt", "rolled_back", "three", @rewound}
        ]

        entities = cart() ++ runs(specs) ++ [{"context-transfer", transfer}, provider_thread(ids)]
        plan = plan_run(state(entities), 4)
        assert %{thread: "source"} = plan.fork
        assert {status, times(plan, ["Fix the cart"])} == {status, [times]}
      end
    end

    # #3812: a provider thread that records no run it took has its place at none, whatever
    # became of the runs that never reached it.
    test "leaves a message that never reached the conversation to be handed over" do
      session = %{
        "firstRunOrdinal" => nil,
        "importedTranscript" => "1:2:3:4",
        "lastRunOrdinal" => nil
      }

      refused = [{1, "pt", "failed", "one", %{}}]

      command = [
        {1, "po", "completed", "one", @began},
        {2, "pt", "completed", "/compact", @command}
      ]

      for {specs, next} <- [{refused, 2}, {command, 3}] do
        plan = plan_run(state(cart() ++ runs(specs) ++ [provider_thread(session)]), next)
        assert {next, times(plan, ["Fix the cart", "User: one"])} == {next, [0, 1]}
      end

      # A row from before provider threads said is read as it was.
      old = provider_thread(Map.delete(session, "lastRunOrdinal"))
      assert times(plan_run(state(cart() ++ runs(refused) ++ [old]), 2), ["User: one"]) == [0]
    end

    # #3815: the rewind emptied the conversation, and left the mark of the refused run 2
    # saying that it still held the thread up to run 1. Work in the background keeps the
    # next run in that conversation.
    test "is sent to a conversation rewound past what its mark says it holds" do
      specs = [
        {1, "pt", "rolled_back", "one", @rewound},
        {2, "pt", "rolled_back", "two", Map.delete(@rewound, "startedAt")},
        {3, "pt", "completed", "/compact", @command},
        {4, "po", "completed", "four", @began}
      ]

      own =
        provider_thread(%{
          "driver" => "codex",
          "firstRunOrdinal" => 1,
          "lastRunOrdinal" => nil,
          "unconfirmedRunId" => "run-2",
          "unconfirmedSince" => 1,
          "pendingBackgroundTasks" => [%{"taskId" => "task-1", "taskType" => "local_bash"}]
        })

      plan = plan_run(state(cart() ++ runs(specs) ++ [own]), 5)
      refute plan.new_conversation
      assert times(plan, ["Fix the cart", "User: one", "User: two", "User: four"]) == [1, 0, 0, 1]
    end

    # #3815: the provider took nothing of the thread since it was imported or rewound to
    # its start, so a run it refused, or a command, does not count the others as seen.
    test "leaves another agent's earlier runs to be handed over after a run that sent nothing" do
      session = %{
        "firstRunOrdinal" => nil,
        "importedTranscript" => "1:2:3:4",
        "lastRunOrdinal" => nil
      }

      other = {2, "po", "completed", "two", @began}
      back = {1, "pt", "rolled_back", "one", @rewound}

      rewound = %{"firstRunOrdinal" => 1, "lastRunOrdinal" => nil}

      for {before, own, cart} <- [{[], session, 0}, {[back], rewound, 1}],
          {last, own_words} <- [
            {{3, "pt", "failed", "three", %{}}, 1},
            {{3, "pt", "completed", "/compact", @command}, 0}
          ] do
        entities = cart() ++ runs(before ++ [other, last]) ++ [provider_thread(own)]
        plan = plan_run(state(entities), 4)

        assert {last, times(plan, ["Fix the cart", "User: one", "User: two", "User: three"])} ==
                 {last, [cart, 0, 1, own_words]}
      end
    end

    # #3815: an ACP agent opened another session in place of the one run 3 left unsure, then
    # refused run 4. The new one holds nothing of what the agent answered in the old.
    test "goes with the provider's own runs to a conversation that replaced theirs" do
      specs = [
        {1, "pt", "completed", "one", @began},
        {2, "po", "completed", "two", @began},
        {3, "pt", "failed", "three", @began},
        {4, "pt", "failed", "four", %{"startedAt" => nil}}
      ]

      own =
        provider_thread(%{
          "firstRunOrdinal" => 1,
          "lastRunOrdinal" => 4,
          "nativeSinceRunOrdinal" => 4,
          "unconfirmedRunId" => "run-4",
          "unconfirmedSince" => 0
        })

      plan = plan_run(state(cart() ++ runs(specs) ++ [own]), 5)
      words = ["Fix the cart", "User: one", "User: two", "User: three", "User: four"]
      assert times(plan, words) == [1, 1, 1, 1, 1]
      assert plan.context =~ ~r/Fix the cart.*User: one.*User: two.*User: three.*User: four/s
    end

    # #3815: a Claude rewind to the start took back run 1, which Codex still holds with the
    # imported messages. Its own rewind then dropped run 3 alone.
    test "is not sent again to a conversation rewound to its start that kept an earlier run" do
      claude = Map.put(@rewound, "completedAt", "2026-10-01T10:02:00Z")
      own = %{"firstRunOrdinal" => 1, "lastRunOrdinal" => nil}

      kept = [
        {1, "pt", "rolled_back", "one", claude},
        {2, "po", "rolled_back", "two", claude},
        {3, "pt", "rolled_back", "three", @rewound}
      ]

      assert handed(kept, own, 4) == [0, 0]

      # A rewind whose first dropped run is before the kept one cuts that one too.
      cut = [
        {1, "pt", "rolled_back", "one", @rewound},
        {2, "pt", "rolled_back", "two", claude},
        {3, "po", "rolled_back", "three", claude},
        {4, "pt", "rolled_back", "four", @rewound}
      ]

      assert handed(cut, own, 5) == [1, 1]
    end

    # Codex rewound to its start keeps the conversation that run 3 began, now empty: it does
    # not go back to the one run 1 was lost with, as Claude's session does.
    test "goes to a Codex conversation rewound to its start after it replaced an earlier one" do
      other = Map.put(@rewound, "completedAt", "2026-10-01T10:02:00Z")

      specs = [
        {1, "pt", "rolled_back", "one", other},
        {2, "po", "rolled_back", "two", other},
        {3, "pt", "rolled_back", "three", @rewound}
      ]

      fields = %{"driver" => "codex", "lastRunOrdinal" => nil, "nativeSinceRunOrdinal" => 3}
      assert handed(specs, fields, 4) == [1, 1]
    end

    # A Claude rewind took back run 1, which Codex began and lost before it named its
    # conversation. The next run opens another, and says so: else, once rewound to its
    # start, it would pass for the one that had run 1.
    test "goes to a new conversation that says it is one after a lost run was taken back" do
      other = Map.put(@rewound, "completedAt", "2026-10-01T10:02:00Z")

      specs = [
        {1, "pt", "rolled_back", "one", other},
        {2, "po", "rolled_back", "two", other}
      ]

      lost = %{
        "driver" => "codex",
        "nativeThreadRef" => nil,
        "lastRunOrdinal" => 1,
        "unconfirmedRunId" => "run-1",
        "unconfirmedSince" => 0
      }

      plan = plan_run(state(cart() ++ runs(specs) ++ [provider_thread(lost)]), 3)
      assert {plan.new_conversation, times(plan, ["Fix the cart"])} == {true, [1]}

      # Its own rewind left it none, and said so.
      own = %{lost | "lastRunOrdinal" => nil}
      own = own |> Map.drop(~w(unconfirmedRunId unconfirmedSince))
      own = Map.put(own, "nativeSinceRunOrdinal", 3)
      refute plan_run(state(cart() ++ runs(specs) ++ [provider_thread(own)]), 3).new_conversation
    end

    # Found by `prop/hal_c2/handoff_legacy_prop_test.exs`: what a run refused before it began
    # would have sent counted as sent once a rewind took the run back, and left no room.
    test "is not kept out by a run that never started and was taken back" do
      full = %{"sentTokens" => 120_000, "completedAt" => "2026-10-01T10:05:00Z"}

      specs = [
        {1, "pt", "rolled_back", "one", full},
        {2, "pt", "completed", "/compact", @command}
      ]

      assert handed(specs, %{"lastRunOrdinal" => 0}, 3) == [1, 1]
    end

    # What a bare `/compact` asks before it answers (#3753).
    test "is a conversation to hand over" do
      assert Handoff.conversation?(state(cart()), 1)
      refute Handoff.conversation?(state(migrated([])), 1)

      # The same rows in a thread that was not imported are none.
      [_thread | items] = cart()
      refute Handoff.conversation?(state([{"thread", %{"id" => "t"}} | items]), 1)

      ran = runs([{1, "pt", "completed", "one", @began}])
      assert Handoff.conversation?(state([{"thread", %{"id" => "t"}} | ran]), 2)
    end

    # Two Claude accounts on one home go on in one conversation.
    test "is not sent again by another instance that shares the conversation" do
      native = %{"nativeThreadRef" => %{"driver" => "claudeAgent", "nativeId" => "n"}}

      other =
        {"provider-thread",
         Map.merge(native, %{"id" => "po", "firstRunOrdinal" => 1, "lastRunOrdinal" => 1})}

      ran = cart() ++ runs([{1, "po", "completed", "one", @began}]) ++ [other]
      ids = %{driver: "claudeAgent", run: "run-2", thread: "t", provider_thread: "pt"}
      message = %{text: "next", attachments: []}

      first = Handoff.plan(state(ran), native, ids, 2, "2026-10-01T10:09:00Z", message)
      assert times(first, ["Fix the cart"]) == [0]

      # Its first run was refused before the agent read it.
      refused =
        ran ++
          [
            {"run",
             %{"id" => "run-2", "ordinal" => 2, "status" => "failed", "providerThreadId" => "pt"}},
            provider_thread(%{"firstRunOrdinal" => 2, "lastRunOrdinal" => nil})
          ]

      assert times(plan_run(state(refused), 3), ["Fix the cart"]) == [0]
    end

    # What the thread did since the imported messages: "po" is another account on the home
    # of "pt", so both go on in the conversation "n" (`provider_thread/1`).
    defp shared(specs, own, other) do
      record = fn id, fields ->
        {_kind, record} = provider_thread(Map.merge(%{"firstRunOrdinal" => 1}, fields))
        {"provider-thread", Map.put(record, "id", id)}
      end

      state(
        runs(for {n, owner, status} <- specs, do: {n, owner, status, "run #{n}.", @began}) ++
          [record.("po", other)] ++ if(own, do: [record.("pt", own)], else: [])
      )
    end

    defp told(plan, runs), do: times(plan, for(n <- runs, do: "User: run #{n}."))

    test "an account's first run in a conversation it shares is handed what that missed" do
      ids = %{driver: "claudeAgent", run: "run-4", thread: "t", provider_thread: "pt"}
      native = %{"nativeThreadRef" => %{"driver" => "claudeAgent", "nativeId" => "n"}}
      message = %{text: "next", attachments: []}
      at = "2026-10-01T10:09:00Z"
      ran = [{1, "px", "completed"}, {2, "po", "completed"}]

      # The other account was handed run 1 and answered run 2.
      plan = Handoff.plan(shared(ran, nil, %{"lastRunOrdinal" => 2}), native, ids, 3, at, message)
      assert {plan.context, plan.changes, plan.new_conversation} == {nil, [], false}

      # A third agent's run since is all that is missing.
      since = shared(ran ++ [{3, "px", "completed"}], nil, %{"lastRunOrdinal" => 2})
      plan = Handoff.plan(since, native, ids, 4, at, message)
      assert {told(plan, 1..3), plan.unconfirmed_since} == {[0, 0, 1], 2}

      # The history the other account was sent may never have arrived.
      mark = %{"lastRunOrdinal" => 2, "unconfirmedRunId" => "run-2", "unconfirmedSince" => 0}
      plan = Handoff.plan(shared(ran, nil, mark), native, ids, 3, at, message)
      assert {told(plan, 1..2), plan.new_conversation} == {[1, 1], true}
    end

    test "an account that comes back to a conversation it shares is not told what that holds" do
      ran = [{1, "pt", "completed"}, {2, "po", "completed"}, {3, "po", "completed"}]
      own = %{"lastRunOrdinal" => 1}

      plan = plan_run(shared(ran, own, %{"lastRunOrdinal" => 3}), 4)
      assert {plan.context, plan.changes} == {nil, []}

      since = shared(ran ++ [{4, "px", "completed"}], own, %{"lastRunOrdinal" => 3})
      assert told(plan_run(since, 5), 1..4) == [0, 0, 0, 1]

      # Its own mark was settled by the run the other account was handed it with.
      mark = %{"lastRunOrdinal" => 1, "unconfirmedRunId" => "run-1", "unconfirmedSince" => 0}
      assert plan_run(shared(ran, mark, %{"lastRunOrdinal" => 3}), 4).context == nil

      # The run of the other account that the agent never read is still owed.
      refused = [{1, "pt", "completed"}, {2, "po", "failed"}]
      assert told(plan_run(shared(refused, own, %{"lastRunOrdinal" => nil}), 3), 1..2) == [0, 1]

      # An account of another home has a conversation of its own.
      apart = %{"lastRunOrdinal" => 3, "nativeThreadRef" => %{"nativeId" => "m"}}
      assert told(plan_run(shared(ran, own, apart), 4), 1..3) == [0, 1, 1]
    end

    # The other account rewound the conversation to run 1, from before run 2 was told to it.
    test "an account that shares a conversation is told again what a rewind took out of it" do
      ran = [{1, "po", "completed"}, {2, "px", "completed"}]
      dropped = [{3, "po", "rolled_back"}, {4, "pt", "rolled_back"}]
      state = shared(ran ++ dropped, %{"lastRunOrdinal" => 4}, %{"lastRunOrdinal" => 1})
      assert told(plan_run(state, 5), 1..4) == [0, 1, 0, 0]
    end

    test "how full a conversation is counts what every account sent there" do
      ran =
        shared(
          [{1, "pt", "completed"}, {2, "po", "completed"}, {3, "px", "completed"}],
          %{"lastRunOrdinal" => 1},
          %{"lastRunOrdinal" => 2}
        )

      report = %{"usedTokens" => 195_000, "maxTokens" => 200_000}

      full =
        HalC2.StreamState.apply_event(ran, %{
          seq: 1_000,
          kind: "provider-turn",
          entity: "turn-2",
          patch: %{
            "s" => %{
              "id" => "turn-2",
              "providerThreadId" => "po",
              "ordinal" => 2,
              "tokenUsage" => report
            }
          }
        })

      refute plan_run(ran, 4).new_conversation
      # Run 3 has no room there, so a new conversation gets the whole thread.
      plan = plan_run(full, 4)
      assert {told(plan, 1..3), plan.new_conversation} == {[1, 1, 1], true}
    end

    test "is not handed over once a Claude /clear dropped it" do
      cleared = %{"providerInstanceId" => "claudeAgent"}
      specs = [{1, "po", "completed", "/clear", cleared}, {2, "po", "completed", "two", cleared}]

      assert times(plan_run(state(cart() ++ runs(specs)), 3), ["Fix the cart", "User: two"]) ==
               [0, 1]

      # Codex has no `/clear`: the words went to the model.
      codex = [{1, "po", "completed", "/clear", %{"providerInstanceId" => "codex"}}]
      assert times(plan_run(state(cart() ++ runs(codex)), 2), ["Fix the cart"]) == [1]
    end

    test "shares a new conversation's budget with the thread's own runs, and gives way first" do
      long = for n <- 1..400, do: {"user_message", "old #{n} " <> String.duplicate("x", 190)}
      imported = fn specs -> plan_run(state(migrated(long) ++ runs(specs)), length(specs) + 1) end

      plan = imported.([{1, "po", "completed", "one", %{}}])

      [_, legacy | _] =
        Regex.run(~r/<imported_history>\n(.*)\n<\/imported_history>/s, plan.context)

      assert String.length(legacy) in 31_000..32_000
      assert legacy =~ "old 400 "
      refute legacy =~ "old 1 "
      assert plan.context =~ "User: one"

      # Runs that take most of the 60,000 characters leave the imported history the rest.
      plan = imported.([{1, "po", "completed", String.duplicate("y", 50_000), %{}}])
      assert String.length(plan.context) in 58_000..61_000
      assert plan.context =~ "old 400 "
      refute plan.context =~ "old 300 "

      # Runs that fill it leave none.
      plan = imported.([{1, "po", "completed", String.duplicate("y", 70_000), %{}}])
      refute plan.context =~ "<imported_history>"
      assert String.length(plan.context) in 58_000..61_000
    end

    test "is kept for a carried session whose copy does not open" do
      carried =
        provider_thread(%{
          "firstRunOrdinal" => 1,
          "nativeThreadRef" => nil,
          "lastRunOrdinal" => 1,
          "carriedSession" => %{"driver" => "claudeAgent", "path" => "/s.jsonl"}
        })

      plan =
        plan_run(state(cart() ++ runs([{1, "pt", "completed", "one", @began}]) ++ [carried]), 2)

      assert %{carried: true, fallback: fallback} = plan.fork
      assert fallback =~ ~r/Fix the cart.*Fixed the total.*User: one/s
      assert times(plan, ["Fix the cart"]) == [0]
    end

    # The memory plugin judges the earlier turns of a conversation handed them again.
    test "says whether the new conversation of a carried session is handed any history" do
      session = %{"driver" => "claudeAgent", "path" => "/s.jsonl"}

      carried =
        provider_thread(%{
          "firstRunOrdinal" => 1,
          "nativeThreadRef" => nil,
          "lastRunOrdinal" => 2,
          "carriedSession" => session
        })

      moved = %{"id" => "t", "arrived" => %{"from" => "/old", "to" => "/new"}}
      one = {1, "pt", "completed", "one", @began}
      clear = {2, "pt", "completed", "/clear", Map.put(@began, "driver", "claudeAgent")}

      opened = fn thread, runs ->
        plan = plan_run(state([{"thread", thread} | runs(runs)] ++ [carried]), 3)
        assert plan.fork.carried
        turn = Map.merge(plan, %{text: "next", native_thread_id: nil})
        Handoff.not_carried(turn)
      end

      assert %{handed_history: true, text: text} = opened.(moved, [one])
      assert text =~ "User: one"

      # Only the note about the move is left once the conversation was cleared.
      assert %{handed_history: false, text: text} = opened.(moved, [one, clear])
      assert text =~ "/old"
      refute text =~ "User: one"
    end

    test "is nothing to a thread that was never migrated" do
      items = for {kind, item} <- tl(cart()), do: {kind, item}

      plain =
        state([{"thread", %{"id" => "t"}} | items] ++ runs([{1, "po", "completed", "one", %{}}]))

      plan = plan_run(plain, 2)
      assert times(plan, ["Fix the cart", "<imported_history>", "User: one"]) == [0, 0, 1]
    end
  end

  test "work merged into a run is a step of its run in a history too long to give whole" do
    run = fn ordinal, entries ->
      %{ordinal: ordinal, provider: "codex", status: "completed", files: [], entries: entries}
    end

    work = "BEGIN " <> String.duplicate("w", 6_000) <> " END"

    taken =
      run.(1, [
        {:user, "carry on"},
        {:merged, work},
        {:command, %{text: "ls", input: "ls", ended: "ok"}},
        {:assistant, String.duplicate("a", 3_000)}
      ])

    runs = [taken, run.(2, [{:user, "next"}, {:assistant, "LAST"}])]
    assert Handoff.history(runs, 20_000) =~ work

    # The newest run keeps its newest steps, the merge its first and so the one cut.
    newest = Handoff.history([taken], 6_000)
    assert newest =~ "## Run 1 (codex): newest steps only"
    assert newest =~ ~r/carry on.*BEGIN.*ls.*aaa/s
    refute newest =~ work
    assert String.length(newest) <= 6_000

    # One before it is condensed.
    condensed = Handoff.history(runs, 6_000)
    assert condensed =~ "## Run 1 (codex): condensed"
    assert condensed =~ "BEGIN"
    assert condensed =~ "END"
    refute condensed =~ work
    assert condensed =~ "what was merged into it (its start and end)"
  end

  # hal-c2#4201.
  describe "work merged back from a fork" do
    setup %{tmp_dir: dir} do
      streams(dir)
      fork("fork", "what the fork did")
    end

    # A fork made at run 1 that then ran one turn of its own.
    defp fork(id, answer) do
      rows = [{"thread", %{"id" => id, "title" => "Fork #{id}"}}]
      rows = rows ++ turn(1, "one", "answer 1") ++ turn(2, "ask the fork", answer)

      {:ok, _} =
        HalC2.Streams.commit(id, :thread, for({k, e} <- rows, do: {k, e["id"], %{"s" => e}}))

      :ok
    end

    defp merge_back(id, fork, fields \\ %{}) do
      transfer = %{
        "id" => id,
        "type" => "merge_back",
        "status" => "pending",
        "sourceThreadId" => fork,
        "targetThreadId" => "t",
        "basePoint" => %{"type" => "run", "runId" => "run-1"},
        "sourcePoint" => %{"type" => "run", "runId" => "run-2"}
      }

      {"context-transfer", Map.merge(transfer, fields)}
    end

    defp add(state, rows),
      do: applied(state, for({kind, entity} <- rows, do: {kind, entity["id"], %{"s" => entity}}))

    # A thread whose first run "pt" answered, with the fork's work waiting for its next one.
    defp waiting do
      state(
        runs([{1, "pt", "completed", "one", %{}}]) ++
          [provider_thread(%{"lastRunOrdinal" => 1}), merge_back("merge", "fork")]
      )
    end

    # `state` once run `ordinal` was planned and ended as `spec` says.
    defp ran(state, {ordinal, owner, _, _, _} = spec, plan) do
      moved =
        if owner == "pt", do: [provider_thread(%{"lastRunOrdinal" => ordinal})], else: []

      state |> applied(plan.changes) |> add(runs([spec]) ++ moved)
    end

    defp brings(plan), do: hd(times(plan, ["what the fork did"]))

    @lost %{
      "stopped before its agent got it" => {"interrupted", @unsent},
      "failed before its agent got it" => {"failed", @unsent},
      "failed on a runtime that never started it" =>
        {"failed", %{"startedAt" => nil, "driver" => "claudeAgent"}},
      "asked again" => {"failed", Map.put(@unsent, "askedAgainByRunId", "run-3")},
      "cancelled as it was prepared" => {"cancelled", %{"startedAt" => nil}}
    }

    for {how, {status, extra}} <- @lost do
      @tag :tmp_dir
      test "goes along with the next message when its run was #{how}, once" do
        first = plan_run(waiting(), 2)
        assert brings(first) == 1

        lost = {2, "pt", unquote(status), "two", unquote(Macro.escape(extra))}
        state = ran(waiting(), lost, first)
        assert Handoff.fresh_refusal(state) =~ "Work merged"
        second = plan_run(state, 3)
        assert brings(second) == 1
        # An agent new to the thread gets it from the run that lost it no second time.
        assert brings(plan_run(state, 3, "po")) == 1

        # Run 3 took it along: run 4 is not told again.
        state = ran(state, {3, "pt", "completed", "three", @began}, second)
        assert brings(plan_run(state, 4)) == 0
        assert Handoff.fresh_refusal(state) == nil
      end
    end

    @tag :tmp_dir
    test "goes with its run when that is started again after a restart" do
      first = plan_run(waiting(), 2)
      again = ran(waiting(), {2, "pt", "queued", "two", %{"startedAt" => nil}}, first)
      assert brings(plan_run(again, 2)) == 1
    end

    @tag :tmp_dir
    test "goes to whichever agent the next message is for, once" do
      state =
        waiting() |> ran({2, "po", "failed", "two", @unsent}, plan_run(waiting(), 2, "po"))

      assert brings(plan_run(state, 3)) == 1
      assert brings(plan_run(state, 3, "px")) == 1
    end

    # A run that began may hold it, however it ended.
    for {status, extra} <- [
          {"completed", %{}},
          {"failed", %{"startedAt" => "2026-10-01T10:02:00Z"}},
          {"interrupted", %{"startedAt" => "2026-10-01T10:02:00Z"}}
        ] do
      @tag :tmp_dir
      test "is not sent again to the agent that got it in a run that #{status}" do
        run = {2, "pt", unquote(status), "two", unquote(Macro.escape(extra))}
        state = ran(waiting(), run, plan_run(waiting(), 2))
        plan = plan_run(state, 3)
        refute plan.new_conversation
        assert brings(plan) == 0
        assert Handoff.merges_waiting(state) == []
      end
    end

    @tag :tmp_dir
    test "is part of the history a new conversation is handed" do
      state =
        waiting() |> ran({2, "pt", "completed", "two", @began}, plan_run(waiting(), 2))

      taken_over = plan_run(state, 3, "po")
      assert taken_over.context =~ "User: two"
      assert brings(taken_over) == 1
      assert taken_over.context =~ "Fork fork"

      lost = add(state, [provider_thread(%{"nativeThreadRef" => nil, "lastRunOrdinal" => 2})])
      assert brings(plan_run(lost, 3)) == 1

      # A pull request's description is written from what was done here alone.
      assert Handoff.transcript(state, 3) =~ "what the fork did"
      refute Handoff.transcript(state, 3, 0, 60_000, captured: false) =~ "what the fork did"
    end

    @tag :tmp_dir
    test "is brought as its lost run was to get it once the fork is gone" do
      first = plan_run(waiting(), 2)

      state =
        waiting()
        |> ran({2, "pt", "failed", "two", @unsent}, first)
        |> then(fn state ->
          [transfer] = HalC2.StreamState.list(state, "context-transfer")
          add(state, [{"context-transfer", Map.put(transfer, "sourceThreadId", "gone")}])
        end)

      plan = plan_run(state, 3)
      assert plan.context =~ "From the fork \"Fork fork\":"
      assert brings(plan) == 1
    end

    @tag :tmp_dir
    test "keeps to one limit, whichever run brings it and however many were lost" do
      long = String.duplicate("much work ", 9_000)
      :ok = fork("long", long)
      :ok = fork("longer", long)
      merges = [merge_back("merge", "long"), merge_back("merge-2", "longer")]
      before = runs([{1, "pt", "completed", "one", %{}}]) ++ [provider_thread(%{})]

      one = state(before ++ Enum.take(merges, 1))
      first = plan_run(one, 2)
      lost = plan_run(ran(one, {2, "pt", "failed", "two", @unsent}, first), 3)
      both = plan_run(state(before ++ merges), 2)

      for plan <- [lost, both] do
        assert plan.context =~ "much work"
        assert String.length(plan.context) <= String.length(first.context) + 1_000
      end

      assert both.context =~ "Fork long\""
      assert both.context =~ "Fork longer\""
    end
  end

  # #3754: a rewind past a `/clear` puts messages back in the thread that a conversation
  # opened or gone on with while the `/clear` stood never got.
  describe "after a rewind past a /clear" do
    # A thread as its steps leave it: `{provider thread, text}` runs next, with how it
    # ended, extra run fields, the first run its delta covered (`from`) and a message
    # steered into it (`steer`), and `{:rewind, n}` goes
    # back to run `n`. Each step is a minute on. Every provider here is a Claude.
    defp history(steps) do
      {entities, _runs} =
        steps
        |> Enum.with_index(1)
        |> Enum.reduce({[], []}, fn {step, minute}, {entities, runs} ->
          {added, runs} = step(step, "2026-10-01T10:#{10 + minute}", runs)
          {entities ++ added, runs}
        end)

      entities
    end

    defp step({:rewind, target}, minute, runs) do
      {kept, dropped} = Enum.split_with(runs, &(&1 <= target))
      at = minute <> ":00Z"

      {for(
         n <- dropped,
         do: {"run", %{"id" => "run-#{n}", "status" => "rolled_back", "completedAt" => at}}
       ), kept}
    end

    defp step({owner, text}, minute, runs),
      do: step({owner, text, "completed", %{}}, minute, runs)

    defp step({owner, text, status, extra}, minute, runs) do
      # Ordinals go on past the runs a rewind dropped.
      n = Process.get(:ordinal, 0) + 1
      Process.put(:ordinal, n)
      id = "run-#{n}"
      message = %{"runId" => id, "createdAt" => minute <> ":00Z"}

      {recorded, fields} = Map.split(extra, [:from, :steer])

      # The delta the run was handed, from the first run it had missed.
      delta =
        for {:from, from} <- recorded,
            do:
              {"context-handoff",
               %{
                 "id" => "context-handoff:#{id}",
                 "coveredRunOrdinals" => %{"from" => from, "to" => n - 1}
               }}

      steer =
        for {:steer, text} <- recorded,
            do:
              {"message",
               Map.merge(message, %{"id" => "steer-#{n}", "role" => "user", "text" => text})}

      run = %{
        "id" => id,
        "ordinal" => n,
        "status" => status,
        "providerThreadId" => owner,
        "providerInstanceId" => "claudeAgent",
        "rootNodeId" => "node-#{n}",
        "activeAttemptId" => "attempt-#{n}",
        "userMessageId" => "user-#{n}",
        "sentTokens" => 10,
        "startedAt" => minute <> ":01Z",
        "completedAt" => minute <> ":30Z"
      }

      turn = %{
        "id" => "pturn-#{n}",
        "ordinal" => n,
        "providerThreadId" => owner,
        "status" => status,
        "nativeTurnRef" => %{"nativeId" => "native-#{n}"},
        "tokenUsage" => %{"usedTokens" => 10, "maxTokens" => 1_000_000}
      }

      {[
         {"node", %{"id" => "node-#{n}", "runId" => id, "startedAt" => minute <> ":00Z"}},
         {"run-attempt",
          %{"id" => "attempt-#{n}", "status" => status, "providerTurnId" => "pturn-#{n}"}},
         {"provider-turn", turn},
         {"message",
          Map.merge(message, %{"id" => "user-#{n}", "role" => "user", "text" => text})},
         {"message",
          Map.merge(message, %{
            "id" => "assistant-#{n}",
            "role" => "assistant",
            "text" => "answer #{n}",
            "createdAt" => minute <> ":20Z"
          })},
         {"run", Map.merge(run, fields)}
       ] ++ delta ++ steer, runs ++ [n]}
    end

    # The user's messages run `next` is handed on "pt", in order, and the plan.
    defp restored(steps, fields, imported \\ []) do
      Process.delete(:ordinal)
      entities = imported ++ history(steps) ++ [provider_thread(fields)]
      next = Process.get(:ordinal, 0) + 1
      plan = plan_run(state(entities), next)

      {plan.context
       |> to_string()
       |> then(&Regex.scan(~r/^User: (.*)$/m, &1, capture: :all_but_first))
       |> List.flatten(), plan}
    end

    test "a conversation opened after the /clear gets the messages that are back" do
      steps = [
        {"po", "one"},
        {"po", "two"},
        {"po", "/clear"},
        {"pt", "four"},
        {"po", "five"},
        {:rewind, 2}
      ]

      assert {["one", "two"], plan} = restored(steps, %{"lastRunOrdinal" => 4})
      refute plan.new_conversation
      assert plan.unconfirmed_since == 0

      assert [{"context-handoff", _, _}, {"turn-item", "turn-item:handoff:run-6", _}] =
               plan.changes

      # What came after the rewind goes along, in order, and nothing twice.
      assert {["one", "two", "six"], _} =
               restored(steps ++ [{"po", "six"}], %{"lastRunOrdinal" => 4})

      # Once it has them, no later run hands them over again.
      assert {[], _} = restored(steps ++ [{"pt", "six"}], %{"lastRunOrdinal" => 6})

      assert {["seven"], _} =
               restored(steps ++ [{"pt", "six"}, {"po", "seven"}], %{"lastRunOrdinal" => 6})
    end

    test "a conversation from before the /clear gets only what it had not seen" do
      steps = [
        {"pt", "one"},
        {"po", "two"},
        {"po", "/clear"},
        {"pt", "four", "completed", %{from: 2}},
        {"po", "five"},
        {:rewind, 2}
      ]

      assert {["two"], plan} = restored(steps, %{"lastRunOrdinal" => 4})
      assert plan.unconfirmed_since == 1
    end

    test "a /clear that stands still keeps what came before it back" do
      steps = [{"po", "one"}, {"po", "/clear"}, {"pt", "three"}, {"po", "four"}, {:rewind, 3}]
      assert {[], _} = restored(steps, %{"lastRunOrdinal" => 3})

      # An earlier one does too, when a later one is taken back.
      steps = [
        {"po", "one"},
        {"po", "/clear"},
        {"po", "three"},
        {"po", "/clear"},
        {"pt", "five"},
        {"po", "six"},
        {:rewind, 3}
      ]

      assert {["three"], _} = restored(steps, %{"lastRunOrdinal" => 5})
    end

    test "a conversation the rewind took back with the /clear holds its messages already" do
      steps = [{"pt", "one"}, {"pt", "/clear"}, {"pt", "three"}, {:rewind, 1}]
      assert {[], _} = restored(steps, %{"lastRunOrdinal" => 1})
      assert {["four"], _} = restored(steps ++ [{"po", "four"}], %{"lastRunOrdinal" => 1})
    end

    test "a conversation whose own /clear another's rewind took back gets its own runs again" do
      steps = [{"po", "one"}, {"pt", "two"}, {"pt", "/clear"}, {"po", "four"}, {:rewind, 1}]
      assert {["one"], _} = restored(steps, %{"lastRunOrdinal" => 3})

      steps = [
        {"po", "one"},
        {"pt", "two", "completed", %{from: 1}},
        {"po", "three"},
        {"pt", "/clear", "completed", %{from: 3}},
        {"po", "five"},
        {:rewind, 3}
      ]

      assert {["one", "two", "three"], _} = restored(steps, %{"lastRunOrdinal" => 4})
    end

    test "each of several rewinds is caught up with" do
      steps = [
        {"po", "one"},
        {"po", "/clear"},
        {"pt", "three"},
        {"po", "four"},
        {:rewind, 1},
        {"po", "five"},
        {"po", "/clear"},
        {"pt", "seven", "completed", %{from: 4}},
        {"po", "eight"},
        {:rewind, 5}
      ]

      assert {["one", "five"], _} = restored(steps, %{"lastRunOrdinal" => 7})
    end

    # Its session never took the message, and the next run finds where it stood before.
    test "a run that never started says nothing of what the conversation holds" do
      unstarted = {"pt", "four", "failed", %{"startedAt" => nil, from: 2}}

      steps = [
        {"pt", "one"},
        {"po", "two"},
        {"po", "/clear"},
        unstarted,
        {"po", "five"},
        {:rewind, 2}
      ]

      assert {["two"], _} = restored(steps, %{"lastRunOrdinal" => 4})
    end

    test "a /clear sent into a run and one that failed count as they do for any handoff" do
      steps = fn status, extra ->
        [{"po", "one"}, {"po", "two", status, extra}, {"pt", "three"}, {"po", "four"}] ++
          [{:rewind, 1}]
      end

      assert {["one"], _} =
               restored(steps.("completed", %{steer: "/clear"}), %{"lastRunOrdinal" => 3})

      # A failed one kept nothing back, so "pt" was handed the first message.
      failed = [
        {"po", "one"},
        {"po", "/clear", "failed", %{}},
        {"pt", "three", "completed", %{from: 1}},
        {"po", "four"},
        {:rewind, 1}
      ]

      assert {[], _} = restored(failed, %{"lastRunOrdinal" => 3})
    end

    # Background work keeps the conversation, so the unconfirmed handoff goes into it again.
    test "an unconfirmed handoff sent again reaches back to what the /clear kept back" do
      steps = [
        {"pt", "one"},
        {"po", "two"},
        {"po", "/clear"},
        {"pt", "four", "completed", %{from: 2}},
        {"po", "five"},
        {"pt", "six", "failed", %{from: 5}},
        {"po", "seven"},
        {:rewind, 2}
      ]

      fields = %{
        "lastRunOrdinal" => 6,
        "unconfirmedRunId" => "run-6",
        "unconfirmedSince" => 4,
        "pendingBackgroundTasks" => [%{"taskId" => "task-1", "taskType" => "local_bash"}]
      }

      assert {["two"], plan} = restored(steps, fields)
      refute plan.new_conversation
      assert plan.unconfirmed_since == 1
    end

    test "the imported history follows the same rule" do
      steps = [{"po", "/clear"}, {"pt", "two"}, {"po", "three"}, {:rewind, 0}]
      fields = %{"firstRunOrdinal" => 2, "lastRunOrdinal" => 2}
      imported = ["Fix the cart", "Fixed the total"]

      {[], plan} = restored(steps, fields, cart())
      assert times(plan, imported) == [1, 1]

      # Not to a conversation that had it before the `/clear`.
      steps = [{"pt", "one"}, {"po", "/clear"}, {"pt", "three", "completed", %{from: 2}}]
      steps = steps ++ [{"po", "four"}, {:rewind, 1}]
      {[], plan} = restored(steps, %{"firstRunOrdinal" => 1, "lastRunOrdinal" => 3}, cart())
      assert times(plan, imported) == [0, 0]

      # The agent's own session holds it whatever another cleared, but not past its own.
      own = %{"firstRunOrdinal" => nil, "importedTranscript" => "1:2:3:4"}
      {[], plan} = restored(steps, Map.put(own, "lastRunOrdinal", 3), cart())
      assert times(plan, imported) == [0, 0]

      steps = [{"po", "/clear"}, {"pt", "two"}, {"po", "three"}, {:rewind, 0}]
      {[], plan} = restored(steps, Map.put(own, "lastRunOrdinal", 2), cart())
      assert times(plan, imported) == [0, 0]

      steps = [{"pt", "/clear"}, {"po", "two"}, {:rewind, 0}]
      {[], plan} = restored(steps, Map.put(own, "lastRunOrdinal", 1), cart())
      assert times(plan, imported) == [1, 1]
    end

    # Run 2 opened it and was not answered; background work keeps it.
    test "the conversation after an imported session's rewind to its start holds none of it" do
      steps = [{"pt", "one"}, {:rewind, 0}, {"pt", "two", "failed", %{}}]

      fields = %{
        "firstRunOrdinal" => nil,
        "importedTranscript" => "1:2:3:4",
        "nativeSinceRunOrdinal" => 2,
        "lastRunOrdinal" => 2,
        "unconfirmedRunId" => "run-2",
        "unconfirmedSince" => 0,
        "pendingBackgroundTasks" => [%{"taskId" => "task-1", "taskType" => "local_bash"}]
      }

      {_, plan} = restored(steps, fields, cart())
      refute plan.new_conversation
      assert times(plan, ["Fix the cart", "Fixed the total"]) == [1, 1]
    end

    # What run `next` is handed on "pt", whose conversation a native fork opened in run
    # `target`: the user's messages, how often each imported one, and the plan. The runs
    # before `target` are the source's, copied: "source-pt" ran them in the conversation
    # that was forked, "source-po" in another.
    defp forked(steps, target, fields) do
      transfer =
        {"context-transfer",
         %{
           "id" => "transfer",
           "type" => "fork",
           "status" => "consumed",
           "targetRunId" => "run-#{target}",
           "resolution" => %{"strategy" => "native_fork"}
         }}

      fields = Map.merge(%{"firstRunOrdinal" => target}, fields)
      {messages, plan} = restored(steps, fields, cart() ++ [transfer])
      {messages, times(plan, ["Fix the cart", "Fixed the total"]), plan}
    end

    @busy %{"pendingBackgroundTasks" => [%{"taskId" => "task-1", "taskType" => "local_bash"}]}

    test "a fork whose own /clear is back gets the imported history once" do
      steps = [{"source-pt", "one"}, {"pt", "two"}, {"pt", "/clear"}]

      # Another agent's rewind leaves its conversation as its `/clear` left it.
      others = steps ++ [{"po", "four"}, {:rewind, 1}]
      assert {["one"], [1, 1], plan} = forked(others, 2, %{"lastRunOrdinal" => 3})
      refute plan.new_conversation

      assert {["six"], [0, 0], _} =
               forked(others ++ [{"pt", "five"}, {"po", "six"}], 2, %{"lastRunOrdinal" => 5})

      # Its own takes its conversation back too, which then holds all of it again.
      own = steps ++ [{"pt", "four"}, {:rewind, 2}]
      assert {[], [0, 0], _} = forked(own, 2, %{"lastRunOrdinal" => 2})
    end

    test "a fork keeps what its source's conversation held when another's /clear is back" do
      steps = [{"source-pt", "one"}, {"pt", "two"}, {"po", "three"}, {"po", "/clear"}]

      gone_on = steps ++ [{"pt", "five", "completed", %{from: 3}}, {"po", "six"}, {:rewind, 3}]
      assert {["three"], [0, 0], plan} = forked(gone_on, 2, %{"lastRunOrdinal" => 5})
      assert plan.unconfirmed_since == 2

      not_since = steps ++ [{:rewind, 3}]
      assert {["three"], [0, 0], _} = forked(not_since, 2, %{"lastRunOrdinal" => 2})
    end

    # Run 5 was sent the unconfirmed handoff of run 2 again, so only the fork is sure.
    test "a fork whose first handoff was sent again still holds its source's messages" do
      steps = [
        {"source-pt", "one"},
        {"pt", "two", "failed", %{}},
        {"po", "three"},
        {"po", "/clear"},
        {"pt", "five"},
        {"po", "six"},
        {:rewind, 3}
      ]

      assert {["two", "three"], [0, 0], plan} =
               forked(steps, 2, Map.put(@busy, "lastRunOrdinal", 5))

      refute plan.new_conversation
      assert plan.unconfirmed_since == 1
    end

    test "a /clear that stands in the fork is not touched by one rewound in its source" do
      steps = [{"source-pt", "one"}, {"source-po", "/clear"}, {"pt", "three"}, {"po", "four"}]
      assert {["four"], [0, 0], _} = forked(steps, 3, %{"lastRunOrdinal" => 3})
    end

    # Nothing says what the source's conversation held from before the `/clear`.
    test "a fork gets all from before a /clear it copied once that is back" do
      steps = [{"source-pt", "one"}, {"source-po", "/clear"}, {"pt", "three"}, {"po", "four"}]
      steps = steps ++ [{:rewind, 1}]
      assert {["one"], [1, 1], _} = forked(steps, 3, %{"lastRunOrdinal" => 3})

      # Nor when its own first run never started.
      unstarted = List.replace_at(steps, 2, {"pt", "three", "failed", %{"startedAt" => nil}})
      mark = %{"lastRunOrdinal" => 3, "unconfirmedRunId" => "run-3", "unconfirmedSince" => 2}
      assert {["one"], [1, 1], _} = forked(unstarted, 3, mark)
    end

    test "a fork whose first turn is unconfirmed holds its source's messages" do
      steps = fn extra ->
        [{"source-pt", "one"}, {"pt", "two", "failed", extra}, {"po", "three"}] ++
          [{"po", "/clear"}, {"po", "five"}, {:rewind, 3}]
      end

      mark = %{"lastRunOrdinal" => 2, "unconfirmedRunId" => "run-2", "unconfirmedSince" => 1}

      # Its turn never started, or background work keeps its conversation.
      for {extra, fields} <- [{%{"startedAt" => nil}, mark}, {%{}, Map.merge(mark, @busy)}] do
        assert {["two", "three"], [0, 0], plan} = forked(steps.(extra), 2, fields)
        refute plan.new_conversation
      end

      # Otherwise it is left for a new one, which gets the whole thread once.
      assert {["one", "two", "three"], [1, 1], plan} = forked(steps.(%{}), 2, mark)
      assert plan.new_conversation
    end

    # A conversation opened in place of a fork that failed was handed the thread from its
    # start, and nothing says it is not the fork's but that.
    test "a conversation handed the source's messages did not hold them before" do
      steps = [
        {"source-pt", "one"},
        {"pt", "two", "failed", %{"startedAt" => nil}},
        {"po", "/clear"},
        {"pt", "four", "completed", %{from: 1}},
        {"po", "five"},
        {:rewind, 2}
      ]

      assert {["one" | _], [1, 1], _} = forked(steps, 2, %{"lastRunOrdinal" => 4})
    end

    # Codex keeps the thread it reverted: the one run 3 opened, as run 2 never made the fork.
    test "a conversation opened after a fork that never was is empty once rewound" do
      steps = [
        {"source-pt", "one"},
        {"pt", "two", "failed", %{"startedAt" => nil}},
        {"pt", "three", "completed", %{from: 1}},
        {:rewind, 0}
      ]

      assert {[], [1, 1], _} = forked(steps, 2, %{"lastRunOrdinal" => nil})
    end
  end

  # The latest run that started a fresh session is as far back as any later run is handed
  # the thread.
  describe "after a fresh session" do
    @fresh %{"freshSession" => true}

    test "another agent gets only the turns since, in a new conversation" do
      steps = [{"pt", "one"}, {"po", "two"}, {"po", "three", "completed", @fresh}, {"po", "four"}]

      assert {["three", "four"], plan} = restored(steps, %{"lastRunOrdinal" => 1})
      assert plan.new_conversation
      assert plan.refusal == nil

      # Nor does one that never ran, or a thread's imported history, bring any of it back.
      {messages, plan} =
        restored(
          tl(steps) |> Enum.map(&put_elem(&1, 0, "po")),
          %{"nativeThreadRef" => nil},
          cart()
        )

      assert messages == ["three", "four"]
      assert times(plan, ["Fix the cart", "Fixed the total"]) == [0, 0]
    end

    # What a lost one is given is read as it is lost (`Handoff.fresh_start/2`), in the
    # words another agent gets above.
    test "its own conversation goes on" do
      steps = [{"po", "one"}, {"pt", "two"}, {"pt", "three", "completed", @fresh}, {"pt", "four"}]
      fields = %{"lastRunOrdinal" => 4, "nativeSinceRunOrdinal" => 3}
      {messages, plan} = restored(steps, fields, cart())

      assert {[], false, nil} = {messages, plan.new_conversation, plan.context}
      assert plan.fallback.ordinal == 5
    end

    test "the latest of two is the one that counts" do
      steps = [
        {"po", "one", "completed", @fresh},
        {"po", "two"},
        {"po", "three", "completed", @fresh},
        {"po", "four"}
      ]

      assert {["three", "four"], _} = restored(steps, %{"nativeThreadRef" => nil})
    end

    # One refused before it reached the agent started nothing: it says no `freshSession`.
    test "one that was refused leaves the thread as it was" do
      steps = [{"po", "one"}, {"po", "two", "failed", %{"refused" => true}}, {"po", "three"}]
      assert {["one", "three"], _} = restored(steps, %{"nativeThreadRef" => nil})
    end

    test "a rewind to after it keeps it, and one to before it takes it back" do
      steps = [
        {"pt", "one"},
        {"po", "two"},
        {"po", "three", "completed", @fresh},
        {"po", "four"},
        {"po", "five"}
      ]

      assert {["three", "four"], plan} =
               restored(steps ++ [{:rewind, 4}], %{"lastRunOrdinal" => 1})

      assert plan.new_conversation

      # Claude's conversation from before it holds the thread again, but for run 2.
      assert {["two"], plan} = restored(steps ++ [{:rewind, 2}], %{"lastRunOrdinal" => 1})
      refute plan.new_conversation
    end

    # Claude's conversation of runs 3 and 4 never had what the rewind put back.
    test "a conversation opened after one that was taken back gets what is back" do
      steps = [
        {"po", "one"},
        {"po", "two", "completed", @fresh},
        {"pt", "three"},
        {"po", "four"},
        {:rewind, 1}
      ]

      assert {["one"], _} = restored(steps, %{"lastRunOrdinal" => 3})
    end

    test "a reader of the thread's work reads past it" do
      state = state(turn(1, "one", "1") ++ turn(2, "two", "2"))
      state = applied(state, [{"run", "run-2", %{"s" => @fresh}}])

      refute Handoff.transcript(state, 3) =~ "User: one"
      assert Handoff.transcript(state, 3) =~ "User: two"
      assert Handoff.transcript(state, 3, 0, 10_000, cleared: true) =~ "User: one"
    end

    # The conversation from before it is left, which would end what still runs there.
    test "a run waits for the work a conversation from before it still runs" do
      steps = [{"pt", "one"}, {"po", "two", "completed", @fresh}]
      {_, plan} = restored(steps, Map.put(@busy, "lastRunOrdinal", 1))

      assert plan.refusal == Handoff.left_busy_refusal()
      assert plan.hold
      refute plan.new_conversation
    end
  end

  describe "a fresh session someone sends" do
    test "is refused while work runs in the conversation it would end" do
      state =
        state(
          turn(1, "first", "answer") ++
            [{"thread", %{"id" => "t"}}, native_thread()] ++
            [{"provider-thread", Map.put(@busy, "id", "pt")}]
        )

      plan = fresh_session(state)
      assert plan.refusal == Handoff.left_busy_refusal()
      assert plan.hold

      # Nobody is there to send a scheduled one again: it goes on in the conversation.
      plan = fresh_session(state, %{scheduled?: true})
      assert plan.refusal == nil
      refute plan[:fresh_session]
      refute plan.new_conversation
    end

    # The user's `/clear` can have waited in the queue as the merge came.
    test "is refused while a fork or a merge back waits for the next message" do
      for {type, says} <- [
            {"fork", "This fork has not taken over"},
            {"merge_back", "Work merged"}
          ] do
        waiting = fn status ->
          state(
            turn(1, "first", "answer") ++
              [
                {"thread", %{"id" => "t"}},
                native_thread(),
                {"context-transfer", %{"id" => "x", "type" => type, "status" => status}}
              ]
          )
        end

        assert Handoff.fresh_refusal(waiting.("pending")) =~ says
        plan = fresh_session(waiting.("pending"))
        assert %{"code" => "context_transfer_pending", "message" => message} = plan.refusal
        assert message == Handoff.fresh_refusal(waiting.("pending"))
        refute plan.hold

        assert Handoff.fresh_refusal(waiting.("consumed")) == nil
        assert fresh_session(waiting.("consumed")).refusal == nil
      end
    end

    # A session carried from another machine is never opened, then or later.
    test "settles a carried session without its history" do
      carried = %{"id" => "pt", "carriedSession" => %{"path" => "/moved", "nativeId" => "n"}}
      state = state(turn(1, "first", "answer") ++ [{"provider-thread", carried}])

      assert %{refusal: nil, context: nil, fork: nil} = plan = fresh_session(state)
      settled = applied(state, plan.changes)
      assert HalC2.StreamState.get(settled, "provider-thread")["pt"]["carriedSession"] == nil
    end
  end

  describe "a message too big for a new conversation" do
    defp big_plan(entities, message) do
      state = state([{"provider-thread", %{"id" => "pt"}} | entities])
      ids = %{driver: "codex", run: "run-1", thread: "t", provider_thread: "pt"}

      Handoff.plan(
        state,
        HalC2.StreamState.get(state, "provider-thread")["pt"],
        ids,
        1,
        "2026-10-01T10:09:00Z",
        message
      )
    end

    defp window(tokens),
      do:
        {"provider-turn",
         %{
           "id" => "pturn-0",
           "ordinal" => 0,
           "providerThreadId" => "pt",
           "tokenUsage" => %{"usedTokens" => 0, "maxTokens" => tokens}
         }}

    test "is refused only in a window the provider named" do
      long = %{text: String.duplicate("word ", 100_000), attachments: []}

      assert %{"code" => "context_window_exceeded"} = big_plan([window(128_000)], long).refusal
      assert big_plan([], long).refusal == nil
      assert big_plan([window(1_000_000)], long).refusal == nil
    end

    test "is refused when nothing of the thread fits beside it, in a window the provider named" do
      plan = fn window, chars, files ->
        text = String.duplicate("x", chars)
        state = state([{"provider-thread", %{"id" => "pt"}}, window | turn(1, "one", "1")])
        ids = %{driver: "codex", run: "run-2", thread: "t", provider_thread: "pt"}
        message = %{text: text, attachments: files}
        thread = HalC2.StreamState.get(state, "provider-thread")["pt"]
        Handoff.plan(state, thread, ids, 2, "2026-10-01T10:09:00Z", message)
      end

      # Half of 1,000 tokens stay free for the agent's work.
      assert %{"code" => "conversation_too_large"} = plan.(window(1_000), 1_800, []).refusal
      assert %{refusal: nil, handed_history: true} = plan.(window(1_000), 400, [])
      assert %{"code" => "context_window_exceeded"} = plan.(window(1_000), 2_004, []).refusal

      # A window nobody named is a guess, as is what an image takes of one.
      assert plan.(window(nil), 500_000, []).refusal == nil
      assert plan.(window(1_000), 400, [%{"type" => "image"}]).refusal == nil

      # A thread with nothing before the message has nothing to hand over.
      assert big_plan([window(1_000)], %{text: String.duplicate("x", 1_800), attachments: []}).refusal ==
               nil
    end

    test "is sized by the window the session gave its model until a turn reports one" do
      thread = %{"id" => "pt", "modelWindows" => %{"big" => 500_000, "small" => 32_000}}

      room = fn entities, model ->
        Handoff.room(state(entities), thread, %{text: "", attachments: [], model: model})
      end

      assert %{window: 500_000, reported: false} = room.([], "big")
      assert %{window: 32_000, reserve: 16_000, reported: false} = room.([], "small")
      assert %{window: 128_000, reported: false} = room.([], "unknown")
      assert %{window: 64_000, reported: true} = room.([window(64_000)], "big")
    end

    test "is sized by the window the message's model runs with over an earlier report" do
      room = fn entities, given ->
        message = %{text: "", attachments: [], model: "m", window: given}
        Handoff.room(state(entities), %{"id" => "pt"}, message)
      end

      assert %{window: 500_000, reserve: 125_000, reported: true} =
               room.([window(200_000)], 500_000)

      assert %{window: 1_000_000, reported: false} = room.([], 1_000_000)
      assert %{window: 200_000} = room.([window(200_000)], nil)
    end

    test "keeps an earlier run's answer the room its own model could have filled" do
      windows = %{"wide" => 128_000, "narrow" => 100_000}
      thread = %{"id" => "pt", "modelWindows" => windows}

      run = fn ordinal ->
        {"run",
         %{
           "id" => "run-#{ordinal}",
           "ordinal" => ordinal,
           "providerThreadId" => "pt",
           "status" => "completed",
           "startedAt" => "2026-10-01T10:0#{ordinal}:00Z",
           "sentTokens" => 1_000,
           "modelSelection" => %{"model" => "wide"}
         }}
      end

      turn = fn ordinal, id, usage ->
        {"provider-turn",
         %{
           "id" => id,
           "ordinal" => ordinal,
           "providerThreadId" => "pt",
           "startedAt" => "2026-10-01T10:0#{ordinal}:00.#{id}Z",
           "tokenUsage" => usage
         }}
      end

      message = %{text: "", attachments: [], model: "narrow"}
      room = &Handoff.room(state(&1), thread, message)

      assert %{window: 100_000, reserve: 25_000, held: 66_000} = room.([run.(1), run.(2)])

      # So does a turn after its run's last report, when no report named the window.
      reported = [run.(1), turn.(1, "1", %{"usedTokens" => 5_000}), turn.(1, "2", nil)]
      assert %{reserve: 25_000, held: 37_000} = room.(reported)
    end

    # A file goes to the provider as its path; the agent reads what it needs of it.
    test "is not made of what its attachments are estimated to take" do
      files = for n <- 1..100, do: %{type: "file", name: "f#{n}.txt", size_bytes: 400}

      assert big_plan([window(32_000)], %{text: "look", attachments: files}).refusal == nil

      assert Handoff.room(HalC2.StreamState.new(), nil, %{text: "", attachments: files}).message ==
               100 * 100
    end
  end

  # A turn the provider refused before reading it (Claude's `unsent/2`) leaves the
  # provider thread's `lastRunOrdinal` before it, so the next turn hands it over.
  test "an own run refused before it was read is handed to the next turn, one read is not" do
    run = fn n, status ->
      [
        {"run",
         %{"id" => "run-#{n}", "ordinal" => n, "status" => status, "providerThreadId" => "pt"}},
        {"message",
         %{
           "id" => "user-#{n}",
           "runId" => "run-#{n}",
           "role" => "user",
           "text" => "message #{n}",
           "createdAt" => "2026-10-01T10:0#{n}:00Z"
         }}
      ]
    end

    thread = fn seen ->
      [
        {"thread", %{"id" => "t"}},
        {"provider-thread",
         %{
           "id" => "pt",
           "appThreadId" => "t",
           "lastRunOrdinal" => seen,
           "nativeThreadRef" => %{"driver" => "claudeAgent", "nativeId" => "n"}
         }}
      ]
    end

    assert plan(state(thread.(0) ++ run.(1, "failed")), "message:user-2").context =~ "message 1"

    refute (plan(state(thread.(1) ++ run.(1, "failed")), "message:user-2").context || "") =~
             "message 1"

    refute (plan(state(thread.(0) ++ run.(1, "completed")), "message:user-2").context || "") =~
             "message 1"
  end

  # The core runs every ACP agent but Pi and Muse in one runtime per thread, whatever
  # its driver: a run on OpenCode stops the agent process Cursor left its subagent in.
  test "a run on one ACP agent waits for background work another ACP agent left" do
    left = fn driver ->
      state([
        {"provider-thread", %{"id" => "pt", "driver" => "opencode"}},
        {"provider-thread", %{"id" => "po", "driver" => driver, "providerInstanceId" => driver}},
        {"run",
         %{
           "id" => "run-1",
           "ordinal" => 1,
           "providerThreadId" => "po",
           "status" => "completed",
           "startedAt" => "2026-10-01T10:00:00Z"
         }},
        {"turn-item",
         %{
           "id" => "item-1",
           "runId" => "run-1",
           "providerThreadId" => "po",
           "ordinal" => 1,
           "type" => "subagent",
           "status" => "running"
         }}
      ])
    end

    plan = fn state ->
      ids = %{
        driver: "opencode",
        instance: "opencode",
        run: "run-2",
        thread: "t",
        provider_thread: "pt"
      }

      pt = HalC2.StreamState.get(state, "provider-thread")["pt"]
      Handoff.plan(state, pt, ids, 2, "2026-10-01T11:00:00Z", %{text: "next", attachments: []})
    end

    for driver <- ["cursor", "grok", "antigravity", "acpRegistry"] do
      assert %{"code" => "conversation_busy", "retryable" => true} =
               plan.(left.(driver)).refusal,
             driver
    end

    # Pi, Muse and the other providers each run in a runtime of their own.
    for driver <- ["pi", "muse", "claudeAgent", "codex"] do
      assert plan.(left.(driver)).refusal == nil, driver
    end
  end

  # A process started in one folder, with the work it still runs, and the settings that
  # would start another in its place (`HalC2.Orchestration.LiveSession`).
  describe "a change of what a busy agent runs with" do
    @here %{"cwd" => "/work", "runtimeMode" => "full-access", "modelSelection" => %{}}
    @there %{@here | "cwd" => "/other"}

    defp busy(instance, work, launched \\ @here, trusted \\ true, thread \\ %{}) do
      provider_thread = HalC2.Orchestration.Entities.provider_thread_id(instance, "t")

      state([
        {"thread", Map.put(thread, "id", "t")},
        {"provider-session",
         %{
           "id" => HalC2.Orchestration.Entities.provider_session_id(instance, "t"),
           "providerInstanceId" => instance,
           "launched" => launched,
           "launchedTrusted" => trusted
         }},
        {"provider-thread",
         %{
           "id" => provider_thread,
           "appThreadId" => "t",
           "driver" => instance,
           "providerInstanceId" => instance
         }},
        {"run",
         %{
           "id" => "run-1",
           "ordinal" => 1,
           "providerThreadId" => provider_thread,
           "status" => "completed",
           "startedAt" => "2026-10-01T10:00:00Z"
         }},
        {"turn-item",
         Map.merge(
           %{
             "id" => "item-1",
             "runId" => "run-1",
             "providerThreadId" => provider_thread,
             "ordinal" => 1
           },
           work
         )}
      ])
    end

    @command %{"type" => "command_execution", "status" => "running"}

    defp change(state, from, to), do: Handoff.settings_busy(state, "t", from, to)

    # The driver of an instance the settings add is its own id.
    @tag :tmp_dir
    test "a run on an added instance of an agent waits for the work the runtime they share runs",
         %{tmp_dir: dir} do
      home = Application.fetch_env!(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, dir)
      on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)
      start_supervised!(HalC2.Settings)

      added = %{"cursor_work" => "cursor", "acpRegistry_mine" => "acpRegistry", "pi_work" => "pi"}
      instances = Map.new(added, fn {id, driver} -> {id, %{"driver" => driver}} end)

      {:ok, _} =
        HalC2.Settings.put(%{"providerInstances" => instances}, elem(HalC2.Settings.get(), 1))

      refused? = fn left, taken ->
        ids = %{
          driver: HalC2.Orchestration.driver_for(taken),
          instance: taken,
          thread: "t",
          run: "run-2",
          provider_thread: HalC2.Orchestration.Entities.provider_thread_id(taken, "t")
        }

        Handoff.left_busy(busy(left, @command), ids) != nil
      end

      for {left, taken} <- [
            {"cursor", "acpRegistry_mine"},
            {"acpRegistry_mine", "cursor_work"},
            {"cursor", "cursor_work"},
            {"pi", "pi_work"}
          ],
          do: assert(refused?.(left, taken), "#{left} to #{taken}")

      for {left, taken} <- [{"pi_work", "cursor_work"}, {"cursor_work", "codex"}],
          do: refute(refused?.(left, taken), "#{left} to #{taken}")
    end

    test "is refused while its work runs, and goes through once that has ended" do
      for type <- ~w(command_execution dynamic_tool subagent) do
        work = %{"type" => type, "status" => "running"}
        move = &change(&1, {"claudeAgent", @here}, {"claudeAgent", @there})
        assert move.(busy("claudeAgent", work)) == Handoff.left_busy_refusal(), type
        assert move.(busy("claudeAgent", %{work | "status" => "completed"})) == nil, type
      end
    end

    test "goes through when the process takes it as it runs" do
      asks = %{@here | "runtimeMode" => "approval-required"}
      busy = busy("claudeAgent", @command)
      assert change(busy, {"claudeAgent", @here}, {"claudeAgent", asks}) == nil
      assert change(busy("codex", @command), {"codex", @here}, {"codex", @there}) == nil
    end

    # The thread moved while the turn that started the work still ran.
    test "goes through when it brings the thread back to what the process runs" do
      busy = busy("claudeAgent", @command)
      assert change(busy, {"claudeAgent", @there}, {"claudeAgent", @here}) == nil
    end

    test "goes through when the session never said what it runs with" do
      busy = busy("claudeAgent", @command, nil)
      assert change(busy, {"claudeAgent", @here}, {"claudeAgent", @there}) == nil
    end

    # A thread in no project is trusted, and a sandboxed one never is.
    test "goes through once the trust the process started under is not the project's" do
      move = &change(&1, {"claudeAgent", @here}, {"claudeAgent", @there})
      refusal = Handoff.left_busy_refusal()
      sandboxed = %{"plugin" => %{"sandboxed" => true}}

      for {thread, now} <- [{%{}, true}, {sandboxed, false}] do
        run = &busy("claudeAgent", @command, @here, &1, thread)
        assert move.(run.(now)) == refusal
        assert move.(run.(not now)) == nil
        # Only the runtime knows what a process started under before it was recorded.
        assert move.(run.(nil)) == nil
      end
    end

    test "is refused while the project's trust cannot be read" do
      stored = Application.fetch_env(:hal_c2, :trust_store)
      Application.put_env(:hal_c2, :trust_store, :no_such_store)

      on_exit(fn ->
        case stored do
          {:ok, store} -> Application.put_env(:hal_c2, :trust_store, store)
          :error -> Application.delete_env(:hal_c2, :trust_store)
        end
      end)

      for trusted <- [true, false] do
        busy = busy("claudeAgent", @command, @here, trusted, %{"projectId" => "shop"})
        move = change(busy, {"claudeAgent", @here}, {"claudeAgent", @there})
        assert move == Handoff.left_busy_refusal()
      end
    end

    test "to an agent in a process of its own leaves the work running" do
      busy = busy("claudeAgent", @command)
      assert change(busy, {"claudeAgent", @here}, {"codex", @here}) == nil
      assert change(busy, {"claudeAgent", @here}, {"codex", @there}) == nil
    end

    test "to one that takes over its process is refused" do
      busy = busy("cursor", @command)
      refusal = Handoff.left_busy_refusal()
      assert change(busy, {"cursor", @here}, {"opencode", @here}) == refusal
    end

    # Claude's work goes on while the thread is on Codex: coming back in another folder
    # is what would end it.
    test "back to an agent whose work still runs is refused only when it would end it" do
      busy = busy("claudeAgent", @command)
      assert change(busy, {"codex", @here}, {"claudeAgent", @here}) == nil

      assert change(busy, {"codex", @there}, {"claudeAgent", @there}) ==
               Handoff.left_busy_refusal()
    end
  end
end
