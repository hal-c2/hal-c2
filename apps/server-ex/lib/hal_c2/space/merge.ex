defmodule HalC2.Space.Merge do
  @moduledoc """
  A three-way merge of one block's text: the words both editors started from
  (`base`), the words now on the page (`current`), and the words a concurrent
  edit proposes (`proposed`). Pure, like `HalC2.Patch`. A page's whole file merges
  with `merge_document/3`, block by block, so its cost stays bounded in the Space's
  stream.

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

  alias HalC2.Space.Markdown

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

  # A document merge works in Markdown blocks, so its diff costs blocks, not words. It
  # runs in the Space's stream, which edits wait on, so past these bounds the document
  # is a conflict (the file wins) instead of a stall.
  @max_blocks 20_000
  @max_changes 600
  @word_bytes 2 * 1024

  @doc """
  Merges `proposed` onto `current`, whole Markdown documents both made from `base`:
  `{:ok, text}` or `:conflict`. Blocks (runs of text between blank lines) only one side
  changed take that side's change; blocks both sides changed merge word by word, as
  `merge/3`. Where one side made them another kind of block (a quote a list, say), the
  other's lines are written in the old kind, so it may change their words but not add or
  drop lines, and two new kinds do not merge: either would leave a block neither wrote,
  the two kinds' markers interleaved. The work is bounded: a document past `@max_blocks`
  blocks, either side
  inserting and deleting more than `@max_changes` blocks, or both sides changing more
  than `@word_bytes` of the same blocks, is a conflict.
  """
  def merge_document(base, current, proposed)
      when is_binary(base) and is_binary(current) and is_binary(proposed) do
    cond do
      proposed == base -> {:ok, current}
      current == base -> {:ok, proposed}
      current == proposed -> {:ok, current}
      true -> merge_blocks(blocks(base), blocks(current), blocks(proposed))
    end
  end

  def merge_document(_, _, _), do: :conflict

  @doc """
  `List.myers_difference/2`, bounded like a document merge: lists more than `@max_changes`
  insertions and deletions apart are `a` deleted and `b` inserted, whole.
  """
  def diff(a, b) do
    if near?(a, b),
      do: List.myers_difference(a, b),
      else: Enum.reject([del: a, ins: b], &match?({_, []}, &1))
  end

  @doc """
  What turns the list `old` into `new`, told apart by their keys: each run of differences
  as `{what goes, what comes, the last of `old` kept above it or nil}`, bounded as
  `diff/2`.
  """
  def runs(old, old_keys, new, new_keys) do
    {runs, _, _, anchor, run} =
      old_keys
      |> diff(new_keys)
      |> Enum.reduce({[], old, new, nil, {[], []}}, fn
        {:eq, keys}, {runs, old, new, anchor, {gone, come}} ->
          {kept, old} = Enum.split(old, length(keys))
          new = Enum.drop(new, length(keys))
          {[{gone, come, anchor} | runs], old, new, List.last(kept), {[], []}}

        {:del, keys}, {runs, old, new, anchor, {gone, come}} ->
          {more, old} = Enum.split(old, length(keys))
          {runs, old, new, anchor, {gone ++ more, come}}

        {:ins, keys}, {runs, old, new, anchor, {gone, come}} ->
          {more, new} = Enum.split(new, length(keys))
          {runs, old, new, anchor, {gone, come ++ more}}
      end)

    {gone, come} = run
    Enum.reverse([{gone, come, anchor} | runs]) |> Enum.reject(&match?({[], [], _}, &1))
  end

  # The blocks a document merge works in: text between blank lines, and the blank lines,
  # with either line end (a CRLF file's text keeps its CRLFs).
  defp blocks(text),
    do:
      ~r/\r?\n(?:[ \t]*\r?\n)+/
      |> Regex.split(text, include_captures: true)
      |> Enum.reject(&(&1 == ""))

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

  defp merge_blocks(base, current, proposed) do
    if Enum.any?([base, current, proposed], &(length(&1) > @max_blocks)) or
         not near?(base, current) or not near?(base, proposed) do
      :conflict
    else
      mine = hunks(base, current)
      theirs = hunks(base, proposed)
      {clusters, plain} = clusters(mine, theirs)

      clusters
      |> Enum.reduce_while({:ok, plain, 0}, fn cluster, {:ok, acc, spent} ->
        case word_merge(base, cluster, spent) do
          {:ok, hunk, spent} -> {:cont, {:ok, [hunk | acc], spent}}
          :conflict -> {:halt, :conflict}
        end
      end)
      |> case do
        {:ok, hunks, _} -> {:ok, base |> apply_hunks(hunks) |> Enum.join()}
        :conflict -> :conflict
      end
    end
  end

  # Where both sides changed the same blocks: those blocks of base, with each side's
  # changes there, merge word by word into one replacement, within the byte budget.
  defp word_merge(base, {s, e, mine, theirs}, spent) do
    region = Enum.slice(base, s, e - s)
    shift = fn hunks -> Enum.map(hunks, fn {at, len, r} -> {at - s, len, r} end) end
    one = region |> apply_hunks(shift.(mine)) |> Enum.join()
    two = region |> apply_hunks(shift.(theirs)) |> Enum.join()
    region = Enum.join(region)
    spent = spent + byte_size(region) + byte_size(one) + byte_size(two)

    with true <- spent <= @word_bytes * 3,
         true <- kept?(region, one, two),
         {:ok, text} <- merge(region, one, two) do
      {:ok, {s, e - s, [text]}, spent}
    else
      _ -> :conflict
    end
  end

  # Whether two sides' changes to a region keep it one kind of block: both the same kind
  # (a blank side, the region deleted, is any), or one made it another and the other kept
  # the region's lines, changing only their words.
  defp kept?(region, one, two) do
    case Enum.uniq(Enum.reject([kind(one), kind(two)], &is_nil/1)) do
      [_, _] = kinds ->
        same = Enum.find([one, two], &(kind(&1) == kind(region)))
        kind(region) in kinds and lines(same) == lines(region)

      _ ->
        true
    end
  end

  defp lines(text), do: length(String.split(text, "\n"))

  # What kind of block text starts with, by its first line that is not blank: nil for
  # none. Only the kinds whose markers a word merge could interleave are told apart.
  defp kind(text) do
    case Regex.run(~r/^[ \t]*(\S.*)$/m, text, capture: :all_but_first) do
      nil -> nil
      [line] -> line_kind(String.trim_trailing(line))
    end
  end

  defp line_kind(line) do
    cond do
      Markdown.divider?(line) -> :rule
      String.starts_with?(line, ">") -> :quote
      String.starts_with?(line, "|") -> :table
      Regex.match?(~r/^\#{1,6}(\s|$)/, line) -> :heading
      Regex.match?(~r/^(`{3,}|~{3,}|\$\$)/, line) -> :code
      Regex.match?(~r/^([-*+]|\d{1,9}[.)])(\s|$)/, line) -> :list
      true -> :paragraph
    end
  end

  # Clashing changes, grouped into the base spans they cover, each with the changes of
  # either side inside it: `{[{start, end, mine, theirs}], other changes}`. A change at
  # a span's edge that clashes with nothing stays outside it.
  defp clusters(mine, theirs) do
    spans =
      for a <- mine, b <- theirs, clash?(a, b) do
        {min(elem(a, 0), elem(b, 0)), max(stop(a), stop(b))}
      end

    spans = grow(spans, mine ++ theirs)
    inside = fn hunk -> Enum.find(spans, &inside?(hunk, &1)) end
    plain = Enum.reject(mine ++ theirs, inside)

    clusters =
      for {s, e} = span <- spans do
        {s, e, Enum.filter(mine, &inside?(&1, span)), Enum.filter(theirs, &inside?(&1, span))}
      end

    {clusters, plain}
  end

  # Spans joined where they overlap and widened over every change inside them, until
  # nothing changes.
  defp grow(spans, hunks) do
    widened =
      Enum.map(spans, fn span ->
        hunks
        |> Enum.filter(&inside?(&1, span))
        |> Enum.reduce(span, fn {at, _, _} = h, {s, e} -> {min(s, at), max(e, stop(h))} end)
      end)

    joined =
      widened
      |> Enum.sort()
      |> Enum.reduce([], fn
        {s, e}, [{s0, e0} | rest] when s < e0 -> [{s0, max(e, e0)} | rest]
        span, acc -> [span | acc]
      end)
      |> Enum.reverse()

    if joined == spans, do: spans, else: grow(joined, hunks)
  end

  defp stop({at, len, _}), do: at + len

  # Whether `a` becomes `b` in at most `@max_changes` inserted and deleted blocks. This is
  # Myers' forward pass cut off at that many, so it costs at most that many squared steps
  # (plus the snakes), where `List.myers_difference/2` costs its whole distance squared.
  defp near?(a, b) do
    a = List.to_tuple(a)
    b = List.to_tuple(b)
    {n, m} = {tuple_size(a), tuple_size(b)}

    Enum.reduce_while(0..@max_changes, %{1 => 0}, fn d, v ->
      Enum.reduce_while(-d..d//2, v, fn k, v ->
        x = if k == -d or (k != d and v[k - 1] < v[k + 1]), do: v[k + 1], else: v[k - 1] + 1
        x = snake(a, b, x, x - k, n, m)
        if x >= n and x - k >= m, do: {:halt, :near}, else: {:cont, Map.put(v, k, x)}
      end)
      |> case do
        :near -> {:halt, true}
        v -> {:cont, v}
      end
    end) == true
  end

  defp snake(a, b, x, y, n, m) when x < n and y < m and elem(a, x) == elem(b, y),
    do: snake(a, b, x + 1, y + 1, n, m)

  defp snake(_a, _b, x, _y, _n, _m), do: x

  defp inside?({at, 0, _}, {s, e}), do: at > s and at < e
  defp inside?({at, len, _}, {s, e}), do: at < e and at + len > s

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
    base |> walk(0, by_start, []) |> Enum.reverse() |> Enum.concat()
  end

  # `out` holds runs of tokens, newest first, so each step is constant work.
  defp walk(base, at, by_start, out) do
    out = [inserts(by_start, at) | out]

    case Enum.find(Map.get(by_start, at, []), fn {_, len, _} -> len > 0 end) do
      {_, len, replacement} ->
        walk(Enum.drop(base, len), at + len, by_start, [replacement | out])

      nil ->
        case base do
          [token | rest] -> walk(rest, at + 1, by_start, [[token] | out])
          [] -> out
        end
    end
  end

  defp inserts(by_start, at) do
    by_start
    |> Map.get(at, [])
    |> Enum.filter(fn {_, len, _} -> len == 0 end)
    |> Enum.flat_map(fn {_, _, tokens} -> tokens end)
  end
end
