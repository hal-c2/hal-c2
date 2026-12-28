defmodule HalC2.FileDiffPropTest do
  @moduledoc """
  The diff a file change is kept as (`HalC2.Orchestration.FileDiff`), over texts of a few
  repeated lines, with and without a line end last, and paths with anything in them.

  The promise: applying the diff to the text before, by its hunks' line numbers alone, gives
  the text after, and its counts are the lines it adds and removes; whatever a path holds,
  the diff has one header, which names it; and the same change handed over as its hunks
  (`placed/3`) or as a patch without git's header (`patch/2`) is the same diff. The diffs of
  a call's files, joined, are read back as those files, each once and in order. An item that is
  told of its change again (`put/2`) never keeps the counts of a diff it no longer holds.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Orchestration.FileDiff

  @moduletag timeout: :infinity

  property "a diff turns the text before into the one after, however it was handed over",
    numtests: HalC2.Prop.numtests(500) do
    forall {path, before, edited} <- {path(), text(), text()} do
      {diff, added, removed} = FileDiff.change(path, before, edited)

      if before == edited do
        {diff, added, removed} == {"", 0, 0}
      else
        [git, old, new | rest] = lines(diff)
        hunks = Enum.join(rest)

        (patched(before, rest) == {edited, added, removed} and
           [git, old, new] == header(path) and
           FileDiff.patch(diff, nil) == {diff, added, removed} and
           FileDiff.patch(hunks, %{path: path}) == {diff, added, removed} and
           FileDiff.placed(path, reported(rest)) == {diff, added, removed})
        |> when_fail(IO.puts(diff))
      end
    end
  end

  property "the diffs of a call's files are read back as those files",
    numtests: HalC2.Prop.numtests(200) do
    forall files <- resize(4, non_empty(list({path(), text(), text()}))) do
      changed = for {_, before, edited} = file <- files, before != edited, do: file
      parts = for {path, before, edited} <- files, do: FileDiff.change(path, before, edited)

      case FileDiff.fields(parts) do
        nil ->
          changed == []

        %{"diffStr" => diff, "additions" => added, "deletions" => removed} ->
          read =
            for file <- String.split(diff, ~r/^(?=diff --git )/m, trim: true) do
              [git, old, new | rest] = lines(file)
              {[git, old, new], rest}
            end

          Enum.map(read, &elem(&1, 0)) == Enum.map(changed, &header(elem(&1, 0))) and
            {added, removed} ==
              Enum.zip_reduce(read, changed, {0, 0}, fn {_, rest}, {_, before, edited}, {a, r} ->
                {^edited, added, removed} = patched(before, rest)
                {a + added, r + removed}
              end)
      end
    end
  end

  # An item is told of its change more than once: as it starts, and as it ends.
  property "an item's counts are always those of the diff it holds",
    numtests: HalC2.Prop.numtests(200) do
    forall updates <- list({text(), text(), oneof([:counted, :uncounted, :no_diff])}) do
      told =
        for {{before, edited, how}, n} <- Enum.with_index(updates) do
          fields = FileDiff.fields([FileDiff.change("f", before, edited)]) || %{}

          case how do
            :counted -> fields
            :uncounted -> Map.take(fields, ["diffStr"])
            :no_diff -> %{}
          end
          |> Map.put("status", n)
        end

      item = Enum.reduce(told, %{"id" => "i"}, &FileDiff.put(&2, &1))
      last = told |> Enum.reverse() |> Enum.find(%{}, & &1["diffStr"])

      Map.take(item, ~w(diffStr additions deletions)) == Map.delete(last, "status") and
        item["id"] == "i" and item["status"] == if(told != [], do: length(told) - 1)
    end
  end

  # What no patch holds is refused whole, and what is taken keeps to its own hunks.
  property "a text is a patch only when its hunks hold the lines they say",
    numtests: HalC2.Prop.numtests(500) do
    forall {before, edited, at} <- {text(), text(), integer(0, 30)} do
      {diff, _, _} = FileDiff.change("f", before, edited)
      hunks = diff |> lines() |> Enum.drop(3)
      signed = for {<<sign, _::binary>>, n} <- Enum.with_index(hunks), sign in ~c" +-", do: n

      implies signed != [] do
        cut = List.delete_at(hunks, Enum.at(signed, rem(at, length(signed))))
        FileDiff.patch(Enum.join(cut), %{path: "f"}) == nil
      end
    end
  end

  # Clients count and show every changed line after a hunk's header, in it or not.
  property "a text with one changed line too many is no patch, wherever that line is",
    numtests: HalC2.Prop.numtests(500) do
    forall {files, line, at} <-
             {resize(3, non_empty(list({path(), text(), text()}))), oneof(["+x\n", "-x\n"]),
              nat()} do
      diff = Enum.map_join(files, fn {path, a, b} -> path |> FileDiff.change(a, b) |> elem(0) end)

      implies diff != "" do
        git = lines(diff)
        [_, _, _ | hunks] = git
        added = &(&1 |> List.insert_at(rem(at, length(&1) + 1), line) |> Enum.join())

        FileDiff.patch(diff, nil) != nil and FileDiff.patch(added.(git), nil) == nil and
          FileDiff.patch(added.(hunks), %{path: "f"}) == nil
      end
    end
  end

  # --- the diff, applied by its line numbers --------------------------------------------

  defp patched(before, diff) do
    before = lines(before)

    {out, next, added, removed} =
      Enum.reduce(ended(diff), {[], 1, 0, 0}, &apply_line(&1, &2, before))

    {Enum.join(out ++ Enum.drop(before, next - 1)), added, removed}
  end

  defp apply_line({:hunk, [old, olds, new, news]}, {out, next, added, removed}, before) do
    # A side without lines is named by the line before it.
    start = if olds == 0, do: old + 1, else: old
    out = out ++ Enum.slice(before, next - 1, start - next)
    ^new = length(out) + if(news == 0, do: 0, else: 1)
    {out, start, added, removed}
  end

  defp apply_line({"+", line}, {out, next, added, removed}, _before),
    do: {out ++ [line], next, added + 1, removed}

  defp apply_line({sign, line}, {out, next, added, removed}, before) do
    ^line = Enum.at(before, next - 1)

    if sign == " ",
      do: {out ++ [line], next + 1, added, removed},
      else: {out, next + 1, added, removed + 1}
  end

  # The diff's lines, one that ends its file without a line end said so.
  defp ended([line, "\\ No newline" <> _ | rest]),
    do: ended([String.trim_trailing(line, "\n") | rest])

  defp ended(["@@ " <> _ = hunk | rest]) do
    numbers =
      Regex.run(~r/\A@@ -(\d+),(\d+) \+(\d+),(\d+) @@\n\z/, hunk, capture: :all_but_first)

    [{:hunk, Enum.map(numbers, &String.to_integer/1)} | ended(rest)]
  end

  defp ended([<<sign::binary-size(1), line::binary>> | rest]), do: [{sign, line} | ended(rest)]
  defp ended([]), do: []

  # The hunks as Claude reports them: where each starts, and its lines.
  defp reported(["@@ " <> _ = hunk | rest]) do
    {mine, rest} = Enum.split_while(rest, &(not String.starts_with?(&1, "@@ ")))
    [{:hunk, [old, _, new, _]}] = ended([hunk])
    lines = Enum.map(mine, &String.trim_trailing(&1, "\n"))
    [%{"oldStart" => old, "newStart" => new, "lines" => lines} | reported(rest)]
  end

  defp reported([]), do: []

  defp lines(text), do: ~r/[^\n]*\n|[^\n]+/ |> Regex.scan(text) |> Enum.map(&hd/1)

  # As git writes a path: quoted when it holds what would end the line or the name.
  defp header(path) do
    [a, b] =
      for side <- ["a/", "b/"] do
        name = side <> path

        if name =~ ~r/[\n\t"\\]/,
          do:
            ~s(") <>
              String.replace(name, ["\n", "\t", "\"", "\\"], fn
                "\n" -> "\\n"
                "\t" -> "\\t"
                other -> "\\" <> other
              end) <> ~s("),
          else: name
      end

    ["diff --git #{a} #{b}\n", "--- #{a}\n", "+++ #{b}\n"]
  end

  # --- generators -------------------------------------------------------------------------

  defp path do
    let parts <-
          resize(
            4,
            non_empty(
              list(oneof(["a", "/", ".ts", "\n+++ b/c", "\ndiff --git ", "\t", "\"", "\\"]))
            )
          ),
        do: "p" <> Enum.join(parts)
  end

  # Few lines, so that texts share many, and ones that read like a diff's own.
  defp text do
    let {lines, last} <-
          {resize(
             30,
             list(
               oneof(["a\n", "b\n", "\n", "@@ -1 +1 @@\n", "-- a\n", "++ b\n", "diff --git x\n"])
             )
           ), oneof(["", "", "end", "\\ No"])},
        do: Enum.join(lines) <> last
  end
end
