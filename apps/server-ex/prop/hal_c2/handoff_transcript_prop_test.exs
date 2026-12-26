defmodule HalC2.HandoffTranscriptPropTest do
  @moduledoc """
  What `HalC2.Orchestration.Handoff.transcript/5` promises over any thread and budget:
  the transcript never outgrows its budget, even one smaller than its note, and a run
  still running reaches it only when asked (`running: true`, the PR description
  writer's), and a message's context references of any kind read as the markers its
  provider read, with what each captured cut to a share and marked where it was cut,
  never as a link the next agent cannot open (the imported history of
  `legacy_summary/1` too); a record its payload cannot read is unavailable, not a crash;
  a quote's words, a link among them, are left as they are; and the PR writer's
  transcript (`captured: false`) has the markers without what they captured; the history
  starts after the latest native `/clear`, unless the reader asks to reach past it; and a
  run's files are its checkpoint's, then each one only its agent named, once. How a history too long for its budget gives way is
  `HalC2.HandoffHistoryPropTest`'s. A plain `forall`: the transcript is pure over the
  thread's state.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Orchestration.Handoff
  alias HalC2.StreamState

  @chars Enum.map(Enum.concat(?a..?z, ?A..?Z), &<<&1>>)
  # A quote whose words hold a link to the message's first reference.
  @quoted "see [quoted](hal-c2-context://v1/terminal/ctx_0)"
  @quote "[Assistant quote](hal-c2-citation://v1/env/thread/msg?text=#{URI.encode_www_form(@quoted)}&start=0&end=5&prefix=&suffix=)"

  # A budget smaller than the note itself: the transcript still stays inside it.
  property "a budget smaller than the note is still never exceeded",
    numtests: HalC2.Prop.numtests(200) do
    forall [turns, max_chars] <- [turns(), integer(1, 149)] do
      transcript = Handoff.transcript(state(turns), length(turns) + 1, 0, max_chars)
      transcript == nil or String.length(transcript) <= max_chars
    end
  end

  # A thread whose last run is still running: the running-turn reader sees every command
  # it finished and the plain transcript sees none of that run.
  property "a running turn reaches the transcript only when asked",
    numtests: HalC2.Prop.numtests(100) do
    forall [turns, max_chars] <- [turns(), budget()] do
      ordinal = length(turns) + 1
      base = state(turns)

      entities = [
        {"run", %{"id" => "run-#{ordinal}", "ordinal" => ordinal, "status" => "running"}},
        {"turn-item",
         %{
           "id" => "item-running",
           "runId" => "run-#{ordinal}",
           "type" => "command_execution",
           "input" => "check-running",
           "status" => "completed",
           "exitCode" => 0,
           "startedAt" => "2026-10-02T10:00:00Z"
         }}
      ]

      state =
        entities
        |> Enum.with_index(1000)
        |> Enum.reduce(base, fn {{kind, entity}, seq}, state ->
          StreamState.apply_event(state, %{
            seq: seq,
            kind: kind,
            entity: entity["id"],
            patch: %{"s" => entity}
          })
        end)

      plain = Handoff.transcript(state, 1_000_000, 0, max_chars)
      with_running = Handoff.transcript(state, 1_000_000, 0, max_chars, running: true)

      # The running command is the newest step, so a fitted transcript keeps it or says
      # it gave way (nil: less room than the note); a plain one never mentions it.
      (plain == nil or not String.contains?(plain, "check-running")) and
        (with_running == nil or
           (String.length(with_running) <= max_chars and
              (String.contains?(with_running, "check-running") or
                 with_running =~ ~r/left out|condensed|cut/i)))
    end
  end

  # A message referencing anything a draft can carry, captured text of any length and
  # records that went missing or were damaged included (#3378), sometimes after a quote
  # whose words hold a link of their own.
  property "a message's references read as their markers and captured text, never as links",
    numtests: HalC2.Prop.numtests(200) do
    forall [refs, max_chars, quoted?] <- [references(), budget(), boolean()] do
      {text, context} = referencing(refs)
      text = if quoted?, do: "#{@quote} " <> text, else: text
      message = %{"role" => "user", "text" => text, "context" => context}

      state =
        state(
          [
            {"run", %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}},
            {"message",
             Map.merge(message, %{"id" => "m1", "runId" => "run-1", "createdAt" => at(1)})}
          ],
          []
        )

      whole = Handoff.transcript(state, 2)
      cut = Handoff.transcript(state, 2, 0, max_chars)
      bare = Handoff.transcript(state, 2, 0, 60_000, captured: false)
      legacy = Handoff.legacy_summary([Map.put(message, "type", "user_message")])
      # Outside a quote's own words. A budget may cut those in the middle, so in `cut` a
      # reference is told by its label, which ends in a number.
      unquoted = &String.replace(&1, @quoted, "")

      checks = [
        no_links:
          Enum.all?(
            [whole, bare, legacy],
            &(not String.contains?(unquoted.(&1), "hal-c2-context:"))
          ) and not ((cut || "") =~ ~r/\d\]\(hal-c2-context:/),
        quote_verbatim:
          not quoted? or Enum.all?([whole, bare, legacy], &String.contains?(&1, @quoted)),
        quote_not_bound:
          Enum.all?([whole, bare, legacy], &(length(String.split(&1, "; ref=ctx_0]")) == 2)),
        fits: cut == nil or String.length(cut) <= max_chars,
        legacy_fits: String.length(legacy) <= 32_000,
        markers: Enum.all?([whole, legacy], &read_whole?(&1, refs)),
        unavailable: Enum.all?([whole, legacy], &unavailable?(&1, refs)),
        entries_cut: Enum.all?([whole, legacy], &entries_cut?/1),
        bare: read_markers?(bare, refs) and not String.contains?(bare, "<context ")
      ]

      failed = for {name, false} <- checks, do: name

      (failed == [])
      |> when_fail(IO.puts("failed #{inspect(failed)}:\n#{whole}"))
      |> aggregate(Enum.map(refs, &elem(&1, 0)))
    end
  end

  # A bare `/clear` any run may have been sent, on any provider, however its run ended
  # (#3397): only a Claude run that completed cleared its conversation, and the history
  # starts after the latest such run, as a transcript of the runs after it alone does.
  # With `cleared: true` (the PR writer's) it reaches back past it, as if no provider
  # had cleared anything. A run rolled back since takes its `/clear` back with it.
  property "a handoff starts after the latest Claude /clear, unless asked to reach past it",
    numtests: HalC2.Prop.numtests(200) do
    forall [turns, max_chars] <- [turns(), budget()] do
      forall clears <- vector(length(turns), clear()) do
        ordinal = length(turns) + 1
        state = cleared_state(turns, clears)

        since =
          for {{instance, "completed"}, k} <- Enum.with_index(clears, 1),
              instance in ~w(claudeAgent claude-work),
              reduce: 0,
              do: (_ -> k)

        # The same thread with every `/clear` sent in a Codex provider thread, which
        # clears nothing: the runs read the same, under the same instances.
        unclearing = cleared_state(turns, clears, "pt-codex")

        transcript = Handoff.transcript(state, ordinal, 0, max_chars)

        checks = [
          after_clear: transcript == Handoff.transcript(state, ordinal, since, max_chars),
          reaches_past:
            Handoff.transcript(state, ordinal, 0, max_chars, cleared: true) ==
              Handoff.transcript(unclearing, ordinal, 0, max_chars)
        ]

        failed = for {name, false} <- checks, do: name

        (failed == [])
        |> when_fail(IO.puts("failed #{inspect(failed)} since #{since}:\n#{transcript}"))
        |> aggregate(cleared: since > 0)
      end
    end
  end

  # Changes an agent reported, by a path of the repository in one of its spellings or by
  # the same path of another folder, with or without a list of what changed, next to what
  # the checkpoint found. A pool of few paths has them meet; the line names at most ten
  # files.
  property "a run's files are its checkpoint's, then those only its agent named",
    numtests: HalC2.Prop.numtests(300) do
    path = oneof(~w(a.md lib/a.md b.md))

    change =
      {path, oneof(["", "./", "/w/", "/x/"]), oneof([nil, [], [%{"path" => "x"}]]),
       frequency([{4, "completed"}, {1, "failed"}])}

    forall [found, reported] <- [list(path), list(change)] do
      found = Enum.uniq(found)

      changes =
        for {{path, folder, changes, status}, i} <- Enum.with_index(reported) do
          {"turn-item",
           %{
             "id" => "change-#{i}",
             "runId" => "run-1",
             "type" => "file_change",
             "status" => status,
             "fileName" => folder <> path,
             "changes" => changes,
             "startedAt" => at(i)
           }}
        end

      checkpoint =
        {"turn-item",
         %{
           "id" => "cp",
           "runId" => "run-1",
           "type" => "checkpoint",
           "files" => for(path <- found, do: %{"path" => path, "additions" => 1}),
           "completedAt" => at(59)
         }}

      # The thread worked in /w: a name in /x is another file, whatever it ends in.
      only_named =
        for(
          {path, folder, none, "completed"} when none in [nil, []] <- reported,
          folder == "/x/" or path not in found,
          do: {{path, folder == "/x/"}, folder <> path}
        )
        |> Enum.uniq_by(&elem(&1, 0))
        |> Enum.map(&elem(&1, 1))

      expected = Enum.map(found, &(&1 <> " +1 -0")) ++ only_named

      run = {"run", %{"id" => "run-1", "ordinal" => 1, "status" => "completed"}}
      scope = {"checkpoint-scope", %{"id" => "scope", "cwd" => "/w"}}
      transcript = Handoff.transcript(state([scope, run, checkpoint], changes), 2)

      files =
        case String.split(transcript || "", "Files changed: ") do
          [_, files] -> String.split(files, ", ")
          _ -> []
        end

      (files == expected)
      |> when_fail(IO.puts("expected #{inspect(expected)}, got #{inspect(transcript)}"))
      |> aggregate(only_named: only_named != [])
    end
  end

  # A `/clear` sent in a run, or none: on which instance (`claude-work` a Claude one its
  # provider thread names) and how the run ended.
  defp clear do
    frequency([
      {3, nil},
      {2,
       {oneof(["claudeAgent", "claude-work", "codex"]), oneof(~w(completed failed rolled_back))}}
    ])
  end

  # `state/1` of `turns`, with each run `clears` marks sent a bare `/clear` on its instance,
  # in its provider thread (`claudeAgent` names none) or in `provider_thread`.
  defp cleared_state(turns, clears, provider_thread \\ nil) do
    marks = clears |> Enum.with_index(1) |> Map.new(fn {mark, k} -> {"run-#{k}", mark} end)

    provider_threads = [
      {"provider-thread", %{"id" => "pt-claude-work", "driver" => "claudeAgent"}},
      {"provider-thread", %{"id" => "pt-codex", "driver" => "codex"}}
    ]

    turns
    |> rows()
    |> Enum.map(fn
      {"run", run} = row ->
        case marks[run["id"]] do
          nil ->
            row

          {instance, status} ->
            own = if instance != "claudeAgent", do: "pt-#{instance}"

            {"run",
             Map.merge(run, %{
               "providerInstanceId" => instance,
               "providerThreadId" => provider_thread || own,
               "status" => status
             })}
        end

      {"message", %{"role" => "user", "runId" => id} = message} = row ->
        if marks[id], do: {"message", Map.put(message, "text", " /clear ")}, else: row

      row ->
        row
    end)
    |> state(provider_threads)
  end

  # One to eight runs, each a request, sometimes a command, and usually an answer.
  defp turns do
    resize(8, non_empty(list({message_length(), oneof([nil, message_length()]), boolean()})))
  end

  defp message_length do
    frequency([{3, integer(1, 60)}, {3, integer(60, 3_000)}, {2, integer(3_000, 12_000)}])
  end

  defp budget, do: frequency([{1, integer(150, 400)}, {3, integer(400, 16_000)}])

  # The entries in order, as `{index, role, text}`. Each message
  # repeats a character of its own, so a cut end still says whose it is.
  defp entries(turns) do
    turns
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {{request, answer, command}, ordinal} ->
      [
        {:user, request},
        command && {:command, ordinal},
        answer && {:assistant, answer}
      ]
      |> Enum.filter(& &1)
    end)
    |> Enum.with_index()
    |> Enum.map(fn
      {{:user, n}, i} ->
        {i, :user, "User: " <> String.duplicate(Enum.at(@chars, i), n)}

      {{:assistant, n}, i} ->
        {i, :assistant, "Assistant: " <> String.duplicate(Enum.at(@chars, i), n)}

      {{:command, ordinal}, i} ->
        {i, :command, "Command: c#{ordinal}\nExit code: 0"}
    end)
  end

  # Up to ten references, each `{kind, captured length, its record: kept, missing or
  # damaged}`.
  defp references do
    kinds =
      ~w(image file terminal element preview-annotation review-comment mention skill thread
         custom-kind payload-kind)

    resize(
      10,
      non_empty(
        list(
          {oneof(kinds), frequency([{3, integer(0, 200)}, {2, integer(2_000, 6_000)}]),
           frequency([{5, :kept}, {1, :missing}, {1, :damaged}])}
        )
      )
    )
  end

  # The message's text and context: a link per reference, a record for each that has one,
  # its captured text `n` characters of a letter of its own.
  defp referencing(refs) do
    refs = Enum.with_index(refs)

    text =
      Enum.map_join(refs, " and ", fn {{kind, _n, _kept}, i} ->
        "[label #{i}](hal-c2-context://v1/#{kind}/ctx_#{i})"
      end)

    records =
      for {{kind, n, state}, i} <- refs, state != :missing do
        captured = String.duplicate(Enum.at(@chars, i), n)

        Map.merge(
          %{"version" => 1, "contextId" => "ctx_#{i}", "kind" => kind, "label" => "label #{i}"},
          if(state == :kept, do: record(kind, captured), else: damaged(kind))
        )
      end

    {"Look at " <> text, %{"version" => 1, "records" => records}}
  end

  defp record(kind, captured) when kind in ~w(image file),
    do: %{"name" => captured, "mimeType" => "text/plain", "sizeBytes" => 1, "attachmentId" => "a"}

  defp record("terminal", captured),
    do: %{"terminalLabel" => "T", "lineStart" => 1, "lineEnd" => 1, "text" => captured}

  defp record("element", captured),
    do: %{"pageUrl" => "http://x", "tagName" => "div", "htmlPreview" => captured}

  defp record("preview-annotation", captured),
    do: %{"pageUrl" => "http://x", "comment" => captured, "elements" => []}

  defp record("review-comment", captured),
    do: %{
      "filePath" => "a.ex",
      "rangeLabel" => "L1",
      "startIndex" => 1,
      "endIndex" => 2,
      "text" => captured
    }

  defp record("mention", captured), do: %{"path" => captured}
  defp record("skill", captured), do: %{"name" => captured}

  defp record("thread", captured),
    do: %{"title" => captured, "threadId" => "t", "environmentId" => "e"}

  defp record("payload-kind", captured), do: %{"payload" => %{"note" => captured}}
  defp record(_kind, captured), do: %{"note" => captured}

  # A record as an earlier install's import kept it, with what its payload reads missing
  # or of another type (an unknown kind's payload is any JSON, so it has none).
  defp damaged("terminal"), do: %{"terminalLabel" => "T"}
  defp damaged(kind) when kind in ~w(image file skill), do: %{"name" => %{"n" => 1}}
  defp damaged("element"), do: %{"source" => %{"fileName" => %{}}}
  defp damaged("preview-annotation"), do: %{"elements" => ["div"]}
  defp damaged("review-comment"), do: %{"text" => 3}
  defp damaged("mention"), do: %{"path" => %{}}
  defp damaged("thread"), do: %{"title" => [%{}]}
  defp damaged(_kind), do: %{}

  # Every reference reads as its marker, with an entry naming it in the envelope.
  defp read_whole?(text, refs) do
    read_markers?(text, refs) and
      refs
      |> Enum.with_index()
      |> Enum.all?(fn {{kind, _n, _state}, i} ->
        String.contains?(text, ~s(<context kind="#{kind}" id="ctx_#{i}"))
      end)
  end

  defp read_markers?(text, refs) do
    refs
    |> Enum.with_index()
    |> Enum.all?(fn {_ref, i} -> String.contains?(text, "label #{i}; ref=ctx_#{i}]") end)
  end

  # A record that is missing, or damaged in a known kind, is an unavailable entry.
  defp unavailable?(text, refs) do
    refs
    |> Enum.with_index()
    |> Enum.all?(fn {{kind, _n, state}, i} ->
      gone? = state == :missing or (state == :damaged and damaged(kind) != %{})

      gone? ==
        String.contains?(text, ~s(<context kind="#{kind}" id="ctx_#{i}" unavailable="true"/>))
    end)
  end

  # What an entry holds is a share at most, and says so where it was cut.
  defp entries_cut?(text) do
    for [body] <-
          Regex.scan(~r/<context [^>]*[^\/]>\n(.*?)\n<\/context>/s, text, capture: :all_but_first),
        reduce: true do
      ok? ->
        ok? and String.length(body) <= 2_100 and
          (String.length(body) <= 2_040 or body =~ ~r/\[\.\.\. \d+ characters cut here \.\.\.\]/)
    end
  end

  defp at(i), do: "2026-10-01T10:00:#{String.pad_leading("#{i}", 2, "0")}Z"

  defp state(turns), do: turns |> rows() |> state([])

  defp rows(turns) do
    entries = entries(turns)

    turns
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {_turn, ordinal} ->
      [{"run", %{"id" => "run-#{ordinal}", "ordinal" => ordinal, "status" => "completed"}}]
    end)
    |> Kernel.++(Enum.map(entries, &row(&1, entries)))
  end

  # Folds `{kind, entity}` rows into a thread's state, one event each.
  defp state(rows, more) do
    (rows ++ more)
    |> Enum.with_index(1)
    |> Enum.reduce(StreamState.new(), fn {{kind, entity}, seq}, state ->
      StreamState.apply_event(state, %{
        seq: seq,
        kind: kind,
        entity: entity["id"],
        patch: %{"s" => entity}
      })
    end)
  end

  # An entry's row, in its run (counted by the requests before it) at a time that
  # keeps the order.
  defp row({i, role, text}, entries) do
    ordinal = Enum.count(entries, fn {j, r, _} -> j <= i and r == :user end)
    at = "2026-10-01T10:00:#{String.pad_leading("#{i}", 2, "0")}Z"

    case role do
      :command ->
        {"turn-item",
         %{
           "id" => "item-#{i}",
           "runId" => "run-#{ordinal}",
           "type" => "command_execution",
           "input" => "c#{ordinal}",
           "status" => "completed",
           "exitCode" => 0,
           "startedAt" => at
         }}

      _ ->
        [_label, body] = String.split(text, ": ", parts: 2)

        {"message",
         %{
           "id" => "message-#{i}",
           "runId" => "run-#{ordinal}",
           "role" => Atom.to_string(role),
           "text" => body,
           "createdAt" => at
         }}
    end
  end
end
