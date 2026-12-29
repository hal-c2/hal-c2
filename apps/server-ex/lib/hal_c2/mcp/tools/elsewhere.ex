defmodule HalC2.Mcp.Tools.Elsewhere do
  @moduledoc """
  `hal_c2_thread_read` of a thread that lives on another machine of the cluster. That
  machine reads it, by its own rules; this MC only finds it and says whose answer it is.

  Every MC holds the sidebar rows of the others (`HalC2.Shell`), so the machine with the
  thread is known without asking, one that is offline included. With no row of it, each
  machine is asked: only when all of them said they don't have it is it not there. One
  that is offline, slow or on a HAL-C2 that can't be asked is named instead.

  What is asked is `HalC2.Mcp.Tools.run/3` itself, which older MCs have too, as an agent
  outside any thread: the caller's thread is no record of theirs. The question is marked
  (`for_machine`), so the machine asked answers for itself and asks no other in turn.
  """

  alias HalC2.{Cluster, Environment, OneLine, Shell, TextCut}

  @tool "hal_c2_thread_read"
  @reader %{row: %{"id" => nil, "projectId" => nil}, max_wait_ms: 10_000, for_machine: true}
  # At most two rounds: the machine known to hold the thread, then the others.
  @timeout 10_000

  @doc """
  The answer to a read with `args` of a thread that is not on this MC, or left it.
  `missing` is the error when no machine has it; an answer is kept within `max_bytes` of
  JSON with what this adds to its `thread`: the `machine` it is on, and its `environmentId`.
  """
  def read(%{"threadId" => id} = args, {:error, _code, not_found} = missing, max_bytes) do
    machines = machines()
    holder = holder(id, machines)
    others = Enum.reject(machines, &(holder != nil and &1.mc == holder.mc))

    unsure = "#{not_found} Not every machine of the cluster could be asked"

    with :none <- ask(List.wrap(holder), args, max_bytes, "The thread is on another machine"),
         :none <- ask(others, args, max_bytes, unsure),
         do: missing
  end

  # The machine the rows here have the thread on. Late in a move both ends list it, and
  # one that moved leaves a record of where it went.
  defp holder(id, machines) do
    by_mc = Map.new(machines, &{&1.mc, &1})

    rows =
      for {{mc, _id}, {"thread", %{"deletedAt" => nil} = row}} <-
            Shell.query(kind: "thread", id: id),
          do: {by_mc[mc], row}

    {moved, live} = Enum.split_with(rows, fn {_, row} -> is_map(row["movedTo"]) end)
    live = for {%{} = machine, row} <- live, do: {machine, row}

    case Enum.sort_by(live, fn {machine, row} -> {not machine.online, row["moving"] != nil} end) do
      [{machine, _row} | _] -> machine
      [] -> moved |> Enum.map(&elem(&1, 1)["movedTo"]) |> destination(machines)
    end
  end

  defp destination([], _machines), do: nil

  defp destination(moves, machines) do
    moved = Enum.max_by(moves, &(&1["at"] || ""))

    Enum.find(machines, &(Atom.to_string(&1.mc) == moved["mc"])) ||
      %{mc: nil, id: nil, label: label(moved["label"]), online: false}
  end

  # The other machines: those this MC has heard from since it started, and the members it
  # has not. One that is switched off is as good as removed (`HalC2.Cluster.switch/2`).
  defp machines do
    own = Environment.id()
    online = Node.list()

    heard =
      for {mc, %{"environmentId" => id} = descriptor} <- Shell.environments(),
          id != own,
          do: %{mc: mc, id: id, label: label(descriptor["label"]), online: mc in online}

    known = MapSet.new(heard, & &1.id)

    heard ++
      for %{"id" => id, "off" => false} = member <- members(),
          id not in known,
          mc = Cluster.mc_name(id),
          do: %{mc: mc, id: id, label: label(member["label"]), online: mc in online}
  end

  defp members do
    if Process.whereis(Cluster), do: Cluster.status()["members"] || [], else: []
  end

  defp label(label) when is_binary(label) do
    case OneLine.text(label, 80) do
      "" -> "another machine"
      label -> label
    end
  end

  defp label(_label), do: "another machine"

  # The first read one of `machines` answered, `:none` when each said it doesn't have the
  # thread, or why that is not known.
  defp ask(machines, args, max_bytes, so_far) do
    {online, offline} = Enum.split_with(machines, & &1.online)
    timeout = Application.get_env(:hal_c2, :thread_read_elsewhere_ms, @timeout)

    replies =
      online
      |> Enum.map(& &1.mc)
      |> :erpc.multicall(HalC2.Mcp.Tools, :run, [@tool, args, @reader], timeout)

    answers = Enum.zip(online, replies)

    read =
      Enum.find_value(answers, fn
        {machine, {:ok, {:ok, %{"thread" => %{}, "items" => items} = result}}}
        when is_list(items) ->
          {:ok, result |> on(machine) |> within(args, max_bytes)}

        _ ->
          nil
      end)

    unanswered =
      for({machine, reply} <- answers, why = unanswered(reply), do: "#{machine.label} #{why}") ++
        for machine <- offline, do: "#{machine.label} can't be reached"

    cond do
      read != nil -> read
      unanswered == [] -> :none
      true -> {:error, "thread_unreachable", "#{so_far}: #{Enum.join(unanswered, ", ")}."}
    end
  end

  # Why a reply does not say whether the machine has the thread; nil when it does.
  defp unanswered({:ok, {:error, "thread_not_found", _message}}), do: nil

  defp unanswered({:ok, {:error, _code, message}}) when is_binary(message),
    do: "refused it (#{OneLine.text(message, 200)})"

  defp unanswered({:error, {:erpc, _reason}}), do: "can't be reached"

  defp unanswered({:error, {:exception, :undef, _stack}}),
    do: "runs a HAL-C2 too old to be asked"

  defp unanswered(_reply), do: "failed to read it"

  defp on(result, machine) do
    update_in(
      result["thread"],
      &Map.merge(&1, %{"machine" => machine.label, "environmentId" => machine.id})
    )
  end

  # The machine asked fits its answer to the limit it knows. What is added here, or
  # another limit there, takes the same items off again as its own fit would: the one
  # furthest from where the reader pages from, and the end of the last one's text.
  defp within(%{"items" => items} = result, args, max_bytes) do
    excess = byte_size(JSON.encode!(result)) - max_bytes

    case items do
      _ when excess <= 0 ->
        result

      [_, _ | _] ->
        result |> drop(args["afterPosition"] != nil) |> within(args, max_bytes)

      [%{"text" => text} = item] when is_binary(text) and text != "" ->
        # At least a character stays, so a reader paging by `textOffset` gets on.
        kept = TextCut.bytes(text, max(byte_size(text) - excess, 4))
        %{result | "items" => [%{item | "text" => kept, "truncated" => true}]}

      _ ->
        result
    end
  end

  defp drop(%{"items" => items} = result, true = _forwards) do
    items = Enum.drop(items, -1)

    Map.merge(result, %{
      "items" => items,
      "nextPosition" => List.last(items)["position"],
      "hasMore" => true
    })
  end

  defp drop(%{"items" => [_ | items]} = result, false) do
    Map.merge(result, %{
      "items" => items,
      "earliestPosition" => hd(items)["position"],
      "hasEarlier" => true
    })
  end
end
