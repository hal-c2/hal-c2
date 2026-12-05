defmodule HalC2.Flows.GitHubPoll do
  @moduledoc """
  Watches GitHub for the flows whose `trigger.github` nodes are armed and
  starts them on what is new (`HalC2.Flows.GitHubEvents`).

  Each repository is one watch, looked at once per round however many flows
  watch it, on the shortest interval any of them asks for. A look is three
  reads through the one way the MC runs `gh` (`HalC2.GitHub.gh/3`), so every
  one passes the rate-limit gate that keeps a tenth of the quota for what the
  user asks for: the issues and pull requests updated since the cursor, the
  comments since it, and the issue events (where a label put on shows, with
  its item). Each first page is asked with the ETag of its last answer, and a
  304 costs no quota. The MC's pull-request sync answers only the pull
  requests a thread is linked to, so nothing there can be reused.

  A Live joins its trigger nodes when it arms them and takes them out when its
  flow goes off, is held or deleted, or a node stops watching (`join/4`,
  `leave/3`). This process is the only writer of the watches, kept in the
  store's meta (`flow-github:<host>/<owner>/<name>`), so a restart resumes
  from the cursor without replaying, and the events GitHub saw while the MC
  was down still start the flows that were on. Every flow's receipts
  (`HalC2.Flows.Live`) refuse an event a second time as well.

  A look that cannot read GitHub says why on every flow watching the
  repository (`triggerError` on its `flow` entity), and the next look GitHub
  answers clears it. While the github plugin is off
  (`HalC2.PullRequests.host_plugin_on?/1`) that is what the flow says instead
  of a `gh` run.

  In tests `:flow_github_api` in the app env stands in for GitHub: a fun of the
  repository (`%{"host", "owner", "name"}`), the REST endpoint asked and the
  ETag it is asked with (or nil), answering `{:ok, decoded JSON}`,
  `{:ok, decoded JSON, etag}`, `:not_modified` or `{:error, reason}`. `:flow_github_clock`
  is a fun answering the time now (a `DateTime`) and `:flow_github_poll_ms` how
  often the poller wakes to look for a repository that is due.
  """

  use GenServer

  alias HalC2.Flows
  alias HalC2.Flows.{GitHubEvents, Live, Nodes}
  alias HalC2.{PullRequests, Store}

  @prefix "flow-github:"
  @per_page 100
  @max_pages 5
  # GitHub can show a record a little after the time it carries; asks reach
  # back this far behind the newest time seen, and the ids drop the repeats.
  @overlap_s 600

  @oldest_first "GitHub listed its issue events oldest first, and HAL-C2 reads them " <>
                  "newest first, so new labels could be missed. Please report this to HAL-C2."

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "The time a node joining now listens from (ISO 8601, to the second)."
  def now do
    clock = Application.get_env(:hal_c2, :flow_github_clock)
    time = if is_function(clock, 0), do: clock.(), else: DateTime.utc_now()
    time |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end

  @doc "A trigger node of `flow_id` starts watching the repository `key` from `since`."
  def join(flow_id, node_id, key, since),
    do: cast({:join, GitHubEvents.member(flow_id, node_id), key, since})

  @doc "A trigger node of `flow_id` stops watching the repository `key`."
  def leave(flow_id, node_id, key), do: cast({:leave, GitHubEvents.member(flow_id, node_id), key})

  @doc "Looks at every watched repository once now, due or not, and waits for it."
  def poll_now do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.call(pid, :poll_now, 120_000)
    end
  end

  defp cast(message) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, message)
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
    {:ok, %{watches: watches, polled: %{}, etags: %{}}}
  end

  @impl true
  def handle_cast({:join, member, key, since}, state) do
    watch = state.watches[key] || GitHubEvents.watch()
    {:noreply, put_watch(state, key, GitHubEvents.join(watch, member, since))}
  end

  def handle_cast({:leave, member, key}, state) do
    state =
      case state.watches[key] do
        nil -> state
        watch -> put_watch(state, key, GitHubEvents.leave(watch, member))
      end

    # A flow that watches nothing any more has nothing to say about GitHub.
    flow = GitHubEvents.member_flow(member)

    unless Enum.any?(state.watches, fn {_, w} ->
             Enum.any?(Map.keys(w["members"]), &(GitHubEvents.member_flow(&1) == flow))
           end),
           do: Flows.set_trigger_error(flow, nil)

    {:noreply, state}
  end

  @impl true
  def handle_call(:poll_now, _from, state) do
    {:reply, :ok, poll(state, Map.keys(watchers()))}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, Application.get_env(:hal_c2, :flow_github_poll_ms, 60_000))
    now = System.monotonic_time(:millisecond)

    due =
      for {key, found} <- watchers(),
          state.polled[key] == nil or now - state.polled[key] >= interval(found),
          do: key

    {:noreply, poll(state, due)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A watch with nobody in it goes, with its cursor and ETags: whoever watches
  # the repository next starts from then.
  defp put_watch(state, key, %{"members" => members}) when members == %{} do
    Store.delete_meta(@prefix <> key)

    %{
      state
      | watches: Map.delete(state.watches, key),
        etags: Map.delete(state.etags, key),
        polled: Map.delete(state.polled, key)
    }
  end

  defp put_watch(state, key, watch) do
    if state.watches[key] != watch, do: Store.put_meta(@prefix <> key, JSON.encode!(watch))
    %{state | watches: Map.put(state.watches, key, watch)}
  end

  # The armed GitHub triggers by the repository they watch:
  # `%{key => %{repo:, watching: [{flow_id, node_id, config}]}}`.
  defp watchers do
    Enum.reduce(Live.armed(:github), %{}, fn {flow_id, node_id, config}, acc ->
      case Nodes.GitHub.repository(config) do
        nil ->
          acc

        repo ->
          entry = {flow_id, node_id, config}

          Map.update(acc, repo["key"], %{repo: repo, watching: [entry]}, fn found ->
            %{found | watching: found.watching ++ [entry]}
          end)
      end
    end)
  end

  defp interval(found) do
    found.watching
    |> Enum.map(fn {_, _, config} -> Nodes.GitHub.every_ms(config) end)
    |> Enum.min()
  end

  defp poll(state, keys) do
    watching = watchers()

    Enum.reduce(keys, state, fn key, state ->
      case watching[key] do
        nil ->
          state

        found ->
          state = %{
            state
            | polled: Map.put(state.polled, key, System.monotonic_time(:millisecond))
          }

          look(state, key, found)
      end
    end)
  end

  defp look(state, key, %{repo: repo, watching: watching}) do
    # An armed node that never joined (its join was lost with a restart of this
    # process) joins now; a member whose flow is gone or off leaves.
    watch =
      Enum.reduce(watching, state.watches[key] || GitHubEvents.watch(), fn {flow_id, node_id, _},
                                                                           w ->
        GitHubEvents.join(w, GitHubEvents.member(flow_id, node_id), now())
      end)

    watch =
      Enum.reduce(Map.keys(watch["members"]), watch, fn member, w ->
        case Flows.get(GitHubEvents.member_flow(member)) do
          %{"enabled" => true} -> w
          _ -> GitHubEvents.leave(w, member)
        end
      end)

    state = put_watch(state, key, watch)
    flows = watching |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    with %{} = watch <- state.watches[key],
         :on <- plugin(repo),
         {:ok, page, etags} <- read(repo, watch, state.etags[key] || %{}) do
      repository = repo["owner"] <> "/" <> repo["name"]
      Enum.each(flows, &Flows.set_trigger_error(&1, nil))

      {events, cursor} =
        GitHubEvents.derive(
          watch["cursor"],
          Enum.map(page["issues"], &GitHubEvents.item(&1, repository)),
          Enum.map(page["comments"], &GitHubEvents.comment(&1, repository)),
          page["events"]
          |> Enum.map(&GitHubEvents.labelled(&1, repository))
          |> Enum.reject(&is_nil/1)
        )

      deliver(repo, watch, watching, events)
      cursor = read_past(cursor, page["events"])
      state = put_watch(state, key, %{watch | "cursor" => cursor})
      %{state | etags: Map.put(state.etags, key, etags)}
    else
      nil ->
        state

      {:error, reason} ->
        message = "Could not read #{repo["owner"]}/#{repo["name"]} on GitHub: #{reason}"
        Enum.each(flows, &Flows.set_trigger_error(&1, message))
        state
    end
  end

  # The issue events endpoint takes no `since`, so only the cursor ends its
  # paging: it passes every event read, not just the labels heard, or a busy
  # repository whose last label is old reads every page on every look.
  defp read_past(cursor, events) do
    ids = for %{"id" => id} <- [%{"id" => cursor["event"]} | events], is_integer(id), do: id
    %{cursor | "event" => Enum.max(ids, fn -> nil end)}
  end

  # Each event to each member that joined before it and whose settings hear it.
  # A comment's item GitHub did not send with the look is asked for on its own,
  # once, and only when someone would hear the comment.
  defp deliver(repo, watch, watching, events) do
    Enum.reduce(events, %{}, fn event, items ->
      listeners =
        for {flow_id, node_id, config} <- watching,
            since <- [watch["members"][GitHubEvents.member(flow_id, node_id)]],
            since && GitHubEvents.heard_since?(event, since),
            Nodes.GitHub.hears_kind?(config, event["kind"]),
            do: {flow_id, node_id, config}

      {event, items} = whole(repo, event, listeners, items)

      for {flow_id, node_id, config} <- listeners, Nodes.GitHub.hears?(config, event) do
        fire(flow_id, %{
          node_id: node_id,
          payload: event,
          key: Nodes.GitHub.key(repo, event),
          summary: Nodes.GitHub.text(event),
          coalesce: false
        })
      end

      items
    end)

    :ok
  end

  defp whole(_repo, event, [], items), do: {event, items}

  defp whole(_repo, %{"item" => %{"kind" => kind}} = event, _, items) when kind != nil,
    do: {event, items}

  defp whole(repo, %{"number" => number} = event, _listeners, items) when is_integer(number) do
    item =
      Map.get_lazy(items, number, fn ->
        case api(repo, "repos/#{repo["owner"]}/#{repo["name"]}/issues/#{number}", nil) do
          {:ok, %{} = raw, _etag} -> GitHubEvents.item(raw, event["repository"])
          _ -> event["item"]
        end
      end)

    {GitHubEvents.with_item(event, item), Map.put(items, number, item)}
  end

  defp whole(_repo, event, _listeners, items), do: {event, items}

  defp fire(flow_id, trigger) do
    case Live.fire(flow_id, trigger) do
      {:ok, _run} -> :ok
      # A flow turned off since this look began takes nothing, rightly.
      {:error, _} -> :ok
    end
  catch
    :exit, reason ->
      Flows.set_trigger_error(
        flow_id,
        "Could not start the flow for \"#{trigger.summary}\": #{Exception.format_exit(reason)}"
      )
  end

  defp plugin(repo) do
    kind = PullRequests.host_kind(repo["host"]) || "github"

    if PullRequests.host_plugin_on?(kind) do
      :on
    else
      {:error, "the GitHub plugin is turned off. Turn it on in Settings → Plugins."}
    end
  end

  # --- GitHub ---------------------------------------------------------------------------

  # The three reads of one look, each first page asked with the ETag of its last
  # answer: `{:ok, %{"issues", "comments", "events"}, etags}`. Later pages are
  # asked only while a whole page is still newer than the cursor.
  defp read(repo, watch, etags) do
    cursor = watch["cursor"] || %{}
    base = "repos/#{repo["owner"]}/#{repo["name"]}"
    since = since(cursor["at"] || GitHubEvents.floor(watch))

    asks = [
      {"issues",
       base <> "/issues?state=all&sort=updated&direction=desc&per_page=#{@per_page}" <> since,
       fn _ -> true end},
      {"comments",
       base <> "/issues/comments?sort=created&direction=desc&per_page=#{@per_page}" <> since,
       &newer?(&1["id"], cursor["comment"])},
      {"events", base <> "/issues/events?per_page=#{@per_page}",
       &newer?(&1["id"], cursor["event"])}
    ]

    Enum.reduce_while(asks, {:ok, %{}, %{}}, fn {name, endpoint, newer?}, {:ok, page, tags} ->
      case pages(repo, endpoint, etags[name], newer?, watch["cursor"] != nil) do
        {:ok, rows, etag} ->
          if name != "events" or newest_first?(rows) do
            {:cont, {:ok, Map.put(page, name, rows), Map.put(tags, name, etag)}}
          else
            {:halt, {:error, @oldest_first}}
          end

        {:error, _} = error ->
          {:halt, error}
      end
    end)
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

  defp newer?(id, nil), do: is_integer(id)
  defp newer?(id, seen), do: is_integer(id) and id > seen

  # The ETag kept is the first page's, for the same endpoint only: a 304 says
  # that page is the one already read, so nothing on it is new.
  defp pages(repo, endpoint, etag, newer?, more?) do
    known = with {^endpoint, tag} <- etag, do: tag, else: (_ -> nil)

    case api(repo, endpoint, known) do
      :not_modified ->
        {:ok, [], etag}

      {:ok, rows, tag} when is_list(rows) ->
        more(repo, endpoint, rows, newer?, more?, 2, {:ok, rows, {endpoint, tag}})

      {:ok, _other, _tag} ->
        {:error, "GitHub answered something HAL-C2 could not read."}

      {:error, _} = error ->
        error
    end
  end

  defp more(repo, endpoint, rows, newer?, true, page, {:ok, all, tag})
       when length(rows) == @per_page and page <= @max_pages do
    if Enum.all?(rows, newer?) do
      case api(repo, endpoint <> "&page=#{page}", nil) do
        {:ok, next, _} when is_list(next) ->
          more(repo, endpoint, next, newer?, true, page + 1, {:ok, all ++ next, tag})

        {:ok, _other, _} ->
          {:error, "GitHub answered something HAL-C2 could not read."}

        {:error, _} = error ->
          error
      end
    else
      {:ok, all, tag}
    end
  end

  defp more(_repo, _endpoint, _rows, _newer?, _more?, _page, done), do: done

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
