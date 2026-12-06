defmodule HalC2.Flows.GitHubPoll do
  @moduledoc """
  Watches GitHub for the flows whose `trigger.github` nodes are armed and
  starts them on what is new (`HalC2.Flows.GitHubEvents`).

  Each repository is one watch, looked at once per round however many flows
  watch it, on the shortest interval any of them asks for. A look is three
  feeds read through the one way the MC runs `gh` (`HalC2.GitHub.gh/3`), so
  every one passes the rate-limit gate that keeps a tenth of the quota for what
  the user asks for: the issues and pull requests, newest first, the comments,
  newest first, and the issue events (where a label put on shows, with its
  item). Each first page is asked with the ETag of its last answer, and a 304
  costs no quota. The MC's pull-request sync answers only the pull requests a
  thread is linked to, so nothing there can be reused.

  Who listens is what `HalC2.Flows.Live` armed: each node with the moment it
  was armed, read from the registry after GitHub answered, so a node armed
  during a look is in it from its own moment. A node whose record names it but
  whose Live is not running (the flows starting, a Live that crashed) is woken
  first, and until it is armed a look of its repository keeps the cursor, unless
  its flow could not start: that one hears from wherever the cursor is once it
  does.

  The cursor holds, for each feed, the highest id read and the ids read within
  `@overlap_s` of the newest row read, as GitHub can show a row a little after a
  newer one: a row is new past the highest id, or inside that window when no
  look read it. Each feed pages back through what may be new, or with no cursor
  yet to the earliest moment a node listens from, at most `@max_pages` pages a
  look. A feed with more left keeps where it got to beside the cursor and the
  next look carries on from there; the cursor moves only once the whole range is
  read. A look whose events
  were not all taken (a Live that did not answer, a comment's item GitHub would
  not send) keeps the cursor where it was, and the next look delivers them
  again under the same receipt keys, so nothing starts twice. The watches are
  kept in the store's meta (`flow-github:<host>/<owner>/<name>`), so a restart
  resumes from the cursor, and a watch goes once no arm names its repository.

  A repository that cannot be read says why on every flow watching it
  (`triggerError` on its `flow` entity) until a look of it succeeds; a flow
  watching several shows the first that fails. While the github plugin is off
  (`HalC2.PullRequests.host_plugin_on?/1`) that is what the flow says instead
  of a `gh` run.

  In tests `:flow_github_api` in the app env stands in for GitHub: a fun of the
  repository (`%{"host", "owner", "name"}`), the REST endpoint asked and the
  ETag it is asked with (or nil), answering `{:ok, decoded JSON}`,
  `{:ok, decoded JSON, etag}`, `:not_modified` or `{:error, reason}`. `:flow_github_clock`
  is a fun answering the time now (a `DateTime`), `:flow_github_poll_ms` how
  often the poller wakes to look for a repository that is due, and
  `:flow_github_per_page` how many rows a page asks for (100), so a property
  can page through a few rows.
  """

  use GenServer

  alias HalC2.Flows
  alias HalC2.Flows.{GitHubEvents, Live, Nodes}
  alias HalC2.{PullRequests, Store}

  @prefix "flow-github:"
  @max_pages 5
  # GitHub can show a record a little after the time it carries; asks reach
  # back this far behind the newest time seen, and the ids drop the repeats.
  @overlap_s 600

  # Each feed: its name, the cursor's id field, the time it asks `since`, and
  # the ids it read within `@overlap_s` of its newest row, as `[[id, unix]]`.
  @feeds [
    {"issues", "number", "at", "recentNumbers"},
    {"comments", "comment", "commentAt", "recentComments"},
    {"events", "event", nil, "recentEvents"}
  ]

  @oldest_first "GitHub listed its issue events oldest first, and HAL-C2 reads them " <>
                  "newest first, so new labels could be missed. Please report this to HAL-C2."

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "The time a node armed now listens from (ISO 8601, to the second)."
  def now do
    clock = Application.get_env(:hal_c2, :flow_github_clock)
    time = if is_function(clock, 0), do: clock.(), else: DateTime.utc_now()
    time |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end

  @doc "Looks at every watched repository once now, due or not, and waits for it."
  def poll_now do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.call(pid, :poll_now, 120_000)
    end
  end

  # --- server -------------------------------------------------------------------------

  @impl true
  def init(:ok) do
    watches =
      for {meta, text} <- Store.metas(Store.path(), @prefix),
          {:ok, %{} = watch} <- [JSON.decode(text)],
          into: %{},
          do: {String.replace_prefix(meta, @prefix, ""), watch}

    # A first look soon, so a flow just turned on hears what follows from the
    # start rather than a whole wake later. An app env that sets the wake
    # (tests stilling the clock) sets this one too.
    first = Application.get_env(:hal_c2, :flow_github_poll_ms, 1_000)
    Process.send_after(self(), :tick, first)
    {:ok, %{watches: watches, polled: %{}, etags: %{}, errors: %{}, shown: []}}
  end

  @impl true
  def handle_call(:poll_now, _from, state) do
    {:reply, :ok, poll(state, fn _key, _found -> true end)}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, Application.get_env(:hal_c2, :flow_github_poll_ms, 60_000))
    now = System.monotonic_time(:millisecond)

    {:noreply,
     poll(state, fn key, found ->
       state.polled[key] == nil or now - state.polled[key] >= interval(found)
     end)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The armed GitHub triggers by the repository they watch:
  # `%{key => %{repo:, watching: [{flow_id, node_id, config, arm}]}}`.
  defp watchers do
    Enum.reduce(Live.armed(:github), %{}, fn {_flow, _node, config, _arm} = entry, acc ->
      case Nodes.GitHub.repository(config) do
        nil ->
          acc

        repo ->
          Map.update(acc, repo["key"], %{repo: repo, watching: [entry]}, fn found ->
            %{found | watching: found.watching ++ [entry]}
          end)
      end
    end)
  end

  defp interval(found) do
    found.watching
    |> Enum.map(fn {_, _, config, _} -> Nodes.GitHub.every_ms(config) end)
    |> Enum.min()
  end

  defp poll(state, due?) do
    state = forget_unarmed(state)
    failed = wake()
    watching = watchers()

    state =
      Enum.reduce(watching, state, fn {key, found}, state ->
        if due?.(key, found) do
          state = %{
            state
            | polled: Map.put(state.polled, key, System.monotonic_time(:millisecond))
          }

          look(state, key, found, failed)
        else
          state
        end
      end)

    show(state, watchers())
  end

  # A watch whose repository no arm names any more goes, with its cursor and
  # ETags: whoever watches it next starts from when they were armed.
  defp forget_unarmed(state) do
    named =
      for {_meta, text} <- Store.metas(Store.path(), "flow-github-arm:"),
          {:ok, %{"key" => key}} <- [JSON.decode(text)],
          into: MapSet.new(),
          do: key

    gone = state.watches |> Map.keys() |> Enum.reject(&MapSet.member?(named, &1))
    Enum.each(gone, &Store.delete_meta(@prefix <> &1))

    %{
      state
      | watches: Map.drop(state.watches, gone),
        etags: Map.drop(state.etags, gone),
        polled: Map.drop(state.polled, gone),
        errors: Map.drop(state.errors, gone)
    }
  end

  # The arm records (`HalC2.Flows.Live`): `{flowId, nodeId, repositoryKey}`.
  defp arms do
    for {meta, text} <- Store.metas(Store.path(), "flow-github-arm:"),
        [_, flow_id, node_id] <- [String.split(meta, ":")],
        {:ok, %{"key" => key}} <- [JSON.decode(text)],
        do: {flow_id, node_id, key}
  end

  # A node with an arm record but no Live arming it (the flows still starting, or
  # a Live that crashed) is woken: its Live arms it from the record's moment as it
  # starts, or drops the record of a flow no longer on. Answers the flows that
  # could not start. Their records stay, as only a Live writes or drops them (an
  # enable racing this wake may have just started one that took them up), and
  # every round tries again; until one starts, a look does not wait for them.
  defp wake do
    armed = MapSet.new(Live.armed(:github), fn {flow_id, node_id, _, _} -> {flow_id, node_id} end)

    unarmed =
      for {flow_id, node_id, _} <- arms(),
          not MapSet.member?(armed, {flow_id, node_id}),
          uniq: true,
          do: flow_id

    Enum.reduce(unarmed, MapSet.new(), fn flow_id, failed ->
      try do
        Live.ensure(flow_id)
        failed
      rescue
        CaseClauseError -> MapSet.put(failed, flow_id)
      catch
        :exit, _ -> failed
      end
    end)
  end

  # Whether every node with an arm record on `key` is among `listeners`: one that
  # is not yet (its Live starting) must hear this look's events once it is, so the
  # cursor waits for it. A flow that could not start (`failed`) is not waited for
  # unless a Live of it is starting now: it hears from wherever the cursor is once
  # one starts, as a flow turned on does.
  defp all_listening?(key, listeners, failed) do
    listening = MapSet.new(listeners, fn {flow_id, node_id, _, _} -> {flow_id, node_id} end)

    Enum.all?(arms(), fn {flow_id, node_id, k} ->
      k != key or {flow_id, node_id} in listening or
        (MapSet.member?(failed, flow_id) and not Live.running?(flow_id))
    end)
  end

  # Each armed flow shows the first error among the repositories it watches,
  # or none; a flow no longer watching any is cleared. What a flow shows is read
  # from the flow, as turning it off clears it behind the poller's back.
  defp show(state, watching) do
    wanted =
      for {key, %{watching: entries}} <- Enum.sort_by(watching, &elem(&1, 0)),
          {flow_id, _, _, _} <- entries,
          reduce: %{} do
        acc -> Map.update(acc, flow_id, state.errors[key], &(&1 || state.errors[key]))
      end

    for flow_id <- Enum.uniq(Map.keys(wanted) ++ state.shown),
        (Flows.get(flow_id) || %{})["triggerError"] != wanted[flow_id],
        do: Flows.set_trigger_error(flow_id, wanted[flow_id])

    %{state | shown: Map.keys(wanted)}
  end

  defp look(state, key, %{repo: repo, watching: watching}, failed) do
    watch = state.watches[key] || %{}

    floor =
      watching
      |> Enum.map(fn {_, _, _, {_, since, _}} -> since end)
      |> Enum.min_by(&GitHubEvents.unix/1)

    with :on <- plugin(),
         {:ok, rows, watch, etags} <- read(repo, watch, floor, state.etags[key] || %{}) do
      repository = repo["owner"] <> "/" <> repo["name"]

      events =
        GitHubEvents.derive(
          Enum.map(rows["issues"], &GitHubEvents.item(&1, repository)),
          Enum.map(rows["comments"], &GitHubEvents.comment(&1, repository)),
          rows["events"]
          |> Enum.map(&GitHubEvents.labelled(&1, repository))
          |> Enum.reject(&is_nil/1),
          Enum.map(rows["known issues"], &GitHubEvents.item(&1, repository))
        )

      # Who listens now, not when the look began: a node armed while GitHub
      # answered hears from its own moment, and one disarmed hears nothing.
      listeners = (watchers()[key] || %{watching: []}).watching
      delivered = deliver(repo, listeners, events)

      case if(delivered == :ok and not all_listening?(key, listeners, failed),
             do: :rearmed,
             else: delivered
           ) do
        :ok ->
          watch = checked(state.watches[key] || %{}, watch, events)
          if state.watches[key] != watch, do: Store.put_meta(@prefix <> key, JSON.encode!(watch))

          %{
            state
            | watches: Map.put(state.watches, key, watch),
              etags: Map.put(state.etags, key, etags),
              errors: Map.delete(state.errors, key)
          }

        # A node armed again while it was read, or not yet armed: the next look
        # reads for it anew.
        :rearmed ->
          state

        {:error, message} ->
          %{state | errors: Map.put(state.errors, key, message)}
      end
    else
      {:error, reason} ->
        message = "Could not read #{repo["owner"]}/#{repo["name"]} on GitHub: #{reason}"
        %{state | errors: Map.put(state.errors, key, message)}
    end
  end

  # The watch a look taken whole leaves, stamped `checked` now if it read events
  # or moved on: no later look delivers what this one did (`checked/0`).
  defp checked(before, watch, events) do
    checked =
      if events != [] or Map.delete(before, "checked") != watch,
        do: GitHubEvents.unix(now()),
        else: before["checked"]

    if checked, do: Map.put(watch, "checked", checked), else: watch
  end

  @doc """
  When each watched or armed repository's watch was last taken whole after
  reading events or moving on, in unix seconds by repository key: nil for an
  armed one with none yet, whose first looks have all failed. A GitHub receipt
  written before it is of an event no later look delivers again, so it may go
  (`HalC2.Flows.Live`); one after it, or of a repository armed but never looked
  at whole, is still needed, however old, while a look keeps failing on the same
  events.
  """
  def checked do
    watched =
      for {meta, text} <- Store.metas(Store.path(), @prefix),
          {:ok, %{} = watch} <- [JSON.decode(text)],
          into: %{},
          do: {String.replace_prefix(meta, @prefix, ""), watch["checked"]}

    Enum.reduce(arms(), watched, fn {_flow, _node, key}, acc -> Map.put_new(acc, key, nil) end)
  end

  # Each event to each node armed before it whose settings hear it, until one is
  # not taken. A comment's item GitHub did not send with the look is asked for on
  # its own, once, and only when some node would hear the comment.
  defp deliver(repo, listeners, events) do
    Enum.reduce_while(events, {:ok, %{}}, fn event, {:ok, items} ->
      hearing =
        for {_, _, config, {_, since, _}} = entry <- listeners,
            GitHubEvents.heard_since?(event, since),
            Nodes.GitHub.hears_kind?(config, event["kind"]),
            do: entry

      with {:ok, event, items} <- whole(repo, event, hearing, items),
           :ok <- fire_all(repo, event, hearing) do
        {:cont, {:ok, items}}
      else
        failed -> {:halt, failed}
      end
    end)
    |> case do
      {:ok, _items} -> :ok
      failed -> failed
    end
  end

  defp fire_all(repo, event, hearing) do
    Enum.reduce_while(hearing, :ok, fn {flow_id, node_id, config, arm}, :ok ->
      if Nodes.GitHub.hears?(config, event) do
        key = Nodes.GitHub.key(node_id, repo, event)

        # A label its item opened with answers the opening's run, once
        # (`Nodes.GitHub.also/4`).
        also = Nodes.GitHub.also(node_id, repo, event, &(Live.receipt(flow_id, &1) != nil))

        case fire(flow_id, %{
               node_id: node_id,
               payload: event,
               key: key,
               also: also,
               arm: arm,
               summary: Nodes.GitHub.text(event),
               coalesce: false
             }) do
          :ok -> {:cont, :ok}
          failed -> {:halt, failed}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  defp whole(_repo, event, [], items), do: {:ok, event, items}

  defp whole(_repo, %{"item" => %{"kind" => kind}} = event, _, items) when kind != nil,
    do: {:ok, event, items}

  defp whole(repo, %{"number" => number} = event, _listeners, items) when is_integer(number) do
    found =
      case items do
        %{^number => item} ->
          {:ok, item}

        _ ->
          case api(repo, "repos/#{repo["owner"]}/#{repo["name"]}/issues/#{number}", nil) do
            {:ok, %{} = raw, _etag} -> {:ok, GitHubEvents.item(raw, event["repository"])}
            {:ok, _other, _etag} -> {:error, "GitHub answered something HAL-C2 could not read."}
            {:error, reason} -> {:error, reason}
            :not_modified -> {:error, "GitHub answered something HAL-C2 could not read."}
          end
      end

    case found do
      {:ok, item} ->
        {:ok, GitHubEvents.with_item(event, item), Map.put(items, number, item)}

      {:error, reason} ->
        {:error,
         "Could not read ##{number} in #{repo["owner"]}/#{repo["name"]} on GitHub: #{reason}"}
    end
  end

  defp whole(_repo, event, _listeners, items), do: {:ok, event, items}

  # Taken: a run started, its receipt already there, or the flow refused it as
  # off or held. Not taken: its node was armed again, or the Live did not answer.
  defp fire(flow_id, trigger) do
    case Live.fire(flow_id, trigger) do
      {:ok, _run} -> :ok
      {:error, :rearmed} -> :rearmed
      {:error, _off} -> :ok
    end
  catch
    :exit, reason ->
      {:error,
       "Could not start the flow for \"#{trigger.summary}\": #{Exception.format_exit(reason)}"}
  end

  # GitHub Enterprise as much as github.com is the github plugin's `gh`.
  defp plugin do
    if PullRequests.host_plugin_on?("github") do
      :on
    else
      {:error, "the GitHub plugin is turned off. Turn it on in Settings → Plugins."}
    end
  end

  # --- GitHub ---------------------------------------------------------------------------

  # The three feeds of one look: `{:ok, rows by feed, watch, etags}`, the watch
  # as it stands once these rows are taken. Each feed reads on from where its last
  # look stopped, or from its first page, at most `@max_pages` pages.
  defp read(repo, watch, floor, etags) do
    cursor = watch["cursor"] || %{}
    ranges = watch["range"] || %{}

    Enum.reduce_while(@feeds, {:ok, %{}, %{"cursor" => cursor}, etags}, fn feed,
                                                                           {:ok, rows, next, tags} ->
      {name, _id, _at, _recent} = feed

      case read_feed(repo, feed, cursor, ranges[name], floor, tags[name]) do
        {:ok, {new, known}, {:done, fields, tag}} ->
          next = update_in(next, ["cursor"], &Map.merge(&1, fields))
          rows = rows |> Map.put(name, new) |> Map.put("known " <> name, known)
          {:cont, {:ok, rows, next, Map.put(tags, name, tag)}}

        {:ok, {new, known}, {:more, range}} ->
          next = Map.update(next, "range", %{name => range}, &Map.put(&1, name, range))
          rows = rows |> Map.put(name, new) |> Map.put("known " <> name, known)
          {:cont, {:ok, rows, next, tags}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  # One feed: the rows it has not read in this range, as `{new, read before}`
  # (by an earlier look, which a comment may still be on), and either `{:done,
  # cursor fields, etag}` once it reached the cursor (or with none, the floor) or
  # ran out of pages, or `{:more, range}` to carry on from. A range keeps the
  # page it got to, the lowest id it read (pages shift as new rows come in at the
  # top, so what is at or above it was read), the `since` it asked with and the
  # cursor's fields so far, which the cursor becomes once the range is whole.
  defp read_feed(
         repo,
         {name, id_field, at_field, recent_field} = feed,
         cursor,
         range,
         floor,
         etag
       ) do
    seen = cursor[id_field]
    since = if range, do: range["since"], else: since(at_field && (cursor[at_field] || floor))
    endpoint = endpoint(repo, name, since)
    low = range && range["low"]
    from = (GitHubEvents.unix(floor) || 0) - @overlap_s
    recent = cursor[recent_field] || []
    read = MapSet.new(recent, &hd/1)
    window = recent |> Enum.map(&List.last/1) |> Enum.max(fn -> nil end)
    window = window && window - @overlap_s
    made = &(GitHubEvents.unix(&1["created_at"]) || 0)

    # What may be new: past the cursor or inside its window; with no cursor
    # yet, made since the floor.
    reach? = fn row ->
      if seen,
        do: row_id(name, row) > seen or (window != nil and made.(row) >= window),
        else: made.(row) >= from
    end

    fresh? = fn row ->
      is_integer(row_id(name, row)) and (low == nil or row_id(name, row) < low)
    end

    # New: past the cursor, or inside its window and read by no look.
    new? = fn row ->
      id = row_id(name, row)

      fresh?.(row) and
        (seen == nil or id > seen or
           (window != nil and made.(row) >= window and not MapSet.member?(read, id)))
    end

    tag = if range, do: nil, else: etag
    walk = %{repo: repo, endpoint: endpoint, reach?: reach?, fresh?: fresh?, name: name}

    with {:ok, rows, state, tag} <- pages(walk, range, tag) do
      top = top(range && range["top"], cursor, feed, rows)
      split = Enum.split_with(rows, new?)

      case state do
        :done ->
          {:ok, split, {:done, top, tag}}

        {:more, page} ->
          low = rows |> Enum.map(&row_id(name, &1)) |> Enum.concat(List.wrap(low)) |> Enum.min()
          {:ok, split, {:more, %{"page" => page, "low" => low, "since" => since, "top" => top}}}
      end
    end
  end

  defp endpoint(repo, name, since) do
    base = "repos/#{repo["owner"]}/#{repo["name"]}"

    case name do
      "issues" ->
        base <>
          "/issues?state=all&sort=created&direction=desc&per_page=#{per_page()}" <> since

      "comments" ->
        base <> "/issues/comments?sort=created&direction=desc&per_page=#{per_page()}" <> since

      "events" ->
        base <> "/issues/events?per_page=#{per_page()}"
    end
  end

  defp per_page, do: Application.get_env(:hal_c2, :flow_github_per_page, 100)

  defp row_id("issues", row), do: row["number"]
  defp row_id(_feed, row), do: row["id"]

  # The cursor's fields for a feed once its range is read: the highest id, the
  # newest time and the ids read within `@overlap_s` of the newest row, of the
  # rows, of the range so far and of the cursor before.
  defp top(top, cursor, {name, id_field, at_field, recent_field}, rows) do
    ids = Enum.map(rows, &row_id(name, &1))
    top = top || %{}

    id =
      [cursor[id_field], top[id_field] | ids]
      |> Enum.filter(&is_integer/1)
      |> Enum.max(fn -> nil end)

    made =
      for row <- rows,
          id = row_id(name, row),
          at = GitHubEvents.unix(row["created_at"]),
          is_integer(id) and is_integer(at),
          do: [id, at]

    recent = Enum.uniq((cursor[recent_field] || []) ++ (top[recent_field] || []) ++ made)
    newest = recent |> Enum.map(&List.last/1) |> Enum.max(fn -> 0 end)

    fields = %{
      id_field => id,
      recent_field => Enum.filter(recent, &(List.last(&1) >= newest - @overlap_s))
    }

    if at_field do
      at =
        [cursor[at_field], top[at_field] | Enum.map(rows, & &1["updated_at"])]
        |> Enum.filter(&GitHubEvents.unix/1)
        |> Enum.max_by(&GitHubEvents.unix/1, fn -> nil end)

      Map.put(fields, at_field, at)
    else
      fields
    end
  end

  defp since(nil), do: ""

  defp since(at) do
    case GitHubEvents.unix(at) do
      nil ->
        ""

      seconds ->
        from = DateTime.from_unix!(seconds - @overlap_s) |> DateTime.to_iso8601()
        "&since=" <> URI.encode_www_form(from)
    end
  end

  # The issue events endpoint takes no sort, and its paging and cursor rest on
  # GitHub listing it newest first, as it does today. Were that ever to change,
  # every later look would read only events older than the cursor and labels
  # would stop starting flows, so an order that is not newest first is an error
  # the flow shows rather than a quiet stop.
  defp newest_first?(rows) do
    ids = for %{"id" => id} when is_integer(id) <- rows, do: id
    ids == Enum.sort(ids, :desc)
  end

  # The pages of one feed's range: `{:ok, fresh rows, :done | {:more, page to
  # carry on from}, etag}`, at most `@max_pages` asked a look. Only a first page
  # is asked with the ETag of its last answer, for the same endpoint: a 304 says
  # that page is the one already read, so nothing is new. That holds only of a
  # range read from page 1 whose reach ended there: a row coming in late on a
  # later page, or one a range carried on from met on page 1 and left for the
  # next look, changes nothing page 1 shows. Any other range keeps no ETag, so
  # the next look reads page 1 whole.
  #
  # A new range reads from page 1. One carried on first finds where its unread
  # rows begin, because rows deleted above since the last look shift them up by
  # as many places, a page or more: it asks the page before where it stopped,
  # and steps back a page at a time while the page holds no row it has read (at
  # or above `low`; an empty page holds none), down to page 1. A page holding
  # one has its unread rows on it or after it, so the range reads on from there.
  # With fewer than a page deleted that is the first page asked, so only
  # deletions cost more, and every page asked counts toward the cap.
  defp pages(walk, nil, etag) do
    known = with {endpoint, tag} when endpoint == walk.endpoint <- etag, do: tag, else: (_ -> nil)
    forward(Map.put(walk, :known, known), 1, 1 + @max_pages, etag, [], [])
  end

  defp pages(walk, %{"page" => stopped, "low" => low}, etag),
    do: back(Map.put(walk, :known, nil), stopped - 1, low, @max_pages, etag)

  # `left`: the pages this look may still ask, this one among them.
  defp back(walk, page, low, left, etag) do
    case fetch(walk, page, etag) do
      {:ok, rows, _page_one} ->
        read? = Enum.any?(rows, &((row_id(walk.name, &1) || low - 1) >= low))

        cond do
          page == 1 or read? -> take(walk, page, rows, page + left, etag, [])
          left == 1 -> {:ok, [], {:more, page}, etag}
          true -> back(walk, page - 1, low, left - 1, etag)
        end

      other ->
        stop(other, [])
    end
  end

  # Pages from `page` up to, not including, `limit`; `above` is the page before.
  defp forward(_walk, page, limit, etag, all, _above) when page >= limit,
    do: {:ok, all, {:more, page}, etag}

  defp forward(walk, page, limit, etag, all, above) do
    with {:ok, rows, etag} <- fetch(walk, page, etag),
         :ok <- in_order(walk, above, rows) do
      take(walk, page, rows, limit, etag, all)
    else
      other -> stop(other, all)
    end
  end

  # A page's rows not read in this range; short, or reaching what was read
  # before, the range is whole.
  defp take(walk, page, rows, limit, etag, all) do
    all = all ++ Enum.filter(rows, walk.fresh?)

    cond do
      length(rows) < per_page() ->
        {:ok, all, :done, etag}

      Enum.all?(rows, &(not walk.fresh?.(&1) or walk.reach?.(&1))) ->
        forward(walk, page + 1, limit, if(page == 1, do: nil, else: etag), all, rows)

      true ->
        peek(walk, page + 1, rows, all, etag)
    end
  end

  # A range of issue events ending on a full page asks the page after it too, to
  # find it lists nothing newer (`in_order/3`): what is past where a range ends
  # is never read, so an order gone wrong there would otherwise go unseen.
  defp peek(%{name: "events"} = walk, page, above, all, etag) do
    with {:ok, rows, _} <- fetch(walk, page, etag),
         :ok <- in_order(walk, above, rows) do
      {:ok, all, :done, etag}
    end
  end

  defp peek(_walk, _page, _above, all, etag), do: {:ok, all, :done, etag}

  # Issue events newest first across a page boundary too: a page's first is no
  # newer than the last of the page asked before it. Rows coming in or going
  # between the two asks only shift the later page's first older.
  defp in_order(%{name: "events"}, [_ | _] = above, [first | _]) do
    if newest_first?([List.last(above), first]), do: :ok, else: {:error, @oldest_first}
  end

  defp in_order(_walk, _above, _rows), do: :ok

  defp stop({:done, etag}, all), do: {:ok, all, :done, etag}
  defp stop(error, _all), do: error

  # One page: `{:ok, rows, etag}`, `{:done, etag}` for a 304, or `{:error, reason}`.
  defp fetch(walk, page, etag) do
    ask = if page == 1, do: walk.endpoint, else: walk.endpoint <> "&page=#{page}"

    case api(walk.repo, ask, if(page == 1, do: walk.known)) do
      :not_modified ->
        {:done, etag}

      {:ok, rows, tag} when is_list(rows) ->
        cond do
          walk.name == "events" and not newest_first?(rows) -> {:error, @oldest_first}
          page == 1 -> {:ok, rows, {walk.endpoint, tag}}
          true -> {:ok, rows, etag}
        end

      {:ok, _other, _tag} ->
        {:error, "GitHub answered something HAL-C2 could not read."}

      {:error, _} = error ->
        error
    end
  end

  defp api(repo, endpoint, etag) do
    case Application.get_env(:hal_c2, :flow_github_api) do
      fake when is_function(fake, 3) ->
        case fake.(repo, endpoint, etag) do
          {:ok, value} -> {:ok, value, nil}
          answer -> answer
        end

      _ ->
        gh(repo, endpoint, etag)
    end
  end

  defp gh(repo, endpoint, etag) do
    args = ["api", endpoint, "--hostname", repo["host"]]
    opts = [host: repo["host"], max_bytes: 8_000_000, etag: etag]

    case HalC2.GitHub.gh(System.tmp_dir!(), args, opts) do
      {:ok, :not_modified} ->
        :not_modified

      {:ok, out, tag} ->
        case JSON.decode(out) do
          {:ok, value} -> {:ok, value, tag}
          _ -> {:error, "GitHub answered something HAL-C2 could not read."}
        end

      {:error, {:not_found, _}} ->
        {:error, "GitHub has no such repository, or this machine's gh sign-in cannot see it."}

      {:error, {_reason, detail}} ->
        {:error, if(is_binary(detail), do: detail, else: inspect(detail))}
    end
  end
end
