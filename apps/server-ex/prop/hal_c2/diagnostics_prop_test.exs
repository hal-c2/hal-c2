defmodule HalC2.DiagnosticsPropTest do
  @moduledoc """
  The laws of `HalC2.Diagnostics`' pure parts: a history request is always held to a window
  of one second to an hour with a bucket of one second up to that window, a counter only ever
  adds a non-negative amount that is at most its own movement, nothing across a long gap or a
  backwards step, a process started in a window counts all it did there, and host CPU use is
  blank or within 0..1, and blank when the core count changed. A request payload missing a field or holding one of the wrong type is refused with a
  message, never crashed on. A process is of the thread of the nearest program at or above it,
  and of none under no program. The sampler process is covered by `features/mc/platform/diagnostics.feature`.
  """
  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Diagnostics

  property "a history request is held to what the MC keeps" do
    forall {window, bucket} <-
             {oneof([non_neg_integer(), float()]), oneof([non_neg_integer(), float()])} do
      {window_used, bucket_used} = Diagnostics.history_bounds(window, bucket)

      window_used in 1_000..3_600_000 and bucket_used in 1_000..window_used and
        Diagnostics.history_bounds(window_used, bucket_used) == {window_used, bucket_used}
    end
  end

  property "a counter adds its movement, or nothing" do
    forall {earlier, later, gap} <- {non_neg_integer(), non_neg_integer(), non_neg_integer()} do
      added = Diagnostics.counter_delta(earlier, later, gap)

      added >= 0 and (added == 0 or (added == later - earlier and gap <= 60_000))
    end
  end

  property "CPU use is blank or a share, and blank across a change of cores" do
    forall {idle, total, cores} <- {non_neg_integer(), non_neg_integer(), pos_integer()} do
      first = {idle, total, cores}
      second = {idle + 40, total + 100, cores}
      share = Diagnostics.cpu_share(first, second)

      is_float(share) and share >= 0.0 and share <= 1.0 and
        Diagnostics.cpu_share(first, {idle + 40, total + 100, cores + 1}) == nil and
        Diagnostics.cpu_share(first, first) == nil
    end
  end

  property "a provider log keeps no credential, and redacting twice changes nothing" do
    forall {key, secret} <-
             {oneof(~w(authorization apiKey api_key accessToken password clientSecret)),
              non_empty(list(range(?a, ?z)))} do
      secret = "sk-" <> to_string(secret)

      event = %{
        "params" => %{
          key => %{"value" => secret},
          "list" => [%{"note" => "Bearer " <> secret}],
          "line" => "curl -H 'Authorization: Bearer " <> secret <> "' x"
        }
      }

      redacted = HalC2.ProviderLog.redact(event)

      not String.contains?(JSON.encode!(redacted), secret) and
        HalC2.ProviderLog.redact(redacted) == redacted
    end
  end

  # A tree of processes, each listed after its parent, some of them programs of a thread
  # or of none.
  defp process_tree do
    let nodes <- list({non_neg_integer(), oneof([:other, nil, "t1", "t2"])}) do
      rows =
        for {{above, _}, n} <- Enum.with_index(nodes, 101),
            do: %{pid: n, ppid: 100 + rem(above, n - 100)}

      programs =
        for {{_, thread}, n} <- Enum.with_index(nodes, 101), thread != :other, do: {n, thread}

      {[%{pid: 100, ppid: 1} | rows], Map.new(programs)}
    end
  end

  defp nearest(pid, parents, programs) do
    cond do
      is_map_key(programs, pid) -> programs[pid]
      parent = parents[pid] -> nearest(parent, parents, programs)
      true -> nil
    end
  end

  property "a process is of the thread of the nearest program at or above it" do
    forall {rows, programs} <- process_tree() do
      parents = Map.new(rows, &{&1.pid, &1.ppid})

      Diagnostics.threads(rows, programs) ==
        Map.new(rows, &{&1.pid, nearest(&1.pid, parents, programs)})
    end
  end

  # A field of a request payload: left out, of the contract's type, or anything at all.
  defp field(good), do: oneof([:absent, good, resize(4, term())])

  defp payload(fields) do
    let values <- fixed_list(Enum.map(fields, fn {_name, good} -> field(good) end)) do
      fields
      |> Enum.map(&elem(&1, 0))
      |> Enum.zip(values)
      |> Enum.reject(&(elem(&1, 1) == :absent))
      |> Map.new()
    end
  end

  defp history_payload,
    do: payload([{"windowMs", non_neg_integer()}, {"bucketMs", non_neg_integer()}])

  defp signal_payload,
    do:
      payload([
        {"pid", pos_integer()},
        {"startTimeMs", non_neg_integer()},
        {"signal", oneof(["SIGINT", "SIGKILL"])}
      ])

  # The contract's input types (`ServerSignalProcessInput`, `ServerProcessResourceHistoryInput`)
  # bar a payload from reaching the sampler or `kill`; history sizes are held, not refused.
  defp well_formed?(:history, %{"windowMs" => _, "bucketMs" => _}), do: true

  defp well_formed?(:signal, %{"pid" => pid, "startTimeMs" => started, "signal" => _}),
    do: is_integer(pid) and pid > 0 and is_integer(started) and started >= 0

  defp well_formed?(_kind, _payload), do: false

  property "a malformed diagnostics request is refused with a message, not crashed on" do
    forall {method, kind, input} <-
             oneof([
               {"server.getProcessResourceHistory", :history, history_payload()},
               {"server.getResourceTelemetryHistory", :history, history_payload()},
               {"server.signalProcess", :signal, signal_payload()},
               {oneof(~w(server.getProcessResourceHistory server.signalProcess)), :none,
                resize(4, oneof([list(term()), binary(), integer()]))}
             ]) do
      # A well-formed request samples or signals: the scenarios cover those.
      implies not well_formed?(kind, input) do
        match?({:error, message} when is_binary(message), HalC2.Rpc.handle(method, input))
      end
    end
  end

  # One process's readings: it starts at some point before the first sample, each step waits
  # up to 40 seconds and adds to its counters, and the process may be missing from that
  # sample. Long absences outrun the 60 second gap.
  defp timeline do
    let {started, steps} <-
          {integer(900_000, 1_000_000), list({integer(1, 40_000), integer(0, 10_000), boolean()})} do
      {samples, _, _} =
        Enum.reduce(steps, {[], 1_000_000, 0}, fn {gap, add, present}, {samples, at, cpu} ->
          at = at + gap
          cpu = cpu + add

          rows =
            if present,
              do: [%{pid: 7, started: started, cpu_time: cpu, io: {cpu * 3, cpu}}],
              else: []

          {[{at, rows} | samples], at, cpu}
        end)

      Enum.reverse(samples)
    end
  end

  defp counted(samples, from) do
    for moved <- Diagnostics.window_added(samples, from),
        {cpu, read, write} <- Map.values(moved),
        reduce: {0, 0, 0} do
      {sum_cpu, sum_read, sum_write} -> {sum_cpu + cpu, sum_read + read, sum_write + write}
    end
  end

  # What the window from `from` should count, as exact shares: each interval between two of
  # the process's readings no more than 60 seconds apart, spread evenly over its time, and,
  # for a process that started in the window, all its first reading holds (its counters
  # start at zero), however long after its start that reading came.
  defp share(samples, from) do
    readings = for {at, [%{cpu_time: cpu}]} <- samples, do: {at, cpu}

    first =
      case for({_at, [%{started: started, cpu_time: cpu}]} <- samples, do: {started, cpu}) do
        [{started, cpu} | _] when started >= from -> cpu
        _ -> 0
      end

    readings
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.map(fn [{before, earlier}, {at, later}] ->
      amount = if at - before > 60_000, do: 0, else: later - earlier
      amount * min(1, max(0, (at - from) / (at - before)))
    end)
    |> Enum.sum()
    |> Kernel.+(first)
  end

  property "a window counts the share of each interval that falls inside it" do
    forall {samples, offset} <- {timeline(), integer(-50_000, 1_000_000)} do
      from = 1_000_000 + offset
      {cpu, read, write} = counted(samples, from)
      intervals = max(length(samples), 1)

      abs(cpu - share(samples, from)) < intervals and write == cpu and
        abs(read - 3 * share(samples, from)) < 3 * intervals
    end
  end

  property "nothing before the window is counted in it, and windows add up to the whole" do
    forall {samples, a, b} <-
             {timeline(), integer(-50_000, 1_000_000), integer(-50_000, 1_000_000)} do
      {early, late} = {1_000_000 + min(a, b), 1_000_000 + max(a, b)}
      {whole, _, _} = counted(samples, 0)
      {from_early, _, _} = counted(samples, early)
      {from_late, _, _} = counted(samples, late)

      # The process idle from `late` on: what it did before then counts in no window after it.
      frozen =
        Enum.reduce(samples, 0, fn
          {at, [%{cpu_time: cpu}]}, _ when at <= late -> cpu
          _, cpu -> cpu
        end)

      idle =
        for {at, rows} <- samples,
            do: {at, if(at > late, do: Enum.map(rows, &%{&1 | cpu_time: frozen}), else: rows)}

      whole == round(share(samples, 0)) and from_late <= from_early and from_early <= whole and
        elem(counted(idle, late), 0) == 0
    end
  end

  property "a reading's shares on either side of an instant add up to it" do
    forall {amount, before, length, at_a, at_b} <-
             {non_neg_integer(), integer(), pos_integer(), integer(), integer()} do
      at = before + length
      {a, b} = {min(at_a, at_b), max(at_a, at_b)}
      inside_a = Diagnostics.inside(amount, before, at, a)
      inside_b = Diagnostics.inside(amount, before, at, b)

      inside_a >= inside_b and inside_b >= 0 and inside_a <= amount and
        Diagnostics.inside(amount, before, at, before) == amount and
        Diagnostics.inside(amount, before, at, at) == 0
    end
  end

  property "the processes seen to start and exit account for every change in the count" do
    forall samples <- non_empty(list(resize(8, list({integer(1, 6), integer(1, 2)})))) do
      samples =
        Enum.map(
          samples,
          &(&1 |> Enum.uniq() |> Enum.map(fn {pid, started} -> %{pid: pid, started: started} end))
        )

      {starts, exits} =
        samples
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.map(fn [before, rows] -> Diagnostics.lifecycle(before, rows) end)
        |> Enum.reduce({0, 0}, fn {s, e}, {starts, exits} -> {starts + s, exits + e} end)

      starts - exits == length(List.last(samples)) - length(hd(samples)) and
        Diagnostics.lifecycle(hd(samples), hd(samples)) == {0, 0}
    end
  end
end
