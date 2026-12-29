defmodule HalC2.Space.Slides do
  @moduledoc """
  A slide deck as the Markdown file it is (`features/space/project-files.feature`), pure:
  what `read/2` takes from a text, `write/2` writes back.

  The slides are the parts of the file between its `---` lines. A line of dashes in a code
  block, a comment or a collapsed section, one that underlines a heading, and front matter
  at the top break nothing: the file is read as a page's is (`HalC2.Space.Markdown`). A
  slide's title is the heading its part starts with, its image a last line of its own as
  `![alt](space-image:<id>)`, and its body the rest, as written.

  What a slide does not say but the file does (the lines between two slides, how a heading
  is written) is the slide's `form`, kept only where it is not the usual, so slides nobody
  edited are written byte for byte. A text's line ends and the newlines after it are its
  caller's to keep (`HalC2.Space.Files`).
  """

  alias HalC2.Space.Markdown

  # How a new slide is written.
  @usual %{
    "gap" => "\n\n---\n\n",
    "open" => "# ",
    "close" => "",
    "between" => "\n\n",
    "alt" => ""
  }

  @doc """
  The deck `text` holds: what is above and below its slides (`head`, `foot`), and each
  slide's `title`, `body`, `imageId` and `form` where it has them. `image?` says whether an
  id is an image of the Space; an address of another stays in the body.
  """
  def read(text, image?) do
    {lines, front, breaks} = outline(text)

    parts =
      for {from, to} <- Enum.zip([front - 1 | breaks], breaks ++ [length(lines)]),
          do: lines |> Enum.slice(from + 1, to - from - 1) |> framed()

    head = lines |> Enum.take(front) |> ended()

    case parts do
      [{_, [], _}] ->
        {%{"head" => if(head == "", do: "", else: head <> "\n"), "foot" => ""}, []}

      [{lead, _, _} | _] ->
        {_, _, last} = List.last(parts)
        gaps = [nil | gaps(lines, breaks, parts)]

        slides =
          for {{_, content, _}, gap} <- Enum.zip(parts, gaps), do: slide(content, gap, image?)

        foot = Enum.map_join(last, &("\n" <> &1))
        blank? = String.trim(foot, "\n") == ""
        {%{"head" => head <> ended(lead), "foot" => if(blank?, do: "", else: foot)}, slides}
    end
  end

  @doc "The text of `slides` under what `read/2` said is around them."
  def write(around, []), do: around["head"] || ""

  def write(around, [first | rest]) do
    IO.iodata_to_binary([
      around["head"] || "",
      content(first),
      Enum.map(rest, &[form(&1, "gap"), content(&1)]),
      around["foot"] || ""
    ])
  end

  @doc "What a slide says and how it is written: what a deck and its file are compared on."
  def key(slide),
    do: {slide["title"] || "", slide["body"] || "", slide["imageId"], slide["form"] || %{}}

  @doc "What a deck of `slides` is called: its first heading, nil when it has none."
  def title(slides), do: Enum.find_value(slides, &heading/1)

  @doc "The first heading of a slide: its title, or one in its body."
  def heading(slide) do
    if blank?(slide["title"]) do
      {_lines, parts} = Markdown.parts(slide["body"] || "")

      Enum.find_value(parts, fn {_, what, lines} ->
        with {title, _open, _close} <- headed(what, lines), do: title
      end)
    else
      String.trim(line(slide["title"]))
    end
  end

  @doc """
  The slide's form with a blank line above its `---`, which a slide it now comes after
  needs: right under text, a line of dashes makes that text a heading.
  """
  def apart(slide) do
    gap = form(slide, "gap")

    if Regex.match?(~r/\A\n[ \t]*\n/, gap),
      do: slide["form"],
      else: shaped(Map.put(slide["form"] || %{}, "gap", "\n\n" <> String.trim_leading(gap, "\n")))
  end

  @doc "Whether `slide`, second after the empty `first`, has text right under a `---` on top."
  def opens?(first, slide),
    do:
      content(first) == "" and
        Regex.match?(~r/\A---[ \t]*\n(?![ \t]*(\n|\z))/, form(slide, "gap"))

  # --- reading ------------------------------------------------------------------------

  # The lines of `text`, how many are front matter, and the indexes of those that break it.
  # As with YAML elsewhere, a blank line under a `---` on top makes it no front matter.
  defp outline(text) do
    {lines, parts} = Markdown.parts(text)

    case {lines, parts} do
      {[top, under | _], [{[], :raw, [top, _ | _]} | _]} ->
        cond do
          not break?(top) -> {lines, 0, breaks(parts, 0)}
          String.trim(under) == "" -> {lines, 0, [0 | breaks(below(lines), 1)]}
          true -> {lines, length(hd(parts) |> elem(2)), breaks(parts, 0)}
        end

      _ ->
        {lines, 0, breaks(parts, 0)}
    end
  end

  defp below([_top | lines]), do: lines |> Enum.join("\n") |> Markdown.parts() |> elem(1)

  defp breaks(parts, at) do
    {found, _, _} =
      Enum.reduce(parts, {[], at, 0}, fn {blank, what, lines}, {found, at, depth} ->
        at = at + length(blank)

        # An unclosed `---` on the first line is a part of its own, not a rule.
        found =
          if depth == 0 and what in [:rule, :raw] and match?([_], lines) and break?(hd(lines)),
            do: [at | found],
            else: found

        depth = depth + (%{details: 1, details_end: -1}[what] || 0)
        {found, at + length(lines), depth}
      end)

    Enum.reverse(found)
  end

  defp break?(line), do: Regex.match?(~r/^ {0,3}-{3,}\s*$/, line)

  # The blank lines above a part's content, the content, and the blank lines below it.
  # Those of a part that is blank are all above.
  defp framed(lines) do
    {lead, rest} = Enum.split_while(lines, &blank?/1)
    {last, content} = rest |> Enum.reverse() |> Enum.split_while(&blank?/1)
    {lead, Enum.reverse(content), Enum.reverse(last)}
  end

  # What is written between one slide's content and the next one's, for each break.
  defp gaps(lines, breaks, parts) do
    [breaks, parts, tl(parts)]
    |> Enum.zip_with(fn [at, {_, above, below}, {lead, content, _}] ->
      up = if above == [], do: "", else: Enum.map_join(below, &("\n" <> &1)) <> "\n"
      # The blank lines after the last break end the text, not a gap.
      lead = if content == [] and at == List.last(breaks), do: [], else: lead
      up <> Enum.at(lines, at) <> "\n" <> ended(lead)
    end)
  end

  defp ended(lines), do: Enum.map_join(lines, &(&1 <> "\n"))

  defp slide(lines, gap, image?) do
    {_, parts} = lines |> Enum.join("\n") |> Markdown.parts()

    {title, titled, rest} =
      with [{_, what, taken} | _] <- parts, {title, open, close} <- headed(what, taken) do
        rest = Enum.drop(lines, length(taken))
        {between, rest} = Enum.split_while(rest, &blank?/1)
        form = %{"open" => open, "close" => close}

        {title, if(rest == [], do: form, else: Map.put(form, "between", "\n" <> ended(between))),
         rest}
      else
        _ -> {"", %{}, lines}
      end

    {body, image, form} = pictured(rest, List.last(parts), titled, image?)
    form = if gap, do: Map.put(form, "gap", gap), else: form

    %{"title" => title, "body" => Enum.join(body, "\n")}
    |> put("imageId", image)
    |> put("form", shaped(form))
  end

  # The slide's image is its last line, one blank line under the rest.
  defp pictured(lines, {_, :paragraph, [last]}, form, image?) do
    with [_, alt, id] <- Regex.run(~r/^!\[([^\[\]]*)\]\(space-image:([^\s()]+)\)$/, last),
         true <- image?.(id),
         {:ok, body} <- above(Enum.drop(lines, -1), form) do
      form = if body == [], do: Map.delete(form, "between"), else: form
      {body, id, Map.put(form, "alt", alt)}
    else
      _ -> {lines, nil, form}
    end
  end

  defp pictured(lines, _last, form, _image?), do: {lines, nil, form}

  defp above([], %{"between" => between}), do: if(between == "\n\n", do: {:ok, []}, else: nil)
  defp above([], _untitled), do: {:ok, []}

  defp above(lines, _form) do
    case Enum.split(lines, -1) do
      {[_ | _] = body, [""]} -> if blank?(List.last(body)), do: nil, else: {:ok, body}
      _ -> nil
    end
  end

  # A heading's title and what is written on either side of it, unless it has no words.
  defp headed(:heading, [line]) do
    [_, open, title, close] =
      Regex.run(~r/^( {0,3}\#{1,6}[ \t]*)(.*?)((?:[ \t]+\#+)?[ \t]*)$/us, line)

    named(title, open, close)
  end

  defp headed(:raw, [line, under]) do
    if Regex.match?(~r/^ {0,3}(=+|-+)\s*$/, under) and
         match?({_, [{_, :paragraph, _}]}, Markdown.parts(line)),
       do: named(line, "", "\n" <> under)
  end

  defp headed(_what, _lines), do: nil

  defp named(title, open, close), do: if(not blank?(title), do: {title, open, close})

  # --- writing ------------------------------------------------------------------------

  defp content(slide) do
    title =
      if not blank?(slide["title"]), do: heading_line(slide, line(slide["title"]))

    body = String.replace(slide["body"] || "", "\r\n", "\n")
    text = [title, if(not blank?(body), do: body)] |> Enum.reject(&is_nil/1)

    [Enum.join(text, form(slide, "between"))]
    |> Enum.reject(&(&1 == ""))
    |> Kernel.++(picture(slide))
    |> Enum.join("\n\n")
  end

  # A title that ends in hashes of its own ("C #") needs others after them, or a reader
  # takes them for the heading's end.
  defp heading_line(slide, title) do
    {open, close} = {form(slide, "open"), form(slide, "close")}

    if open != "" and Regex.match?(~r/(^|[ \t])\#+[ \t]*$/, title) and not (close =~ "#"),
      do: open <> title <> " #" <> close,
      else: open <> title <> close
  end

  defp picture(%{"imageId" => id} = slide) when is_binary(id),
    do: ["![" <> form(slide, "alt") <> "](space-image:" <> id <> ")"]

  defp picture(_slide), do: []

  # A title is one line of the file.
  defp line(title), do: String.replace(title, ~r/\s*[\r\n]+\s*/u, " ")

  defp form(slide, key), do: slide["form"][key] || @usual[key]

  # Only what is not the usual, nil when everything is.
  defp shaped(form) do
    form = Map.reject(form, fn {key, text} -> @usual[key] == text end)
    if form != %{}, do: form
  end

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp blank?(text), do: String.trim(text || "") == ""
end
