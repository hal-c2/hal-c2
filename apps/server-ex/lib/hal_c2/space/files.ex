defmodule HalC2.Space.Files do
  @moduledoc """
  Pages that are project files (`features/space/project-files.feature`). Such a page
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
      and says so, and the edit it lost is a version in its history. A file that can't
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
  alias HalC2.Space.{Blocks, Markdown, Merge, Pages}

  @author %{"type" => "file"}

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
  The page of the project file `relative`, made in the project's Space when there is
  none, or the page it already is (brought back from the trash). Replies with the
  project's Space, the page and whether it is new. `author`, an agent's
  (`HalC2.Space.agent/2`), is who the page triggers hear made, restored or updated the
  page, so a flow knows its own open; nil leaves it the file's.
  """
  def open(project_id, relative, author \\ nil),
    do: GenServer.call(__MODULE__, {:open, project_id, relative, author}, 30_000)

  @doc """
  The project's Space files: which entries say so (`"default"`, `"project"` or
  `"invalid"`, which counts none), each file with its page, if it has one, the
  project's Space (`spaceId`, nil before a file was opened), and apart from the files,
  which can all be opened, the `missing` ones: those a page still is.
  """
  def list(project_id), do: GenServer.call(__MODULE__, {:list, project_id}, 30_000)

  @doc """
  Proposes a `spaces` section from the project's files and writes it, unless someone
  wrote one already (`replace` writes over it). The status is `"written"`, `"current"`
  when the section already is the proposal, `"kept"` or `"empty"` when there is no
  Markdown to propose; the entries are the proposal.
  """
  def scan(project_id, replace \\ false) do
    with {:ok, root} <- project(project_id) do
      proposal = ProjectFile.propose_spaces(Workspace.files(root))

      status =
        case ProjectFile.spaces(root) do
          _ when proposal == [] -> "empty"
          {:ok, :project, ^proposal} -> "current"
          {:ok, :default, _} -> "write"
          _ when replace == true -> "write"
          _ -> "kept"
        end

      with "write" <- status,
           :ok <- ProjectFile.put_spaces(root, proposal) do
        Workspace.invalidate(root)
        {:ok, %{"status" => "written", "entries" => proposal}}
      else
        {:error, reason} ->
          {:error, :invalid,
           "hal-c2.json could not be written: #{HalC2.FileSave.format_error(reason)}"}

        status ->
          {:ok, %{"status" => status, "entries" => proposal}}
      end
    end
  end

  @doc "How many times the files under `root` were followed: what `await/2` waits past."
  def generation(root), do: GenServer.call(__MODULE__, {:generation, Path.expand(root)})

  @doc "Replies once the files under `root` were followed after `generation/1` gave `seen`."
  def await(root, seen),
    do: GenServer.call(__MODULE__, {:await, Path.expand(root), seen}, 30_000)

  @doc "Replies once the server has followed what changed while the MC was stopped."
  def drain, do: GenServer.call(__MODULE__, :drain, 30_000)

  # --- commands, decided in a Space's stream ----------------------------------------

  @doc "Reads the page's file again, taking what changed. Replies with the page."
  def sync(state, page_id, path \\ nil) do
    with {:ok, page} <- Pages.fetch_live(state, page_id),
         {:ok, file} <- file(page) do
      moved = if path, do: put_in(page, ["file", "path"], path), else: page

      case read(moved) do
        {:ok, text} ->
          if path == nil and not file["missing"] and hash(text) == file["hash"],
            do: {[], {:ok, page}},
            else: take(state, page, moved, text, nil)

        {:error, reason} when reason in @gone ->
          gone(page, moved, false)

        {:error, reason} ->
          unavailable(file, "read", reason)
      end
    end
    |> Pages.refused()
  end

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
  What follows `changes` to file pages in the same step: their files written, or their
  files taken where they changed first. A page whose `file` the changes themselves set
  (opened, synced, moved or unlinked) is left as they have it. Refuses the changes when
  an edited page's file can't be read or written.
  """
  def follow(state, changes) do
    next = Space.with_changes(state, changes)

    changes
    |> Enum.flat_map(&page_of(state, &1))
    |> Enum.uniq()
    |> Enum.reduce_while([], fn id, acc ->
      case follow_page(state, next, id) do
        {:error, _, _} = refused -> {:halt, refused}
        more -> {:cont, acc ++ more}
      end
    end)
  end

  defp page_of(_state, {"page", id, _patch}), do: [id]

  defp page_of(state, {"block", id, patch}) do
    case get_in(patch, ["s", "pageId"]) || (StreamState.get(state, "block")[id] || %{})["pageId"] do
      nil -> []
      page_id -> [page_id]
    end
  end

  defp page_of(_state, _change), do: []

  defp follow_page(state, next, id) do
    before = Pages.get(state, id)
    page = Pages.get(next, id)

    cond do
      page == nil or page["file"] == nil ->
        []

      before == nil or before["file"] != page["file"] ->
        []

      not Pages.live?(next, page) ->
        []

      true ->
        follow_file(state, before, next, page, content(state, before) != content(next, page))
    end
  end

  # `state` and `before` are the Space and the page before the changes, `next` and
  # `page` after them.
  defp follow_file(state, before, next, page, edited) do
    file = page["file"]

    case read(page) do
      {:ok, text} ->
        cond do
          file["missing"] ->
            {changes, _} = take(next, page, page, text, if(edited, do: now()))
            changes

          hash(text) != file["hash"] and edited ->
            merge(state, before, next, page, text)

          hash(text) != file["hash"] ->
            {changes, _} = take(next, page, page, text, nil)
            changes

          edited ->
            write(next, page, text)

          true ->
            []
        end

      {:error, reason} when reason in @gone ->
        {changes, _} = gone(page, page, edited)
        changes

      {:error, reason} when edited ->
        unavailable(file, "read", reason)

      {:error, _} ->
        []
    end
  end

  # The page was edited while its file changed under it: the edit and the file's change
  # merge from the page as it last matched the file, which must write as exactly what
  # was last read or written there. The page takes the merge, which is written to the
  # file. Otherwise the file wins over the edit.
  defp merge(state, before, next, page, text) do
    base = markdown(state, before, text)

    with true <- hash(base) == page["file"]["hash"],
         {:ok, merged} <- Merge.merge_document(base, markdown(next, page, text), text),
         :ok <- if(merged == text, do: :ok, else: put(page, merged)) do
      settled = put_in(page, ["file", "conflictAt"], nil)
      {changes, _} = take(next, page, settled, merged, nil)
      changes
    else
      {:error, reason} ->
        unavailable(page["file"], "written", reason)

      _ ->
        {changes, _} = take(next, page, page, text, now())
        changes
    end
  end

  # What the page holds, as it is compared with the file.
  defp content(state, page),
    do: {page["title"], Enum.map(Blocks.of_page(state, page["id"]), &key/1)}

  # The page written to its file, keeping how the file ends its lines and itself. The
  # folder's listing is as it was and the page has the file's new hash, so the folder is
  # not followed; only another page that is the same file through a link is told.
  defp write(state, page, original) do
    file = page["file"]
    text = markdown(state, page, original)

    with false <- text == original,
         :ok <- put(page, text) do
      next = Map.merge(file, %{"hash" => hash(text), "size" => byte_size(text)})
      [{"page", page["id"], Patch.diff(page, %{page | "file" => %{next | "conflictAt" => nil}})}]
    else
      true -> []
      {:error, reason} -> unavailable(file, "written", reason)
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

  defp unavailable(file, done, reason) do
    {:error, :unavailable,
     "#{file["path"]} could not be #{done}: #{HalC2.FileSave.format_error(reason)}. The page is as it was."}
  end

  defp markdown(state, page, original) do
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
  # blocks it reads as, the blocks that read the same kept with their comments, and
  # those that changed changed in place. `conflict` is when the file won over an edit.
  defp take(state, before, page, text, conflict) do
    file = page["file"]
    # What the page was edited to while its file was gone, the file wins over as well.
    conflict = conflict || if(file["unwritten"], do: now())
    {heading, specs} = Markdown.parse(text)
    title = nonblank(heading) || untitled(file["path"])

    specs =
      Enum.map(specs, fn spec ->
        spec = Space.links(state, spec)
        Map.put(spec, "text", Blocks.text(state, spec))
      end)

    blocks = Blocks.of_page(state, page["id"])
    # Bounded: a page rewritten throughout takes the file's blocks in place, in order.
    diff = Merge.diff(Enum.map(blocks, &key/1), Enum.map(specs, &key/1))
    block_changes = edits(state, page["id"], diff, blocks, specs)

    fields = %{
      "hash" => hash(text),
      "size" => byte_size(text),
      "missing" => false,
      "unwritten" => false
    }

    fields = if conflict, do: Map.put(fields, "conflictAt", conflict), else: fields
    next = %{page | "title" => title, "file" => Map.merge(file, fields)}

    next =
      if next["title"] != before["title"] or block_changes != [],
        do: %{next | "updatedAt" => now()},
        else: next

    page_changes =
      case Patch.diff(before, next) do
        :unchanged -> []
        patch -> [{"page", page["id"], patch}]
      end

    {page_changes ++ block_changes, {:ok, next}}
  end

  # The file is gone: the page stays as it is and says so, and whether it was `edited`
  # since, which the file wins over should it come back.
  defp gone(before, page, edited) do
    next = put_in(page, ["file", "missing"], true)
    next = if edited, do: put_in(next, ["file", "unwritten"], true), else: next

    case Patch.diff(before, next) do
      :unchanged -> {[], {:ok, before}}
      patch -> {[{"page", page["id"], patch}], {:ok, next}}
    end
  end

  # Each run of differences: blocks paired with what the file has in their place are
  # changed in place, those left over go and what is left of the file comes after.
  defp edits(state, page_id, diff, blocks, specs) do
    {changes, _, _, anchor, pending} =
      Enum.reduce(diff, {[], blocks, specs, nil, {[], []}}, fn
        {:eq, keys}, {acc, blocks, specs, anchor, pending} ->
          acc = acc ++ settle(state, page_id, pending, anchor)
          {kept, blocks} = Enum.split(blocks, length(keys))
          {acc, blocks, Enum.drop(specs, length(keys)), List.last(kept)["id"], {[], []}}

        {:del, keys}, {acc, blocks, specs, anchor, {dels, ins}} ->
          {gone, blocks} = Enum.split(blocks, length(keys))
          {acc, blocks, specs, anchor, {dels ++ gone, ins}}

        {:ins, keys}, {acc, blocks, specs, anchor, {dels, ins}} ->
          {added, specs} = Enum.split(specs, length(keys))
          {acc, blocks, specs, anchor, {dels, ins ++ added}}
      end)

    changes ++ settle(state, page_id, pending, anchor)
  end

  # What a block read from the file holds beyond its kind and text, taken whole into the
  # block it replaces.
  @spec_fields Blocks.extras()

  defp settle(_state, _page_id, {[], []}, _anchor), do: []

  defp settle(state, page_id, {dels, ins}, anchor) do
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
    with {:ok, path} <- locate(file), do: File.read(path)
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

  defp untitled(path), do: Path.basename(path, Path.extname(path))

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

  # Every page that is a file, and what its file did while the MC was stopped. A file's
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
          page <- StreamState.list(Streams.state(Space.stream_id(space["id"])), "page"),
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
        {space_id, space, page} <- linked(state, project_id),
        Pages.live?(space, page),
        under(top, page["file"]["path"]) == {:ok, path},
        {:ok, text} <- [File.read(path)],
        hash(text) != page["file"]["hash"] or page["file"]["missing"],
        do: Space.transact(space_id, &sync(&1, page["id"]))

    {:noreply, state}
  end

  # An open sent before an in-place upgrade (OTP release_handler), still queued when
  # this server resumes on the new code, names no author: the file's, as it was.
  @impl true
  def handle_call({:open, project_id, relative}, from, state),
    do: handle_call({:open, project_id, relative, nil}, from, state)

  def handle_call({:open, project_id, relative, author}, _from, state) do
    case opened(state, project_id, relative, author) do
      {:ok, %{"spaceId" => s, "page" => page}} = reply ->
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

        pages =
          for {space_id, _space, page} <- linked, into: %{} do
            {page["file"]["path"],
             %{"spaceId" => space_id, "pageId" => page["id"], "title" => page["title"]}}
          end

        missing =
          for {_, space, %{"file" => %{"path" => path}} = page} <- linked,
              Pages.live?(space, page) and not there?(root, path),
              do: %{"relativePath" => path, "kind" => "page", "page" => pages[path]}

        missing = Enum.sort_by(missing, & &1["relativePath"])

        files =
          for path <- Enum.sort(Workspace.files(root)) -- Enum.map(missing, & &1["relativePath"]),
              kind = ProjectFile.space_kind(entries, path),
              kind != nil,
              do: %{"relativePath" => path, "kind" => kind, "page" => pages[path]}

        {:ok,
         %{
           "config" => config,
           "files" => files,
           "missing" => missing,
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

  defp learn(pages, project_id, space_id, page_id),
    do:
      Map.update(
        pages,
        project_id,
        MapSet.new([{space_id, page_id}]),
        &MapSet.put(&1, {space_id, page_id})
      )

  # The pages of the project's files, as the Spaces have them now.
  # Each Space's state is read once, however many of its pages are files.
  defp linked(state, project_id) do
    by_space = Enum.group_by(Map.get(state.pages, project_id, []), &elem(&1, 0), &elem(&1, 1))

    for {space_id, page_ids} <- by_space,
        {:ok, space} <- [Space.state(space_id)],
        page_id <- page_ids,
        %{"file" => %{"projectId" => ^project_id}} = page <- [Pages.get(space, page_id)],
        do: {space_id, space, page}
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
      Enum.sort_by(linked(state, project_id), fn {_, _, page} -> page["file"]["path"] end)

    taken = MapSet.new(linked, fn {_, _, page} -> page["file"]["path"] end)
    {live, idle} = Enum.split_with(linked, fn {_, space, page} -> Pages.live?(space, page) end)

    {_taken, links} =
      for {space_id, _, page} <- live, reduce: {taken, false} do
        {taken, links} ->
          file = page["file"]
          located = at(top, file["path"])
          links = links or through?(top, file["path"], located)

          case with({:ok, path} <- located, do: File.read(path)) do
            {:ok, text} ->
              if hash(text) != file["hash"] or file["missing"],
                do: Space.transact(space_id, &sync(&1, page["id"]))

              {taken, links}

            {:error, reason} when reason in @gone ->
              path = moved(root, file, taken)
              Space.transact(space_id, &sync(&1, page["id"], path))

              if path,
                do: {MapSet.put(taken, path), links or through?(top, path)},
                else: {taken, links}

            # Not readable for now: the page stays as it is until it is.
            {:error, _} ->
              {taken, links}
          end
      end

    links or Enum.any?(idle, fn {_, _, page} -> through?(top, page["file"]["path"]) end)
  end

  # Where the file went, when exactly one Space file no page has is it as it was: of two
  # copies of a template, or two empty files, neither is the page's file.
  defp moved(_root, %{"missing" => true}, _taken), do: nil

  defp moved(root, file, taken) do
    with {:ok, _, entries} <- ProjectFile.spaces(root),
         [path] <-
           Enum.filter(Workspace.files(root), fn path ->
             not MapSet.member?(taken, path) and ProjectFile.space_kind(entries, path) != nil and
               same?(Path.join(root, path), file)
           end) do
      path
    else
      _ -> nil
    end
  end

  defp same?(path, %{"size" => size, "hash" => digest}) do
    with {:ok, %{size: ^size}} <- File.stat(path),
         {:ok, text} <- File.read(path) do
      hash(text) == digest
    else
      _ -> false
    end
  end

  defp opened(state, project_id, relative, author) do
    with {:ok, root} <- project(project_id),
         {:ok, relative} <- inside(root, relative),
         :ok <- space_file(root, relative) do
      case Enum.find(linked(state, project_id), fn {_, _, page} ->
             page["file"]["path"] == relative
           end) do
        {s, _space, page} -> reopened(s, page, author)
        nil -> create(project_id, root, relative, author)
      end
    end
  end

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

  defp space_file(root, relative) do
    with {:ok, _, entries} <- ProjectFile.spaces(root),
         kind when kind != nil <- ProjectFile.space_kind(entries, relative) do
      :ok
    else
      _ -> {:error, :not_space_file, "#{relative} is not one of the project's Space files."}
    end
  end

  # The page the file already is, back from the trash and up to date.
  defp reopened(space_id, page, author) do
    with {:ok, _} <-
           if(page["trashedAt"],
             do: Space.restore_page(space_id, page["id"], author),
             else: {:ok, page}
           ),
         {:ok, page} <- Space.transact(space_id, [author: author], &sync(&1, page["id"])),
         do: {:ok, %{"spaceId" => space_id, "page" => page, "created" => false}}
  end

  defp create(project_id, root, relative, author) do
    with {:ok, text} <- read_new(root, relative),
         {:ok, %{"id" => space_id}} <- Space.project_space(project_id, title(project_id)),
         {:ok, page} <-
           Space.transact(
             space_id,
             [author: author],
             &created(&1, space_id, project_id, relative, text)
           ),
         do: {:ok, %{"spaceId" => space_id, "page" => page, "created" => true}}
  end

  defp read_new(root, relative) do
    case with({:ok, path} <- locate(root, relative), do: File.read(path)) do
      {:ok, text} -> {:ok, text}
      {:error, _} -> {:error, :not_found, "There is no file #{relative} in the project."}
    end
  end

  defp title(project_id) do
    case HalC2.Shell.row(node(), project_id) do
      {"project", %{"title" => title}} when is_binary(title) and title != "" -> title
      _ -> project_id
    end
  end

  defp created(state, space_id, project_id, relative, text) do
    {heading, specs} = Markdown.parse(text)

    file = %{
      "projectId" => project_id,
      "path" => relative,
      "hash" => hash(text),
      "size" => byte_size(text),
      "missing" => false,
      "unwritten" => false,
      "conflictAt" => nil
    }

    title = nonblank(heading) || untitled(relative)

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
