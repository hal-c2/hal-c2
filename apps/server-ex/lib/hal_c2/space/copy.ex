defmodule HalC2.Space.Copy do
  @moduledoc """
  A page copied as an ordinary page, into another Space or its own: what it says, as its
  blocks have it now, and the Space images it shows. The page it was made from is only
  read, and so is the file it may be: the copy is not a file, has no comments, subpages,
  updates or site, and later edits of either do not reach the other.
  """

  alias HalC2.Space
  alias HalC2.Space.{Blocks, ImageFile, Images, Markdown, Pages}

  @doc "Copies the page to the Space `to`: the new page, or why there is none."
  def page(space_id, page_id, to, author) do
    with {:ok, from} <- Space.state(space_id),
         {:ok, page} <- Pages.fetch_live(from, page_id),
         {:ok, _} <- Space.state(to) do
      blocks = Blocks.of_page(from, page_id)
      images = if to == space_id, do: [], else: images(from, blocks)
      specs = Enum.flat_map(blocks, &specs(from, &1, images))

      result =
        Space.transact(to, [author: author], &made(&1, to, page["title"], specs, images, author))

      with {:error, _, _} <- result, do: Enum.each(images, &ImageFile.remove(&1.id))
      result
    end
  end

  defp made(state, space_id, title, specs, images, author) do
    added =
      Enum.flat_map(images, fn %{id: id, file: file, image: image} ->
        extra = Map.take(image, ~w(prompt generatedBy))
        {changes, {:ok, _}} = Images.add(state, space_id, id, image["name"], file, extra, author)
        changes
      end)

    with {page_changes, {:ok, page}} <- Pages.create(state, space_id, title, nil),
         state = Space.with_changes(state, added ++ page_changes),
         specs = Enum.map(specs, &Space.links(state, &1)),
         {block_changes, {:ok, _}} <- Blocks.insert_all(state, page["id"], specs, :last, author),
         do: {added ++ page_changes ++ block_changes, {:ok, page}}
  end

  # A file of its own for each image the page shows, so either Space can delete its own.
  # One in the trash, or whose file is gone, is left behind.
  defp images(from, blocks) do
    for id <- blocks |> Enum.map(& &1["imageId"]) |> Enum.uniq(),
        id != nil,
        {:ok, image} <- [Images.fetch_live(from, id)],
        {:ok, copy, file} <- [ImageFile.copy(id)],
        do: %{from: id, id: copy, file: file, image: image}
  end

  # What was drawn or written by a run is copied as the Markdown it reads as.
  defp specs(_from, %{"kind" => kind} = block, _images) when kind in ~w(chart generated),
    do: block |> Markdown.render() |> Markdown.blocks()

  defp specs(from, %{"kind" => "subpage_link", "linkedPageId" => id} = block, _images),
    do: [%{spec(block) | "text" => (Pages.get(from, id) || block)["title"] || block["text"]}]

  defp specs(_from, %{"imageId" => id} = block, images) do
    copy = Enum.find(images, %{id: id}, &(&1.from == id))
    [%{spec(block) | "imageId" => copy.id}]
  end

  defp specs(_from, block, _images), do: [spec(block)]

  defp spec(block), do: Map.take(block, ~w(kind text checked linkedPageId) ++ Blocks.extras())
end
