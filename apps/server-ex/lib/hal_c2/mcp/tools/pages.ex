defmodule HalC2.Mcp.Tools.Pages do
  @moduledoc """
  MCP tools that read and write the pages and slide decks of a Space (`HalC2.Space`), for
  `HalC2.Mcp.Tools`. Spaces belong to the environment, so any thread's agent may
  use them; what it writes names the thread as its author, and what it reads or writes
  puts it on that page (`HalC2.Space.Presence`).
  """

  alias HalC2.{Space, StreamState}
  alias HalC2.Space.{Decks, Files, Images, Pages, Presence}

  @tools ~w(hal_c2_page_list hal_c2_page_read hal_c2_page_search hal_c2_page_links
            hal_c2_space_dead_links hal_c2_page_block_insert hal_c2_page_block_update
            hal_c2_page_block_delete hal_c2_page_comment_reply hal_c2_page_open_file
            hal_c2_space_files_scan hal_c2_deck_read hal_c2_deck_create
            hal_c2_deck_slide_insert hal_c2_deck_slide_update hal_c2_deck_slide_move
            hal_c2_deck_slide_delete)

  def tools, do: @tools

  def run("hal_c2_page_list", args, _caller) do
    with {:ok, spaces} <- Space.list(),
         {:ok, spaces} <- only(spaces, args["spaceId"]) do
      {:ok, %{"spaces" => Enum.map(spaces, &with_pages/1)}}
    end
    |> reply()
  end

  def run("hal_c2_page_read", %{"spaceId" => space, "pageId" => page}, caller) do
    with {:ok, read} <- Space.page(space, page),
         {:ok, markdown} <- Space.export_markdown(space, page) do
      touched(caller, space, page)

      {:ok,
       %{
         "page" => read.page,
         "blocks" => read.blocks,
         "comments" => read.comments,
         "markdown" => markdown
       }}
    end
    |> reply()
  end

  def run(
        "hal_c2_page_block_insert",
        %{"spaceId" => s, "pageId" => p, "kind" => _} = args,
        caller
      ) do
    spec =
      Map.take(
        args,
        ~w(kind text checked linkedPageId imageId url level table language depth start alert
           label summary origin)
      )
      |> Map.put_new("origin", "agent")

    s
    |> Space.insert_block(p, spec, Map.get(args, "afterBlockId", :last), author(caller))
    |> block(caller, s)
  end

  # What is given changes together; a block given nothing to change is returned as is.
  # An agent's text edit names where it came from unless it says otherwise, and
  # carries the revision and words it was made from so concurrent words merge
  # instead of overwriting (`HalC2.Space.Blocks.edit/4`).
  def run("hal_c2_page_block_update", %{"spaceId" => s, "blockId" => b} = args, caller) do
    changes =
      args
      |> Map.take(~w(text checked level language depth start alert label url baseRevision baseText
           summary origin))
      |> Map.put_new("origin", "agent")

    s |> Space.edit_block(b, changes, author(caller)) |> block(caller, s)
  end

  def run("hal_c2_page_block_delete", %{"spaceId" => s, "blockId" => b}, caller) do
    page = with {:ok, state} <- Space.state(s), do: StreamState.get(state, "block")[b]["pageId"]

    reply(
      with {:ok, id} <- Space.delete_block(s, b, author(caller)) do
        touched(caller, s, page)
        {:ok, %{"blockId" => id}}
      end
    )
  end

  def run(
        "hal_c2_page_comment_reply",
        %{"spaceId" => s, "commentId" => c, "body" => body},
        caller
      ) do
    with {:ok, comment} <- Space.reply_to_comment(s, c, body, author(caller)) do
      touched(caller, s, comment["pageId"])
      {:ok, %{"comment" => comment}}
    end
    |> reply()
  end

  def run("hal_c2_page_open_file", %{"relativePath" => path} = args, caller) do
    with {:ok, opened} <- Space.open_file(project(args, caller), path, author(caller)) do
      # Only a page shows who is on it.
      with %{"spaceId" => s, "page" => page} <- opened, do: touched(caller, s, page["id"])
      {:ok, opened}
    end
    |> reply()
  end

  def run("hal_c2_space_files_scan", args, caller),
    do: args |> project(caller) |> Files.scan(args["replace"] == true) |> reply()

  def run("hal_c2_page_search", %{"spaceId" => space, "query" => query} = args, _caller) do
    with {:ok, results} <- Space.search(space, query, args["limit"]) do
      {:ok, %{"results" => results}}
    end
    |> reply()
  end

  def run("hal_c2_page_links", %{"spaceId" => space, "pageId" => page}, _caller) do
    Space.page_links(space, page) |> reply()
  end

  def run("hal_c2_space_dead_links", %{"spaceId" => space}, _caller) do
    with {:ok, dead_links} <- Space.dead_links(space) do
      {:ok, %{"deadLinks" => dead_links}}
    end
    |> reply()
  end

  # --- slide decks ---------------------------------------------------------------------

  def run("hal_c2_deck_read", %{"spaceId" => s, "deckId" => d}, _caller) do
    with {:ok, %{deck: deck, slides: slides}} <- Space.deck(s, d),
         {:ok, state} <- Space.state(s) do
      images = for image <- Images.live(state), do: Map.take(image, ~w(id name))
      {:ok, %{"deck" => deck, "slides" => slides, "images" => images}}
    end
    |> reply()
  end

  def run("hal_c2_deck_create", %{"spaceId" => s, "fromPageId" => page}, caller),
    do: s |> Space.create_deck_from_page(page, author(caller)) |> made(s)

  def run("hal_c2_deck_create", %{"spaceId" => s, "title" => title}, caller),
    do: s |> Space.create_deck(title, author(caller)) |> made(s)

  def run("hal_c2_deck_slide_insert", %{"spaceId" => s, "deckId" => d} = args, caller) do
    spec = Map.take(args, ~w(title body imageId))

    s
    |> Space.insert_slide(d, spec, Map.get(args, "afterSlideId", :last), author(caller))
    |> edited("slide")
  end

  def run("hal_c2_deck_slide_update", %{"spaceId" => s, "slideId" => id} = args, caller) do
    fields = Map.take(args, ~w(title body imageId))
    s |> Space.update_slide(id, fields, author(caller)) |> edited("slide")
  end

  def run(
        "hal_c2_deck_slide_move",
        %{"spaceId" => s, "slideId" => id, "afterSlideId" => after_id},
        caller
      ),
      do: s |> Space.move_slide(id, after_id, author(caller)) |> edited("slide")

  def run("hal_c2_deck_slide_delete", %{"spaceId" => s, "slideId" => id}, caller),
    do: s |> Space.delete_slide(id, author(caller)) |> edited("slideId")

  def run(name, _args, _caller),
    do: {:error, "invalid_request", "#{name} is missing a required argument."}

  # The project named, or the thread's own.
  defp project(%{"projectId" => id}, _caller) when is_binary(id), do: id

  defp project(_args, caller) do
    case HalC2.Shell.row(node(), caller.thread_id) do
      {"thread", %{"projectId" => id}} -> id
      _ -> nil
    end
  end

  defp author(caller), do: Space.agent(caller.thread_id, bounded_active_run_id(caller))

  # The run a write is for reads the caller's thread (and its ancestors'); one that
  # stalls must not hold the write, so past `:page_author_timeout` (ms) it is the run
  # the caller's row names, as when the thread's stream has none.
  defp bounded_active_run_id(caller) do
    row_run_id = get_in(caller, [:row, "activeRunId"])

    task =
      Task.async(fn ->
        try do
          active_run_id(caller)
        catch
          _kind, _reason -> row_run_id
        end
      end)

    case Task.yield(task, Application.get_env(:hal_c2, :page_author_timeout, 1_000)) do
      {:ok, run_id} ->
        run_id

      _late ->
        Task.shutdown(task, :brutal_kill)
        row_run_id
    end
  end

  defp active_run_id(%{thread_id: thread_id} = caller) when is_binary(thread_id) do
    subagent_origin_run_id(thread_id, caller) ||
      stream_active_run_id(thread_id) ||
      get_in(caller, [:row, "activeRunId"])
  end

  defp active_run_id(_caller), do: nil

  defp subagent_origin_run_id(thread_id, caller) do
    case caller_driver(caller) do
      "claudeAgent" ->
        claude_subagent_origin_run_id(thread_id, caller)

      "codex" ->
        codex_subagent_origin_run_id(thread_id, caller)

      driver when is_binary(driver) ->
        nil

      nil ->
        claude_subagent_origin_run_id(thread_id, caller) ||
          codex_subagent_origin_run_id(thread_id, caller)
    end
  end

  defp claude_subagent_origin_run_id(thread_id, caller) do
    case HalC2.Claude.ThreadRuntime.mcp_origin_run_id(thread_id, caller[:tool_use_id]) do
      {:ok, run_id} when is_binary(run_id) -> run_id
      {:candidates, run_ids} -> pick_run_id(thread_id, run_ids, true)
      :none -> nil
    end
  end

  defp codex_subagent_origin_run_id(thread_id, caller) do
    case HalC2.Codex.ThreadRuntime.mcp_origin_run_id(
           thread_id,
           caller[:tool_name],
           caller[:tool_arguments]
         ) do
      {:ok, run_id} when is_binary(run_id) -> run_id
      {:candidates, run_ids} -> pick_run_id(thread_id, run_ids, true)
      {:ambiguous, run_ids} -> pick_run_id(thread_id, run_ids, false)
      :none -> nil
    end
  end

  defp caller_driver(%{instance: driver}) when driver in ~w(claudeAgent codex pi), do: driver

  defp caller_driver(%{instance: instance}) when is_binary(instance) and instance != "" do
    case HalC2.Settings.settings() do
      %{"providerInstances" => %{^instance => %{"driver" => driver}}}
      when is_binary(driver) and driver != "" ->
        driver

      _ ->
        instance
    end
  end

  defp caller_driver(_caller), do: nil

  # Of the runs a request may be for, the first that is a flow's (`from_flow?` true) or
  # not (false), else the first. A Codex request matching identical calls of different
  # runs (`{:ambiguous, runs}`) takes a run that is not a flow's, so page triggers hear
  # the write; when every run is a flow's, the write is a flow's whichever it is.
  defp pick_run_id(_thread_id, [], _from_flow?), do: nil
  defp pick_run_id(_thread_id, [single], _from_flow?), do: single

  defp pick_run_id(thread_id, [first | _] = run_ids, from_flow?) do
    stream = HalC2.Streams.state(thread_id)

    Enum.find(run_ids, first, fn run_id ->
      case StreamState.fetch(stream, "run", run_id) do
        %{} = run -> match?({_, ^from_flow?}, HalC2.Flows.run_origin(stream, run, thread_id))
        _ -> false
      end
    end)
  catch
    :exit, _ -> List.first(run_ids)
  end

  defp stream_active_run_id(thread_id) do
    thread_id
    |> HalC2.Streams.state()
    |> HalC2.StreamState.list("run")
    |> Enum.filter(&(&1["status"] in ~w(preparing starting running waiting)))
    |> case do
      [] ->
        nil

      runs ->
        runs
        |> Enum.reverse()
        |> Enum.max_by(
          &{&1["ordinal"] || 0, &1["requestedAt"] || &1["createdAt"] || "", &1["id"] || ""}
        )
        |> Map.get("id")
    end
  catch
    :exit, _ -> nil
  end

  defp only(spaces, nil), do: {:ok, spaces}

  defp only(spaces, id) do
    case Enum.filter(spaces, &(&1["id"] == id)) do
      [] -> {:error, :not_found, "There is no Space #{id}."}
      found -> {:ok, found}
    end
  end

  defp with_pages(space) do
    {:ok, state} = Space.state(space["id"])
    pages = for page <- Pages.live(state), do: Map.take(page, ~w(id title parentPageId))
    decks = for deck <- Decks.live(state), do: Map.take(deck, ~w(id title))
    space |> Map.take(~w(id name)) |> Map.merge(%{"pages" => pages, "decks" => decks})
  end

  # A new deck with the slides it starts with, for the agent to write in.
  defp made({:ok, deck}, space), do: run("hal_c2_deck_read", ref(space, deck), nil)
  defp made(refused, _space), do: reply(refused)

  defp ref(space, deck), do: %{"spaceId" => space, "deckId" => deck["id"]}

  # An edit of a deck. One the deck's file won over is nowhere: a deck keeps no versions.
  defp edited({:ok, result, :file_won}, key) do
    note =
      "The deck is a project file that had changed, and the file won: this edit was not made. " <>
        "Read the deck again before you edit it."

    {:ok, %{key => result, "fileWon" => true, "note" => note}}
  end

  defp edited({:ok, result}, key), do: {:ok, %{key => result}}
  defp edited(refused, _key), do: reply(refused)

  defp block(result, caller, space) do
    with {:ok, block} <- result do
      touched(caller, space, block["pageId"])
      {:ok, %{"block" => block}}
    end
    |> reply()
  end

  # The thread's agent is on the page, shown by the thread's title. A rename takes
  # any text, and clients only accept a trimmed title with words in it.
  defp touched(caller, space, page) do
    title =
      case HalC2.Shell.row(node(), caller.thread_id) do
        {"thread", %{"title" => title}} when is_binary(title) -> String.trim(title)
        _ -> ""
      end

    Presence.agent_touched(
      caller.thread_id,
      if(title == "", do: "Agent", else: title),
      space,
      page
    )
  end

  defp reply({:ok, _} = ok), do: ok

  # A conflict is not a request to fix and send again: the words are kept on
  # the block for a person to settle.
  defp reply({:error, :conflict, message}), do: {:error, "conflict", message}
  defp reply({:error, _reason, message}), do: {:error, "invalid_request", message}
end
