defmodule HalC2.PullRequests do
  @moduledoc """
  Pull requests for this MC's projects (`pullRequests.*`). A project's repository is
  its checkout's primary remote; GitHub repositories are read and changed through `gh`
  (`HalC2.PullRequests.GitHub`). The listing also reads GitLab, Forgejo, Azure DevOps
  and Bitbucket projects (`HalC2.PullRequests.Hosts`), and a GitLab merge request's
  preview, detail, checks, conversation and diff are read, and it is merged, through `glab`
  (`HalC2.PullRequests.GitLab`); other operations on those hosts are answered with
  `PullRequestUnavailableError` (`provider-unsupported`).

  A reference names a project and a repository. The project's own repository is
  served through its checkout; one that also names a `host` may point at any
  repository on that host, served through a checkout there.

  Who is signed in to each host is cached, and link previews for a few seconds
  (`HalC2.PullRequests.Held`). What GitHub and GitLab answered a view is kept for a
  short while too (`HalC2.PullRequests.Reads`): `remembered/6` says for how long. Every
  change made here forgets what is kept of that pull request, and the branches held as
  having it (`HalC2.PullRequests.Branches`), and bumps
  `HalC2.PullRequests.Refreshes`, which clients follow to read again.
  """

  require Logger

  alias HalC2.GitHub.Limits
  alias HalC2.Orchestration.SideChat

  alias HalC2.PullRequests.{
    Azure,
    Bitbucket,
    Branches,
    Forgejo,
    GitHub,
    GitLab,
    GitLabReview,
    Held,
    Hosts,
    Identities,
    LinesByKind,
    Reads,
    Refreshes,
    SeenCommit,
    Sync,
    ViewedMarks
  }

  alias HalC2.RepositoryKey
  alias HalC2.SourceControl.ChangeRequests
  alias HalC2.SourceControl.Cli
  alias HalC2.SourceControl.EnvTokens
  alias HalC2.SourceControl.HostTokens

  @default_limit 99
  # As long as the contract lets a list's cursor be.
  @cursor_length 4_096

  # How long a view's read answers the ones after it, in milliseconds. A commit's diff
  # only changes by GitHub cutting it differently.
  @list_ttl 30_000
  @detail_ttl 15_000
  @diff_ttl 60_000
  @commit_diff_ttl 600_000
  # How old an answer may be when the host fails to give a newer one, or when it says
  # the pull request merged, which nothing undoes.
  @last_good 600_000

  @kinds ~w(github gitlab forgejo azure-devops bitbucket)

  @ssh_hosts {__MODULE__, :ssh_hosts}
  @github_hosts {__MODULE__, :github_hosts}

  @requirements %{
    missing:
      "GitHub CLI (`gh`) is required to browse change requests on this host. Install it from https://cli.github.com/ and reload.",
    unauthenticated: "GitHub CLI is not authenticated. Run `gh auth login` and retry."
  }

  @gitlab_requirements %{
    missing:
      "GitLab CLI (`glab`) is required to read merge requests on this host. Install it from https://gitlab.com/gitlab-org/cli and reload.",
    unauthenticated: "GitLab CLI is not authenticated. Run `glab auth login` and retry."
  }

  @azure_requirements %{
    missing:
      "Azure CLI (`az`) with its azure-devops extension is required to read pull requests on this host. Install it from https://learn.microsoft.com/cli/azure/install-azure-cli, run `az extension add --name azure-devops`, and reload.",
    unauthenticated:
      "Azure CLI is not signed in to this organization. Run `az login` (or `az devops login` with a personal access token) and retry."
  }

  @forgejo_requirements %{
    "cli-missing" =>
      "Forgejo CLI (`fj` 0.6 or later) or Gitea CLI (`tea` 0.16 or later) is required to read pull requests on this host. Install one and reload.",
    "cli-unauthenticated" =>
      "No Forgejo login for this server. Run `fj --host <server-url> auth add-token` (or `tea login add`) and retry."
  }

  @action_refusals %{
    "merge" => "You need write access on this repository to merge.",
    "ready" =>
      "You need write access on this repository, or to have opened this change request, to mark it ready for review.",
    "draft" =>
      "You need write access on this repository, or to have opened this change request, to return it to a draft.",
    "close" =>
      "You need write access on this repository, or to have opened this change request, to close it.",
    "update-branch" =>
      "You need write access on this repository, or to have opened this change request, to update its branch.",
    "reopen" =>
      "You need write access on this repository, or to have opened this change request, to reopen it.",
    "enable-auto-merge" =>
      "You need write access on this repository to have it merged for you once it is ready.",
    "disable-auto-merge" =>
      "You need write access on this repository to stop it being merged for you once it is ready.",
    "revert" => "You need write access on this repository to open a revert pull request.",
    "approve-workflows" =>
      "You need write access on this repository to approve workflows from a fork pull request.",
    "allow-maintainer-edits" =>
      "Only the author of a pull request from a fork can let maintainers edit its branch.",
    "stop-maintainer-edits" =>
      "Only the author of a pull request from a fork can stop maintainers editing its branch."
  }

  @auto_merge_refusal "Auto-merge is not available here: this repository has it switched off, " <>
                        "or the pull request can be merged now."

  @verdict_labels %{
    "approve" => "approve",
    "request-changes" => "request changes on",
    "comment" => "comment on"
  }

  @empty_review "A review needs a summary or at least one comment."

  @reviewer_refusal "You need write access on this repository to ask for a review."

  # Forgejo's refusals where its rules are not GitHub's (`Forgejo.viewer_permissions/1`).
  @forgejo_refusals %{
    "update-branch" => "You need write access on this repository to update its branch.",
    "requestReviewers" =>
      "You need write access on this repository, or to have opened this change request, to ask for a review.",
    "labels" => "You need write access on this repository to change its labels.",
    "comment" =>
      "This conversation is locked: only people with write access on this repository can comment.",
    "archived" => "This repository is archived, so nothing in it can be changed."
  }
  @label_refusal "You need triage access on this repository to change its labels."

  # What a host cannot do at all, said as the user is told it (`PullRequestCapabilities`
  # of the removed server's providers): Azure DevOps writes no remark of any kind,
  # Forgejo has no thread replies or resolution, Bitbucket and Azure DevOps have no
  # reactions or labels, and a host no provider claims cannot be rewritten on. `actions`
  # lists what a host with no action provider here has, so the rest is refused. A host that can
  # do a thing but has no MC provider yet still answers `provider-unsupported`.
  @host_capabilities %{
    "azure-devops" => %{
      comment: false,
      inline: false,
      reply: false,
      resolve: false,
      reactions: false,
      verdicts: [],
      edit_comment: false,
      reviewer_candidates: false,
      labels: false
    },
    "bitbucket" => %{reactions: false, labels: false, actions: ~w(merge close)},
    "gitlab" => %{
      actions:
        ~w(merge ready draft close reopen update-branch enable-auto-merge disable-auto-merge delete-branch)
    },
    "forgejo" => %{reply: false, resolve: false},
    "unknown" => %{edit_change_request: false, edit_comment: false}
  }

  @host_refusal_details %{
    comment: "This host cannot post a comment on a change request.",
    inline: "This host cannot comment on a line of a change request.",
    reply: "This host cannot reply to a review conversation.",
    resolve: "This host cannot resolve a review conversation.",
    reactions: "This host has no reactions.",
    edit_change_request: "This host cannot rewrite a change request.",
    edit_comment: "This host cannot rewrite a comment.",
    reviewer_candidates: "This host cannot say who may review a change request.",
    labels: "This host cannot change the labels on a change request."
  }

  @host_names %{
    "github" => "GitHub",
    "gitlab" => "GitLab",
    "forgejo" => "Forgejo",
    "azure-devops" => "Azure DevOps",
    "bitbucket" => "Bitbucket"
  }

  @methods %{
    "list" => :list,
    "listStats" => :list_stats,
    "summary" => :summary,
    "routing" => :routing,
    "routingIdentity" => :routing_identity,
    "stack" => :stack,
    "linkedThreads" => :linked_threads,
    "detail" => :detail,
    "preview" => :preview,
    "checks" => :checks,
    "activity" => :activity,
    "threadComments" => :thread_comments,
    "changeBreakdown" => :change_breakdown,
    "diffFileContents" => :diff_file_contents,
    "filesViewed" => :files_viewed,
    "setFilesViewed" => :set_files_viewed,
    "runAction" => :run_action,
    "update" => :update,
    "comment" => :comment,
    "updateComment" => :update_comment,
    "submitReview" => :submit_review,
    "replyToThread" => :reply_to_thread,
    "setThreadResolution" => :set_thread_resolution,
    "setReaction" => :set_reaction,
    "invalidate" => :invalidate,
    "reportState" => :report_state,
    "reviewerCandidates" => :reviewer_candidates,
    "requestReviewers" => :request_reviewers,
    "labelCandidates" => :label_candidates,
    "referenceCandidates" => :reference_candidates,
    "setLabels" => :set_labels
  }

  # What the user did, rather than a view reading: these go through a rate-limit pause.
  @asked ~w(setFilesViewed runAction update comment updateComment submitReview replyToThread
            setThreadResolution setReaction requestReviewers setLabels)

  # The bundled plugin package that serves each host kind (`plugins/github`,
  # `plugins/forgejo`, on the GitHost kind). Local git, worktrees, checkpoints
  # and commits are core and never gated; the other hosts a driver here reads
  # (GitLab, Azure DevOps, Bitbucket) have no package yet and stay as they are.
  @host_plugins %{"github" => "github", "forgejo" => "forgejo"}

  @doc """
  Whether the bundled plugin that serves host kind `kind` is running, so its
  pull requests may be read and changed. A kind no package serves is always
  on. With no plugin host on this node the built-in routing applies, as
  `HalC2.Plugins.provider/1` has it.
  """
  def host_plugin_on?(kind) do
    case @host_plugins[kind] do
      nil -> true
      id -> Process.whereis(HalC2.Plugins) == nil or HalC2.Plugins.running?(id)
    end
  end

  @doc """
  Why `what` ("this cannot be done") does not happen on a host of kind `kind`, naming the
  plugin to turn on, or nil while the plugin that serves it is on (`host_plugin_on?/1`).
  """
  def host_plugin_refusal(kind, what) do
    if not host_plugin_on?(kind),
      do:
        "The #{@host_plugins[kind]} plugin is off, so #{what}. Turn it on in Settings › Plugins."
  end

  @doc """
  The gate answer for each distinct plugin-served host kind among
  `projects` (maps with a `:kind`), asking `lookup` (the gate itself by
  default) at most once per kind however many projects share it. A kind
  no package serves is absent from the map and stays always-on where the
  map is read.
  """
  def host_plugin_gates(projects, lookup \\ &host_plugin_on?/1) do
    projects
    |> Enum.map(& &1.kind)
    |> Enum.uniq()
    |> Enum.filter(&Map.has_key?(@host_plugins, &1))
    |> Map.new(&{&1, lookup.(&1)})
  end

  # A kind absent from a `host_plugin_gates/1` map has no plugin serving
  # it, so it stays always-on.
  defp gate_on?(gates, kind), do: Map.get(gates, kind, true)

  # Why a host in the listing cannot be browsed, as every surface shows it
  # (the listing's `providers`): its plugin being off is the user's to fix,
  # a host with no driver is not.
  defp unbrowsable_detail(%{kind: kind}, gates) do
    case @host_plugins[kind] do
      nil ->
        "This host cannot be browsed here yet."

      id ->
        if gate_on?(gates, kind),
          do: "This host cannot be browsed here yet.",
          else: "The #{id} plugin is off. Turn it on in Settings › Plugins to browse this host."
    end
  end

  @doc "Serves `pullRequests.<method>` (`HalC2.Rpc`)."
  def handle(method, input) do
    case @methods[method] do
      nil -> {:error, "pullRequests.#{method} is not served by this MC yet"}
      fun when method in @asked -> HalC2.GitHub.asked(fn -> apply(__MODULE__, fun, [input]) end)
      fun -> apply(__MODULE__, fun, [input])
    end
  end

  @doc """
  `handle/2` as a plugin asks it (`HalC2.Plugins.Host.pull_requests/3`). A plugin also
  reads and reviews a Forgejo pull request: `detail`, `activity`, `routing` and
  `submitReview` answer it in the fields of GitHub's answers a reviewer uses
  (`HalC2.PullRequests.Forgejo`), whose `activity` has authors' standing in the
  repository where the review page's (`Forgejo.conversation/1`) has reactions. A plugin
  acts on what it reads, so `:fresh` has the host asked each time (`remembered/6`).
  """
  def plugin_handle(method, input) when is_map(input) do
    if method in ~w(detail activity routing submitReview) and ref_kind(input) == "forgejo",
      do: forgejo(method, input),
      else: handle(method, Map.put(input, :fresh, true))
  end

  def plugin_handle(method, input), do: handle(method, input)

  defp forgejo("detail", ref) do
    read(
      ref,
      "detail",
      fn project, ctx ->
        with {:ok, detail} <- Forgejo.detail(ctx) do
          {:ok,
           Map.merge(detail, %{
             "provider" => "forgejo",
             "capabilities" => Forgejo.capabilities(),
             "projectId" => project.id,
             "projectTitle" => project.title,
             "workspaceRoot" => project.root,
             "repository" => project.repository,
             "observedAt" => System.system_time(:millisecond)
           })}
        end
      end,
      ["forgejo"]
    )
  end

  defp forgejo("activity", ref),
    do: read(ref, "activity", fn _project, ctx -> Forgejo.activity(ctx) end, ["forgejo"])

  defp forgejo("routing", ref) do
    read(
      ref,
      "routeIdentity",
      fn project, ctx ->
        with {:ok, login} <- Forgejo.signed_in(ctx) do
          {:ok,
           %{
             "accountId" => login,
             "viewer" => login,
             "host" => project.host,
             "provider" => "forgejo",
             "projectTitle" => project.title,
             "workspaceRoot" => project.root
           }}
        end
      end,
      ["forgejo"]
    )
  end

  defp forgejo("submitReview", input) do
    review_refusal(input) ||
      change(input, "submitReview", fn _project, ctx -> forgejo_review(ctx, input) end, [
        "forgejo"
      ])
  end

  defp forgejo_review(ctx, input) do
    verdict = input["verdict"]
    comments = input["comments"] || []

    if verdict != "approve" and String.trim(input["body"] || "") == "" and comments == [] do
      refuse("submitReview", "A review needs a summary or at least one comment.")
    else
      Forgejo.submit_review(ctx, verdict, input["body"] || "", comments, input["commitId"])
    end
  end

  @doc """
  How a plugin's own clone fetches the Forgejo repository of `ref` over HTTP:
  `%{"url", "username", "token"}` (`HalC2.PullRequests.Forgejo.fetch_access/1`).
  Not a client method: only `HalC2.Plugins.Host` calls it.
  """
  def fetch_access(ref),
    do: read(ref, "fetchAccess", fn _project, ctx -> Forgejo.fetch_access(ctx) end, ["forgejo"])

  # --- listing ----------------------------------------------------------------------

  @doc """
  `pullRequests.list`: each GitHub repository read at once, newest update first. A
  repository that could not be read is an entry in `errors` rather than a failure,
  unless no host the listing covers can be read at all. Repositories on a host a git
  host plugin serves (`HalC2.Plugins.GitHost`) are read through it, on the first page.

  A repository GitHub gave up on (a 502 or 504, an answer cut off, no answer in time)
  is held back from the listings that follow, which say when it is read again
  (`HalC2.GitHub.Limits`), and read for a while at the page size that got through. A hand
  refresh (`invalidate/1`) and a read under `HalC2.GitHub.asked/1` go through the hold.
  """
  def list(input) do
    with {:ok, cursors} <- decode_cursors(input["cursors"]) do
      # A host whose bundled plugin is off reads as a host that cannot be
      # browsed here, the way one with no driver does. A host a driver here
      # reads (GitHub, and `Hosts`' kinds) is read by that driver even when
      # its plugin also claims the host on the GitHost kind, so the plugin
      # listing only serves hosts nothing else serves.
      workspace = workspace(input)
      gates = host_plugin_gates(workspace)
      {off, served} = Enum.split_with(workspace, &(not gate_on?(gates, &1.kind)))

      {github, others} = Enum.split_with(served, &(&1.kind == "github"))
      {driven, others} = Enum.split_with(others, &Hosts.kind?(&1.kind))
      {hosted, others} = Enum.split_with(others, &HalC2.Plugins.git_host(&1.host))
      others = others ++ off
      github = Enum.map(github, &asked_as/1)
      plugged = if cursors, do: plugin_listing([]), else: plugin_listing(hosted)

      identities =
        github
        |> Enum.uniq_by(& &1.host)
        |> Task.async_stream(&{&1.host, identity(&1)}, timeout: :infinity)
        |> Map.new(fn {:ok, pair} -> pair end)

      # Who is signed in on each other host a driver here can read.
      driven_viewers =
        driven
        |> Enum.uniq_by(& &1.host)
        |> Task.async_stream(&{&1.host, Hosts.viewer(&1)}, timeout: :infinity)
        |> Map.new(fn {:ok, pair} -> pair end)

      viewers =
        Map.merge(
          for({host, {:ok, login}} <- driven_viewers, into: %{}, do: {host, login}),
          for({host, {:ok, %{"login" => login}}} <- identities, into: %{}, do: {host, login})
        )

      counts = Enum.frequencies_by(github, & &1.host)

      providers =
        for({host, identity} <- identities, do: provider(host, counts[host], identity)) ++
          plugged.providers ++
          driven_providers(driven, driven_viewers) ++
          for {host, [first | _] = on_host} <- Enum.group_by(others, & &1.host) do
            %{
              "host" => host,
              "kind" => first.kind,
              "searchesOnHost" => false,
              "projectCount" => length(on_host),
              "configured" => false,
              "detail" => unbrowsable_detail(first, gates)
            }
          end

      selected =
        if cursors, do: Enum.filter(github, &Map.has_key?(cursors, key(&1))), else: github

      {readable, unreadable} = Enum.split_with(selected, &Map.has_key?(viewers, &1.host))
      result = %{"viewers" => viewers, "providers" => providers}

      driven_selected =
        if cursors, do: Enum.filter(driven, &Map.has_key?(cursors, key(&1))), else: driven

      driven_batches =
        driven_selected
        |> Task.async_stream(
          &read_driven(&1, driven_viewers[&1.host], input, cursors && cursors[key(&1)]),
          max_concurrency: 12,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, batch} -> batch end)

      if readable == [] do
        failures =
          for p <- Enum.uniq_by(selected, & &1.host), {:error, e} <- [identities[p.host]], do: e

        case Enum.find(failures, &(elem(&1, 0) in [:missing, :unauthenticated])) ||
               List.first(failures) do
          failure when failure == nil or hosted != [] or driven_batches != [] ->
            batches = driven_batches

            {:ok,
             Map.merge(result, %{
               "entries" => listed(Enum.flat_map(batches, & &1.entries) ++ plugged.entries),
               "errors" =>
                 Enum.map(unreadable, &unreadable(&1, identities[&1.host])) ++
                   Enum.flat_map(batches, & &1.errors) ++
                   plugged.errors ++ not_on_host(workspace, input),
               "truncated" => Enum.any?(batches, & &1.truncated),
               "nextCursors" => for(b <- batches, b.next, into: %{}, do: {b.key, b.next})
             })}

          failure ->
            provider_error("list", failure)
        end
      else
        batches =
          readable
          |> Task.async_stream(
            &read_repository(&1, viewers[&1.host], input, cursors && cursors[key(&1)]),
            max_concurrency: 12,
            timeout: :infinity
          )
          |> Enum.map(fn {:ok, batch} -> batch end)

        batches = batches ++ driven_batches

        {:ok,
         Map.merge(result, %{
           "entries" => listed(Enum.flat_map(batches, & &1.entries) ++ plugged.entries),
           "errors" =>
             Enum.map(unreadable, &unreadable(&1, identities[&1.host])) ++
               Enum.flat_map(batches, & &1.errors) ++ plugged.errors,
           "truncated" => Enum.any?(batches, & &1.truncated),
           "nextCursors" => for(b <- batches, b.next, into: %{}, do: {b.key, b.next})
         })}
      end
    end
  end

  # Repositories read through their host's plugin, which names their entries' provider.
  defp plugin_listing(projects) do
    at = System.system_time(:millisecond)

    reads =
      for project <- projects, plugin = HalC2.Plugins.git_host(project.host) do
        {project, plugin, HalC2.Plugins.pull_requests(plugin, project.repository)}
      end

    %{
      providers:
        for {host, [{_, plugin, _} | _] = on_host} <- Enum.group_by(reads, &elem(&1, 0).host) do
          %{
            "host" => host,
            "kind" => plugin,
            "searchesOnHost" => false,
            "projectCount" => length(on_host),
            "configured" => true,
            "detail" => nil
          }
        end,
      entries:
        for {project, plugin, {:ok, items}} <- reads, item <- items do
          Map.merge(item, %{
            "provider" => plugin,
            "host" => project.host,
            "projectId" => project.id,
            "projectTitle" => project.title,
            "repository" => project.repository,
            "observedAt" => at
          })
        end,
      errors: for({project, _, {:error, _} = error} <- reads, do: unreadable(project, error))
    }
  end

  # Hosts a driver here can read, once signed in; one that is not is listed as
  # not configured, the way a host with no driver is.
  defp driven_providers(driven, viewers) do
    for {host, [first | _] = on_host} <- Enum.group_by(driven, & &1.host) do
      configured = match?({:ok, _}, viewers[host])

      %{
        "host" => host,
        "kind" => first.kind,
        "searchesOnHost" => first.kind in ["gitlab", "bitbucket"],
        "projectCount" => length(on_host),
        "configured" => configured,
        "detail" =>
          if configured do
            nil
          else
            case viewers[host] do
              {:error, {:unauthenticated, _detail}} when first.kind == "gitlab" ->
                @gitlab_requirements.unauthenticated

              {:error, {reason, _detail}} when reason in [:missing, :unauthenticated] ->
                "This host cannot be browsed here yet."

              {:error, {_reason, detail}} ->
                detail

              _ ->
                "This host cannot be browsed here yet."
            end
          end
      }
    end
  end

  # One driven host's repository: the host was asked for the state (and its own
  # text search where it has one); involvement and the row filters are applied
  # here, and the same boundary cursor as GitHub's carries the list on. The
  # cursor's boundary goes into the host read itself, so a continuation starts
  # where the last page ended instead of re-reading the newest pages.
  defp read_driven(project, {:ok, viewer}, input, cursor) do
    state = input["state"] || "open"
    limit = input["limit"] || @default_limit

    asked = %{
      state: state,
      query: input["query"],
      before: cursor && cursor.boundary,
      narrow: Hosts.narrowed(project, input["filters"], viewer)
    }

    read = fn ->
      with {:ok, %{items: items}} = read <- Hosts.list(project, asked) do
        if ViewedMarks.keeps?(project.kind), do: ViewedMarks.forget_finished(project, items)
        read
      end
    end

    case remembered(project, nil, {:list, asked}, @list_ttl, input, read) do
      {:ok, %{items: items, more: more}, at} ->
        kept =
          for item <- items,
              state == "all" or item["state"] == state,
              involved?(item, input["involvement"] || "all", viewer),
              GitHub.row_match?(item, input["filters"], viewer, true),
              do: item

        fetched =
          if cursor,
            do: Enum.filter(kept, &no_newer?(cursor_at(&1), cursor.boundary)),
            else: kept

        after_seen =
          if cursor,
            do:
              Enum.reject(
                fetched,
                &(same_instant?(cursor_at(&1), cursor.boundary) and
                    &1["number"] in cursor.seen)
              ),
            else: fetched

        slice = Enum.take(after_seen, limit)
        truncated = more or length(after_seen) > limit

        # A page emptied by the filters above still carries on from the oldest
        # row the host read, when that moves the boundary; if it cannot move,
        # the list stops claiming more rather than offering a dead end.
        next =
          cond do
            truncated and slice != [] -> next_cursor(cursor, slice, length(slice))
            truncated and advances?(cursor, items) -> next_cursor(cursor, items, 0)
            true -> nil
          end

        %{
          key: key(project),
          entries: for(item <- slice, do: entry(project, item, viewer, at)),
          errors: [],
          truncated: truncated and next != nil,
          next: next
        }

      {:error, _} = error ->
        failed(project, unreadable(project, error))
    end
  end

  defp read_driven(project, {:error, {reason, _detail}}, _input, _cursor)
       when reason in [:missing, :unauthenticated] do
    %{key: key(project), entries: [], errors: [], truncated: false, next: nil}
  end

  defp read_driven(project, {:error, _} = error, _input, _cursor),
    do: failed(project, unreadable(project, error))

  defp read_driven(project, _viewer, _input, _cursor),
    do: %{key: key(project), entries: [], errors: [], truncated: false, next: nil}

  defp involved?(item, "authored", viewer),
    do:
      item["author"] != nil and
        String.downcase(item["author"]["login"]) == String.downcase(viewer)

  defp involved?(item, "reviewing", viewer),
    do:
      Enum.any?(
        item["reviewRequestLogins"] || [],
        &(String.downcase(&1) == String.downcase(viewer))
      )

  defp involved?(_item, _involvement, _viewer), do: true

  defp provider(host, count, identity) do
    %{
      "host" => host,
      "kind" => "github",
      "searchesOnHost" => true,
      "projectCount" => count,
      "configured" => match?({:ok, _}, identity),
      "detail" =>
        case identity do
          {:ok, _} -> nil
          {:error, {reason, detail}} -> @requirements[reason] || detail
        end
    }
  end

  defp read_repository(project, viewer, input, cursor) do
    project = asked_as(project)

    opts = %{
      state: input["state"] || "open",
      involvement: input["involvement"] || "all",
      viewer: viewer,
      limit: input["limit"] || @default_limit,
      query: input["query"],
      filters: input["filters"],
      cursor: cursor
    }

    read = fn -> read_host_list(project, opts) end

    case remembered(project, nil, {:list, opts}, @list_ttl, input, read) do
      {:ok, page, at} ->
        # The boundary instant is asked for inclusively, so the rows already sent at
        # it come back and are dropped here.
        items =
          if cursor,
            do:
              Enum.reject(
                page.items,
                &(same_instant?(&1["updatedAt"], cursor.boundary) and
                    &1["number"] in cursor.seen)
              ),
            else: page.items

        read =
          for item <- items,
              GitHub.row_match?(item, input["filters"], viewer, false),
              do: {item, at}

        # The rows the host answered for, on this page or one before: a remembered copy,
        # which may be older, adds nothing to them. The page leaves out those sent before
        # at the boundary, and the next cursor, past it, no longer has them in `seen`.
        answered =
          MapSet.new(
            Enum.map(page.items, & &1["number"]) ++
              if(cursor, do: cursor.seen ++ cursor.answered, else: [])
          )

        remembered = remembered_matches(project, opts)
        missed = missed_by_search(remembered, answered, opts, page)

        # The page is `limit` rows with the ones the search missed among them; the rows
        # past it, of either kind, are the next page's.
        {rows, left} =
          (read ++ missed)
          |> Enum.sort_by(fn {item, _} -> instant_key(item["updatedAt"]) end, :desc)
          |> Enum.split(opts.limit)

        next =
          cond do
            left != [] -> next_cursor(cursor, Enum.map(rows, &elem(&1, 0)), length(rows))
            page.sorted and page.truncated -> next_cursor(cursor, page.items, length(items))
            true -> nil
          end

        answered =
          MapSet.difference(answered, MapSet.new(left, fn {item, _} -> item["number"] end))

        %{
          key: key(project),
          entries: for({item, at} <- rows, do: entry(project, item, viewer, at)),
          errors: [],
          truncated: page.truncated or left != [],
          next: next && with_answered(next, remembered, answered)
        }

      {:error, {:held, until, detail}} ->
        failed(project, held_back(project, until, detail))

      {:error, _} = error ->
        failed(project, unreadable(project, error))
    end
  end

  # GitHub's search matches whole words only. The rows of the listing without the words,
  # as last read, that hold them as typed, each with when it was read. A row cannot be
  # judged by its checks, so a search narrowed by them is left as GitHub answered it.
  defp remembered_matches(project, opts) do
    words = String.downcase(String.trim(opts.query || ""))
    key = reads_key(project, nil, {:list, %{opts | query: nil, cursor: nil}})

    with true <- words != "" and opts.filters["checks"] == nil,
         {:ok, listing, at} <- key && Reads.last_good(key, now(), @last_good) do
      for item <- listing.items,
          GitHub.row_match?(item, opts.filters, opts.viewer, false),
          holds?(item, words),
          do: {item, at}
    else
      _ -> []
    end
  end

  # Those of `remembered` the host has not `answered` for that belong on this page by
  # their update time, so a continuation repeats none.
  defp missed_by_search(remembered, answered, opts, page) do
    last = if page.truncated and page.items != [], do: oldest(page.items)

    Enum.filter(remembered, fn {item, _at} ->
      item["number"] not in answered and on_page?(item, opts.cursor, last)
    end)
  end

  # Cursor `next` naming the rows already `answered` that a page after it could offer
  # again: each whose remembered copy, last updated before the host's, belongs further
  # down, and each the MC remembers nothing of yet, which a read between two pages can
  # give such a copy (#4272). The ones the cursor's own `seen` holds are named there
  # already. A cursor past the contract's length is refused, so the ones furthest down
  # the list go unnamed first, and a row of no known time counts as the boundary's.
  defp with_answered(next, remembered, answered) do
    [boundary, _delivered, seen] = String.split(next, "|")
    seen = seen |> String.split(",", trim: true) |> MapSet.new(&String.to_integer/1)
    times = Map.new(remembered, fn {item, _at} -> {item["number"], item["updatedAt"]} end)

    answered
    |> Enum.reject(&(&1 in seen or (times[&1] && not no_newer?(times[&1], boundary))))
    |> Enum.sort_by(&instant_key(times[&1] || boundary), :desc)
    |> Enum.reduce_while({next, "|"}, fn number, {cursor, separator} ->
      longer = "#{cursor}#{separator}#{number}"

      if byte_size(longer) <= @cursor_length,
        do: {:cont, {longer, ","}},
        else: {:halt, {cursor, separator}}
    end)
    |> elem(0)
  end

  defp holds?(item, words),
    do:
      Enum.any?(
        [item["title"], item["headBranch"], "##{item["number"]}"],
        &String.contains?(String.downcase(&1), words)
      )

  defp on_page?(item, cursor, last) do
    at = item["updatedAt"]

    (last == nil or older?(last, at)) and
      (cursor == nil or
         (no_newer?(at, cursor.boundary) and item["number"] not in cursor.seen))
  end

  # A repository GitHub keeps giving up on is held back from background reads
  # (`HalC2.GitHub.Limits`): `{:error, {:held, until, detail}}`. A listing is a view's
  # read, so today a hand refresh passes the hold through `invalidate/1`; a caller that
  # lists under `HalC2.GitHub.asked/1` goes through it here.
  defp read_host_list(project, opts) do
    case Limits.repository(project.host, project.repository, github_now()) do
      {:held, until, page, detail} ->
        if HalC2.GitHub.asked?(),
          do: read_host_list(project, opts, page),
          else: {:error, {:held, until, detail}}

      {:ok, page} ->
        read_host_list(project, opts, page)
    end
  end

  defp read_host_list(project, opts, page) do
    case GitHub.list(ctx(project, nil), Map.put(opts, :page, page)) do
      {:ok, read} ->
        Limits.repository_read(project.host, project.repository, read.page, github_now())
        {:ok, read}

      {:error, {:failed, detail}} = error ->
        with {until, new?} <- gave_up(project, detail) do
          # Once per hold, not on every poll that meets it.
          if new?,
            do:
              Logger.warning(
                "#{project.repository} could not be read: #{detail}; read again at #{clock(until)}"
              )

          {:error, {:held, until, detail}}
        else
          nil -> error
        end

      {:error, _} = error ->
        error
    end
  end

  # GitHub giving up on the read, or `gh` not answering in time, holds the repository
  # back: `{until, new?}`, or nil for any other failure.
  defp gave_up(project, detail) do
    if GitHub.gave_up?(detail) or detail == "gh did not answer in time.",
      do: Limits.repository_failed(project.host, project.repository, github_now(), detail)
  end

  defp failed(project, error),
    do: %{key: key(project), entries: [], errors: [error], truncated: false, next: nil}

  # A repository held back after GitHub gave up on it, said with when it is read again.
  defp held_back(project, until, detail) do
    reason =
      "#{project.host} did not answer in time. #{project.repository} is read again at " <>
        "#{clock(until)}; refresh to read it now."

    error(project, reason, detail)
  end

  defp clock(ms), do: ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%H:%M:%S UTC")

  defp github_now,
    do: (Application.get_env(:hal_c2, :github_clock) || (&system_ms/0)).()

  # Says why, so a caller that only sees the message (a plugin, the list's banner) can
  # tell a host that is down from a pull request that is not there. `reason` is what a
  # client shows the user; `detail` keeps what the host or its CLI said, for diagnostics.
  # Every host's failure passes here, so the wording does not depend on the provider.
  defp unreadable(project, error) do
    detail = reason(error)

    # A read the rate limit gate turned away never reached GitHub; the gate's pause is
    # the news, not each poll that meets it.
    unless detail =~ "paused until it resets at",
      do: Logger.warning("#{project.repository} could not be read: #{detail}")

    error(project, phrase(detail, project), detail)
  end

  # `project` with the credential its read starts with, so a failure names that one
  # (`phrase/2`), not one changed while the host was answering.
  defp asked_as(project),
    do: Map.put(project, :credential, HalC2.GitHub.credential(project.host))

  defp error(project, reason, detail) do
    %{
      "projectId" => project.id,
      "projectTitle" => project.title,
      "repository" => project.repository,
      "reason" => reason,
      "detail" => detail,
      "message" => "#{project.repository} could not be read: #{reason}"
    }
  end

  @doc """
  Whether `detail`, a host's failure, is one trying again may get past: a 5xx, a
  timeout, an answer cut off, a connection dropped or refused, a host name that did not
  resolve. A refusal (a 4xx, GraphQL's "Could not resolve to a ...") is not, even
  when the name it quotes reads like one (a repository called `timeout`), except
  GitHub's own hiccup it sends as a 422: "An internal error occurred, please try again".
  """
  def transient?(detail) when is_binary(detail),
    do:
      detail =~ ~r/An internal error occurred, please try again/ or
        (not (detail =~ ~r/HTTP 4\d\d|Could not resolve to an? /) and
           detail =~
             ~r/HTTP 5\d\d|timed? ?out|did not answer in time|unexpected end of JSON|unexpected EOF|deadline exceeded|connection (reset|refused)|temporarily unavailable|could not resolve host|no such host/i)

  def transient?(_detail), do: false

  # A host's failure in words a user can act on; what matches nothing here is the
  # host's own text (a plugin's "not running", the CLI requirements).
  defp phrase(detail, project) do
    host = project.host || "The host"

    cond do
      # `HalC2.GitHub` already says when the pause ends.
      detail =~ ~r/until it resets at/ ->
        detail

      detail =~ ~r/HTTP 429|rate limit/i ->
        "#{host}'s rate limit was reached. Try again in a few minutes."

      transient?(detail) ->
        "#{host} did not answer in time. Try again."

      detail =~ ~r/HTTP 401|bad credentials/i ->
        "#{host} did not accept the sign-in. Sign in again and retry."

      project.kind == "github" and unseen?(detail) ->
        "#{host} refused #{project.repository}: #{unseen_by(project.credential)}"

      detail =~ ~r/HTTP 403/ ->
        "#{host} refused access to #{project.repository}. Check that this account may read it."

      detail =~ ~r/HTTP 404/ ->
        "#{project.repository} was not found on #{host}, or this account cannot see it."

      true ->
        detail
    end
  end

  # GitHub answers a private repository a credential cannot see as one that is not there.
  defp unseen?(detail),
    do: detail =~ ~r/HTTP 40[34]|Could not resolve to a Repository|cannot be searched/

  # Several credentials can be there at once, so the refused one is named, with the way out.
  defp unseen_by(:saved),
    do:
      "the GitHub token saved in Settings cannot see it. Give the token access, or change " <>
        "it in Settings › Source Control."

  defp unseen_by({:env, name}),
    do:
      "the MC's environment token (#{name}) cannot see it. Give the token access, or save " <>
        "another in Settings › Source Control, which is used instead."

  defp unseen_by(:login),
    do:
      "the GitHub CLI's login cannot see it. Switch to an account that can with " <>
        "`gh auth login`, or save a token in Settings › Source Control."

  defp reason({:error, {reason, detail}}) when is_atom(reason),
    do: @requirements[reason] || detail

  defp reason({:error, detail}) when is_binary(detail), do: detail
  defp reason(_), do: "the host did not answer."

  defp entry(project, item, viewer, at) do
    me = String.downcase(viewer)
    author = item["author"] && String.downcase(item["author"]["login"])

    item
    |> Map.take(
      ~w(number title url headBranch baseBranch state isDraft mergeability additions deletions createdAt updatedAt labels)
    )
    |> Map.merge(%{
      "provider" => project.kind,
      "host" => project.host,
      "projectId" => project.id,
      "projectTitle" => project.title,
      "repository" => project.repository,
      "author" =>
        if(project.kind == "github",
          do: GitHub.with_avatar(item["author"], project.host),
          else: item["author"]
        ),
      "observedAt" => at,
      "viewerReviewRequested" =>
        author != me and Enum.any?(item["reviewRequestLogins"], &(String.downcase(&1) == me))
    })
    |> put_present("headSha", item["headSha"])
    |> put_present("reviewDecision", item["reviewDecision"])
    |> put_present("checksState", item["checksState"])
    |> put_present("autoMergeEnabled", item["autoMergeEnabled"])
    |> put_present("stack", item["stack"])
    # Carried only until `listed/1` sorts the merged page; dropped there.
    |> put_present("cursorAt", item["cursorAt"])
  end

  # The merged page, newest first by the instant each row is ordered and
  # carried on by (`cursor_at/1`), so loading more never brings in a row
  # that belongs before one already shown; the instant itself is the
  # listing's own and is dropped before the rows go to a client.
  defp listed(entries) do
    entries
    |> Enum.sort_by(&instant_key(cursor_at(&1)), :desc)
    |> Enum.map(&Map.delete(&1, "cursorAt"))
  end

  # A continuation is `<instant>|<rows delivered>|<numbers already sent at it>`: the
  # next slice reads that instant and everything older. A search's may end in
  # `|<numbers answered for>` (`with_answered/3`).
  @cursor ~r/^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2}))\|(\d{1,9})\|(\d{1,9}(?:,\d{1,9})*)?(?:\|(\d{1,9}(?:,\d{1,9})*))?$/

  defp decode_cursors(nil), do: {:ok, nil}

  defp decode_cursors(cursors) do
    Enum.reduce_while(cursors, {:ok, %{}}, fn {key, raw}, {:ok, acc} ->
      case Regex.run(@cursor, raw) do
        [_, boundary, delivered | numbers] ->
          [seen, answered] =
            for at <- 0..1,
                do: numbers |> Enum.at(at, "") |> String.split(",", trim: true)

          cursor = %{
            boundary: boundary,
            delivered: String.to_integer(delivered),
            seen: Enum.map(seen, &String.to_integer/1),
            answered: Enum.map(answered, &String.to_integer/1)
          }

          {:cont, {:ok, Map.put(acc, key, cursor)}}

        nil ->
          {:halt, refuse("list", "The list could not be carried on from where it left off.")}
      end
    end)
  end

  # Instants are compared as instants, not as text: hosts write fractions
  # of a second at different precisions (and a cursor may carry another
  # host's spelling), where text order and time order disagree.
  defp instant(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp same_instant?(left, right) do
    case {instant(left), instant(right)} do
      {%DateTime{} = at, %DateTime{} = other} -> DateTime.compare(at, other) == :eq
      _ -> left == right
    end
  end

  defp no_newer?(text, boundary) do
    case {instant(text), instant(boundary)} do
      {%DateTime{} = at, %DateTime{} = limit} -> DateTime.compare(at, limit) != :gt
      _ -> text <= boundary
    end
  end

  defp older?(text, boundary) do
    case {instant(text), instant(boundary)} do
      {%DateTime{} = at, %DateTime{} = limit} -> DateTime.compare(at, limit) == :lt
      _ -> text < boundary
    end
  end

  # The instant a row is ordered and carried on by: its update time, except
  # where the host pages by another (Azure, by creation; see
  # `HalC2.PullRequests.Hosts`). Internal to the listing: `entry/4` does
  # not carry it to clients.
  defp cursor_at(item), do: item["cursorAt"] || item["updatedAt"]

  defp oldest(items),
    do:
      items
      |> Enum.min_by(&{instant_key(cursor_at(&1)), cursor_at(&1)})
      |> cursor_at()

  defp instant_key(text) do
    case instant(text) do
      %DateTime{} = at -> DateTime.to_unix(at, :microsecond)
      nil -> 0
    end
  end

  # Whether a cursor built from `items` would move past `previous`: an older
  # boundary, or the same one with a number at it that was not already sent.
  defp advances?(nil, items), do: items != []

  defp advances?(_previous, []), do: false

  defp advances?(previous, items) do
    boundary = oldest(items)

    older?(boundary, previous.boundary) or
      (same_instant?(boundary, previous.boundary) and
         Enum.any?(
           items,
           &(same_instant?(cursor_at(&1), boundary) and
               &1["number"] not in previous.seen)
         ))
  end

  defp next_cursor(_previous, [], _count), do: nil

  defp next_cursor(previous, fetched, count) do
    boundary = oldest(fetched)

    kept =
      if previous && same_instant?(previous.boundary, boundary), do: previous.seen, else: []

    seen =
      kept ++
        for(item <- fetched, same_instant?(cursor_at(item), boundary), do: item["number"])

    "#{boundary}|#{((previous && previous.delivered) || 0) + count}|#{Enum.join(seen, ",")}"
  end

  @doc """
  `pullRequests.listStats`: line counts for rows on the page, one aliased read per
  host. A row that cannot be answered for is left out.
  """
  def list_stats(%{"refs" => refs}) do
    all_projects = projects()
    by_id = Map.new(all_projects, &{&1.id, &1})
    gates = host_plugin_gates(all_projects)

    wanted =
      for ref <- refs,
          project = by_id[ref["projectId"]],
          project.kind in ["github", "forgejo"],
          gate_on?(gates, project.kind),
          same?(project.repository, ref["repository"]),
          uniq: true,
          do: {project, ref["number"]}

    {forgejo, wanted} = Enum.split_with(wanted, fn {project, _} -> project.kind == "forgejo" end)

    forgejo_stats =
      for {project, number} <- forgejo,
          {additions, deletions} <- [Forgejo.stats(ctx(project, number))] do
        %{
          "projectId" => project.id,
          "repository" => project.repository,
          "number" => number,
          "additions" => additions,
          "deletions" => deletions
        }
      end

    stats =
      wanted
      |> Enum.group_by(fn {project, _} -> project.host end)
      |> Enum.flat_map(fn {_host, [{first, _} | _] = group} ->
        owners = Map.new(group, fn {p, n} -> {{String.downcase(p.repository), n}, p} end)
        refs = Enum.map(group, fn {p, n} -> {p.repository, n} end)

        for {repository, number, additions, deletions} <- GitHub.stats(ctx(first, nil), refs),
            project = owners[{String.downcase(repository), number}] do
          %{
            "projectId" => project.id,
            "repository" => project.repository,
            "number" => number,
            "additions" => additions,
            "deletions" => deletions
          }
        end
      end)

    {:ok, %{"stats" => stats ++ forgejo_stats}}
  end

  # --- one pull request ----------------------------------------------------------------

  def summary(ref) do
    read(ref, "summary", fn project, ctx ->
      read = fn -> GitHub.summary(ctx) end

      with {:ok, summary, at} <-
             remembered(project, ctx.number, :summary, @detail_ttl, ref, read) do
        {:ok,
         Map.merge(summary, %{
           "provider" => "github",
           "projectId" => project.id,
           "repository" => project.repository,
           "observedAt" => at
         })}
      end
    end)
  end

  # Who is signed in is asked on GitHub alone.
  def detail(ref) do
    if ref_kind(ref) == "forgejo", do: forgejo("detail", ref), else: host_detail(ref)
  end

  defp host_detail(ref) do
    read(
      ref,
      "detail",
      fn project, ctx ->
        identity = if project.kind == "github", do: Task.async(fn -> identity(project) end)
        project = keyed(project)

        detail =
          with {:error, _} = error <- read_detail(project, ctx, ref),
               do: last_detail(error, project, ctx, ref)

        identity = identity && Task.await(identity, :infinity)

        with {:ok, detail, at} <- detail do
          {:ok,
           detail
           |> Map.merge(%{
             "provider" => project.kind,
             "capabilities" =>
               case project.kind do
                 "gitlab" -> GitLab.capabilities(detail["viewerPermissions"]["verdicts"])
                 "azure-devops" -> Azure.capabilities()
                 "bitbucket" -> Bitbucket.capabilities()
                 _ -> GitHub.capabilities()
               end,
             "projectId" => project.id,
             "projectTitle" => project.title,
             "workspaceRoot" => project.root,
             "repository" => project.repository,
             "observedAt" => at
           })
           |> put_present("viewer", login_of(identity))}
        end
      end,
      ["github", "gitlab", "azure-devops", "bitbucket"]
    )
  end

  # The host's detail read, whose answer also feeds the preview, the summary and the
  # linked threads. Once the pull request moved to another head, what was read of the
  # one before is dropped.
  defp read_detail(project, ctx, ref) do
    project = keyed(project)
    before = last_good(project, ctx.number, :detail)

    read = fn ->
      held = Held.token()
      reads = Reads.token()
      at = now()

      read =
        case project.kind do
          "gitlab" -> GitLab.detail(project, ctx.number)
          "azure-devops" -> Azure.detail(project, ctx.number)
          "bitbucket" -> Bitbucket.detail(project, ctx.number)
          _ -> GitHub.detail(ctx)
        end

      with {:ok, detail, raw} <- read do
        fields = preview_fields(detail, project)
        Held.put_detail(held_key(project, ctx.number), fields, at, held)

        case project.kind do
          "github" ->
            observed(project, ctx.number, Map.merge(detail, raw["summary"]), at, reads)

          kind ->
            if ViewedMarks.keeps?(kind), do: ViewedMarks.forget_finished(project, [detail])
        end

        HalC2.PullRequests.Sync.seen([
          %{
            "host" => project.host,
            "repository" => project.repository,
            "number" => ctx.number,
            "state" => detail["state"]
          }
        ])

        {:ok, detail}
      end
    end

    answer = remembered(project, ctx.number, :detail, @detail_ttl, ref, read)

    with {:ok, %{"headSha" => old}, _} <- before,
         {:ok, %{"headSha" => new}, _} when new != old <- answer,
         do:
           Reads.forget_kinds(project.host, project.repository, ctx.number, [
             :diff,
             :files_viewed,
             :versions,
             :breakdown
           ])

    answer
  end

  # What a view is shown when the host fails to answer: the last good detail, with the
  # time it was read. Not when the host refused it, and not to a plugin.
  defp last_detail({:error, {reason, _}} = error, project, ctx, ref)
       when reason in [:failed, :rate_limited, :timeout] do
    if ref[:fresh] || refused?(error),
      do: error,
      else: last_good(project, ctx.number, :detail) || error
  end

  defp last_detail(error, _project, _ctx, _ref), do: error

  defp last_good(project, number, what) do
    key = reads_key(project, number, what)
    key && Reads.last_good(key, now(), @last_good)
  end

  # Keeps what a wider read said of a GitHub pull request as its summary (`summary/1`).
  defp observed(project, number, read, at, token) do
    key = reads_key(project, number, :summary)
    # A detail says that auto-merge is off; a summary says nothing then.
    summary =
      for {name, value} <- Map.take(read, GitHub.summary_fields()),
          {name, value} != {"autoMergeEnabled", false},
          into: %{},
          do: {name, value}

    if key, do: Reads.put(key, at, summary, token)
  end

  @doc """
  Those of `refs` (as `summaries/1` takes them) that a read here in the last ten minutes
  found merged on GitHub, with their summaries: nothing undoes a merge, so the host need
  not be asked again.
  """
  def merged(refs) do
    for {host, refs} <- Enum.group_by(refs, &lower(&1["host"])),
        project = keyed(%{kind: "github", host: host}),
        ref <- refs,
        project = Map.put(project, :repository, ref["repository"]),
        {:ok, %{"state" => "merged"} = summary, _at} <-
          [last_good(project, ref["number"], :summary)],
        into: %{},
        do: {ref, summary}
  end

  @doc """
  `pullRequests.preview`: the hover card of a pull request, from the host's narrow
  read. One read in the last 15 seconds answers it, a preview or one cut from a full
  details read (`HalC2.PullRequests.Held`); a details read still in flight is never
  waited on. While the host's rate limit pauses reads (`HalC2.GitHub.Limits`,
  `HalC2.SourceControl.Glab`), held previews are still answered and the rest refused
  until it resets.
  """
  def preview(ref) do
    read(
      ref,
      "preview",
      fn project, ctx ->
        key = held_key(project, ctx.number)

        case Held.lookup(key, now()) do
          {:ok, preview} ->
            {:ok, preview}

          {:miss, token} ->
            read_at = now()

            case host_preview(project, ctx) do
              {:ok, preview} ->
                preview = preview_fields(preview, project)
                Held.put_preview(key, preview, read_at, token)

                if ViewedMarks.keeps?(project.kind),
                  do: ViewedMarks.forget_finished(project, [preview])

                {:ok, preview}

              {:error, {:rate_limited, detail}} ->
                refuse("preview", detail)

              error ->
                error
            end
        end
      end,
      ["github", "gitlab"]
    )
  end

  # GitHub has a narrow read for a preview; a host without one answers from its full
  # read, cut down to the same fields. Its CLI's own failures are told as they are, not
  # as `gh`'s.
  defp host_preview(%{kind: "github"}, ctx), do: GitHub.preview(ctx)

  defp host_preview(project, ctx) do
    case ChangeRequests.view(project.root, project, ctx.number) do
      {:error, {reason, detail}} when reason in [:missing, :unauthenticated] ->
        {:error, {:failed, detail}}

      other ->
        other
    end
  end

  # `PullRequestPreview`'s fields, from a preview or a full read.
  defp preview_fields(read, project) do
    read
    |> Map.take(~w(number title url author state isDraft createdAt))
    |> Map.merge(%{"projectId" => project.id, "repository" => project.repository})
  end

  defp held_key(project, number),
    do: {lower(project.host), lower(project.repository), number, project.id}

  defp lower(nil), do: ""
  defp lower(text), do: String.downcase(text)

  @doc "Milliseconds since the epoch; `:pull_requests_clock` stands in for the system clock."
  def now, do: (Application.get_env(:hal_c2, :pull_requests_clock) || (&system_ms/0)).()

  defp system_ms, do: System.system_time(:millisecond)

  def checks(ref) do
    read(
      ref,
      "checks",
      fn
        %{kind: kind} = project, ctx when kind in ["gitlab", "bitbucket"] ->
          host = if kind == "gitlab", do: GitLab, else: Bitbucket

          answer(
            remembered(project, ctx.number, :checks, @detail_ttl, ref, fn ->
              host.checks(project, ctx.number)
            end)
          )

        %{kind: "azure-devops"} = project, ctx ->
          Azure.checks(project, ctx.number)

        %{kind: "forgejo"}, ctx ->
          Forgejo.checks(ctx)

        project, ctx ->
          with {:ok, detail, _at} <- read_detail(project, ctx, ref),
               do: {:ok, %{"state" => detail["state"], "checks" => detail["checks"]}}
      end,
      ["github", "gitlab", "azure-devops", "forgejo", "bitbucket"]
    )
  end

  def activity(ref),
    do:
      read(
        ref,
        "activity",
        fn
          %{kind: "gitlab"} = project, ctx -> GitLab.activity(project, ctx.number)
          %{kind: "azure-devops"} = project, ctx -> Azure.activity(project, ctx.number)
          %{kind: "forgejo"}, ctx -> Forgejo.conversation(ctx)
          %{kind: "bitbucket"} = project, ctx -> Bitbucket.activity(project, ctx.number)
          _project, ctx -> GitHub.activity(ctx)
        end,
        ["github", "gitlab", "azure-devops", "forgejo", "bitbucket"]
      )

  @doc """
  Who stands behind a pull request and who asked for its review (`GitHub.trust/2`),
  for a plugin deciding whether to act on it. `ref` may carry the `label` whose last
  adder to read. Not a client method: only `HalC2.Plugins.Host` calls it.
  """
  def trust(ref) do
    read(
      ref,
      "trust",
      fn
        %{kind: "forgejo"}, ctx -> Forgejo.trust(ctx, ref["label"])
        _project, ctx -> GitHub.trust(ctx, ref["label"])
      end,
      ["github", "forgejo"]
    )
  end

  @doc """
  What each of `ref`'s `actors`, authors of comments as `activity/1` names them, can do
  in the repository (`GitHub.roles/2`), for a plugin deciding whose words to pass on. Not
  a client method: only `HalC2.Plugins.Host` calls it.
  """
  def roles(ref) do
    read(
      ref,
      "roles",
      fn
        %{kind: "forgejo"}, ctx -> Forgejo.roles(ctx, ref["actors"])
        _project, ctx -> GitHub.roles(ctx, ref["actors"])
      end,
      ["github", "forgejo"]
    )
  end

  @doc """
  The account holding `ref`'s `login` on its project's host now (`GitHub.account/2`),
  for a plugin binding a trusted login to that account. Not a client method: only
  `HalC2.Plugins.Host` calls it.
  """
  def login_account(ref) do
    read(
      ref,
      "account",
      fn
        %{kind: "forgejo"}, ctx -> Forgejo.account(ctx, ref["login"])
        _project, ctx -> GitHub.account(ctx, ref["login"])
      end,
      ["github", "forgejo"]
    )
  end

  def thread_comments(input),
    do:
      read(input, "threadComments", fn _project, ctx ->
        GitHub.thread_comments(ctx, input["threadId"], input["cursor"])
      end)

  def diff_file_contents(input),
    do:
      read(
        input,
        "diffFileContents",
        fn
          %{kind: "gitlab"} = project, ctx -> GitLab.file_contents(project, ctx.number, input)
          _project, ctx -> GitHub.file_contents(ctx, input)
        end,
        ["github", "gitlab"]
      )

  @doc """
  `pullRequests.changeBreakdown`: the pull request's line counts split by kind of file
  (`HalC2.PullRequests.LinesByKind`), the files themselves left out. Nil when the host
  gives no counts per file, or not all of them.
  """
  def change_breakdown(ref) do
    read(
      ref,
      "changeBreakdown",
      fn project, ctx ->
        answer(
          remembered(project, ctx.number, :breakdown, @diff_ttl, ref, fn ->
            with {:ok, files, total} <- file_lines(project, ctx),
                 do: {:ok, LinesByKind.split(files, total)}
          end)
        )
      end,
      ["github", "gitlab", "forgejo", "azure-devops"]
    )
  end

  defp file_lines(%{kind: "gitlab"} = project, ctx), do: GitLab.file_lines(project, ctx.number)
  defp file_lines(%{kind: "forgejo"}, ctx), do: Forgejo.file_lines(ctx)
  # Azure DevOps counts no lines.
  defp file_lines(%{kind: "azure-devops"}, _ctx), do: {:ok, [], nil}
  defp file_lines(_project, ctx), do: GitHub.file_lines(ctx)

  # GitHub keeps a reader's viewed marks; for a host that keeps none, this environment
  # does (`HalC2.PullRequests.ViewedMarks`).
  def files_viewed(ref),
    do:
      read(
        ref,
        "filesViewed",
        fn project, ctx ->
          project = keyed(project)

          answer(
            remembered(project, ctx.number, :files_viewed, @detail_ttl, ref, fn ->
              if ViewedMarks.keeps?(project.kind),
                do: ViewedMarks.files_viewed(project, ctx.number, versions(project, ctx.number)),
                else: GitHub.files_viewed(ctx)
            end)
          )
        end,
        ["github", "gitlab", "bitbucket"]
      )

  @doc """
  `pullRequests.setFilesViewed`: marks files viewed, or takes the marks back. With
  `expectedHeadSha` a file is marked as that commit has it: one that changed since is not
  marked, or reads as changed where this environment keeps the marks. The rest of the
  batch is done even when the answer is that some were not.
  """
  # Ticking a file says nothing about the pull request, so nobody is told to read again
  # and only the marks are forgotten.
  def set_files_viewed(input) do
    files = input["files"] || []

    naming_commit(input, "setFilesViewed", fn seen ->
      read(
        input,
        "setFilesViewed",
        fn project, ctx ->
          try do
            if ViewedMarks.keeps?(project.kind) do
              project = keyed(project)
              memory = versions(project, ctx.number)
              ViewedMarks.set_files_viewed(project, ctx.number, files, seen, memory)
            else
              GitHub.set_files_viewed(ctx, files, seen)
            end
          after
            Reads.forget_kinds(project.host, project.repository, ctx.number, [:files_viewed])
          end
        end,
        ["github", "gitlab", "bitbucket"]
      )
    end)
  end

  # Where `ViewedMarks` remembers the versions of the pull request's files.
  defp versions(project, number), do: {reads_key(project, number, :versions), now()}

  # `fun.(seen)` with the commit the client was shown, nil when it named none.
  defp naming_commit(input, operation, fun) do
    case SeenCommit.named(input["expectedHeadSha"]) do
      {:ok, seen} -> fun.(seen)
      {:error, detail} -> refuse(operation, detail)
    end
  end

  @doc "`POST /api/pull-requests/diff`: a slice of the patch (`PullRequestDiffResult`)."
  def diff(input) do
    cursor = input["cursor"]
    commit = input["commit"]

    {what, ttl} =
      if commit,
        do: {{:commit_diff, commit, cursor}, @commit_diff_ttl},
        else: {{:diff, cursor}, @diff_ttl}

    read(
      input,
      "diff",
      fn project, ctx ->
        answer(
          remembered(project, ctx.number, what, ttl, input, fn ->
            case project.kind do
              "gitlab" -> GitLab.diff(project, ctx.number, cursor, commit)
              "azure-devops" -> Azure.diff(project, ctx.number, cursor, commit)
              "bitbucket" -> Bitbucket.diff(project, ctx.number, cursor, commit)
              _ -> GitHub.diff(ctx, cursor, commit)
            end
          end)
        )
      end,
      ["github", "gitlab", "azure-devops", "bitbucket"]
    )
  end

  @doc """
  `diff/1` on the MC that holds the project, for a request that reached any MC. Several
  can hold one id (a clone, a project that came with a moved thread): this MC's own
  answers then, and another's only when this one has none, or deleted it.
  """
  def diff_on_project_mc(input) do
    holders =
      for {{mc, _id}, {"project", project}} <-
            HalC2.Shell.query(kind: "project", id: input["projectId"]),
          project["deletedAt"] == nil,
          do: mc

    owner = if node() in holders, do: node(), else: List.first(holders, node())
    :erpc.call(owner, __MODULE__, :diff, [input], 150_000)
  catch
    _, _ -> refuse("diff", "The MC holding this project is unavailable.")
  end

  @doc "The host-native stack a pull request is in, or nil; `details?` false skips its second read."
  def stack(ref, details? \\ true) do
    # Only GitHub has native stacks; on another host a pull request is in none.
    if ref_kind(ref) in [nil, "github"],
      do:
        read(
          ref,
          "stack",
          fn _project, ctx -> GitHub.stack(ctx, details?) end,
          ["github"],
          with_public_hosts(projects())
        ),
      else: {:ok, nil}
  end

  @doc """
  Summaries for pull requests on github.com, codeberg.org, Bitbucket Cloud and the GitHub,
  Forgejo, Azure DevOps and GitLab hosts this MC has a checkout on, keyed by the refs asked for (`%{"host", "repository", "number"}`, with `"projectId"`
  when known, and `"knownActivities"` for GitHub activities that quote what was said,
  `HalC2.PullRequests.GitHub.summaries/3`). On GitHub they are read in one batch per checkout, up to
  four at once: the one of the ref's project when that is on its host, else any there, so
  refs naming no project share one batch per host; on Forgejo through the ref's own checkout when it is on that server, else any
  checkout there (`HalC2.PullRequests.Forgejo`); on github.com and codeberg.org with no
  checkout there as the CLI is signed in to them; on Bitbucket Cloud over its API, with
  no checkout (`HalC2.PullRequests.Bitbucket`); on Azure DevOps through a checkout of
  the ref's repository (`HalC2.PullRequests.Azure`); on GitLab with `glab` through a
  checkout on its host (`HalC2.PullRequests.GitLab.summary/2`). A ref the host left unanswered is
  absent; one no checkout here can answer for, or whose read failed (the host
  unreachable, a rate limit), is `{:error, reason}`, so a caller can tell the host
  saying nothing from not being heard. Bitbucket, Azure DevOps and GitLab answer every
  ref: a pull request they do not have is `{:error, :not_found}` there.

  Option `checks: false`, for a caller that only acts on a pull request's state, leaves
  out the reads only the checks need where they are ones of their own: Azure's policies.
  """
  def summaries(refs, opts \\ []) do
    # A host whose plugin is off answers no summaries, so thread wakes and
    # linked-PR sync go quiet for it until the plugin is on again; the links
    # and subscriptions themselves are kept.
    all_projects = with_public_hosts(projects())
    gates = host_plugin_gates(all_projects)
    all = Enum.filter(all_projects, &gate_on?(gates, &1.kind))
    forgejo = Enum.filter(all, &(&1.kind == "forgejo"))
    azure = Enum.filter(all, &(&1.kind == "azure-devops"))
    gitlab = Enum.filter(all, &(&1.kind == "gitlab"))
    {on_bitbucket, refs} = Enum.split_with(refs, &bitbucket_ref?/1)
    {on_azure, refs} = Enum.split_with(refs, &(host_kind(&1["host"]) == "azure-devops"))
    {on_gitlab, refs} = Enum.split_with(refs, &gitlab_ref?(&1, gitlab))
    {on_forgejo, rest} = Enum.split_with(refs, &(forgejo_route(&1, forgejo) != nil))

    Enum.reduce(
      [
        forgejo_summaries(on_forgejo, forgejo),
        bitbucket_summaries(on_bitbucket),
        azure_summaries(on_azure, azure, opts),
        gitlab_summaries(on_gitlab, gitlab)
      ],
      github_summaries(rest, Enum.filter(all, &(&1.kind == "github"))),
      &Map.merge/2
    )
  end

  # Bitbucket Cloud is read over its REST API, so no checkout is needed.
  defp bitbucket_ref?(ref) do
    host = bare_host(ref)
    host == "bitbucket.org" or String.ends_with?(host, ".bitbucket.org")
  end

  defp bitbucket_summaries(refs) do
    found =
      refs
      |> Enum.map(&{String.downcase(&1["repository"]), &1["number"]})
      |> Enum.uniq()
      |> HalC2.PullRequests.Bitbucket.summaries()

    Map.new(refs, fn ref ->
      {ref, found[{String.downcase(ref["repository"]), ref["number"]}]}
    end)
  end

  # An Azure DevOps pull request is read through a checkout of its own repository: the
  # same organization, project and repository however its remote spells them. Four are read
  # at once, as GitHub's are.
  defp azure_summaries(refs, projects, opts) do
    refs
    |> Task.async_stream(&{&1, azure_summary(&1, projects, opts)},
      max_concurrency: 4,
      timeout: :infinity
    )
    |> Map.new(fn {:ok, read} -> read end)
  end

  # A crash is this pull request's failed read: the stream's tasks are linked to the
  # caller, so it would otherwise take the sweep with it.
  defp azure_summary(ref, projects, opts) do
    alias HalC2.Projection.PullRequests, as: Links
    place = &Links.normalize(%{"host" => &1, "repository" => &2})
    wanted = place.(ref["host"], ref["repository"])
    own = Enum.filter(projects, &(place.(&1.host, &1.repository) == wanted))
    project = Enum.find(own, &(&1.id == ref["projectId"])) || List.first(own)
    number = ref["number"]

    cond do
      project == nil -> {:error, :no_checkout}
      not (is_integer(number) and number > 0) -> {:error, :unreadable}
      true -> Azure.summary(project, number, opts)
    end
  catch
    kind, reason ->
      Logger.warning(
        "reading an Azure pull request failed: #{Exception.format_banner(kind, reason)}"
      )

      {:error, :failed}
  end

  # A GitLab merge request is read with `glab` through a checkout on its host: its own
  # project, else one of the same repository, else any there (`glab api` names the
  # project in its path, and GITLAB_HOST the host). A self-managed GitLab is known by a
  # checkout on it.
  defp gitlab_ref?(ref, projects),
    do: host_kind(ref["host"]) == "gitlab" or Enum.any?(projects, &(&1.host == bare_host(ref)))

  defp gitlab_summaries(refs, projects) do
    Map.new(refs, fn ref ->
      host = bare_host(ref)
      repository = ref["repository"] || ""
      on_host = Enum.filter(projects, &(&1.host == host))

      project =
        Enum.find(on_host, &(&1.id == ref["projectId"])) ||
          Enum.find(on_host, &same?(&1.repository, repository)) || List.first(on_host)

      number = ref["number"]

      cond do
        project == nil ->
          {ref, {:error, :no_checkout}}

        not (is_integer(number) and number > 0) ->
          {ref, {:error, :unreadable}}

        # The checkout's own spelling of the repository, else the link's.
        true ->
          project =
            if same?(project.repository, repository),
              do: project,
              else: %{project | repository: repository}

          {ref, watched_gitlab(project, number)}
      end
    end)
  end

  @watched_for 600_000

  # `GitLab.summary/2`, which costs several reads, or its last answer while one query
  # (`GitLab.fingerprint/2`) says nothing it reads has changed, for ten minutes at most
  # (upstream #34638). A server that does not answer the query is not asked it again
  # for as long.
  defp watched_gitlab(project, number) do
    key = reads_key(project, number, :watched)
    at = now()
    kept = key && Reads.last_good(key, at, @watched_for)

    if key == nil or match?({:ok, {nil, _}, _}, kept) do
      GitLab.summary(project, number)
    else
      token = Reads.token()
      print = GitLab.fingerprint(project, number)

      case kept do
        {:ok, {^print, summary}, _at} ->
          summary

        _ ->
          summary = GitLab.summary(project, number)
          if is_map(summary), do: Reads.put(key, at, {print, summary}, token)
          summary
      end
    end
  end

  defp bare_host(ref), do: RepositoryKey.host_name(ref["host"] || "")

  defp forgejo_summaries(refs, projects) do
    refs
    |> Enum.group_by(&forgejo_route(&1, projects))
    |> Enum.flat_map(fn {project, refs} ->
      found =
        HalC2.PullRequests.Forgejo.summaries(
          project.root,
          Map.get(project, :remote_url),
          Enum.map(refs, &{&1["repository"], &1["number"]})
        )

      for ref <- refs,
          summary = found[{String.downcase(ref["repository"]), ref["number"]}],
          do: {ref, summary}
    end)
    |> Map.new()
  end

  # The Forgejo checkout a ref is read through: its own project when that is on the
  # ref's server, else one of the same repository there, else any there. A link's host
  # keeps the server's port; a project's does not. A public host's stand-in is that one
  # server, not another on a port of the same name.
  defp forgejo_route(ref, projects) do
    host = bare_host(ref)

    on_host =
      Enum.filter(
        projects,
        &(&1.host == host and (&1.id != :public or on_host?(&1, ref["host"])))
      )

    repository = ref["repository"] || ""

    Enum.find(on_host, &(&1.id == ref["projectId"])) ||
      Enum.find(on_host, &same?(&1.repository, repository)) || List.first(on_host)
  end

  defp github_summaries(refs, projects) do
    checkouts =
      for host <- refs |> Enum.map(&(&1["host"] || "")) |> Enum.uniq(), into: %{} do
        {host, for(p <- projects, on_host?(p, host), do: on_server(p, host))}
      end

    refs
    |> Enum.group_by(fn ref ->
      on_host = checkouts[ref["host"] || ""]
      Enum.find(on_host, &(&1.id == ref["projectId"])) || List.first(on_host)
    end)
    |> Task.async_stream(fn {project, refs} -> github_batch(project, refs) end,
      max_concurrency: 4,
      timeout: :infinity
    )
    |> Enum.reduce(%{}, fn {:ok, read}, all -> Map.merge(all, read) end)
  end

  defp github_batch(nil, refs), do: Map.new(refs, &{&1, {:error, :no_checkout}})

  # A crash is this checkout's failed read (`azure_summary/3`).
  defp github_batch(project, refs) do
    # A ref's `"knownActivities"` (`HalC2.PullRequests.Sync`) asks for quotes.
    known =
      for %{"knownActivities" => seen} = ref <- refs, is_list(seen), reduce: %{} do
        known -> Map.update(known, {ref["repository"], ref["number"]}, seen, &(&1 ++ seen))
      end

    token = Reads.token()
    at = now()

    found =
      GitHub.summaries(
        ctx(project, nil),
        Enum.map(refs, &{&1["repository"], &1["number"]}),
        known
      )

    keyed = keyed(project)

    for {{repository, number}, summary} <- found do
      case summary do
        %{} ->
          observed(%{keyed | repository: repository}, number, summary, at, token)

        # Access that was taken away.
        {:error, {:forbidden, _}} ->
          Reads.forget(project.host, repository, number)

        _ ->
          :ok
      end
    end

    for ref <- refs,
        summary = found[{String.downcase(ref["repository"]), ref["number"]}],
        into: %{},
        do: {ref, summary}
  catch
    kind, reason ->
      Logger.warning(
        "reading GitHub pull requests failed: #{Exception.format_banner(kind, reason)}"
      )

      Map.new(refs, &{&1, {:error, :failed}})
  end

  # --- changes ----------------------------------------------------------------------

  # A writer is refused enabling auto-merge only where GitHub would not wait.
  defp refusal("enable-auto-merge", viewer) do
    if "merge" in viewer["actions"],
      do: @auto_merge_refusal,
      else: refusal_default("enable-auto-merge", viewer)
  end

  # The toggle offered follows the current state, so a request that already holds
  # (the page was stale) is answered as such, not as a lack of rights.
  defp refusal("allow-maintainer-edits", %{"actions" => actions}) do
    if "stop-maintainer-edits" in actions,
      do: "Maintainers can already edit this branch.",
      else: @action_refusals["allow-maintainer-edits"]
  end

  defp refusal("stop-maintainer-edits", %{"actions" => actions}) do
    if "allow-maintainer-edits" in actions,
      do: "Maintainers already can't edit this branch.",
      else: @action_refusals["stop-maintainer-edits"]
  end

  defp refusal(action, viewer), do: refusal_default(action, viewer)
  defp refusal_default(action, viewer), do: with_notice(@action_refusals[action], viewer)

  # A refusal for want of an access the host never reported says that too.
  defp with_notice(refusal, viewer),
    do: Enum.join([refusal | List.wrap(viewer["notice"])], " ")

  @doc """
  `pullRequests.runAction`: refused when the host cannot do it or this account may not,
  asked of the host fresh. Stack actions are served on GitHub alone. A merge or auto-merge
  with `expectedHeadSha` is of that commit or not made at all.
  """
  def run_action(input) do
    kind = ref_kind(input)
    has = get_in(@host_capabilities, [Access.key(kind, %{}), :actions])

    cond do
      has != nil and input["action"] not in has ->
        refuse("runAction", "This host cannot #{input["action"]} a change request.")

      # A stack goes by the heads of its layers (`expectedStackHeads`).
      input["action"] in ["merge", "enable-auto-merge"] and input["stackNumber"] == nil ->
        naming_commit(input, "runAction", &run_action_on(kind, input, &1))

      true ->
        run_action_on(kind, input, nil)
    end
    # Linked threads show what the action did without waiting for the next sweep, from the
    # host's reply when it said so.
    |> case do
      {:ok, {:replied, reply, asked_at}} ->
        HalC2.PullRequests.Sync.follow(input, reply, asked_at)
        {:ok, nil}

      {:ok, _} = done ->
        HalC2.PullRequests.Sync.request(input)
        done

      refused ->
        refused
    end
  end

  # `seen` is the commit a merge is of, nil for any.
  defp run_action_on("forgejo", input, seen), do: run_forgejo_action(input, seen)
  defp run_action_on(_kind, input, seen), do: run_host_action(input, seen)

  # A merge uses a method the repository allows, read fresh with the account's standing:
  # one whose settings cannot be read is not made.
  defp run_forgejo_action(input, seen) do
    change(
      input,
      "runAction",
      fn _project, ctx ->
        action = input["action"]
        method = input["mergeMethod"]
        update = input["updateMethod"]
        capabilities = Forgejo.capabilities()

        cond do
          input["stackNumber"] != nil ->
            refuse("runAction", "This host has no stacks to act on.")

          action not in capabilities["actions"] ->
            refuse("runAction", "This host cannot #{action} a change request.")

          method && method not in capabilities["mergeMethods"] ->
            refuse("runAction", "This host cannot merge with the #{method} strategy.")

          update && update not in capabilities["updateMethods"] ->
            refuse("runAction", "This host cannot update a branch by #{update}.")

          true ->
            refusal = @forgejo_refusals[action] || @action_refusals[action]

            forgejo_permitted(ctx, "runAction", &(action in &1["actions"]), refusal, fn
              viewer, repo ->
                cond do
                  action == "merge" and
                      Forgejo.merge_capabilities(repo)[method || "merge"] != true ->
                    refuse(
                      "runAction",
                      "This repository does not allow merging with the #{method || "merge"} method."
                    )

                  action == "update-branch" and update != nil and
                      update not in viewer["updateMethods"] ->
                    refuse(
                      "runAction",
                      "This repository does not allow updating a branch by #{update}."
                    )

                  true ->
                    Forgejo.action(ctx, repo, action, method, update, seen)
                end
            end)
        end
      end,
      ["forgejo"]
    )
  end

  defp run_host_action(input, seen) do
    change(
      input,
      "runAction",
      fn
        %{kind: "azure-devops"} = project, ctx -> azure_action(project, ctx, input, seen)
        %{kind: "gitlab"} = project, ctx -> gitlab_action(project, ctx, input, seen)
        %{kind: "bitbucket"} = project, ctx -> bitbucket_action(project, ctx, input, seen)
        _project, ctx -> github_action(ctx, input, seen)
      end,
      ["github", "azure-devops", "gitlab", "bitbucket"]
    )
  end

  # Azure says nothing of what the user may do, so an action it has is asked of it.
  defp azure_action(project, ctx, input, seen) do
    action = input["action"]

    unless_lacking(input, Azure.capabilities(), fn ->
      Azure.action(project, ctx.number, action, input["mergeMethod"], seen)
    end)
  end

  # GitLab says no to who may not.
  defp gitlab_action(project, ctx, input, seen) do
    unless_lacking(input, GitLab.capabilities(), fn ->
      GitLab.action(project, ctx.number, input["action"], input["mergeMethod"], seen)
    end)
  end

  # So does Bitbucket.
  defp bitbucket_action(project, ctx, input, seen) do
    unless_lacking(input, Bitbucket.capabilities(), fn ->
      Bitbucket.action(project, ctx.number, input["action"], input["mergeMethod"], seen)
    end)
  end

  # `fun` for an action the host has with the method it is asked by, on one pull request.
  defp unless_lacking(input, capabilities, fun) do
    action = input["action"]

    cond do
      input["stackNumber"] != nil ->
        refuse(
          "runAction",
          "This stack action is not supported or has no expected head revision."
        )

      not can?(capabilities, action) ->
        refuse("runAction", "This host cannot #{action} a change request.")

      input["mergeMethod"] && input["mergeMethod"] not in capabilities["mergeMethods"] ->
        refuse("runAction", "This host cannot merge with the #{input["mergeMethod"]} strategy.")

      input["updateMethod"] && input["updateMethod"] not in (capabilities["updateMethods"] || []) ->
        refuse("runAction", "This host cannot update a branch by #{input["updateMethod"]}.")

      true ->
        fun.()
    end
  end

  # Deleting the branch has a field of its own: a client from before it reads no detail
  # that names it among the actions.
  defp can?(capabilities, "delete-branch"), do: capabilities["deleteBranch"] == true
  defp can?(capabilities, action), do: action in capabilities["actions"]

  defp github_action(ctx, input, seen) do
    action = input["action"]
    capabilities = GitHub.capabilities()

    cond do
      input["stackNumber"] != nil and
          (capabilities["stackActions"] != true or action not in ["merge", "update-branch"] or
             input["expectedStackHeads"] == nil or
             (action == "update-branch" and input["updateMethod"] != "rebase")) ->
        refuse(
          "runAction",
          "This stack action is not supported or has no expected head revision."
        )

      not can?(capabilities, action) ->
        refuse("runAction", "This host cannot #{action} a change request.")

      input["mergeMethod"] && input["mergeMethod"] not in capabilities["mergeMethods"] ->
        refuse("runAction", "This host cannot merge with the #{input["mergeMethod"]} strategy.")

      input["updateMethod"] && input["updateMethod"] not in capabilities["updateMethods"] ->
        refuse("runAction", "This host cannot update a branch by #{input["updateMethod"]}.")

      # It says itself why a branch is kept.
      action == "delete-branch" ->
        GitHub.delete_branch(ctx)

      true ->
        # Rebasing a stack needs write access to its branches, not GitHub's
        # update-branch button on this one.
        stack_rebase = input["stackNumber"] != nil and action == "update-branch"

        with {:ok, viewer} <-
               GitHub.viewer_permissions(
                 ctx,
                 action == "update-branch"
               ) do
          cond do
            if(stack_rebase,
              do: viewer["stackRebase"] != true,
              else: action not in viewer["actions"]
            ) ->
              refuse("runAction", refusal(action, viewer))

            (not stack_rebase and input["updateMethod"]) &&
                input["updateMethod"] not in (viewer["updateMethods"] || []) ->
              refuse("runAction", @action_refusals["update-branch"])

            input["stackNumber"] != nil ->
              HalC2.PullRequests.GitHubStack.run(ctx, input)

            action == "approve-workflows" ->
              GitHub.approve_workflows(ctx, input["expectedHeadSha"])

            # The read just made says so without asking GitHub to merge.
            seen != nil and viewer["headSha"] != nil and
                not SeenCommit.head?(seen, viewer["headSha"]) ->
              SeenCommit.refuse(action)

            true ->
              {merge, update} = {input["mergeMethod"], input["updateMethod"]}
              GitHub.act(ctx, action, merge, update, seen, viewer[:pull])
          end
        end
    end
  end

  # Rewriting is left to the host to allow: whoever wrote something may rewrite it,
  # and no host reports that as a permission.
  def update(input) do
    host_refusal(input, "update", :edit_change_request) ||
      change(input, "update", fn _project, ctx ->
        case Map.take(input, ["title", "body"]) do
          fields when fields == %{} -> refuse("update", "Nothing was changed.")
          fields -> GitHub.update(ctx, fields)
        end
      end)
  end

  def comment(input) do
    unless_blank(input["body"], "comment", "A comment cannot be empty.", fn ->
      host_refusal(input, "comment", :comment) ||
        change(
          input,
          "comment",
          fn
            %{kind: "forgejo"}, ctx ->
              forgejo_permitted(ctx, "comment", & &1["comment"], @forgejo_refusals["comment"], fn
                _, _ -> Forgejo.comment(ctx, input["body"])
              end)

            %{kind: "bitbucket"} = project, ctx ->
              Bitbucket.comment(project, ctx.number, input["body"])

            _project, ctx ->
              GitHub.comment(ctx, input["body"])
          end,
          ["github", "forgejo", "bitbucket"]
        )
    end)
  end

  def update_comment(input) do
    unless_blank(input["body"], "updateComment", "A comment cannot be empty.", fn ->
      host_refusal(input, "updateComment", :edit_comment) ||
        change(input, "updateComment", fn _project, ctx ->
          GitHub.update_comment(ctx, input["commentId"], input["kind"], input["body"])
        end)
    end)
  end

  def submit_review(input) do
    review_refusal(input) ||
      case ref_kind(input) do
        "forgejo" -> submit_forgejo_review(input)
        "gitlab" -> submit_gitlab_review(input)
        "bitbucket" -> submit_bitbucket_review(input)
        _ -> submit_review_on_host(input)
      end
  end

  # GitLab decides who may approve: it depends on the project's rules.
  defp submit_gitlab_review(input) do
    change(
      input,
      "submitReview",
      fn project, ctx ->
        if empty_review?(input),
          do: refuse("submitReview", @empty_review),
          else: GitLabReview.submit(project, ctx.number, input)
      end,
      ["gitlab"]
    )
  end

  # Its own pull request is the only one an account may not approve, which Bitbucket says.
  # A remark on a line is not sent there yet.
  defp submit_bitbucket_review(input) do
    naming = fn seen ->
      change(
        input,
        "submitReview",
        fn project, ctx ->
          cond do
            input["comments"] not in [nil, []] -> unavailable("provider-unsupported", "bitbucket")
            empty_review?(input) -> refuse("submitReview", @empty_review)
            true -> Bitbucket.review(project, ctx.number, input, seen)
          end
        end,
        ["bitbucket"]
      )
    end

    case SeenCommit.named(input["commitId"]) do
      {:ok, seen} -> naming.(seen)
      {:error, detail} -> refuse("submitReview", detail)
    end
  end

  defp empty_review?(input) do
    input["verdict"] != "approve" and String.trim(input["body"] || "") == "" and
      input["comments"] in [nil, []]
  end

  defp submit_forgejo_review(input) do
    verdict = input["verdict"]

    change(
      input,
      "submitReview",
      fn _project, ctx ->
        forgejo_permitted(
          ctx,
          "submitReview",
          &(verdict in &1["verdicts"]),
          "You cannot #{@verdict_labels[verdict]} your own change request.",
          fn _, _ -> forgejo_review(ctx, input) end
        )
      end,
      ["forgejo"]
    )
  end

  defp submit_review_on_host(input) do
    change(input, "submitReview", fn _project, ctx ->
      verdict = input["verdict"]
      comments = input["comments"] || []

      if empty_review?(input) do
        refuse("submitReview", @empty_review)
      else
        # Only an author is held to comments (`GitHub.permissions/1`).
        with {:ok, viewer} <- GitHub.viewer_permissions(ctx) do
          if verdict in viewer["verdicts"],
            do:
              GitHub.submit_review(ctx, verdict, input["body"] || "", comments, input["commitId"]),
            else:
              refuse(
                "submitReview",
                "You cannot #{@verdict_labels[verdict]} your own change request."
              )
        end
      end
    end)
  end

  def reply_to_thread(input) do
    unless_blank(input["body"], "replyToThread", "A reply cannot be empty.", fn ->
      host_refusal(input, "replyToThread", :reply) ||
        change(
          input,
          "replyToThread",
          fn
            %{kind: "gitlab"} = project, ctx ->
              GitLab.reply(project, ctx.number, input["threadId"], input["body"])

            _project, ctx ->
              GitHub.reply(ctx, input["threadId"], input["body"])
          end,
          ["github", "gitlab"]
        )
    end)
  end

  def set_thread_resolution(input) do
    host_refusal(input, "setThreadResolution", :resolve) ||
      set_thread_resolution_on_host(input)
  end

  # GitLab is asked and its refusal shown, as it lets a thread's author resolve it too.
  defp set_thread_resolution_on_host(input) do
    change(
      input,
      "setThreadResolution",
      fn
        %{kind: "gitlab"} = project, ctx ->
          GitLab.resolve(project, ctx.number, input["threadId"], input["resolved"])

        _project, ctx ->
          with {:ok, viewer} <- GitHub.viewer_permissions(ctx) do
            if viewer["resolve"],
              do: GitHub.resolve(ctx, input["threadId"], input["resolved"]),
              else:
                refuse(
                  "setThreadResolution",
                  "You need write access on this repository, or to have opened this change request, to resolve a review conversation."
                )
          end
      end,
      ["github", "gitlab"]
    )
  end

  # Anyone who can read a pull request may react to it.
  def set_reaction(input) do
    host_refusal(input, "setReaction", :reactions) ||
      change(
        input,
        "setReaction",
        fn
          %{kind: "gitlab"} = project, ctx ->
            GitLab.react(
              project,
              ctx.number,
              input["subjectId"],
              input["content"],
              input["reacted"]
            )

          project, ctx ->
            host = if project.kind == "forgejo", do: Forgejo, else: GitHub
            host.react(ctx, input["subjectId"], input["content"], input["reacted"])
        end,
        ["github", "forgejo", "gitlab"]
      )
  end

  @doc """
  Who a review may be asked of, only for someone who may ask. A `query` searches the
  host for people past the first page.
  """
  def reviewer_candidates(ref) do
    host_refusal(ref, "reviewerCandidates", :reviewer_candidates) ||
      read(
        ref,
        "reviewerCandidates",
        fn
          %{kind: "forgejo"}, ctx ->
            forgejo_may(ctx, "reviewerCandidates", "requestReviewers", fn ->
              Forgejo.reviewer_candidates(ctx, ref["query"])
            end)

          _project, ctx ->
            permitted(ctx, "reviewerCandidates", "requestReviewers", @reviewer_refusal, fn ->
              GitHub.reviewer_candidates(ctx, ref["query"])
            end)
        end,
        ["github", "forgejo"]
      )
  end

  # Azure says nothing of who may ask, so it is asked and its refusal shown.
  def request_reviewers(input) do
    change(
      input,
      "requestReviewers",
      fn
        %{kind: "forgejo"}, ctx ->
          forgejo_may(ctx, "requestReviewers", "requestReviewers", fn ->
            Forgejo.request_reviewers(ctx, input["reviewers"], input["requested"])
          end)

        %{kind: "azure-devops"} = project, ctx ->
          Azure.request_reviewers(project, ctx.number, input["reviewers"], input["requested"])

        _project, ctx ->
          permitted(ctx, "requestReviewers", "requestReviewers", @reviewer_refusal, fn ->
            GitHub.request_reviewers(ctx, input["reviewers"], input["requested"])
          end)
      end,
      ["github", "forgejo", "azure-devops"]
    )
  end

  @doc """
  `pullRequests.referenceCandidates`: what a `#` in a comment may name
  (`GitHub.reference_candidates/2`). A host with no reference search here suggests
  nothing rather than refusing, so what the user typed is left as it is.
  """
  def reference_candidates(ref) do
    read(
      ref,
      "referenceCandidates",
      fn
        %{kind: "github"}, ctx -> GitHub.reference_candidates(ctx, ref["query"])
        _project, _ctx -> {:ok, %{"candidates" => []}}
      end,
      @kinds
    )
  end

  def label_candidates(ref) do
    host_refusal(ref, "labelCandidates", :labels) || read_label_candidates(ref)
  end

  defp read_label_candidates(ref) do
    read(
      ref,
      "labelCandidates",
      fn
        %{kind: "forgejo"}, ctx ->
          forgejo_may(ctx, "labelCandidates", "labels", fn -> Forgejo.label_candidates(ctx) end)

        _project, ctx ->
          permitted(ctx, "labelCandidates", "labels", @label_refusal, fn ->
            GitHub.label_candidates(ctx)
          end)
      end,
      ["github", "forgejo"]
    )
  end

  def set_labels(input) do
    host_refusal(input, "setLabels", :labels) || change_labels(input)
  end

  defp change_labels(input) do
    applied = input["applied"] == true

    change(
      input,
      "setLabels",
      fn
        %{kind: "forgejo"}, ctx ->
          forgejo_may(ctx, "setLabels", "labels", fn ->
            Forgejo.set_labels(ctx, input["labels"], applied)
          end)

        _project, ctx ->
          permitted(ctx, "setLabels", "labels", @label_refusal, fn ->
            GitHub.set_labels(ctx, input["labels"], applied)
          end)
      end,
      ["github", "forgejo"]
    )
  end

  @doc """
  `pullRequests.invalidate`: forgets what is kept of the reference, or with no
  reference of every one and who is signed in. Readers are told to read again, except
  for a refresh of review marks alone, which forgets those alone.
  """
  def invalidate(%{"filesViewedOnly" => true, "reference" => %{} = reference}) do
    with {:ok, project} <- project_for(unpinned(reference), @kinds, projects()),
         do:
           Reads.forget_kinds(project.host, project.repository, reference["number"], [
             :files_viewed
           ])

    {:ok, nil}
  end

  def invalidate(%{"filesViewedOnly" => true}) do
    Reads.forget_kinds([:files_viewed])
    {:ok, nil}
  end

  def invalidate(input) do
    if input["reference"] == nil, do: Identities.forget()
    if input["reference"] == nil, do: :persistent_term.erase(@ssh_hosts)
    if input["reference"] == nil, do: :persistent_term.erase(@github_hosts)
    forget(input["reference"])
    # A reader asking for fresh host state wants the thread links it feeds to follow.
    if input["reference"], do: HalC2.PullRequests.Sync.request(input["reference"])
    Refreshes.bump()
    {:ok, nil}
  end

  @doc """
  `pullRequests.reportState`: a client read a pull request through another environment and
  says which state it was in, as this MC's links may not show it. Only a hint: this MC asks
  the host itself before anything changes (`HalC2.PullRequests.Sync.told/1`).
  """
  def report_state(%{"host" => host, "repository" => repository, "number" => number} = said)
      when is_binary(host) and host != "" and is_binary(repository) and repository != "" and
             is_integer(number) and number > 0 do
    if said["state"] in ~w(open closed merged) do
      HalC2.PullRequests.Sync.told(Map.take(said, ~w(host repository number state)))
      {:ok, nil}
    else
      report_state(nil)
    end
  end

  def report_state(_said),
    do: {:error, "A pull request's host, repository, number and state are needed."}

  # A hand refresh also lets a repository GitHub kept giving up on be read at once.
  # Which account reads a reference does not matter to forgetting it, nor is worth a
  # question to the host.
  defp unpinned(reference), do: Map.delete(reference, "expectedAccountId")

  defp forget(nil) do
    Limits.release()
    Held.forget_all()
    Reads.expire_all()
    Branches.forget()
  end

  defp forget(reference) do
    with {:ok, project} <- project_for(unpinned(reference), @kinds, projects()) do
      Limits.release(project.host, project.repository)
      Held.forget(project.host, project.repository, reference["number"])
      Reads.expire(project.host, project.repository, reference["number"])
      Branches.forget_pull_request(project.repository, reference["number"])
    end
  end

  @doc """
  A turn that ran in `cwd`, or a git action there, may have pushed to its repository or
  changed its pull requests: what is held of that repository's pull requests is dropped,
  and only that.
  """
  def turn_finished(cwd) do
    with true <- Held.holding?() or Reads.holding?(),
         %{host: host, repository: repository} <- remote(cwd) do
      Held.forget(host, repository)
      Reads.expire(host, repository)
    end

    :ok
  end

  # --- routing ----------------------------------------------------------------------

  @doc "`pullRequests.routing`: the account and checkout a reference is served through."
  def routing(ref) do
    read(ref, "routeIdentity", fn project, _ctx ->
      with {:ok, %{"id" => id, "login" => login}} <- identity(project) do
        {:ok,
         %{
           "accountId" => id,
           "viewer" => login,
           "host" => project.host,
           "provider" => "github",
           "projectTitle" => project.title,
           "workspaceRoot" => project.root
         }}
      end
    end)
  end

  @doc "`pullRequests.routingIdentity`: who `gh` is signed in as on a host this MC has."
  def routing_identity(%{"host" => host}) do
    host = host |> String.trim() |> String.downcase()

    case Enum.find(projects(), &(&1.kind == "github" and on_host?(&1, host))) do
      nil ->
        unavailable("provider-unsupported", nil)

      project ->
        case project |> on_server(host) |> identity() do
          {:ok, %{"id" => id, "login" => login}} ->
            {:ok, %{"accountId" => id, "viewer" => login, "host" => host, "provider" => "github"}}

          {:error, failure} ->
            provider_error("routeIdentity", failure)
        end
    end
  end

  @doc """
  The host-level key (`%{"host", "repository", "number"}`) a checkout-scoped
  reference (`%{"projectId", "repository", "number"}`, with `"host"` when it
  names one) belongs to, or nil when it cannot be identified. The host is the
  reference's own when it names one, else its project's checkout's. A host
  whose tools select a repository by its bare name (Azure DevOps) can only
  key such a reference through the project's own repository, under its
  canonical `org/project/_git/name` on `dev.azure.com`, however the checkout
  was cloned.
  """
  def sync_key(ref) do
    identity = if ref["projectId"], do: identity_for(ref["projectId"])
    sync_key(ref, identity)
  end

  # The one project's checkout identity (`remote/1` on its root only), so a
  # reference is resolved without asking git about every project on the MC.
  defp identity_for(id) do
    case HalC2.Shell.row(node(), id) do
      {"project", %{"workspaceRoot" => root} = project} when is_binary(root) ->
        if project["deletedAt"] == nil, do: remote(root)

      _ ->
        nil
    end
  end

  @doc "As `sync_key/1`, with the project's checkout (`%{host, repository, kind}`) given."
  def sync_key(ref, identity) do
    alias HalC2.Projection.PullRequests, as: Links

    repository = String.trim(ref["repository"] || "")
    number = ref["number"]

    azure? = identity && azure_repository?(identity)

    canonical =
      if identity do
        Links.normalize(%{
          "host" => identity.host,
          "authority" => if(azure?, do: server_authority(identity)),
          "repository" => identity.repository,
          "number" => number
        })
      end

    cond do
      azure? && !String.contains?(repository, "/") ->
        selector = canonical["repository"] |> String.split("/") |> List.last()

        host =
          ref["host"] && ref["host"] |> String.trim() |> String.downcase() |> azure_host()

        if RepositoryKey.path(repository) == selector && host in [nil, canonical["host"]],
          do: canonical

      true ->
        host =
          (ref["host"] && ref["host"] |> String.trim() |> String.downcase()) ||
            (canonical && canonical["host"])

        if host do
          Links.normalize(%{"host" => host, "repository" => repository, "number" => number})
        end
    end
  end

  # Azure DevOps, or an Azure DevOps Server on its own host, known by its `_git` path.
  defp azure_repository?(identity),
    do:
      identity.kind == "azure-devops" or
        Regex.match?(~r{(?:\A|/)_git/[^/]+\z}, identity.repository)

  # A server's port, kept in its links' host: `host:port` when the remote names one.
  defp server_authority(%{remote_url: url}) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, port: port}}
      when scheme in ["http", "https"] and is_binary(host) ->
        if port != URI.default_port(scheme), do: "#{String.downcase(host)}:#{port}"

      _ ->
        nil
    end
  end

  defp server_authority(_identity), do: nil

  # Every Azure DevOps host spelling names the one canonical host.
  defp azure_host(host) do
    if host in ["ssh.dev.azure.com", "vs-ssh.visualstudio.com"] or
         String.ends_with?(host, [".dev.azure.com", ".visualstudio.com"]),
       do: "dev.azure.com",
       else: host
  end

  @doc "`pullRequests.linkedThreads`: this MC's threads linked to the pull request."
  def linked_threads(ref) do
    {host, repository} =
      case sync_key(ref) do
        %{"host" => host, "repository" => repository} ->
          {host, repository}

        nil ->
          {nil, String.downcase(String.trim(ref["repository"] || ""))}
      end

    threads =
      for {{_mc, _}, {"thread", row}} <-
            HalC2.Shell.query(mc: :local, kind: "thread", present: "pullRequests"),
          host != nil and row["deletedAt"] == nil and not SideChat.side_chat?(row),
          Enum.any?(all_links(row), &linked?(&1, host, repository, ref["number"])) do
        row
      end
      |> Enum.sort_by(& &1["id"])
      |> Enum.sort_by(&(&1["updatedAt"] || ""), :desc)
      |> Enum.map(
        &%{
          "id" => &1["id"],
          "projectId" => &1["projectId"],
          "title" => &1["title"] || "",
          "archivedAt" => &1["archivedAt"],
          "settled" => Sync.settled?(&1)
        }
      )

    {:ok, %{"threads" => threads}}
  rescue
    error ->
      Logger.warning("linked threads could not be loaded: #{Exception.message(error)}")
      refuse("linkedThreads", "Could not load linked threads.")
  catch
    kind, reason ->
      Logger.warning("linked threads could not be loaded: #{kind} #{inspect(reason)}")
      refuse("linkedThreads", "Could not load linked threads.")
  end

  @doc """
  Every link of thread row `row`: a row carries a bounded share of its thread's
  finished links (`HalC2.Projection.PullRequests.for_row/1`), and the thread has the
  rest. Raises when the thread's stored links are malformed: a reader that must see
  every link cannot answer from the readable share.
  """
  def all_links(row) do
    case fetch_all_links(row) do
      {:ok, links} -> links
      {:error, _} -> raise ArgumentError, "thread #{row["id"]} has malformed pull request links"
    end
  end

  @doc """
  `{:ok, all_links}`, or `{:error, readable}` when the thread's stored links are
  malformed: `readable` are the ones it can read (`HalC2.Projection.PullRequests.of/1`),
  for a reader that can do with those.
  """
  def fetch_all_links(%{"pullRequestsOmitted" => omitted} = row) when omitted > 0 do
    alias HalC2.Projection.PullRequests, as: Links

    case HalC2.StreamState.get(HalC2.Streams.state(row["id"]), "thread")[row["id"]] do
      nil ->
        {:ok, row["pullRequests"] || []}

      thread ->
        links = Links.stored(thread)
        if Links.readable?(links), do: {:ok, links}, else: {:error, Links.of(thread)}
    end
  end

  def fetch_all_links(row), do: {:ok, row["pullRequests"] || []}

  defp linked?(link, host, repository, number) do
    normalized = HalC2.Projection.PullRequests.normalize(link)

    link["source"] != "stack-dismissed" and
      normalized == %{"host" => host, "repository" => repository, "number" => number}
  end

  # --- projects -----------------------------------------------------------------------

  # This MC's projects whose checkout has a remote, as
  # `%{id, title, root, host, repository, kind, remote_url}`, `remote_url` the remote
  # they were told by (`origin`, else the first).
  @doc "This MC's projects whose checkout has a remote, with its host and repository."
  def projects do
    for {{_mc, id}, {"project", %{"workspaceRoot" => root} = project}} <-
          HalC2.Shell.query(mc: :local, kind: "project", present: "workspaceRoot"),
        is_binary(root) and project["deletedAt"] == nil,
        remote = remote(root) do
      Map.merge(remote, %{
        id: project["id"] || id,
        title: project["title"] || Path.basename(root),
        root: root
      })
    end
    |> Enum.sort_by(& &1.id)
  end

  # Hosts `gh` and `fj` are signed in to by name, so a pull request there is read with no
  # checkout to run them in (upstream #17167). A self-hosted server is known, and its kind
  # told, by a checkout alone. The `remote_url` says which server of that name it is
  # (`on_host?/2`): one on another port is not it.
  @public_hosts [
    %{
      id: :public,
      title: "github.com",
      root: nil,
      host: "github.com",
      repository: "",
      kind: "github",
      remote_url: "https://github.com"
    },
    %{
      id: :public,
      title: "codeberg.org",
      root: nil,
      host: "codeberg.org",
      repository: "",
      kind: "forgejo",
      remote_url: "https://codeberg.org"
    }
  ]

  # `projects` and, for each public host none of them is on, a stand-in to read it through.
  # For reads alone: an action runs as the account a checkout there would act as.
  defp with_public_hosts(projects) do
    projects ++
      Enum.reject(@public_hosts, fn public -> Enum.any?(projects, &(&1.host == public.host)) end)
  end

  # Worktrees of one repository are separate projects; each repository is read once. The host
  # is a project's as `providers` names it, without the port of its server, or that server.
  defp workspace(input) do
    host = asked_host(input["host"])

    for(
      p <- projects(),
      asked_for?(p, input),
      host == nil or p.host == host or on_host?(p, host),
      do: on_server(p, host)
    )
    |> Enum.uniq_by(&key/1)
  end

  defp asked_for?(project, input) do
    (input["projectId"] == nil or project.id == input["projectId"]) and
      (input["projectIds"] == nil or project.id in input["projectIds"])
  end

  # The one project a listing asked for, when that left nothing to list because it is not on
  # the host asked for with it: an empty answer would read as a repository without pull
  # requests. One that `projectIds` leaves out is another connection's to tell of.
  defp not_on_host([], %{"projectId" => id, "host" => host} = input)
       when is_binary(id) and is_binary(host) do
    with %{} = project <- Enum.find(projects(), &asked_for?(&1, input)),
         said when said != nil <- no_remote(project, asked_host(host)) do
      [%{error(project, said, said) | "message" => said}]
    else
      _ -> []
    end
  end

  defp not_on_host(_workspace, _input), do: []

  # A host as a client names it, in the one spelling it is compared and shown in.
  defp asked_host(nil), do: nil
  defp asked_host(host), do: host |> String.trim() |> String.downcase()

  # Why nothing on `host` can be read through `project`, or through any project when nil. Nil
  # for a host whose name does not tell its kind. The host is named itself where its kind
  # would not tell it from a server the project, or another one, is on.
  defp no_remote(project, host) do
    kind = host_kind(host)

    if name = @host_names[kind] do
      name = if project && project.kind != kind, do: name, else: host
      missing = "No #{name} repository remote was detected for "

      if project,
        do:
          missing <>
            "#{project.title}, whose remote is on #{web_authority(project) || project.host}. " <>
            "Use a project cloned from #{name}, or point this one's origin there.",
        else: missing <> "any project on this machine. Add a project cloned from #{name}."
    end
  end

  # How a listing tells repositories apart: the same `owner/repo` can live on two hosts.
  defp key(project), do: "#{project.host} #{String.downcase(project.repository)}"

  defp remote(root) do
    with remotes = HalC2.Git.listed_remotes(root),
         {_, url, _} <- List.keyfind(remotes, "origin", 0) || List.first(remotes),
         %{} = parsed <- url |> parse_remote() |> resolve_ssh_alias() do
      # The remote the project was told by, which a Forgejo read is pointed at.
      Map.put(parsed, :remote_url, url)
    else
      _ -> nil
    end
  end

  @doc """
  `remote` (`parse_remote/1`) on the host its SSH alias stands for: one spelled
  `git@work-gitlab:acme/infra.git` names no host the kind rules know, and the alias's
  `HostName` in `~/.ssh/config` does. An alias that resolves to nothing stays unknown.
  """
  def resolve_ssh_alias(%{kind: "unknown", host: host} = remote) do
    case ssh_hostname(host) do
      nil -> remote
      hostname -> %{remote | host: hostname, kind: kind(hostname, hostname)}
    end
  end

  def resolve_ssh_alias(remote), do: remote

  # Resolving an alias can start `ssh` (and evaluate the user's config), and
  # `projects/0` asks once per project on unrecognised hosts on every list
  # read, so an answer is held per alias until the configs it came from
  # change: keyed on the newest modification time of the two configs, their
  # conventional `Include` directories (`config.d`, `ssh_config.d`, whose own
  # time moves when a file in them is added or removed) and the files in
  # them, and forgotten with the signed-in accounts on `invalidate/1`. An
  # edit to a file included from anywhere else needs that refresh. Answers
  # held under an older stamp are dropped when a new one is stored. A host that resolves to
  # nothing is held too, so a self-hosted forge under an unrecognised name
  # does not pay for `ssh` on every read either.
  defp ssh_hostname(alias_name) do
    config = ssh_config()
    stamp = ssh_config_stamp(config)
    held = :persistent_term.get(@ssh_hosts, %{})
    key = {config, stamp, String.downcase(alias_name)}

    case Map.fetch(held, key) do
      {:ok, :none} ->
        nil

      {:ok, hostname} ->
        hostname

      :error ->
        hostname = ssh_g_hostname(alias_name, config) || ssh_config_hostname(alias_name, config)
        current = for {{^config, ^stamp, _} = k, v} <- held, into: %{}, do: {k, v}
        HalC2.PersistentTerm.put(@ssh_hosts, Map.put(current, key, hostname || :none))
        hostname
    end
  end

  defp ssh_config,
    do: Path.join([System.get_env("HOME") || System.user_home() || "", ".ssh", "config"])

  defp ssh_config_stamp(config) do
    dirs = [config <> ".d", "/etc/ssh/ssh_config.d"]

    included =
      for dir <- dirs,
          {:ok, names} <- [File.ls(dir)],
          name <- names,
          do: Path.join(dir, name)

    [config, "/etc/ssh/ssh_config" | dirs ++ included]
    |> Enum.map(fn path ->
      case File.stat(path, time: :posix) do
        {:ok, stat} -> stat.mtime
        _ -> 0
      end
    end)
    |> Enum.max()
  end

  # How `ssh` itself resolves the alias (`ssh -G` prints the effective
  # configuration without connecting), which follows `Include`s, `Host=`
  # spellings and wildcard patterns the way a real connection would. The
  # alias comes from a git remote, so only a plain host name is ever
  # handed to `ssh`: nothing that could be read as one of its options.
  # Evaluating the config is `ssh`'s own work on the user's own config,
  # the same a `git` transport through this alias would do.
  defp ssh_g_hostname(alias_name, config) do
    if alias_name =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/ do
      # `ssh` reads the config under the account's home, not `$HOME`, so
      # name the config under the MC's home when there is one there.
      args =
        if File.regular?(config), do: ["-G", "-F", config, alias_name], else: ["-G", alias_name]

      case Cli.run("ssh", args, timeout: 5_000) do
        {:ok, out, _} ->
          Enum.find_value(String.split(out, ~r/\r?\n/), fn line ->
            case Regex.run(~r/^hostname\s+(\S+)$/i, String.trim(line)) do
              [_, hostname] ->
                hostname = String.downcase(hostname)
                if hostname != String.downcase(alias_name), do: hostname

              _ ->
                nil
            end
          end)

        _ ->
          nil
      end
    end
  end

  # The plain reading of the config file, for a machine with no `ssh` to
  # ask: only the one config under the MC's own home, the same file named
  # to `ssh -G` above (under `$HOME` when it is set, else the account's
  # home, which is where `ssh` itself looks).
  # sobelow_skip ["Traversal.FileModule"]
  defp ssh_config_hostname(alias_name, path) do
    with {:ok, text} <- File.read(path) do
      text
      |> String.split(~r/\r?\n/)
      |> Enum.chunk_while(
        nil,
        fn line, block ->
          if line =~ ~r/^\s*Host\s+/i,
            do: {:cont, block, [line]},
            else: {:cont, (block || []) ++ [line]}
        end,
        fn block -> {:cont, block, nil} end
      )
      |> Enum.find_value(fn
        [head | rest] ->
          names =
            head |> String.trim() |> String.split(~r/\s+/) |> tl() |> Enum.map(&String.downcase/1)

          if alias_name in names do
            Enum.find_value(rest, fn line ->
              case Regex.run(~r/^\s*HostName\s+(\S+)/i, line) do
                [_, hostname] -> String.downcase(hostname)
                _ -> nil
              end
            end)
          end

        _ ->
          nil
      end)
    else
      _ -> nil
    end
  end

  @doc """
  A git remote URL's host, repository path and host kind, or nil. A GitHub host has its
  web server's port (`web_server/1`), which says whose token it is. An IPv6 host has no
  brackets: `HalC2.RepositoryKey.url_host/1` puts them back for an address.
  """
  def parse_remote(url) do
    url = String.trim(url)

    {host, path} =
      cond do
        String.contains?(url, "://") ->
          # Git takes a space in an address, which a URI writes as %20.
          case URI.new(String.replace(url, " ", "%20")) do
            {:ok, %URI{host: host, path: path}} when is_binary(host) and host != "" ->
              {host, path || ""}

            _ ->
              {nil, ""}
          end

        # An IPv6 host goes in brackets there.
        match =
            Regex.run(~r/^(?:[A-Za-z0-9._-]+@)?(\[(?:[0-9a-f.]*:){2,}[0-9a-f.]*\]):(.+)$/i, url) ->
          {Enum.at(match, 1), Enum.at(match, 2)}

        match = Regex.run(~r/^[A-Za-z0-9._-]+@([^:\/]+):(.+)$/, url) ->
          {Enum.at(match, 1), Enum.at(match, 2)}

        # SSH without a user (ssh_config names it): `gitserver:repo.git`. Not a Windows
        # drive (`C:\repo`, one letter), a path, nor a remote helper (`helper::address`).
        match = Regex.run(~r/^([^\/:@\\\s]{2,}):(?!:)(.+)$/, url) ->
          {Enum.at(match, 1), Enum.at(match, 2)}

        true ->
          {nil, ""}
      end

    repository = String.trim(path, "/")

    if host && repository != "" do
      host = RepositoryKey.host_name(host)
      server = web_server(url) || host
      kind = kind(host, server)

      # Azure DevOps clone URLs carry no `.git` suffix, so one is part of the name
      # (upstream #36576).
      repository =
        if kind == "azure-devops",
          do: repository,
          else: String.replace_suffix(repository, ".git", "")

      # GitHub names a repository `owner/name`; anything else is not addressable there.
      if kind != "github" or Regex.match?(~r/^[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$/, repository),
        do: %{
          host: if(kind == "github", do: server, else: host),
          repository: repository,
          kind: kind
        }
    end
  end

  @doc """
  The server of an `http(s)` address, `host` or `host:port` for a port of its own; nil for
  any other address: the port of an SSH remote is not the web server's.
  """
  @spec web_server(String.t()) :: String.t() | nil
  def web_server(url) do
    with {:ok, %URI{scheme: scheme, host: host, port: port}}
         when scheme in ~w(http https) and is_binary(host) and host != "" <-
           url |> String.trim() |> String.replace(" ", "%20") |> URI.new() do
      host = RepositoryKey.host_name(host)

      if port in [nil, 443, URI.default_port(scheme)],
        do: host,
        else: "#{RepositoryKey.url_host(host)}:#{port}"
    else
      _ -> nil
    end
  end

  @doc """
  The kind of host `host` is (`"github"`, `"forgejo"`, …). Its port counts only for a
  GitHub server a token is saved for.
  """
  def host_kind(host) when is_binary(host) do
    server = server(host)
    kind(RepositoryKey.host_name(server), server)
  end

  def host_kind(_host), do: nil

  # The kind of the host named `host`, whose web server is `server`.
  defp kind(host, server) do
    labels = String.split(host, ".")

    cond do
      host == "codeberg.org" or "forgejo" in labels or "gitea" in labels ->
        "forgejo"

      host == "github.com" or ("github" in labels and github_enterprise?(host, server)) ->
        "github"

      host == "gitlab.com" or "gitlab" in labels ->
        "gitlab"

      host == "dev.azure.com" or String.ends_with?(host, [".dev.azure.com", ".visualstudio.com"]) ->
        "azure-devops"

      host == "bitbucket.org" or "bitbucket" in labels ->
        "bitbucket"

      # An Enterprise server need not have "github" in its name.
      github_enterprise?(host, server) ->
        "github"

      true ->
        "unknown"
    end
  end

  # An Enterprise host is one the user signed in to: with a token saved in Settings for
  # that very server, or with `gh auth login --hostname`, which writes an entry for it.
  # Only those may receive gh's enterprise credentials; a hostname merely containing
  # "github" is not a trust boundary.
  defp github_enterprise?(host, server),
    do: server in HostTokens.hosts("github") or gh_host?(host)

  # The path read is fixed: `gh`'s own hosts file under its config directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp gh_host?(host) do
    path = Path.join(HalC2.GitHub.config_dir(), "hosts.yml")

    stamp =
      case File.stat(path, time: :posix) do
        {:ok, stat} -> {stat.mtime, stat.size}
        _ -> :missing
      end

    key = {path, stamp}

    hosts =
      case :persistent_term.get(@github_hosts, nil) do
        {^key, hosts} ->
          hosts

        _ ->
          hosts =
            case File.read(path) do
              {:ok, text} ->
                ~r/^([a-z0-9][a-z0-9.-]*):\s*$/im
                |> Regex.scan(text, capture: :all_but_first)
                |> List.flatten()
                |> MapSet.new(&String.downcase/1)

              _ ->
                MapSet.new()
            end

          HalC2.PersistentTerm.put(@github_hosts, {key, hosts})
          hosts
      end

    MapSet.member?(hosts, host)
  end

  # The project that serves a reference: its own when the repository is its own,
  # else, for a reference that names a host, a checkout on that host. Only GitHub is
  # browsed; an operation names the other hosts it can serve in `kinds`. `all` is the
  # projects it may be served by.
  defp project_for(ref, kinds, all) do
    own = Enum.find(all, &(&1.id == ref["projectId"]))
    repository = String.trim(ref["repository"] || "")
    host = asked_host(ref["host"])

    project =
      cond do
        own && same?(own.repository, repository) && (host == nil or on_host?(own, host)) ->
          {:ok, on_server(own, host)}

        host == nil and own == nil ->
          unavailable("provider-unsupported", nil)

        host == nil ->
          refuse(
            "resolveRepository",
            "The change request does not belong to the selected project."
          )

        true ->
          on_host = Enum.filter(all, &on_host?(&1, host))

          case Enum.find(on_host, &same?(&1.repository, repository)) || List.first(on_host) do
            route when route != nil ->
              {:ok, %{on_server(route, host) | repository: repository}}

            # With no checkout there, nothing says which account this would act as.
            nil ->
              if ref["expectedAccountId"],
                do: unverified(nil),
                else: unavailable("provider-unsupported", nil, no_remote(own, host))
          end
      end

    with {:ok, project} <- project do
      off = host_plugin_refusal(project.kind, "this host's pull requests cannot be browsed")

      cond do
        project.kind not in kinds ->
          unavailable("provider-unsupported", project.kind)

        off ->
          unavailable("provider-unsupported", project.kind, off)

        project.kind == "github" and
            not Regex.match?(~r/^[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$/, project.repository) ->
          refuse("resolveRepository", "The repository cannot be addressed on GitHub.")

        true ->
          verified(project, ref)
      end
    end
  end

  # A routed operation names the account it expects to act as, as `routing` answered
  # it (GitHub's account id, Forgejo's login); anything else is refused. On GitHub the
  # operation then runs pinned to the token the account was verified by
  # (`HalC2.GitHub.pinned/3`), so it cannot act as another account or on another host.
  defp verified(project, %{"expectedAccountId" => expected} = ref) when is_binary(expected) do
    host = ref["host"] && String.downcase(ref["host"])
    on_host? = is_binary(host) and on_host?(project, host)

    token =
      if on_host? and project.kind == "github", do: HalC2.GitHub.token(project.root, project.host)

    pin = &HalC2.GitHub.pinned(project.host, token, &1)
    unreadable = on_host? and project.kind == "github" and unreadable(project.host)

    case on_host? && !unreadable && pin.(fn -> account(project) end) do
      {:ok, ^expected} ->
        # Its reads are kept apart by the token they ran with (`keyed/1`).
        account = token && {{expected, :crypto.hash(:sha256, token)}, web_authority(project)}
        {:ok, Map.merge(project, %{pin: pin, account: account})}

      _ when is_binary(unreadable) ->
        refuse("routeIdentity", unreadable)

      _ ->
        unverified(project.kind)
    end
  end

  defp verified(project, _ref), do: {:ok, project}

  defp unverified(kind) do
    refuse(
      "routeIdentity",
      "The #{if kind == "forgejo", do: "Forgejo", else: "GitHub"} account could not be verified before starting the operation."
    )
  end

  # Why the token saved for a GitHub host cannot be used, or nil.
  defp unreadable(host) do
    with {:error, message} <- HostTokens.fetch("github", host),
         do: message,
         else: (_ -> nil)
  end

  # Whether `host`, as a reference names it, is the server of `project`. A reference
  # keeps its server's web port, which only a GitHub project's host has, so the
  # host must be an HTTP(S) remote's own authority, port or none alike: two servers
  # on one hostname stay apart. An SSH remote does not say the web port, so there the
  # hostname decides, as `forgejo_route/2` reads summaries.
  defp on_host?(project, host) do
    RepositoryKey.host_name(host) == RepositoryKey.host_name(project.host) and
      web_authority(project) in [nil, server(host)]
  end

  # `project`, asked on the server a reference it is on names (`on_host?/2`): that is the
  # one the token is for, and one with an SSH remote does not say its web port.
  defp on_server(%{kind: "github"} = project, host) when is_binary(host),
    do: %{project | host: server(host)}

  defp on_server(project, _host), do: project

  defp web_authority(project),
    do: with(url when is_binary(url) <- Map.get(project, :remote_url), do: web_server(url))

  # A host a reference names, `host` or `host:port`, as `web_server/1` writes it.
  defp server(host) do
    host = String.trim(host)
    address = if host =~ "://", do: host, else: "https://" <> RepositoryKey.url_host(host)
    web_server(address) || EnvTokens.host_key(host)
  end

  defp account(%{kind: "forgejo"} = project), do: Forgejo.signed_in(ctx(project, nil))

  defp account(project) do
    with {:ok, %{"id" => id}} <- identity(project), do: {:ok, id}
  end

  defp same?(left, right), do: String.downcase(left) == String.downcase(String.trim(right || ""))

  defp ctx(%{kind: "forgejo"} = project, number) do
    %{
      cwd: project.root,
      host: project.host,
      repository: project.repository,
      number: number,
      remote_url: Map.get(project, :remote_url)
    }
  end

  defp ctx(project, number),
    do: %{cwd: project.root, host: project.host, repository: project.repository, number: number}

  # Who is signed in to the project's GitHub host (`HalC2.PullRequests.Identities`).
  defp identity(%{host: host, root: root}) do
    Identities.believed("github", host, GitHub.credential_fingerprint(root, host), fn ->
      GitHub.viewer(root, host)
    end)
  end

  # --- plumbing -----------------------------------------------------------------------

  # `what` of pull request `number` (nil for a listing) as `read` answers it, or as it
  # did in the last `ttl`: `{:ok, value, read_at}`, or its error. The host is asked each
  # time for a plugin and for what the user asked (`HalC2.GitHub.asked/1`), which act on
  # the answer, and where the account is not known.
  defp remembered(project, number, what, ttl, input, read) do
    project = keyed(project)
    key = reads_key(project, number, what)

    answer =
      cond do
        key == nil -> with {:ok, value} <- read.(), do: {:ok, value, now()}
        input[:fresh] || HalC2.GitHub.asked?() -> Reads.fresh(key, now(), read)
        true -> Reads.fetch(key, now(), ttl, read)
      end

    # Access that was taken away is not answered from memory.
    if refused?(answer), do: Reads.forget(project.host, project.repository, number)
    answer
  end

  defp answer({:ok, value, _at}), do: {:ok, value}
  defp answer(error), do: error

  # The host refused the read, rather than failing to answer it.
  defp refused?({:error, {reason, _detail}})
       when reason in [:missing, :unauthenticated, :not_found],
       do: true

  defp refused?({:error, {:failed, detail}}) when is_binary(detail),
    do: detail =~ ~r/HTTP 40[134]|bad credentials|Could not resolve to an? /i

  defp refused?(_answer), do: false

  defp reads_key(project, number, what) do
    %{account: account} = project = keyed(project)
    if account, do: {account, lower(project.host), lower(project.repository), number, what}
  end

  # `project` with the `:account` its reads are kept under: whom its host is asked as,
  # and the server's port when it has one, or nil where that is not known and nothing
  # is kept. Azure DevOps and Forgejo have no cheap way to tell. Worked out
  # once for reads that use several keys, as GitLab's runs `glab`.
  defp keyed(%{account: _} = project), do: project

  defp keyed(project) do
    account =
      case project.kind do
        "github" -> HalC2.GitHub.account(project.host)
        "gitlab" -> Hosts.credential(project)
        "bitbucket" -> HalC2.SourceControl.bitbucket_credential(project.host)
        _ -> nil
      end

    port = web_authority(project)
    Map.put(project, :account, account && {account, if(port != project.host, do: port)})
  end

  # A GitLab merge request's number goes into the API's paths, so it must be one.
  defp read(ref, operation, fun, kinds \\ ["github"], projects \\ projects()) do
    with {:ok, project} <- project_for(ref, kinds, projects) do
      case number_for(project, ref["number"], operation) do
        {:error, _} = refused -> refused
        number -> run(fun, project, number, operation)
      end
    end
  end

  defp number_for(%{kind: "gitlab"}, number, operation)
       when not (is_integer(number) and number > 0),
       do: refuse(operation, "The merge request number was not a positive whole number.")

  defp number_for(%{kind: kind}, number, operation)
       when kind in ["azure-devops", "bitbucket"] and not (is_integer(number) and number > 0),
       do: refuse(operation, "The pull request number was not a positive whole number.")

  defp number_for(_project, number, _operation), do: number

  defp run(fun, project, number, operation) do
    pin = Map.get(project, :pin, &apply(&1, []))

    case pin.(fn -> fun.(project, ctx(project, number)) end) do
      :ok ->
        {:ok, nil}

      {:error, {reason, detail}} when is_atom(reason) ->
        provider_error(operation, {reason, detail}, project.kind)

      other ->
        other
    end
  end

  # A change forgets what is held of the pull request, whether or not the host took it;
  # what the host's reply to it says of the pull request (`{:replied, reply}`) is kept.
  defp change(ref, operation, fun, kinds \\ ["github"]) do
    asked_at = now()

    forgetting = fn project, ctx ->
      try do
        fun.(project, ctx)
      else
        {:replied, reply} ->
          Reads.follow(project.host, project.repository, ctx.number, reply, asked_at)
          {:ok, {:replied, reply, asked_at}}

        answer ->
          Reads.forget(project.host, project.repository, ctx.number)
          answer
      catch
        kind, reason ->
          Reads.forget(project.host, project.repository, ctx.number)
          :erlang.raise(kind, reason, __STACKTRACE__)
      after
        Held.forget(project.host, project.repository, ctx.number)
        Branches.forget_pull_request(project.repository, ctx.number)
      end
    end

    with {:ok, _} = done <- read(ref, operation, forgetting, kinds) do
      Refreshes.bump()
      done
    end
  end

  defp permitted(ctx, operation, permission, refusal, fun) do
    with {:ok, viewer} <- GitHub.viewer_permissions(ctx) do
      if viewer[permission] == false,
        do: refuse(operation, with_notice(refusal, viewer)),
        else: fun.()
    end
  end

  # As `permitted/5` on Forgejo, the account's standing read fresh: `fun.(permissions,
  # repo)` runs when `allowed?.(permissions)`. In an archived repository nothing does.
  defp forgejo_permitted(ctx, operation, allowed?, refusal, fun) do
    with {:ok, viewer, repo} <- Forgejo.viewer_permissions(ctx) do
      cond do
        repo["archived"] == true -> refuse(operation, @forgejo_refusals["archived"])
        allowed?.(viewer) -> fun.(viewer, repo)
        true -> refuse(operation, refusal)
      end
    end
  end

  # `forgejo_permitted/5` for a permission the account has or has not (`"labels"`).
  defp forgejo_may(ctx, operation, permission, fun) do
    refusal = @forgejo_refusals[permission]
    forgejo_permitted(ctx, operation, & &1[permission], refusal, fn _, _ -> fun.() end)
  end

  # Markdown keeps its whitespace, so a body of nothing but whitespace is refused here.
  defp unless_blank(body, operation, detail, fun) do
    if String.trim(body || "") == "", do: refuse(operation, detail), else: fun.()
  end

  # The kind of the host a reference names, without asking that host anything: its
  # project's where the ref names that project's host or none, else the named host's
  # (a Forgejo project's thread can link a GitHub pull request).
  defp ref_kind(ref) do
    project = Enum.find(projects(), &(&1.id == ref["projectId"]))
    host = if is_binary(ref["host"]), do: ref["host"] |> String.trim() |> String.downcase()

    cond do
      project && host in [nil, ""] ->
        project.kind

      project && RepositoryKey.host_name(host) == RepositoryKey.host_name(project.host) ->
        project.kind

      host not in [nil, ""] ->
        host_kind(host)

      true ->
        nil
    end
  end

  # `refuse/2` for a thing the reference's host cannot do at all
  # (`@host_capabilities`), or nil where it can — or where no provider here
  # claims the host either way, which `project_for/2` then answers for.
  defp host_refusal(ref, operation, capability) do
    capabilities = @host_capabilities[ref_kind(ref)] || %{}

    if capabilities[capability] == false,
      do: refuse(operation, @host_refusal_details[capability])
  end

  # As `host_refusal/3`, for a review: a line comment on a host without them is
  # refused for that first, then a verdict the host does not take.
  defp review_refusal(input) do
    capabilities = @host_capabilities[ref_kind(input)] || %{}
    verdict = input["verdict"]

    cond do
      not Map.has_key?(@verdict_labels, verdict) ->
        refuse("submitReview", "A review needs a verdict: approve, request changes or comment.")

      (input["comments"] || []) != [] and capabilities[:inline] == false ->
        refuse("submitReview", @host_refusal_details.inline)

      is_list(capabilities[:verdicts]) and verdict not in capabilities.verdicts ->
        refuse("submitReview", "This host cannot #{@verdict_labels[verdict]} a change request.")

      true ->
        nil
    end
  end

  # A host's CLI missing or signed out, told in that host's terms: Forgejo's own detail
  # names `fj` or `tea` and what to run.
  defp provider_error(operation, failure, provider \\ "github")

  defp provider_error(_operation, {reason, detail}, "forgejo")
       when reason in [:missing, :unauthenticated] do
    reason = if reason == :missing, do: "cli-missing", else: "cli-unauthenticated"

    unavailable(
      reason,
      "forgejo",
      if(is_binary(detail), do: detail, else: @forgejo_requirements[reason])
    )
  end

  defp provider_error(_operation, {reason, _}, "gitlab")
       when reason in [:missing, :unauthenticated] do
    unavailable(
      if(reason == :missing, do: "cli-missing", else: "cli-unauthenticated"),
      "gitlab",
      @gitlab_requirements[reason]
    )
  end

  # Azure's own word on what failed follows what to do, as `az` names the organization
  # and the extension it wanted.
  defp provider_error(_operation, {reason, detail}, "azure-devops")
       when reason in [:missing, :unauthenticated] do
    said = if is_binary(detail) and reason == :unauthenticated, do: String.trim(detail)

    unavailable(
      if(reason == :missing, do: "cli-missing", else: "cli-unauthenticated"),
      "azure-devops",
      if(said in [nil, ""],
        do: @azure_requirements[reason],
        else: "#{@azure_requirements[reason]} Azure said: #{said}"
      )
    )
  end

  # Bitbucket has no tool to install: what is missing is its login.
  defp provider_error(_operation, {reason, detail}, "bitbucket")
       when reason in [:missing, :unauthenticated] do
    reason = if reason == :missing, do: "cli-missing", else: "cli-unauthenticated"
    unavailable(reason, "bitbucket", detail)
  end

  defp provider_error(_operation, {:missing, _}, provider),
    do: unavailable("cli-missing", provider)

  defp provider_error(_operation, {:unauthenticated, _}, provider),
    do: unavailable("cli-unauthenticated", provider)

  defp provider_error(operation, {_reason, detail}, _provider), do: refuse(operation, detail)

  defp unavailable(reason, provider, message \\ nil) do
    message =
      message ||
        case reason do
          "cli-missing" -> @requirements.missing
          "cli-unauthenticated" -> @requirements.unauthenticated
          _ -> "Change requests cannot be browsed for this project's host yet."
        end

    {:error,
     %{"_tag" => "PullRequestUnavailableError", "reason" => reason, "message" => message}
     |> put_present("provider", provider)}
  end

  defp refuse(operation, detail),
    do:
      {:error,
       %{
         "_tag" => "PullRequestOperationError",
         "operation" => operation,
         "detail" => detail,
         "message" => "Pull request operation #{operation} failed: #{detail}"
       }}

  @doc "What to do when `gh` is `:missing` or `:unauthenticated`, as the user is told."
  def requirement(reason), do: @requirements[reason]

  defp login_of({:ok, %{"login" => login}}), do: login
  defp login_of(_), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
