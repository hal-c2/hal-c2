defmodule HalC2.Usage.Transcripts do
  @moduledoc """
  Reads usage records out of the provider CLIs' own transcripts (Claude Code's
  `projects/**/*.jsonl`, Codex's `sessions/**/*.jsonl`, Grok's
  `sessions/**/updates.jsonl`) for `HalC2.Usage`.

  A record is `{timestamp_ms, model, session_id, totals, reported_cost_usd, dedupe_key,
  speed, one_hour}` with `totals` as `{uncached_input, cached_input, cache_creation, output,
  reasoning}`; `reasoning` is a subset of `output`. `speed` is the tier that served the
  request ("standard", "fast" or "ultrafast"), nil when unknown, or `{:asked, turn_id}`
  for a Codex turn whose rollout recorded no tier. `one_hour` is the part of
  `cache_creation` written to last an hour, which costs more. Files stream line by line,
  and `read/3` reports the byte position it stopped at so a later read of a file that only
  grew resumes there and parses just the appended lines.
  """

  @guard_length 64
  @chunk 65_536
  # A line past this many bytes is not held in memory (`read/3`).
  @max_line_bytes 16 * 1024 * 1024
  @fork_copy_max_gap_ms 1000
  @grok_ticks_per_dollar 10_000_000_000

  @doc """
  `.jsonl` files (and `.jsonl.zst`, as Codex compresses old rollouts), or files named
  `name`, under `root` modified at or after `since_ms`.
  """
  def list(root, since_ms, name \\ nil) do
    case File.ls(root) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn entry ->
          path = Path.join(root, entry)

          case File.lstat(path, time: :posix) do
            {:ok, %{type: :directory}} ->
              list(path, since_ms, name)

            {:ok, info} ->
              if wanted?(entry, name), do: file(path, info, since_ms), else: []

            _ ->
              []
          end
        end)

      _ ->
        []
    end
  end

  defp wanted?(entry, nil), do: String.ends_with?(entry, [".jsonl", ".jsonl.zst"])
  defp wanted?(entry, name), do: entry == name

  defp file(path, %{type: :symlink}, since_ms) do
    case File.stat(path, time: :posix) do
      {:ok, info} -> file(path, info, since_ms)
      _ -> []
    end
  end

  defp file(path, %{type: :regular, size: size, mtime: mtime}, since_ms)
       when mtime * 1000 >= since_ms,
       do: [%{path: path, size: size, mtime_ms: mtime * 1000}]

  defp file(_path, _info, _since_ms), do: []

  @doc """
  Parses one transcript, or returns nil when it cannot be read. `resume` is a
  previous result's `position`; it is used only while the bytes before it are
  unchanged. Records of a trailing line without its newline land in `tail` and are
  read again next time, since the writer may still be appending to it.

  The file streams in chunks, so a line longer than `:usage_max_line_bytes` (a
  tool's output, usually) is passed over rather than held; one that may carry usage
  counts as malformed. `malformed` counts the lines that looked like usage but could
  not be read. A `.zst` file is decompressed as it streams and always read whole.
  """
  def read(path, provider, resume \\ nil) do
    case :file.open(path, [:read, :binary, :raw, {:read_ahead, @chunk}]) do
      {:ok, io} ->
        try do
          if String.ends_with?(path, ".zst"),
            do: read_zstd(io, provider),
            else: read_plain(io, provider, resume)
        after
          :file.close(io)
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp read_plain(io, provider, resume) do
    {start, codex, resumed} =
      case resume do
        {offset, length, hash, codex}
        when offset > 0 and (provider != "codex" or codex != nil) ->
          if guard(io, offset) == {length, hash},
            do: {offset, codex, true},
            else: fresh()

        _ ->
          fresh()
      end

    {:ok, _} = :file.position(io, start)
    read = lines({:plain, io}, provider, start, codex)
    {length, hash} = guard(io, read.offset)

    %{
      records: read.records,
      tail: read.tail,
      malformed: read.malformed,
      position: {read.offset, length, hash, if(provider == "codex", do: read.codex)},
      resumed: resumed
    }
  end

  defp read_zstd(io, provider) do
    {:ok, context} = :zstd.context(:decompress)
    read = lines({:zstd, io, context}, provider, 0, codex_state())

    %{
      records: read.records,
      tail: read.tail,
      malformed: read.malformed,
      position: nil,
      resumed: false
    }
  end

  defp fresh, do: {0, codex_state(), false}

  # A fingerprint of the bytes just before `offset`: a rewritten or replaced file
  # changes them, so a stale position is never resumed.
  defp guard(io, offset) do
    length = min(@guard_length, offset)

    hash =
      case length > 0 && :file.pread(io, offset - length, length) do
        {:ok, bytes} when byte_size(bytes) == length -> :erlang.phash2(bytes)
        false -> 0
        _ -> nil
      end

    {length, hash}
  end

  defp chunk({:plain, io} = reader) do
    case :file.read(io, @chunk) do
      {:ok, data} -> {data, reader}
      :eof -> :eof
    end
  end

  defp chunk({:zstd, io, context}) do
    case :file.read(io, @chunk) do
      {:ok, data} ->
        {inflate(context, data, []), {:zstd, io, context}}

      :eof ->
        {:done, out} = :zstd.finish(context, <<>>)
        {IO.iodata_to_binary(out), :done}
    end
  end

  defp chunk(:done), do: :eof

  defp inflate(context, data, acc) do
    case :zstd.stream(context, data) do
      {:continue, out} -> IO.iodata_to_binary([acc | out])
      {:continue, rest, out} -> inflate(context, rest, [acc | out])
    end
  end

  # `offset` is where the line being assembled starts; `pending` is its bytes so far,
  # or `{:skip, bytes, usage?, tail}` for one past the limit, which is passed over;
  # `tail` is the end of what was passed over, so a marker split across chunks is seen.
  defp lines(reader, provider, offset, codex) do
    read = %{
      provider: provider,
      codex: codex,
      offset: offset,
      pending: "",
      acc: [],
      malformed: 0,
      limit: Application.get_env(:hal_c2, :usage_max_line_bytes, @max_line_bytes)
    }

    read = drain(reader, read)

    {tail, malformed} =
      case read.pending do
        pending when is_binary(pending) and pending != "" ->
          {tail, _, _} = parse(strip(pending), provider, read.codex, [])
          {Enum.reverse(tail), read.malformed}

        # One still being written is read again next time.
        _ ->
          {[], read.malformed}
      end

    %{read | malformed: malformed} |> Map.merge(%{records: Enum.reverse(read.acc), tail: tail})
  end

  # Passes over a line past the limit, `bytes` long without its newline; one that held
  # usage could not be counted.
  defp skip(read, bytes, usage?),
    do: %{
      read
      | offset: read.offset + bytes + 1,
        pending: "",
        malformed: read.malformed + if(usage?, do: 1, else: 0)
    }

  defp drain(reader, read) do
    case chunk(reader) do
      {data, reader} -> drain(reader, feed(data, read))
      :eof -> read
    end
  end

  defp feed(data, read) do
    case :binary.match(data, "\n") do
      {at, 1} ->
        <<part::binary-size(^at), ?\n, rest::binary>> = data

        read =
          case read.pending do
            {:skip, bytes, usage?, tail} ->
              {usage?, _} = scan(usage?, tail, part, read.provider)
              skip(read, bytes + at, usage?)

            pending when byte_size(pending) + at > read.limit ->
              {usage?, _} = scan(false, "", [pending, part], read.provider)
              skip(read, byte_size(pending) + at, usage?)

            pending ->
              line = pending <> part
              {acc, codex, bad} = parse(strip(line), read.provider, read.codex, read.acc)

              %{
                read
                | offset: read.offset + byte_size(line) + 1,
                  pending: "",
                  acc: acc,
                  codex: codex,
                  malformed: read.malformed + bad
              }
          end

        feed(rest, read)

      :nomatch ->
        case read.pending do
          {:skip, bytes, usage?, tail} ->
            {usage?, tail} = scan(usage?, tail, data, read.provider)
            %{read | pending: {:skip, bytes + byte_size(data), usage?, tail}}

          pending when byte_size(pending) + byte_size(data) > read.limit ->
            {usage?, tail} = scan(false, "", [pending, data], read.provider)
            %{read | pending: {:skip, byte_size(pending) + byte_size(data), usage?, tail}}

          pending ->
            %{read | pending: pending <> data}
        end
    end
  end

  # Whether `pieces`, read after `tail`, carry the provider's usage marker, and the new
  # tail: the last bytes, one short of the marker, that a marker could start in.
  defp scan(usage?, tail, pieces, provider) do
    marker = marker(provider)
    keep = byte_size(marker) - 1

    Enum.reduce(List.wrap(pieces), {usage?, tail}, fn piece, {usage?, tail} ->
      edge = tail <> binary_part(piece, 0, min(keep, byte_size(piece)))
      usage? = usage? or String.contains?(edge, marker) or String.contains?(piece, marker)
      {usage?, last(if(byte_size(piece) >= keep, do: piece, else: tail <> piece), keep)}
    end)
  end

  defp last(bytes, n) do
    n = min(n, byte_size(bytes))
    binary_part(bytes, byte_size(bytes) - n, n)
  end

  defp marker("claude"), do: ~s("usage")
  defp marker("grok"), do: ~s("turn_completed")
  defp marker("codex"), do: ~s("token_count")

  defp strip(line) do
    if line != "" and :binary.last(line) == ?\r,
      do: binary_part(line, 0, byte_size(line) - 1),
      else: line
  end

  # Most lines are tool output; a substring check skips them before decoding. A line
  # that looked like usage but is not JSON is malformed: `{acc, codex, malformed}`.
  defp parse(line, "claude", codex, acc) do
    if String.contains?(line, ~s("usage")) do
      case decode(line) do
        nil -> {acc, codex, 1}
        value -> {Enum.reverse(claude(value), acc), codex, 0}
      end
    else
      {acc, codex, 0}
    end
  end

  defp parse(line, "grok", codex, acc) do
    if String.contains?(line, ~s("turn_completed")) do
      case decode(line) do
        nil -> {acc, codex, 1}
        value -> {Enum.reverse(grok(value), acc), codex, 0}
      end
    else
      {acc, codex, 0}
    end
  end

  defp parse(line, "codex", codex, acc) do
    if String.contains?(line, [
         ~s("token_count"),
         ~s("token_usage_record"),
         ~s("turn_context"),
         ~s("session_meta"),
         ~s("thread_settings_applied")
       ]) do
      case decode(line) do
        nil ->
          usage? = String.contains?(line, [~s("token_count"), ~s("token_usage_record")])
          {acc, codex, if(usage?, do: 1, else: 0)}

        value ->
          {records, codex} = codex(value, codex)
          {Enum.reverse(records, acc), codex, 0}
      end
    else
      {acc, codex, 0}
    end
  end

  defp decode(line) do
    case JSON.decode(line) do
      {:ok, %{} = value} -> value
      _ -> nil
    end
  end

  @doc """
  The records of one Claude Code transcript line. Every content block of a message
  repeats the message's usage as it was then, so records share a `message:request` dedupe
  key and the fullest counts (`HalC2.Usage.Aggregator.merge/2`).

  The top-level usage is the executor's alone: an advisor the executor consulted runs
  on another model and appears only in `usage.iterations`, so each advisor call is a
  record of its own under that model (key `message:request:advisor:<index>`).
  """
  def claude(%{"type" => "assistant", "message" => %{"usage" => %{} = usage} = message} = line) do
    with ts when is_integer(ts) <- timestamp(line["timestamp"]),
         # Claude Code's own error replies carry no model.
         model when is_binary(model) and model != "" and model != "<synthetic>" <-
           message["model"] do
      id = string(message["id"])
      request = string(line["requestId"])
      cost = line["costUSD"]
      session = copy(line["sessionId"])
      key = if(id || request, do: "#{id}:#{request}")

      advisors =
        for {%{"type" => "advisor_message", "model" => advisor} = call, index} <-
              Enum.with_index(List.wrap(usage["iterations"])),
            is_binary(advisor) and advisor != "" and advisor != "<synthetic>",
            do:
              {ts, :binary.copy(advisor), session, claude_tokens(call), nil,
               if(key, do: "#{key}:advisor:#{index}"), claude_speed(call), one_hour(call)}

      [
        {ts, :binary.copy(model), session, claude_tokens(usage), if(is_number(cost), do: cost),
         key, claude_speed(usage), one_hour(usage)}
        | advisors
      ]
    else
      _ -> []
    end
  end

  def claude(_), do: []

  # Each call's own usage says the speed that served it: an advisor runs on its own
  # model, so it is fast only when its iteration says so, not because the executor was.
  defp claude_speed(usage), do: if(usage["speed"] == "fast", do: "fast")

  defp claude_tokens(usage),
    do:
      {int(usage["input_tokens"]), int(usage["cache_read_input_tokens"]),
       int(usage["cache_creation_input_tokens"]), int(usage["output_tokens"]), 0}

  defp one_hour(%{"cache_creation" => %{"ephemeral_1h_input_tokens" => written}} = usage),
    do: min(int(written), int(usage["cache_creation_input_tokens"]))

  defp one_hour(_usage), do: 0

  @doc "A fresh Codex reducer state (`codex/2`)."
  def codex_state,
    do: %{
      model: "",
      session: "",
      signature: nil,
      meta: false,
      forked: false,
      anchor: 0,
      total: nil,
      total_at: nil,
      assumed: false,
      ledger: false,
      pending: [],
      seen: %{},
      answered: %{},
      tier: nil,
      turn: nil
    }

  @doc """
  Feeds one Codex rollout line into `state`, returning `{records, state}`.
  `token_count` events carry no model, so it comes from the last `turn_context`.

  A `token_count` carrying the running total (`total_token_usage`) also carries its own
  request (`last_token_usage`), so the total less the request is the total the request
  was added to. That tells apart what a total can do:

    * It was added to the total read before it, or to a later one: the ordinary case. The
      total moved by the request, and by any request of an interrupted turn, written
      only as a `token_usage_record`, which is counted here.
    * It was added to less than the total read before it, or to one read earlier still:
      Codex's counter went back. A session resumed by a new process starts again from
      zero, so the total is the request itself; one that went on from an earlier
      snapshot starts from that snapshot. How far the total moved says nothing then,
      and the request is counted.
    * There is no request in it (no input and no output): Codex says how large the
      context is, which it does after compacting. It is not a request, and the next one
      is added to the total it gives.
    * It is the total read before it, or an event read before (the same time and total):
      Codex wrote it again. It counts nothing and moves nothing, so an old event written
      again after the counter went back is not taken for a new request.

  A counter that went back and lands on exactly the total read before it cannot be told
  from that total written again, and is not counted. A request written only as its own
  record is counted once a total takes it in, going on from the total read before it or
  from zero, and not when the counter goes back in some other way first.

  A `token_usage_record` with a response id is counted as it is read, under a key made of
  the session and that id, since the totals leave out what compacting used and go back
  when a session is resumed. Written again, it is the same request, at its fullest.
  Until the next turn, or the next record without an id, the totals after it count
  nothing and only say where the next request starts from.

  With no running total yet, the first one's request is all that is new, so totals a
  fork inherited are not counted. The requests counted before it are added up as if from
  zero (`assumed`), only to know the same total or an older one when it is written again.
  A lower total is an old event written again, not a counter that went back, unless it is
  later than the last total (`total_at`) or is its own request alone. Without totals,
  unchanged consecutive events are re-emissions. A forked rollout's leading burst of
  copied parent history only sets the baseline (the parent's own file counts it).
  """
  def codex(%{"type" => "session_meta", "payload" => %{} = payload} = line, %{meta: false} = s) do
    s = %{s | meta: true}
    id = payload["id"] || payload["session_id"]
    s = if is_binary(id), do: %{s | session: :binary.copy(id)}, else: s
    ts = timestamp(line["timestamp"])

    if ts && forked?(payload),
      do: {[], %{s | forked: true, anchor: ts}},
      else: {[], s}
  end

  def codex(%{"type" => "turn_context", "payload" => %{} = payload}, state) do
    state = %{state | ledger: false}
    state = if turn = string(payload["turn_id"]), do: %{state | turn: copy(turn)}, else: state

    if model = string(payload["model"]),
      do: {[], %{state | model: :binary.copy(model)}},
      else: {[], state}
  end

  # The tier the thread runs at from here; Codex can leave the first turn's out.
  def codex(
        %{
          "type" => "event_msg",
          "payload" => %{"type" => "thread_settings_applied", "thread_settings" => %{} = settings}
        },
        state
      ),
      do: {[], %{state | tier: tier(settings["service_tier"])}}

  # A request's own record.
  def codex(
        %{"type" => "token_usage_record", "payload" => %{"usage" => %{} = usage} = payload} =
          line,
        state
      ) do
    with ts when is_integer(ts) <- timestamp(line["timestamp"]),
         true <- state.model != "",
         {false, state} <- fork_copy(state, ts) do
      # The tier in force now, which a later total that takes this request in keeps.
      request = {ts, state.model, counts(usage), speed(state)}

      case string(payload["response_id"]) do
        id when id in [nil, ""] ->
          {[], %{state | ledger: false, pending: state.pending ++ [request]}}

        id ->
          key = "codex:#{state.session}:#{id}"
          identified = for record <- records([request], state), do: put_elem(record, 5, key)

          # Written again, it adds only what the copies before it did not hold.
          held = Map.get(state.answered, hash(id), zero())
          tokens = counts(usage)
          fullest = zip(held, tokens, &max/2)

          moved =
            state.pending
            |> Enum.reduce(state, &added(&2, elem(&1, 2)))
            |> added(minus(tokens, held))
            |> put_in([:answered, hash(id)], fullest)

          {records(state.pending, state) ++ identified,
           dated(%{moved | ledger: true, pending: []}, ts)}
      end
    else
      {true, state} -> {[], state}
      _ -> {[], state}
    end
  end

  def codex(
        %{"type" => type, "payload" => %{"type" => "token_count", "info" => %{} = info}} = line,
        state
      )
      when type != "session_meta" do
    with %{} = signature <- info["last_token_usage"],
         ts when is_integer(ts) <- timestamp(line["timestamp"]),
         true <- state.model != "" do
      last = counts(signature)
      running = if is_map(info["total_token_usage"]), do: counts(info["total_token_usage"])
      {copy?, state} = fork_copy(state, ts)

      cond do
        running && ts in Map.get(state.seen, total_key(running), []) ->
          {[], state}

        state.ledger and not copy? ->
          # The request counted when its own record was read.
          state = if running, do: dated(%{state | total: running, pending: []}, ts), else: state
          {[], if(running, do: noted(state, ts, running), else: state)}

        not copy? and written_again?(state, ts, last, running) ->
          {[], state}

        true ->
          {records, counted} = count(state, ts, last, running, signature, copy?)
          # A total that did not move took in none of the requests waiting for one.
          same? = running != nil and running == state.total
          counted = %{counted | pending: if(same?, do: state.pending, else: [])}

          counted =
            if same? or counted.total != state.total, do: dated(counted, ts), else: counted

          {records, if(running, do: noted(counted, ts, running), else: counted)}
      end
    else
      _ -> {[], state}
    end
  end

  def codex(_line, state), do: {[], state}

  # `state` once `running` was read at `ts`. A rollout has thousands of totals, and every
  # rollout's are kept between scans, so a total is kept as a hash.
  defp noted(state, ts, running),
    do: %{
      state
      | seen: Map.update(state.seen, total_key(running), [ts], &[ts | &1]),
        assumed: state.assumed and state.total != running
    }

  defp total_key(running), do: hash(running)

  defp hash(term), do: :erlang.phash2(term, 4_294_967_296)

  defp dated(state, ts), do: %{state | total_at: max(state.total_at || ts, ts)}

  # The total after a request that came without one.
  defp added(state, tokens),
    do: %{
      state
      | total: plus(state.total || zero(), tokens),
        assumed: state.assumed or state.total == nil
    }

  # An old total written again, by an event no later than the last one.
  defp written_again?(_state, _ts, {0, _, _, 0, _}, _running), do: false

  defp written_again?(state, ts, last, running),
    do:
      running != nil and state.total != nil and running != last and ts <= state.total_at and
        lower?(running, state.total)

  defp count(state, _ts, last, nil, signature, true),
    do: {[], %{added(state, last) | signature: signature}}

  defp count(state, _ts, _last, running, signature, true),
    do: {[], %{state | total: running, signature: signature}}

  # Codex reports the context's size with an empty request (also after compacting). An
  # interrupted turn's requests its total took in are counted: no later one will. A total
  # that did not move took in none, though it can be as large as they are.
  defp count(state, _ts, {0, _, _, 0, _} = last, running, _signature, false) do
    taken? =
      running && running != state.total &&
        taken_in?(state.pending, previous(state, running, last), running)

    {if(taken?, do: records(state.pending, state), else: []),
     %{state | total: running || state.total, signature: nil}}
  end

  defp count(state, ts, last, nil, signature, false) do
    if signature == state.signature,
      do: {[], state},
      else:
        {records([{ts, state.model, last, speed(state)}], state),
         %{added(state, last) | signature: signature}}
  end

  # The same total written again.
  defp count(%{total: total} = state, _ts, _last, total, _signature, false), do: {[], state}

  defp count(state, ts, last, running, signature, false) do
    previous = previous(state, running, last)
    request = {ts, state.model, last, speed(state)}

    requests =
      cond do
        taken_in?(state.pending, previous, running) ->
          state.pending

        # The counter went back, to zero or to an earlier total, which is above the last
        # one when that was counted from zero.
        not lower?(running, last) and
            (lower?(minus(running, last), previous) or
               (minus(running, last) != previous and
                  is_map_key(state.seen, total_key(minus(running, last))))) ->
          [request]

        # Below the last total without holding even its own request: not usage.
        lower?(running, previous) ->
          nil

        true ->
          [put_elem(request, 2, minus(running, previous))]
      end

    if requests,
      do: {records(requests, state), %{state | total: running, signature: signature}},
      else: {[], state}
  end

  # Whether the requests written as their own records are all `running` counts since
  # `previous`, or since zero in a new process.
  defp taken_in?([], _previous, _running), do: false

  defp taken_in?(pending, previous, running) do
    sum = Enum.reduce(pending, zero(), &plus(elem(&1, 2), &2))
    running in [plus(previous, sum), sum]
  end

  defp previous(%{total: total, assumed: false}, _running, _last) when total != nil, do: total
  defp previous(state, running, last), do: baseline(running, last, state.pending)

  # The total before the first one seen: the requests recorded since, the last of
  # which is this event's own, are what it added.
  defp baseline(running, last, pending) do
    before =
      case List.last(pending) do
        {_, _, ^last, _} -> Enum.drop(pending, -1)
        _ -> pending
      end

    base = minus(running, last)
    candidate = Enum.reduce(before, base, &minus(&2, elem(&1, 2)))
    added = Enum.reduce(before, zero(), &plus(elem(&1, 2), &2))
    if plus(candidate, added) == base, do: candidate, else: base
  end

  defp fork_copy(%{forked: true, anchor: anchor} = state, ts)
       when ts - anchor < @fork_copy_max_gap_ms,
       do: {true, %{state | anchor: ts}}

  defp fork_copy(state, _ts), do: {false, %{state | forked: false}}

  # Raw counts, `{input, cached, cache_write, output, reasoning}`; input includes the
  # cached and written portions.
  defp counts(usage),
    do:
      {int(usage["input_tokens"]), int(usage["cached_input_tokens"]),
       int(usage["cache_write_input_tokens"]), int(usage["output_tokens"]),
       int(usage["reasoning_output_tokens"])}

  defp zero, do: {0, 0, 0, 0, 0}

  defp plus(a, b), do: zip(a, b, &+/2)
  defp minus(a, b), do: zip(a, b, &max(0, &1 - &2))

  defp lower?(a, b),
    do: Enum.any?(Enum.zip(Tuple.to_list(a), Tuple.to_list(b)), fn {x, y} -> x < y end)

  defp zip(a, b, fun),
    do:
      Enum.zip_with(Tuple.to_list(a), Tuple.to_list(b), fun)
      |> List.to_tuple()

  defp records(requests, state) do
    for {ts, model, {input, cached, creation, output, reasoning}, speed} <- requests,
        # Codex counts the cached portion inside input_tokens.
        totals =
          {max(0, input - cached - creation), cached, creation, output, min(output, reasoning)},
        total(totals) > 0,
        do: {ts, model, state.session, totals, nil, nil, speed, 0}
  end

  # The speed a request made now ran at: the tier the rollout recorded, else the one
  # HAL-C2 asked for this turn.
  defp speed(state), do: state.tier || asked(state.turn)

  @doc "The speed a Codex service tier bills at: Fast is also called priority."
  def tier(tier) when tier in ["fast", "priority"], do: "fast"
  def tier("ultrafast"), do: "ultrafast"
  def tier(_), do: "standard"

  defp asked(nil), do: nil
  defp asked(turn), do: {:asked, turn}

  defp forked?(payload) do
    is_binary(payload["forked_from_id"]) or
      is_binary(get_in(payload, ["source", "subagent", "thread_spawn", "parent_thread_id"]))
  rescue
    _ -> false
  end

  @doc """
  One Grok Build `updates.jsonl` line, as records: usage lands on `turn_completed`
  updates, one record per model under `usage.modelUsage` when present. Cost comes in
  ticks; aggregate cost not carried by a model is split by token share across the
  models without their own.
  """
  def grok(
        %{
          "params" =>
            %{"update" => %{"sessionUpdate" => "turn_completed", "usage" => %{} = usage} = update} =
              params
        } = line
      ) do
    session = copy(params["sessionId"])
    prompt = string(update["prompt_id"])

    ts =
      case {get_in(params, ["_meta", "agentTimestampMs"]), line["timestamp"]} do
        {ms, _} when is_number(ms) -> trunc(ms)
        {_, s} when is_number(s) and s > 1.0e12 -> trunc(s)
        {_, s} when is_number(s) -> trunc(s * 1000)
        _ -> nil
      end

    # A process that resumes a session counts its prompts from the start again, so the
    # time tells those turns apart; the same event copied has the same time.
    key = fn model -> if prompt, do: "#{session}:#{prompt}:#{ts}:#{model}" end

    entries =
      for {model, %{} = raw} <- map(usage["modelUsage"]),
          model != "",
          do: {:binary.copy(model), grok_totals(raw), grok_cost(raw["costUsdTicks"])}

    models = for {_, totals, _} = entry <- entries, total(totals) > 0, do: entry

    cond do
      ts == nil ->
        []

      entries == [] ->
        totals = grok_totals(usage)

        if total(totals) > 0,
          do: [
            {ts, "grok", session, totals, grok_cost(usage["costUsdTicks"]), key.("grok"), nil, 0}
          ],
          else: []

      true ->
        aggregate = grok_cost(usage["costUsdTicks"])
        ticked = for {_, _, cost} <- models, cost != nil, do: cost
        unticked = for {_, totals, nil} <- models, do: total(totals)
        remaining = aggregate && max(0, aggregate - Enum.sum(ticked))
        denominator = Enum.sum(unticked)

        for {model, totals, cost} <- models do
          cost =
            cond do
              cost != nil -> cost
              remaining != nil and denominator > 0 -> remaining * total(totals) / denominator
              true -> nil
            end

          {ts, model, session, totals, cost, key.(model), nil, 0}
        end
    end
  rescue
    _ -> []
  end

  def grok(_), do: []

  defp map(%{} = value), do: value
  defp map(_), do: %{}

  defp grok_totals(raw) do
    input = int(raw["inputTokens"])
    cached = int(raw["cachedReadTokens"])
    creation = int(raw["cacheCreationTokens"])
    output = int(raw["outputTokens"])

    {max(0, input - cached - creation), cached, creation, output,
     min(output, int(raw["reasoningTokens"]))}
  end

  defp grok_cost(ticks) when is_number(ticks) and ticks >= 0, do: ticks / @grok_ticks_per_dollar
  defp grok_cost(_), do: nil

  @doc "All tokens in `totals` (reasoning is already inside output)."
  def total({uncached, cached, creation, output, _reasoning}),
    do: uncached + cached + creation + output

  defp int(value) when is_number(value) and value > 0, do: trunc(value)
  defp int(_), do: 0

  defp string(value) when is_binary(value), do: value
  defp string(_), do: nil

  # Decoded strings can point into the whole line; records keep their own copy.
  defp copy(value) when is_binary(value), do: :binary.copy(value)
  defp copy(_), do: ""

  defp timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} ->
        DateTime.to_unix(at, :millisecond)

      _ ->
        case NaiveDateTime.from_iso8601(value) do
          {:ok, at} -> at |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)
          _ -> nil
        end
    end
  end

  defp timestamp(_), do: nil
end
