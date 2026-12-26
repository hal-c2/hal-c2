defmodule HalC2.WebPartsPropTest do
  @moduledoc """
  `HalC2.Web.Parts` against a client that reads what it sends, over any order of answers,
  pings answered (all or only the latest, soon or late) and subscriptions ended:

    * every message arrives whole and unchanged, those of one id in the order they were
      sent, and none of an id's from before the client ended it
    * a small message for an id that is owed nothing goes out at once
    * a part is valid text no larger than the limit, and few are unanswered at a time
    * while anything is owed a ping is unanswered, so the next pong brings more
    * once every ping is answered nothing is owed, and nothing is kept
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Web.{Parts, Protocol}

  @moduletag timeout: :infinity

  @ids [1, 2, 3]
  # Characters of two bytes: under a part, about one, and several.
  @sizes [0, 40, 8_150, 8_200, 20_000, 60_000]

  property "a client that takes parts is owed what one that takes whole frames is sent",
    numtests: HalC2.Prop.numtests(150),
    max_size: 40 do
    forall ops <- list(op()) do
      start = %{parts: %Parts{}, now: 0, n: 0, owed: %{}, joining: %{}, pings: []}
      state = Enum.reduce(ops, start, &run/2)
      state = settle(state)

      (state.owed |> Map.values() |> Enum.all?(&(&1 == [])) and state.joining == %{} and
         not Parts.unfinished?(state.parts) and state.parts.waiting == 0 and
         state.parts.on_the_way == [])
      |> when_fail(IO.inspect(state, label: "ended as", printable_limit: 200))
      |> aggregate(Enum.map(ops, &elem(&1, 0)))
    end
  end

  defp op do
    frequency([
      {5, {:push, non_empty(list({oneof([nil | @ids]), oneof(@sizes)}))}},
      {5, {:pong, integer(0, 70), oneof([0, 500, 1_001, 8_000])}},
      {1, {:unsub, oneof(@ids)}}
    ])
  end

  defp run({:push, messages}, state) do
    {sent, state} =
      Enum.map_reduce(messages, state, fn {id, size}, state ->
        message = %{"t" => "x", "n" => state.n, "text" => String.duplicate("þ", size)}
        message = if id, do: Map.put(message, "id", id), else: message
        owed = Map.update(state.owed, id, [message], &(&1 ++ [message]))
        {message, %{state | n: state.n + 1, owed: owed}}
      end)

    # The ids owed nothing before, whose only message here is small.
    at_once =
      for {id, owed} <- state.owed,
          [message] <- [owed],
          message in sent and byte_size(message["text"]) < 1_000,
          do: id

    {out, parts} = Parts.push(state.parts, Enum.map(sent, &Protocol.encode/1), state.now)
    state = hear(out, %{state | parts: parts})
    for id <- at_once, do: true = state.owed[id] == []
    true = state.owed[nil] in [nil, []]
    state
  end

  # Answers one unanswered ping, which answers those before it too.
  defp run({:pong, _nth, _late}, %{pings: []} = state), do: state

  defp run({:pong, nth, late}, state) do
    {_answered, [ping | left]} = Enum.split(state.pings, rem(nth, length(state.pings)))
    now = state.now + late
    {out, parts} = Parts.pong(state.parts, ping, now)
    hear(out, %{state | parts: parts, now: now, pings: left})
  end

  defp run({:unsub, id}, state) do
    state = %{
      state
      | parts: Parts.drop(state.parts, id),
        owed: Map.delete(state.owed, id),
        joining: Map.delete(state.joining, id)
    }

    paced(state)
  end

  defp settle(%{pings: []} = state), do: state
  defp settle(state), do: settle(run({:pong, length(state.pings) - 1, 0}, state))

  defp hear(out, state), do: out |> Enum.reduce(state, &heard/2) |> paced()

  defp heard({:ping, payload}, state), do: %{state | pings: state.pings ++ [payload]}

  defp heard({:text, text}, state) do
    text = IO.iodata_to_binary(text)
    true = String.valid?(text)

    case String.split(text, "\n", parts: 2) do
      [whole] ->
        received(JSON.decode!(whole), state)

      [header, text] ->
        %{"t" => "part", "id" => id, "part" => n, "done" => done} = JSON.decode!(header)
        true = byte_size(text) <= Parts.part_size()
        # In order, from 0.
        {^n, joined} = if n == 0, do: {0, []}, else: Map.fetch!(state.joining, id)
        joined = [joined | text]

        if done do
          state = %{state | joining: Map.delete(state.joining, id)}
          joined |> IO.iodata_to_binary() |> JSON.decode!() |> received(state)
        else
          %{state | joining: Map.put(state.joining, id, {n + 1, joined})}
        end
    end
  end

  defp received(message, state) do
    [^message | rest] = Map.fetch!(state.owed, message["id"])
    %{state | owed: Map.put(state.owed, message["id"], rest)}
  end

  defp paced(state) do
    true = length(state.pings) <= 64
    owed? = Enum.any?(state.owed, fn {_id, messages} -> messages != [] end)
    true = not owed? or state.pings != []
    state
  end
end
