defmodule HalC2.Space.Search do
  @moduledoc """
  Full-text search of a Space's live pages (`space.search`). Every word of the query must
  be in the page's title or its blocks' text, ignoring case and possibly inside a longer
  word ("sour" finds "sourcing"). A one-letter word written against symbols, as in `C++`,
  `C#` or `e.g.`, is looked for with them, and a query with no words, such as `->`, is
  looked for as written. Pages whose title matches come first, then by title.

  Like `HalC2.Space.Links`, it reads the Space's state when asked and stores nothing.
  """

  alias HalC2.Space
  alias HalC2.Space.{Links, Pages}

  @limit 20
  @max 50
  @before 40
  @snippet 160
  @word ~r/[\p{L}\p{N}_]+/u
  @around ~r/^[\p{Ps}\p{Pe}\p{Pi}\p{Pf}"'.,;:!?]+|[\p{Ps}\p{Pe}\p{Pi}\p{Pf}"'.,;:!?]+$/u

  @doc """
  The live pages matching `query`, at most `limit` (20 by default, 50 at most), each with
  where it matched (`title`, `body` or `both`), the first matching block and a snippet of it.
  """
  def search(space_id, query, limit \\ nil)

  def search(space_id, query, limit) when is_binary(query) do
    with {:ok, state} <- Space.state(space_id) do
      case terms(query) do
        [] ->
          {:ok, []}

        terms ->
          blocks = Links.blocks_by_page(state)

          {:ok,
           state
           |> Pages.live()
           |> Enum.flat_map(&hit(&1, Map.get(blocks, &1["id"], []), terms))
           |> Enum.sort_by(
             &{&1["matchedIn"] == "body", String.downcase(&1["title"]), &1["pageId"]}
           )
           |> Enum.take(limit(limit))}
      end
    end
  end

  def search(_space_id, _query, _limit), do: {:error, :invalid, "The query is text."}

  defp terms(query) do
    folded = query |> String.trim() |> String.downcase()

    case folded |> String.split() |> Enum.flat_map(&words/1) |> Enum.uniq() do
      [] when folded != "" -> [folded]
      words -> words
    end
  end

  # The words of one run of the query, between spaces. A one-letter word with symbols
  # against it would be found nearly anywhere, so such a run is looked for whole, less
  # the quotes, brackets and sentence marks around it.
  defp words(run) do
    words = @word |> Regex.scan(run) |> List.flatten()
    whole = Regex.replace(@around, run, "")

    if words != [whole] and Enum.any?(words, &(String.length(&1) == 1)),
      do: [whole],
      else: words
  end

  defp hit(page, blocks, terms) do
    title = Links.title(page)
    in_title = String.downcase(title)
    texts = for %{"text" => text} = b <- blocks, is_binary(text), text != "", do: {b, text}
    folded = for {b, text} <- texts, do: {b, text, String.downcase(text)}

    found? =
      &(String.contains?(in_title, &1) or
          Enum.any?(folded, fn {_, _, f} -> String.contains?(f, &1) end))

    if Enum.all?(terms, found?) do
      title? = Enum.any?(terms, &String.contains?(in_title, &1))
      block = Enum.find(folded, fn {_, _, f} -> Enum.any?(terms, &String.contains?(f, &1)) end)

      [
        %{
          "pageId" => page["id"],
          "title" => title,
          "matchedIn" => matched_in(title?, block != nil),
          "blockId" => block && elem(block, 0)["id"],
          "snippet" => snippet(block, texts, terms)
        }
      ]
    else
      []
    end
  end

  defp matched_in(true, true), do: "both"
  defp matched_in(true, false), do: "title"
  defp matched_in(false, true), do: "body"

  defp snippet(nil, [{_, text} | _], _terms), do: Links.snippet(text, @snippet)
  defp snippet(nil, [], _terms), do: ""

  # Starts a little before the first term the block holds.
  defp snippet({_, text, folded}, _texts, terms) do
    at =
      terms
      |> Enum.flat_map(fn term ->
        case :binary.match(folded, term) do
          {at, _} -> [String.length(binary_part(folded, 0, at))]
          :nomatch -> []
        end
      end)
      |> Enum.min()

    from = max(at - @before, 0)
    cut = Links.snippet(String.slice(text, from, @snippet * 2), @snippet)
    if from > 0, do: "…" <> cut, else: cut
  end

  defp limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max)
  defp limit(_), do: @limit
end
