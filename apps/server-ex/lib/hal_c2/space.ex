defmodule HalC2.Space do
  @moduledoc """
  Spaces: Pages that people and agents write together, and slide decks
  (`features/space/`).

  The `spaces` stream indexes the Spaces, one `space` entity each, and each Space's
  own `space:<id>` stream holds its `page`, `block`, `comment`, `image`, `site`, `deck`, `slide`,
  `pageAgent` and `deckAgent` entities. A project's files are pages in the project's own Space, a
  `projectSpace` entity in the index carrying its `projectId` (`project_space/2`): the
  project's, not the user's, so `list/0` and the clients' Space lists leave it out.
  Every change is a `HalC2.Streams.transact/3` on one of them, so the
  event log is the only record and clients follow both streams through the stream shape.
  The decisions live in `HalC2.Space.Pages`, `HalC2.Space.Blocks`, `HalC2.Space.Images`,
  `HalC2.Space.Sites` and `HalC2.Space.Decks`.

  An image's bytes are the one thing not in the log: they are a file
  (`HalC2.Space.ImageFile`), written before the entity that names it and removed after
  the entity is gone, so no entity names a missing file. A crash between the two can
  only leave an unnamed file behind.

  Replies are `{:ok, value}` or `{:error, reason, message}`; an author is
  `%{"type" => "user"}` or `%{"type" => "agent", "threadId" => id}`.
  """

  alias HalC2.Orchestration.Entities
  alias HalC2.{Patch, StreamState, Streams}

  alias HalC2.Space.{
    Blocks,
    Chart,
    Decks,
    Files,
    History,
    ImageFile,
    ImageGeneration,
    Images,
    Links,
    Markdown,
    PageAgent,
    Pages,
    Search,
    Sites,
    Visualize
  }

  @index "spaces"

  @doc "The stream that lists the Spaces."
  def index, do: @index

  @doc "The stream of the Space `id`."
  def stream_id(id), do: "space:" <> id

  @user %{"type" => "user"}

  @doc "The author of an edit the user makes."
  def user, do: @user

  @doc "The author of an edit the agent of `thread_id` makes."
  def agent(thread_id), do: %{"type" => "agent", "threadId" => thread_id}

  @doc "The author of an edit the agent of `thread_id` makes during `run_id`."
  def agent(thread_id, run_id) when is_binary(run_id) and run_id != "",
    do: %{"type" => "agent", "threadId" => thread_id, "runId" => run_id}

  def agent(thread_id, _run_id), do: agent(thread_id)

  # --- Spaces -------------------------------------------------------------------------

  @doc """
  The Spaces in the order they were made; Personal first, made when there are none.
  That one write is accepted from read-only callers (`space.list`, `hal_c2_page_list`):
  it makes the Space any first look would find.
  """
  def list do
    Streams.transact(@index, :space, fn state ->
      {changes, spaces} = seeded(state)
      {changes, {:ok, spaces}}
    end)
  end

  def create(name) do
    with {:ok, name} <- name(name) do
      space = new_space(name)

      Streams.transact(@index, :space, fn state ->
        {changes, _} = seeded(state)
        {changes ++ [{"space", space["id"], Patch.diff(nil, space)}], {:ok, space}}
      end)
    end
  end

  # The Spaces of the index, with the change that makes Personal when there are none:
  # whoever looks first, by listing or by making a Space, finds Personal there.
  defp seeded(state) do
    case StreamState.list(state, "space") do
      [] ->
        space = new_space("Personal")
        {[{"space", space["id"], Patch.diff(nil, space)}], [space]}

      spaces ->
        {[], spaces}
    end
  end

  def rename(id, name) do
    with {:ok, name} <- name(name) do
      Streams.transact(@index, :space, fn state ->
        case StreamState.get(state, "space")[id] do
          nil ->
            {[], no_space(id)}

          %{"name" => ^name} = space ->
            {[], {:ok, space}}

          space ->
            next = %{space | "name" => name, "updatedAt" => Entities.now()}
            {[{"space", id, Patch.diff(space, next)}], {:ok, next}}
        end
      end)
    end
  end

  @doc "Deletes a Space with no pages, decks or images, in the trash or out of it."
  def delete(id) do
    # Decided in the Space's stream, so nothing can be made in it meanwhile.
    Streams.transact(stream_id(id), :space, fn state ->
      if Enum.all?(~w(page deck image), &(StreamState.get(state, &1) == %{})) do
        reply =
          Streams.transact(@index, :space, fn index ->
            if StreamState.get(index, "space")[id],
              do: {[{"space", id, Patch.delete()}], {:ok, id}},
              else: {[], no_space(id)}
          end)

        {[], reply}
      else
        {[], {:error, :not_empty, "Empty the Space, trash included, before deleting it."}}
      end
    end)
  end

  @doc """
  The Space the project's files are pages in, made the first time one is opened and
  named after the project. It is in the index as a `projectSpace`, so it is no Space of
  the user's: it is never listed, renamed or deleted as one, and never counts for Personal.
  """
  def project_space(project_id, name) when is_binary(project_id) do
    Streams.transact(@index, :space, fn state ->
      case project_space_of(state, project_id) do
        nil ->
          space = Map.put(new_space(name), "projectId", project_id)
          {[{"projectSpace", space["id"], Patch.diff(nil, space)}], {:ok, space}}

        space ->
          {[], {:ok, space}}
      end
    end)
  end

  @doc "The id of the project's Space, or nil before any of its files was opened."
  def project_space_id(project_id) do
    case project_space_of(Streams.state(@index), project_id) do
      %{"id" => id} -> id
      nil -> nil
    end
  end

  defp project_space_of(state, project_id),
    do: Enum.find(StreamState.list(state, "projectSpace"), &(&1["projectId"] == project_id))

  @doc "Every Space's id, the user's and the projects', for what follows each of their pages."
  def ids do
    state = Streams.state(@index)
    for kind <- ~w(space projectSpace), space <- StreamState.list(state, kind), do: space["id"]
  end

  @doc "The name of the Space `id`, the user's or a project's."
  def name_of(id), do: (index_entry(id) || %{})["name"]

  defp index_entry(id),
    do: Streams.get(@index, "space", id) || Streams.get(@index, "projectSpace", id)

  defp new_space(name) do
    at = Entities.now()
    %{"id" => HalC2.Environment.uuid4(), "name" => name, "createdAt" => at, "updatedAt" => at}
  end

  defp name(name) when is_binary(name) do
    case String.trim(name) do
      "" -> {:error, :invalid, "A Space needs a name."}
      name -> {:ok, name}
    end
  end

  defp name(_), do: {:error, :invalid, "A Space needs a name."}

  defp no_space(id), do: {:error, :not_found, "There is no Space #{id}."}

  # --- pages, blocks and comments -----------------------------------------------------

  @doc """
  Decides `fun.(state)` in the Space's stream, refusing a Space that does not exist.
  `fun` returns `{changes, reply}`, as `HalC2.Space.Pages` commands do.
  """
  def transact(space_id, fun), do: transact(space_id, [], fun)

  @doc """
  Like `transact/2`, with options for post-commit notifications (such as `flow_id:`
  from `HalC2.Flows.Nodes.PageWrite` so `trigger.page` can tell flow writes apart, or
  `author:`, who the change is, when that is not who its blocks say last wrote them). With
  `tell: true` an edit a project's file won over replies `{:ok, result, :file_won}`: the
  result is as it was asked for, and none of it is in the Space.
  """
  def transact(space_id, opts, fun) when is_binary(space_id) and is_list(opts) do
    {reply, {events, gone, pictures}} =
      Streams.transact(stream_id(space_id), :space, fn state ->
        # The index is asked from inside the Space's stream: a delete decides there too.
        if index_entry(space_id) do
          {changes, reply} = fun.(state) |> and_files(state, opts[:tell]) |> and_sites(state)
          events = page_events(space_id, state, changes, opts)
          {changes, {reply, {events, gone(changes), dropped(state, changes)}}}
        else
          {[], {no_space(space_id), {[], [], []}}}
        end
      end)

    if gone != [], do: HalC2.Space.Presence.blocks_gone(space_id, gone)
    Sites.remove_pictures(pictures)

    # The page triggers armed as the change commits are the ones it may start, however
    # long the flows take to hear it.
    with [_ | _] <- events,
         [_ | _] = armed <- HalC2.Flows.Live.activations(:page) do
      HalC2.Streams.Tasks.start(fn ->
        Enum.each(events, &HalC2.Flows.page_event(&1, armed: armed))
      end)
    end

    reply
  end

  def transact(_space_id, _opts, _fun), do: {:error, :invalid, "spaceId is required."}

  # The blocks `changes` delete.
  defp gone(changes) do
    deleted = Patch.delete()

    for change <- changes,
        elem(change, 0) == "block",
        elem(change, 2) == deleted,
        do: elem(change, 1)
  end

  # The pictures of sites that come down or are published anew with `changes`.
  defp dropped(state, changes) do
    if Sites.published?(changes),
      do: Sites.dropped(state, with_changes(state, changes), changes),
      else: []
  end

  @page_block_content ~w(kind text checked linkedPageId imageId url level table language fence info depth indent marker start alert label gap chart order)

  defp page_events(_space_id, _state, [], _opts), do: []

  defp page_events(space_id, state, changes, opts) do
    armed =
      :page
      |> HalC2.Flows.Live.armed()
      |> Enum.filter(fn {_flow_id, _node_id, config} ->
        HalC2.Flows.Nodes.Page.matches_space?(config, space_id)
      end)

    if armed == [] do
      []
    else
      real =
        Enum.reject(changes, fn
          {_, _, :unchanged} -> true
          {_, _, :unchanged, _} -> true
          _ -> false
        end)

      if real == [] do
        []
      else
        next = with_changes(state, real)
        revision = state.seq + length(real)
        before_pages = StreamState.get(state, "page")
        after_pages = StreamState.get(next, "page")
        before_blocks = StreamState.get(state, "block")
        after_blocks = StreamState.get(next, "block")

        changed_pages =
          Enum.reduce(real, MapSet.new(), fn change, acc ->
            case change_target(change) do
              {"page", id} ->
                MapSet.put(acc, id)

              {"block", id} ->
                page_id = (after_blocks[id] || before_blocks[id] || %{})["pageId"]
                if is_binary(page_id), do: MapSet.put(acc, page_id), else: acc

              _ ->
                acc
            end
          end)

        changed_block_ids =
          Enum.reduce(real, MapSet.new(), fn change, acc ->
            case change_target(change) do
              {"block", id} -> MapSet.put(acc, id)
              _ -> acc
            end
          end)

        candidates =
          for page_id <- Enum.sort(changed_pages),
              kind =
                page_change_kind(
                  before_pages[page_id],
                  after_pages[page_id],
                  before_blocks,
                  after_blocks,
                  changed_block_ids,
                  page_id
                ),
              kind != nil,
              Enum.any?(armed, fn {_flow_id, _node_id, config} ->
                HalC2.Flows.Nodes.Page.matches_scope?(config, space_id, page_id, kind)
              end),
              do: {page_id, kind}

        if candidates == [] do
          []
        else
          blocks_by_page = page_blocks_for(next, candidates)
          flow_id = opts[:flow_id]
          at = Entities.now()
          title_of = fn id -> get_in(after_pages, [id, "title"]) end

          for {page_id, kind} <- candidates do
            page = after_pages[page_id] || before_pages[page_id]

            author =
              opts[:author] ||
                page_change_author(page_id, real, before_blocks, after_blocks, changed_block_ids)

            text =
              if kind == "deleted" do
                ""
              else
                Markdown.export(page, Map.get(blocks_by_page, page_id, []), title_of)
              end

            %{
              "type" => "page.changed",
              "kind" => kind,
              "spaceId" => space_id,
              "pageId" => page_id,
              "title" => page["title"],
              "revision" => revision,
              "text" => text,
              "changedAt" => at
            }
            |> then(&if(is_map(author), do: Map.put(&1, "author", author), else: &1))
            |> then(
              &if(is_binary(flow_id),
                do: Map.merge(&1, %{"originFlowId" => flow_id, "fromFlow" => true}),
                else: &1
              )
            )
          end
        end
      end
    end
  end

  defp page_blocks_for(state, candidates) do
    needed =
      for {page_id, kind} <- candidates, kind != "deleted", into: MapSet.new(), do: page_id

    if MapSet.size(needed) == 0 do
      %{}
    else
      state
      |> StreamState.list("block")
      |> Enum.reduce(%{}, fn block, acc ->
        page_id = block["pageId"]

        if MapSet.member?(needed, page_id),
          do: Map.update(acc, page_id, [block], &[block | &1]),
          else: acc
      end)
      |> Map.new(fn {page_id, blocks} ->
        {page_id, Enum.sort_by(blocks, &{&1["order"], &1["id"]})}
      end)
    end
  end

  defp change_target({kind, id, _patch}), do: {kind, id}
  defp change_target({kind, id, _patch, _meta}), do: {kind, id}
  defp change_target(_), do: nil

  defp page_change_kind(nil, %{} = after_page, _bb, _ab, _ids, _page_id) do
    if after_page["trashedAt"] == nil, do: "created", else: nil
  end

  defp page_change_kind(%{} = before_page, nil, _bb, _ab, _ids, _page_id) do
    if before_page["trashedAt"] == nil, do: "deleted", else: nil
  end

  defp page_change_kind(%{"trashedAt" => nil}, %{"trashedAt" => trashed}, _, _, _, _)
       when not is_nil(trashed),
       do: "deleted"

  defp page_change_kind(%{"trashedAt" => trashed}, %{"trashedAt" => nil}, _, _, _, _)
       when not is_nil(trashed),
       do: "updated"

  defp page_change_kind(%{}, %{"trashedAt" => trashed}, _, _, _, _) when not is_nil(trashed),
    do: nil

  defp page_change_kind(%{"title" => a}, %{"title" => b}, _, _, _, _) when a != b, do: "updated"

  defp page_change_kind(%{}, %{}, before_blocks, after_blocks, ids, page_id) do
    if blocks_changed?(before_blocks, after_blocks, ids, page_id), do: "updated", else: nil
  end

  defp page_change_kind(_before, _after, _bb, _ab, _ids, _page_id), do: nil

  defp blocks_changed?(before_blocks, after_blocks, ids, page_id) do
    Enum.any?(ids, fn id ->
      b = before_blocks[id]
      a = after_blocks[id]
      owner = (a || b || %{})["pageId"]

      owner == page_id and
        case {b, a} do
          {nil, %{}} -> true
          {%{}, nil} -> true
          {%{}, %{}} -> Map.take(b, @page_block_content) != Map.take(a, @page_block_content)
          _ -> false
        end
    end)
  end

  defp page_change_author(page_id, real, before_blocks, after_blocks, ids) do
    stamped =
      real
      |> Enum.reverse()
      |> Enum.find_value(fn
        {"block", id, %{"s" => %{"updatedBy" => %{} = author}}} ->
          if (after_blocks[id] || before_blocks[id] || %{})["pageId"] == page_id, do: author

        {"block", id, %{"s" => %{"updatedBy" => %{} = author}}, _} ->
          if (after_blocks[id] || before_blocks[id] || %{})["pageId"] == page_id, do: author

        {"page", ^page_id, %{"s" => %{"restoring" => %{"by" => %{} = author}}}} ->
          author

        {"page", ^page_id, %{"s" => %{"restoring" => %{"by" => %{} = author}}}, _} ->
          author

        _ ->
          nil
      end)

    stamped ||
      Enum.find_value(ids, fn id ->
        block = after_blocks[id] || before_blocks[id]
        if is_map(block) and block["pageId"] == page_id, do: block["updatedBy"]
      end)
  end

  # A page that is a project file and its file change together, or neither does
  # (`HalC2.Space.Files`).
  defp and_files({changes, reply}, state, tell) do
    case Files.follow(state, changes) do
      {:error, _, _} = refused -> {[], refused}
      {more, true} when tell == true -> {changes ++ more, file_won(reply)}
      {more, _won?} -> {changes ++ more, reply}
    end
  end

  defp file_won({:ok, result}), do: {:ok, result, :file_won}
  defp file_won(refused), do: refused

  # Whatever a command does to pages, their sites follow in the same step.
  defp and_sites({changes, reply}, state) do
    if Sites.affected?(state, changes),
      do: {changes ++ Sites.follow(state, with_changes(state, changes), changes), reply},
      else: {changes, reply}
  end

  @doc "The Space's stream state, for reads."
  def state(space_id) do
    if index_entry(space_id),
      do: {:ok, Streams.state(stream_id(space_id))},
      else: no_space(space_id)
  end

  @doc """
  The page, deck or image of a project's file, in the project's Space
  (`HalC2.Space.Files`); with `only`, a file of that kind.
  """
  def open_file(project_id, relative, author \\ nil, only \\ nil),
    do: Files.open(project_id, relative, author, only)

  def sync_file(space_id, id), do: transact(space_id, &Files.sync(&1, id))

  def create_page(space_id, title, parent_id \\ nil),
    do: transact(space_id, &Pages.create(&1, space_id, title, parent_id))

  def rename_page(space_id, id, title), do: transact(space_id, &Pages.rename(&1, id, title))
  def move_page(space_id, id, parent_id), do: transact(space_id, &Pages.move(&1, id, parent_id))

  def trash_page(space_id, id),
    do: transact(space_id, &Pages.trash(&1, id)) |> settle_schedules(space_id)

  def restore_page(space_id, id, author \\ nil),
    do:
      transact(space_id, [author: author], &Pages.restore(&1, id))
      |> settle_schedules(space_id)

  def delete_page(space_id, id, author \\ @user),
    do: transact(space_id, &Pages.delete(&1, id, author)) |> settle_schedules(space_id)

  # The trash decides whether a page's update runs, and the scheduler is told after the
  # stream's step is over: it writes to this stream, so it cannot be waited on inside one.
  defp settle_schedules({:ok, _} = reply, space_id) do
    :ok = HalC2.ScheduledTasks.reconcile_pages(space_id)
    reply
  end

  defp settle_schedules(refused, _space_id), do: refused

  def insert_block(space_id, page_id, spec, after_id \\ :last, author \\ @user),
    do: transact(space_id, &Blocks.insert(&1, page_id, spec, after_id, author))

  def update_block(space_id, id, text, author \\ @user),
    do: transact(space_id, &Blocks.update_text(&1, id, text, author))

  def set_checked(space_id, id, checked, author \\ @user),
    do: transact(space_id, &Blocks.set_checked(&1, id, checked, author))

  @doc "Changes a block's text, tick, heading level and code language, as `Blocks.edit/4`."
  def edit_block(space_id, id, changes, author \\ @user),
    do: transact(space_id, &Blocks.edit(&1, id, changes, author))

  @doc "Settles a block's conflict with chosen words, as `Blocks.resolve_conflict/4`."
  def resolve_block_conflict(space_id, id, resolution, author \\ @user),
    do: transact(space_id, &Blocks.resolve_conflict(&1, id, resolution, author))

  @doc "Edits a table's cells, rows or columns, as `Blocks.edit_table/5`."
  def edit_table(space_id, id, edit, base \\ nil, author \\ @user),
    do: transact(space_id, &Blocks.edit_table(&1, id, edit, base, author))

  def move_block(space_id, id, after_id, author \\ @user),
    do: transact(space_id, &Blocks.move(&1, id, after_id, author))

  def delete_block(space_id, id, author \\ @user),
    do: transact(space_id, &Blocks.delete(&1, id, author))

  @doc """
  Draws a chart that answers `request` on a page (`HalC2.Space.Visualize`): a new block
  placed by `after_id`, or, with `block_id`, in place of that chart. The model is asked
  outside the stream, so nothing waits on it; when it cannot answer, the page is as it was.
  """
  def visualize(space_id, page_id, request, block_id \\ nil, after_id \\ :last, author \\ @user) do
    with {:ok, request} <- chart_request(request),
         {:ok, state} <- state(space_id),
         {:ok, page} <- Blocks.chart_place(state, page_id, block_id),
         {:ok, chart} <- Visualize.answer(request, page, Blocks.of_page(state, page_id)) do
      put_chart(space_id, page_id, chart, block_id, after_id, author)
    end
  end

  @doc "Writes a chart as `visualize/6` does, deciding again: the page may have changed."
  def put_chart(space_id, page_id, chart, block_id, after_id \\ :last, author \\ @user) do
    transact(space_id, &Blocks.put_chart(&1, page_id, chart, block_id, after_id, author))
  end

  defp chart_request(request) do
    with {:error, message} <- Chart.request(request), do: {:error, :invalid, message}
  end

  def add_comment(space_id, page_id, block_id, body, author \\ @user),
    do: transact(space_id, &Blocks.comment(&1, page_id, block_id, body, author))

  def resolve_comment(space_id, id), do: transact(space_id, &Blocks.resolve(&1, id))
  def reopen_comment(space_id, id), do: transact(space_id, &Blocks.reopen(&1, id))

  @doc "Answers the comment `id` in its thread."
  def reply_to_comment(space_id, id, body, author),
    do: transact(space_id, &Blocks.reply(&1, id, body, author))

  def create_deck(space_id, title, author \\ @user),
    do: transact(space_id, &Decks.create(&1, space_id, title, author))

  def create_deck_from_page(space_id, page_id, author \\ @user),
    do: transact(space_id, &Decks.create_from_page(&1, space_id, page_id, author))

  @doc """
  Renames a deck. As every edit of a deck, which keeps no history, it replies
  `{:ok, result, :file_won}` when the deck is a project's file that won over it.
  """
  def rename_deck(space_id, id, title),
    do: edit_deck(space_id, &Decks.rename(&1, id, title, @user))

  defp edit_deck(space_id, fun), do: transact(space_id, [tell: true], fun)

  @doc "A deck with its slides in order, trashed or not."
  def deck(space_id, id) do
    with {:ok, state} <- state(space_id) do
      case Decks.get(state, id) do
        nil -> {:error, :not_found, "There is no deck #{id} in this Space."}
        deck -> {:ok, %{deck: deck, slides: Decks.slides(state, id)}}
      end
    end
  end

  def trash_deck(space_id, id), do: transact(space_id, &Decks.trash(&1, id))
  def restore_deck(space_id, id), do: transact(space_id, &Decks.restore(&1, id))
  def delete_deck(space_id, id), do: transact(space_id, &Decks.delete(&1, id))

  def insert_slide(space_id, deck_id, spec, after_id \\ :last, author \\ @user),
    do: edit_deck(space_id, &Decks.insert_slide(&1, deck_id, spec, after_id, author))

  def update_slide(space_id, id, fields, author \\ @user),
    do: edit_deck(space_id, &Decks.update_slide(&1, id, fields, author))

  def move_slide(space_id, id, after_id, author \\ @user),
    do: edit_deck(space_id, &Decks.move_slide(&1, id, after_id, author))

  def delete_slide(space_id, id, author \\ @user),
    do: edit_deck(space_id, &Decks.delete_slide(&1, id, author))

  @doc "A page with its blocks and comments, trashed or not."
  def page(space_id, page_id) do
    with {:ok, state} <- state(space_id) do
      case Pages.get(state, page_id) do
        nil ->
          {:error, :not_found, "There is no page #{page_id} in this Space."}

        page ->
          {:ok,
           %{
             page: page,
             blocks: Blocks.of_page(state, page_id),
             comments: Blocks.comments(state, page_id)
           }}
      end
    end
  end

  # --- history -------------------------------------------------------------------------

  @doc "See `HalC2.Space.History.versions/4`."
  defdelegate page_versions(space_id, page_id, before \\ nil, limit \\ nil),
    to: History,
    as: :versions

  @doc "See `HalC2.Space.History.read/3`."
  defdelegate page_version(space_id, page_id, version), to: History, as: :read

  # --- search and links ----------------------------------------------------------------

  @doc "See `HalC2.Space.Search.search/3`."
  defdelegate search(space_id, query, limit \\ nil), to: Search

  @doc "See `HalC2.Space.Links.page_links/2`."
  defdelegate page_links(space_id, page_id), to: Links

  @doc "See `HalC2.Space.Links.dead_links/1`."
  defdelegate dead_links(space_id), to: Links

  @doc """
  Makes the page look like `version` again, as a new edit (`HalC2.Space.History`). The
  version is read before the stream decides: what it held never changes.
  """
  def restore_page_version(space_id, page_id, version, author \\ @user) do
    with {:ok, read} <- History.read(space_id, page_id, version) do
      transact(space_id, &History.restore(&1, page_id, read, author))
    end
  end

  # --- the agent of a page or a deck ------------------------------------------------------

  @doc "See `HalC2.Space.PageAgent.ask/5`."
  defdelegate ask_page_agent(space_id, page_id, request, choices \\ %{}), to: PageAgent, as: :ask

  @doc "See `HalC2.Space.PageAgent.ask_deck/5`."
  defdelegate ask_deck_agent(space_id, deck_id, request, choices \\ %{}),
    to: PageAgent,
    as: :ask_deck

  @doc "See `HalC2.Space.PageAgent.ask_in_comment/6`."
  def ask_agent_in_comment(space_id, page_id, block_id, body, author \\ @user),
    do: PageAgent.ask_in_comment(space_id, page_id, block_id, body, author)

  @doc "Stops the agent of a page or a deck; see `HalC2.Space.PageAgent.stop/3`."
  defdelegate stop_page_agent(space_id, id, ask \\ nil), to: PageAgent, as: :stop

  @doc "Takes away what a page or a deck says of its agent (`HalC2.Space.PageAgent.dismiss/3`)."
  defdelegate dismiss_page_agent(space_id, id, ask \\ nil), to: PageAgent, as: :dismiss

  @doc "The block `id` of the Space, or nil: only this one entity is read."
  def block(space_id, id) do
    if index_entry(space_id), do: Streams.get(stream_id(space_id), "block", id)
  end

  # --- images --------------------------------------------------------------------------

  @doc """
  Keeps an upload (`attachments.createUploadUrl`) as an image of the Space, if its
  content is a real image; `extra` sets fields such as `prompt`. The upload is used up
  either way.
  """
  def add_image(space_id, attachment_id, name, extra \\ %{}, author \\ @user) do
    with {:ok, _} <- state(space_id),
         {:ok, name} <- Images.name(name),
         {:ok, id, file} <- ImageFile.take(attachment_id) do
      case transact(space_id, &Images.add(&1, space_id, id, name, file, extra, author)) do
        {:ok, _} = kept ->
          kept

        refused ->
          ImageFile.remove(id)
          refused
      end
    end
  end

  @doc """
  An image from a prompt, made by the provider of `selection` or else the first that can
  (`HalC2.Space.ImageGeneration`). With none to make it, or one that fails, there is no
  image.
  """
  def generate_image(space_id, prompt, selection \\ nil) do
    with {:ok, _} <- state(space_id),
         {:ok, prompt} <- Images.prompt(prompt) do
      case ImageGeneration.generate(prompt, selection) do
        {:ok, upload, used} ->
          extra = %{"prompt" => prompt, "generatedBy" => used}

          with {:error, :invalid, message} <-
                 add_image(space_id, upload, Images.name_from(prompt), extra),
               do: {:error, :image_failed, message}

        {:error, :unsupported, message} ->
          {:error, :image_unsupported, message}

        {:error, :unavailable, message} ->
          {:error, :image_unavailable, message}

        {:error, :failed, message} ->
          {:error, :image_failed, message}
      end
    end
  end

  def trash_image(space_id, id), do: transact(space_id, &Images.trash(&1, id))

  @doc "Brings an image back from the trash; one that is a project's file as the file is now."
  def restore_image(space_id, id) do
    with {:ok, image} = restored <- transact(space_id, &Images.restore(&1, id)) do
      with %{"projectId" => project_id} <- image["file"],
           {:ok, root} <- Files.root(project_id),
           do: Files.changed(root)

      restored
    end
  end

  @doc """
  Deletes an image in the trash for good and removes its file. The blocks showing it
  stay, on every page, and say it was deleted.
  """
  def delete_image(space_id, id) do
    with {:ok, id} = deleted <- transact(space_id, &Images.delete(&1, id)) do
      ImageFile.remove(id)
      deleted
    end
  end

  @doc "`{:ok, file, mime, name}` for an image of the Space, trashed or not, else `:error`."
  def image_file(space_id, id) do
    with {:ok, state} <- state(space_id),
         %{} = image <- Images.get(state, id),
         file when is_binary(file) <- ImageFile.existing(id) do
      {:ok, file, image["mimeType"], image["name"]}
    else
      _ -> :error
    end
  end

  @doc "Whether the image is a project's file, so that what it shows can change."
  def follows_file?(space_id, id) do
    with({:ok, state} <- state(space_id), do: (Images.get(state, id) || %{})["file"] != nil) ==
      true
  end

  # --- Markdown and threads -----------------------------------------------------------

  def publish_page(space_id, page_id, where \\ %{}),
    do: publish(space_id, {:page, page_id}, where)

  def publish_deck(space_id, deck_id, where \\ %{}),
    do: publish(space_id, {:deck, deck_id}, where)

  def unpublish_page(space_id, id), do: transact(space_id, &Sites.unpublish(&1, {:page, id}))
  def unpublish_deck(space_id, id), do: transact(space_id, &Sites.unpublish(&1, {:deck, id}))

  defp publish(space_id, subject, where) do
    # Refused first: reaching for the address can publish the MC over Tailscale.
    with {:ok, _} <- transact(space_id, &{[], Sites.fetch(&1, subject)}),
         {:ok, reached} <- reached(where),
         do:
           Sites.publishing(fn ->
             publish(space_id, subject, reached, move: where["tailscale"] == true)
           end)
  end

  defp publish(space_id, subject, reached, move) do
    with {:ok, state} <- state(space_id),
         {:ok, taken} <- Sites.take(state, subject) do
      case transact(space_id, &Sites.publish(&1, subject, reached, taken, move)) do
        {:ok, _} = published ->
          published

        refused ->
          Sites.drop(taken)
          if refused == :stale, do: publish(space_id, subject, reached, move), else: refused
      end
    end
  end

  @doc """
  The site at this link: the Space's stream is only touched for a Space that exists, as
  anyone can ask, and only this one entity is read from it.
  """
  def site(space_id, token) do
    if index_entry(space_id), do: Sites.by_token(&Streams.get(stream_id(space_id), &1, &2), token)
  end

  @doc "`{:ok, file, mime}` for a picture the site at this link shows, else `:error`."
  def site_picture(space_id, token, id) do
    with %{} = site <- site(space_id, token), do: Sites.picture(site, id), else: (_ -> :error)
  end

  defp reached(where) do
    with {:error, {:tailscale, message}} <- HalC2.Web.address(where),
         do: {:error, :unavailable, message}
  end

  def export_markdown(space_id, page_id) do
    with {:ok, state} <- state(space_id),
         %{} = page <-
           Pages.get(state, page_id) ||
             {:error, :not_found, "There is no page #{page_id} in this Space."} do
      title_of = &(Pages.get(state, &1) || %{})["title"]
      {:ok, Markdown.export(page, Blocks.of_page(state, page_id), title_of)}
    end
  end

  @doc "A new page from Markdown: its `# ` title unless `title` is given, else \"Untitled\"."
  def import_markdown(
        space_id,
        markdown,
        title \\ nil,
        parent_id \\ nil,
        extra \\ %{},
        author \\ @user
      )

  def import_markdown(space_id, markdown, title, parent_id, extra, author)
      when is_binary(markdown) do
    {heading, specs} = Markdown.parse(markdown)
    title = title || (heading && nonblank(heading)) || "Untitled"

    transact(space_id, fn state ->
      with {page_changes, {:ok, page}} <- Pages.create(state, space_id, title, parent_id, extra),
           # The new page is not in `state` yet: its blocks are decided on a state that has it.
           state = with_changes(state, page_changes),
           {block_changes, {:ok, _}} <-
             Blocks.insert_all(
               state,
               page["id"],
               Enum.map(specs, &links(state, &1)),
               :last,
               author
             ) do
        {page_changes ++ block_changes, {:ok, page}}
      end
    end)
  end

  def import_markdown(_, _, _, _, _, _), do: {:error, :invalid, "markdown is a string."}

  @doc "Copies a page into the Space `to` as an ordinary page (`HalC2.Space.Copy`)."
  def copy_page(space_id, page_id, to, author \\ @user),
    do: HalC2.Space.Copy.page(space_id, page_id, to, author)

  @doc "`state` as if `changes` were committed, to decide what follows them in one step."
  def with_changes(state, changes), do: StreamState.with_changes(state, changes)

  @doc """
  `spec` as a block of this Space: a link to a page it does not have is a paragraph, and
  so is an image it does not have or that is in the trash. An image by its address stays.
  """
  def links(_state, %{"kind" => "image", "url" => url} = spec) when is_binary(url), do: spec

  def links(state, %{"kind" => "image"} = spec) do
    case Images.fetch_live(state, spec["imageId"]) do
      {:ok, _} ->
        spec

      _ ->
        spec
        |> Map.delete("imageId")
        |> Map.merge(%{
          "kind" => "paragraph",
          "text" => "![#{spec["text"]}](space-image:#{spec["imageId"]})"
        })
    end
  end

  def links(state, %{"kind" => "subpage_link"} = spec) do
    if Pages.get(state, spec["linkedPageId"]),
      do: spec,
      else: %{
        spec
        | "kind" => "paragraph",
          "text" => "[#{spec["text"]}](##{spec["linkedPageId"]})",
          "linkedPageId" => nil
      }
  end

  def links(_state, spec), do: spec

  @doc "A run's Markdown as the block specs it reads as in this Space, each with its text."
  def written(state, markdown) do
    markdown
    |> Markdown.blocks()
    |> Enum.map(&links(state, &1))
    |> Enum.map(&Map.put(&1, "text", Blocks.text(state, &1)))
  end

  @doc """
  A new page summarising a thread of this MC, written by text generation in the
  thread's checkout. With no provider to write it, or one that fails, there is no page.
  """
  def create_page_from_thread(space_id, thread_id, parent_id \\ nil) do
    with {:ok, _} <- state(space_id),
         {:ok, cwd, context} <- thread_context(thread_id) do
      case HalC2.TextGeneration.page_from_thread(cwd, context) do
        {:ok, %{"title" => title, "markdown" => markdown}} ->
          extra = %{"sourceThreadId" => thread_id}
          import_markdown(space_id, markdown, nonblank(title), parent_id, extra, agent(thread_id))

        {:error, {:unavailable, message}} ->
          {:error, :generation_unavailable, message}

        {:error, message} ->
          {:error, :generation_failed, message}
      end
    end
  end

  defp nonblank(text), do: if(String.trim(text) == "", do: nil, else: text)

  defp thread_context(thread_id) when is_binary(thread_id) do
    with {"thread", row} <- HalC2.Shell.row(node(), thread_id),
         root when is_binary(root) <- row["worktreePath"] || project_root(row["projectId"]) do
      messages =
        Streams.read(thread_id, fn state ->
          state
          |> HalC2.Projection.Timeline.shown_messages()
          |> Enum.filter(&(&1["role"] in ["user", "assistant"] and &1["streaming"] != true))
        end)

      case HalC2.TextGeneration.Prompts.thread_context(messages) do
        {"", _} -> {:error, :invalid, "The thread has nothing to summarise yet."}
        {text, _attachments} -> {:ok, root, text}
      end
    else
      _ ->
        {:error, :not_found, "There is no thread #{thread_id} with a project folder on this MC."}
    end
  end

  defp thread_context(_), do: {:error, :invalid, "threadId is required."}

  defp project_root(nil), do: nil

  defp project_root(project_id) do
    case HalC2.Shell.row(node(), project_id) do
      {"project", row} -> row["workspaceRoot"]
      _ -> nil
    end
  end
end
