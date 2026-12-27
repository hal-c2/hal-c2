defmodule HalC2.AntigravityEditDiffPropTest do
  @moduledoc """
  The diffs of Antigravity's own edits (`HalC2.Acp.Antigravity.EditDiff.fields/2`), over
  files of a few repeated lines and edits of one or more pieces of text with or without the
  lines they lie in.

  The promise: an edit is placed iff each piece's text starts exactly once in its lines, no
  two overlap and the file would change, or it fills an empty file; applying the diff to the file, by its hunks' line
  numbers alone, then gives the edited file, and its counts are the lines it adds and
  removes. So what an approval shows is what the edit would do, or nothing.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Acp.Antigravity.EditDiff

  @moduletag timeout: :infinity

  property "the diff turns the file into the edited one, or the edit is not placed",
    numtests: HalC2.Prop.numtests(500) do
    forall {text, chunks} <- edit() do
      input =
        for {old, new, from, to} <- chunks,
            do: %{
              "TargetContent" => old,
              "ReplacementContent" => new,
              "StartLine" => from,
              "EndLine" => to
            }

      call = %{
        "content" => [%{"type" => "diff", "path" => "f.txt", "newText" => ""}],
        "rawInput" => %{"ReplacementChunks" => input}
      }

      fields = fields(text, call)
      expected = edited(text, chunks)

      outcome =
        if expected == nil or expected == text,
          do: fields == nil,
          else: fields != nil and patched(text, fields) == expected

      outcome
      |> when_fail(IO.inspect({text, chunks, expected, fields}, label: "edit"))
      |> aggregate([if(fields, do: :placed, else: :not_placed)])
    end
  end

  defp fields(text, call) do
    ws = HalC2.Prop.scratch_home("agy-edit-diff")
    File.write!(Path.join(ws, "f.txt"), text)
    fields = EditDiff.fields(call, ws)
    File.rm_rf!(ws)
    fields
  after
    HalC2.Prop.restore_env()
  end

  # --- what the edit does, read plainly -----------------------------------------------

  # An empty file, or a new one, takes the text of an edit that replaces nothing.
  defp edited("", [{"", new, _from, _to}]), do: new

  defp edited(text, chunks) do
    places = Enum.map(chunks, &place(text, &1))

    if nil not in places do
      ordered = Enum.sort(places)

      apart =
        ordered |> Enum.zip(tl(ordered)) |> Enum.all?(fn {{a, n, _}, {b, _, _}} -> a + n <= b end)

      if apart do
        ordered
        |> Enum.reverse()
        |> Enum.reduce(text, fn {at, size, new}, text ->
          binary_part(text, 0, at) <>
            new <> binary_part(text, at + size, byte_size(text) - at - size)
        end)
      end
    end
  end

  defp place(text, {old, new, from, to}) do
    starts =
      for at <- 0..byte_size(text)//1,
          String.starts_with?(binary_part(text, at, byte_size(text) - at), old),
          line = 1 + length(:binary.matches(binary_part(text, 0, at), "\n")),
          line >= from and (to == nil or line <= to),
          do: at

    with [at] <- starts, true <- old != "", do: {at, byte_size(old), new}, else: (_ -> nil)
  end

  # --- the diff, applied by its line numbers --------------------------------------------

  defp patched(text, %{"diffStr" => diff, "additions" => added, "deletions" => removed}) do
    [_, _, _ | rest] = lines(diff)
    before = lines(text)
    {out, next, counts} = Enum.reduce(ended(rest), {[], 1, {0, 0}}, &apply_line(&1, &2, before))
    if counts == {added, removed}, do: Enum.join(out ++ Enum.drop(before, next - 1))
  end

  defp apply_line({:hunk, old, olds, new, news}, {out, next, counts}, before) do
    # A side without lines is named by the line before it.
    start = if olds == 0, do: old + 1, else: old
    out = out ++ Enum.slice(before, next - 1, start - next)
    ^new = length(out) + if(news == 0, do: 0, else: 1)
    {out, start, counts}
  end

  defp apply_line({" ", line}, {out, next, counts}, before) do
    ^line = Enum.at(before, next - 1)
    {out ++ [line], next + 1, counts}
  end

  defp apply_line({"-", line}, {out, next, {added, removed}}, before) do
    ^line = Enum.at(before, next - 1)
    {out, next + 1, {added, removed + 1}}
  end

  defp apply_line({"+", line}, {out, next, {added, removed}}, _before),
    do: {out ++ [line], next, {added + 1, removed}}

  # The diff's lines, one that ends its file without a line end said so.
  defp ended([line, "\\ No newline" <> _ | rest]),
    do: ended([String.trim_trailing(line, "\n") | rest])

  defp ended(["@@ " <> _ = hunk | rest]) do
    [old, olds, new, news] =
      ~r/\A@@ -(\d+),(\d+) \+(\d+),(\d+) @@\n\z/
      |> Regex.run(hunk, capture: :all_but_first)
      |> Enum.map(&String.to_integer/1)

    [{:hunk, old, olds, new, news} | ended(rest)]
  end

  defp ended([<<sign::binary-size(1), line::binary>> | rest]), do: [{sign, line} | ended(rest)]
  defp ended([]), do: []

  defp lines(text), do: ~r/[^\n]*\n|[^\n]+/ |> Regex.scan(text) |> Enum.map(&hd/1)

  # --- generators -------------------------------------------------------------------------

  # Mostly an edit of text the file holds, so that most are placed.
  defp edit do
    let lines <- resize(40, list(oneof(["a\n", "b\n", "c d\n", "e\n", "\n", "fg\n"]))) do
      let {last, chunks} <- {oneof(["", "", "end"]), resize(4, non_empty(list(chunk(lines))))},
          do: {Enum.join(lines) <> last, chunks}
    end
  end

  defp chunk(lines) do
    let {at, count, new, from, span} <-
          {integer(0, length(lines)), integer(0, 3), text(), oneof([:any, :there, :there]),
           oneof([nil, 0, 5])} do
      old = lines |> Enum.slice(at, count) |> Enum.join()
      from = if from == :there, do: at + 1, else: 1

      let old <- oneof([old, old, String.trim_trailing(old, "\n"), text()]),
          do: {old, new, from, span && from + span}
    end
  end

  defp text,
    do:
      let(parts <- resize(4, list(oneof(["a", "x", "\n", "c d\n", "y\n"]))), do: Enum.join(parts))
end
