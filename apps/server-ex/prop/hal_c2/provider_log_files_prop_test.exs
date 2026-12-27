defmodule HalC2.ProviderLogFilesPropTest do
  @moduledoc """
  The laws of the provider event log files: rotation (`HalC2.Traces.rotate/3`, shared with
  the trace file) keeps at most `backups + 1` files, none past the limit by more than the
  last write, and what they hold, read oldest first, is the tail of what was written in order;
  retention (`HalC2.ProviderLog.Retention.plan/5`) never removes a spared file, leaves nothing
  older than the age limit, removes for size only the oldest, and stops once the rest fit.
  Thread IDs map to distinct log names that fit a file name. A running tool's growing output
  (`HalC2.ProviderLog.settle/2`) is logged at its start and once it settles, never in
  between, however tools interleave, and what is remembered of running tools stays within
  its cap. The shape of a message (`HalC2.ProviderLog.shape/1`), which is what an OpenCode
  thread's log keeps, holds no text of the message but the protocol's own names. The
  retention service itself is
  `HalC2.ProviderLogRetentionPropTest`'s.
  """
  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.ProviderLog.Retention

  property "rotation keeps at most its files, each about its size, in order" do
    forall {max_bytes, backups, writes} <-
             {range(1, 64), range(1, 5),
              resize(30, list(resize(10, non_empty(list(range(?a, ?z))))))} do
      dir = Path.join(System.tmp_dir!(), "rotate-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      path = Path.join(dir, "events.log")
      writes = Enum.map(writes, &List.to_string/1)

      for write <- writes do
        HalC2.Traces.rotate(path, max_bytes, backups)
        File.write!(path, write, [:append])
      end

      files = for n <- backups..1//-1, File.exists?("#{path}.#{n}"), do: "#{path}.#{n}"
      files = if File.exists?(path), do: files ++ [path], else: files
      longest = writes |> Enum.map(&byte_size/1) |> Enum.max(fn -> 0 end)
      sizes = Enum.map(files, &File.stat!(&1).size)
      kept = Enum.map_join(files, &File.read!/1)
      all = length(File.ls!(dir))
      File.rm_rf!(dir)

      all == length(files) and length(files) <= backups + 1 and
        String.ends_with?(Enum.join(writes), kept) and
        Enum.all?(sizes, &(&1 < max_bytes + longest))
    end
  end

  defp files do
    let entries <- list({range(0, 40), range(0, 100)}) do
      entries
      |> Enum.with_index()
      |> Enum.map(fn {{age, size}, n} -> {"events.t#{n}.log", 100 - age, size} end)
    end
  end

  property "retention spares, ages out, then drops the oldest until the rest fit" do
    forall {files, spared_share, max_age, max_total} <-
             {files(), range(0, 3), range(0, 40), range(0, 400)} do
      spared =
        for {{path, _, _}, n} <- Enum.with_index(files),
            rem(n, 4) < spared_share,
            into: MapSet.new(),
            do: path

      removed = Retention.plan(files, 100, spared, max_age, max_total)
      kept = Enum.reject(files, fn {path, _, _} -> path in removed end)
      kept_free = Enum.reject(kept, fn {path, _, _} -> MapSet.member?(spared, path) end)
      total = kept |> Enum.map(&elem(&1, 2)) |> Enum.sum()

      dropped_for_size =
        Enum.filter(files, fn {path, modified, _} ->
          path in removed and 100 - modified <= max_age
        end)

      # The last law: nothing is dropped for size once the rest fit, so putting back the
      # newest file dropped for size would break the limit again.
      Enum.uniq(removed) == removed and
        Enum.all?(removed, &(not MapSet.member?(spared, &1))) and
        Enum.all?(kept_free, fn {_, modified, _} -> 100 - modified <= max_age end) and
        (total <= max_total or kept_free == []) and
        Enum.all?(dropped_for_size, fn {_, dropped, _} ->
          Enum.all?(kept_free, fn {_, modified, _} -> dropped <= modified end)
        end) and
        (dropped_for_size == [] or
           total + elem(Enum.max_by(dropped_for_size, &{elem(&1, 1), elem(&1, 0)}), 2) >
             max_total)
    end
  end

  property "each thread gets a log name of its own that fits a file name" do
    forall {a, b} <- {thread_id(), thread_id()} do
      pa = HalC2.ProviderLog.path(a)
      pb = HalC2.ProviderLog.path(b)

      byte_size(Path.basename(pa) <> ".10") <= 255 and
        (a == b or pa != pb or sanitized(a) == sanitized(b))
    end
  end

  property "a tool's start and its settling are logged, its updates in between are not" do
    forall steps <- resize(60, list(oneof([:other, tool_step(range(1, 6))]))) do
      {_tools, _running, ok?} =
        Enum.reduce(steps, {%{}, MapSet.new(), true}, fn step, {tools, running, ok?} ->
          {expected, running} = expected(step, running)
          {logged?, tools} = HalC2.ProviderLog.settle(tools, event(step))
          {tools, running, ok? and logged? == expected}
        end)

      ok?
    end
  end

  property "the tools remembered stay within the cap, and every settling is logged" do
    # Mostly tools that never settle (cancelled turns), so the cap is reached.
    forall steps <-
             resize(
               600,
               list({range(1, 400), elements([:acp, :pi]), frequency([{5, false}, {1, true}])})
             ) do
      {_tools, ok?} =
        Enum.reduce(steps, {%{}, true}, fn {_, _, settles?} = step, {tools, ok?} ->
          {logged?, tools} = HalC2.ProviderLog.settle(tools, event(step))
          {tools, ok? and map_size(tools) <= 256 and (logged? or not settles?)}
        end)

      ok?
    end
  end

  property "a message's shape holds none of its text, wherever the message has it" do
    forall message <- message() do
      shape = JSON.encode!(HalC2.ProviderLog.shape(message))
      not String.contains?(shape, "secret")
    end
  end

  # A JSON-RPC message, or what is not one, with text that is not the protocol's in any place.
  defp message do
    let {known, rest} <- {list(member()), json(3)} do
      if known == [], do: rest, else: Map.new(known)
    end
  end

  defp member do
    oneof([
      {"method", oneof(["session/update", json(1)])},
      {"id", json(1)},
      {oneof(["params", "result", "error"]),
       oneof([
         json(3),
         let {update, more} <- {update(), json(2)} do
           %{"update" => update, "secret key" => more}
         end
       ])}
    ])
  end

  defp update do
    let {kind, status, content} <-
          {oneof(["tool_call_update", json(1)]), oneof(["completed", json(1)]), json(2)} do
      %{"sessionUpdate" => kind, "status" => status, "secret content" => content}
    end
  end

  # A JSON value whose every text and key is a secret.
  defp json(0), do: oneof([secret(), integer(), boolean(), nil])

  defp json(depth) do
    oneof([
      json(0),
      list(json(depth - 1)),
      let(pairs <- list({secret(), json(depth - 1)}), do: Map.new(pairs))
    ])
  end

  defp secret, do: let(n <- range(1, 200), do: "a secret " <> String.duplicate("é", n))

  # A tool's event, ACP's or Pi's, and whether it settles the tool.
  defp tool_step(ids), do: {ids, elements([:acp, :pi]), boolean()}

  # Whether the model logs `step`, and the tools running after it. A tool's first event is
  # its start, logged even when it settles at once.
  defp expected(:other, running), do: {true, running}

  defp expected({id, _, true}, running), do: {true, MapSet.delete(running, id)}

  defp expected({id, _, false}, running) do
    {not MapSet.member?(running, id), MapSet.put(running, id)}
  end

  defp event(:other), do: %{"method" => "turn/started"}

  defp event({id, :acp, settles?}) do
    update = %{
      "sessionUpdate" => if(settles?, do: "tool_call_update", else: "tool_call"),
      "toolCallId" => "tc-#{id}",
      "status" => if(settles?, do: "completed", else: "in_progress")
    }

    %{"method" => "session/update", "params" => %{"update" => update}}
  end

  defp event({id, :pi, settles?}) do
    type = if settles?, do: "tool_execution_end", else: "tool_execution_update"
    %{"type" => type, "toolCallId" => "tc-#{id}"}
  end

  # IDs that often share a long prefix, as delegated threads' do, and (found by review on
  # #2392) an ID spelled as the shortened name of a 201-character one once was.
  defp thread_id do
    long = String.duplicate("x", 201)
    hash = :crypto.hash(:sha256, long) |> Base.encode16(case: :lower)
    lookalike = String.duplicate("x", 160) <> "-" <> binary_part(hash, 0, 16)

    oneof([
      let {prefix, tail} <-
            {elements(["", "parent-" <> String.duplicate("x", 300)]),
             non_empty(list(elements(Enum.to_list(?a..?d) ++ [?-, ?/])))} do
        prefix <> List.to_string(tail)
      end,
      elements([long, lookalike])
    ])
  end

  # Two IDs that differ only in characters a file name cannot hold share a log name.
  defp sanitized(id), do: String.replace(id, ~r/[^A-Za-z0-9_.-]+/, "-")
end
