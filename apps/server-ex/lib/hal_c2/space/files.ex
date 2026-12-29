defmodule HalC2.Space.Files do
  @moduledoc """
  Pages, slide decks and images that are project files
  (`features/space/project-files.feature`). What is said of a page here holds for a deck,
  whose slides are its file's (`HalC2.Space.DeckFile`), and an image follows its file one
  way: replaced, the Space has the new one, and nothing here writes it. Such a page
  has a `file` field naming the project and the file's path in the project's own folder,
  with the hash and size of what it last read or wrote there, whether the file is gone
  (`missing`), whether the page was edited while it was (`unwritten`) and when the file
  last won over an edit (`conflictAt`). A link in the project is followed to the file it
  names, which is read and written in its place; a link out of the project is no file.

  The page and the file are kept the same both ways:

    * In the Space's stream, every command that changes such a page's content writes the
      file in the same step (`follow/2`, from `HalC2.Space.transact/2`). The file is
      written as the page's Markdown (`HalC2.Space.Markdown`), which keeps what the page
      does not model as raw blocks, so a file comes back byte for byte but for what was
      edited. Should the file have changed since it was last read, say by an agent
      writing it directly, the edit and the file's change merge as two edits to one
      block do (`HalC2.Space.Merge`, from the page as it last matched the file), and
      the merge is written to the file. Where both changed the same words, or the page
      no longer writes as what was last read, the file wins: the page takes the file
      and says so, and the edit it lost is a version in its history (a deck has none).
      A file that can't
      be read or written refuses the edit, so the two never part.
    * This server follows the files: told a project folder changed (`changed/1`, sent
      at a turn's end, by a git action, a checkout and a save from the file viewer), it
      brings every page of a file that changed up to date, moving a page with its file
      when the file is somewhere else as it was, and once when the MC starts, for what
      changed while it was stopped.

  A file's page is the project's: it is in the project's own Space
  (`HalC2.Space.project_space/2`), which no client lists as a Space, and the clients show
  it under the project. One file is behind at most one page: opening goes through this
  server, which knows every page that is a file. It learns them when it starts and as
  files are opened; what it knows is checked against the Space each time, so a page
  deleted is simply passed over.

  A block the file changes takes a new `revision`, its origin the file, so an edit made
  from what the block said before merges with the file's words (`HalC2.Space.Blocks`)
  rather than writing over them.

  Before that, a file was opened as a page of one of the user's Spaces. When it starts,
  this server makes each such page an ordinary page where it is (`unlink/2`), so the
  user's Spaces keep what they had, and the file opens afresh in the project's Space.
  """
  use GenServer

  alias HalC2.{Patch, ProjectFile, Space, StreamState, Streams, Workspace}
  alias HalC2.Space.{Blocks, DeckFile, Decks, ImageFile, Images, Markdown, Merge, Pages}

  @author %{"type" => "file"}

  # The kinds of file, which are also what the Space's stream calls what each opens as.
  @kinds ~w(page deck image)

  # What a file of each kind opens as, to a person.
  @names %{"page" => "a page", "deck" => "a slide deck", "image" => "an image"}

  # The most a page's or a deck's file may hold: it is read whole in the Space's stream.
  @max_text 4 * 1024 * 1024

  # Why a page's file is gone: the project or the file is, something else is where it
  # was, or it is a link out of the project.
  @gone [:enoent, :enotdir, :eisdir, :no_project, :outside]

  @doc "The author of what a page takes from its file."
  def author, do: @author

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Tells the server the files under `root` may have changed. Nothing when it is not running."
  def changed(root) when is_binary(root),
    do: GenServer.cast(__MODULE__, {:changed, Path.expand(root)})

  def changed(_root), do: :ok

  # A page wrote `path`, the real file under `root`, through a link or not: the other
  # pages that are that file through a link take it. Nothing when the server is not running.
  defp wrote(root, path, via_link),
    do: GenServer.cast(__MODULE__, {:wrote, root, path, via_link})

  @doc """
  The page, deck or image of the project file `relative`, made in the project's Space when
  there is none, or the one it already is (brought back from the trash). Replies with the
  project's Space, the `kind`, the page, deck or image under that name, and whether it is
  new. `author`, an agent's (`HalC2.Space.agent/2`), is who the page triggers hear made,
  restored or updated the page, so a flow knows its own open; nil leaves it the file's.
  With `only`, a file of another kind is refused.
  """
  def open(project_id, relative, author \\ nil, only \\ nil),
    do: GenServer.call(__MODULE__, {:open, project_id, relative, author, only}, 30_000)

  @doc """
  The project's Space files: which entries say so (`"default"`, `"project"` or
  `"invalid"`, which counts none), each file with its page, if it has one, the
  project's Space (`spaceId`, nil before a file was opened), and apart from the files,
  which can all be opened, the `missing` ones: those a page still is. Those are pages:
  decks and images are lists of their own, a `missing` one of them among the rest.
  """
  def list(project_id), do: GenServer.call(__MODULE__, {:list, project_id}, 30_000)

  @doc """
  Proposes a `spaces` section from the project's files and writes it, unless someone
  wrote one already (`replace` writes over it). The status is `"written"`, `"current"`
  when the section already is the proposal, `"kept"` or `"empty"` when there is no
  Markdown to propose; the entries are the proposal, which is of pages only.

  What a project's own section says are decks and images stays so (`others`, written above
  the pages), and one with a kind this MC does not know is never written over.
  """
  def scan(project_id, replace \\ false) do
    with {:ok, root} <- project(project_id) do
      spaces = ProjectFile.spaces(root)

      others =
        case spaces do
          {:ok, :project, entries} -> Enum.reject(entries, &(&1["kind"] == "page"))
          _ -> []
        end

      pages =
        root
        |> Workspace.files()
        |> Enum.filter(&(ProjectFile.space_kind(others, &1) == nil))
        |> ProjectFile.propose_spaces()

      proposal = others ++ pages
      result = %{"entries" => pages}
      result = if others == [], do: result, else: Map.put(result, "others", others)

      status =
        case spaces do
          _ when pages == [] -> "empty"
          {:ok, :project, ^proposal} -> "current"
          {:ok, :default, _} -> "write"
          _ when replace == true -> "write"
          _ -> "kept"
        end

      with "write" <- status,
           :ok <- known(root),
           :ok <- ProjectFile.put_spaces(root, proposal) do
        Workspace.invalidate(root)
        {:ok, Map.put(result, "status", "written")}
      else
        {:error, :invalid, _} = refused ->
          refused

        {:error, reason} ->
          {:error, :invalid,
           "hal-c2.json could not be written: #{HalC2.FileSave.format_error(reason)}"}

        status ->
          {:ok, Map.put(result, "status", status)}
      end
    end
  end

  defp known(root) do
    if kind = ProjectFile.unknown_space_kind(root),
      do:
        {:error, :invalid,
         "The spaces section of hal-c2.json has a kind of file this MC does not know, \"#{kind}\", so it was not written over. Update this MC."},
      else: :ok
  end

  @doc "How many times the files under `root` were followed: what `await/2` waits past."
  def generation(root), do: GenServer.call(__MODULE__, {:generation, Path.expand(root)})

  @doc "Replies once the files under `root` were followed after `generation/1` gave `seen`."
  def await(root, seen),
    do: GenServer.call(__MODULE__, {:await, Path.expand(root), seen}, 30_000)

  @doc "Replies once the server has followed what changed while the MC was stopped."
  def drain, do: GenServer.call(__MODULE__, :drain, 30_000)

  # --- commands, decided in a Space's stream ----------------------------------------

  @doc """
  Reads the file of a page, or of a deck as `{"deck", id}`, again, taking what changed.
  Replies with the page or deck.
  """
  def sync(state, ref, path \\ nil)

  def sync(state, {type, id}, path) do
    with {:ok, page} <- fetch_live(state, type, id),
         {:ok, file} <- file(page) do
      moved = if path, do: put_in(page, ["file", "path"], path), else: page

      case read(moved) do
        {:ok, text} ->
          if path == nil and not file["missing"] and hash(text) == file["hash"],
            do: {[], {:ok, page}},
            else: take(state, type, page, moved, text, nil)

        {:error, reason} when reason in @gone ->
          gone(type, page, moved, false)

        {:error, reason} ->
          unavailable(type, file, "read", reason)
      end
    end
    |> Pages.refused()
  end

  def sync(state, page_id, path), do: sync(state, {"page", page_id}, path)

  @doc """
  Makes a file's page an ordinary page, the file as it is: what a file's page in a
  user's Space, from before the project's Space, becomes.
  """
  def unlink(state, page_id) do
    with %{} = page <- Pages.get(state, page_id) || no_page(page_id),
         {:ok, _} <- file(page) do
      next = %{page | "file" => nil, "updatedAt" => HalC2.Orchestration.Entities.now()}
      {[{"page", page_id, Patch.diff(page, next)}], {:ok, next}}
    end
    |> Pages.refused()
  end

  @doc """
  What follows `changes` to file pages and decks in the same step: their files written, or their
  files taken where they changed first. A page whose `file` the changes themselves set
  (opened, synced, moved or unlinked) is left as they have it. Refuses the changes when
  an edited page's file can't be read or written.

  Replies with what follows, and whether a file won over what `changes` say: the page or
  deck then reads as the file, and none of the edit is left on it.
  """
  def follow(state, changes) do
    next = Space.with_changes(state, changes)

    changes
    |> Enum.flat_map(&page_of(state, &1))
    |> Enum.uniq()
    |> Enum.reduce_while({[], false}, fn {type, id}, {acc, won?} ->
      case follow(state, next, type, id) do
        {:error, _, _} = refused -> {:halt, refused}
        {:won, more} -> {:cont, {acc ++ more, true}}
        more -> {:cont, {acc ++ more, won?}}
      end
    end)
  end

  defp page_of(_state, {type, id, _patch}) when type in ~w(page deck), do: [{type, id}]
  defp page_of(state, {"block", _, _} = change), do: holder(state, change, "pageId", "page")
  defp page_of(state, {"slide", _, _} = change), do: holder(state, change, "deckId", "deck")
  defp page_of(_state, _change), do: []

  # The page a changed block is on, or the deck a changed slide is in.
  defp holder(state, {part, id, patch}, field, type) do
    case get_in(patch, ["s", field]) || (StreamState.get(state, part)[id] || %{})[field] do
      nil -> []
      id -> [{type, id}]
    end
  end

  defp follow(state, next, type, id) do
    before = get(state, type, id)
    page = get(next, type, id)

    cond do
      page == nil or page["file"] == nil ->
        []

      before == nil or before["file"] != page["file"] ->
        []

      not live?(next, type, page) ->
        []

      content(state, type, before) == content(next, type, page) ->
        follow_file(state, type, before, next, page, false)

      true ->
        settled = settle(state, next, type, page)
        next = Space.with_changes(next, settled)

        case follow_file(state, type, before, next, get(next, type, id), true) do
          {:won, more} -> {:won, settled ++ more}
          more when is_list(more) -> settled ++ more
          refused -> refused
        end
    end
  end

  # What an edit asks for before it is written.
  defp settle(state, next, "deck", deck), do: DeckFile.settle(state, next, deck)
  defp settle(_state, _next, "page", _page), do: []

  defp get(state, "page", id), do: Pages.get(state, id)
  defp get(state, "deck", id), do: Decks.get(state, id)
  defp get(state, "image", id), do: Images.get(state, id)

  # Out of the trash, a page with those above it.
  defp live?(state, "page", page), do: Pages.live?(state, page)
  defp live?(_state, _type, entity), do: entity["trashedAt"] == nil

  defp fetch_live(state, "page", id), do: Pages.fetch_live(state, id)
  defp fetch_live(state, "deck", id), do: Decks.fetch_live(state, id)

  # `state` and `before` are the Space and the page before the changes, `next` and
  # `page` after them. `{:won, changes}` when the file wins over the edit.
  defp follow_file(state, type, before, next, page, edited) do
    file = page["file"]

    case read(page) do
      {:ok, text} ->
        cond do
          file["missing"] and edited ->
            won(next, type, page, text)

          file["missing"] ->
            {changes, _} = take(next, type, page, page, text, nil)
            changes

          hash(text) != file["hash"] and edited ->
            merge(state, type, before, next, page, text)

          hash(text) != file["hash"] ->
            {changes, _} = take(next, type, page, page, text, nil)
            changes

          edited ->
            write(next, type, page, text)

          true ->
            []
        end

      {:error, reason} when reason in @gone ->
        {changes, _} = gone(type, page, page, edited)
        changes

      {:error, reason} when edited ->
        unavailable(type, file, "read", reason)

      {:error, _} ->
        []
    end
  end

  # The page was edited while its file changed under it: the edit and the file's change
  # merge from the page as it last matched the file, which must write as exactly what
  # was last read or written there. The page takes the merge, which is written to the
  # file. Otherwise the file wins over the edit.
  defp merge(state, type, before, next, page, text) do
    base = markdown(state, type, before, text)

    with true <- hash(base) == page["file"]["hash"],
         {:ok, merged} <- Merge.merge_document(base, markdown(next, type, page, text), text),
         :ok <- if(merged == text, do: :ok, else: put(page, merged)) do
      settled = put_in(page, ["file", "conflictAt"], nil)
      {changes, _} = take(next, type, page, settled, merged, nil)
      changes
    else
      {:error, reason} ->
        unavailable(type, page["file"], "written", reason)

      _ ->
        won(next, type, page, text)
    end
  end

  defp won(state, type, page, text) do
    {changes, _} = take(state, type, page, page, text, now())
    {:won, changes}
  end

  # What the page holds, as it is compared with the file.
  defp content(state, "deck", deck), do: DeckFile.content(state, deck)

  defp content(state, "page", page),
    do: {page["title"], Enum.map(Blocks.of_page(state, page["id"]), &key/1)}

  # The page written to its file, keeping how the file ends its lines and itself. The
  # folder's listing is as it was and the page has the file's new hash, so the folder is
  # not followed; only another page that is the same file through a link is told.
  defp write(state, type, page, original) do
    file = page["file"]
    text = markdown(state, type, page, original)

    with false <- text == original,
         :ok <- put(page, text) do
      next = Map.merge(file, %{"hash" => hash(text), "size" => byte_size(text)})
      [{type, page["id"], Patch.diff(page, %{page | "file" => %{next | "conflictAt" => nil}})}]
    else
      true -> []
      {:error, reason} -> unavailable(type, file, "written", reason)
    end
  end

  # `text` written to the page's file, and the pages that are that file through a link told.
  defp put(page, text) do
    file = page["file"]

    with {:ok, root} <- root(file["projectId"]),
         {:ok, top} <- real(root),
         {:ok, path} <- under(top, file["path"]),
         :ok <- replace(top, path, text) do
      wrote(root, path, path != Path.join(top, file["path"]))
    end
  end

  defp unavailable(type, file, done, reason) do
    {:error, :unavailable,
     "#{file["path"]} could not be #{done}: #{why(reason)}. The #{type} is as it was."}
  end

  defp why(:not_text), do: "it is not UTF-8 text"
  defp why(:too_large), do: "it is larger than #{div(@max_text, 1024 * 1024)} MB"
  defp why(:eisdir), do: "it is a folder"
  defp why(reason), do: HalC2.FileSave.format_error(reason)

  defp markdown(state, "deck", deck, original),
    do: state |> DeckFile.markdown(deck) |> ending(original)

  defp markdown(state, "page", page, original) do
    title_of = &(Pages.get(state, &1) || %{})["title"]
    blocks = Blocks.of_page(state, page["id"])

    # A file with no title of its own keeps none while the page has the file's name.
    untitled? =
      original == "" or
        (elem(Markdown.parse(original), 0) == nil and
           page["title"] == untitled(page["file"]["path"]))

    text =
      if untitled?,
        do: Markdown.document(blocks, title_of),
        else: Markdown.export(page, blocks, title_of)

    ending(text, original)
  end

  # `text` with the line ends of `original` and as many newlines at its end.
  defp ending(text, original) do
    [last] = Regex.run(~r/(?:\r?\n)*\z/, original)
    body = String.trim_trailing(text, "\n")

    body =
      if String.contains?(original, "\r\n"), do: String.replace(body, "\n", "\r\n"), else: body

    cond do
      body == "" -> ""
      original == "" -> body <> "\n"
      true -> body <> last
    end
  end

  # `path` is the file itself, not a link to it, so a link stays one. A file that is gone is
  # not made again, and a read-only one stays as it is, as an editor would leave it.
  defp replace(top, path, text) do
    allowed? = &match?({:ok, _}, under(top, Path.relative_to(&1, top)))
    with {:ok, _} <- File.stat(path), do: HalC2.FileSave.write(path, text, allowed?)
  end

  # The page `before` as its file `page` (the same, or moved) says now: the title and
  # blocks or slides it reads as, those that read the same kept (a block with its
  # comments), and those that changed changed in place. `conflict` is when the file won
  # over an edit.
  defp take(state, type, before, page, text, conflict) do
    # What the page was edited to while its file was gone, the file wins over as well.
    conflict = conflict || if(page["file"]["unwritten"], do: now())
    {next, changes} = taken(state, type, page, text)

    fields = %{
      "hash" => hash(text),
      "size" => byte_size(text),
      "missing" => false,
      "unwritten" => false
    }

    fields = if conflict, do: Map.put(fields, "conflictAt", conflict), else: fields
    next = Map.update!(next, "file", &Map.merge(&1, fields))

    next =
      if next["title"] != before["title"] or changes != [],
        do: %{next | "updatedAt" => now()},
        else: next

    page_changes =
      case Patch.diff(before, next) do
        :unchanged -> []
        patch -> [{type, page["id"], patch}]
      end

    {page_changes ++ changes, {:ok, next}}
  end

  defp taken(state, "deck", deck, text), do: DeckFile.take(state, deck, text)

  defp taken(state, "page", page, text) do
    {heading, specs} = Markdown.parse(text)

    specs =
      Enum.map(specs, fn spec ->
        spec = Space.links(state, spec)
        Map.put(spec, "text", Blocks.text(state, spec))
      end)

    blocks = Blocks.of_page(state, page["id"])

    # Bounded: a page rewritten throughout takes the file's blocks in place, in order.
    changes =
      blocks
      |> Merge.runs(Enum.map(blocks, &key/1), specs, Enum.map(specs, &key/1))
      |> Enum.flat_map(fn {gone, come, anchor} ->
        settle_run(state, page["id"], gone, come, anchor["id"])
      end)

    {%{page | "title" => nonblank(heading) || untitled(page["file"]["path"])}, changes}
  end

  # The file is gone: the page stays as it is and says so, and whether it was `edited`
  # since, which the file wins over should it come back.
  defp gone(type, before, page, edited) do
    next = put_in(page, ["file", "missing"], true)
    next = if edited, do: put_in(next, ["file", "unwritten"], true), else: next

    case Patch.diff(before, next) do
      :unchanged -> {[], {:ok, before}}
      patch -> {[{type, page["id"], patch}], {:ok, next}}
    end
  end

  # What a block read from the file holds beyond its kind and text, taken whole into the
  # block it replaces.
  @spec_fields Blocks.extras()

  # A run of differences: blocks paired with what the file has in their place are changed
  # in place, those left over go and what is left of the file comes after.
  defp settle_run(state, page_id, dels, ins, anchor) do
    paired = Enum.zip(dels, ins)
    at = now()

    updates =
      Enum.flat_map(paired, fn {block, spec} ->
        next =
          block
          |> Map.drop(@spec_fields)
          |> Map.merge(%{
            "kind" => spec["kind"],
            "text" => spec["text"] || "",
            "checked" => spec["kind"] == "checklist" and spec["checked"] == true,
            "linkedPageId" => if(spec["kind"] == "subpage_link", do: spec["linkedPageId"])
          })
          |> Map.merge(Map.take(spec, @spec_fields))

        case Patch.diff(block, next) do
          :unchanged ->
            []

          _ ->
            next =
              next
              |> Map.delete("editSummary")
              |> Map.merge(%{
                "updatedBy" => @author,
                "updatedAt" => at,
                "editOrigin" => @author["type"],
                "revision" => Blocks.revision(block) + 1
              })

            [{"block", block["id"], Patch.diff(block, next)}]
        end
      end)

    # A block the file no longer has goes; its comments stay on the page, as a
    # restore leaves them (`HalC2.Space.History`).
    deletes =
      dels
      |> Enum.drop(length(paired))
      |> Enum.flat_map(fn block ->
        stamp =
          if block["updatedBy"] == @author,
            do: [],
            else: [{"block", block["id"], %{"s" => %{"updatedBy" => @author}}}]

        stamp ++ [{"block", block["id"], Patch.delete()}]
      end)

    inserts =
      case Enum.drop(ins, length(paired)) do
        [] ->
          []

        specs ->
          after_id = with({block, _} <- List.last(paired), do: block["id"]) || anchor
          {changes, _} = Blocks.insert_all(state, page_id, specs, after_id, @author)
          changes
      end

    updates ++ deletes ++ inserts
  end

  # What a block says, which is what a page and its file are compared on.
  defp key(block) do
    kind = block["kind"]

    {kind, block["text"] || "", kind == "checklist" and block["checked"] == true,
     if(kind == "subpage_link", do: block["linkedPageId"]), block["imageId"],
     if(kind == "heading", do: Markdown.level(block)), block["gap"],
     if(kind == "code", do: Map.take(block, ~w(language fence info))),
     Map.take(block, ~w(url depth indent marker start alert label))}
  end

  defp file(%{"file" => %{} = file}), do: {:ok, file}
  defp file(_page), do: {:error, :invalid, "The page is not a file."}

  defp no_page(id), do: {:error, :not_found, "There is no page #{id} in this Space."}

  @doc """
  Where an image's address in a page leads: `{:ok, path}`, its links followed, beside the
  file the page is or elsewhere in its project, as Markdown on disk means it. Nothing for
  an address of the web or of the machine, a page that is no file, or a way out of the
  project. What is there may be anything (`HalC2.Space.ImageFile.check/1`).
  """
  def beside(space_id, page_id, url) do
    with {:ok, state} <- HalC2.Space.state(space_id),
         {:ok, page} <- Pages.fetch_live(state, page_id),
         {:ok, file} <- file(page),
         {:ok, relative} <- address(url),
         do: locate(%{file | "path" => Path.join(Path.dirname(file["path"]), relative)})
  end

  @doc "Whether an image's address in `page` can lead into its project, by how it is written."
  def beside?(page, url), do: is_map(page["file"]) and match?({:ok, _}, address(url))

  # The path an address writes: percent-encoded, less its query and fragment.
  defp address(url) do
    path = url |> String.split(["?", "#"], parts: 2) |> hd() |> URI.decode()

    if String.valid?(path) and path != "" and not String.contains?(path, <<0>>) and
         not Regex.match?(~r/^[a-z][a-z0-9+.-]*:/i, url) and Path.type(path) == :relative,
       do: {:ok, path},
       else: {:error, :outside}
  end

  # What a page's file says.
  defp read(%{"file" => file}) do
    with {:ok, path} <- locate(file), do: text(path)
  end

  # The text at `path`, a file `locate/1` found: only UTF-8, and no more than `@max_text`.
  # sobelow_skip ["Traversal.FileModule"]
  defp text(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_text <- File.stat(path),
         {:ok, text} <- File.read(path) do
      if String.valid?(text), do: {:ok, text}, else: {:error, :not_text}
    else
      {:ok, %File.Stat{type: :regular}} -> {:error, :too_large}
      {:ok, %File.Stat{type: :directory}} -> {:error, :eisdir}
      {:ok, _} -> {:error, :not_text}
      error -> error
    end
  end

  # The image at `path`: `{:ok, bytes, info}`, `{:error, reason}` for a file that is not
  # there, or a refusal of what is.
  defp picture(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory}} -> {:error, :eisdir}
      {:ok, _} -> ImageFile.load(path)
      error -> error
    end
  end

  # Where the page's file is, its links followed, as long as that is in the project.
  defp locate(file) do
    with {:ok, root} <- root(file["projectId"]), do: locate(root, file["path"])
  end

  defp locate(root, relative) do
    with {:ok, top} <- real(root), do: under(top, relative)
  end

  # `relative` under `top`, the root's real path, its links followed.
  defp under(top, relative) do
    with {:ok, path} <- real(Path.split(relative), top, 40) do
      if String.starts_with?(path, top <> "/") and not Workspace.mc_protected?(path),
        do: {:ok, path},
        else: {:error, :outside}
    end
  end

  # Whether there is a file at `relative` a page can be.
  defp there?(root, relative) do
    with({:ok, path} <- locate(root, relative), do: File.regular?(path)) == true
  end

  # Where `relative` is, given `top`, what `real/1` said of the root.
  defp at({:ok, top}, relative), do: under(top, relative)
  defp at(error, _relative), do: error

  # Whether `relative` goes through a link (or can't be told), given `top`, what `real/1`
  # said of the root, and where `relative` was found under it.
  defp through?(top, relative, located \\ nil)
  defp through?({:ok, _} = top, relative, nil), do: through?(top, relative, at(top, relative))
  defp through?({:ok, top}, relative, located), do: located != {:ok, Path.join(top, relative)}
  defp through?(_, _, _), do: true

  # `path` with every link in it followed; what does not exist is taken as written.
  defp real(path), do: real(Path.split(path), "/", 40)

  defp real([], at, _links), do: {:ok, at}
  defp real(_names, _at, 0), do: {:error, :eloop}
  defp real(["/" | rest], _at, links), do: real(rest, "/", links)
  defp real(["." | rest], at, links), do: real(rest, at, links)
  defp real([".." | rest], at, links), do: real(rest, Path.dirname(at), links)

  defp real([name | rest], at, links) do
    path = Path.join(at, name)

    case File.read_link(path) do
      {:ok, target} -> real(Path.split(target) ++ rest, at, links - 1)
      {:error, _} -> real(rest, path, links)
    end
  end

  defp hash(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  @doc "What a file with no title of its own is called: its name."
  def untitled(path), do: Path.basename(path, Path.extname(path))

  defp nonblank(nil), do: nil
  defp nonblank(text), do: if(String.trim(text) == "", do: nil, else: String.trim(text))

  defp now, do: HalC2.Orchestration.Entities.now()

  @doc "The folder of the project `id` on this MC."
  def root(id) when is_binary(id) do
    case HalC2.Shell.row(node(), id) do
      {"project", %{"workspaceRoot" => root}} when is_binary(root) -> {:ok, Path.expand(root)}
      _ -> {:error, :no_project}
    end
  end

  def root(_id), do: {:error, :no_project}

  # --- the server -----------------------------------------------------------------

  @impl true
  # linked: the roots where a page's path went through a link when last looked at, the
  # only roots where a page's write can be another page's file.
  def init(nil),
    do:
      {:ok, %{pages: %{}, generations: %{}, waiters: [], linked: MapSet.new()},
       {:continue, :start}}

  # Every page, deck and image that is a file, and what its file did while the MC was stopped. A file's
  # page in a user's Space, from before the project's Space, becomes an ordinary page.
  @impl true
  def handle_continue(:start, state) do
    index = Streams.state(Space.index())

    for space <- StreamState.list(index, "space"),
        page <- StreamState.list(Streams.state(Space.stream_id(space["id"])), "page"),
        match?(%{"projectId" => _}, page["file"]),
        do: Space.transact(space["id"], &unlink(&1, page["id"]))

    pages =
      for space <- StreamState.list(index, "projectSpace"),
          stream = Streams.state(Space.stream_id(space["id"])),
          type <- @kinds,
          page <- StreamState.list(stream, type),
          match?(%{"projectId" => _}, page["file"]),
          reduce: %{} do
        acc -> learn(acc, page["file"]["projectId"], space["id"], page["id"])
      end

    state = %{state | pages: pages}
    roots = for {project_id, _} <- pages, {:ok, root} <- [root(project_id)], uniq: true, do: root
    {:noreply, Enum.reduce(roots, state, &follow_root(&2, &1))}
  end

  @impl true
  def handle_cast({:changed, root}, state) do
    state = follow_root(state, root)
    generation = Map.get(state.generations, root, 0) + 1

    {ready, waiting} =
      Enum.split_with(state.waiters, fn {r, seen, _} -> r == root and seen < generation end)

    for {_, _, from} <- ready, do: GenServer.reply(from, :ok)

    {:noreply,
     %{state | generations: Map.put(state.generations, root, generation), waiters: waiting}}
  end

  def handle_cast({:wrote, root, path, via_link}, state) do
    for true <- [via_link or MapSet.member?(state.linked, root)],
        {:ok, top} <- [real(root)],
        {project_id, _} <- state.pages,
        root(project_id) == {:ok, root},
        {space_id, space, type, page} <- linked(state, project_id),
        type != "image" and live?(space, type, page),
        under(top, page["file"]["path"]) == {:ok, path},
        {:ok, text} <- [text(path)],
        hash(text) != page["file"]["hash"] or page["file"]["missing"],
        do: Space.transact(space_id, &sync(&1, {type, page["id"]}))

    {:noreply, state}
  end

  # An open sent before an in-place upgrade (OTP release_handler), still queued when
  # this server resumes on the new code, names no author: the file's, as it was. Nor a
  # kind: only a page is what it waits for.
  @impl true
  def handle_call({:open, project_id, relative}, from, state),
    do: handle_call({:open, project_id, relative, nil, "page"}, from, state)

  def handle_call({:open, project_id, relative, author}, from, state),
    do: handle_call({:open, project_id, relative, author, "page"}, from, state)

  def handle_call({:open, project_id, relative, author, only}, _from, state) do
    case opened(state, project_id, relative, author, only) do
      {:ok, %{"spaceId" => s, "kind" => kind} = opened} = reply ->
        page = opened[kind]

        linked =
          case root(project_id) do
            {:ok, root} ->
              if through?(real(root), page["file"]["path"]),
                do: MapSet.put(state.linked, root),
                else: state.linked

            _ ->
              state.linked
          end

        {:reply, reply,
         %{state | pages: learn(state.pages, project_id, s, page["id"]), linked: linked}}

      refused ->
        {:reply, refused, state}
    end
  end

  def handle_call({:list, project_id}, _from, state) do
    reply =
      with {:ok, root} <- project(project_id) do
        {config, entries} =
          case ProjectFile.spaces(root) do
            {:ok, source, entries} -> {Atom.to_string(source), entries}
            {:error, :invalid} -> {"invalid", []}
          end

        linked = linked(state, project_id)

        # What each file of each kind opened as, and those whose file is gone.
        opened =
          for {space_id, _space, type, entity} <- linked, into: %{} do
            {{type, entity["file"]["path"]}, opened_as(type, space_id, entity)}
          end

        missing =
          for {_, space, type, %{"file" => %{"path" => path}} = entity} <- linked,
              live?(space, type, entity) and not there?(root, path),
              do: {type, path}

        gone = Enum.map(missing, &elem(&1, 1))

        found =
          for path <- Workspace.files(root) -- gone,
              kind = ProjectFile.space_kind(entries, path),
              kind != nil,
              do: {kind, path}

        row = fn kind, path ->
          %{"relativePath" => path, kind => opened[{kind, path}]}
        end

        page_row = fn {_, path} -> Map.put(row.("page", path), "kind", "page") end
        of = fn list, kind -> list |> Enum.filter(&(elem(&1, 0) == kind)) |> Enum.sort() end

        own = fn kind ->
          for {_, path} = file <- of.(missing ++ found, kind),
              do: Map.put(row.(kind, path), "missing", file in missing)
        end

        {:ok,
         %{
           "config" => config,
           "files" => found |> of.("page") |> Enum.map(page_row),
           "missing" => missing |> of.("page") |> Enum.map(page_row),
           "decks" => own.("deck"),
           "images" => own.("image"),
           "spaceId" => Space.project_space_id(project_id)
         }}
      end

    {:reply, reply, state}
  end

  def handle_call({:generation, root}, _from, state),
    do: {:reply, Map.get(state.generations, root, 0), state}

  def handle_call({:await, root, seen}, from, state) do
    if Map.get(state.generations, root, 0) > seen,
      do: {:reply, :ok, state},
      else: {:noreply, %{state | waiters: [{root, seen, from} | state.waiters]}}
  end

  def handle_call(:drain, _from, state), do: {:reply, :ok, state}

  defp opened_as("page", space_id, page),
    do: %{"spaceId" => space_id, "pageId" => page["id"], "title" => page["title"]}

  defp opened_as("deck", space_id, deck),
    do: %{"spaceId" => space_id, "deckId" => deck["id"], "title" => deck["title"]}

  defp opened_as("image", space_id, image),
    do: %{"spaceId" => space_id, "imageId" => image["id"], "name" => image["name"]}

  defp learn(pages, project_id, space_id, page_id),
    do:
      Map.update(
        pages,
        project_id,
        MapSet.new([{space_id, page_id}]),
        &MapSet.put(&1, {space_id, page_id})
      )

  # The pages, decks and images of the project's files, as the Spaces have them now, each
  # with which of these it is.
  # Each Space's state is read once, however many of its pages are files.
  defp linked(state, project_id) do
    by_space = Enum.group_by(Map.get(state.pages, project_id, []), &elem(&1, 0), &elem(&1, 1))

    for {space_id, page_ids} <- by_space,
        {:ok, space} <- [Space.state(space_id)],
        page_id <- page_ids,
        type <- @kinds,
        %{"file" => %{"projectId" => ^project_id}} = page <- [get(space, type, page_id)],
        do: {space_id, space, type, page}
  end

  # The projects at `root` followed, and whether a page there goes through a link noted.
  defp follow_root(state, root) do
    links =
      for {project_id, _} <- state.pages, root(project_id) == {:ok, root}, reduce: false do
        links -> follow_project(state, project_id) or links
      end

    linked = if links, do: MapSet.put(state.linked, root), else: MapSet.delete(state.linked, root)
    %{state | linked: linked}
  end

  # Pages in the order of their paths, each moved file claimed as it is found, so a file
  # two vanished files could be is taken by one page only. Says whether a page's path, or
  # one it moved to, goes through a link.
  defp follow_project(state, project_id) do
    case root(project_id) do
      {:ok, root} -> follow_project(state, project_id, root)
      _ -> false
    end
  end

  defp follow_project(state, project_id, root) do
    top = real(root)

    linked =
      Enum.sort_by(linked(state, project_id), fn {_, _, _, page} -> page["file"]["path"] end)

    taken = MapSet.new(linked, fn {_, _, _, page} -> page["file"]["path"] end)

    {live, idle} =
      Enum.split_with(linked, fn {_, space, type, page} -> live?(space, type, page) end)

    {_taken, links} =
      for {space_id, _, type, page} <- live, reduce: {taken, false} do
        {taken, links} ->
          file = page["file"]
          located = at(top, file["path"])
          links = links or through?(top, file["path"], located)

          case with({:ok, path} <- located, do: changed(type, page, path)) do
            changed when is_boolean(changed) ->
              if changed, do: follow_entity(space_id, type, page, nil)
              {taken, links}

            {:error, reason} when reason in @gone ->
              path = moved(root, type, file, taken)
              follow_entity(space_id, type, page, path)

              if path,
                do: {MapSet.put(taken, path), links or through?(top, path)},
                else: {taken, links}

            # Not readable for now, or no longer such a file: the page stays as it is until
            # it is.
            _ ->
              {taken, links}
          end
      end

    links or Enum.any?(idle, fn {_, _, _, page} -> through?(top, page["file"]["path"]) end)
  end

  # Whether what is at `path` is not what the page or image last took from its file.
  defp changed("image", image, path) do
    with {:ok, bytes, _} <- picture(path),
         do: image["file"]["missing"] or not kept?(image, bytes)
  end

  defp changed(_type, page, path), do: with({:ok, text} <- text(path), do: stale?(page, text))

  defp stale?(entity, bytes),
    do: hash(bytes) != entity["file"]["hash"] or entity["file"]["missing"]

  # Whether the MC has `bytes` as the image's already.
  defp kept?(image, bytes),
    do: hash(bytes) == image["file"]["hash"] and ImageFile.existing(image["id"]) != nil

  defp follow_entity(_space_id, "image", image, path), do: follow_image(image, path)

  defp follow_entity(space_id, type, page, path),
    do: Space.transact(space_id, &sync(&1, {type, page["id"]}, path))

  # The image as its file is now, at `moved` if it went there. Its bytes are kept before the
  # Space says so, so what is cut short is done again when the files are next followed.
  defp follow_image(image, moved \\ nil) do
    file = if moved, do: %{image["file"] | "path" => moved}, else: image["file"]

    case with({:ok, path} <- locate(file), do: picture(path)) do
      {:ok, bytes, info} ->
        with :ok <- if(kept?(image, bytes), do: :ok, else: ImageFile.put(image["id"], bytes)),
             do: put_image(image, taken_image(file, bytes, info))

      {:error, reason} when reason in @gone ->
        put_image(image, %{"file" => Map.put(file, "missing", true)})

      {:error, reason, message} ->
        {:error, reason, not_taken(file, message)}

      {:error, reason} ->
        unavailable("image", file, "read", reason)
    end
  end

  defp put_image(%{"id" => id, "spaceId" => space_id}, fields) do
    with {:error, :not_found, _} = deleted <-
           Space.transact(space_id, &Images.follow(&1, id, fields)) do
      ImageFile.remove(id)
      deleted
    end
  end

  defp taken_image(file, bytes, info) do
    %{
      "name" => Path.basename(file["path"]),
      "mimeType" => info.mime_type,
      "sizeBytes" => info.size_bytes,
      "width" => info.width,
      "height" => info.height,
      "file" =>
        Map.merge(file, %{
          "hash" => hash(bytes),
          "size" => byte_size(bytes),
          "missing" => false
        })
    }
  end

  defp not_taken(file, message), do: "#{file["path"]} cannot be shown. #{message}"

  # Where the file went, when exactly one Space file of its kind no page has is it as it was: of two
  # copies of a template, or two empty files, neither is the page's file.
  defp moved(_root, _kind, %{"missing" => true}, _taken), do: nil

  defp moved(root, kind, file, taken) do
    with {:ok, _, entries} <- ProjectFile.spaces(root),
         [path] <-
           Enum.filter(Workspace.files(root), fn path ->
             not MapSet.member?(taken, path) and ProjectFile.space_kind(entries, path) == kind and
               same?(Path.join(root, path), file)
           end) do
      path
    else
      _ -> nil
    end
  end

  # A path a project's listing gave, under its root.
  # sobelow_skip ["Traversal.FileModule"]
  defp same?(path, %{"size" => size, "hash" => digest}) do
    with {:ok, %{size: ^size}} <- File.stat(path),
         {:ok, text} <- File.read(path) do
      hash(text) == digest
    else
      _ -> false
    end
  end

  defp opened(state, project_id, relative, author, only) do
    with {:ok, root} <- project(project_id),
         {:ok, relative} <- inside(root, relative),
         {:ok, kind} <- space_file(root, relative, only) do
      {same, others} =
        state
        |> linked(project_id)
        |> Enum.filter(fn {_, _, _, entity} -> entity["file"]["path"] == relative end)
        |> Enum.split_with(fn {_, _, type, _} -> type == kind end)

      reply =
        case same do
          [{_, _, _, entity} | _] -> reopened(kind, entity, author)
          [] -> create(kind, project_id, root, relative, author)
        end

      # The project says the file is another kind now: what it was goes to the trash, so
      # one file is behind one of them.
      with {:ok, _} <- reply,
           do: for({_, _, type, %{"trashedAt" => nil} = was} <- others, do: trash(type, was))

      reply
    end
  end

  defp trash("page", page), do: Space.trash_page(page["spaceId"], page["id"])
  defp trash("deck", deck), do: Space.trash_deck(deck["spaceId"], deck["id"])
  defp trash("image", image), do: Space.trash_image(image["spaceId"], image["id"])

  defp project(id) do
    with {:error, :no_project} <- root(id),
         do: {:error, :not_found, "There is no project #{id} on this MC."}
  end

  # The path in the project, where a link it is leads as well.
  defp inside(root, relative) when is_binary(relative) do
    full = Path.expand(relative, root)

    if String.starts_with?(full, root <> "/") and locate(root, relative) != {:error, :outside},
      do: {:ok, Path.relative_to(full, root)},
      else: {:error, :invalid, "#{relative} is not in the project."}
  end

  defp inside(_root, _relative), do: {:error, :invalid, "relativePath is required."}

  defp space_file(root, relative, only) do
    with {:ok, _, entries} <- ProjectFile.spaces(root),
         kind when kind != nil <- ProjectFile.space_kind(entries, relative) do
      if only in [nil, kind],
        do: {:ok, kind},
        else:
          {:error, :not_space_file,
           "#{relative} opens as #{@names[kind]}, not as #{@names[only]}."}
    else
      _ -> {:error, :not_space_file, "#{relative} is not one of the project's Space files."}
    end
  end

  # What the file already is, back from the trash and up to date.
  defp reopened(kind, %{"spaceId" => space_id} = entity, author) do
    with {:ok, _} <- restored(kind, entity, author),
         {:ok, entity} <- synced(kind, entity, author),
         do: {:ok, reply(kind, space_id, entity, false)}
  end

  defp restored("page", %{"trashedAt" => at} = page, author) when at != nil,
    do: Space.restore_page(page["spaceId"], page["id"], author)

  defp restored("deck", %{"trashedAt" => at} = deck, _author) when at != nil,
    do: Space.restore_deck(deck["spaceId"], deck["id"])

  defp restored("image", %{"trashedAt" => at} = image, _author) when at != nil,
    do: Space.restore_image(image["spaceId"], image["id"])

  defp restored(_kind, entity, _author), do: {:ok, entity}

  defp synced("image", image, _author), do: follow_image(image)

  defp synced(kind, entity, author),
    do: Space.transact(entity["spaceId"], [author: author], &sync(&1, {kind, entity["id"]}))

  defp create(kind, project_id, root, relative, author) do
    file = %{"projectId" => project_id, "path" => relative, "missing" => false}

    with {:ok, contents} <- read_new(kind, root, relative),
         {:ok, %{"id" => space_id}} <- Space.project_space(project_id, title(project_id)),
         {:ok, entity} <- made(kind, space_id, file, contents, author),
         do: {:ok, reply(kind, space_id, entity, true)}
  end

  defp reply(kind, space_id, entity, created),
    do: %{"spaceId" => space_id, "kind" => kind, kind => entity, "created" => created}

  defp read_new(kind, root, relative) do
    read = if kind == "image", do: &picture/1, else: &text/1

    case with({:ok, path} <- locate(root, relative), do: read.(path)) do
      {:ok, text} ->
        {:ok, text}

      {:ok, bytes, info} ->
        {:ok, {bytes, info}}

      {:error, reason} when reason in @gone ->
        {:error, :not_found, "There is no file #{relative} in the project."}

      {:error, reason} ->
        {:error, :unavailable, "#{relative} could not be read: #{why(reason)}."}

      {:error, reason, message} ->
        {:error, reason, not_taken(%{"path" => relative}, message)}
    end
  end

  # An image's bytes are kept before the Space has it, and go if it does not take it.
  defp made("image", space_id, file, {bytes, info}, _author) do
    id = HalC2.Environment.uuid4()
    extra = taken_image(file, bytes, info) |> Map.take(["file"])

    with :ok <- ImageFile.put(id, bytes),
         {:error, _, _} = refused <-
           Space.transact(
             space_id,
             &Images.add(&1, space_id, id, Path.basename(file["path"]), info, extra, @author)
           ) do
      ImageFile.remove(id)
      refused
    end
  end

  defp made(kind, space_id, file, text, author) do
    file =
      Map.merge(file, %{
        "hash" => hash(text),
        "size" => byte_size(text),
        "unwritten" => false,
        "conflictAt" => nil
      })

    Space.transact(space_id, [author: author], fn state ->
      if kind == "deck",
        do: DeckFile.create(state, space_id, file, text),
        else: page(state, space_id, file, text)
    end)
  end

  defp title(project_id) do
    case HalC2.Shell.row(node(), project_id) do
      {"project", %{"title" => title}} when is_binary(title) and title != "" -> title
      _ -> project_id
    end
  end

  defp page(state, space_id, file, text) do
    {heading, specs} = Markdown.parse(text)
    title = nonblank(heading) || untitled(file["path"])

    with {page_changes, {:ok, page}} <-
           Pages.create(state, space_id, title, nil, %{"file" => file}),
         state = Space.with_changes(state, page_changes),
         {block_changes, {:ok, _}} <-
           Blocks.insert_all(
             state,
             page["id"],
             Enum.map(specs, &Space.links(state, &1)),
             :last,
             @author
           ) do
      {page_changes ++ block_changes, {:ok, page}}
    end
  end
end
