defmodule HalC2.OpencodeRepliesPropTest do
  use ExUnit.Case, async: true
  use PropCheck

  @moduledoc """
  A reply OpenCode 1 makes unasked is told of by two channels with no order between them:
  ACP sends its text in pieces, the server's events say when it began and when it was over.
  The run that is to show it starts whenever the engine gets to it, and a turn of the user's
  may come before or after, or while the reply runs.

  The promise of `HalC2.Acp.OpenCode.Replies`, whatever the order: the text is shown once and
  whole, by the reply's own run or by the user's turn it was read in, and the reply's run ends.
  When that run never starts, the text is shown once at most, and nothing waits for it.
  """

  alias HalC2.Acp.OpenCode.Replies

  @moduletag timeout: :infinity

  @text "agent_message_chunk"

  property "a reply is shown once and whole, whatever comes first",
    numtests: HalC2.Prop.numtests(500) do
    forall {pieces, user?, choices} <-
             {list(oneof(["a", "bc", "d e"])), boolean(), vector(30, non_neg_integer())} do
      # What is still to come of each, in its order.
      waiting = %{
        acp: Enum.map(pieces, &{:said, &1}) ++ if(user?, do: [:answered], else: []),
        server: [:woken, {:ended, Enum.join(pieces)}],
        user: if(user?, do: [:user], else: []),
        own: [:own]
      }

      start = %{waiting: waiting, replies: %Replies{}, turn: nil, woken: false, shown: []}
      seen = play(start, choices)
      left = seen.waiting |> Map.values() |> Enum.concat()

      (left == [] and seen.turn == nil and Enum.join(seen.shown) == Enum.join(pieces) and
         match?({:none, _}, Replies.begin(seen.replies, "later")))
      |> when_fail(IO.inspect({pieces, user?, choices, seen}, label: "left"))
      |> collect(if(user?, do: :with_a_turn_of_the_users, else: :alone))
    end
  end

  property "a reply whose run never starts leaves nothing behind",
    numtests: HalC2.Prop.numtests(500) do
    forall {pieces, user?, choices} <-
             {list(oneof(["a", "bc", "d e"])), boolean(), vector(30, non_neg_integer())} do
      waiting = %{
        acp: Enum.map(pieces, &{:said, &1}) ++ [:asked] ++ if(user?, do: [:answered], else: []),
        server: [:woken, {:ended, Enum.join(pieces)}],
        user: if(user?, do: [:user], else: []),
        own: [:refused]
      }

      start = %{waiting: waiting, replies: %Replies{}, turn: nil, woken: false, shown: []}
      seen = play(Map.put(start, :asked, []), choices)
      left = seen.waiting |> Map.values() |> Enum.concat()

      (left == [] and seen.turn == nil and seen.replies.waiting == [] and
         not Replies.running?(seen.replies) and length(seen.asked) <= 1 and
         String.contains?(Enum.join(pieces), Enum.join(seen.shown)) and
         match?({:none, _}, Replies.begin(seen.replies, "own")))
      |> when_fail(IO.inspect({pieces, user?, choices, seen}, label: "left"))
      |> collect(if(user?, do: :with_a_turn_of_the_users, else: :alone))
    end
  end

  # Takes what is next of one of those that can go on, until none can.
  defp play(state, choices) do
    ready = for {from, [next | _]} <- state.waiting, ready?(next, state), do: {from, next}

    if ready == [] do
      state
    else
      {choice, choices} = List.pop_at(choices, 0, 0)
      {from, next} = Enum.at(ready, rem(choice, length(ready)))
      play(happens(next, update_in(state.waiting[from], &tl/1)), choices)
    end
  end

  # OpenCode has the user's prompt only once their turn began. The turn begins after OpenCode
  # is known to have woken: before, nothing tells the reply from what an earlier turn left.
  defp ready?(:answered, state), do: state.turn == :user
  defp ready?(:refused, state), do: state.woken
  defp ready?(start, state) when start in [:own, :user], do: state.woken and state.turn == nil
  defp ready?(_next, _state), do: true

  defp happens({:said, text}, state) do
    update = update(text)

    cond do
      Replies.repeat?(state.replies, update) ->
        state

      state.turn == nil ->
        %{state | replies: Replies.keep(state.replies, {:update, update})}

      true ->
        show(%{state | replies: Replies.seen(state.replies, {:update, update})}, [update])
    end
  end

  # Between turns, a request is held for the reply that runs, or else turned down.
  defp happens(:asked, state) do
    if state.turn == nil and Replies.running?(state.replies),
      do: %{state | replies: Replies.keep(state.replies, {:permission, 1, %{}})},
      else: state
  end

  defp happens(:refused, state) do
    {asked, replies} = Replies.drop(state.replies, "own")
    %{state | replies: replies, asked: state.asked ++ asked}
  end

  defp happens(:woken, state),
    do: %{state | woken: true, replies: Replies.woken(state.replies, "result", "own")}

  defp happens({:ended, text}, state) do
    case Replies.ended(state.replies, {:completed, %{id: "reply", text: text}}) do
      {:show, rest, replies} -> show(%{state | replies: replies, turn: nil}, rest)
      {:kept, replies} -> %{state | replies: replies}
    end
  end

  defp happens(:answered, state), do: %{state | turn: nil}

  defp happens(turn, state) do
    case Replies.begin(state.replies, Atom.to_string(turn)) do
      {:show, reply, replies} ->
        state =
          show(%{state | replies: replies, turn: turn}, for({:update, u} <- reply.kept, do: u))

        {:completed, said} = reply.ending || {:completed, nil}
        if said, do: happens({:ended, said.text}, state), else: state

      {:joined, replies} ->
        %{state | replies: replies}

      {:join, kept, replies} ->
        show(%{state | replies: replies, turn: turn}, for({:update, u} <- kept, do: u))

      {:none, replies} ->
        %{state | replies: replies, turn: turn}
    end
  end

  defp show(state, updates),
    do: %{state | shown: state.shown ++ Enum.map(updates, & &1["content"]["text"])}

  defp update(text) do
    content = %{"type" => "text", "text" => text}
    %{"sessionUpdate" => @text, "messageId" => "reply", "content" => content}
  end
end
