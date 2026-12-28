defmodule HalC2.ThreadFind do
  @moduledoc """
  Finding text in one thread (`orchestration.searchThread`): how often what was said in it
  has the query, and which of those matches a client is at, for it to scroll to.

  What is counted is what the thread's own transcript shows (`HalC2.Projection.Timeline`), a
  fork's copied history included: the user's and the agent's messages, plans, and the answers
  on a question's card. Text is compared as message search compares it (`HalC2.TextFold`),
  any run of whitespace as one space, and matches do not overlap. A match is named by its
  entry (the message's id, or the turn item's for a plan or a question) and its place among
  that entry's matches, never by an offset, which only the client's drawing of the text has.

  The thread is read a page at a time in the caller's process, and only the counts of the
  entries with a match are kept, and the place of the one a find starts at.
  """

  alias HalC2.{ComposerContext, StreamState, TextFold}
  alias HalC2.Projection.Timeline

  import HalC2.Projection.JS, only: [get: 2]

  @found ~w(user_message assistant_message proposed_plan user_input_request)
  # A link to context sent with an answer.
  @context ~r/!?\[([^\]]*)\]\((?:hal-c2|t3)-context:\/\/[^)]*\)/
  # How many items' messages are read together.
  @page 200

  @typep entry :: {id :: String.t(), run_id :: String.t() | nil, count :: non_neg_integer}

  @doc """
  Finds `query` (1 to 200 characters) in `threadId`. The selected match is number `index`,
  at most the last; without one it is `start`'s moved by `offset`, around the ends.

  `start` is an entry and an occurrence in it. The entry is any the thread shows, a command
  or an empty reply too, as a client knows what is on screen and not what has a match. With
  fewer matches in it than that, or none, the first one after it is selected. Past the last
  match that is the first of all, as it is for an entry the thread does not show any more.
  """
  @spec find(map) :: {:ok, map} | {:error, String.t()}
  def find(%{"threadId" => thread_id} = input) do
    query = if is_binary(input["query"]), do: String.trim(input["query"]), else: ""

    if query != "" and String.length(query) <= 200 and place?(input) do
      HalC2.Streams.read(thread_id, fn state ->
        case Timeline.thread(state) do
          %{"deletedAt" => at} when at not in [nil, :null] ->
            {:error, "This thread was deleted."}

          %{} ->
            query = query |> comparable() |> String.trim()
            {:ok, state |> entries(query, input["start"]["entryId"]) |> select(input, state.seq)}

          nil ->
            {:error, "This thread is not on this MC."}
        end
      end)
    else
      {:error, "Invalid find: the query must be 1 to 200 characters, and its place a match's."}
    end
  end

  defp place?(input) do
    natural? = &(is_integer(&1) and &1 >= 0)

    (input["index"] == nil or natural?.(input["index"])) and
      (input["offset"] == nil or is_integer(input["offset"])) and
      case input["start"] do
        nil -> true
        %{"entryId" => id, "occurrence" => n} -> is_binary(id) and natural?.(n)
        _ -> false
      end
  end

  # The entries with a match, and entry `start` with or without one, in the transcript's order.
  @spec entries(StreamState.t(), String.t(), String.t() | nil) :: [entry]
  # Accent marks alone are nothing to look for.
  defp entries(_state, "", _start), do: []

  defp entries(state, query, start) do
    index = Timeline.index(state)

    state
    |> StreamState.all("turn-item")
    |> Stream.filter(
      &((&1["type"] in @found or id(&1) == start) and Timeline.visible?(index, &1))
    )
    |> Stream.chunk_every(@page)
    |> Stream.transform(MapSet.new(), fn items, answered ->
      messages =
        StreamState.lookup(state, for(%{"messageId" => id} <- items, do: {"message", id}))

      # An answer sent into the run that asked is on its question's card, which came before.
      answered =
        for %{"questionAnswer" => %{"requestId" => id}} = item <- items,
            into: answered,
            do: {"async-answer:#{id}", item["runId"]}

      found =
        for item <- items,
            {item["messageId"], item["runId"]} not in answered,
            count = item |> said(messages) |> count(query),
            count > 0 or id(item) == start,
            do: {id(item), get(item, "runId"), count}

      {found, answered}
    end)
    |> Enum.to_list()
  end

  defp id(item), do: get(item, "messageId") || item["id"]

  # What is not looked in: only the place it has counts.
  defp said(%{"type" => type}, _messages) when type not in @found, do: []

  defp said(%{"type" => "user_input_request"} = item, _messages) do
    answers = item |> get("questionAnswer") |> get("answers")

    # One answer, several, or several in Codex's own shape: the card draws each question's as
    # one text, and context sent with it as its label.
    for {_question, answer} <- if(is_map(answers), do: answers, else: %{}) do
      answer = if(is_map(answer), do: answer["answers"], else: answer)

      answer
      |> List.wrap()
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.map_join(", ", &String.replace(&1, @context, "\\1"))
    end
  end

  defp said(%{"type" => "proposed_plan"} = item, _messages), do: [drawn(item["markdown"])]

  defp said(item, messages) do
    message = messages[{"message", item["messageId"]}]
    text = get(message, "text") || item["text"]

    [
      if is_binary(text) do
        text
        |> ComposerContext.as_sent(get(message || item, "attachments"))
        |> ComposerContext.plain_citations()
        |> drawn()
      end
    ]
  end

  defp count(texts, query) do
    for text when is_binary(text) <- texts, reduce: 0 do
      sum -> sum + (text |> comparable() |> :binary.matches(query) |> length())
    end
  end

  defp comparable(text), do: text |> TextFold.fold() |> String.replace(~r/\s+/u, " ")

  # The words of the Markdown clients draw: a link's label and not where it leads, and no
  # marks of bold, struck or code text. A code block is drawn as it is.
  defp drawn(text) when is_binary(text) do
    if String.contains?(text, ["](", "**", "~~", "`"]) do
      ~r/```.*?(?:```|\z)/s
      |> Regex.split(text, include_captures: true)
      |> Enum.map_join(fn
        "```" <> _ = block ->
          block

        prose ->
          prose
          |> String.replace(~r/!?\[([^\[\]\n]*)\]\([^()\n]*(?:\([^()\n]*\)[^()\n]*)*\)/, "\\1")
          |> String.replace(~r/`([^`\n]+)`/, "\\1")
          |> String.replace(~r/\*\*([^*\n]+)\*\*/, "\\1")
          |> String.replace(~r/~~([^~\n]+)~~/, "\\1")
      end)
    else
      text
    end
  end

  defp drawn(_text), do: nil

  defp select(entries, input, seq) do
    total = entries |> Enum.map(&elem(&1, 2)) |> Enum.sum()

    at =
      cond do
        total == 0 -> 0
        index = input["index"] -> min(index, total - 1)
        true -> Integer.mod(start(entries, input["start"]) + (input["offset"] || 0), total)
      end

    %{
      "snapshotSequence" => seq,
      "totalMatches" => total,
      "activeIndex" => at,
      "match" => match(entries, at)
    }
  end

  # The number of the match a find starts at, one past the last when none is left.
  defp start(_entries, nil), do: 0

  defp start(entries, %{"entryId" => id, "occurrence" => occurrence}) do
    case Enum.split_while(entries, &(elem(&1, 0) != id)) do
      {_, []} -> 0
      {before, [{_, _, n} | _]} -> Enum.sum_by(before, &elem(&1, 2)) + min(occurrence, n)
    end
  end

  defp match([], _at), do: nil

  defp match([{id, run_id, count} | _], at) when at < count,
    do: %{"entryId" => id, "runId" => run_id, "occurrence" => at}

  defp match([{_, _, count} | rest], at), do: match(rest, at - count)
end
