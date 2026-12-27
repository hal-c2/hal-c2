defmodule HalC2.Acp.Antigravity.EditDiff do
  @moduledoc """
  The diff of an edit Antigravity makes itself. It reports the text it replaces and the
  text it puts there, without saying where, so the edit is placed in the file as it stands
  before the edit runs. Ported from upstream T3 Code's `AntigravityEditLocation.ts`
  (pingdotgg/t3code#28629), which places whole lines only.
  """

  alias HalC2.Acp.Antigravity.{ClientFiles, Protocol}
  alias HalC2.PullRequests.GitHub

  @max_text 256 * 1024
  @max_diff 64_000
  @context 3

  @doc """
  The `file_change` fields of an edit that has not run yet (`diffStr`, a unified diff, and
  its line counts), or nil when the edit is not placed: its text is not in the file exactly
  once, was cut, or is too long, or the file is not a text of the workspace `cwd`.
  """
  @spec fields(map, String.t()) :: map | nil
  def fields(%{"content" => content} = call, cwd) when is_list(content) do
    diffs = for %{"type" => "diff", "path" => path} = diff <- content, is_binary(path), do: diff

    with [requested] <- diffs |> Enum.map(& &1["path"]) |> Enum.uniq(),
         [_ | _] = chunks <- chunks(call, diffs),
         true <- Enum.all?(chunks, &usable?/1),
         true <-
           chunks |> Enum.map(&(byte_size(&1.old) + byte_size(&1.new))) |> Enum.sum() <= @max_text,
         {:ok, path, before} <- ClientFiles.before_edit(cwd, requested),
         text = lf(before || ""),
         {:ok, edited} <- replace(text, chunks),
         ops = ops(lines(text), lines(edited)),
         {added, removed} when added + removed > 0 <- {count(ops, :ins), count(ops, :del)},
         diff = header(path, before) <> hunks(ops),
         true <- String.length(diff) <= @max_diff do
      %{"diffStr" => diff, "additions" => added, "deletions" => removed}
    else
      _ -> nil
    end
  end

  def fields(_call, _cwd), do: nil

  # --- what the edit replaces -------------------------------------------------------

  # One tool sends its replacement at the top of its input, another a list of them; the
  # agent takes either spelling of a name and prefers the first. An edit whose input says
  # neither is read from its content.
  defp chunks(call, diffs) do
    input = if is_map(call["rawInput"]), do: call["rawInput"], else: %{}
    announced = get_in(call, ["locations", Access.at(0), "line"])

    case field(input, "ReplacementChunks", "replacement_chunks") do
      [chunk] ->
        [chunk(chunk, announced)]

      [_ | _] = chunks ->
        Enum.map(chunks, &chunk(&1, nil))

      _ ->
        case chunk(input, announced) do
          nil -> for diff <- diffs, do: change(diff["oldText"] || "", diff["newText"], nil, nil)
          chunk -> [chunk]
        end
    end
  end

  defp chunk(%{} = input, announced) do
    old = field(input, "TargetContent", "target_content")
    new = field(input, "ReplacementContent", "replacement_content")
    from = line(field(input, "StartLine", "start_line")) || line(announced)

    if is_binary(old) and is_binary(new),
      do: change(old, new, from, line(field(input, "EndLine", "end_line")))
  end

  defp chunk(_input, _announced), do: nil

  defp change(old, new, from, to), do: %{old: old, new: new, from: from || 1, to: to}

  defp field(input, name, other), do: if(input[name] == nil, do: input[other], else: input[name])

  # The agent reads a line of 0 as none.
  defp line(line) when is_integer(line) and line > 0, do: line
  defp line(_line), do: nil

  defp usable?(%{old: old, new: new}) when is_binary(old) and is_binary(new),
    do: Enum.all?([old, new], &(String.valid?(&1) and not Protocol.cut?(&1)))

  defp usable?(_chunk), do: false

  # --- where it goes ----------------------------------------------------------------

  defp replace("", [%{old: "", new: new}]), do: {:ok, lf(new)}

  defp replace(text, chunks) do
    placed =
      Enum.map(chunks, fn chunk ->
        old = lf(chunk.old)
        {place(text, old, chunk), byte_size(old), lf(chunk.new)}
      end)

    if Enum.any?(placed, &match?({nil, _, _}, &1)),
      do: :error,
      else: placed |> Enum.sort() |> splice(text, 0, [])
  end

  defp splice([], text, from, done),
    do: {:ok, IO.iodata_to_binary([done, binary_part(text, from, byte_size(text) - from)])}

  defp splice([{at, size, new} | rest], text, from, done) when at >= from,
    do: splice(rest, text, at + size, [done, binary_part(text, from, at - from), new])

  defp splice(_overlapping, _text, _from, _done), do: :error

  # The byte `old` starts at: its only match that starts on a line of the chunk's range,
  # which is where the agent looks for it.
  defp place(_text, "", _chunk), do: nil

  defp place(text, old, %{from: from, to: to}) do
    with first when is_integer(first) <- line_start(text, from),
         last = (to && line_start(text, to + 1)) || byte_size(text),
         at when is_integer(at) and at < last <- match(text, old, first) do
      again = match(text, old, at + 1)
      if again == nil or again >= last, do: at
    else
      _ -> nil
    end
  end

  defp match(text, old, from) do
    case :binary.match(text, old, scope: {from, byte_size(text) - from}) do
      {at, _size} -> at
      :nomatch -> nil
    end
  end

  # The byte line `line` starts at, nil past the last one.
  defp line_start(text, line, from \\ 0)
  defp line_start(_text, line, from) when line <= 1, do: from

  defp line_start(text, line, from) do
    case match(text, "\n", from) do
      nil -> nil
      at -> line_start(text, line - 1, at + 1)
    end
  end

  # --- the diff ---------------------------------------------------------------------

  defp lf(text), do: String.replace(text, "\r\n", "\n")

  # Each line with its own end, which the last may not have.
  defp lines(text), do: Regex.scan(~r/[^\n]*\n|[^\n]+/, text) |> Enum.map(&hd/1)

  # The changed lines among the ones around them, each `{op, line, old_no, new_no}`. What
  # comes before the first change and after the last is not compared again.
  defp ops(before, edited) do
    {head, before, edited} = common(before, edited, [])
    {tail, before, edited} = common(Enum.reverse(before), Enum.reverse(edited), [])
    skipped = max(length(head) - @context, 0)

    middle = HalC2.Space.Merge.diff(Enum.reverse(before), Enum.reverse(edited))
    around = [eq: head |> Enum.take(@context) |> Enum.reverse()]

    {ops, _next} =
      for(
        {op, lines} <- around ++ middle ++ [eq: Enum.take(tail, @context)],
        line <- lines,
        do: {op, line}
      )
      |> Enum.map_reduce({skipped + 1, skipped + 1}, fn {op, line}, {old, new} ->
        next = {if(op == :ins, do: old, else: old + 1), if(op == :del, do: new, else: new + 1)}
        {{op, line, old, new}, next}
      end)

    ops
  end

  # The lines both start with, last first, and what follows them in each.
  defp common([line | before], [line | edited], head), do: common(before, edited, [line | head])
  defp common(before, edited, head), do: {head, before, edited}

  defp count(ops, op), do: Enum.count(ops, &(elem(&1, 0) == op))

  # The clients read a file's paths from its `---` and `+++` lines, quoted as git does.
  defp header(path, before) do
    {a, b} = {GitHub.quote_path("a/" <> path), GitHub.quote_path("b/" <> path)}
    old = if before == nil, do: "/dev/null", else: a
    "diff --git #{a} #{b}\n--- #{old}\n+++ #{b}\n"
  end

  # Changes with more than twice the context between them are hunks of their own.
  defp hunks(ops) do
    ops
    |> Enum.chunk_by(&(elem(&1, 0) == :eq))
    |> split([], [])
    |> Enum.map_join(&hunk/1)
  end

  defp split([], hunk, done), do: Enum.reverse([hunk | done])

  defp split([[{:eq, _, _, _} | _] = same | rest], hunk, done)
       when length(same) > 2 * @context and hunk != [] and rest != [] do
    next = Enum.take(same, -@context)
    split(rest, next, [hunk ++ Enum.take(same, @context) | done])
  end

  defp split([lines | rest], hunk, done), do: split(rest, hunk ++ lines, done)

  defp hunk([{_, _, old, new} | _] = ops) do
    olds = length(ops) - count(ops, :ins)
    news = length(ops) - count(ops, :del)

    # A side with no lines is named by the line before it.
    "@@ -#{if(olds == 0, do: old - 1, else: old)},#{olds} " <>
      "+#{if(news == 0, do: new - 1, else: new)},#{news} @@\n" <>
      Enum.map_join(ops, fn {op, line, _, _} -> sign(op) <> ended(line) end)
  end

  defp sign(:eq), do: " "
  defp sign(:del), do: "-"
  defp sign(:ins), do: "+"

  defp ended(line),
    do:
      if(String.ends_with?(line, "\n"),
        do: line,
        else: line <> "\n\\ No newline at end of file\n"
      )
end
