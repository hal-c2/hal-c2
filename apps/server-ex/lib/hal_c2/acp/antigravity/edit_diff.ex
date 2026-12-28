defmodule HalC2.Acp.Antigravity.EditDiff do
  @moduledoc """
  The diff of an edit Antigravity makes itself. It reports the text it replaces and the
  text it puts there, without saying where, so the edit is placed in the file as it stands
  before the edit runs. Ported from upstream T3 Code's `AntigravityEditLocation.ts`
  (pingdotgg/t3code#28629), which places whole lines only.
  """

  alias HalC2.Acp.Antigravity.{ClientFiles, Protocol}
  alias HalC2.Orchestration.FileDiff

  @max_text 256 * 1024
  @max_diff 64_000
  # Room for any file `ClientFiles.before_edit/2` reads, before and after.
  @max_file 3 * 1024 * 1024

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
         change = FileDiff.change(path, before && text, edited, @max_file),
         %{"diffStr" => diff} = fields <- FileDiff.fields([change]),
         true <- String.length(diff) <= @max_diff do
      fields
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

  defp lf(text), do: String.replace(text, "\r\n", "\n")
end
