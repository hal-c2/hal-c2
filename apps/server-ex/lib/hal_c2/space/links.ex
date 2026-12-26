defmodule HalC2.Space.Links do
  @moduledoc """
  The links between a Space's pages (`space.page.links`, `space.links.dead`): a subpage
  block, and in a block's text a wikilink `[[Title]]` or `[[Title|label]]` or a Markdown
  page link `[label](#pageId)`, never inside code or behind a backslash. A wikilink finds
  the page of that title, ignoring case, a live one before one in the trash and the oldest
  of those that share it. A link is dead when its page is missing or in the trash, itself
  or under a trashed page. Only live pages' links count.

  They are read from the Space's state when asked, not stored: its pages are in memory,
  and reading them is right through every rename, trash, restore and delete without a
  second copy to keep up to date.
  """

  alias HalC2.{Space, StreamState}
  alias HalC2.Space.Pages

  @text_kinds ~w(paragraph heading bullet numbered checklist callout footnote details table raw generated)
  @wikilink ~r/\[\[([^\]\|\r\n]+)(?:\|([^\]\r\n]*))?\]\]/u
  @page_link ~r/(?<!!)\[([^\[\]\r\n]+)\]\(#([A-Za-z0-9._-]+)\)/u
  # A `#name` that is no page's id is an anchor, unless it has a page id's shape.
  @page_id ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
  @snippet 180

  @outgoing ~w(blockId kind raw label targetPageId targetTitle dead reason)
  @backlink ~w(sourcePageId sourceTitle blockId kind label snippet)
  @dead ~w(sourcePageId sourceTitle blockId kind raw label targetPageId targetTitle reason)

  @doc "The links out of page `page_id` (dead ones too) and those into it from other live pages."
  def page_links(space_id, page_id) do
    with {:ok, state} <- Space.state(space_id) do
      if Pages.get(state, page_id) do
        links = all(state)

        {:ok,
         %{
           "pageId" => page_id,
           "outgoing" =>
             for(l <- links, l["sourcePageId"] == page_id, do: Map.take(l, @outgoing)),
           "backlinks" =>
             for(
               l <- links,
               l["targetPageId"] == page_id and not l["dead"] and l["sourcePageId"] != page_id,
               do: Map.take(l, @backlink)
             )
         }}
      else
        {:error, :not_found, "There is no page #{page_id} in this Space."}
      end
    end
  end

  @doc "Every dead link on the Space's live pages."
  def dead_links(space_id) do
    with {:ok, state} <- Space.state(space_id),
         do: {:ok, for(l <- all(state), l["dead"], do: Map.take(l, @dead))}
  end

  @doc "Every link on the Space's live pages, resolved, by the source page's title."
  def all(state) do
    pages = StreamState.list(state, "page")
    live = Pages.live(state)
    live_ids = MapSet.new(live, & &1["id"])
    by_title = Map.merge(titled(pages), titled(live))

    known = %{
      by_id: Map.new(pages, &{&1["id"], &1}),
      by_title: by_title,
      live: live_ids
    }

    blocks = blocks_by_page(state)

    for page <- Enum.sort_by(live, &{fold(title(&1)), &1["id"]}),
        block <- Map.get(blocks, page["id"], []),
        link <- extract_from_block(block),
        resolved = resolve(link, known),
        resolved != nil do
      Map.merge(resolved, %{
        "sourcePageId" => page["id"],
        "sourceTitle" => title(page),
        "blockId" => block["id"],
        "snippet" => snippet(block["text"] || resolved["label"])
      })
    end
  end

  @doc "A Space's blocks by the page they are on, each page's in order."
  def blocks_by_page(state) do
    state
    |> StreamState.list("block")
    |> Enum.group_by(& &1["pageId"])
    |> Map.new(fn {page, blocks} -> {page, Enum.sort_by(blocks, &{&1["order"], &1["id"]})} end)
  end

  @doc "The links in one block, unresolved, in the order they appear."
  def extract_from_block(%{"kind" => "subpage_link", "linkedPageId" => id})
      when is_binary(id) and id != "",
      do: [%{kind: "subpage_link", raw: id, label: nil, page: id}]

  def extract_from_block(%{"kind" => kind, "text" => text})
      when kind in @text_kinds and is_binary(text),
      do: extract_inline(text)

  def extract_from_block(_block), do: []

  @doc """
  The wikilinks and Markdown page links in `text`, in the order they appear, leaving out
  those in a code fence or an inline code span and those whose bracket is escaped (`\\[`).
  """
  def extract_inline(text) do
    text = strip_code(text)

    wikilinks =
      for [{at, _} = whole, target | label] <- Regex.scan(@wikilink, text, return: :index),
          name = String.trim(part(text, target)),
          name != "" do
        label = label |> Enum.map(&String.trim(part(text, &1))) |> Enum.find(&(&1 != ""))
        {at, %{kind: "wikilink", raw: part(text, whole), label: label || name, title: name}}
      end

    page_links =
      for [{at, _} = whole, label, id] <- Regex.scan(@page_link, text, return: :index) do
        {at,
         %{
           kind: "page_link",
           raw: part(text, whole),
           label: String.trim(part(text, label)),
           page: part(text, id)
         }}
      end

    (wikilinks ++ page_links) |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
  end

  @doc "A page's title as links and search show it."
  def title(page) do
    case String.trim(page["title"] || "") do
      "" -> "Untitled"
      title -> title
    end
  end

  @doc "`text` on one line, cut to `max` characters."
  def snippet(text, max \\ @snippet) do
    compact = text |> String.replace(~r/\s+/u, " ") |> String.trim()
    if String.length(compact) <= max, do: compact, else: String.slice(compact, 0, max - 1) <> "…"
  end

  defp resolve(%{kind: "wikilink", title: name} = link, known),
    do: target(link, known.by_title[fold(name)], name, known)

  defp resolve(%{kind: "page_link", page: id} = link, known) do
    if Map.has_key?(known.by_id, id) or Regex.match?(@page_id, id),
      do: target(link, known.by_id[id], nil, known)
  end

  defp resolve(%{page: id} = link, known), do: target(link, known.by_id[id], nil, known)

  defp target(link, nil, name, _known) do
    %{
      "kind" => link.kind,
      "raw" => link.raw,
      "label" => link.label || link.page,
      "targetPageId" => link[:page],
      "targetTitle" => name,
      "dead" => true,
      "reason" => "missing"
    }
  end

  defp target(link, page, _name, known) do
    live? = MapSet.member?(known.live, page["id"])

    %{
      "kind" => link.kind,
      "raw" => link.raw,
      "label" => link.label || title(page),
      "targetPageId" => page["id"],
      "targetTitle" => title(page),
      "dead" => not live?,
      "reason" => if(live?, do: nil, else: "trashed")
    }
  end

  # The pages by folded title, the oldest of those that share one.
  defp titled(pages) do
    pages
    |> Enum.sort_by(&{&1["createdAt"] || "", &1["id"]}, :desc)
    |> Map.new(&{fold(title(&1)), &1})
  end

  defp fold(title), do: String.downcase(title)
  defp part(text, {at, length}), do: binary_part(text, at, length)

  # Blanks fenced code, inline code spans and escaped brackets, keeping every other byte
  # where it was. A span opens and closes on whole runs of backticks of one length, so a
  # longer run inside it is code too; a bracket after an odd run of backslashes is text.
  defp strip_code(text) do
    {lines, _fence} =
      text
      |> String.split("\n")
      |> Enum.map_reduce(nil, fn line, fence ->
        case {fence, Regex.run(~r/^\s{0,3}(`{3,}(?!.*`)|~{3,})/, line)} do
          {nil, [_, marker]} -> {blank(line), marker}
          {nil, nil} -> {line, nil}
          {fence, _} -> {blank(line), if(closes?(line, fence), do: nil, else: fence)}
        end
      end)

    lines
    |> Enum.join("\n")
    |> then(
      &Regex.replace(~r/(?<!`)(`+)(?!`).+?(?<!`)\1(?!`)/us, &1, fn code, _ -> blank(code) end)
    )
    |> then(fn text -> Regex.replace(~r/\\+\[/, text, &unescape/1) end)
  end

  defp unescape(run) do
    if rem(byte_size(run), 2) == 0,
      do: binary_part(run, 0, byte_size(run) - 2) <> "  ",
      else: run
  end

  defp closes?(line, fence) do
    marker = String.first(fence)
    Regex.match?(~r/^\s{0,3}#{Regex.escape(marker)}{#{String.length(fence)},}\s*$/, line)
  end

  defp blank(text), do: String.duplicate(" ", byte_size(text))
end
