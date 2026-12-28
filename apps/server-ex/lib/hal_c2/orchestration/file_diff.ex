defmodule HalC2.Orchestration.FileDiff do
  @moduledoc """
  The unified diff a `file_change` item keeps as its `diffStr`, made from what an agent
  reports of a change: a file's text before and after (`change/4`, `piece/3`), hunks already placed
  (`placed/3`) or a patch in text (`patch/2`). Each gives one part, `fields/1` the item's
  fields for all of a call's parts, and `ended/4` those of a call that ended.

  Clients split a diff of several files on its `diff --git` lines and read the paths from
  `---` and `+++`, so every part starts with those three, its paths quoted as git does: a
  path is the agent's, and a line end in one must not start a header of its own.

  Paths and texts come from an agent, so the texts compared are at most 1 MiB and the diff
  kept 256 KiB. A change past either has no diff, never a part of one.
  """

  alias HalC2.Orchestration.CommandTail
  alias HalC2.PullRequests.GitHub

  @max_text 1024 * 1024
  @max 256 * 1024
  @max_failure 4 * 1024
  @context 3
  @hunk ~r/\A@@ -(\d{1,9})(?:,(\d{1,9}))? \+(\d{1,9})(?:,(\d{1,9}))? @@/

  @typedoc "A part of a call's diff, with the lines it adds and removes."
  @type part :: {diff :: String.t(), added :: non_neg_integer, removed :: non_neg_integer}

  @doc """
  Whether a stored `diffStr` is a diff a client can show. Threads recorded before agents'
  changes were kept as patches hold the tool's own words there, and a Codex change is
  stored whole however long it is.
  """
  @spec diff?(term) :: boolean
  def diff?(text) do
    is_binary(text) and byte_size(text) <= @max and String.starts_with?(text, "diff --git ")
  end

  @doc """
  The change that turns the text `before` into `edited`; nil for `before` is a new file,
  for `edited` a deleted one. Empty when they are the same, nil when they are not texts or
  are longer than `max` bytes together.
  """
  @spec change(String.t(), String.t() | nil, String.t() | nil, pos_integer) :: part | nil
  def change(path, before, edited, max \\ @max_text) do
    texts = [before || "", edited || ""]

    if Enum.all?(texts, &(is_binary(&1) and String.valid?(&1))) and
         texts |> Enum.map(&byte_size/1) |> Enum.sum() <= max do
      [before_lines, edited_lines] = Enum.map(texts, &lines/1)
      ops = ops(before_lines, edited_lines)

      case {count(ops, :ins), count(ops, :del)} do
        {0, 0} ->
          {"", 0, 0}

        {added, removed} ->
          {header(path, path, before == nil, edited == nil) <> hunks(ops), added, removed}
      end
    end
  end

  @doc """
  `change/4` of texts that may be only the piece of the file an agent replaced, as agents
  send as often as the whole of it. The lines are numbered from the piece's own start, and
  pieces that both end within a line say nothing of how the file ends.
  """
  @spec piece(String.t(), String.t() | nil, String.t() | nil) :: part | nil
  def piece(path, before, edited) when before not in [nil, ""] and edited not in [nil, ""] do
    ended? = &(is_binary(&1) and not String.ends_with?(&1, "\n"))

    if ended?.(before) and ended?.(edited),
      do: change(path, before <> "\n", edited <> "\n"),
      else: change(path, before, edited)
  end

  def piece(path, before, edited), do: change(path, before, edited)

  @doc """
  A change given as `hunks`, each `%{"oldStart", "newStart", "lines"}` with every line
  after its sign. Nil unless all of them are.
  """
  @spec placed(String.t(), [term], boolean) :: part | nil
  def placed(path, hunks, new? \\ false) when is_list(hunks) do
    with true <- Enum.all?(hunks, &hunk?/1),
         text = Enum.map_join(hunks, &hunk_text/1),
         true <- byte_size(text) <= @max,
         {added, removed, [], _hunks} <- read(text) do
      if added + removed == 0,
        do: {"", 0, 0},
        else: {header(path, path, new?, false) <> text, added, removed}
    else
      _ -> nil
    end
  end

  @doc """
  `text` when it is a patch itself: git's, or only a file's hunks, which take `file`'s
  header (`:path`, its `:old` path when renamed, and whether it is `:new` or `:deleted`).
  Nil for any other text, and for a patch whose hunks do not hold the lines they say, or
  that has changed lines outside of them: a client would count and show those too.
  """
  @spec patch(term, map | nil) :: part | nil
  def patch(text, file) when is_binary(text) and byte_size(text) <= @max do
    text = ended_line(text)

    with true <- String.valid?(text),
         {added, removed, outside, hunks} <- read(text) do
      cond do
        diff?(text) ->
          {text, added, removed}

        file != nil and added + removed > 0 and names_only?(outside) ->
          old = file[:old] || file.path
          header = header(old, file.path, file[:new] == true, file[:deleted] == true)
          {header <> Enum.join(hunks), added, removed}

        true ->
          nil
      end
    else
      _ -> nil
    end
  end

  def patch(_text, _file), do: nil

  @doc """
  A `file_change` item's `diffStr`, `additions` and `deletions` for the parts of its call,
  nil when one of them is or nothing changed.
  """
  @spec fields([part | nil]) :: map | nil
  def fields(parts) do
    if parts != [] and Enum.all?(parts) do
      diff = Enum.map_join(parts, &elem(&1, 0))

      if diff != "" and byte_size(diff) <= @max,
        do: %{
          "diffStr" => diff,
          "additions" => parts |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
          "deletions" => parts |> Enum.map(&elem(&1, 2)) |> Enum.sum()
        }
    end
  end

  @doc """
  `item` with `fields` over it. A diff among them takes the item's counts with it, as they
  counted the one it replaces, and it may have none itself.
  """
  @spec put(map, map) :: map
  def put(item, %{"diffStr" => _} = fields),
    do: item |> Map.drop(~w(additions deletions)) |> Map.merge(fields)

  def put(item, fields), do: Map.merge(item, fields)

  @doc """
  What a `file_change` item keeps of a call that ended with `status`: `diff` (`fields/1`),
  and what the tool said, as its `output` or, for one that failed, as the `failure` clients
  are sent. Without a `diff`, a text that is itself a patch of the file at `path` is one.
  """
  @spec ended(String.t(), String.t() | nil, map | nil, String.t() | nil) :: map
  def ended(status, text, diff, path \\ nil)

  def ended(status, text, nil, path) when is_binary(path) and status != "failed" do
    case fields([patch(text, %{path: path})]) do
      nil -> said(status, text)
      diff -> diff
    end
  end

  def ended(status, text, diff, _path), do: Map.merge(diff || %{}, said(status, text))

  defp said(status, text) do
    cond do
      not is_binary(text) or String.trim(text) == "" -> %{}
      status == "failed" -> %{"failure" => clip(text)}
      true -> %{"output" => CommandTail.cut(text, CommandTail.kept())}
    end
  end

  defp clip(text) when byte_size(text) <= @max_failure, do: text

  defp clip(text) do
    cut = binary_part(text, 0, @max_failure)
    binary_part(cut, 0, @max_failure - CommandTail.unfinished_character(cut)) <> "…"
  end

  # --- text against text ----------------------------------------------------------------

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

    range(old, olds, new, news) <>
      Enum.map_join(ops, fn {op, line, _, _} -> sign(op) <> ended_file(line) end)
  end

  # A side with no lines is named by the line before it.
  defp range(old, olds, new, news) do
    "@@ -#{if(olds == 0, do: max(old - 1, 0), else: old)},#{olds} " <>
      "+#{if(news == 0, do: max(new - 1, 0), else: new)},#{news} @@\n"
  end

  defp sign(:eq), do: " "
  defp sign(:del), do: "-"
  defp sign(:ins), do: "+"

  defp ended_file(line) do
    if String.ends_with?(line, "\n"),
      do: line,
      else: line <> "\n\\ No newline at end of file\n"
  end

  # --- hunks and patches ------------------------------------------------------------------

  defp hunk?(%{"oldStart" => old, "newStart" => new, "lines" => [_ | _] = lines})
       when is_integer(old) and is_integer(new) and old >= 0 and new >= 0,
       do: Enum.all?(lines, &signed?/1)

  defp hunk?(_hunk), do: false

  defp signed?(<<sign, _::binary>> = line) when sign in ~c" +-\\",
    do: String.valid?(line) and not String.contains?(line, "\n")

  defp signed?(_line), do: false

  # Counted from the lines, whatever the agent counted. Its starts are a patch's own.
  defp hunk_text(%{"oldStart" => old, "newStart" => new, "lines" => lines}) do
    signs = Enum.frequencies_by(lines, &binary_part(&1, 0, 1))
    same = signs[" "] || 0

    "@@ -#{old},#{same + (signs["-"] || 0)} +#{new},#{same + (signs["+"] || 0)} @@\n" <>
      Enum.map_join(lines, &(&1 <> "\n"))
  end

  # How many lines a patch adds and removes, its lines outside of hunks and those in them;
  # nil when a hunk does not hold the lines its header says, or a changed line is in none.
  defp read(text) do
    text
    |> lines()
    |> Enum.reduce_while({0, 0, :file, [], []}, fn line, {added, removed, left, out, hunks} ->
      case step(line, left) do
        :error -> {:halt, nil}
        {:outside, left} -> {:cont, {added, removed, left, [line | out], hunks}}
        {:hunk, left} -> {:cont, {added, removed, left, out, [line | hunks]}}
        {:add, left} -> {:cont, {added + 1, removed, left, out, [line | hunks]}}
        {:del, left} -> {:cont, {added, removed + 1, left, out, [line | hunks]}}
      end
    end)
    |> case do
      {added, removed, left, out, hunks} when left in [:file, :named, {0, 0}] ->
        {added, removed, Enum.reverse(out), Enum.reverse(hunks)}

      _ ->
        nil
    end
  end

  # `left`: the lines the hunk still has of the old file and of the new one. Before a
  # file's first hunk it is `:file`, `:old` once `---` named the old file, which `+++` must
  # follow, and `:named` after that.
  defp step("+++ " <> _, :old), do: {:outside, :named}
  defp step(_line, :old), do: :error
  defp step("--- " <> _, :file), do: {:outside, :old}
  defp step("\\" <> _, {_, _} = left), do: {:hunk, left}

  defp step(<<sign, _::binary>>, left) when sign in ~c"+-" and left in [:file, :named, {0, 0}],
    do: :error

  defp step("diff --git " <> _, left) when left in [:file, :named, {0, 0}],
    do: {:outside, :file}

  defp step(line, left) when left in [:file, :named, {0, 0}] do
    case Regex.run(@hunk, line) do
      [_ | numbers] ->
        [_old, olds, _new, news] = numbers ++ List.duplicate("", 4 - length(numbers))
        {:hunk, {size(olds), size(news)}}

      nil ->
        {:outside, left}
    end
  end

  defp step("+" <> _, {olds, news}) when news > 0, do: {:add, {olds, news - 1}}
  defp step("-" <> _, {olds, news}) when olds > 0, do: {:del, {olds - 1, news}}

  # A blank line of context may have lost its space on the way.
  defp step(<<sign, _::binary>>, {olds, news}) when sign in ~c" \r\n" and olds > 0 and news > 0,
    do: {:hunk, {olds - 1, news - 1}}

  defp step(_line, _left), do: :error

  defp size(""), do: 1
  defp size(digits), do: String.to_integer(digits)

  # One file's own names before its hunks, as `diff -u` and svn write them.
  defp names_only?(outside) do
    blank? = &(String.trim(&1) == "")

    case outside |> Enum.reject(blank?) |> Enum.reject(&(&1 =~ ~r/\A(?:Index: |={3,}\s*\z)/)) do
      [] -> true
      ["--- " <> _, "+++ " <> _] -> true
      _ -> false
    end
  end

  defp ended_line(""), do: ""
  defp ended_line(text), do: if(String.ends_with?(text, "\n"), do: text, else: text <> "\n")

  defp header(old, new, new?, deleted?) do
    {a, b} = {GitHub.quote_path("a/" <> old), GitHub.quote_path("b/" <> new)}

    "diff --git #{a} #{b}\n--- #{if new?, do: "/dev/null", else: a}\n" <>
      "+++ #{if deleted?, do: "/dev/null", else: b}\n"
  end
end
