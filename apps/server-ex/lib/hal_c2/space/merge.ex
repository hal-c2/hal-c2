defmodule HalC2.Space.Merge do
  @moduledoc """
  A three-way merge of one block's text: the words both editors started from
  (`base`), the words now on the page (`current`), and the words a concurrent
  edit proposes (`proposed`). Pure, like `HalC2.Patch`.

  Texts are split into word and whitespace tokens, so edits to different
  words of the same sentence merge and edits to the same words do not. A
  merge is `{:ok, text}` when the two sides' changes (against `base`) touch
  different tokens, agree where they touch, or only insert at the same
  place — both insertions survive, the page's first. Anything else is
  `:conflict`: no merged text is invented, and the caller keeps both
  versions for a person to settle (`HalC2.Space.Blocks`).

  This is deliberately not a CRDT. Space blocks are short, whole-block edits
  already cross the wire as one `text`, and every client (QML/C++, the TUI)
  would have to carry the CRDT to edit offline — a revision check plus this
  merge keeps the model in the MC, where the stream already serialises
  edits one at a time.
  """

  @doc "Merges `proposed` onto `current`, both made from `base`: `{:ok, text}` or `:conflict`."
  def merge(base, current, proposed)
      when is_binary(base) and is_binary(current) and is_binary(proposed) do
    cond do
      proposed == base -> {:ok, current}
      current == base -> {:ok, proposed}
      current == proposed -> {:ok, current}
      true -> merge_tokens(tokens(base), tokens(current), tokens(proposed))
    end
  end

  def merge(_, _, _), do: :conflict

  @doc "The tokens a merge works in: runs of whitespace and runs of the rest, in order."
  def tokens(text), do: Regex.scan(~r/\s+|\S+/u, text) |> Enum.map(&hd/1)

  defp merge_tokens(base, current, proposed) do
    mine = hunks(base, current)
    theirs = hunks(base, proposed)

    if Enum.any?(mine, fn a -> Enum.any?(theirs, &clash?(a, &1)) end) do
      :conflict
    else
      {:ok, base |> apply_hunks(mine ++ theirs) |> Enum.join()}
    end
  end

  # One side's changes against base, as {start, length, replacement} over base
  # token indexes. An insertion has length 0.
  defp hunks(base, changed) do
    base
    |> List.myers_difference(changed)
    |> Enum.reduce({0, []}, fn
      {:eq, tokens}, {at, acc} -> {at + length(tokens), acc}
      {:del, tokens}, {at, acc} -> {at + length(tokens), [{at, length(tokens), []} | acc]}
      {:ins, tokens}, {at, acc} -> {at, [{at, 0, tokens} | acc]}
    end)
    |> elem(1)
    |> Enum.reverse()
    |> coalesce()
  end

  # A deletion next to an insertion at its edge is one replacement.
  defp coalesce([{s, len, []}, {s2, 0, ins} | rest]) when s2 == s + len,
    do: coalesce([{s, len, ins} | rest])

  defp coalesce([{s, 0, ins}, {s, len, []} | rest]), do: coalesce([{s, len, ins} | rest])
  defp coalesce([hunk | rest]), do: [hunk | coalesce(rest)]
  defp coalesce([]), do: []

  # Two changes clash when they replace overlapping base tokens differently,
  # or one inserts strictly inside what the other replaces. Insertions at a
  # replacement's edge, and two insertions at one place, do not clash.
  defp clash?({s, len, replacement}, {s, len, replacement}), do: false

  defp clash?({s1, len1, _}, {s2, len2, _}) do
    cond do
      len1 > 0 and len2 > 0 -> s1 < s2 + len2 and s2 < s1 + len1
      len1 == 0 and len2 == 0 -> false
      len1 == 0 -> s1 > s2 and s1 < s2 + len2
      true -> s2 > s1 and s2 < s1 + len1
    end
  end

  # Applies non-clashing hunks (either side's) to base, walking base token by
  # token: at each place, insertions there (the page's side first), then a
  # replacement starting there in place of the tokens it covers, else the
  # base token itself. Equal hunks are applied once.
  defp apply_hunks(base, hunks) do
    by_start = hunks |> Enum.uniq() |> Enum.group_by(fn {s, _, _} -> s end)
    walk(base, 0, length(base), by_start, [])
  end

  defp walk(_base, at, total, by_start, out) when at > total,
    do: out ++ inserts(by_start, at)

  defp walk(base, at, total, by_start, out) do
    out = out ++ inserts(by_start, at)

    case Enum.find(Map.get(by_start, at, []), fn {_, len, _} -> len > 0 end) do
      {_, len, replacement} ->
        walk(base, at + len, total, by_start, out ++ replacement)

      nil when at < total ->
        walk(base, at + 1, total, by_start, out ++ [Enum.at(base, at)])

      nil ->
        out
    end
  end

  defp inserts(by_start, at) do
    by_start
    |> Map.get(at, [])
    |> Enum.filter(fn {_, len, _} -> len == 0 end)
    |> Enum.flat_map(fn {_, _, tokens} -> tokens end)
  end
end
