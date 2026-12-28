defmodule HalC2.PullRequests.Checkout do
  @moduledoc """
  Opening a pull request in a thread (`git.resolvePullRequest`,
  `git.preparePullRequestThread`). The checkout's primary remote names the host: the
  pull request is read through `gh` (GitHub, and any host not otherwise known),
  `glab` (GitLab), `az` (Azure DevOps), Bitbucket's API or a Forgejo CLI, from a
  number, `#number` or URL.

  `local` checks it out in the project's checkout as the host's CLI would (Forgejo:
  its `refs/pull/<n>/head` into `pulls/<n>`, brought to the head keeping uncommitted
  files). `worktree` gives it a worktree of its own: the head branch is fetched from
  the repository it lives in (a fork gets a remote named after its owner, reached
  the way the checkout's remote is), falling back to the host's pull request ref.
  The branch follows the pull request's own branch, best effort, so a push lands on
  it. A worktree that already holds the branch is reused and moved onto the head
  only when that loses nothing (`refresh/3`).

  A pull request URL on another host than the checkout's (a GitHub Enterprise server,
  a Forgejo) is read there, and its head is fetched from and followed on that host
  through a remote of its own (upstream #15000). So is one of another repository on the
  checkout's own host, whose number means nothing in this one (upstream #25052).

  `local` never discards the user's work (upstream #15036): it refuses while tracked
  files have uncommitted changes, checks out without forcing, and then moves the
  branch onto the pull request's head only when that loses nothing, saying whether it
  got there.

  A fork's branch is fetched under `hal-c2/pr-<n>/<branch>` (`hal-c2-pr-<n>/…` where a
  branch named `hal-c2` is in the way). The project's setup script is not run for the
  new worktree.
  """

  alias HalC2.Projection.PullRequests, as: Links

  alias HalC2.{
    AgentSessions,
    Git,
    PullRequests,
    PullRequests.GitHub,
    RepositoryKey,
    SourceControl,
    TextGeneration
  }

  alias HalC2.Orchestration.UserFacingErrors
  alias HalC2.SourceControl.{AzureDefaultBranch, Forgejo}
  alias HalC2.Vcs.CheckoutLock

  @gh_fields "number,title,url,baseRefName,headRefName,state,isCrossRepository," <>
               "headRepository,headRepositoryOwner,headRefOid"
  @not_found "Pull request not found. Check the PR number or URL and try again."
  @in_root "This PR branch is already checked out in the main repo. Use Local, or switch the main repo off that branch before creating a worktree thread."

  @doc "`git.resolvePullRequest`."
  def resolve(%{"cwd" => cwd, "reference" => reference}) do
    with {:ok, pr} <- read(cwd, host(cwd, reference), reference, "resolvePullRequest"),
         do: {:ok, %{"pullRequest" => resolved(pr)}}
  end

  @doc "`git.preparePullRequestThread`."
  def prepare(%{"cwd" => cwd, "reference" => reference, "mode" => mode} = input) do
    operation = "git.preparePullRequestThread"

    # One at a time in the repository, from picking the branch to recording whose it is:
    # until it is recorded, a pull request that picks the same name takes it for free and
    # fetches its own head into it.
    put = fn host, pr ->
      with {:ok, host} <- host_remote(cwd, host),
           {:ok, prepared} <-
             if(mode == "local", do: local(cwd, host, pr), else: worktree(cwd, host, pr)) do
        url = prepared["pullRequest"]["url"]
        if is_binary(url), do: record(cwd, prepared["branch"], url, input["threadId"])
        {:ok, prepared}
      end
    end

    prepare = fn ->
      host = host(cwd, reference)

      with {:ok, pr} <- read(cwd, host, reference, "preparePullRequestThread"),
           :ok <- if(mode == "local", do: clean(cwd, pr), else: :ok),
           do: CheckoutLock.repository(cwd, operation, fn -> put.(host, pr) end)
    end

    # Checked out in place, it also waits for a git action running there, and the next for it.
    result =
      if mode == "local", do: CheckoutLock.run(cwd, operation, prepare), else: prepare.()

    HalC2.Vcs.Watch.refresh(cwd)
    result
  end

  @doc """
  Whether the pull request at `url` is the one HAL-C2 last checked out onto `branch` of
  checkout `cwd` (`prepare/1`), which ties it to threads made on the branch after it was
  merged or closed. Kept in the repository's git config, so it goes with the branch.
  """
  def checked_out?(cwd, branch, url), do: url != nil and recorded(cwd, branch) == url

  defp recorded(cwd, branch), do: config(cwd, checked_out_key(branch))

  defp config(cwd, key) do
    case Git.ok(cwd, ["config", "--get", key]) do
      {:ok, value} -> String.trim(value)
      _ -> nil
    end
  end

  @doc """
  The URL of the pull request checked out onto `branch` for the thread `thread_id`, or
  nil. A client names the thread it is about to launch when it prepares the checkout.
  """
  def started_for(cwd, branch, thread_id) do
    with {:ok, asked} <- Git.ok(cwd, ["config", "--get", started_for_key(branch)]),
         true <- String.trim(asked) == thread_id,
         {:ok, url} <- Git.ok(cwd, ["config", "--get", checked_out_key(branch)]) do
      String.trim(url)
    else
      _ -> nil
    end
  end

  defp record(cwd, branch, url, thread_id) do
    HalC2.Vcs.write_config(cwd, ["config", checked_out_key(branch), url])

    if is_binary(thread_id),
      do: HalC2.Vcs.write_config(cwd, ["config", started_for_key(branch), thread_id])
  end

  defp checked_out_key(branch), do: "branch.#{branch}.hal-c2-pull-request"
  defp started_for_key(branch), do: "branch.#{branch}.hal-c2-pull-request-thread"

  # --- reading -------------------------------------------------------------------------

  # The host `reference` is on: the checkout's (`host/1`), or the host and repository a
  # pull request URL names when they are not the checkout's, reached the way its remote is.
  # Their `remote` is added once the pull request is read (`host_remote/2`).
  defp host(cwd, reference) do
    host = host(cwd)
    checkout = host.url && PullRequests.parse_remote(host.url)

    with %URI{scheme: scheme, host: name, path: path} when scheme in ["http", "https"] <-
           URI.parse(String.trim(reference)),
         true <- is_binary(name) and checkout != nil,
         name = RepositoryKey.host_name(name),
         server = PullRequests.web_server(reference),
         [_, repository, segment] <-
           Regex.run(~r{^/(.+?)/(?:-/)?(pull|pulls|merge_requests|pull-requests)/\d+}, path || "") do
      cond do
        elsewhere?(name, server, checkout, host.url) ->
          kind =
            case segment do
              "pull" -> "github"
              "pulls" -> "forgejo"
              "merge_requests" -> "gitlab"
              "pull-requests" -> "bitbucket"
            end

          url = clone_url(name, server, repository, ssh?(host.url))
          %{remote: nil, url: url, kind: kind, repository: repository, hostname: name}

        another_repository?(cwd, host, server, repository) ->
          url = readdressed(host.url, host.repository, repository)
          %{remote: nil, url: url, kind: host.kind, repository: repository, hostname: name}

        true ->
          host
      end
    else
      _ -> host
    end
  end

  # Whether `repository` is not the checkout's, nor what its host now calls the checkout's:
  # a remote keeps the old name of a repository that was renamed. Azure DevOps links are
  # held to their repository on their own (`azure_linked/2`). gh is told the link's `server`,
  # which is the checkout's (`elsewhere?/4`) whatever `Host` alias its remote is written with.
  defp another_repository?(_cwd, %{kind: "azure-devops"}, _server, _repository), do: false

  defp another_repository?(cwd, host, server, repository) do
    named? = &(RepositoryKey.path(&1) == RepositoryKey.path(repository))
    own = if host.kind == "github", do: "#{server}/#{host.repository}", else: host.repository

    not named?.(host.repository) and
      case lookup(cwd, host.kind, own) do
        {:ok, %{"nameWithOwner" => name}} -> not named?.(name)
        _ -> true
      end
  end

  # The address of `to` on the server that `url`, the address of `from`, reaches, the same
  # way it does (its scheme, port or `Host` alias), less a password it holds.
  defp readdressed(url, from, to) do
    url
    |> String.replace(~r{^(https?://[^/@:]*):[^/@]*@}i, "\\1@")
    |> String.replace(~r{#{Regex.escape(from)}(?=(?:\.git)?/*$)}i, fn _ -> to end)
  end

  # Whether the server a pull request's address names is not the checkout's. Its hostname
  # has to be the checkout's, through whatever `Host` alias an SSH remote is written with.
  # The port counts only beside an http(s) remote, which says the web one: a link naming a
  # port of its own is then that server's, never the checkout on another port (#4263), and
  # on GitHub the port is part of the server a token is saved for. An SSH remote says
  # nothing of the web port, so beside one the hostname alone decides; a link that names no
  # port is the checkout's either way.
  defp elsewhere?(name, server, %{host: host, kind: kind}, url) do
    cond do
      kind == "github" and not ssh?(url) -> server != host
      name != ssh_hostname(host, url) -> true
      ssh?(url) -> false
      server == name -> false
      true -> server != PullRequests.web_server(url)
    end
  end

  # The host an SSH remote really reaches: `github-work` of `git@github-work:acme/web.git`
  # is a `Host` alias in ssh_config, and `ssh -G` prints the `hostname` git and gh end up
  # using. The name as written when ssh does not answer in time.
  defp ssh_hostname(name, url) do
    with true <- ssh?(url) and not String.starts_with?(name, "-"),
         {:ok, out, _} <- SourceControl.Cli.run("ssh", ["-G", name], timeout: 3_000),
         [_, resolved] <- Regex.run(~r/^hostname (\S+)$/m, out) do
      String.downcase(resolved)
    else
      _ -> name
    end
  end

  defp clone_url(name, _server, repository, true),
    do: "git@#{RepositoryKey.url_host(name)}:#{repository}.git"

  defp clone_url(_name, server, repository, false),
    do: "https://#{RepositoryKey.url_host(server)}/#{repository}.git"

  # A repository that is not the checkout's gets a remote of its own, named after its owner.
  defp host_remote(cwd, %{remote: nil, hostname: _} = host) do
    case ensure_remote(cwd, host.repository |> String.split("/") |> hd(), host.url) do
      {:ok, remote} -> {:ok, %{host | remote: remote}}
      {:error, {_status, detail}} -> error("preparePullRequestThread", cwd, detail)
    end
  end

  defp host_remote(_cwd, host), do: {:ok, host}

  # As `ensureNoTrackedChanges`: untracked files do not count.
  defp clean(cwd, pr) do
    case Git.ok(cwd, ~w(status --porcelain --untracked-files=no)) do
      {:ok, ""} ->
        :ok

      {:ok, _} ->
        error(
          "preparePullRequestThread",
          cwd,
          "This repository has uncommitted changes. Commit or stash them before checking out " <>
            "pull request #{Links.sigil(pr)}#{pr["number"]} here, or check it out in its own folder."
        )

      {:error, {_status, detail}} ->
        error("preparePullRequestThread", cwd, detail)
    end
  end

  # The primary remote, its configured URL (before any `insteadOf`) and the host it is on.
  defp host(cwd) do
    remote = Git.primary_remote(cwd) || "origin"

    url = Git.remote_url(cwd, remote)
    parsed = url && PullRequests.parse_remote(url)

    kind =
      if parsed && parsed.kind in ~w(gitlab bitbucket forgejo azure-devops),
        do: parsed.kind,
        else: "github"

    %{
      remote: remote,
      url: url,
      kind: kind,
      repository: parsed && parsed.repository,
      host: parsed && parsed.host
    }
  end

  # A pull request as `gh pr view` names it, plus `headRepository` (`owner/name`, nil
  # when the host does not say), `headOwner` and `headSha`.
  defp read(cwd, host, reference, operation) do
    reference = reference |> String.trim() |> String.replace(~r/^#(\d+)$/, "\\1")

    case fetch_pr(cwd, host, reference) do
      {:ok, %{"number" => number, "headRefName" => head} = pr}
      when is_integer(number) and is_binary(head) ->
        if match?({:ok, _}, Git.ok(cwd, ["check-ref-format", "--branch", head])),
          do: {:ok, pr},
          else: error(operation, cwd, "The host answered with an invalid head branch.")

      {:ok, _} ->
        error(operation, cwd, "The host answered in an unexpected shape.")

      {:error, {:not_found, _}} ->
        error(operation, cwd, @not_found)

      # The host's words may echo the link the user pasted.
      {:error, {_reason, detail}} ->
        error(operation, cwd, UserFacingErrors.scrub_names(to_string(detail), [reference]))
    end
  end

  # The GitLab server the merge request is on: another host's its URL named, else the
  # checkout's primary remote's, so glab does not pick one from the other remotes.
  defp gitlab_host(host) do
    host = Map.get(host, :hostname) || Map.get(host, :host)
    host && RepositoryKey.url_host(host)
  end

  # gh goes to an address's host without its port, so one with a port is given in parts.
  defp viewed(reference) do
    with server when is_binary(server) <- PullRequests.web_server(reference),
         true <- String.contains?(server, ":"),
         [_, repository, number] <-
           Regex.run(~r{\A[^:]+://[^/]+/([^/]+/[^/]+)/pull/(\d+)}, reference) do
      ["pr", "view", number, "--repo", "#{server}/#{repository}"]
    else
      _ -> ["pr", "view", reference]
    end
  end

  defp fetch_pr(cwd, %{kind: "github"}, reference) do
    with {:ok, out} <- GitHub.gh(cwd, viewed(reference) ++ ["--json", @gh_fields]),
         {:ok, pr} <- decode(out) do
      owner = get_in(pr, ["headRepositoryOwner", "login"])
      repo = pr["headRepository"] || %{}

      # An older gh names the head repository and its owner but not its full name.
      full =
        repo["nameWithOwner"] ||
          if(is_binary(owner) and is_binary(repo["name"]), do: "#{owner}/#{repo["name"]}")

      {:ok,
       pr
       |> Map.drop(~w(headRepositoryOwner headRefOid))
       |> Map.merge(%{
         "isCrossRepository" => pr["isCrossRepository"] == true,
         "headRepository" => full,
         "headOwner" => owner || (full && full |> String.split("/") |> hd()),
         "headSha" => pr["headRefOid"]
       })}
    end
  end

  defp fetch_pr(cwd, %{kind: "gitlab"} = host, reference) do
    case SourceControl.Cli.run("glab", ["mr", "view", reference, "--output", "json"],
           cd: cwd,
           host: gitlab_host(host),
           timeout: 30_000
         ) do
      {:ok, out, _} ->
        with {:ok, mr} <- decode(out), do: {:ok, gitlab(mr)}

      {:error, {_reason, detail}} = failure ->
        if detail =~ ~r/not found|404/i, do: {:error, {:not_found, detail}}, else: failure
    end
  end

  defp fetch_pr(_cwd, %{kind: "bitbucket", repository: repository} = host, reference) do
    with {:ok, number} <- number(reference, ~r/(?:^|\/pull-requests\/)(\d+)(?:$|[\/?#])/) do
      # The user's own checkout goes out while background reads wait out a rate limit.
      case SourceControl.bitbucket_request("/repositories/#{repository}/pullrequests/#{number}",
             user: true,
             host: Map.get(host, :hostname) || Map.get(host, :host)
           ) do
        {:ok, pr} -> {:ok, bitbucket(pr)}
        error -> error
      end
    end
  end

  defp fetch_pr(cwd, %{kind: "forgejo"} = host, reference) do
    with {:ok, number} <- number(reference, ~r/(?:^|\/pulls\/)(\d+)(?:$|[\/?#])/),
         {:ok, body, _} <-
           Forgejo.api(
             cwd,
             [repository: host.repository, remote_url: host.url],
             "repos/#{Forgejo.encode_repository(host.repository)}/pulls/#{number}"
           ),
         {:ok, pr} <- decode(body),
         {:ok, pr} <- forgejo(pr),
         do: {:ok, pr}
  end

  # Read as `HalC2.PullRequests.Azure` reads it: the organization named, not detected,
  # and the pull request checked to be in this repository. Azure publishes no ref for a
  # pull request's head, so only an active one not from a fork has a branch worth
  # fetching by name; any other counts as from another repository, whose branch of the
  # same name is not its head.
  defp fetch_pr(cwd, %{kind: "azure-devops"} = host, reference) do
    project = %{
      root: cwd,
      host: PullRequests.parse_remote(host.url).host,
      repository: host.repository
    }

    with {:ok, number} <- number(reference, ~r/(?:^|\/pullrequest\/)(\d+)(?:$|[\/?#])/),
         {:ok, pr} <- azure_show(project, number),
         :ok <- azure_linked(reference, pr) do
      case PullRequests.Hosts.azure_item(pr) do
        [item] ->
          {:ok,
           %{
             "number" => item["number"],
             "title" => item["title"],
             "url" => item["url"],
             "baseRefName" => item["baseBranch"],
             "headRefName" => item["headBranch"],
             "state" => String.upcase(item["state"]),
             "isCrossRepository" => pr["status"] != "active" or is_map(pr["forkSource"]),
             "headRepository" => nil,
             "headOwner" => nil,
             "headSha" => get_in(pr, ["lastMergeSourceCommit", "commitId"])
           }}

        [] ->
          {:error,
           {:failed,
            "Azure DevOps answered pull request #{number} without its title, branches or address."}}
      end
    end
  end

  # A pull request of this organization that is in another repository says which one,
  # rather than the generic "not found" a mistyped number gets. The shape is the one
  # `HalC2.PullRequests.Azure` refuses another repository's pull request with.
  defp azure_show(project, number) do
    case PullRequests.Azure.show(project, number) do
      {:error, {:not_found, detail}} = error ->
        if detail =~ ~r/^Pull request #{number} of .+ is in .+, not .+\.$/,
          do: {:error, {:failed, detail}},
          else: error

      result ->
        result
    end
  end

  # A pull request's id is its organization's, and is looked up in the checkout's: the
  # one a link names must be in the repository the link names, else it is another.
  defp azure_linked(reference, pr) do
    linked = reference |> String.split(~r{/pullrequest/}i) |> hd()

    if String.contains?(reference, "://") and
         not azure_same?(linked, get_in(pr, ["repository", "webUrl"])) do
      {:error,
       {:failed,
        "Pull request #{pr["pullRequestId"]} of this organization is not in the repository " <>
          "the link names. Open it from a checkout of that repository."}}
    else
      :ok
    end
  end

  # Whether two addresses name one Azure DevOps repository: the organization, project and
  # name compared without case, a space spelled either way, and a trailing `.git` kept as
  # part of the name.
  defp azure_same?(a, b) when is_binary(a) and is_binary(b) do
    key = fn url ->
      with %{organization: org, project: project, name: name} <-
             AzureDefaultBranch.repository(url) do
        org =
          org
          |> String.replace_prefix("https://dev.azure.com/", "")
          |> String.replace(~r{^https://([^./]+)\.visualstudio\.com$}, "\\1")

        Enum.map([org, project, name], &String.downcase/1)
      end
    end

    key.(a) != nil and key.(a) == key.(b)
  end

  defp azure_same?(_a, _b), do: false

  defp number(reference, pattern) do
    case Regex.run(pattern, reference) do
      [_, number] ->
        {:ok, String.to_integer(number)}

      _ ->
        {:error,
         {:failed,
          "Specify a pull request number or #{host_name(pattern.source)} pull request URL."}}
    end
  end

  defp host_name(pattern) do
    cond do
      pattern =~ "pullrequest" -> "Azure DevOps"
      pattern =~ "pulls" -> "Forgejo"
      true -> "Bitbucket"
    end
  end

  defp decode(out) do
    case JSON.decode(out) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, {:failed, "The host answered in an unexpected shape."}}
    end
  end

  # As `normalizeGitLabMergeRequestRecord`: project ids decide when given, else the
  # projects' paths, compared without case.
  defp gitlab(mr) do
    source = gitlab_path(mr["source_project"])
    target = gitlab_path(mr["target_project"])

    cross? =
      case {mr["source_project_id"], mr["target_project_id"]} do
        {a, b} when is_integer(a) and is_integer(b) ->
          a != b

        _ ->
          is_binary(source) and is_binary(target) and
            String.downcase(source) != String.downcase(target)
      end

    %{
      "number" => mr["iid"],
      "title" => mr["title"],
      "url" => mr["web_url"],
      "baseRefName" => mr["target_branch"],
      "headRefName" => mr["source_branch"],
      "state" =>
        case mr["state"] do
          "merged" -> "MERGED"
          s when s in ["closed", "locked"] -> "CLOSED"
          _ -> "OPEN"
        end,
      "isCrossRepository" => cross?,
      "headRepository" => source,
      "headOwner" => source && source |> String.split("/") |> hd(),
      "headSha" => mr["sha"]
    }
  end

  defp gitlab_path(%{} = project),
    do:
      project["path_with_namespace"] ||
        get_in(project, ["namespace", "full_path"]) || get_in(project, ["namespace", "path"])

  defp gitlab_path(_), do: nil

  # A source repository that was deleted names no full name: the pull request is then
  # taken as from the same repository.
  defp bitbucket(pr) do
    source = get_in(pr, ["source", "repository"])
    head = source && source["full_name"]
    base = get_in(pr, ["destination", "repository", "full_name"])

    %{
      "number" => pr["id"],
      "title" => pr["title"],
      "url" => get_in(pr, ["links", "html", "href"]),
      "baseRefName" => get_in(pr, ["destination", "branch", "name"]),
      "headRefName" => get_in(pr, ["source", "branch", "name"]),
      "state" =>
        case pr["state"] do
          "MERGED" -> "MERGED"
          s when s in ["DECLINED", "SUPERSEDED"] -> "CLOSED"
          _ -> "OPEN"
        end,
      "isCrossRepository" => is_binary(head) and is_binary(base) and head != base,
      "headRepository" => head,
      "headOwner" =>
        (source && get_in(source, ["workspace", "slug"])) ||
          (head && head |> String.split("/") |> hd()),
      "headSha" => get_in(pr, ["source", "commit", "hash"])
    }
  end

  defp forgejo(pr) do
    head = get_in(pr, ["head", "repo"])
    base = get_in(pr, ["base", "repo"])
    sha = get_in(pr, ["head", "sha"])

    if object_id?(sha) do
      {:ok,
       %{
         "number" => pr["number"],
         "title" => pr["title"],
         "url" => pr["html_url"],
         "baseRefName" => get_in(pr, ["base", "ref"]),
         "headRefName" => get_in(pr, ["head", "ref"]),
         "state" =>
           cond do
             pr["merged"] == true -> "MERGED"
             pr["state"] == "closed" -> "CLOSED"
             true -> "OPEN"
           end,
         "isCrossRepository" =>
           is_map(head) and is_map(base) and head["full_name"] != base["full_name"],
         "headRepository" => head && head["full_name"],
         "headOwner" => head && get_in(head, ["owner", "login"]),
         "headSha" => sha
       }}
    else
      {:error,
       {:failed,
        "The Forgejo server returned an invalid pull request head SHA; expected 40 or 64 hexadecimal characters."}}
    end
  end

  defp object_id?(sha) when is_binary(sha),
    do: Regex.match?(~r/\A(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})\z/, sha)

  defp object_id?(_sha), do: false

  defp resolved(pr),
    do: %{
      "number" => pr["number"],
      "title" => pr["title"],
      "url" => pr["url"],
      "baseBranch" => pr["baseRefName"],
      "headBranch" => pr["headRefName"],
      "state" => GitHub.state(pr)
    }

  # --- local ---------------------------------------------------------------------------

  defp local(cwd, host, pr) do
    with {:ok, branch} <- checkout(cwd, host, pr) do
      branch = branch || Git.current_branch(cwd) || pr["headRefName"]
      configure_upstream(cwd, host, pr, branch)

      {:ok,
       %{
         "pullRequest" => resolved(pr),
         "branch" => branch,
         "worktreePath" => nil,
         "isOnPullRequestHead" => onto_head(cwd, pr["headSha"])
       }}
    else
      {:error, {_reason, detail}} -> error("preparePullRequestThread", cwd, detail)
    end
  end

  # Some hosts' checkouts only switch branches; the head is reached here, forward only,
  # as `moveToPullRequestHead`.
  defp onto_head(cwd, sha) do
    with true <- is_binary(sha) and Regex.match?(~r/\A[0-9a-fA-F]{7,64}\z/, sha),
         target when is_binary(target) <- rev(cwd, sha) do
      refresh(cwd, target, nil)
    else
      _ -> false
    end
  end

  # `gh pr checkout` without `--force` switches to an existing local branch and then
  # fast-forwards it, failing after the switch when the branch has commits of its own
  # and the pull request has moved on. That is refused here, before anything moves.
  defp not_diverged(cwd, host, pr, branch) do
    mine = rev(cwd, "refs/heads/#{branch}")
    sha = pr["headSha"]

    head =
      if is_binary(sha) and Regex.match?(~r/\A[0-9a-fA-F]{7,64}\z/, sha) do
        rev(cwd, sha) || fetched_head(cwd, host, pr)
      end

    if mine && head && mine != head &&
         not ancestor?(cwd, mine, head) && not ancestor?(cwd, head, mine) do
      {:error,
       {:failed,
        "The local branch #{branch} has commits that are not on pull request #{Links.sigil(pr)}#{pr["number"]}, " <>
          "and the pull request has commits the branch lacks. Nothing was changed. " <>
          "Merge or rebase the branch onto the pull request, or check it out in its own folder."}}
    else
      :ok
    end
  end

  defp ancestor?(cwd, older, newer),
    do: match?({:ok, _}, Git.ok(cwd, ["merge-base", "--is-ancestor", older, newer]))

  # The pull request's ref from the checkout's remote when its head is not here yet
  # (best effort: `gh` fetches it again).
  defp fetched_head(cwd, %{remote: remote} = host, pr) when is_binary(remote) do
    with {:ok, _} <-
           Git.ok(cwd, ["fetch", "--quiet", "--no-tags", "--", remote, pr_ref(host, pr)]),
         {:ok, sha} <- Git.ok(cwd, ["rev-parse", "--verify", "FETCH_HEAD^{commit}"]) do
      String.trim(sha)
    else
      _ -> nil
    end
  end

  defp fetched_head(_cwd, _host, _pr), do: nil

  # `gh` and `glab` check out with a git of their own, which a project whose agent runs in
  # the sandbox does not have run in it.
  defp contained?(cwd), do: Git.Contained.place(cwd) != nil

  # The CLIs' own checkouts take a number, which they look up in the checkout's repository.
  defp checkout(cwd, %{kind: kind, hostname: _} = host, pr) when kind in ["github", "gitlab"],
    do: checkout_own(cwd, host, pr)

  # `gh pr checkout` does not know a remote with a port.
  defp checkout(cwd, %{kind: "github"} = host, pr) do
    if ported?(host) or contained?(cwd) or taken?(cwd, host, pr, pr["headRefName"]) do
      checkout_own(cwd, host, pr)
    else
      with :ok <- not_diverged(cwd, host, pr, pr["headRefName"]),
           {:ok, _} <-
             GitHub.gh(cwd, ["pr", "checkout", "#{pr["number"]}"], timeout: 120_000),
           do: {:ok, nil}
    end
  end

  defp checkout(cwd, %{kind: "gitlab"} = host, pr) do
    if contained?(cwd) or taken?(cwd, host, pr, pr["headRefName"]) do
      checkout_own(cwd, host, pr)
    else
      with {:ok, _, _} <-
             SourceControl.Cli.run("glab", ["mr", "checkout", "#{pr["number"]}"],
               cd: cwd,
               host: gitlab_host(host),
               timeout: 120_000
             ),
           do: {:ok, nil}
    end
  end

  # Bitbucket publishes no pull request ref: the head branch comes from the repository
  # it lives in.
  defp checkout(cwd, %{kind: "bitbucket"} = host, pr) do
    with {:ok, remote} <- head_remote(cwd, host, pr) || {:ok, host.remote},
         do:
           checkout_head(
             cwd,
             remote,
             pr["headRefName"],
             own_branch(cwd, host, pr, pr["headRefName"])
           )
  end

  # Azure publishes no pull request ref either; unlike Bitbucket's, a head it cannot
  # place in this repository is not guessed from a branch of the same name.
  defp checkout(cwd, %{kind: "azure-devops"} = host, pr) do
    with {:ok, remote} <- head_remote(cwd, host, pr) || {:error, {:failed, unfetchable(pr)}},
         do:
           checkout_head(
             cwd,
             remote,
             pr["headRefName"],
             own_branch(cwd, host, pr, pr["headRefName"])
           )
  end

  # As fj's checkout (`checkoutChangeRequest`): the server's `refs/pull/<n>/head`,
  # fetched from the repository's SSH address when the checkout is reached over SSH,
  # into `pulls/<n>`, then brought to the head keeping uncommitted files.
  defp checkout(cwd, %{kind: "forgejo"} = host, pr) do
    branch = own_branch(cwd, host, pr, "pulls/#{pr["number"]}")

    with {:ok, url} <- forgejo_url(cwd, host),
         {:ok, _} <-
           Git.ok(cwd, ["fetch", "--quiet", "--", url, "refs/pull/#{pr["number"]}/head"]),
         {:ok, head} <- fetched_commit(cwd),
         {:ok, _} <-
           if(rev(cwd, "refs/heads/#{branch}"),
             do: Git.ok(cwd, ["checkout", "--quiet", branch]),
             else: Git.ok(cwd, ["checkout", "--quiet", "-b", branch, "FETCH_HEAD"])
           ),
         {:ok, _} <- Git.ok(cwd, ["reset", "--quiet", "--keep", head]),
         do: {:ok, branch}
  end

  # What `gh pr checkout` does, with HAL-C2's own git: a fork's branch named like the one
  # it is to be merged into is not put on that one.
  defp checkout_own(cwd, host, pr) do
    head = pr["headRefName"]
    fork? = pr["isCrossRepository"] and head == pr["baseRefName"]
    name = if fork? && pr["headOwner"], do: "#{pr["headOwner"]}/#{head}", else: head
    branch = own_branch(cwd, host, pr, name)

    with :ok <- not_diverged(cwd, host, pr, branch), do: checkout_ref(cwd, host, pr, branch)
  end

  # A pull request's own ref (`pr_ref/2`), onto `branch` when the checkout has none, else onto the
  # one it has (`onto_head/2` then moves it forward).
  defp checkout_ref(cwd, host, pr, branch) do
    with {:ok, _} <-
           Git.ok(cwd, ["fetch", "--quiet", "--no-tags", "--", host.remote, pr_ref(host, pr)]),
         {:ok, _} <-
           if(rev(cwd, "refs/heads/#{branch}"),
             do: Git.ok(cwd, ["checkout", "--quiet", branch]),
             else: Git.ok(cwd, ["checkout", "--quiet", "-b", branch, "FETCH_HEAD"])
           ),
         do: {:ok, branch}
  end

  # The head branch fetched from `remote` by its full name (a tag of the same name would
  # win over a bare one), then checked out as `branch`: made at the fetched commit when absent, else
  # switched to as it is, never reset, for `onto_head/2` to move forward.
  defp checkout_head(cwd, remote, head, branch) do
    with {:ok, _} <-
           Git.ok(cwd, ["fetch", "--quiet", "--no-tags", "--", remote, "refs/heads/#{head}"]),
         {:ok, _} <-
           if(rev(cwd, "refs/heads/#{branch}"),
             do: Git.ok(cwd, ["checkout", "--quiet", branch, "--"]),
             else: Git.ok(cwd, ["checkout", "--quiet", "-b", branch, "FETCH_HEAD", "--"])
           ),
         do: {:ok, branch}
  end

  defp unfetchable(pr),
    do:
      "Pull request #{Links.sigil(pr)}#{pr["number"]} has no ref to fetch on this host, and its head is not " <>
        "an open branch of this repository."

  defp forgejo_url(_cwd, %{hostname: _, url: url}), do: {:ok, url}

  defp forgejo_url(cwd, host) do
    with {:ok, urls} <- lookup(cwd, "forgejo", host.repository),
         do: {:ok, if(ssh?(host.url), do: urls["sshUrl"], else: urls["url"])}
  end

  defp fetched_commit(cwd) do
    case Git.ok(cwd, ["rev-parse", "--verify", "FETCH_HEAD^{commit}"]) do
      {:ok, sha} ->
        sha = String.trim(sha)

        if object_id?(sha),
          do: {:ok, sha},
          else: {:error, {:failed, "The fetched pull request ref is not a commit."}}

      failure ->
        failure
    end
  end

  # `HalC2.SourceControl.lookup/1`'s clone addresses, its failure as `{reason, detail}`.
  defp lookup(cwd, provider, repository) do
    case SourceControl.lookup(%{"provider" => provider, "repository" => repository, "cwd" => cwd}) do
      {:ok, urls} -> {:ok, urls}
      {:error, failure} -> {:error, {:failed, detail(failure)}}
    end
  end

  # --- worktree ------------------------------------------------------------------------

  # `name` for the pull request's branch, or a `fork_branch/3` when it cannot have that one.
  defp own_branch(cwd, host, pr, name),
    do: if(taken?(cwd, host, pr, name), do: fork_branch(cwd, host, pr), else: name)

  # Whether the pull request cannot be put on a branch `name`: the one here is another's, or
  # git cannot make it beside a branch on its path (`fix` and `fix/tax`, either way round).
  defp taken?(cwd, host, pr, name),
    do: anothers?(cwd, host, pr, name) or Git.branch_path_taken?(cwd, name)

  # `hal-c2/pr-<n>/<branch>`, or the first of the next names no branch here is in the way of:
  # git cannot put one under a branch named `hal-c2` or `hal-c2/pr-<n>` (upstream #35768),
  # and another repository's pull request of the same number may have the name.
  defp fork_branch(cwd, host, %{"number" => number} = pr) do
    fragment = TextGeneration.branch_fragment(pr["headRefName"])
    flat = "hal-c2-pr-#{number}-#{String.replace(fragment, "/", "-")}"

    ["hal-c2/pr-#{number}/#{fragment}", "hal-c2-pr-#{number}/#{fragment}", flat]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{flat}-#{&1}"))
    |> Enum.find(&(not taken?(cwd, host, pr, &1)))
  end

  # Whether the checkout has a `branch` that is not the pull request's to take, however
  # their histories compare. For a pull request of another repository that is any it was not
  # checked out onto. For one of the checkout's own it is one checked out for another
  # repository's, which does not follow the checkout's remote; a branch nothing was
  # recorded for is the checkout's.
  defp anothers?(cwd, host, pr, branch) do
    if rev(cwd, "refs/heads/#{branch}") == nil or checked_out?(cwd, branch, pr["url"]) do
      false
    else
      recorded = recorded(cwd, branch)

      is_map_key(host, :hostname) or
        (recorded != nil and is_binary(pr["url"]) and
           Path.dirname(recorded) != Path.dirname(pr["url"]) and
           config(cwd, "branch.#{branch}.remote") != host.remote)
    end
  end

  defp worktree(cwd, host, pr) do
    head = pr["headRefName"]

    branch =
      if pr["isCrossRepository"],
        do: fork_branch(cwd, host, pr),
        else: own_branch(cwd, host, pr, head)

    with {:ok, root} <- Git.ok(cwd, ~w(rev-parse --show-toplevel)),
         root = Git.path(root),
         # Before any worktree is taken for it, whether it is fetched anew or reused.
         true <- fetchable?(host, pr) || {:error, {:failed, unfetchable(pr)}},
         worktrees = worktrees(cwd) do
      # As `findLocalHeadBranch`: the branch itself, or for a pull request of a fork of the
      # checkout's repository a branch elsewhere that only shares the head's bare name.
      bare? = pr["isCrossRepository"] and not is_map_key(host, :hostname)

      existing =
        cond do
          worktrees[branch] -> {worktrees[branch], branch}
          bare? and worktrees[head] not in [nil, root] -> {worktrees[head], head}
          true -> nil
        end

      case existing do
        {^root, _} ->
          error("preparePullRequestThread", cwd, @in_root)

        {path, ^branch} ->
          {:ok, prepared(pr, branch, path, reuse(path, host, pr, branch))}

        # Somebody else's work: handed back untouched.
        {path, _other} ->
          {:ok, prepared(pr, branch, path, false)}

        # A branch of that name already here keeps its commits: it gets the worktree and
        # moves onto the head only by a fast-forward, whatever it followed before (an
        # upstream it was not following the pull request on vouches for no reset). One made
        # just now is looked at too: git may have been told to put another commit there
        # meanwhile, and the head branch may be past the pull request's head.
        nil ->
          kept? = rev(cwd, "refs/heads/#{branch}") != nil

          with :ok <- if(kept?, do: :ok, else: materialize(cwd, host, pr, branch)),
               {:ok, %{"worktree" => %{"path" => path}}} <-
                 HalC2.Vcs.create_worktree(%{"cwd" => cwd, "refName" => branch}),
               do:
                 {:ok,
                  prepared(
                    pr,
                    branch,
                    path,
                    (not kept? and rev(path, "HEAD") == pr["headSha"]) or
                      reuse(path, host, pr, branch, false)
                  )}
      end
    else
      {:error, {_status, detail}} -> error("preparePullRequestThread", cwd, detail)
      {:error, _} = error -> error
    end
  end

  # Whether the head can be fetched at all: the host's pull request ref, else its branch
  # in a repository `head_remote/3` can name.
  defp fetchable?(host, pr),
    do:
      pr_ref(host, pr) != nil or not pr["isCrossRepository"] or
        is_binary(pr["headRepository"])

  defp prepared(pr, branch, path, on_head?),
    do: %{
      "pullRequest" => resolved(pr),
      "branch" => branch,
      "worktreePath" => path,
      "isOnPullRequestHead" => on_head?
    }

  # The head branch from the repository it lives in, following it where git lets it, else
  # the host's pull request ref; a pull request whose head repository is unknown goes
  # straight to the ref. As `materializePullRequestHeadBranch`, but forcing nothing: a
  # `branch` made here meanwhile keeps its commits.
  defp materialize(cwd, host, pr, branch) do
    head = pr["headRefName"]

    primary =
      case head_remote(cwd, host, pr) do
        nil ->
          nil

        {:ok, remote} ->
          with {:ok, _} <- fetch_branch(cwd, remote, head),
               {:ok, _} <- Git.ok(cwd, ["branch", "--", branch, "#{remote}/#{head}"]) do
            follow(cwd, remote, head, branch)
            :ok
          end

        failure ->
          failure
      end

    case primary do
      :ok ->
        :ok

      nil ->
        with {:error, cause} <- fetch_pr_branch(cwd, host, pr, branch),
             do: error("preparePullRequestThread", cwd, detail(cause))

      {:error, primary} ->
        with {:error, fallback} <- fetch_pr_branch(cwd, host, pr, branch) do
          error(
            "preparePullRequestThread",
            cwd,
            "Repository-head and pull-request-ref fetches both failed for pull request #{Links.sigil(pr)}#{pr["number"]}: " <>
              "#{detail(primary)}; #{detail(fallback)}"
          )
        end
    end
  end

  defp fetch_pr_branch(cwd, host, pr, branch) do
    case pr_ref(host, pr) do
      nil ->
        {:error, {:failed, "#{host.kind} has no pull request ref to fetch."}}

      ref ->
        with {:ok, _} <-
               Git.ok(cwd, [
                 "fetch",
                 "--quiet",
                 "--no-tags",
                 "--",
                 host.remote,
                 "#{ref}:refs/heads/#{branch}"
               ]),
             do: :ok
    end
  end

  defp pr_ref(%{kind: "gitlab"}, pr), do: "refs/merge-requests/#{pr["number"]}/head"
  defp pr_ref(%{kind: kind}, _pr) when kind in ["bitbucket", "azure-devops"], do: nil
  defp pr_ref(_host, pr), do: "refs/pull/#{pr["number"]}/head"

  defp fetch_branch(cwd, remote, head),
    do:
      Git.ok(cwd, [
        "fetch",
        "--quiet",
        "--no-tags",
        "--",
        remote,
        "+refs/heads/#{head}:refs/remotes/#{remote}/#{head}"
      ])

  # Best effort: the branch follows the pull request's own branch, so a push lands on
  # the pull request. As `configurePullRequestHeadUpstream`. `{:ok, ref}`: the head
  # branch's remote-tracking ref, fetched just now.
  defp configure_upstream(cwd, host, pr, branch) do
    head = pr["headRefName"]

    with {:ok, remote} <- head_remote(cwd, host, pr),
         {:ok, _} <- fetch_branch(cwd, remote, head) do
      follow(cwd, remote, head, branch)
      {:ok, "refs/remotes/#{remote}/#{head}"}
    end
  end

  # Makes `head` of `remote` the branch's upstream. Git takes none that the remote's fetch
  # rules leave out: such a head is added to them, by itself (upstream #27853).
  defp follow(cwd, remote, head, branch) do
    upstream = ["branch", "--set-upstream-to=#{remote}/#{head}", "--", branch]

    with {:error, _} = failure <- Git.ok(cwd, upstream) do
      key = "remote.#{remote}.fetch"
      rule = rule(remote, head)

      with {:ok, rules} <- Git.ok(cwd, ["config", "--get-all", key]),
           false <- rules |> String.split("\n", trim: true) |> Enum.any?(&names?(&1, head)),
           {:ok, _} <- HalC2.Vcs.write_config(cwd, ["config", "--add", key, rule]) do
        Git.ok(cwd, upstream)
      else
        _ -> failure
      end
    end
  end

  # The fetch rule for `head` alone. As a pattern: once the branch is deleted on the host, a
  # rule naming it outright fails every `git fetch` of the remote. `*` stands for nothing in
  # `head` itself, and inside `heads` for nothing another branch is likely to have: only one
  # like `x/heads/feature` fits around it. Whoever may push there can name such a branch, so
  # the target begins with the remote's own tracking refs, spelled out, which none can leave,
  # and by which `git remote rename` knows the rule for the remote's.
  defp rule(remote, head) do
    {from, to} = String.split_at(head, div(String.length(head) + 1, 2))
    "+refs/h*eads/#{head}:refs/remotes/#{remote}/#{from}*#{to}"
  end

  # Whether a fetch rule is about the branch: it fetches it, or keeps it out (`^`), which no
  # other rule undoes.
  defp names?(rule, head) do
    [from | _] = rule |> String.trim_leading("+") |> String.trim_leading("^") |> String.split(":")
    pattern = from |> Regex.escape() |> String.replace("\\*", ".*")
    Regex.match?(~r/\A#{pattern}\z/, "refs/heads/#{head}")
  end

  # The remote the head branch lives on: the primary one for a pull request from the
  # same repository, a fork's own (added when missing), or nil when the host does not
  # say which repository a fork's pull request comes from.
  defp head_remote(cwd, host, pr) do
    repository = pr["headRepository"]

    cond do
      not pr["isCrossRepository"] ->
        {:ok, host.remote}

      not is_binary(repository) ->
        nil

      host.repository && String.downcase(repository) == String.downcase(host.repository) ->
        {:ok, host.remote}

      true ->
        with {:ok, url} <- fork_url(cwd, host, repository) do
          owner = pr["headOwner"] || repository |> String.split("/") |> hd()
          ensure_remote(cwd, owner, url)
        end
    end
  end

  # A fork of a repository that is not the checkout's is reached as that one is.
  defp fork_url(_cwd, %{hostname: _} = host, repository),
    do: {:ok, readdressed(host.url, host.repository, repository)}

  defp fork_url(cwd, host, repository) do
    with {:ok, urls} <- look_up(cwd, host, repository),
         do: {:ok, if(ssh?(host.url), do: urls["sshUrl"], else: urls["url"])}
  end

  # `lookup/3` of a repository on the checkout's own `host`: gh looks one named without its
  # server up on the one it goes to by default, which is github.com unless the machine says
  # otherwise — so an Enterprise server's repository is named with it, port or no port
  # (#4263).
  defp look_up(cwd, host, repository) do
    name = if own_server?(host), do: "#{host.host}/#{repository}", else: repository
    lookup(cwd, host.kind, name)
  end

  # Whether `host`, the checkout's own, is a GitHub server of its own rather than the
  # public one.
  defp own_server?(%{kind: "github", host: host}) when is_binary(host),
    do: RepositoryKey.host_name(host) != "github.com"

  defp own_server?(_host), do: false

  # Whether `host`, the checkout's own, is a GitHub server on a port of its own.
  defp ported?(host), do: host.kind == "github" and String.contains?(host.host || "", ":")

  defp ssh?(nil), do: false

  defp ssh?(url),
    do: String.match?(url, ~r/^ssh:\/\//i) or scp_like?(url)

  # `user@host:path`, or `host:path` where ssh_config names the user. Not a Windows
  # drive (`C:\repo`, one letter) nor a path.
  @scp_like ~r/^(?:[^\/:@]+@)?[^\/:@\\]{2,}:(?!\/\/)/

  defp scp_like?(url), do: String.match?(url, @scp_like)

  # A remote already at `url` (by `HalC2.AgentSessions.remote_key/1`), else a new one
  # named after `owner`, numbered when that name is taken. As `ensureRemote`.
  defp ensure_remote(cwd, owner, url) do
    remotes =
      case Git.ok(cwd, ["config", "--get-regexp", ~S"^remote\..*\.url$"]) do
        {:ok, out} ->
          for line <- String.split(out, "\n", trim: true),
              [_, name, value] <- [Regex.run(~r/^remote\.(.+)\.url (.*)$/, line)],
              do: {name, value}

        _ ->
          []
      end

    key = AgentSessions.remote_key(url)

    case Enum.find(remotes, fn {_, value} -> AgentSessions.remote_key(value) == key end) do
      {name, _} ->
        {:ok, name}

      nil ->
        names = MapSet.new(remotes, &elem(&1, 0))
        preferred = remote_name(owner)

        name =
          Stream.iterate(0, &(&1 + 1))
          |> Stream.map(&if(&1 == 0, do: preferred, else: "#{preferred}-#{&1}"))
          |> Enum.find(&(not MapSet.member?(names, &1)))

        with {:ok, _} <- Git.ok(cwd, ["remote", "add", "--", name, url]), do: {:ok, name}
    end
  end

  defp remote_name(owner) do
    name = owner |> String.replace(~r/[^A-Za-z0-9._-]+/, "-") |> String.trim("-")
    if name == "", do: "fork", else: name
  end

  # A reused worktree: its branch follows the pull request's, then moves onto the head
  # the host's pull request ref names (else the head branch, as fetched just now) when
  # that loses nothing; with `rewrite?` false, only by a fast-forward. Whether it is on
  # the head afterwards: an upstream a failed fetch left in place may be stale or
  # another remote's, so it names no head.
  defp reuse(path, host, pr, branch, rewrite? \\ true) do
    # Read before the upstream is fetched: once it has jumped to a rewritten head there
    # is no telling a checkout that holds nothing of its own from one with commits.
    before = if rewrite?, do: rev(path, "@{upstream}")
    followed = configure_upstream(path, host, pr, branch)

    target =
      with ref when is_binary(ref) <- pr_ref(host, pr),
           {:ok, _} <- Git.ok(path, ["fetch", "--quiet", "--no-tags", "--", host.remote, ref]) do
        rev(path, "FETCH_HEAD")
      else
        _ ->
          case followed do
            {:ok, fetched} -> rev(path, fetched)
            _ -> nil
          end
      end

    target != nil and refresh(path, target, before)
  end

  @doc """
  Brings the checkout at `path` to the commit `target`, as `refreshCheckedOutBranch`:
  forward when `target` descends from HEAD; a rewritten head only when the tree is
  clean and HEAD is `reset_when`, the commit its upstream held, keeping that commit at
  `refs/worktree/hal-c2/pre-refresh` (a ref of the worktree's own, which no other
  worktree's refresh overwrites and which goes with the worktree). True once there.
  Git runs without a deadline: a checkout stopped halfway through a slow filter such as
  Git LFS is left half updated (upstream #35014).
  """
  def refresh(path, target, reset_when) do
    head = rev(path, "HEAD")

    cond do
      head == target ->
        true

      match?({:ok, out} when out != "", Git.ok(path, ~w(status --porcelain))) ->
        false

      match?({:ok, _}, Git.ok(path, ["merge-base", "--is-ancestor", head, target])) ->
        match?({:ok, _}, Git.ok(path, ["merge", "--ff-only", "--quiet", target]))

      head == reset_when ->
        with {:ok, _} <- Git.ok(path, ["update-ref", "refs/worktree/hal-c2/pre-refresh", head]),
             {:ok, _} <- Git.ok(path, ["reset", "--quiet", "--merge", target]),
             do: true,
             else: (_ -> false)

      true ->
        false
    end
  end

  defp rev(path, revision) do
    case Git.ok(path, ["rev-parse", "--verify", "--quiet", "#{revision}^{commit}"]) do
      {:ok, sha} -> String.trim(sha)
      _ -> nil
    end
  end

  defp worktrees(cwd) do
    case Git.ok(cwd, ~w(worktree list --porcelain)) do
      {:ok, out} ->
        for entry <- String.split(out, "\n\n", trim: true),
            lines = String.split(entry, "\n"),
            "worktree " <> path <- Enum.take(lines, 1),
            "branch refs/heads/" <> branch <-
              Enum.filter(lines, &String.starts_with?(&1, "branch ")),
            into: %{},
            do: {branch, path}

      _ ->
        %{}
    end
  end

  defp detail({_status, detail}), do: to_string(detail)
  defp detail(%{} = failure), do: failure["detail"] || failure["message"] || inspect(failure)
  defp detail(detail), do: to_string(detail)

  defp error(operation, cwd, detail),
    do:
      {:error,
       %{
         "_tag" => "GitManagerError",
         "operation" => operation,
         "cwd" => cwd,
         "detail" => to_string(detail),
         "message" => "Git manager failed in #{operation}: #{detail}"
       }}
end
