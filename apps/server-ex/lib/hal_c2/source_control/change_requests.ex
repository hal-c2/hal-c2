defmodule HalC2.SourceControl.ChangeRequests do
  @moduledoc """
  The change request of a branch on the hosts other than GitHub, for a checkout's
  status (`HalC2.Vcs`): a GitLab merge request through `glab`, an Azure DevOps pull
  request through `az`, a Forgejo or Gitea one through fj or tea
  (`HalC2.SourceControl.Forgejo`), and
  a Bitbucket one through its REST API.

  A host that cannot be asked (no CLI, not signed in, offline) has no change request,
  quietly, as an unreachable GitHub has none.
  """

  alias HalC2.SourceControl
  alias HalC2.SourceControl.{Cli, Forgejo}

  @timeout 10_000
  @forgejo_pages 4
  @bitbucket_states ~w(OPEN MERGED DECLINED SUPERSEDED)

  @doc """
  The newest change request whose source is `branch`, as the host names it, in any
  state, on the host of
  `remote` (`HalC2.PullRequests.parse_remote/1`, with the remote's `:url`), as a
  `VcsStatusChangeRequest`; nil when there is none or the host is not one of these.
  On Forgejo, `:unknown` when the repository's list cannot say: it failed, is held
  after a failure, or was cut short and does not name the branch. On GitLab, `:unknown`
  while the host limits requests.

  `head:` is the branch's head (`HalC2.PullRequests.Head.context/2`): one of another
  repository than the remote's, a fork's the branch was pushed to, has the change
  request that comes from there, and any other the one from the remote's own. Forgejo options: `fresh: true` asks past the list held for the repository, and
  `fresh: :hand` past a failure's wait too (a hand refresh) unless the server said to
  slow down; `deadline:`, a
  `System.monotonic_time(:millisecond)`, stops its list read with what it has.
  """
  def for_branch(cwd, remote, branch, opts \\ [])

  def for_branch(cwd, %{kind: "gitlab"} = remote, branch, opts) do
    # `:fullpath` is glab's: the project it picks for the checkout, a fork's parent say.
    # Other forks' branches of the same name are listed too, newest first, so a full page
    # is read and the branch's own picked from it (upstream #29791).
    path =
      "projects/:fullpath/merge_requests?source_branch=#{encode(branch)}&state=all&per_page=100"

    with {:ok, [_ | _] = mrs} <- glab_json(cwd, remote[:host], path),
         {:ok, %{"iid" => number} = mr} <-
           gitlab_own(cwd, remote, source_repository(remote, opts), mrs) do
      change_request(number, mr["title"], mr["web_url"], mr["target_branch"], mr["source_branch"],
        state: gitlab_state(mr["state"]),
        draft: mr["draft"] == true or mr["work_in_progress"] == true,
        updated_at: mr["updated_at"],
        head_sha: mr["sha"]
      )
    else
      {:error, {:rate_limited, _}} -> :unknown
      _ -> nil
    end
  end

  def for_branch(cwd, %{kind: "azure-devops"} = remote, branch, opts) do
    args =
      ["repos", "pr", "list", "--detect", "true", "--source-branch", azure_query(branch)] ++
        ~w(--status all --top 20 --only-show-errors --output json)

    # `--source-branch` matches every fork's branch of the same name too, newest first, so
    # the branch's own is the newest from its repository (upstream #29817).
    with {:ok, out, _} <- Cli.run("az", args, cd: cwd, timeout: @timeout),
         {:ok, prs} when is_list(prs) <- JSON.decode(out),
         %{"pullRequestId" => number} = pr <- Enum.find(prs, &azure_own?(&1, remote, opts)) do
      change_request(
        number,
        pr["title"],
        azure_url(pr),
        branch_name(pr["targetRefName"]),
        branch_name(pr["sourceRefName"]),
        state: azure_state(pr["status"]),
        draft: pr["isDraft"] == true,
        updated_at: pr["closedDate"] || pr["creationDate"],
        head_sha: get_in(pr, ["lastMergeSourceCommit", "commitId"])
      )
    else
      _ -> nil
    end
  end

  # Matched from the repository's list, read once for every branch asking of the same
  # server as the same login (`HalC2.PullRequests.Branches.repository_pull_requests/3`,
  # upstream #36387). Only a list read whole says a branch has none. Who reads it is
  # held beside it, so a held list costs no login lookup.
  def for_branch(cwd, %{kind: "forgejo"} = remote, branch, opts) do
    case HalC2.PullRequests.Branches.repository_reader(cwd, remote, opts) do
      {{:ok, remote}, _read?} ->
        cwd
        |> HalC2.PullRequests.Branches.repository_pull_requests(remote, opts)
        |> in_forgejo_list(branch, opts[:head])

      _ ->
        :unknown
    end
  end

  def for_branch(_cwd, %{kind: "bitbucket", repository: repository} = remote, branch, opts) do
    states = Enum.map_join(@bitbucket_states, " OR ", &~s(state = "#{&1}"))
    # Every fork's branch of the same name is listed too.
    own =
      remote
      |> source_repository(opts)
      |> String.downcase()
      |> String.split("/")
      |> Enum.take(-2)
      |> Enum.join("/")

    source =
      ~s(source.branch.name = "#{String.replace(branch, "\"", "\\\"")}" AND ) <>
        ~s(source.repository.full_name = "#{own}")

    query =
      URI.encode_query(
        [{"q", "#{source} AND (#{states})"}, {"sort", "-updated_on"}, {"pagelen", "1"}] ++
          Enum.map(@bitbucket_states, &{"state", &1})
      )

    with [workspace, slug] <- repository |> String.split("/") |> Enum.take(-2),
         %{"values" => [%{"id" => number} = pr | _]} <-
           SourceControl.bitbucket_get(
             "/repositories/#{URI.encode(workspace)}/#{URI.encode(slug)}/pullrequests?#{query}",
             host: remote[:host]
           ) do
      change_request(
        number,
        pr["title"],
        get_in(pr, ["links", "html", "href"]),
        get_in(pr, ["destination", "branch", "name"]),
        get_in(pr, ["source", "branch", "name"]),
        state: bitbucket_state(pr["state"]),
        draft: pr["draft"] == true,
        updated_at: pr["updated_on"],
        head_sha: get_in(pr, ["source", "commit", "hash"])
      )
    else
      _ -> nil
    end
  end

  def for_branch(_cwd, _remote, _branch, _opts), do: nil

  @doc """
  Change request `number` of `remote`'s repository as the host's full read gives it,
  in `PullRequestPreview`'s names (`number`, `title`, `url`, `author`, `state`,
  `isDraft`, `createdAt`): a GitLab merge request through `glab`, which has no
  narrower read. `{:error, {reason, detail}}` when the host does not answer, or
  cannot be read here.
  """
  def view(cwd, %{kind: "gitlab", host: host, repository: repository}, number) do
    path = "projects/#{encode(repository)}/merge_requests/#{number}"

    with {:ok, %{"iid" => ^number} = mr} <- glab_json(cwd, host, path) do
      {:ok,
       %{
         "number" => number,
         "title" => mr["title"],
         "url" => mr["web_url"],
         "author" =>
           mr["author"] &&
             %{"login" => mr["author"]["username"], "avatarUrl" => mr["author"]["avatar_url"]},
         "state" => gitlab_state(mr["state"]),
         "isDraft" => mr["draft"] == true or mr["work_in_progress"] == true,
         "createdAt" => mr["created_at"]
       }}
    else
      {:error, {_, _}} = error -> error
      _ -> {:error, {:failed, "GitLab answered in an unexpected shape."}}
    end
  end

  def view(_cwd, _remote, _number),
    do: {:error, {:failed, "Change requests cannot be previewed for this host yet."}}

  @doc """
  A branch's Forgejo pull requests, the most recently updated first, as
  `VcsStatusChangeRequest`s: read 50 at a time until `:limit` (default 20) are found
  or a page comes back empty (or `:pages` were read; a status read stops at the first).
  `:state` is `all` (the default), `open`, `closed` or
  `merged`, which Forgejo has no list of: merged ones are picked out of the closed.
  `:head_repository` (`owner/name`) keeps only pull requests from that repository.
  As `listChangeRequests` in the Forgejo provider.
  """
  def forgejo_list(cwd, %{repository: repository} = remote, branch, opts \\ []) do
    state = opts[:state] || "all"
    limit = opts[:limit] || 20
    asked = if state == "merged", do: "closed", else: state

    # The remote's URL picks the login of its server.
    target = [repository: repository, remote_url: remote[:url]]

    pages = Stream.iterate(1, &(&1 + 1))

    if(opts[:pages], do: Stream.take(pages, opts[:pages]), else: pages)
    |> Stream.map(fn page ->
      path =
        "repos/#{Forgejo.encode_repository(repository)}/pulls?state=#{asked}&sort=recentupdate&limit=50&page=#{page}"

      with {:ok, body, _} <- Forgejo.api(cwd, target, path),
           {:ok, pulls} when is_list(pulls) <- JSON.decode(body),
           do: pulls,
           else: (_ -> [])
    end)
    |> Stream.take_while(&(&1 != []))
    |> Stream.flat_map(fn pulls ->
      for %{} = pr <- pulls,
          Forgejo.head_branch(pr) == branch,
          head_repository?(pr, opts[:head_repository]),
          change = forgejo_change_request(pr),
          change != nil and state in ["all", change["state"]],
          do: change
    end)
    |> Enum.take(limit)
  end

  @doc """
  Branch `branch`'s change request in a Forgejo list as
  `HalC2.PullRequests.Branches.repository_pull_requests/3` answers it: the one the list
  names, nil when the list was read whole and names none, and `:unknown` for a miss on
  a list cut short or a failure, held or new. The list holds every fork's too: `head`
  is `for_branch/4`'s, and only a pull request from its repository is the branch's.
  """
  def in_forgejo_list(answer, branch, head \\ nil)

  def in_forgejo_list({{:ok, %{pulls: pulls, complete: complete?}}, _read?}, branch, head) do
    Enum.find_value(
      pulls,
      &(Forgejo.head_branch(&1) == branch && forgejo_own?(&1, head) && forgejo_change_request(&1))
    ) || if(complete?, do: nil, else: :unknown)
  end

  def in_forgejo_list(_answer, _branch, _head), do: :unknown

  @doc """
  Branch `branch`'s pull request in a Forgejo list's `pulls` (`forgejo_pulls/3`), its open
  one before a finished one and never a fork's, as `forgejo_pull/1` gives it, or nil.
  """
  def forgejo_branch_pull(pulls, branch) do
    {open, finished} = Enum.split_with(pulls, &(&1["state"] == "open"))

    Enum.find_value(open ++ finished, fn pull ->
      Forgejo.head_branch(pull) == branch && forgejo_own?(pull, nil) && forgejo_pull(pull)
    end)
  end

  @doc """
  Forgejo's `pull` as `for_branch/4` gives a change request, with when it finished
  (`mergedAt`, `closedAt`), or nil when it lacks what one has to name.
  """
  def forgejo_pull(pull) do
    with %{} = change <- forgejo_change_request(pull),
         do:
           Map.merge(change, %{"mergedAt" => pull["merged_at"], "closedAt" => pull["closed_at"]})
  end

  @doc """
  The repository's Forgejo pull requests in every state, the most recently updated
  first, for every branch's look-up to match from: 50 a page until the server's
  `X-Total-Count` (or a short page) says there are no more, at most
  #{@forgejo_pages} pages, and none begun or waited on past `deadline` (a
  `System.monotonic_time(:millisecond)`, ten seconds from now when nil).
  `{:ok, %{pulls: pulls, complete: complete?}}`, or the first page's error. A later
  page that fails or is not in by `deadline`, or a list past the last page, keeps what
  was read with `complete: false`: a branch it does not name may still have one.
  """
  def forgejo_pulls(cwd, %{repository: repository} = remote, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @timeout
    target = [repository: repository, remote_url: remote[:url]]

    path =
      "repos/#{Forgejo.encode_repository(repository)}/pulls?state=all&sort=recentupdate&limit=50&page="

    Enum.reduce_while(1..@forgejo_pages, {:ok, %{pulls: [], complete: false}}, fn
      page, {:ok, %{pulls: read}} = so_far ->
        case forgejo_page(cwd, target, path <> "#{page}", deadline) do
          {:ok, pulls, meta} ->
            read = read ++ pulls

            more? =
              pulls != [] and
                if(meta.total, do: length(read) < meta.total, else: length(pulls) == 50)

            {if(more?, do: :cont, else: :halt), {:ok, %{pulls: read, complete: not more?}}}

          _ when page > 1 ->
            {:halt, so_far}

          {:error, {_, _}} = error ->
            {:halt, error}
        end
    end)
  end

  # One page, given up on at `deadline` and not begun past it. The read runs apart so it
  # can be given up on, and catches what it raises so that cannot take its caller down.
  defp forgejo_page(cwd, target, path, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      wait when wait > 0 -> forgejo_page_read(cwd, target, path, wait)
      _ -> forgejo_page_late()
    end
  end

  defp forgejo_page_read(cwd, target, path, wait) do
    task =
      Task.async(fn ->
        try do
          with {:ok, body, meta} <- Forgejo.api(cwd, target, path) do
            case JSON.decode(body) do
              {:ok, pulls} when is_list(pulls) -> {:ok, pulls, meta}
              _ -> {:error, {:failed, "Forgejo answered in an unexpected shape."}}
            end
          end
        catch
          kind, reason -> {:error, {:failed, Exception.format_banner(kind, reason)}}
        end
      end)

    case Task.yield(task, wait) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> forgejo_page_late()
    end
  end

  defp forgejo_page_late,
    do: {:error, {:timeout, "Forgejo did not answer the pull request list in time."}}

  @doc """
  Forgejo `remote` (with its `:url`) with who reads its list from checkout `cwd`
  (`Forgejo.resolve/2`): `:api`, the server's scheme, host, port and mount path, and
  `:login`, the CLI and login the checkout resolves to there; or the resolve's error.
  Checkouts that share both share one read; a port or login of their own reads their own.
  """
  def forgejo_reader(cwd, remote) do
    with {:ok, target} <-
           Forgejo.resolve(cwd, repository: remote.repository, remote_url: remote[:url]) do
      api = URI.parse(target.base_url)
      path = String.trim_trailing(api.path || "", "/")
      origin = "#{String.downcase(api.scheme || "")}://#{String.downcase(api.host || "")}"

      {:ok,
       Map.merge(remote, %{
         api: "#{origin}:#{api.port}#{path}",
         login: {target.command, target.login}
       })}
    end
  end

  defp head_repository?(_pr, nil), do: true

  defp head_repository?(pr, repository),
    do:
      String.downcase(get_in(pr, ["head", "repo", "full_name"]) || "") ==
        String.downcase(repository)

  defp forgejo_own?(pr, %{cross?: true, repository: repository}) when is_binary(repository),
    do: head_repository?(pr, repository)

  # Compared with the pull request's own base: the remote may still name the repository
  # as it was called before a rename.
  defp forgejo_own?(pr, _head) do
    base = get_in(pr, ["base", "repo", "full_name"])
    get_in(pr, ["head", "repo", "full_name"]) == nil or base == nil or head_repository?(pr, base)
  end

  defp forgejo_change_request(pr) do
    state =
      cond do
        pr["merged"] == true -> "merged"
        pr["state"] == "closed" -> "closed"
        true -> "open"
      end

    draft = Map.get(pr, "draft") || String.match?(pr["title"] || "", ~r/^(?:\[WIP\]|WIP:)/i)

    change_request(
      pr["number"],
      pr["title"],
      pr["html_url"],
      get_in(pr, ["base", "ref"]),
      Forgejo.head_branch(pr),
      state: state,
      draft: draft == true,
      updated_at: pr["updated_at"],
      head_sha: get_in(pr, ["head", "sha"])
    )
  end

  # A host's answer missing what a status has to name is no change request.
  defp change_request(number, title, url, base, head, opts)
       when is_integer(number) and is_binary(title) and is_binary(url) and is_binary(base) and
              is_binary(head) do
    %{
      "number" => number,
      "title" => title,
      "url" => url,
      "baseRef" => base,
      "headRef" => head,
      "state" => opts[:state],
      "isDraft" => opts[:draft],
      "updatedAt" => opts[:updated_at]
    }
    |> then(&if(sha = opts[:head_sha], do: Map.put(&1, "headSha", sha), else: &1))
  end

  defp change_request(_number, _title, _url, _base, _head, _opts), do: nil

  # The repository the branch is in.
  defp source_repository(remote, opts) do
    case opts[:head] do
      %{cross?: true, repository: repository} when is_binary(repository) -> repository
      _ -> remote.repository
    end
  end

  # Whether an Azure pull request comes from the repository the branch is in: the listed
  # one, whose own have no `forkSource`, or the fork its `forkSource` names. The branch's
  # remote may be on another of Azure's hosts than the listed one, which spell paths apart.
  defp azure_own?(pr, remote, opts) do
    host = (opts[:head] || %{})[:host] || remote[:host]
    {project, name} = own = azure_repository(host, source_repository(remote, opts))

    case pr["forkSource"] do
      nil ->
        own == azure_repository(remote[:host], remote.repository)

      %{"repository" => %{"name" => fork} = source} when is_binary(fork) ->
        String.downcase(fork) == name and
          String.downcase(get_in(source, ["project", "name"]) || project) == project

      _ ->
        false
    end
  end

  # The project and name in an Azure path, whose HTTPS and SSH spellings differ
  # (`acme/shop/_git/web`, `v3/acme/shop/web`). One named as its project may leave the
  # project out: `acme/_git/web`, or `_git/web` on a host of the organization's own.
  defp azure_repository(host, path) do
    organization = if host == "dev.azure.com", do: 1, else: 0

    case path |> URI.decode() |> String.downcase() |> String.split("/") |> Enum.reverse() do
      [name, "_git" | rest] when length(rest) <= organization -> {name, name}
      [name, "_git", project | _] -> {project, name}
      [name, project | _] -> {project, name}
      [name] -> {name, name}
    end
  end

  # The first of `mrs`, all of one project, whose branch is in `repository`. A merge request
  # names the project its branch is in by id only: it is the listed project itself, else (a
  # fork) it is asked for.
  defp gitlab_own(cwd, remote, repository, [%{"target_project_id" => target} = mr | _] = mrs) do
    listed = HalC2.Projection.PullRequests.parse_change_request_url(mr["web_url"])

    own =
      if listed && listed.repository == HalC2.RepositoryKey.path(repository),
        do: {:ok, %{"id" => target}},
        else: glab_json(cwd, remote[:host], "projects/#{encode(repository)}")

    with {:ok, %{"id" => id}} <- own,
         do: {:ok, Enum.find(mrs, &(&1["source_project_id"] == id))}
  end

  defp gitlab_own(_cwd, _remote, _repository, [mr | _]), do: {:ok, mr}

  defp glab_json(cwd, host, path) do
    with {:ok, out, _} <-
           Cli.run("glab", ["api", path], cd: cwd, host: host, timeout: @timeout) do
      case JSON.decode(out) do
        {:ok, json} -> {:ok, json}
        _ -> {:error, {:failed, "GitLab answered in an unexpected shape."}}
      end
    end
  end

  defp encode(text), do: URI.encode(text, &URI.char_unreserved?/1)

  defp gitlab_state(state) do
    case state |> to_string() |> String.trim() |> String.downcase() do
      "merged" -> "merged"
      "closed" -> "closed"
      _ -> "open"
    end
  end

  # `az` puts the branch in the query string unescaped, so a "#" would cut the request
  # off and an existing pull request read as none (upstream #31928). Only what a query
  # cannot hold is escaped; a ref's "/" stays, as `az` checks its prefixes literally.
  defp azure_query(branch),
    do: URI.encode(branch, &(URI.char_unreserved?(&1) or &1 in ~c"/!*'()"))

  defp azure_state(status) do
    case status |> to_string() |> String.trim() |> String.downcase() do
      "completed" -> "merged"
      "abandoned" -> "closed"
      _ -> "open"
    end
  end

  defp bitbucket_state(state) do
    case state |> to_string() |> String.trim() |> String.upcase() do
      "MERGED" -> "merged"
      closed when closed in ["DECLINED", "SUPERSEDED"] -> "closed"
      _ -> "open"
    end
  end

  defp branch_name(ref) when is_binary(ref), do: String.replace_prefix(ref, "refs/heads/", "")
  defp branch_name(_ref), do: nil

  # Azure answers with a web link when asked for one, else it is hung on the
  # repository's own page.
  defp azure_url(%{"pullRequestId" => number} = pr) do
    web = get_in(pr, ["_links", "web", "href"])
    repository = get_in(pr, ["repository", "webUrl"])

    cond do
      is_binary(web) and web != "" -> web
      is_binary(repository) -> String.trim_trailing(repository, "/") <> "/pullrequest/#{number}"
      true -> nil
    end
  end
end
