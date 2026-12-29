defmodule HalC2.UsagePropTest do
  @moduledoc """
  Usage counts every request once (`HalC2.Usage` and `HalC2.Usage.Transcripts`).

  Reading: a transcript read whole gives the same records, and the same count of
  records it could not understand, as the same transcript read as it grew, cut at any
  bytes (mid-line included) and resumed from each read's position. The transcripts are
  Codex rollouts mixing per-request counts, running totals, repeated and re-sent
  counts, requests written only as their own record, and lines longer than the line
  limit, with and without usage in them, and the turns and service tiers each request
  ran under.

  A Codex session whose counter goes back is read as the requests its model made, each
  once, whole or as it grew: `codex_session/0` plays the session itself, with new
  processes counting from zero, processes going on from an earlier total, compactions,
  interrupted requests a later total takes in, and events written again. The expected
  requests are the ones it made, never worked out from the totals it wrote. Turns of a
  newer Codex, which writes a record with its response's id for each request, come
  between those of an older one.

  A history counts each request once at its fullest (`history/0`): copies of a Claude
  request holding more or less of its usage, a Codex response in several rollouts, and a
  Grok turn whose session was copied, however they are spread over transcripts, and
  whichever of those were archived, deleted after a scan or saved before a restart. Grok
  turns of a resumed process, which have an earlier turn's prompt id, count too. What a
  provisional request gets, at any point between scans and restarts, is the last scan's
  totals, each source it read marked as refreshing, or a scan's when there was none.
  Whatever periods scans have covered, a saved answer for one of them holds each day as the
  last scan that read it found it.

  Each request carries the tier it ran under, a request written only as its own record
  included when a later total takes it in.

  Pricing: a request is priced at the rate of the tier that served it, the one its
  rollout recorded or else the one HAL-C2 asked for its turn, and at the standard rate
  when the model has no rate for that tier; above a context size the model lists, at that
  size's rates, and its hour-long cache writes at their own. A bucket's cost is also split
  by that tier and by token type, and the parts add up to it. A bare name its resellers
  list takes each tier from whichever has it, and no price when two differ. The table is
  asked for when it is a day old (a minute, on a refresh), never within a minute of a
  failed ask.

  Scanning: requests that wait on a scan under way are answered once each, by a scan
  of their own window under their own settings; identical ones share one scan, and a
  caller that leaves stops no one else's reply. A history holding a rollout that cannot
  be read on its first read still answers, marked incomplete.

  Plugin accounts: what a plugin's source hands Usage sums per account over the window
  into one row an account, most tokens first, and those rows add up to every request
  and token of the window's records that name an account.

  Windows paths: a folder on a Windows drive is named alike by a Windows MC, whatever
  case and separators it writes the path in, and by a WSL MC reading it through
  `/mnt/<letter>`, so both fingerprint it alike (upstream #24319); a Linux MC outside
  WSL names none.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Usage.{Aggregator, Pricing, Transcripts}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  # Each provider's default home counts too, and must not be this machine's.
  setup do
    empty = HalC2.Test.TmpDir.create!()
    on_exit(fn -> File.rm_rf(empty) end)
    for name <- ["CODEX_HOME", "GROK_HOME"], do: HalC2.Test.Env.put_system(name, empty)
    :ok
  end

  @t0 1_790_000_000_000
  @limit 400

  # --- Windows paths ----------------------------------------------------------------------------

  property "a Windows drive's folder is named alike from Windows and from WSL",
    numtests: HalC2.Prop.numtests(200) do
    forall {letter, upper?, separator, segments} <-
             {range(?a, ?z), boolean(), oneof(["/", "\\"]), list(segment())} do
      drive = if upper?, do: String.upcase(<<letter>>), else: <<letter>>
      windows = drive <> ":" <> Enum.map_join(segments, &(separator <> &1))
      mounted = "/mnt/" <> <<letter>> <> Enum.map_join(segments, &("/" <> &1))
      named = HalC2.Usage.windows_path(windows, {:win32, :nt}, false)

      (named == HalC2.Usage.windows_path(mounted, {:unix, :linux}, true) and
         named == String.upcase(<<letter>>) <> ":" <> Enum.map_join(segments, &("\\" <> &1)) and
         HalC2.Usage.windows_path(mounted, {:unix, :linux}, false) == nil)
      |> when_fail(
        IO.puts("Windows: #{inspect(windows)} WSL: #{inspect(mounted)} → #{inspect(named)}")
      )
    end
  end

  defp segment do
    let chars <-
          non_empty(list(oneof([range(?a, ?z), range(?A, ?Z), range(?0, ?9), ?., ?-, ?\s]))) do
      List.to_string(chars)
    end
  end

  # --- reading ----------------------------------------------------------------------------------

  property "a transcript read as it grew counts what reading it whole counts",
    numtests: HalC2.Prop.numtests(200) do
    forall {events, cuts} <- {events(), cuts()} do
      HalC2.Prop.scratch_home("usage-read")
      HalC2.Prop.put_env(:usage_max_line_bytes, @limit)
      path = Path.join(HalC2.Paths.data_dir(), "rollout-prop.jsonl")
      File.mkdir_p!(Path.dirname(path))
      bytes = rollout(events)

      File.write!(path, bytes)
      whole = Transcripts.read(path, "codex")

      {grown, malformed} = grow(path, bytes, cuts)
      HalC2.Prop.restore_env()

      (grown == whole.records and malformed == whole.malformed and whole.tail == [])
      |> when_fail(
        IO.puts("""
        Events: #{inspect(events)}
        Cuts: #{inspect(cuts)}
        Whole: #{inspect(whole.records)} (#{whole.malformed} malformed)
        Grown: #{inspect(grown)} (#{malformed} malformed)
        """)
      )
      |> aggregate(Enum.map(events, &elem(&1, 0)))
    end
  end

  property "a Codex session counts every request its model made, whatever its counter does",
    numtests: HalC2.Prop.numtests(300) do
    forall {steps, cuts} <- {codex_session(), cuts()} do
      HalC2.Prop.scratch_home("usage-counter")
      path = Path.join(HalC2.Paths.data_dir(), "rollout-prop.jsonl")
      File.mkdir_p!(Path.dirname(path))
      {lines, made} = play(steps)
      bytes = codex_bytes(lines)

      File.write!(path, bytes)
      whole = Transcripts.read(path, "codex")
      {grown, malformed} = grow(path, bytes, cuts)
      # A response written again is the same record again, which counts once by its key.
      counted = Enum.uniq_by(whole.records, &(elem(&1, 5) || make_ref()))
      read = for record <- counted, do: {elem(record, 0), elem(record, 3)}

      (read == made and grown == whole.records and malformed == 0 and whole.malformed == 0)
      |> when_fail(
        IO.puts("""
        Steps: #{inspect(steps)}
        Cuts: #{inspect(cuts)}
        Made: #{inspect(made)}
        Read: #{inspect(read)}
        Grown: #{inspect(grown)}
        """)
      )
      |> aggregate(Enum.map(steps, &elem(&1, 0)))
    end
  end

  # What a Codex session does: `:request` one the model answered, `:interrupted` one cut
  # off (written only as its own record, and taken in by the next total), `:resume` a new
  # process, which counts from zero, `:rewind` a process going on from the total some
  # events back, `:compact` a compaction, `:again` an event some way back written again,
  # `:unmoved` the last total reported again at a later time as the context's size, which
  # takes in none of the requests waiting for a total. `:interrupted` with `:same` is as
  # large as the last total, the size a total that did not move could be mistaken for.
  # `:ledger` is a turn of a newer Codex: each request has a record with its response's
  # id, written `copies` times, and a total too unless it was made by compacting
  # (`:compacting`) or cut off before its total was written (`:cut`). `:request` with
  # `:same` is as large as the last request.
  defp codex_session do
    total = oneof([:counted, :compacting, :cut])

    resize(
      30,
      list(
        frequency([
          {8, {:request, usage()}},
          {2, {:request, :same}},
          {2, {:interrupted, usage()}},
          {2, {:interrupted, :same}},
          {3, {:unmoved}},
          {2, {:resume}},
          {2, {:rewind, integer(1, 6)}},
          {2, {:compact}},
          {2, {:again, integer(0, 6)}},
          {2, {:ledger, resize(3, non_empty(list({usage(), total, integer(1, 2)})))}}
        ])
      )
    )
  end

  # Input, the cached and the written part of it, output, and the reasoning part of it.
  defp usage do
    let {uncached, cached, written, output, reasoning} <-
          {integer(0, 90), integer(0, 90), integer(0, 9), integer(1, 90), integer(0, 90)} do
      {uncached + cached + written, cached, written, output, min(output, reasoning)}
    end
  end

  # The lines the session wrote, and `{time, tokens}` of each request it made, in order.
  # `counter` is the process's own running total, `written` the totals it could go on
  # from, newest first, `known` the total a reader knows of, and `waiting` the requests no
  # total has taken in yet. A request interrupted right after a rewind is left out: nothing
  # written says which total it was added to (`Transcripts.codex/2`). So is one that brings
  # a new process to exactly the last total written: that total written then reads as one
  # that did not move.
  defp play(steps) do
    none = {0, 0, 0, 0, 0}

    start = %{
      at: @t0,
      counter: none,
      written: [],
      known: nil,
      waiting: [],
      events: [],
      made: [],
      last: nil,
      rewound: false
    }

    {lines, s} =
      Enum.flat_map_reduce(steps, start, fn step, s -> play(step, %{s | at: s.at + 1000}) end)

    {lines, Enum.reverse(s.made)}
  end

  defp play({:request, :same}, %{last: nil} = s), do: {[], s}
  defp play({:request, :same}, s), do: play({:request, s.last}, s)

  defp play({:request, usage}, s) do
    # What was interrupted before it and never written as a total of its own is taken in
    # by a total written for it first, as Codex does when the next turn starts.
    {taken, s} = settle(s)
    s = %{s | at: s.at + 1}
    total = add(s.counter, usage)

    # A total that lands on the last one written is that total again to any reader.
    if total == s.known do
      {taken, s}
    else
      line = codex_event(s.at, usage, total)

      {taken ++ [line],
       %{
         s
         | counter: total,
           rewound: false,
           last: usage,
           written: [total | s.written],
           known: total,
           events: [line | s.events],
           made: [{s.at, tokens(usage)} | s.made]
       }}
    end
  end

  defp play({:interrupted, _usage}, %{rewound: true} = s), do: {[], s}

  defp play({:interrupted, :same}, s) do
    case s.written do
      [{_, _, _, output, _} = total | _] when output > 0 -> play({:interrupted, total}, s)
      _ -> {[], s}
    end
  end

  defp play({:interrupted, usage}, s) do
    line = %{
      "type" => "token_usage_record",
      "timestamp" => iso(s.at),
      "payload" => %{"usage" => usage_json(usage)}
    }

    counter = add(s.counter, usage)

    if counter == s.known,
      do: {[], s},
      else: {[line], %{s | counter: counter, waiting: [{s.at, usage} | s.waiting]}}
  end

  defp play({:resume}, s) do
    {taken, s} = settle(s)
    {taken, %{s | counter: {0, 0, 0, 0, 0}, rewound: false}}
  end

  defp play({:rewind, back}, s) do
    {taken, s} = settle(s)
    {taken, %{s | counter: Enum.at(s.written, back, s.counter), rewound: true}}
  end

  # The context's new size: a request of nothing, at the total so far.
  defp play({:compact}, s), do: size(s)

  # After a rewind the last total is not where the process goes on from.
  defp play({:unmoved}, %{written: [total | _], known: total, rewound: false} = s) do
    line = codex_event(s.at, {0, 0, 0, 0, 0}, total)
    {[line], %{s | events: [line | s.events]}}
  end

  defp play({:unmoved}, s), do: {[], s}

  defp play({:again, back}, s), do: {s.events |> Enum.at(back) |> List.wrap(), s}

  defp play({:ledger, requests}, s) do
    {taken, s} = settle(s)
    turn = %{"type" => "turn_context", "payload" => %{"model" => "gpt-prop"}}

    {lines, s} =
      Enum.flat_map_reduce(requests, s, fn {usage, total, copies}, s ->
        at = s.at + 1

        record = %{
          "type" => "token_usage_record",
          "timestamp" => iso(at),
          "payload" => %{"response_id" => "r#{at}", "usage" => usage_json(usage)}
        }

        records = List.duplicate(record, copies)
        s = %{s | at: at, made: [{at, tokens(usage)} | s.made], last: usage}
        counter = add(s.counter, usage)
        reader = s.known || {0, 0, 0, 0, 0}
        known = add(reader, usage)

        case total do
          :counted ->
            event = codex_event(at, usage, counter)
            written = [counter | s.written]
            events = [event | s.events]
            s = %{s | counter: counter, written: written, known: counter, events: events}
            {records ++ [event], %{s | rewound: false}}

          # The next total has it, going on from the one a reader knows.
          :cut when reader == s.counter ->
            {records, %{s | counter: counter, known: known}}

          # No total has it, so the next one is lower than a reader expects.
          _ ->
            {records, %{s | known: known, rewound: true}}
        end
      end)

    {taken ++ [turn] ++ lines ++ [turn], s}
  end

  defp settle(%{waiting: []} = s), do: {[], s}
  defp settle(s), do: size(s)

  defp size(s) do
    line = codex_event(s.at, {0, 0, 0, 0, 0}, s.counter)
    made = for {at, usage} <- s.waiting, do: {at, tokens(usage)}

    {[line],
     %{
       s
       | rewound: false,
         written: [s.counter | s.written],
         known: s.counter,
         events: [line | s.events],
         waiting: [],
         made: made ++ s.made
     }}
  end

  # As the usage page counts a request: input without its cached and written parts.
  defp tokens({input, cached, written, output, reasoning}),
    do: {input - cached - written, cached, written, output, reasoning}

  defp add(a, b),
    do: Enum.zip_with(Tuple.to_list(a), Tuple.to_list(b), &+/2) |> List.to_tuple()

  defp codex_event(at, last, total),
    do: %{
      "type" => "event_msg",
      "timestamp" => iso(at),
      "payload" => %{
        "type" => "token_count",
        "info" => %{
          "last_token_usage" => usage_json(last),
          "total_token_usage" => usage_json(total)
        }
      }
    }

  defp usage_json({input, cached, written, output, reasoning}),
    do: %{
      "input_tokens" => input,
      "cached_input_tokens" => cached,
      "cache_write_input_tokens" => written,
      "output_tokens" => output,
      "reasoning_output_tokens" => reasoning
    }

  defp codex_bytes(lines) do
    meta = %{"type" => "session_meta", "payload" => %{"id" => "prop"}}
    turn = %{"type" => "turn_context", "payload" => %{"model" => "gpt-prop"}}
    Enum.map_join([meta, turn | lines], &line_bytes/1)
  end

  property "a request written only as its own record keeps the tier it ran under",
    numtests: HalC2.Prop.numtests(200) do
    forall events <- interrupted_events() do
      HalC2.Prop.scratch_home("usage-tiers")
      path = Path.join(HalC2.Paths.data_dir(), "rollout-prop.jsonl")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, rollout(events))
      speeds = record_speeds(events)

      # Only a request a later total took in carries its own record's time.
      taken =
        for record <- Transcripts.read(path, "codex").records,
            Map.has_key?(speeds, elem(record, 0)),
            do: record

      wrong = for record <- taken, elem(record, 6) != elem(speeds[elem(record, 0)], 1), do: record
      reconciled = Enum.any?(taken, &(elem(speeds[elem(&1, 0)], 0) == :record))

      (wrong == [])
      |> when_fail(IO.puts("Events: #{inspect(events)}\nWrong: #{inspect(wrong)}"))
      |> collect(if(reconciled, do: :interrupted_requests_taken_in, else: :none))
    end
  end

  # As `events/0`, mostly interrupted requests and the totals that take them in, with
  # the turn or the tier changing between them.
  defp interrupted_events do
    resize(
      25,
      list(
        frequency([
          {4, {:record, integer(1, 9)}},
          {3, {:taken, integer(1, 9)}},
          {2, {:turn, integer(1, 3)}},
          {2, {:tier, oneof(["default", "priority", "ultrafast", nil])}},
          {1, {:count, integer(0, 3), integer(1, 9)}},
          {1, {:alone, integer(0, 3), integer(1, 9)}},
          {1, {:restart, integer(1, 9)}},
          {1, {:resend}}
        ])
      )
    )
  end

  # The kind and speed of each `:record` and `:taken` request, by its own record's time:
  # the tier the rollout last recorded, else the turn it was asked in.
  defp record_speeds(events) do
    {_, speeds} =
      Enum.reduce(events, {%{at: @t0, tier: nil, turn: nil}, %{}}, fn event, {s, speeds} ->
        s = %{s | at: s.at + 1000}

        case event do
          {:tier, tier} ->
            {%{s | tier: speed(tier)}, speeds}

          {:turn, n} ->
            {%{s | turn: "t#{n}"}, speeds}

          {kind, _} when kind in [:record, :taken] ->
            {s, Map.put(speeds, s.at, {kind, s.tier || (s.turn && {:asked, s.turn})})}

          _ ->
            {s, speeds}
        end
      end)

    speeds
  end

  defp speed(tier) when tier in ["fast", "priority"], do: "fast"
  defp speed("ultrafast"), do: "ultrafast"
  defp speed(_tier), do: "standard"

  # Writes `bytes` up to each cut in turn, reading on from the last read's position.
  defp grow(path, bytes, cuts) do
    size = byte_size(bytes)
    points = cuts |> Enum.map(&div(&1 * size, 100)) |> Enum.sort() |> Kernel.++([size])

    {records, malformed, _} =
      Enum.reduce(points, {[], 0, nil}, fn point, {records, malformed, position} ->
        File.write!(path, binary_part(bytes, 0, point))
        read = Transcripts.read(path, "codex", position)
        true = read.resumed or position == nil or elem(position, 0) == 0
        {records ++ read.records, malformed + read.malformed, read.position}
      end)

    {records, malformed}
  end

  defp events do
    resize(
      25,
      list(
        frequency([
          {6, {:count, integer(0, 3), integer(1, 9)}},
          {2, {:alone, integer(0, 3), integer(1, 9)}},
          {2, {:record, integer(1, 9)}},
          {2, {:taken, integer(1, 9)}},
          {1, {:repeat}},
          {1, {:resend}},
          {1, {:restart, integer(1, 9)}},
          {1, {:noise, integer(1, 900), boolean()}},
          {1, {:garbled}},
          {1, {:turn, integer(1, 3)}},
          {1, {:tier, oneof(["default", "priority", "fast", "ultrafast", "flex", nil])}}
        ])
      )
    )
  end

  defp cuts, do: resize(4, list(integer(0, 100)))

  # Codex's lines for `events`: `:count` a request with the running total, `:alone`
  # one without it, `:record` a request written only as its own record (an interrupted
  # turn's, which the running total takes in), `:taken` a request written as its own
  # record and then as a count whose total takes in it and those records, `:repeat` the
  # last count again, `:resend` the first count again, `:restart` a new process whose
  # total is its first request, `:noise` a tool output (past the line limit when long,
  # holding a usage marker when asked), `:garbled` a count cut short, `:turn` a new
  # turn, `:tier` the thread's service tier changing.
  defp rollout(events) do
    meta = %{"type" => "session_meta", "payload" => %{"id" => "prop"}}
    turn = %{"type" => "turn_context", "payload" => %{"model" => "gpt-prop"}}

    {lines, _} =
      Enum.flat_map_reduce(events, %{at: @t0, total: 0, last: nil, first: nil}, fn
        event, s ->
          s = %{s | at: s.at + 1000}
          line(event, s)
      end)

    Enum.map_join([meta, turn | lines], &line_bytes/1)
  end

  defp line({:count, input, output}, s) do
    total = s.total + output
    line = count(s.at, input, output, total)
    {[line], %{s | total: total, last: line, first: s.first || line}}
  end

  defp line({:alone, input, output}, s) do
    line = count(s.at, input, output, nil)
    {[line], %{s | last: line}}
  end

  defp line({:record, output}, s), do: {[record(s.at, output)], %{s | total: s.total + output}}

  defp line({:taken, output}, s) do
    total = s.total + output
    # The count a millisecond on: only the record has the request's own time, which a
    # count replayed later (`:repeat`, `:resend`) never carries.
    line = count(s.at + 1, 0, output, total)
    {[record(s.at, output), line], %{s | total: total, last: line, first: s.first || line}}
  end

  defp line({:repeat}, s), do: {List.wrap(s.last), s}
  defp line({:resend}, s), do: {List.wrap(s.first), s}

  defp line({:restart, output}, s) do
    line = count(s.at, 0, output, output)
    {[line], %{s | total: output, last: line}}
  end

  defp line({:noise, size, usage?}, s) do
    text = String.duplicate("x", size) <> if(usage?, do: "token_count", else: "")

    {[
       %{
         "type" => "response_item",
         "timestamp" => iso(s.at),
         "payload" => %{"type" => "function_call_output", "output" => text}
       }
     ], s}
  end

  defp line({:garbled}, s),
    do: {[{:raw, ~s({"type":"event_msg","payload":{"type":"token_count")}], s}

  defp line({:turn, n}, s),
    do:
      {[%{"type" => "turn_context", "payload" => %{"turn_id" => "t#{n}", "model" => "gpt-prop"}}],
       s}

  defp line({:tier, tier}, s),
    do:
      {[
         %{
           "type" => "event_msg",
           "timestamp" => iso(s.at),
           "payload" => %{
             "type" => "thread_settings_applied",
             "thread_settings" => %{"model" => "gpt-prop", "service_tier" => tier}
           }
         }
       ], s}

  defp record(at, output),
    do: %{
      "type" => "token_usage_record",
      "timestamp" => iso(at),
      "payload" => %{"usage" => %{"input_tokens" => 0, "output_tokens" => output}}
    }

  defp count(at, input, output, total) do
    last = %{"input_tokens" => input, "output_tokens" => output}

    info =
      if total,
        do: %{
          "last_token_usage" => last,
          "total_token_usage" => %{last | "output_tokens" => total}
        },
        else: %{"last_token_usage" => last}

    %{
      "type" => "event_msg",
      "timestamp" => iso(at),
      "payload" => %{"type" => "token_count", "info" => info}
    }
  end

  defp line_bytes({:raw, text}), do: text <> "\n"
  defp line_bytes(line), do: JSON.encode!(line) <> "\n"

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  # --- copies --------------------------------------------------------------------------------

  property "a request counts once, at its fullest, wherever its copies are",
    numtests: HalC2.Prop.numtests(60) do
    forall steps <- history() do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("usage-copies")
            rates = Path.join(home, "rates.json")
            File.write!(rates, JSON.encode!(%{"openai/gpt-prop" => price(1)}))
            HalC2.Prop.put_env(:usage_rates_url, rates)
            HalC2.Prop.start_services([HalC2.Usage])

            start = %{
              home: home,
              files: %{},
              gone: MapSet.new(),
              archives: %{},
              made: %{},
              exact: nil,
              wrong: nil
            }

            s = Enum.reduce(steps ++ [{:scan}, {:restart}, {:scan}], start, &spread/2)
            HalC2.Prop.stop_services()

            (s.wrong == nil)
            |> when_fail(IO.puts("Steps: #{inspect(steps)}\nWrong: #{inspect(s.wrong)}"))
          end,
          fn -> steps end
        )
      end
      |> aggregate(Enum.map(steps, &elem(&1, 0)))
    end
  end

  # `:write` puts request `n` of a provider in one of its three transcripts, with `part`
  # of its usage for Claude, and for Grok in the process that began at `part`; `:copy`
  # puts all of one transcript behind another; `:archive` compresses or moves a rollout;
  # `:delete` takes a transcript, archived or not, away once a scan has read it;
  # `:upgrade` gives the running server a new version of its code; `:provisional` asks for
  # the last saved totals.
  defp history do
    provider = oneof(["claude", "codex", "grok"])
    file = integer(1, 3)

    resize(
      25,
      list(
        frequency([
          {8, {:write, provider, file, integer(1, 4), integer(1, 3)}},
          {2, {:copy, provider, file, file}},
          {2, {:archive, file, oneof([:compressed, :moved])}},
          {2, {:delete, provider, file}},
          {2, {:scan}},
          {3, {:provisional}},
          {1, {:restart}},
          {1, {:upgrade}}
        ])
      )
    )
  end

  defp spread(_step, %{wrong: wrong} = s) when wrong != nil, do: s

  defp spread({:write, provider, file, n, part}, s) do
    id = if provider == "grok", do: {provider, n, part}, else: {provider, n}

    append(s, {provider, file}, request_bytes(provider, n, part), %{id => used(provider, n, part)})
  end

  defp spread({:copy, provider, from, to}, s) do
    case s.files[{provider, from}] do
      {bytes, made} when from != to -> append(s, {provider, to}, bytes, made)
      _ -> s
    end
  end

  defp spread({:archive, file, how}, s) do
    path = transcript(s, {"codex", file})

    case s.files[{"codex", file}] do
      {bytes, _made} when bytes != "" ->
        if MapSet.member?(s.gone, {"codex", file}) do
          s
        else
          File.rm!(path)

          {archived, bytes} =
            case how do
              :compressed ->
                {path <> ".zst", IO.iodata_to_binary(:zstd.compress(bytes))}

              :moved ->
                {Path.join([s.home, "codex", "archived_sessions", Path.basename(path)]), bytes}
            end

          File.mkdir_p!(Path.dirname(archived))
          File.write!(archived, bytes)
          archives = Map.put(s.archives, {"codex", file}, archived)
          %{s | gone: MapSet.put(s.gone, {"codex", file}), archives: archives}
        end

      _ ->
        s
    end
  end

  defp spread({:delete, provider, file}, s) do
    s = spread({:scan}, s)
    key = {provider, file}

    cond do
      archived = s.archives[key] ->
        File.rm!(archived)
        %{s | archives: Map.delete(s.archives, key)}

      is_map_key(s.files, key) and not MapSet.member?(s.gone, key) ->
        File.rm!(transcript(s, key))
        %{s | gone: MapSet.put(s.gone, key)}

      true ->
        s
    end
  end

  defp spread({:restart}, s) do
    HalC2.Prop.restart_service(HalC2.Usage)
    s
  end

  defp spread({:upgrade}, s) do
    :sys.suspend(HalC2.Usage)
    :sys.replace_state(HalC2.Usage, &Map.delete(%{&1 | files: :older, rates: :older}, :checked))
    :ok = :sys.change_code(HalC2.Usage, HalC2.Usage, nil, [])
    :sys.resume(HalC2.Usage)
    s
  end

  defp spread({:provisional}, s) do
    asked = usage_summary(s, %{"provisional" => true})
    read? = s.exact && Enum.any?(s.exact["sources"], &(&1["status"] != "missing"))

    case asked do
      {:ok, saved} when read? ->
        expected =
          Map.update!(s.exact, "sources", fn sources ->
            for source <- sources do
              if source["status"] == "missing",
                do: source,
                else: Map.put(source, "refreshing", true)
            end
          end)

        if saved == expected, do: s, else: %{s | wrong: {:provisional, saved, expected}}

      # With nothing saved it is a scan's answer.
      _ ->
        scanned(asked, s)
    end
  end

  defp spread({:scan}, s), do: s |> usage_summary(%{}) |> scanned(s)

  defp usage_summary(s, asked) do
    day = @t0 |> DateTime.from_unix!(:millisecond) |> DateTime.to_date() |> Date.to_iso8601()
    grok = [%{"name" => "GROK_HOME", "value" => Path.join(s.home, "grok")}]

    HalC2.Usage.summary(
      Map.merge(%{"sinceDay" => day, "untilDay" => day, "timeZone" => "UTC"}, asked),
      %{
        "providers" => %{
          "codex" => %{"homePath" => Path.join(s.home, "codex")},
          "claudeAgent" => %{"homePath" => Path.join(s.home, "claude")}
        },
        "providerInstances" => %{"grok" => %{"driver" => "grok", "environment" => grok}}
      }
    )
  end

  defp scanned({:ok, %{"buckets" => buckets, "sources" => sources} = summary}, s) do
    counted =
      Map.new(buckets, fn %{"totals" => t} = b ->
        tokens = {t["uncachedInputTokens"], t["cachedInputTokens"], t["outputTokens"]}
        {b["provider"], {b["records"], tokens}}
      end)

    expected =
      s.made
      |> Enum.group_by(fn {id, _} -> elem(id, 0) end, &elem(&1, 1))
      |> Map.new(fn {provider, used} ->
        {provider,
         {length(used),
          Enum.zip_reduce(Enum.map(used, &Tuple.to_list/1), [], &(&2 ++ [Enum.sum(&1)]))
          |> List.to_tuple()}}
      end)

    if counted == expected and not Enum.any?(sources, & &1["refreshing"]),
      do: %{s | exact: summary},
      else: %{s | wrong: {counted, expected, sources}}
  end

  defp scanned(other, s), do: %{s | wrong: other}

  # A transcript that is archived or gone is not written to again.
  defp append(s, key, bytes, made) do
    if MapSet.member?(s.gone, key) do
      s
    else
      path = transcript(s, key)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes, [:append])

      fullest = fn _id, a, b ->
        Enum.zip_with([Tuple.to_list(a), Tuple.to_list(b)], &Enum.max/1) |> List.to_tuple()
      end

      {held, holds} = Map.get(s.files, key, {"", %{}})
      files = Map.put(s.files, key, {held <> bytes, Map.merge(holds, made, fullest)})
      %{s | files: files, made: Map.merge(s.made, made, fullest)}
    end
  end

  defp transcript(s, {"claude", n}), do: Path.join([s.home, "claude/projects/p", "#{n}.jsonl"])

  defp transcript(s, {"codex", n}),
    do: Path.join([s.home, "codex/sessions", "rollout-#{n}.jsonl"])

  defp transcript(s, {"grok", n}), do: Path.join([s.home, "grok/sessions/s#{n}", "updates.jsonl"])

  # `{uncached, cached, output}` of request `n`: a copy of a Claude request holds a part
  # of the output, and the most cached tokens in the first.
  defp used("claude", n, part), do: {n, n * 10 * (4 - part), n * 100 * part}
  defp used(_provider, n, _part), do: {n, 0, n * 100}

  defp request_bytes("claude", n, part) do
    {input, cached, output} = used("claude", n, part)

    line_bytes(%{
      "type" => "assistant",
      "timestamp" => iso(@t0 + n),
      "requestId" => "req_#{n}",
      "sessionId" => "s",
      "message" => %{
        "id" => "msg_#{n}",
        "model" => "claude-prop",
        "usage" => %{
          "input_tokens" => input,
          "cache_read_input_tokens" => cached,
          "output_tokens" => output
        }
      }
    })
  end

  # Each written by a process of its own, whose totals start from zero.
  defp request_bytes("codex", n, _part) do
    {input, _, output} = used("codex", n, 1)

    record = %{
      "type" => "token_usage_record",
      "timestamp" => iso(@t0 + n),
      "payload" => %{
        "response_id" => "r#{n}",
        "usage" => %{"input_tokens" => input, "output_tokens" => output}
      }
    }

    session = %{"type" => "session_meta", "payload" => %{"id" => "s"}}
    codex_bytes([session, record, count(@t0 + n, input, output, output)])
  end

  defp request_bytes("grok", n, part) do
    {input, _, output} = used("grok", n, part)
    usage = %{"inputTokens" => input, "outputTokens" => output}

    line_bytes(%{
      "params" => %{
        "sessionId" => "s",
        "update" => %{
          "sessionUpdate" => "turn_completed",
          "prompt_id" => "p#{n}",
          "usage" => Map.put(usage, "modelUsage", %{"grok-prop" => usage})
        },
        "_meta" => %{"agentTimestampMs" => @t0 + n * 1000 + part}
      }
    })
  end

  # --- saved totals ---------------------------------------------------------------------------

  property "a saved answer holds each day as the last scan that read it found it",
    numtests: HalC2.Prop.numtests(200) do
    # A scan reads the days from `from` on, each used `n` tokens by then, under one of two
    # filters; `asked` is what is asked for after every one of them.
    period = {integer(0, 20), integer(0, 12)}
    scan = {period, oneof([nil, %{"exclude" => [%{"model" => "m"}]}])}

    forall {scans, asked} <- {resize(12, non_empty(list(scan))), period} do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("usage-saved")

            {_held, wrong} =
              scans
              |> Enum.with_index(1)
              |> Enum.reduce({%{}, nil}, fn {{period, filter}, n}, {held, wrong} ->
                HalC2.Usage.Saved.put(saved_window(period, filter), %{}, saved_summary(period, n))
                held = Map.put(held, filter, joined(held[filter], period, n))

                wrong =
                  wrong ||
                    Enum.find_value([nil, filter], fn filter ->
                      got = HalC2.Usage.Saved.answer(saved_window(asked, filter), %{})
                      expected = saved_days(held[filter], asked)
                      if saved_days(got) != expected, do: {n, filter, got, expected}
                    end)

                {held, wrong}
              end)

            HalC2.Prop.stop_services()

            (wrong == nil)
            |> when_fail(IO.puts("Scans: #{inspect(scans)}\nWrong: #{inspect(wrong)}"))
          end,
          fn -> {scans, asked} end
        )
      end
    end
  end

  # The days a filter's scans have covered without a gap, each with the scan that last read
  # it: one that touches none of them starts over.
  defp joined(held, {from, more}, n) do
    read = Map.new(from..(from + more), &{&1, n})

    if held && Enum.any?(read, fn {day, _} -> held[day] end),
      do: Map.merge(held, read),
      else: read
  end

  defp saved_days(nil, _asked), do: nil

  defp saved_days(held, {from, more}),
    do: if(held[from], do: Map.take(held, Enum.to_list(from..(from + more))))

  defp saved_days(nil), do: nil

  defp saved_days(%{"buckets" => buckets, "sources" => [%{"refreshing" => true}]}) do
    for %{"day" => day, "records" => n} <- buckets, into: %{} do
      {Date.diff(Date.from_iso8601!(day), ~D[2026-08-01]), n}
    end
  end

  defp saved_window({from, more}, filter),
    do: %{
      zone: "UTC",
      since: saved_day(from),
      until: saved_day(from + more),
      hours: nil,
      filter: filter
    }

  defp saved_summary({from, more}, n),
    do: %{
      "buckets" =>
        for(
          day <- from..(from + more),
          do: %{"day" => saved_day(day), "provider" => "claude", "records" => n, "sessions" => 1}
        ),
      "sources" => [
        %{
          "fingerprint" => %{"provider" => "claude"},
          "status" => "ok",
          "distinctSessions" => 1
        }
      ]
    }

  defp saved_day(n), do: ~D[2026-08-01] |> Date.add(n) |> Date.to_iso8601()

  # --- plugin accounts --------------------------------------------------------------------------

  property "a plugin's accounts sum what each used in the window, most tokens first",
    numtests: HalC2.Prop.numtests(200) do
    forall records <- list(plugin_record()) do
      acc =
        Aggregator.new(
          time_zone: "Etc/UTC",
          since_day: "2026-11-02",
          until_day: "2026-11-03",
          rates: %{}
        )

      {source, _acc} =
        HalC2.Usage.aggregate_plugin(
          {"cliproxyapi", %{"records" => records, "countsInTotals" => false}},
          acc,
          "host"
        )

      named =
        for r <- records,
            r["at"] < "2026-11-04",
            r["at"] >= "2026-11-02",
            String.trim(r["account"] || "") != "",
            do: r

      expected =
        named
        |> Enum.group_by(&String.trim(&1["account"]))
        |> Map.new(fn {account, rs} ->
          {account,
           {Enum.sum(Enum.map(rs, & &1["requests"])),
            Enum.sum(Enum.map(rs, &(&1["inputTokens"] + &1["outputTokens"])))}}
        end)

      rows = source["accounts"]
      got = Map.new(rows, &{&1["account"], {&1["requests"], &1["totalTokens"]}})
      order = Enum.map(rows, &{-&1["totalTokens"], &1["account"]})

      (got == expected and order == Enum.sort(order) and length(rows) == map_size(got))
      |> when_fail(IO.puts("Rows #{inspect(rows)}, expected #{inspect(expected)}"))
    end
  end

  # An hour of a plugin's usage: inside the window or a day either side of it, for an
  # account, an account written with spaces round it, or none.
  defp plugin_record do
    let {day, hour, account, model, requests, input, output} <-
          {elements(["01", "02", "03", "04"]), integer(0, 23),
           elements([nil, "", " ", "a@x", " a@x ", "b@x"]), elements(["m1", "m2"]), integer(1, 5),
           integer(0, 1000), integer(0, 1000)} do
      %{
        "at" => "2026-11-#{day}T#{String.pad_leading("#{hour}", 2, "0")}:00:00Z",
        "account" => account,
        "model" => model,
        "requests" => requests,
        "inputTokens" => input,
        "outputTokens" => output
      }
    end
  end

  # --- pricing ----------------------------------------------------------------------------------

  property "a request is priced at the rate of the tier that served it",
    numtests: HalC2.Prop.numtests(200) do
    forall {entry, records, asked} <- {entry(), priced_records(), asked_tiers()} do
      acc =
        Aggregator.new(
          time_zone: "Etc/UTC",
          since_day: "2026-01-01",
          until_day: "2027-12-31",
          rates: Pricing.parse(%{"gpt-prop" => document(entry)}),
          asked_tiers: asked
        )

      acc =
        Enum.reduce(records, acc, fn {speed, totals, one_hour, {provider, count}}, acc ->
          record = {@t0, "gpt-prop", "s", totals, nil, nil, speed, one_hour}
          {true, acc} = Aggregator.add(acc, provider, record, count)

          acc
        end)

      buckets = Aggregator.finish(acc)
      cost = buckets |> Enum.map(& &1["costUsd"]) |> Enum.sum()
      expected = records |> Enum.map(&(entry |> modelled_cost(asked, &1) |> sum())) |> Enum.sum()

      # The same cost by speed and token type, without what cost nothing.
      parts =
        for %{"costParts" => parts} <- buckets,
            {speed, costs} <- parts,
            {type, usd} <- costs,
            reduce: %{},
            do: (acc -> Map.update(acc, {speed, type}, usd, &(&1 + usd)))

      split =
        for {speed, _, _, _} = record <- records,
            speed = with({:asked, turn} <- speed, do: asked[turn]) || "standard",
            {type, usd} <-
              Enum.zip(
                ~w(uncachedInputUsd cachedInputUsd cacheCreationUsd outputUsd),
                entry |> modelled_cost(asked, record) |> Tuple.to_list()
              ),
            usd > 0,
            reduce: %{},
            do: (acc -> Map.update(acc, {speed, type}, usd, &(&1 + usd)))

      (near?(cost, expected) and near?(cost, parts |> Map.values() |> Enum.sum()) and
         Map.keys(parts) == Map.keys(split) and
         Enum.all?(parts, fn {part, usd} -> near?(usd, split[part]) end))
      |> when_fail(
        IO.puts("Cost #{cost}, modelled #{expected}\n#{inspect(parts)}\n#{inspect(split)}")
      )
      |> aggregate(for record <- records, do: if(context(entry, record), do: :long, else: :base))
    end
  end

  property "a bare name takes the tiers its resellers list, unless two list different ones",
    numtests: HalC2.Prop.numtests(200) do
    tier = oneof([nil, 1, 2])

    forall listings <- resize(5, non_empty(list({oneof([1, 1, 1, 2]), tier, tier}))) do
      document =
        for {{base, fast, ultrafast}, i} <- Enum.with_index(listings), into: %{} do
          rates = [{"", base}, {"_priority", fast}, {"_ultrafast", ultrafast}]

          {"reseller#{i}/m",
           for({suffix, rate} when rate != nil <- rates, field <- ~w(input output), into: %{}) do
             {"#{field}_cost_per_token#{suffix}", rate}
           end}
        end

      listed = fn at -> listings |> Enum.map(&elem(&1, at)) |> Enum.reject(&is_nil/1) end
      agree? = Enum.all?(0..2, fn at -> listed.(at) == [] or same?(listed.(at)) end)

      expected =
        if agree?, do: for(at <- 0..2, do: List.first(listed.(at)))

      got =
        with %{standard: s, fast: f, ultrafast: u} <-
               Pricing.lookup(Pricing.parse(document), "m"),
             do: Enum.map([s, f, u], &(&1 && elem(&1, 0)))

      (got == expected)
      |> when_fail(IO.puts("Priced #{inspect(got)}, expected #{inspect(expected)}"))
    end
  end

  defp same?(values), do: Enum.min(values) == Enum.max(values)

  defp near?(a, b), do: abs(a - b) <= 1.0e-9 * max(1, abs(b))
  defp sum(parts), do: parts |> Tuple.to_list() |> Enum.sum()

  # Time is moved by making the loaded rates older. The model is when prices last arrived
  # and when asking for them last failed, in seconds ago.
  property "prices are asked for when they are old, but not within a minute of a failure",
    numtests: HalC2.Prop.numtests(100) do
    minute = 60
    day = 24 * 60 * 60
    wait = oneof([0, 1, minute - 5, minute, day - minute, day])
    load = {boolean(), oneof([:prices, :no_prices, :error]), wait}

    forall loads <- list(load) do
      HalC2.Prop.explain(
        fn ->
          HalC2.Prop.scratch_home("usage-rates")
          test = self()

          {_, _, ok?} =
            Enum.reduce(loads, {Pricing.empty(), {nil, nil}, true}, fn
              {force?, outcome, wait}, {rates, {fetched, failed}, ok?} ->
                rates = older(rates, wait)
                fetched = fetched && fetched + wait
                failed = failed && failed + wait

                HalC2.Prop.put_env(:usage_rates_fetch, fn ->
                  send(test, :asked)

                  case outcome do
                    :prices -> {:ok, %{"openai/gpt-prop" => price(1)}}
                    :no_prices -> {:ok, %{}}
                    :error -> {:error, :down}
                  end
                end)

                old? = fetched == nil or fetched >= if(force?, do: minute, else: day)
                ask? = old? and (failed == nil or failed >= minute)
                rates = Pricing.load(rates, force?)

                asked? =
                  receive do
                    :asked -> true
                  after
                    0 -> false
                  end

                model =
                  cond do
                    not ask? -> {fetched, failed}
                    outcome == :prices -> {0, nil}
                    true -> {fetched, 0}
                  end

                status =
                  cond do
                    ask? and outcome == :prices -> "fresh"
                    ask? and fetched != nil -> "cached"
                    fetched == nil -> "unavailable"
                    true -> rates.status
                  end

                held? = map_size(rates.table) > 0 == (elem(model, 0) != nil)
                {rates, model, ok? and asked? == ask? and held? and rates.status == status}
            end)

          HalC2.Prop.restore_env()
          ok?
        end,
        fn -> "Loads #{inspect(loads)}" end
      )
    end
  end

  defp older(rates, seconds) do
    back = &(&1 && &1 - seconds * 1000)
    %{rates | fetched_at_ms: back.(rates.fetched_at_ms), failed_at_ms: back.(rates.failed_at_ms)}
  end

  # A model's rates: the standard tier's `{input, output, cache_read, cache_creation}`,
  # a Fast tier that is a multiple of it (Claude) or priority rates (OpenAI), with or
  # without a cache read rate of its own, maybe Ultrafast rates, a rate for hour-long cache
  # writes, and the rates above 1,000 and 2,000 tokens: the input's, and maybe the output's
  # and priority ones.
  defp entry do
    rate = integer(1, 9)

    {{rate, rate, rate, rate},
     oneof([
       :none,
       {:multiple, integer(2, 3)},
       {:priority, rate, rate, oneof([nil, rate])}
     ]), oneof([:none, {rate, rate}]), oneof([nil, rate]),
     for(
       size <- [2, 1],
       do: {size, oneof([nil, {rate, oneof([nil, rate]), oneof([nil, {rate, rate}])}])}
     )}
  end

  defp priced_records do
    speed = oneof([nil, "standard", "fast", "ultrafast", {:asked, oneof(["t1", "t2"])}])
    tokens = oneof([integer(0, 50), integer(200, 800)])
    # A Grok turn sums its requests without their number; a plugin's hour says it.
    from = oneof([{"codex", 1}, {"grok", 1}, {"proxy", integer(0, 3)}])
    resize(10, list({speed, {tokens, tokens, tokens, tokens, 0}, tokens, from}))
  end

  defp asked_tiers do
    let tiers <- {oneof([nil, "fast", "ultrafast"]), oneof([nil, "fast", "ultrafast"])} do
      for {turn, tier} <- Enum.zip(["t1", "t2"], Tuple.to_list(tiers)),
          tier,
          into: %{},
          do: {turn, tier}
    end
  end

  # The LiteLLM entry for `entry`.
  defp document({standard, fast, ultrafast, hour, contexts}) do
    long =
      for {size, {input, output, priority}} <- contexts,
          {field, rate} <- [
            {"input_cost_per_token_above_#{size}k_tokens", input},
            {"output_cost_per_token_above_#{size}k_tokens", output},
            {"input_cost_per_token_above_#{size}k_tokens_priority",
             priority && elem(priority, 0)},
            {"output_cost_per_token_above_#{size}k_tokens_priority",
             priority && elem(priority, 1)}
          ],
          rate,
          into: %{"cache_creation_input_token_cost_above_1hr" => hour},
          do: {field, rate}

    Map.merge(document({standard, fast, ultrafast}), long)
  end

  defp document({{input, output, read, write}, fast, ultrafast}) do
    standard = %{
      "input_cost_per_token" => input,
      "output_cost_per_token" => output,
      "cache_read_input_token_cost" => read,
      "cache_creation_input_token_cost" => write
    }

    standard =
      case fast do
        :none ->
          standard

        {:multiple, k} ->
          Map.put(standard, "provider_specific_entry", %{"fast" => k})

        {:priority, i, o, r} ->
          Map.merge(standard, %{
            "input_cost_per_token_priority" => i,
            "output_cost_per_token_priority" => o,
            "cache_read_input_token_cost_priority" => r
          })
      end

    case ultrafast do
      :none ->
        standard

      {i, o} ->
        Map.merge(standard, %{
          "input_cost_per_token_ultrafast" => i,
          "output_cost_per_token_ultrafast" => o
        })
    end
  end

  defp modelled_cost(
         {standard, fast, ultrafast, hour, _} = entry,
         asked,
         {speed, totals, one_hour, _from} = record
       ) do
    speed = with {:asked, turn} <- speed, do: asked[turn]
    {input, out, read, write} = standard
    # A tier's cache rate it does not list keeps the standard ratio to input.
    tier = fn i, o, r ->
      {i, o, r || read / input * i, write / input * i, (hour || write) / input * i}
    end

    long = context(entry, record)
    base = with {i, o, _} <- long, do: tier.(i, o || out, nil)
    base = base || {input, out, read, write, hour || write}

    # A faster tier's rates above the size when it lists them, else its rates below it.
    rate =
      case {speed, fast, ultrafast, long} do
        {"fast", {:multiple, k}, _, _} ->
          base |> Tuple.to_list() |> Enum.map(&(&1 * k)) |> List.to_tuple()

        {"fast", _, _, {_, _, {i, o}}} ->
          tier.(i, o, nil)

        {"fast", {:priority, i, o, r}, _, _} ->
          tier.(i, o, r)

        {"ultrafast", _, {i, o}, _} ->
          tier.(i, o, nil)

        _ ->
          base
      end

    {uncached, cached, creation, output, _} = totals
    {i, o, r, w, h} = rate
    one_hour = min(one_hour, creation)
    {uncached * i, cached * r, (creation - one_hour) * w + one_hour * h, output * o}
  end

  # The rates of the largest listed size the prompt is above, on average when the record
  # sums a known number of requests.
  defp context(_entry, {_, _, _, {"grok", _}}), do: nil

  defp context({_, _, _, _, contexts}, {_, {uncached, cached, creation, _, _}, _, {_, count}}) do
    Enum.find_value(contexts, fn {size, rates} ->
      if (uncached + cached + creation) / max(count, 1) > size * 1000, do: rates
    end)
  end

  # --- scanning ---------------------------------------------------------------------------------

  property "every request waiting on a scan is answered once by a scan of its own",
    numtests: HalC2.Prop.numtests(30) do
    forall {requests, broken?} <-
             {resize(8, non_empty(list({oneof([:week, :day]), oneof([1, 2]), boolean()}))),
              boolean()} do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("usage-scan")
            codex = Path.join(home, "codex")
            write_history(codex, broken?)
            rates = Path.join(home, "rates.json")
            File.write!(rates, JSON.encode!(%{"openai/gpt-prop" => price(1)}))
            HalC2.Prop.put_env(:usage_rates_url, rates)
            test = self()

            HalC2.Prop.put_env(:usage_scan_gate, fn ->
              send(test, {:scan, self()})
              receive do: (:go -> :ok)
            end)

            HalC2.Prop.start_services([HalC2.Usage])
            usage = Process.whereis(HalC2.Usage)
            :erlang.trace(usage, true, [:receive, {:tracer, self()}])

            # Each caller asks in turn, once the one before it is waiting.
            callers =
              for {request, i} <- Enum.with_index(requests) do
                {window, price, _leaves?} = request
                caller = spawn(fn -> send(test, {:reply, i, ask(codex, window, price)}) end)

                receive do
                  {:trace, ^usage, :receive, {:"$gen_call", {^caller, _}, _}} -> :ok
                end

                if i == 0, do: receive(do: ({:scan, ^usage} -> :ok))
                caller
              end

            :erlang.trace(usage, false, [:receive])

            for {{_, _, true}, caller} <- Enum.zip(requests, callers),
                do: Process.exit(caller, :kill)

            scans = release(usage, test)

            replies =
              for i <- Enum.to_list(0..(length(requests) - 1)), into: %{}, do: gather(i, requests)

            HalC2.Prop.stop_services()
            HalC2.Prop.restore_env()

            distinct = requests |> Enum.map(&Tuple.delete_at(&1, 2)) |> Enum.uniq() |> length()

            answered? =
              Enum.all?(Enum.with_index(requests), fn {{window, price, leaves?}, i} ->
                case replies[i] do
                  :left -> leaves?
                  {:ok, summary} -> answers?(summary, window, price, broken?)
                  _ -> false
                end
              end)

            (scans == distinct and answered?)
            |> when_fail(
              IO.puts("""
              Requests: #{inspect(requests)} (broken: #{broken?})
              Scans: #{scans}
              Replies: #{inspect(replies)}
              """)
            )
          end,
          fn -> %{broken: broken?, requests: requests} end
        )
      end
    end
  end

  # Lets the held scan go, with every later one reporting without waiting, and counts
  # the scans once the requests behind it are all done.
  defp release(usage, test) do
    HalC2.Prop.put_env(:usage_scan_gate, fn -> send(test, {:scan, self()}) end)
    send(usage, :go)
    # Queued behind every waiting request, so it returns once they are all answered.
    :sys.get_state(usage)
    1 + count_scans(usage)
  end

  defp count_scans(usage) do
    receive do
      {:scan, ^usage} -> 1 + count_scans(usage)
    after
      0 -> 0
    end
  end

  # A caller that was killed never replies; every other one is answered.
  defp gather(i, requests) do
    case Enum.at(requests, i) do
      {_, _, true} ->
        {i, :left}

      _ ->
        # A request never answered fails the property rather than hanging it.
        receive do
          {:reply, ^i, reply} -> {i, reply}
        after
          60_000 -> {i, :unanswered}
        end
    end
  end

  defp ask(codex, window, price) do
    today = Date.utc_today()
    since = if window == :week, do: Date.add(today, -6), else: today

    HalC2.Usage.summary(
      %{
        "sinceDay" => Date.to_iso8601(since),
        "untilDay" => Date.to_iso8601(today),
        "timeZone" => "UTC"
      },
      %{
        "providers" => %{
          "codex" => %{"homePath" => codex},
          "claudeAgent" => %{"homePath" => codex <> "-none"}
        },
        "providerInstances" => %{},
        "usagePriceOverrides" => %{
          "gpt-prop" => %{
            "inputCostPerMillionTokens" => price,
            "outputCostPerMillionTokens" => price
          }
        }
      }
    )
  end

  defp answers?(summary, window, price, broken?) do
    since = if window == :week, do: Date.add(Date.utc_today(), -6), else: Date.utc_today()
    [codex] = Enum.filter(summary["sources"], &(&1["fingerprint"]["provider"] == "codex"))

    summary["sinceDay"] == Date.to_iso8601(since) and
      codex["status"] == if(broken?, do: "partial", else: "ok") and
      Enum.all?(summary["buckets"], &(abs(&1["costUsd"] - 10 * price / 1_000_000) < 1.0e-12))
  end

  # `broken?` adds a rollout that is not zstd, so no read of it ever succeeds.
  defp write_history(codex, broken?) do
    path = Path.join([codex, "sessions", "rollout-scan.jsonl"])
    File.mkdir_p!(Path.dirname(path))
    at = System.system_time(:millisecond) - 60_000
    meta = %{"type" => "session_meta", "payload" => %{"id" => "scan"}}
    turn = %{"type" => "turn_context", "payload" => %{"model" => "gpt-prop"}}
    File.write!(path, Enum.map_join([meta, turn, count(at, 0, 10, 10)], &line_bytes/1))
    if broken?, do: File.write!(Path.join(Path.dirname(path), "rollout-broken.jsonl.zst"), "x")
  end

  defp price(per_million),
    do: %{
      "input_cost_per_token" => per_million / 1.0e6,
      "output_cost_per_token" => per_million / 1.0e6
    }
end
