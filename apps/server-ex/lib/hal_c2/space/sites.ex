defmodule HalC2.Space.Sites do
  @moduledoc """
  A page or a slide deck published as a site (`features/space/sites.feature`): one `site`
  entity per published page and one `deckSite` per published deck in the Space's stream,
  its id the secret token of the link. It keeps a snapshot taken at publish time, which
  `html/1` renders and the MC serves (`HalC2.Web.Router`) to anyone holding the link. The
  token names this one entity and is no credential anywhere else on the MC.

  The pictures it shows are its own copies (`HalC2.Space.ImageFile.keep/2`), listed in its
  `pictures` and removed with it: what happens to an image later is nothing to the site.

  Commands return `{changes, reply}`, as `HalC2.Space.Pages` commands do. What they are
  about is `{:page, id}` or `{:deck, id}`.
  """

  require Logger

  alias HalC2.Orchestration.Entities
  alias HalC2.{Patch, Store, Streams, StreamState, WorkspaceLease}
  alias HalC2.Space
  alias HalC2.Space.{Blocks, Decks, Files, ImageFile, Images, Markdown, Pages}

  @lists ~w(bullet numbered checklist)

  # A picture no site names is left for this long (seconds): one an MC on a release from
  # before `publishing/1` copied may be named yet, across an upgrade in place.
  @leftover_after 3600

  # The entity of each kind of site, and its field naming what is published.
  @kinds [page: {"site", "pageId"}, deck: {"deckSite", "deckId"}]

  @doc "The site of the page `page_id`, if it is published."
  def of_page(state, page_id), do: of(state, {:page, page_id})

  @doc "The site of a page or deck, if it is published."
  def of(state, {what, id}) do
    {kind, key} = @kinds[what]
    state |> StreamState.list(kind) |> Enum.find(&(&1[key] == id))
  end

  @doc "The site with this token, asked of `get` by entity kind and id."
  def by_token(get, token),
    do: Enum.find_value(@kinds, fn {_, {kind, _}} -> get.(kind, token) end)

  @doc "The live page or deck to publish, or why it cannot be."
  def fetch(state, {:page, id}), do: Pages.fetch_live(state, id)
  def fetch(state, {:deck, id}), do: Decks.fetch_live(state, id)

  @doc """
  What publishing would show of the page or deck in `state`, with a copy of each picture in
  it: `{:ok, taken}` for `publish/5`, or a refusal. A picture the site already has a copy
  of, from the same place and with the same content, keeps that copy and so its address.
  It reads and writes files, so it is not for the Space's stream; `drop/1` removes what it
  copied if that is not published after all. A picture that is not there, or is no image,
  is left as its caption.
  """
  def take(state, subject) do
    with {:ok, shown} <- fetch(state, subject) do
      snapshot = snapshot(state, subject, shown)
      earlier = Map.new(pictures(of(state, subject)), &{source(&1), &1["id"]})

      pictures =
        for from <- snapshot |> parts() |> Enum.map(&source/1) |> Enum.uniq(),
            {:ok, file} <- [picture_file(shown, from)],
            {:ok, id, info} <- [ImageFile.keep(file, earlier[from])] do
          Map.merge(from, %{
            "id" => id,
            "mimeType" => info.mime_type,
            "width" => info.width,
            "height" => info.height
          })
        end

      site = put_if(%{"snapshot" => snapshot}, "pictures", pictures != [] && pictures)
      {:ok, %{site: site, copied: ids(pictures) -- Map.values(earlier)}}
    end
  end

  @doc "Removes the copies `take/2` made, and none the site had already."
  def drop(taken), do: remove_pictures(taken.copied)

  @doc """
  Runs `fun`, which takes and publishes, with no other publish and no `remove_leftovers/0`
  in between: the copies `take/2` makes are named by no site until `publish/5` is in.
  """
  def publishing(fun), do: WorkspaceLease.with_lease(:site_pictures, fun)

  @doc """
  Removes the pictures an MC that stopped between `take/2` and `publish/5` left on disk:
  ours by their names, and in no site of any Space in the store. Run as the MC starts.
  With a Space whose log lost rows, or that can't be read, which are named is not known,
  so all stay.
  """
  def remove_leftovers do
    publishing(fn ->
      with [_ | _] = ids <- ImageFile.kept_ids(@leftover_after),
           {:ok, named} <- named() do
        remove_pictures(Enum.reject(ids, &MapSet.member?(named, &1)))
      end
    end)

    :ok
  end

  defp named do
    states = for {id, _seq} <- Store.stream_ends(Store.path(), "space"), do: Streams.state(id)

    if Enum.all?(states, &(&1.damaged == [])) do
      {:ok,
       for state <- states,
           {_what, {kind, _key}} <- @kinds,
           site <- StreamState.list(state, kind),
           id <- ids(pictures(site)),
           into: MapSet.new() do
         id
       end}
    end
  catch
    kind, reason ->
      Logger.warning(
        "pictures no site may name are kept, as a Space could not be read: " <>
          Exception.format_banner(kind, reason)
      )
  end

  @doc "Removes the files of these pictures of sites."
  def remove_pictures(ids), do: Enum.each(ids, &ImageFile.drop/1)

  @doc "The file and type of a site's picture `id`, if the site shows it."
  def picture(site, id) do
    with %{"mimeType" => mime} <- Enum.find(pictures(site), &(&1["id"] == id)),
         file = ImageFile.kept(id),
         true <- File.regular?(file) do
      {:ok, file, mime}
    else
      _ -> :error
    end
  end

  defp pictures(site), do: site["pictures"] || []
  defp ids(pictures), do: Enum.map(pictures, & &1["id"])
  defp parts(%{"slides" => slides}), do: slides
  defp parts(%{"blocks" => blocks}), do: blocks

  # Where a block or slide has its picture from, as its site's `pictures` say too.
  defp source(part), do: Map.take(part, ~w(imageId url))

  defp picture_file(_shown, %{"imageId" => id}),
    do: with(file when is_binary(file) <- ImageFile.existing(id), do: {:ok, file})

  defp picture_file(page, %{"url" => url}), do: Files.beside(page["spaceId"], page["id"], url)
  defp picture_file(_shown, _none), do: :none

  @doc """
  Publishes a live page or deck as `taken` (`take/2`) at `reached` (`HalC2.Web.address/1`),
  or brings its site up to date: the link stays, whichever address it was asked from this
  time. It only moves when it is a link only this machine can open, or with `move: true`, as
  the user asked for that address. `at:` says when, for tests.

  With nothing changed there is nothing to write, and the site keeps its date. The reply is
  `:stale` when the site no longer has a copy `taken` counts on, as it was published or
  taken down in between: drop it and take again.
  """
  def publish(state, {what, id} = subject, reached, taken, opts \\ []) do
    site = of(state, subject)
    missing = (ids(pictures(taken.site)) -- taken.copied) -- ids(pictures(site))

    case fetch(state, subject) do
      {:ok, _shown} when missing != [] ->
        {[], :stale}

      {:ok, shown} ->
        {kind, key} = @kinds[what]
        token = if site, do: site["id"], else: token()

        where =
          if site && !site["localOnly"] && !opts[:move],
            do: %{"url" => site["url"], "localOnly" => false},
            else: %{
              "url" => "#{reached["address"]}/sites/#{shown["spaceId"]}/#{token}",
              "localOnly" => reached["localOnly"]
            }

        next =
          where
          |> Map.merge(taken.site)
          |> Map.merge(%{
            "id" => token,
            "spaceId" => shown["spaceId"],
            key => id,
            "publishedAt" => opts[:at] || Entities.now(),
            # An edit can come between what was taken and this.
            "behind" => snapshot(state, subject, shown) != taken.site["snapshot"]
          })

        if site && %{next | "publishedAt" => site["publishedAt"]} == site,
          do: {[], {:ok, site}},
          else: {[{kind, token, Patch.diff(site, next)}], {:ok, next}}

      refused ->
        {[], refused}
    end
  end

  @doc """
  Takes the site of a page or deck down, if it has one. Its token is never used again:
  publishing later makes a new one.
  """
  def unpublish(state, {what, id} = subject) do
    {kind, _} = @kinds[what]
    there = if what == :page, do: Pages.get(state, id), else: Decks.get(state, id)

    cond do
      site = of(state, subject) -> {[{kind, site["id"], Patch.delete()}], {:ok, id}}
      there -> {[], {:ok, id}}
      true -> {[], {:error, :not_found, "There is no #{what} #{id} in this Space."}}
    end
  end

  @doc "Whether `changes` to a stream in `state` could concern a site."
  def affected?(state, changes) do
    Enum.any?(@kinds, fn {_, {kind, _}} -> StreamState.get(state, kind) != %{} end) and
      Enum.any?(changes, fn {kind, _, _} -> kind in ~w(page block deck slide image) end)
  end

  @doc """
  What `changes` taking `before` to `state` mean for sites: the site of a page or deck gone
  or in the trash comes down for good, and the others are behind exactly when publishing now
  would change what they show. A project's picture changed under the same address is not
  noticed, as that would read files at every edit.
  """
  def follow(before, state, changes) do
    concerned = concerned(before, state, changes)

    for {what, {kind, key}} <- @kinds,
        site <- StreamState.list(state, kind),
        kind in concerned or site[key] in concerned,
        change = followed(state, kind, {what, site[key]}, site),
        do: change
  end

  # The pages and decks `changes` reach, or a whole kind of site. A block only shows on its
  # own page, and blocks are what is edited most. A page can reach any page's site: trashing
  # a parent takes its children's sites down, and a link shows the title of the page it
  # links to. An image can be on any of them.
  defp concerned(before, state, changes) do
    changes
    |> Enum.flat_map(fn
      {"page", _, _} -> ["site"]
      {"image", _, _} -> ["site", "deckSite"]
      {"deck", id, _} -> [id]
      {"block", id, _} -> for s <- [before, state], do: StreamState.get(s, "block")[id]["pageId"]
      {"slide", id, _} -> for s <- [before, state], do: StreamState.get(s, "slide")[id]["deckId"]
      _ -> []
    end)
    |> MapSet.new()
  end

  defp followed(state, kind, subject, site) do
    case fetch(state, subject) do
      {:ok, shown} ->
        behind = snapshot(state, subject, shown) != site["snapshot"]

        if behind != site["behind"],
          do: {kind, site["id"], Patch.diff(site, %{site | "behind" => behind})}

      _gone ->
        {kind, site["id"], Patch.delete()}
    end
  end

  @doc "Whether `changes` publish a site, change one or take one down."
  def published?(changes),
    do: Enum.any?(changes, &(elem(&1, 0) in for({_, {kind, _}} <- @kinds, do: kind)))

  @doc "The pictures no site shows any more once `changes` take `before` to `state`."
  def dropped(before, state, changes) do
    for {_, {kind, _}} <- @kinds,
        {^kind, id, _} <- changes,
        picture <-
          pictures(StreamState.get(before, kind)[id]) --
            pictures(StreamState.get(state, kind)[id]),
        do: picture["id"]
  end

  # What a site shows of the page: never its comments or authors, and of a link to
  # another page only that page's title, unless it is out of reach in the trash. A list
  # item shows how deep it is, and a numbered one its number. An image is its caption and
  # where its picture is from. One by an address outside the project is its caption alone:
  # nothing is fetched.
  defp snapshot(state, {:page, id}, page) do
    blocks = state |> Blocks.of_page(id) |> Enum.flat_map(&ordinary(state, &1))

    blocks =
      blocks
      |> Enum.zip(Markdown.list_items(blocks))
      |> Enum.flat_map(fn {block, item} ->
        for shown <- published(state, block, item),
            do: Map.merge(shown, pictured(state, page, block))
      end)

    %{"title" => page["title"], "blocks" => blocks}
  end

  defp snapshot(state, {:deck, id}, deck) do
    slides =
      for slide <- Decks.slides(state, id),
          do: slide |> Map.take(~w(title body)) |> Map.merge(pictured(state, deck, slide))

    %{"title" => deck["title"], "slides" => slides}
  end

  defp pictured(state, _shown, %{"imageId" => id}) when is_binary(id),
    do: if(match?({:ok, _}, Images.fetch_live(state, id)), do: %{"imageId" => id}, else: %{})

  defp pictured(_state, page, %{"url" => url}) when is_binary(url),
    do: if(Files.beside?(page, url), do: %{"url" => url}, else: %{})

  defp pictured(_state, _shown, _part), do: %{}

  # A run's Markdown reads as the blocks removing the update would make of it.
  defp ordinary(state, %{"kind" => "generated"} = block), do: Space.written(state, block["text"])
  defp ordinary(_state, block), do: [block]

  defp published(_state, block, %{depth: depth, number: number}) do
    %{"kind" => block["kind"], "text" => block["text"] || ""}
    |> then(
      &if(block["kind"] == "checklist",
        do: Map.put(&1, "checked", block["checked"] == true),
        else: &1
      )
    )
    |> put_if("depth", depth > 0 && depth)
    |> put_if("number", number)
    |> List.wrap()
  end

  defp published(state, block, nil), do: published(state, block)

  defp put_if(map, _key, value) when value in [nil, false], do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  defp published(state, %{"kind" => "subpage_link"} = block) do
    linked = Pages.get(state, block["linkedPageId"])

    if linked && Pages.live?(state, linked),
      do: [%{"kind" => "subpage_link", "text" => linked["title"]}],
      else: []
  end

  # A table is its cells and how its columns align, not how its Markdown is padded.
  defp published(_state, %{"kind" => "table", "table" => table} = block),
    do: [
      %{"kind" => "table", "text" => block["text"], "table" => Map.take(table, ~w(align rows))}
    ]

  defp published(_state, %{"kind" => "code"} = block),
    do: [
      %{"kind" => "code", "text" => block["text"] || ""}
      |> then(&if(block["language"], do: Map.put(&1, "language", block["language"]), else: &1))
    ]

  defp published(_state, %{"kind" => "callout"} = block),
    do: [%{"kind" => "callout", "text" => block["text"] || ""} |> put_if("alert", block["alert"])]

  defp published(_state, %{"kind" => "footnote"} = block),
    do: [%{"kind" => "footnote", "text" => block["text"] || "", "label" => block["label"]}]

  defp published(_state, block), do: [%{"kind" => block["kind"], "text" => block["text"] || ""}]

  # 192 bits from the system's strong random source, URL-safe.
  defp token, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  # --- the document -------------------------------------------------------------------

  @style """
  :root{color-scheme:light dark}
  body{font:16px/1.6 system-ui,sans-serif;max-width:42em;margin:3em auto;padding:0 1em}
  h1{font-size:1.8em;line-height:1.2}h2{font-size:1.3em;line-height:1.3;margin-top:1.6em}
  p,li,aside{white-space:pre-wrap;overflow-wrap:anywhere}
  ul{list-style:none;padding:0}
  .d1{margin-left:1.5em}.d2{margin-left:3em}.d3{margin-left:4.5em}
  .d4{margin-left:6em}.d5{margin-left:7.5em}.d6{margin-left:9em}
  aside{border-left:3px solid;padding:.5em 1em;margin:1em 0}
  pre{overflow-x:auto;padding:.75em 1em;border:1px solid;border-radius:4px}
  table{border-collapse:collapse;display:block;overflow-x:auto;margin:1em 0}
  th,td{border:1px solid;padding:.25em .6em;overflow-wrap:anywhere}
  .l{text-align:left}.c{text-align:center}.r{text-align:right}
  figure{margin:1em 0}img{max-width:100%;height:auto}figcaption{font-size:.9em;opacity:.8}
  footer{margin-top:3em;font-size:.85em;opacity:.7}
  .deck{scroll-snap-type:y proximity}
  .deck body{max-width:52em;margin:0 auto}
  section{min-height:100vh;box-sizing:border-box;padding:2em 0;scroll-snap-align:start;
  display:flex;flex-direction:column;justify-content:center;font-size:1.3em}
  section img{max-height:60vh;max-width:100%;width:auto}
  nav{display:flex;justify-content:space-between;margin-top:2em;font-size:.8em}
  """

  # Only that style: nothing else loads, no script runs, no form posts, and no page frames it.
  @policy [
            "default-src 'none'",
            "style-src 'sha256-#{Base.encode64(:crypto.hash(:sha256, @style))}'",
            "base-uri 'none'",
            "form-action 'none'",
            "frame-ancestors 'none'",
            "sandbox"
          ]
          |> Enum.join("; ")

  @doc """
  The Content-Security-Policy of the document `html/1` writes. One with pictures may also
  load images from the MC, which gives a site's link that site's own and no others.
  """
  def policy(site), do: if(pictures(site) == [], do: @policy, else: @policy <> "; img-src 'self'")

  @doc """
  The site as a readable HTML document. All text of the page or deck is escaped. A deck's
  slides fill the window one after the other, with links to step between them, as no
  script runs.
  """
  def html(site) do
    %{"title" => title} = snapshot = site["snapshot"]

    [
      "<!doctype html><html",
      if(snapshot["slides"], do: " class=\"deck\"", else: ""),
      "><head><meta charset=\"utf-8\">",
      "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">",
      "<title>",
      esc(title),
      "</title><style>",
      @style,
      "</style></head><body><main>",
      main(snapshot, site),
      "</main><footer>Published ",
      esc(String.slice(site["publishedAt"], 0, 10)),
      "</footer></body></html>\n"
    ]
  end

  defp main(%{"slides" => [_ | _] = slides}, site) do
    count = length(slides)
    for {slide, n} <- Enum.with_index(slides, 1), do: slide(slide, n, count, site)
  end

  defp main(%{"title" => title, "slides" => []}, _site),
    do: ["<section><h1>", esc(title), "</h1></section>"]

  defp main(%{"title" => title} = snapshot, site) do
    parts =
      (snapshot["blocks"] || [])
      |> closed()
      |> Enum.map(&placed(&1, site))
      |> Enum.chunk_by(&(&1["kind"] in @lists))
      |> Enum.map(&section/1)

    ["<h1>", esc(title), "</h1>", parts]
  end

  defp slide(%{"title" => title, "body" => body} = slide, n, count, site) do
    [
      "<section id=\"s#{n}\">",
      if(title == "", do: "", else: ["<h1>", esc(title), "</h1>"]),
      if(body == "", do: "", else: ["<p>", esc(body), "</p>"]),
      case placed(slide, site) do
        %{"img" => picture} -> ["<figure>", img(picture, title), "</figure>"]
        _ -> ""
      end,
      "<nav>",
      if(n > 1, do: "<a href=\"#s#{n - 1}\">← Previous</a>", else: "<span></span>"),
      "<span>#{n} / #{count}</span>",
      if(n == count, do: "<span></span>", else: "<a href=\"#s#{n + 1}\">Next →</a>"),
      "</nav></section>"
    ]
  end

  # A block or slide with the picture the site has for it, its address relative to the
  # site's own.
  defp placed(part, site) do
    from = source(part)

    case from != %{} && Enum.find(pictures(site), &(source(&1) == from)) do
      %{} = picture ->
        Map.put(part, "img", Map.put(picture, "src", "#{site["id"]}/#{picture["id"]}"))

      _ ->
        part
    end
  end

  defp img(%{"src" => src, "width" => width, "height" => height}, alt),
    do: [
      "<img src=\"",
      esc(src),
      "\" width=\"#{width}\" height=\"#{height}\" alt=\"",
      esc(alt),
      "\">"
    ]

  # Each collapsed section closed once: an end with none open is dropped, and one left
  # open closes at the end of the page.
  defp closed(blocks) do
    {blocks, open} =
      Enum.flat_map_reduce(blocks, 0, fn
        %{"kind" => "details"} = block, open -> {[block], open + 1}
        %{"kind" => "details_end"}, 0 -> {[], 0}
        %{"kind" => "details_end"} = block, open -> {[block], open - 1}
        block, open -> {[block], open}
      end)

    blocks ++ List.duplicate(%{"kind" => "details_end", "text" => ""}, open)
  end

  defp section([%{"kind" => kind} | _] = items) when kind in @lists,
    do: ["<ul>", Enum.map(items, &item/1), "</ul>"]

  defp section(blocks), do: Enum.map(blocks, &block/1)

  defp item(%{"text" => text} = item) do
    depth = min(item["depth"] || 0, 6)
    open = if depth > 0, do: "<li class=\"d#{depth}\">", else: "<li>"
    [open, mark(item), esc(text), "</li>"]
  end

  defp mark(%{"kind" => "checklist", "checked" => true}), do: "☑ "
  defp mark(%{"kind" => "checklist"}), do: "☐ "
  defp mark(%{"number" => number}), do: "#{number}. "
  defp mark(_bullet), do: "• "

  defp block(%{"kind" => "heading", "text" => text}), do: ["<h2>", esc(text), "</h2>"]
  defp block(%{"kind" => "divider"}), do: "<hr>"

  defp block(%{"img" => picture, "text" => text}) do
    caption = if text == "", do: "", else: ["<figcaption>", esc(text), "</figcaption>"]
    ["<figure>", img(picture, text), caption, "</figure>"]
  end

  defp block(%{"kind" => "callout", "text" => text, "alert" => alert}),
    do: ["<aside><strong>", String.capitalize(alert), "</strong>\n", esc(text), "</aside>"]

  defp block(%{"kind" => "callout", "text" => text}), do: ["<aside>", esc(text), "</aside>"]

  defp block(%{"kind" => "code", "text" => text}),
    do: ["<pre><code>", esc(text), "</code></pre>"]

  defp block(%{"kind" => "footnote", "text" => text, "label" => label}),
    do: ["<p><sup>", esc(label), "</sup> ", esc(text), "</p>"]

  defp block(%{"kind" => "details", "text" => text}),
    do: ["<details><summary>", esc(text), "</summary>"]

  defp block(%{"kind" => "details_end"}), do: "</details>"

  defp block(%{"kind" => "table", "table" => %{"align" => align, "rows" => [head | body]}}) do
    [
      "<table><thead>",
      row("th", align, head),
      "</thead><tbody>",
      Enum.map(body, &row("td", align, &1)),
      "</tbody></table>"
    ]
  end

  defp block(%{"text" => text}), do: ["<p>", esc(text), "</p>"]

  defp row(tag, align, cells) do
    cells =
      Enum.zip_with(align, cells, fn a, cell ->
        ["<", tag, aligned(a), ">", esc(cell), "</", tag, ">"]
      end)

    ["<tr>", cells, "</tr>"]
  end

  defp aligned("left"), do: " class=\"l\""
  defp aligned("center"), do: " class=\"c\""
  defp aligned("right"), do: " class=\"r\""
  defp aligned(nil), do: ""

  defp esc(text), do: Plug.HTML.html_escape(text)
end
