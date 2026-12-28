defmodule HalC2.Mcp.Tools.PullRequests do
  @moduledoc """
  MCP tools that link the pull requests an agent opens to its own thread, so HAL-C2
  tracks them beside it (`HalC2.Mcp.Tools`). A pull request is named by its URL, or
  by repository and number on the project's host. They act on the caller's own thread
  only: a `threadId` that names another is refused (`own_thread/2`).

  `link_pull_requests` and `unlink_pull_requests` change many links in one write on
  the thread's stream, and the thread's work log says how many changed.

  A subscription is a link and the kinds of its news that wake the thread
  (`HalC2.PullRequests.Wakes.events/0`, kept as the link's `notify`):
  `subscribe_pull_request` links a pull request if it is not yet and chooses them,
  `unsubscribe_pull_request` drops some or all of them and keeps the link (its status
  and settling stay), and `list_pull_request_subscriptions` lists them.
  """

  import HalC2.Mcp.Tools,
    only: [
      command_id: 0,
      orchestration: 1,
      project_row: 1,
      thread: 1
    ]

  alias HalC2.Orchestration
  alias HalC2.Projection.PullRequests
  alias HalC2.PullRequests.Wakes
  alias HalC2.RepositoryKey
  alias HalC2.SourceControl.Cli

  @tools ~w(link_pull_request link_pull_requests unlink_pull_request unlink_pull_requests
            list_thread_pull_requests subscribe_pull_request unsubscribe_pull_request
            list_pull_request_subscriptions)
  @states ~w(open merged closed)

  def tools, do: @tools

  @doc """
  Whether a pull request tool may act on the thread `id` for the caller `me`: only on
  its own (nil or its id). What a delegated worker linked comes to its parent as its
  task ends (`HalC2.Orchestration.Delegation`), so no agent links for another thread.
  """
  def own_thread(%{"id" => own}, id) when id in [nil, own], do: :ok

  def own_thread(_me, _id) do
    {:error, "capability_denied",
     "An agent links, watches and lists the pull requests of its own thread only. " <>
       "Leave threadId out to act on this thread."}
  end

  def run(name, %{"threadId" => id} = args, %{row: me} = caller) do
    with :ok <- own_thread(me, id), do: run(name, Map.delete(args, "threadId"), caller)
  end

  def run("link_pull_request", args, %{row: me}) do
    with {:ok, target} <- target(args, me),
         {:ok, already?} <- link(target, me),
         do: {:ok, Map.put(target, "alreadyLinked", already?)}
  end

  # Links the pull request (as link_pull_request would) and sets which of its news
  # wakes this thread: `events`, or every kind when it is omitted. They are set on the
  # link after it is made, so they hold even when another call linked it first. A link
  # already there is read again now, which resumes a watch the host had refused
  # (`HalC2.PullRequests.Sync`). Where the command that reads its host is not installed
  # nothing would ever wake the thread, so the agent is told and nothing is saved
  # (upstream #33389). `passingChecks` wakes it for checks that pass at all.
  def run("subscribe_pull_request", args, %{row: me}) do
    passing? = args["passingChecks"] == true

    with {:ok, target} <- target(args, me),
         {:ok, notify} <- events(args["events"]),
         :ok <- checks_asked(passing?, notify),
         :ok <- readable(target),
         {:ok, already?} <- link(target, me, %{"notify" => notify}),
         {:ok, %{"events" => events}} <-
           set_notify(target, me, %{"notify" => notify, "notifyPassing" => passing?}) do
      if already?, do: HalC2.PullRequests.Sync.request(target)

      {:ok,
       target
       |> Map.put("events", events)
       |> Map.put("passingChecks", passing?)
       |> Map.put("alreadyLinked", already?)}
    end
  end

  # Drops `events` from what wakes this thread, or all of them; the link stays. What
  # it woke for before and after are the write's own, which reads the link it changes.
  def run("unsubscribe_pull_request", args, %{row: me}) do
    with {:ok, target} <- target(args, me),
         {:ok, dropped} <- events(args["events"]) do
      if Enum.any?(PullRequests.visible(links(me["id"])), &same?(&1, target)) do
        with {:ok, %{"was" => was, "events" => left}} <-
               set_notify(target, me, %{"drop" => dropped}) do
          {:ok, target |> Map.put("events", left) |> Map.put("wasSubscribed", was != [])}
        end
      else
        {:ok, target |> Map.put("events", []) |> Map.put("wasSubscribed", false)}
      end
    end
  end

  def run("list_pull_request_subscriptions", _args, %{row: me}) do
    {:ok,
     %{
       "subscriptions" =>
         for link <- PullRequests.visible(links(me["id"])),
             events = Wakes.subscribed(link),
             events != [] do
           %{
             "host" => PullRequests.normalize(link)["host"],
             "repository" => link["repository"],
             "number" => link["number"],
             "url" => link["url"],
             "state" => (link["snapshot"] || %{})["state"],
             "events" => events,
             "passingChecks" => Wakes.passing?(link)
           }
         end
     }}
  end

  def run("unlink_pull_request", args, %{row: me}) do
    with {:ok, target} <- target(args, me) do
      key = Map.take(target, ~w(host repository number))

      with {:ok, result} <-
             orchestration(
               Orchestration.dispatch(
                 Map.merge(key, %{
                   "type" => "thread.pull-request.unlink",
                   "commandId" => command_id(),
                   "threadId" => me["id"]
                 })
               )
             ),
           do: {:ok, Map.put(key, "wasLinked", result["wasLinked"] == true)}
    end
  end

  # Links every pull request of `urls` in one write. An address that is not a pull request
  # is answered as invalid and stops none of the others; a repeated one counts once.
  def run("link_pull_requests", %{"urls" => [_ | _] = urls}, %{row: me}) do
    {targets, invalid} =
      Enum.reduce(Enum.uniq(urls), {[], []}, fn url, {targets, invalid} ->
        case target(%{"url" => url}, me) do
          {:ok, target} -> {[target | targets], invalid}
          _ -> {targets, [url | invalid]}
        end
      end)

    with {:ok, %{"linked" => linked, "alreadyLinked" => already}} <-
           change(me, "thread.pull-requests.link", %{"links" => Enum.reverse(targets)}) do
      {:ok,
       %{
         "linked" => grouped(linked, ~w(host repository)),
         "linkedCount" => length(linked),
         "alreadyLinked" => grouped(already, ~w(host repository)),
         "invalidUrls" => Enum.reverse(invalid)
       }}
    end
  end

  def run("link_pull_requests", _args, _caller),
    do: {:error, "invalid_request", "Pass urls, a list of pull request URLs."}

  # Unlinks what was last read in one of `states`. One HAL-C2 has not read yet is in none
  # of them, `open` included, so it stays.
  def run("unlink_pull_requests", args, %{row: me}) do
    states = args["states"]

    if is_list(states) and states != [] and Enum.all?(states, &(&1 in @states)) do
      with {:ok, %{"unlinked" => unlinked, "remaining" => remaining}} <-
             change(me, "thread.pull-requests.unlink", %{"states" => states}) do
        {:ok,
         %{
           "unlinked" => grouped(unlinked, ~w(host repository state)),
           "unlinkedCount" => length(unlinked),
           "remaining" => remaining
         }}
      end
    else
      {:error, "invalid_request", "Pass states, a list of #{Enum.join(@states, ", ")}."}
    end
  end

  # Every linked pull request unless `state` narrows them; `offset` and `limit` page by
  # chain, so a stack is never split across pages, and `total` counts the chains that
  # match (upstream #35858).
  def run("list_thread_pull_requests", args, %{row: me}) do
    visible =
      links(me["id"])
      |> Enum.reject(&(&1["source"] == "stack-dismissed"))
      |> Enum.filter(&state?(&1, args["state"]))

    chains = chains(visible)
    offset = args["offset"] || 0

    page =
      if args["limit"],
        do: Enum.slice(chains, offset, args["limit"]),
        else: Enum.drop(chains, offset)

    {:ok,
     %{
       "pullRequests" => for({_kind, layers} <- page, link <- layers, do: entry(link, chains)),
       "chains" =>
         for(
           {kind, layers} <- page,
           do: %{"kind" => kind, "numbers" => Enum.map(layers, & &1["number"])}
         ),
       "total" => length(chains)
     }}
  end

  # Whether a link is in `state`; one whose state is not known yet counts as open.
  defp state?(_link, state) when state in [nil, "all"], do: true

  defp state?(link, "open"),
    do: (link["snapshot"] || %{})["state"] not in ["merged", "closed"]

  defp state?(link, state), do: (link["snapshot"] || %{})["state"] == state

  # --- helpers ----------------------------------------------------------------------------

  # `{:ok, already linked?}` once `target` is linked to the caller's thread; a link the
  # caller dismissed from a stack is linked again. `extra` joins the link command (a
  # new link's `notify`, so it is subscribed in the same write).
  defp link(target, me, extra \\ %{}) do
    with {:ok, result} <-
           orchestration(
             Orchestration.dispatch(
               target
               |> Map.merge(extra)
               |> Map.merge(%{
                 "type" => "thread.pull-request.link",
                 "commandId" => command_id(),
                 "threadId" => me["id"],
                 "source" => "agent"
               })
             )
           ),
         do: {:ok, result["alreadyLinked"] == true}
  end

  defp change(me, type, fields) do
    orchestration(
      Orchestration.dispatch(
        Map.merge(fields, %{
          "type" => type,
          "commandId" => command_id(),
          "threadId" => me["id"]
        })
      )
    )
  end

  # The numbers of `links` under what they share, which keeps a long answer small.
  defp grouped(links, shared) do
    links
    |> Enum.group_by(&Map.take(&1, shared), & &1["number"])
    |> Enum.map(fn {group, numbers} ->
      Map.merge(group, %{"numbers" => Enum.sort(numbers), "count" => length(numbers)})
    end)
  end

  defp checks_asked(true, notify) when is_list(notify) do
    if "checks" in notify,
      do: :ok,
      else:
        {:error, "invalid_request",
         "passingChecks needs \"checks\" among the events it goes with."}
  end

  defp checks_asked(_passing?, _notify), do: :ok

  # `change` is `%{"notify" => events}` (and `"notifyPassing"`) or `%{"drop" => events}`.
  defp set_notify(target, me, change) do
    orchestration(
      Orchestration.dispatch(
        target
        |> Map.take(~w(host repository number url))
        |> Map.merge(change)
        |> Map.merge(%{
          "type" => "thread.pull-request-link.notify",
          "commandId" => command_id(),
          "threadId" => me["id"]
        })
      )
    )
  end

  defp events(nil), do: {:ok, nil}

  defp events(events) do
    case Wakes.notify(events) do
      {:ok, notify} -> {:ok, notify}
      {:error, message} -> {:error, "invalid_request", message}
    end
  end

  # Bitbucket and Forgejo are read over their API, with no command.
  @commands %{"github" => "gh", "gitlab" => "glab", "azure-devops" => "az"}

  defp readable(target) do
    command = @commands[kind(target)]

    if command == nil or Cli.executable(command) != nil do
      :ok
    else
      {:error, "invalid_request",
       "#{command} is not installed on the machine running HAL-C2, so " <>
         "#{target["repository"]} ##{target["number"]} cannot be read and nothing would wake " <>
         "this thread. No subscription was saved: ask the user to install #{command} and sign " <>
         "in to #{target["host"]} with it, then subscribe again."}
    end
  end

  # A self-managed server's name need not say what it runs; its URL's path does.
  defp kind(%{"host" => host, "url" => url}) do
    case HalC2.PullRequests.host_kind(host) do
      "unknown" ->
        cond do
          url =~ "/-/merge_requests/" -> "gitlab"
          url =~ ~r{/_git/[^/]+/pullrequest/} -> "azure-devops"
          true -> "unknown"
        end

      kind ->
        kind
    end
  end

  defp links(thread_id), do: PullRequests.of(thread(thread_id) || %{})

  # Links are compared by their normalized identity (`HalC2.Projection.
  # PullRequests.normalize/1`): lowercased host and repository, with a Forgejo
  # port recovered from the link's URL when the stored host has none.
  defp same?(link, target), do: key(link) == key(target)

  defp key(link), do: PullRequests.key(link)

  defp repository_key(link) do
    %{"host" => host, "repository" => repository} = PullRequests.normalize(link)
    "#{host}/#{repository}"
  end

  # Whichever shape the agent passed, as one host-level identity. A URL wins;
  # otherwise the repository is taken to be on the project's host.
  defp target(%{"url" => url}, _me) when is_binary(url) do
    case PullRequests.parse_change_request_url(url) do
      nil ->
        {:error, "invalid_request",
         "This is not a recognised pull request URL. Pass repository and number instead."}

      parsed ->
        {:ok,
         PullRequests.normalize(%{
           "host" => parsed.host,
           "authority" => parsed[:authority],
           "repository" => parsed.repository,
           "number" => parsed.number,
           "url" => url
         })
         |> Map.put("url", url)}
    end
  end

  defp target(%{"repository" => repository, "number" => number} = args, me)
       when is_binary(repository) and is_integer(number) do
    project = project_host(me["projectId"])

    # Only an absent (or null) host falls back to the project's; `false` is refused.
    host = if is_nil(args["host"]), do: project && project.host, else: args["host"]

    case host do
      host when not is_nil(host) and not is_binary(host) ->
        {:error, "invalid_request", "host must be a string."}

      nil ->
        {:error, "invalid_request",
         "This thread's project has no recognised remote. Pass host or url."}

      host ->
        host = String.downcase(host)
        repository = String.downcase(repository)
        # The project's kind only describes its own host; another host gets
        # no URL guess and falls back to the `/pull/` shape.
        own = project && (host == project.host or on_remote?(host, project.remote_url))
        url = url(own && project.kind, host, repository, number, own && project.remote_url)

        {:ok,
         PullRequests.normalize(%{
           "host" => host,
           "repository" => repository,
           "number" => number,
           "url" => url
         })
         |> Map.put("url", url)}
    end
  end

  defp target(_args, _me),
    do: {:error, "invalid_request", "Pass either url, or both repository and number."}

  # The project's host, its provider kind and its remote's URL, as the Node
  # server read them from the project's `repositoryIdentity` (a Forgejo
  # project's host keeps its web port). An identity without a provider (one
  # this MC recorded itself, a remote added after the project) falls back to
  # reading the checkout's origin.
  defp project_host(project_id) do
    case project_row(project_id) do
      %{"repositoryIdentity" => %{"provider" => kind} = identity} when is_binary(kind) ->
        remote_url = get_in(identity, ["locator", "remoteUrl"])

        %{
          host: identity_host(identity, kind, remote_url),
          kind: kind,
          remote_url: remote_url
        }

      %{"workspaceRoot" => root} ->
        with {:ok, url} <- HalC2.Git.ok(root, ~w(remote get-url origin)),
             %{host: host, kind: kind} <- HalC2.PullRequests.parse_remote(url) do
          %{host: host, kind: kind, remote_url: String.trim(url)}
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # `pullRequestHostOf` in the contracts: a Forgejo or GitHub host is its remote's
  # web authority (port included); every other host is the canonical key's first
  # segment, or the kind itself when there is no key to read.
  defp identity_host(identity, kind, remote_url) when kind in ["forgejo", "github"] do
    case remote_url && URI.new(remote_url) do
      {:ok, %URI{scheme: scheme} = uri} when scheme in ["http", "https"] ->
        authority(uri)

      _ ->
        identity_host(identity, "unknown", remote_url)
    end
  end

  defp identity_host(identity, kind, _remote_url) do
    case identity["canonicalKey"] |> to_string() |> String.split("/", parts: 2) do
      [host | _] when host != "" -> String.downcase(String.trim(host))
      _ -> kind
    end
  end

  # The web URL a host writes for a change request; a kind this does not know
  # gets the `/pull/` shape.
  defp url("gitlab", host, repository, number, remote_url),
    do: "#{web_origin(host, remote_url)}/#{repository}/-/merge_requests/#{number}"

  defp url("forgejo", host, repository, number, remote_url),
    do: "#{web_origin(host, remote_url)}/#{repository}/pulls/#{number}"

  defp url("bitbucket", host, repository, number, _remote_url),
    do: "https://#{RepositoryKey.url_host(host)}/#{repository}/pull-requests/#{number}"

  defp url("azure-devops", host, repository, number, _remote_url),
    do: "https://#{RepositoryKey.url_host(host)}/#{repository}/pullrequest/#{number}"

  defp url(_kind, host, repository, number, _remote_url),
    do: "https://#{RepositoryKey.url_host(host)}/#{repository}/pull/#{number}"

  # A GitLab or Forgejo server's web origin is its remote's, when the remote is on
  # the host being linked: the scheme and port the clone URL carries are the
  # server's own (upstream #29170). SSH remotes name no web origin, so https on the host.
  defp web_origin(host, remote_url) do
    if on_remote?(host, remote_url) do
      uri = URI.parse(remote_url)
      "#{uri.scheme}://#{RepositoryKey.url_host(authority(uri))}"
    else
      "https://#{RepositoryKey.url_host(host)}"
    end
  end

  # Whether a host names the server an http(s) remote is on, with its port or without.
  defp on_remote?(host, remote_url) do
    case remote_url && URI.new(remote_url) do
      {:ok, %URI{scheme: scheme, host: remote_host} = uri}
      when scheme in ["http", "https"] and is_binary(remote_host) ->
        host in [RepositoryKey.host_name(remote_host), authority(uri)]

      _ ->
        false
    end
  end

  # The port only when it is not the scheme's default; an IPv6 host has
  # brackets only beside one.
  defp authority(%URI{host: host, port: port, scheme: scheme}) do
    host = RepositoryKey.host_name(host)

    if port == nil or port == URI.default_port(scheme),
      do: host,
      else: "#{RepositoryKey.url_host(host)}:#{port}"
  end

  defp entry(link, chains) do
    snapshot = link["snapshot"] || %{}

    stack =
      Enum.find_value(chains, fn {kind, layers} ->
        index = Enum.find_index(layers, &(key(&1) == key(link)))

        if length(layers) > 1 and index,
          do: %{"kind" => kind, "position" => index + 1, "size" => length(layers)}
      end)

    %{
      "host" => PullRequests.normalize(link)["host"],
      "repository" => link["repository"],
      "number" => link["number"],
      "url" => link["url"],
      "source" => link["source"],
      "state" => snapshot["state"],
      "title" => snapshot["title"],
      "headBranch" => snapshot["headBranch"],
      "baseBranch" => snapshot["baseBranch"],
      "isDraft" => snapshot["isDraft"],
      "stack" => stack
    }
  end

  # How linked pull requests stack, bottom to top: host-native stacks first, then chains
  # derived from each pull request's base branch being another's head branch. The links of
  # one stack can each hold it as of another read; the list with the most layers orders
  # them, since a shorter one does not say where the others go (upstream #20388).
  defp chains(links) do
    native =
      links
      |> Enum.filter(& &1["stack"])
      |> Enum.group_by(&"#{repository_key(&1)}#stack:#{&1["stack"]["id"]}")
      |> Map.values()
      |> Enum.map(fn members ->
        order =
          members
          |> Enum.map(&(&1["stack"]["layers"] || []))
          |> Enum.max_by(&length/1)
          |> Enum.with_index()
          |> Map.new(fn {layer, index} -> {layer["number"], index} end)

        {"native", Enum.sort_by(members, &Map.get(order, &1["number"], 0))}
      end)

    placed = MapSet.new(for {_, layers} <- native, layer <- layers, do: key(layer))
    remaining = Enum.reject(links, &MapSet.member?(placed, key(&1)))
    branch = fn link, name -> "#{repository_key(link)}:#{name}" end

    # A head branch used twice cannot name a parent.
    by_head =
      Enum.reduce(remaining, %{}, fn link, acc ->
        case link["snapshot"] do
          nil ->
            acc

          snapshot ->
            Map.update(acc, branch.(link, snapshot["headBranch"]), link, fn _ -> :ambiguous end)
        end
      end)

    parent = fn link ->
      case link["snapshot"] &&
             Map.get(by_head, branch.(link, link["snapshot"]["baseBranch"])) do
        %{} = parent -> if key(parent) != key(link), do: parent
        _ -> nil
      end
    end

    has_child = MapSet.new(for link <- remaining, p = parent.(link), do: key(p))

    {derived, placed} =
      remaining
      |> Enum.reject(&MapSet.member?(has_child, key(&1)))
      |> Enum.reduce({[], placed}, fn top, {chains, placed} ->
        {layers, placed} = walk(top, parent, [], placed)
        {if(layers == [], do: chains, else: chains ++ [{"derived", layers}]), placed}
      end)

    # Cycles have no top; their links stay visible on their own.
    cycles = for link <- remaining, not MapSet.member?(placed, key(link)), do: {"derived", [link]}

    native ++ derived ++ cycles
  end

  defp walk(nil, _parent, layers, placed), do: {layers, placed}

  defp walk(link, parent, layers, placed) do
    if MapSet.member?(placed, key(link)),
      do: {layers, placed},
      else: walk(parent.(link), parent, [link | layers], MapSet.put(placed, key(link)))
  end
end
