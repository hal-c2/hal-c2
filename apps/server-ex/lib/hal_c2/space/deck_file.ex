defmodule HalC2.Space.DeckFile do
  @moduledoc """
  A slide deck that is a project's Markdown file, decided on its Space's stream state:
  what `HalC2.Space.Files` asks of a deck where it asks a page for its blocks. How the
  file reads as slides is `HalC2.Space.Slides`.

  Such a deck is called what its first heading says, or its file's name without one, so
  naming the deck writes that heading and a new heading names the deck.
  """

  alias HalC2.{Patch, StreamState}
  alias HalC2.Space.{Decks, Files, Images, Merge, Slides}

  @around ~w(head foot)

  @doc "What the deck says, as it is compared with its file."
  def content(state, deck), do: {deck["title"], state |> Decks.slides(deck["id"]) |> keys()}

  @doc "The deck as Markdown, its line ends and last newlines aside."
  def markdown(state, deck), do: Slides.write(deck["file"], Decks.slides(state, deck["id"]))

  @doc "A new deck of the text of `file`, as `HalC2.Space.Decks` commands reply."
  def create(state, space_id, file, text) do
    {around, specs} = read(state, text)
    extra = %{"file" => Map.merge(file, around)}
    Decks.make(space_id, title(specs, file), specs, Files.author(), extra)
  end

  @doc """
  The deck taking `text`, what its file says now: the deck with its title and what is
  around its slides, and the changes to its slides. Slides that read the same are kept,
  and those that changed change in place.
  """
  def take(state, deck, text) do
    {around, specs} = read(state, text)
    slides = Decks.slides(state, deck["id"])

    changes =
      slides
      |> Merge.runs(keys_of(slides), specs, specs |> under(slides) |> keys_of())
      |> Enum.flat_map(fn {gone, new, anchor} ->
        settle_run(state, deck["id"], gone, new, anchor)
      end)

    file = deck["file"] |> Map.drop(@around) |> Map.merge(around)
    {%{deck | "title" => title(specs, file), "file" => file}, changes}
  end

  # The first slide of the file has nothing said of the break above it, and the deck's may
  # still have one from when it was further down: the two are alike whatever that is, and
  # it counts where the file has the deck's first slide under another.
  defp under([spec | specs], [%{"form" => %{"gap" => gap}} | _]),
    do: [Map.update(spec, "form", %{"gap" => gap}, &Map.put(&1, "gap", gap)) | specs]

  defp under(specs, _slides), do: specs

  defp settle_run(state, deck_id, gone, new, anchor) do
    paired = Enum.zip(gone, new)
    stamp = %{"updatedBy" => Files.author(), "updatedAt" => now()}

    updates =
      for {slide, spec} <- paired do
        next = slide |> Map.drop(~w(imageId form)) |> Map.merge(spec) |> Map.merge(stamp)
        {"slide", slide["id"], Patch.diff(slide, next)}
      end

    deletes =
      for slide <- Enum.drop(gone, length(paired)), do: {"slide", slide["id"], Patch.delete()}

    after_id = with({slide, _} <- List.last(paired), do: slide["id"]) || anchor["id"]

    updates ++
      deletes ++
      Decks.insert_all(state, deck_id, Enum.drop(new, length(paired)), after_id, Files.author())
  end

  @doc """
  What an edit of the deck asks for so that its file reads as the deck: the heading a new
  name of the deck is, the name a new heading gives it, and a blank line above the `---`
  under a slide that has other text over it now. `state` is the Space before the edit,
  `next` and `deck` after it.
  """
  def settle(state, next, deck) do
    before = Decks.get(state, deck["id"])
    named = if deck["title"] != before["title"], do: name(next, deck), else: []
    slides = next |> HalC2.Space.with_changes(named) |> Decks.slides(deck["id"])
    title = title(slides, deck["file"])

    renamed =
      if title != deck["title"],
        do: [{"deck", deck["id"], Patch.diff(deck, %{deck | "title" => title})}],
        else: []

    named ++ apart(state, before, deck, slides) ++ renamed
  end

  # The deck's name written where it is read from: the first slide with a title of its
  # own when no heading comes before it, or the first slide.
  defp name(next, deck) do
    slides = Decks.slides(next, deck["id"])
    heading = Enum.find(slides, &Slides.heading/1)

    slide =
      if heading && String.trim(heading["title"]) != "", do: heading, else: List.first(slides)

    cond do
      deck["title"] == title(slides, deck["file"]) ->
        []

      slide == nil ->
        Decks.insert_all(next, deck["id"], [%{"title" => deck["title"]}], nil, deck["updatedBy"])

      true ->
        stamp = Map.take(deck, ~w(title updatedBy updatedAt))
        [{"slide", slide["id"], Patch.diff(slide, Map.merge(slide, stamp))}]
    end
  end

  defp apart(state, before, deck, slides) do
    was = Decks.slides(state, before["id"])
    pairs = was |> pairs() |> MapSet.new(fn {above, slide} -> {above["id"], slide["id"]} end)
    said = StreamState.get(state, "slide")
    says = &Map.take(&1 || %{}, ~w(title body imageId))
    # A `---` on the file's first line with text right under it opens front matter once
    # another comes after it.
    top? = length(slides) > 2 and (deck["file"]["head"] || "") == ""

    for {{above, slide}, at} <- Enum.with_index(pairs(slides)),
        not MapSet.member?(pairs, {above["id"], slide["id"]}) or
          says.(said[above["id"]]) != says.(above) or
          (at == 0 and top? and Slides.opens?(above, slide)),
        form <- [Slides.apart(slide)],
        form != slide["form"] do
      next = if form, do: Map.put(slide, "form", form), else: Map.delete(slide, "form")
      {"slide", slide["id"], Patch.diff(slide, next)}
    end
  end

  defp pairs(slides), do: Enum.zip(slides, Enum.drop(slides, 1))

  # The lines above the first slide are the file's, whichever slide that is.
  defp keys([first | rest]) do
    first = Map.update(first, "form", %{}, &Map.delete(&1, "gap"))
    keys_of([first | rest])
  end

  defp keys([]), do: []

  defp keys_of(slides), do: Enum.map(slides, &Slides.key/1)

  defp read(state, text) do
    {around, specs} = Slides.read(text, &(Images.get(state, &1) != nil))
    {Map.reject(around, fn {_, text} -> text == "" end), specs}
  end

  defp title(slides, file), do: Slides.title(slides) || Files.untitled(file["path"])

  defp now, do: HalC2.Orchestration.Entities.now()
end
