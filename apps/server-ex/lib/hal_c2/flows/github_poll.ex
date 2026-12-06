defmodule HalC2.Flows.GitHubPoll do
  @moduledoc """
  Watches GitHub for the flows whose `trigger.github` nodes are armed and
  starts them on what is new (`HalC2.Flows.GitHubEvents`).

  Each repository is one watch, looked at once per round however many flows
  watch it, on the shortest interval any of them asks for. A look reads two
  feeds, the issues and pull requests and the comments, each sorted by when
  GitHub last changed a row, oldest first, from the feed's cursor. Opening an
  item, commenting on it and putting a label on it all change it, so when some
  node hears labels the look also asks each item it found changed for its issue
  events, where a label put on shows. Every ask goes through the one way the MC
  runs `gh` (`HalC2.GitHub.gh/3`), so it passes the rate-limit gate that keeps a
  tenth of the quota for what the user asks for. A feed's first ask carries the
  ETag of the last one when that one answered the whole feed: the ask stays the
  same while nothing changes, and a 304 costs no quota, so a quiet repository
  costs one 304 a feed. The MC's pull-request sync answers only the pull
  requests a thread is linked to, so nothing there can be reused.

  A feed's cursor (`at`) is the newest change it read. A look asks from
  `@overlap_s` before it, as GitHub can show a change a little after a newer
  one, and skips the rows read before as they were (`seen`, those in that
  window: an item's labels are part of how it was, so a label put on in the
  second it was read makes it new again). Each ask reads from a second before
  where it means to, as GitHub's `since` may leave out that second, and each
  next ask in a look starts from the last row's change time rather than a page
  number, so rows changed or deleted meanwhile move none past it. A page all
  changed in one second is followed by its next page, where a row deleted above
  shifts one past unread, so a look that pages through a second holds there
  (`held`): the next look reads that second again, with where this one took
  events from (`from`), and holds it again while each read finds rows there the
  last missed (`settle/4`). A look reads at most `@max_pages` pages of rows it had
  not read, and asks at most `@event_pages` pages of issue events, an item's long
  history included (`labels/4`), and the next carries on from where it got to.
  The items changed in the newest second a look read have their events read
  once more by the next, as a label can come and go within that second without
  the item changing again. What a row holds is new when it happened at or after
  where the look reads from, or, after a look that did not reach the end, where
  that one read from (`from`): an old item changed again is not opened again,
  and nothing a feed has passed is told twice.

  Who listens is what `HalC2.Flows.Live` armed: each node with the moment it
  was armed, read from the registry after GitHub answered, so a node armed
  during a look is in it from its own moment. Every flow that is on but has no
  Live running (the flows starting, a Live that crashed or could not start) is
  started first. The cursor moves only once every node watching the repository
  in a flow that is on and not held has an arm record and heard the look under
  the arm it names: one armed again meanwhile, not yet armed, or whose flow could
  not start hears it on a later look. A flow that cannot start says so, and the
  flows beside it hear at most `@max_pages` pages past the cursor until it
  starts or is turned off. A look whose events were not all taken (a Live that
  did not answer, a comment's item GitHub would not send) keeps the cursor too,
  and the next look delivers them again under the same receipt keys, so nothing
  starts twice. The watches are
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
  alias HalC2.{PullRequests, Store, Streams}

  @prefix "flow-github:"
  @feeds ["issues", "comments"]
  @max_pages 5
  @event_pages 20
  # GitHub can show a change a little after a newer one; a look asks from this
  # far behind its cursor, and `seen` drops the rows it read before.
  @overlap_s 600
  @unreadable "GitHub answered something HAL-C2 could not read."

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
    {:ok, %{watches: watches, polled: %{}, etags: %{}, errors: %{}}}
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

    state =
      Enum.reduce(watchers(), state, fn {key, found}, state ->
        if due?.(key, found) do
          polled = Map.put(state.polled, key, System.monotonic_time(:millisecond))
          look(%{state | polled: polled}, key, found)
        else
          state
        end
      end)

    show(state, failed)
  end

  # A watch whose repository no arm names any more goes, with its cursor and
  # ETags: whoever watches it next starts from when they were armed.
  defp forget_unarmed(state) do
    named = MapSet.new(arms(), fn {_flow, _node, key, _id} -> key end)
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

  # The arm records (`HalC2.Flows.Live`) of the flows that are on:
  # `{flowId, nodeId, repositoryKey, armId}`. An off flow's record left by a Live that
  # could not drop it holds back nothing; its flow's next Live drops it.
  defp arms do
    on = for flow <- Flows.list(), flow["enabled"] == true, into: MapSet.new(), do: flow["id"]

    for {meta, text} <- Store.metas(Store.path(), "flow-github-arm:"),
        [_, flow_id, node_id] <- [String.split(meta, ":")],
        flow_id in on,
        {:ok, %{"key" => key} = arm} <- [JSON.decode(text)],
        do: {flow_id, node_id, key, arm["id"]}
  end

  # Every flow that is on with no Live (the flows still starting, a Live that crashed
  # or could not start) is started: it arms its triggers, the GitHub ones from their
  # records' moment. Answers why each that could not start did not, by flow id;
  # every round tries again.
  defp wake do
    for flow <- Flows.list(),
        flow["enabled"] == true,
        not Live.running?(flow["id"]),
        reduce: %{} do
      failed ->
        try do
          Live.ensure(flow["id"])
          failed
        catch
          :exit, {:not_started, message} -> Map.put(failed, flow["id"], message)
          :exit, _ -> failed
        end
    end
  end

  # Whether every node with an arm record on `key` heard the look under the arm its
  # record names now, and every node watching `key` in a flow that is on and not
  # held has one: a node armed again since, not yet armed, or whose flow could not
  # start hears it on a later look, so the cursor waits for it.
  defp all_heard?(key, listeners) do
    heard =
      MapSet.new(listeners, fn {flow_id, node_id, _, {_, _, id}} -> {flow_id, node_id, id} end)

    arms = arms()
    armed = MapSet.new(arms, fn {flow_id, node_id, k, _} -> {flow_id, node_id, k} end)

    Enum.all?(arms, fn {flow_id, node_id, k, id} ->
      k != key or {flow_id, node_id, id} in heard
    end) and
      Enum.all?(
        for(
          flow <- Flows.list(),
          flow["enabled"] == true and flow["held"] == nil,
          node <- Map.values(Flows.graph(Streams.state(Flows.stream_id(flow["id"]))).nodes),
          node["type"] == "trigger.github",
          Nodes.GitHub.repository(node["config"] || %{})["key"] == key,
          do: {flow["id"], node["id"], key}
        ),
        &(&1 in armed)
      )
  end

  # Each flow that is on shows why it could not start, or else the first error
  # among the repositories it watches, or none. What a flow shows is read from the
  # flow, as turning it on or off sets or clears it behind the poller's back.
  defp show(state, failed) do
    errors =
      for {flow_id, _, key, _} <- Enum.sort_by(arms(), &elem(&1, 2)),
          state.errors[key] != nil,
          reduce: %{},
          do: (acc -> Map.put_new(acc, flow_id, state.errors[key]))

    for flow <- Flows.list(),
        flow["enabled"] == true,
        wanted <- [failed[flow["id"]] || errors[flow["id"]]],
        flow["triggerError"] != wanted,
        do: Flows.set_trigger_error(flow["id"], wanted)

    state
  end

  defp look(state, key, %{repo: repo, watching: watching}) do
    floor =
      watching
      |> Enum.map(fn {_, _, _, {_, since, _}} -> GitHubEvents.unix(since) end)
      |> Enum.min()

    repository = repo["owner"] <> "/" <> repo["name"]

    with :on <- plugin(),
         {:ok, read} <- read(repo, state.watches[key] || %{}, floor, state.etags[key]),
         # Who listens now, not when the look began: a node armed while GitHub
         # answered hears from its own moment, and one disarmed hears nothing.
         listeners = (watchers()[key] || %{watching: []}).watching,
         {:ok, labels, issues} <- labels(repo, repository, listeners, read["issues"]),
         read = %{read | "issues" => issues},
         comments = read["comments"],
         events =
           GitHubEvents.derive(
             for(row <- issues.opened, do: item(row, repository)),
             for(
               row <- comments.new,
               made(row) >= comments.low,
               do: GitHubEvents.comment(row, repository)
             ),
             labels,
             Enum.map(issues.rows, &item(&1, repository))
           ),
         :ok <- deliver(repo, listeners, events) do
      state = %{state | errors: Map.delete(state.errors, key)}

      if all_heard?(key, listeners) do
        watch = Map.new(@feeds, &{&1, read[&1].next})
        etags = Map.new(@feeds, &{&1, read[&1].tag})
        if state.watches[key] != watch, do: Store.put_meta(@prefix <> key, JSON.encode!(watch))

        %{
          state
          | watches: Map.put(state.watches, key, watch),
            etags: Map.put(state.etags, key, etags)
        }
      else
        state
      end
    else
      # A node armed again while it was read: the next look reads for it anew.
      :rearmed -> state
      {:error, message} -> %{state | errors: Map.put(state.errors, key, message)}
    end
  end

  defp item(row, repository), do: GitHubEvents.item(row, repository)
  defp made(row), do: GitHubEvents.unix(row["created_at"]) || 0

  @doc """
  Before when each watched or armed repository's feeds can deliver nothing again, in
  unix seconds by repository key and feed (`%{"issues" => t, "comments" => t}`): nil
  for an armed one whose feeds have no cursor yet. A GitHub receipt written before its
  feed's time is of an event no later look delivers again, so it may go
  (`HalC2.Flows.Live`); one after it is still needed, however old, while looks keep
  failing on the same events or have not reached them.
  """
  def checked do
    watched =
      for {meta, text} <- Store.metas(Store.path(), @prefix),
          {:ok, %{} = watch} <- [JSON.decode(text)],
          into: %{},
          do: {String.replace_prefix(meta, @prefix, ""), Map.new(@feeds, &{&1, past(watch[&1])})}

    Enum.reduce(arms(), watched, fn {_, _, key, _}, acc -> Map.put_new(acc, key, nil) end)
  end

  # Where the feed's next look takes events from, less `@overlap_s` again for
  # GitHub's clock and the MC's to differ.
  defp past(%{"from" => from}) when is_integer(from), do: from - @overlap_s
  defp past(%{"at" => at}) when is_integer(at), do: at - 2 * @overlap_s
  defp past(_feed), do: nil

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

  # A label put on as its item opened is part of the opening's run, for a node
  # whose opening started one under the turning on it is armed under: one opened
  # before the node hears from was another's (`Nodes.GitHub.opening_key/3`).
  defp fire_all(repo, event, hearing) do
    Enum.reduce_while(hearing, :ok, fn {flow_id, node_id, config, {_, since, _} = arm}, :ok ->
      opening = Nodes.GitHub.opening_key(node_id, repo, event)
      heard? = GitHubEvents.heard_since?(%{"at" => event["item"]["createdAt"]}, since)

      cond do
        not Nodes.GitHub.hears?(config, event) ->
          {:cont, :ok}

        opening != nil and heard? and Live.receipt(flow_id, opening) != nil ->
          {:cont, :ok}

        true ->
          case fire(flow_id, %{
                 node_id: node_id,
                 payload: event,
                 key: Nodes.GitHub.key(node_id, repo, event),
                 arm: arm,
                 summary: Nodes.GitHub.text(event),
                 coalesce: false
               }) do
            :ok -> {:cont, :ok}
            failed -> {:halt, failed}
          end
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
            {:error, reason} -> {:error, reason}
            _other -> {:error, @unreadable}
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

  # Both feeds of one look: `{:ok, %{feed => read}}`, each read
  # `%{rows:, new:, opened:, low:, next:, tag:}`: every row read, one a change; those
  # no look read as they are; of those, the items opened at or after `low` that no
  # look read since they opened (one read again holds labels put on since, not
  # what it opened with); the time from which what they hold is new; the feed's
  # cursor once they are taken; and the ETag of its first ask.
  defp read(repo, watch, floor, etags) do
    Enum.reduce_while(@feeds, {:ok, %{}}, fn name, {:ok, read} ->
      case read_feed(repo, name, watch[name] || %{}, floor, (etags || %{})[name]) do
        {:ok, feed} ->
          {:cont, {:ok, Map.put(read, name, feed)}}

        {:error, reason} ->
          {:halt,
           {:error, "Could not read #{repo["owner"]}/#{repo["name"]} on GitHub: #{reason}"}}
      end
    end)
  end

  defp read_feed(repo, name, feed, floor, etag) do
    cursor = feed["at"] || floor
    start = cursor - @overlap_s
    seen = MapSet.new(feed["seen"] || [], &List.to_tuple/1)
    first = endpoint(repo, name, start - 1, 1)
    known = with {^first, tag} <- etag, do: tag, else: (_ -> nil)
    walk = %{repo: repo, name: name, seen: seen, known: known}
    low = feed["from"] || start
    feed = %{name: name, cursor: cursor, low: low, seen: seen, stepped: [], feed: feed}

    case pages(walk, start - 1, 1, @max_pages, {[], MapSet.new(), []}) do
      :not_modified ->
        {:ok, %{rows: [], new: [], opened: [], low: low, next: feed.feed, tag: etag, feed: feed}}

      {:ok, rows, whole?, tag, stepped} ->
        {:ok, settle(Map.put(feed, :stepped, stepped), rows, whole?, tag && {first, tag})}

      {:error, _} = error ->
        error
    end
  end

  # What a feed's rows, as read in order, come to (`read/4`). Read page by page, a
  # second's rows shift when one above goes between asks, and one passes unread.
  # So a look that paged through a second by page number holds there (`held`):
  # it moves its cursor no further than the next look starts at that second, and
  # keeps `low` for it, so the next reads that second again, events and all. That
  # one moves on unless it found rows there the last had not read, or paged
  # through a later second; one that reads the second without paging moves on too.
  defp settle(feed, rows, whole?, tag) do
    %{name: name, cursor: cursor, low: low, seen: seen, stepped: stepped} = feed
    new = Enum.reject(rows, &MapSet.member?(seen, change(name, &1)))
    held = hold(stepped, feed.feed["held"], cursor, new)
    at = Enum.max([cursor | Enum.map(rows, &changed/1)])
    at = if held, do: min(at, held - 1 + @overlap_s), else: at

    # The next look asks from a second before its window.
    kept =
      rows
      |> Enum.map(&change(name, &1))
      |> MapSet.new()
      |> MapSet.union(seen)
      |> Enum.filter(&(elem(&1, 1) >= at - @overlap_s - 1))
      |> Enum.sort()
      |> Enum.map(&Tuple.to_list/1)

    next = %{
      "at" => at,
      "seen" => kept,
      "from" => if(whole? and held == nil, do: nil, else: low),
      "held" => held
    }

    opened =
      for row <- new,
          made(row) >= low,
          not Enum.any?(seen, &(elem(&1, 0) == row["number"] and elem(&1, 1) >= made(row))),
          do: row

    %{rows: rows, new: new, opened: opened, low: low, next: next, tag: tag, feed: feed}
  end

  # The second a look holds at: the earliest it paged through by page number past
  # the one the last look held (with none, at or past its cursor), or that one
  # again when this look found rows in it the last had not read. Never behind where
  # the cursor is held now, so the cursor does not go back.
  defp hold(stepped, held, cursor, new) do
    stepped
    |> Enum.filter(fn second ->
      if held,
        do: second > held or (second == held and Enum.any?(new, &(changed(&1) == second))),
        else: second >= cursor
    end)
    |> Enum.min(fn -> nil end)
  end

  # The pages asked from `since` (unix, a second before what is wanted, as GitHub's
  # `since` may leave its own second out): `{:ok, rows, read to the end?, etag,
  # stepped}`, the ETag only when the first page was the whole feed, or
  # `:not_modified` when it is the one read before. After a full page the next ask
  # starts from its last row's change, or with the page all changed in that second,
  # asks the page after it. A page holding only rows read before costs nothing of
  # the `left` a look may read, so a window full of them never keeps a feed from
  # moving on. `stepped` is every second it paged through by page number.
  defp pages(walk, since, page, left, {rows, taken, stepped}) do
    first? = rows == []

    case api(walk.repo, endpoint(walk.repo, walk.name, since, page), if(first?, do: walk.known)) do
      :not_modified when first? ->
        :not_modified

      {:ok, answer, tag} when is_list(answer) ->
        fresh = Enum.reject(answer, &MapSet.member?(taken, change(walk.name, &1)))
        taken = MapSet.union(taken, MapSet.new(fresh, &change(walk.name, &1)))

        left =
          if Enum.any?(fresh, &(change(walk.name, &1) not in walk.seen)), do: left - 1, else: left

        rows = rows ++ fresh
        last = answer |> List.last() |> changed()

        cond do
          length(answer) < per_page() ->
            {:ok, rows, true, if(first?, do: tag), stepped}

          left == 0 ->
            {:ok, rows, false, nil, stepped}

          last - 1 <= since ->
            pages(walk, since, page + 1, left, {rows, taken, [last | stepped]})

          true ->
            pages(walk, last - 1, 1, left, {rows, taken, stepped})
        end

      {:error, _} = error ->
        error

      _other ->
        {:error, @unreadable}
    end
  end

  defp endpoint(repo, name, since, page) do
    feed = if name == "issues", do: "issues?state=all&", else: "issues/comments?"
    since = since |> DateTime.from_unix!() |> DateTime.to_iso8601() |> URI.encode_www_form()

    "repos/#{repo["owner"]}/#{repo["name"]}/#{feed}sort=updated&direction=asc" <>
      "&per_page=#{per_page()}&since=#{since}" <> if(page > 1, do: "&page=#{page}", else: "")
  end

  defp per_page, do: Application.get_env(:hal_c2, :flow_github_per_page, 100)

  # A row as read: an item with its labels, so one labelled in the second it was
  # read is read anew; a comment by its id.
  defp change("issues", row),
    do: {row["number"], changed(row), :erlang.phash2(Enum.sort(item(row, nil)["labels"]))}

  defp change(_feed, row), do: {row["id"], changed(row)}
  defp changed(row), do: GitHubEvents.unix(row["updated_at"]) || 0

  # The labels put on the items a look read anew, at or after `low`, when some node
  # hears labels: `{:ok, labels, issues}`. GitHub lists an item's issue events
  # without a `since`, so each is read to its end, `@event_pages` pages a look at
  # most: an item left part read is read on from that page first on the next look
  # (`"events"`), and the issues this look read stop before it, so the cursor waits.
  # A label put on and taken off in the second the look read its item leaves the
  # item as it was read, so the items in the newest second a look read have their
  # events read again on the next look, whatever the feed answers, until a look
  # reads none new there (`"labelled"`, the second so read).
  defp labels(repo, repository, listeners, issues) do
    if Enum.any?(listeners, fn {_, _, config, _} ->
         Nodes.GitHub.hears_kind?(config, "labelled")
       end) do
      %{seen: seen, feed: was} = issues.feed
      top = seen |> Enum.map(&elem(&1, 1)) |> Enum.max(fn -> nil end)
      new = Enum.map(issues.new, & &1["number"])
      again = if was["labelled"] == top, do: [], else: for({n, ^top, _} <- seen, do: n)
      numbers = Enum.uniq(again ++ new)
      {resumed, page} = with [n, p] <- was["events"], do: {n, p}, else: (_ -> {nil, 1})
      numbers = if resumed in numbers, do: [resumed | numbers -- [resumed]], else: numbers
      items = Map.new(Enum.reverse(issues.rows), &{&1["number"], item(&1, repository)})

      todo =
        for n <- numbers,
            do:
              {n, items[n] || GitHubEvents.bare(repository, n),
               if(n == resumed, do: page, else: 1), n not in new}

      case scan(repo, issues.low, todo, @event_pages, {[], false}) do
        {:ok, {found, missed?}} ->
          top =
            (issues.next["seen"] || []) |> Enum.map(&Enum.at(&1, 1)) |> Enum.max(fn -> nil end)

          read = if missed? or Enum.any?(issues.new, &(changed(&1) == top)), do: nil, else: top
          {:ok, found, put(issues, %{"labelled" => read, "events" => nil})}

        {:stop, {found, _}, [{number, _, page, _} | _] = left} ->
          unread = MapSet.new(left, &elem(&1, 0))

          # An item read again only in case is of the last look's newest second,
          # which stays the newest second read while this look keeps no row.
          rows =
            if Enum.any?(left, &elem(&1, 3)),
              do: [],
              else: Enum.take_while(issues.rows, &(&1["number"] not in unread))

          issues = settle(issues.feed, rows, false, nil)
          {:ok, found, put(issues, %{"labelled" => nil, "events" => [number, page]})}

        {:error, _} = error ->
          error
      end
    else
      {:ok, [], issues}
    end
  end

  defp put(issues, fields), do: %{issues | next: Map.merge(issues.next, fields)}

  # Each item's labels from its page, `{labels, whether one read again failed}`, until
  # the pages run out. An item read again only in case (`labels/4`) that GitHub
  # refuses is tried again on the next look rather than holding up the feed.
  defp scan(_repo, _low, [], _left, found), do: {:ok, found}
  defp scan(_repo, _low, todo, left, found) when left <= 0, do: {:stop, found, todo}

  defp scan(repo, low, [{number, item, page, again?} | rest], left, {found, missed?}) do
    case issue_events(repo, number, page, left) do
      {:ok, raw, asked, next} ->
        found =
          found ++
            for event <- raw,
                label <- [GitHubEvents.labelled(event, item)],
                label != nil and (GitHubEvents.unix(label["at"]) || 0) >= low,
                do: label

        if next,
          do: {:stop, {found, missed?}, [{number, item, next, again?} | rest]},
          else: scan(repo, low, rest, left - asked, {found, missed?})

      {:error, _} when again? ->
        scan(repo, low, rest, left - 1, {found, true})

      {:error, reason} ->
        {:error,
         "Could not read ##{number} in #{repo["owner"]}/#{repo["name"]} on GitHub: #{reason}"}
    end
  end

  # An item's issue events from `page`, at most `left` pages: `{:ok, events, pages
  # asked, the page to read on from, or nil at the end}`.
  defp issue_events(repo, number, page, left) do
    ask =
      "repos/#{repo["owner"]}/#{repo["name"]}/issues/#{number}/events?per_page=#{per_page()}" <>
        if(page > 1, do: "&page=#{page}", else: "")

    case api(repo, ask, nil) do
      {:ok, rows, _} when is_list(rows) ->
        cond do
          length(rows) < per_page() ->
            {:ok, rows, 1, nil}

          left <= 1 ->
            {:ok, rows, 1, page + 1}

          true ->
            with {:ok, more, asked, next} <- issue_events(repo, number, page + 1, left - 1),
                 do: {:ok, rows ++ more, asked + 1, next}
        end

      {:error, _} = error ->
        error

      _other ->
        {:error, @unreadable}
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
          _ -> {:error, @unreadable}
        end

      {:error, {:not_found, _}} ->
        {:error, "GitHub has no such repository, or this machine's gh sign-in cannot see it."}

      {:error, {_reason, detail}} ->
        {:error, if(is_binary(detail), do: detail, else: inspect(detail))}
    end
  end
end
