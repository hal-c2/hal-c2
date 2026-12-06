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
  one, and skips the rows read before with the same change time (`seen`, those
  in that window). Each next ask in a look starts from the last row's change
  time rather than a page number, so rows changed or deleted meanwhile move none
  past it. A page all changed in one second is followed by its next page, where
  a row deleted above shifts one past unread, so the first look to page through
  a second moves its cursor no further than the next look reads that second
  again. A look reads at most `@max_pages` pages of rows it had not read, and
  the next carries on from where it got to. What a row holds is new when it
  happened at or after where the look reads from, or, after a look that did not
  reach the end, where that one read from (`from`): an old item changed again
  is not opened again, and nothing a feed has passed is told twice.

  Who listens is what `HalC2.Flows.Live` armed: each node with the moment it
  was armed, read from the registry after GitHub answered, so a node armed
  during a look is in it from its own moment. A node whose record names it but
  whose Live is not running (the flows starting, a Live that crashed) is woken
  first. The cursor moves only once every node with an arm record on the
  repository heard the look under the arm its record names: one armed again
  meanwhile, not yet armed, or whose flow could not start hears it on a later
  look. A flow that cannot start says so, and the flows beside it hear at most
  `@max_pages` pages past the cursor until it starts or is turned off. A look
  whose events were not all taken (a Live that did not answer, a comment's item
  GitHub would not send) keeps the cursor too, and the next look delivers them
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
  @feeds ["issues", "comments"]
  @max_pages 5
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

  # The arm records (`HalC2.Flows.Live`): `{flowId, nodeId, repositoryKey, armId}`.
  defp arms do
    for {meta, text} <- Store.metas(Store.path(), "flow-github-arm:"),
        [_, flow_id, node_id] <- [String.split(meta, ":")],
        {:ok, %{"key" => key} = arm} <- [JSON.decode(text)],
        do: {flow_id, node_id, key, arm["id"]}
  end

  # A node with an arm record but no Live arming it (the flows still starting, or
  # a Live that crashed) is woken: its Live arms it from the record's moment as it
  # starts, or drops the record of a flow no longer on. Answers why each flow that
  # could not start did not, by flow id. Their records stay, as only a Live writes
  # or drops them, and every round tries again.
  defp wake do
    armed = MapSet.new(Live.armed(:github), fn {flow_id, node_id, _, _} -> {flow_id, node_id} end)

    for({flow_id, node_id, _, _} <- arms(), {flow_id, node_id} not in armed, do: flow_id)
    |> Enum.uniq()
    |> Enum.reduce(%{}, fn flow_id, failed ->
      try do
        Live.ensure(flow_id)
        failed
      catch
        :exit, {:not_started, message} -> Map.put(failed, flow_id, message)
        :exit, _ -> failed
      end
    end)
  end

  # Whether every node with an arm record on `key` heard the look under the arm its
  # record names now: one armed again since, not yet armed, or whose flow could not
  # start hears it on a later look, so the cursor waits for it.
  defp all_heard?(key, listeners) do
    heard =
      MapSet.new(listeners, fn {flow_id, node_id, _, {_, _, id}} -> {flow_id, node_id, id} end)

    Enum.all?(arms(), fn {flow_id, node_id, k, id} ->
      k != key or {flow_id, node_id, id} in heard
    end)
  end

  # Each flow with an arm shows why it could not start, or else the first error
  # among the repositories it watches, or none; a flow with no arm left is
  # cleared. What a flow shows is read from the flow, as turning it off clears it
  # behind the poller's back.
  defp show(state, failed) do
    wanted =
      for {flow_id, _, key, _} <- Enum.sort_by(arms(), &elem(&1, 2)), reduce: %{} do
        acc ->
          Map.update(
            acc,
            flow_id,
            failed[flow_id] || state.errors[key],
            &(&1 || state.errors[key])
          )
      end

    for flow_id <- Enum.uniq(Map.keys(wanted) ++ state.shown),
        (Flows.get(flow_id) || %{})["triggerError"] != wanted[flow_id],
        do: Flows.set_trigger_error(flow_id, wanted[flow_id])

    %{state | shown: Map.keys(wanted)}
  end

  defp look(state, key, %{repo: repo, watching: watching}) do
    floor =
      watching
      |> Enum.map(fn {_, _, _, {_, since, _}} -> GitHubEvents.unix(since) end)
      |> Enum.min()

    repository = repo["owner"] <> "/" <> repo["name"]

    with :on <- plugin(),
         {:ok, read, etags} <- read(repo, state.watches[key] || %{}, floor, state.etags[key]),
         # Who listens now, not when the look began: a node armed while GitHub
         # answered hears from its own moment, and one disarmed hears nothing.
         listeners = (watchers()[key] || %{watching: []}).watching,
         issues = read["issues"],
         comments = read["comments"],
         {:ok, labels} <- labels(repo, repository, listeners, issues),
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

  defp fire_all(repo, event, hearing) do
    Enum.reduce_while(hearing, :ok, fn {flow_id, node_id, config, arm}, :ok ->
      if Nodes.GitHub.hears?(config, event) do
        key = Nodes.GitHub.key(node_id, repo, event)

        # A label its item opened with answers the opening's run, once
        # under the same arm (`Nodes.GitHub.also/5`).
        also =
          Nodes.GitHub.also(
            node_id,
            repo,
            event,
            elem(arm, 2),
            &(Live.receipt(flow_id, &1) != nil)
          )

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

  # Both feeds of one look: `{:ok, %{feed => read}, etags}`, each read
  # `%{rows:, new:, opened:, low:, next:}`: every row read, one a change; those
  # no look read before; of those, the items opened at or after `low` that no
  # look read since they opened (one read again holds labels put on since, not
  # what it opened with); the time from which what they hold is new; and the
  # feed's cursor once they are taken.
  defp read(repo, watch, floor, etags) do
    Enum.reduce_while(@feeds, {:ok, %{}, %{}}, fn name, {:ok, read, tags} ->
      case read_feed(repo, name, watch[name] || %{}, floor, (etags || %{})[name]) do
        {:ok, feed, tag} ->
          {:cont, {:ok, Map.put(read, name, feed), Map.put(tags, name, tag)}}

        {:error, reason} ->
          {:halt,
           {:error, "Could not read #{repo["owner"]}/#{repo["name"]} on GitHub: #{reason}"}}
      end
    end)
  end

  defp read_feed(repo, name, feed, floor, etag) do
    start = (feed["at"] || floor) - @overlap_s
    low = feed["from"] || start
    seen = MapSet.new(feed["seen"] || [], &List.to_tuple/1)
    first = endpoint(repo, name, start, 1)
    known = with {^first, tag} <- etag, do: tag, else: (_ -> nil)
    walk = %{repo: repo, name: name, seen: seen, known: known}

    case pages(walk, start, 1, @max_pages, {[], MapSet.new(), nil}) do
      :not_modified ->
        {:ok, %{rows: [], new: [], opened: [], low: low, next: feed}, etag}

      {:ok, rows, whole?, tag, stepped} ->
        at = Enum.max([feed["at"] || floor | Enum.map(rows, &changed/1)])

        # Read page by page, a second's rows shift when one above goes between
        # asks, and one passes unread. The first look to read that second past
        # where the last stopped moves on no further than the next starts at it,
        # so the next reads it whole again; that one moves on.
        at =
          if stepped != nil and stepped >= (feed["at"] || floor),
            do: min(at, stepped + @overlap_s),
            else: at

        seen =
          rows
          |> Enum.map(&change(name, &1))
          |> MapSet.new()
          |> MapSet.union(seen)
          |> Enum.filter(fn {_id, changed} -> changed >= at - @overlap_s end)
          |> Enum.sort()
          |> Enum.map(&Tuple.to_list/1)

        next = %{"at" => at, "seen" => seen, "from" => if(whole?, do: nil, else: low)}
        new = Enum.reject(rows, &MapSet.member?(walk.seen, change(name, &1)))

        opened =
          for row <- new,
              made(row) >= low,
              not Enum.any?(walk.seen, fn {id, at} -> id == row["number"] and at >= made(row) end),
              do: row

        {:ok, %{rows: rows, new: new, opened: opened, low: low, next: next}, tag && {first, tag}}

      {:error, _} = error ->
        error
    end
  end

  # The pages from `since` (unix): `{:ok, rows, read to the end?, etag}`, the ETag
  # only when the first page was the whole feed, or `:not_modified` when it is the
  # one read before. After a full page the next ask starts from its last row's
  # change, or with the page all changed in one second, asks the page after it.
  # A page holding only rows read before costs nothing of the `left` a look may
  # read, so a window full of them never keeps a feed from moving on. `stepped` is
  # the first second it asked past the first page of.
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
          length(answer) < per_page() -> {:ok, rows, true, if(first?, do: tag), stepped}
          left == 0 -> {:ok, rows, false, nil, stepped}
          last <= since -> pages(walk, since, page + 1, left, {rows, taken, stepped || since})
          true -> pages(walk, last, 1, left, {rows, taken, stepped})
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

  defp change("issues", row), do: {row["number"], changed(row)}
  defp change(_feed, row), do: {row["id"], changed(row)}
  defp changed(row), do: GitHubEvents.unix(row["updated_at"]) || 0

  # The labels put on the items a look found changed, at or after `low`, when some
  # node hears labels. GitHub lists an item's issue events oldest first and takes
  # no `since`, so each is read to its end.
  defp labels(repo, repository, listeners, issues) do
    if Enum.any?(listeners, fn {_, _, config, _} ->
         Nodes.GitHub.hears_kind?(config, "labelled")
       end) do
      issues.new
      |> Map.new(&{&1["number"], &1})
      |> Enum.reduce_while({:ok, []}, fn {number, row}, {:ok, found} ->
        case issue_events(repo, number, 1, []) do
          {:ok, raw} ->
            item = item(row, repository)

            labels =
              for event <- raw,
                  label <- [GitHubEvents.labelled(event, item)],
                  label != nil and (GitHubEvents.unix(label["at"]) || 0) >= issues.low,
                  do: label

            {:cont, {:ok, found ++ labels}}

          {:error, reason} ->
            {:halt,
             {:error,
              "Could not read ##{number} in #{repo["owner"]}/#{repo["name"]} on GitHub: #{reason}"}}
        end
      end)
    else
      {:ok, []}
    end
  end

  defp issue_events(repo, number, page, all) do
    ask =
      "repos/#{repo["owner"]}/#{repo["name"]}/issues/#{number}/events?per_page=#{per_page()}" <>
        if(page > 1, do: "&page=#{page}", else: "")

    case api(repo, ask, nil) do
      {:ok, rows, _} when is_list(rows) ->
        if length(rows) < per_page(),
          do: {:ok, all ++ rows},
          else: issue_events(repo, number, page + 1, all ++ rows)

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
