defmodule HalC2.UsagePropTest do
  @moduledoc """
  Usage counts every request once (`HalC2.Usage` and `HalC2.Usage.Transcripts`).

  Reading: a transcript read whole gives the same records, and the same count of
  records it could not understand, as the same transcript read as it grew, cut at any
  bytes (mid-line included) and resumed from each read's position. The transcripts are
  Codex rollouts mixing per-request counts, running totals, repeated and re-sent
  counts, requests written only as their own record, and lines longer than the line
  limit, with and without usage in them.

  Scanning: requests that wait on a scan under way are answered once each, by a scan
  of their own window under their own settings; identical ones share one scan, and a
  caller that leaves stops no one else's reply. A history holding a rollout that cannot
  be read on its first read still answers, marked incomplete.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Usage.Transcripts

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @t0 1_790_000_000_000
  @limit 400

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
          {1, {:repeat}},
          {1, {:resend}},
          {1, {:restart, integer(1, 9)}},
          {1, {:noise, integer(1, 900), boolean()}},
          {1, {:garbled}}
        ])
      )
    )
  end

  defp cuts, do: resize(4, list(integer(0, 100)))

  # Codex's lines for `events`: `:count` a request with the running total, `:alone`
  # one without it, `:record` a request written only as its own record, `:repeat` the
  # last count again, `:resend` the first count again, `:restart` a new process whose
  # total is its first request, `:noise` a tool output (past the line limit when long,
  # holding a usage marker when asked), `:garbled` a count cut short.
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

  defp line({:record, output}, s) do
    usage = %{"input_tokens" => 0, "output_tokens" => output}

    record = %{
      "type" => "token_usage_record",
      "timestamp" => iso(s.at),
      "payload" => %{"usage" => usage}
    }

    {[record], s}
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
        receive do
          {:reply, ^i, reply} -> {i, reply}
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
