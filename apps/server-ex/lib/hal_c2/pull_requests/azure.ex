defmodule HalC2.PullRequests.Azure do
  @moduledoc """
  An Azure DevOps pull request's detail (`pullRequests.detail`), checks
  (`pullRequests.checks`), conversation (`pullRequests.activity`) and diff
  (`pullRequests.diff`), read through `az` in the shapes `HalC2.PullRequests.GitHub`
  answers them: `az repos pr` where the CLI has a command, `az devops invoke` for the
  REST routes it has none for. Its actions and review requests go through
  `az repos pr update` and `az repos pr reviewer`.

  A read is bound to the organization, project and repository the project names (its
  own remote, or the repository a reference named, `HalC2.PullRequests` relabels a
  checkout on the same host with): the organization is named to `az` rather than
  detected from the checkout, and a pull request Azure answers from another repository
  is refused before anything of it is returned.

  The checks are the pull request's Build and Status policy evaluations (upstream
  #31146); reviewer and other policies are no checks. A build Azure says ran on another
  push than the pull request's head is pending, not its old result. A pull request with
  more evaluations than the MC reads has its checks counted as unknown in a watch's
  summary unless one it read fails. The conversation is its threads:
  one tied to a file is a line comment and a review thread, the rest plain comments.
  Its commits are not read.

  Azure has no patch route, so the patch is written here, a slice at a time, from one
  iteration (push) of the pull request: its change list, both sides of each file fetched
  as blobs a hundred to a request (upstream #35295), and each file's hunks from
  `git diff --no-index`. The cursor, `"<iteration>:<file index>:<tag>"`, the tag naming
  the pull request, pins the iteration, so a push between slices renumbers nothing.
  One this MC did not hand out for this pull request, or whose iteration is gone, starts
  from the top of the newest iteration, and that slice says `"restarted"`, so a reader
  drops what it gathered rather than appending to it. A slice stops once it carries its
  share of bytes, edits or files. A file too large or too changed to compare, a binary one, and one
  Azure will not hand over are listed in their place without hunks and the slice marked
  truncated. Not reaching Azure, its sign-in or its rate limit fails the slice instead,
  rather than listing every file as unreadable.
  """

  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.PullRequests.{GitHub, Hosts, SeenCommit}
  alias HalC2.SourceControl.Cli

  @api "7.1"
  @timeout 30_000
  @build_policy "0609b952-1397-4640-95ec-e00a01b2c241"
  @status_policy "cbdc66da-9728-4af8-aada-9a5a32e4a226"
  @policy_page 100
  @policy_max 1000
  @changes_page 2000
  @max_changes 10_000
  # Two blobs a file at most, so a request asks for a hundred.
  @blob_files 50
  @archive_bytes 64 * 1024 * 1024
  @max_file_bytes 512 * 1024
  @max_file_edits 2000
  @slice_edits 6000
  @slice_bytes 256 * 1024
  @slice_files 300
  @fatal [:missing, :unauthenticated, :rate_limited]

  @doc "`project`'s pull request `number`: its state and checks (`PullRequestChecks`)."
  def checks(project, number) do
    with {:ok, project} <- bind(project),
         {:ok, pr} <- pull_request(project, number),
         {:ok, checks, _complete?} <- policy_checks(project, pr) do
      {:ok, %{"state" => state(pr), "checks" => checks}}
    end
  end

  @actions ~w(merge ready draft close reopen enable-auto-merge disable-auto-merge)

  @doc """
  What Azure DevOps can do here, as `PullRequestCapabilities`: the pull request is read,
  with its checks, conversation and diff, and its actions run. Azure squashes as a
  completion option and has no rebase of its own. Review requests name an email address
  or an identity id: nothing in `az repos` lists who could be named. Comments are
  changed on Azure itself, and no viewed marks are kept.
  """
  def capabilities,
    do: %{
      "diff" => true,
      "comment" => false,
      "actions" => @actions,
      "mergeMethods" => ~w(merge squash),
      "search" => true,
      "reactions" => false,
      "review" => %{
        "inlineComment" => false,
        "reply" => false,
        "resolve" => false,
        "verdicts" => []
      },
      "reviewers" => %{"request" => true, "listCandidates" => false},
      "edit" => %{"changeRequest" => false, "comment" => false}
    }

  @doc """
  Runs `action` (one of `capabilities/0`'s) on `project`'s pull request `number`,
  merging or arranging auto-complete by `merge` (`"merge"` or `"squash"`). Azure says
  nothing of what the user may do, so its own refusal is what the user is shown. With
  `seen`, a full commit id, `merge` and `enable-auto-merge` are of that head or not made.
  """
  def action(project, number, action, merge, seen \\ nil) do
    squash = ["--squash", "#{merge == "squash"}"]

    flags =
      case action do
        "merge" -> ["--status", "completed" | squash]
        "enable-auto-merge" -> ["--auto-complete", "true" | squash]
        "disable-auto-merge" -> ["--auto-complete", "false"]
        "ready" -> ["--draft", "false"]
        "draft" -> ["--draft", "true"]
        "close" -> ["--status", "abandoned"]
        "reopen" -> ["--status", "active"]
      end

    with {:ok, project} <- bind(project),
         {:ok, pr} <- pull_request(project, number),
         :ok <- at_commit(pr, action, seen) do
      # `az` takes no commit to compare: it completes the pull request at the head it reads
      # itself, so a push between the read above and that one is merged with the rest, and
      # auto-complete takes whatever is pushed until the policies are met.
      case az(project, ["repos", "pr", "update", "--id", "#{number}" | flags]) do
        {:ok, _} ->
          :ok

        error when seen != nil ->
          SeenCommit.settle(error, action, seen, fn ->
            with {:ok, pr} <- pull_request(project, number),
                 do: {:ok, state(pr) == "merged", commit_id(pr["lastMergeSourceCommit"])}
          end)

        error ->
          error
      end
    end
  end

  defp at_commit(_pr, _action, nil), do: :ok

  defp at_commit(pr, action, seen) do
    head = commit_id(pr["lastMergeSourceCommit"])

    cond do
      SeenCommit.head?(seen, head) -> :ok
      head != nil -> SeenCommit.refuse(action)
      true -> {:error, {:failed, "Azure DevOps did not say which commit the pull request is at."}}
    end
  end

  @doc """
  Asks `reviewers` (`%{"id" => ...}`) to review `project`'s pull request `number`, or
  takes the request back when `requested` is false. A name `az` would read as an option
  is refused before Azure is asked anything (`AzureDevOpsReviewerNameError`).
  """
  def request_reviewers(project, number, reviewers, requested) do
    ids = for %{"id" => id} <- List.wrap(reviewers), do: if(is_binary(id), do: String.trim(id))

    cond do
      ids == [] or Enum.any?(ids, &(&1 in [nil, ""] or String.starts_with?(&1, "-"))) ->
        {:error, {:invalid, "A reviewer is named by an email address or an identity id."}}

      true ->
        verb = if requested == false, do: "remove", else: "add"

        with {:ok, project} <- bind(project),
             {:ok, _pr} <- pull_request(project, number),
             {:ok, _} <-
               az(project, [
                 "repos",
                 "pr",
                 "reviewer",
                 verb,
                 "--id",
                 "#{number}",
                 "--reviewers" | ids
               ]),
             do: :ok
    end
  end

  @doc """
  `project`'s pull request `number` as `az repos pr show` answers it, once it is known
  to be in the project's repository.
  """
  def show(project, number) do
    with {:ok, project} <- bind(project), do: pull_request(project, number)
  end

  @doc """
  `project`'s pull request `number` in `PullRequestDetail`'s host fields with its checks:
  `{:ok, detail, pull_request}`. Azure reports no line or file counts here, so they are 0.
  """
  def detail(project, number) do
    with {:ok, detail, pr, _complete?} <- read(project, number), do: {:ok, detail, pr}
  end

  # The detail with whether every policy evaluation was read.
  defp read(project, number, checks \\ :needed) do
    with {:ok, project} <- bind(project),
         {:ok, pr} <- pull_request(project, number),
         {:ok, item} <- item(pr),
         {:ok, checks, complete?} <- checks(project, pr, item["state"], checks) do
      closed = utc(trimmed(pr["closedDate"]))

      detail =
        item
        |> Map.take(
          ~w(number title url author state isDraft mergeability headBranch baseBranch createdAt)
        )
        |> Map.merge(%{
          "body" => pr["description"] || "",
          "additions" => 0,
          "deletions" => 0,
          "changedFiles" => 0,
          "updatedAt" => closed || item["createdAt"],
          "mergedAt" => if(item["state"] == "merged", do: closed),
          "closedAt" => if(item["state"] == "closed", do: closed),
          "reviewers" => for(r <- list(pr["reviewers"]), a = Hosts.azure_actor(r), do: a),
          "labels" =>
            for(
              %{} = l <- list(pr["labels"]),
              l["active"] != false,
              name = trimmed(l["name"]),
              do: %{"name" => name, "color" => nil}
            ),
          "checks" => checks,
          # Azure says nothing of what the user may do: all it has is offered.
          "mergeCapabilities" => %{"merge" => true, "squash" => true, "rebase" => false},
          "viewerPermissions" => %{
            "actions" => @actions,
            "comment" => false,
            "resolve" => false,
            "verdicts" => [],
            "requestReviewers" => true
          }
        })
        |> put_present("headSha", commit_id(pr["lastMergeSourceCommit"]))
        |> Map.merge(auto_complete(pr))

      {:ok, detail, pr, complete?}
    end
  end

  # Auto-complete is on while somebody is named as having set it.
  # https://learn.microsoft.com/en-us/rest/api/azure/devops/git/pull-requests/get-pull-request
  defp auto_complete(%{"autoCompleteSetBy" => %{}} = pr) do
    options = pr["completionOptions"] || %{}
    squash? = options["mergeStrategy"] == "squash" or options["squashMerge"] == true
    %{"autoMergeEnabled" => true, "autoMergeMethod" => if(squash?, do: "squash", else: "merge")}
  end

  defp auto_complete(_pr), do: %{"autoMergeEnabled" => false}

  @doc """
  `project`'s pull request `number` as a watch's summary (`HalC2.PullRequests.summaries/1`),
  `{:error, {:forbidden, message}}` when Azure refused this account its repository or
  project (`refusal?/1`), which ends its watch (`HalC2.PullRequests.Sync`), or
  `{:error, reason}` when it could not be read otherwise. Its checks are a second read,
  which `checks: false` leaves out; a merged or closed pull request whose checks could not
  be read is still one, with no `checksState`.
  """
  def summary(project, number, opts \\ []) do
    case read(project, number, if(opts[:checks] == false, do: :none, else: :while_open)) do
      {:ok, detail, _pr, complete?} ->
        checks = detail["checks"]
        statuses = Enum.map(checks, & &1["status"])

        failed =
          for %{"status" => "failure"} = check <- checks,
              do: %{"name" => check["name"], "url" => check["url"]}

        detail
        |> Map.take(
          ~w(number title url author headBranch baseBranch state isDraft updatedAt mergedAt closedAt mergeability)
        )
        |> Map.merge(%{
          "headSha" => detail["headSha"],
          "checksState" =>
            cond do
              "failure" in statuses -> "failing"
              Enum.any?(statuses, &(&1 in ["pending", "action-required"])) -> "pending"
              # Evaluations past the last one read could be pending or failing.
              not complete? -> nil
              "success" in statuses -> "passing"
              true -> nil
            end,
          "mergeQueue" => nil,
          "mergeQueueRemoval" => nil
        })
        |> then(
          &if(failed == [], do: &1, else: Map.put(&1, "failedChecks", Enum.take(failed, 10)))
        )
        |> HalC2.Projection.PullRequests.with_running(statuses)

      {:error, {:forbidden, _detail}} = refused ->
        refused

      {:error, {reason, _detail}} ->
        {:error, reason}
    end
  end

  @doc """
  `project`'s pull request `number` as `PullRequestActivity`. A threads read that fails
  for any reason but the sign-in, `az` or a rate limit, or a pull request that does not
  say which repository holds it, leaves no comments and the conversation marked
  truncated rather than failing the read.
  """
  def activity(project, number) do
    with {:ok, project} <- bind(project),
         {:ok, pr} <- pull_request(project, number, :unplaced_ok) do
      read =
        case location(pr) do
          {:ok, location} ->
            invoke(project, "pullRequestThreads", pull_route(location, number))

          error ->
            error
        end

      case read do
        {:ok, %{"value" => threads}} when is_list(threads) -> {:ok, conversation(pr, threads)}
        {:error, {reason, _}} = error when reason in @fatal -> error
        _ -> {:ok, %{conversation(pr, []) | "commentsTruncated" => true}}
      end
    end
  end

  defp conversation(pr, threads) do
    url = Hosts.azure_item(pr) |> Enum.map(& &1["url"]) |> List.first()

    threads =
      for %{"id" => id} = thread when is_integer(id) <- threads,
          thread["isDeleted"] != true,
          remarks = remarks(thread, url),
          remarks != [],
          do: {thread, file_path(thread), remarks}

    comments =
      for {_thread, path, remarks} <- threads, remark <- remarks do
        Map.merge(remark, %{
          "kind" => if(path, do: "review-comment", else: "issue-comment"),
          "path" => path,
          "reviewState" => nil
        })
      end
      |> Enum.sort_by(&instant(&1["createdAt"]), DateTime)

    %{
      "author" => Hosts.azure_actor(pr["createdBy"]),
      "reviewers" => for(r <- list(pr["reviewers"]), a = Hosts.azure_actor(r), do: a),
      "comments" => comments,
      "commentCount" => length(comments),
      "commentsTruncated" => false,
      "reviewThreads" =>
        for {thread, path, remarks} when is_binary(path) <- threads do
          {line, side} = anchor(thread["threadContext"])

          %{
            "id" => "#{thread["id"]}",
            "path" => path,
            "line" => line,
            "side" => side,
            "isResolved" => thread["status"] in ~w(fixed wontFix closed byDesign),
            "isOutdated" => false,
            "comments" => remarks
          }
        end,
      "commits" => []
    }
  end

  # A thread's remarks oldest first: not Azure's own notes of what happened, nor deleted
  # or empty ones.
  defp remarks(thread, url) do
    for %{"id" => id} = c when is_integer(id) <- list(thread["comments"]),
        c["isDeleted"] != true,
        c["commentType"] != "system",
        is_binary(trimmed(c["content"])),
        at = utc(trimmed(c["publishedDate"])) do
      %{
        "id" => "#{thread["id"]}:#{id}",
        "author" => Hosts.azure_actor(c["author"]),
        "body" => c["content"],
        "createdAt" => at,
        "url" => url && "#{url}?discussionId=#{thread["id"]}"
      }
    end
    |> Enum.sort_by(&instant(&1["createdAt"]), DateTime)
  end

  # Azure writes a file's path with a leading slash, and the repository's root as "/",
  # which names no file in the diff (upstream #23468).
  defp file_path(%{"threadContext" => %{"filePath" => path}}), do: repo_path(path)
  defp file_path(_thread), do: nil

  defp anchor(%{} = context) do
    right = line(context["rightFileStart"])
    left = line(context["leftFileStart"])
    if right == nil and left != nil, do: {left, "left"}, else: {right, "right"}
  end

  defp anchor(_context), do: {nil, "right"}

  defp line(%{"line" => n}) when is_integer(n) and n > 0, do: n
  defp line(_), do: nil

  # --- diff ---------------------------------------------------------------------------

  @doc """
  `PullRequestDiffResult`: a slice of the pull request's patch from `cursor` (nil for
  the first), as the module doc tells. Azure is read whole here, not a commit at a time.
  """
  def diff(project, number, cursor, commit) do
    if commit != nil do
      {:error, {:failed, "An Azure DevOps pull request's diff is read whole, not by commit."}}
    else
      with {:ok, project} <- bind(project),
           {:ok, pr} <- pull_request(project, number),
           {:ok, location} <- location(pr),
           {:ok, iterations} <- iterations(project, location, number) do
        from = continuation(cursor, tag(project, number))

        case position(iterations, from) do
          nil ->
            {:ok, restarted(%{"patch" => "", "truncated" => false, "nextCursor" => nil}, from)}

          {iteration, index, from} ->
            with {:ok, changes, cut?} <- changes(project, location, number, iteration["id"]) do
              ctx = %{project: project, location: location, number: number}

              if index == 0 or index < length(changes) do
                slice_of(ctx, iteration, {changes, cut?}, index, from)
              else
                # An index this MC never handed out starts over, at the top of the newest
                # push rather than of the older one the cursor named.
                newest = List.last(iterations)

                with {:ok, changes, cut?} <-
                       if(newest == iteration,
                         do: {:ok, changes, cut?},
                         else: changes(project, location, number, newest["id"])
                       ),
                     do: slice_of(ctx, newest, {changes, cut?}, 0, :restart)
              end
            end
        end
      end
    end
  end

  defp slice_of(ctx, iteration, {changes, cut?}, index, from) do
    slice_ctx = %{project: ctx.project, location: ctx.location, iteration: iteration}

    with {:ok, result} <-
           slice(slice_ctx, changes, index, cut?, tag(ctx.project, ctx.number)),
         do: {:ok, restarted(result, from)}
  end

  @doc """
  The iteration, file index and pull request tag a diff cursor this module handed out
  names, or nil for anything else: `"<iteration>:<index>:<tag>"`, the iteration and
  index decimal from 1, the tag eight hex digits.
  """
  def decode_cursor(cursor) when is_binary(cursor) do
    case Regex.run(~r/\A([1-9][0-9]{0,8}):([1-9][0-9]{0,8}):([0-9a-f]{8})\z/, cursor) do
      [_, iteration, index, tag] ->
        {String.to_integer(iteration), String.to_integer(index), tag}

      _ ->
        nil
    end
  end

  def decode_cursor(_cursor), do: nil

  # Where a cursor goes on: `{iteration, index}`, nil for the first slice, or `:restart`
  # for a cursor not handed out for this pull request.
  defp continuation(cursor, _tag) when cursor in [nil, ""], do: nil

  defp continuation(cursor, tag) do
    case decode_cursor(cursor) do
      {iteration, index, ^tag} -> {iteration, index}
      _ -> :restart
    end
  end

  # Names the pull request a cursor was handed out for, so another's is not followed.
  defp tag(project, number) do
    %{org: org, project: name, repository: repo} = project.azure
    key = String.downcase("#{org}/#{name}/#{repo}##{number}")
    :crypto.hash(:sha256, key) |> binary_part(0, 4) |> Base.encode16(case: :lower)
  end

  defp restarted(result, :restart), do: Map.put(result, "restarted", true)
  defp restarted(result, _from), do: result

  # Where to read from: the cursor's iteration where it is one of the pull request's,
  # else the top of the newest, which a cursor that named another restarts at.
  defp position([], _from), do: nil

  defp position(iterations, {id, index} = from) do
    case Enum.find(iterations, &(&1["id"] == id)) do
      nil -> {List.last(iterations), 0, :restart}
      iteration -> {iteration, index, from}
    end
  end

  defp position(iterations, from), do: {List.last(iterations), 0, from}

  defp iterations(project, location, number) do
    case invoke(project, "pullRequestIterations", pull_route(location, number)) do
      {:ok, %{"value" => rows}} when is_list(rows) ->
        {:ok,
         rows
         |> Enum.filter(&match?(%{"id" => id} when is_integer(id) and id > 0, &1))
         |> Enum.sort_by(& &1["id"])}

      {:ok, _} ->
        unexpected()

      error ->
        error
    end
  end

  # An iteration's changed files, page by page: `{:ok, files, cut?}`, `cut?` when the
  # list ran past the longest the MC follows or named no page further on.
  defp changes(project, location, number, iteration, skip \\ 0, acc \\ []) do
    route = pull_route(location, number) ++ ["iterationId=#{iteration}"]
    query = ["$top=#{@changes_page}", "$skip=#{skip}"]

    case invoke(project, "pullRequestIterationChanges", route, query) do
      {:ok, %{"changeEntries" => entries} = page} when is_list(entries) ->
        acc = acc ++ Enum.flat_map(entries, &change/1)

        case page["nextSkip"] do
          n when is_integer(n) and n > skip and n < @max_changes ->
            changes(project, location, number, iteration, n, acc)

          n when is_integer(n) and n > 0 ->
            {:ok, acc, true}

          _ ->
            {:ok, acc, false}
        end

      {:ok, _} ->
        unexpected()

      error ->
        error
    end
  end

  # A changed file of the list; a folder or a submodule is none.
  defp change(%{"item" => %{} = item} = entry) do
    path = repo_path(item["path"])

    if path == nil or item["isFolder"] == true or item["gitObjectType"] not in [nil, "blob"] do
      []
    else
      type = String.downcase("#{entry["changeType"]}")
      old = repo_path(entry["sourceServerItem"]) || repo_path(entry["originalPath"]) || path

      kind =
        cond do
          type =~ "delete" -> :deleted
          type =~ "add" -> :new
          type =~ "rename" or old != path -> :renamed
          true -> :changed
        end

      [
        %{
          path: path,
          old: if(kind == :renamed, do: old, else: path),
          kind: kind,
          id: blob_id(item["objectId"]),
          old_id: blob_id(item["originalObjectId"])
        }
      ]
    end
  end

  defp change(_entry), do: []

  defp slice(ctx, changes, index, cut?, tag) do
    start = %{sections: [], bytes: 0, edits: 0, files: 0, truncated: false}

    result =
      HalC2.Scratch.with_dir("azure-diff", fn dir ->
        ctx = Map.put(ctx, :dir, dir)

        changes
        |> Enum.drop(index)
        |> Enum.take(@slice_files)
        |> Enum.chunk_every(@blob_files)
        |> Enum.reduce_while({:cont, start}, fn chunk, {:cont, acc} ->
          with {:ok, blobs} <- read_blobs(ctx, chunk),
               {:cont, _} = next <- add_files(ctx, chunk, blobs, acc) do
            {:cont, next}
          else
            stop -> {:halt, stop}
          end
        end)
      end)

    case result do
      {done, acc} when done in [:cont, :halt] ->
        next = index + acc.files

        {:ok,
         %{
           "patch" => acc.sections |> Enum.reverse() |> Enum.join(),
           "truncated" => acc.truncated or cut?,
           "nextCursor" => if(next < length(changes), do: "#{ctx.iteration["id"]}:#{next}:#{tag}")
         }}

      error ->
        error
    end
  end

  # Each file is added before the slice's ceilings are looked at, so a slice always
  # moves on by at least one.
  defp add_files(ctx, files, blobs, acc) do
    Enum.reduce_while(files, {:cont, acc}, fn file, {:cont, acc} ->
      case section(ctx, file, blobs) do
        {:ok, text, edits, truncated?} ->
          acc = %{
            acc
            | sections: [text | acc.sections],
              bytes: acc.bytes + byte_size(text),
              edits: acc.edits + edits,
              files: acc.files + 1,
              truncated: acc.truncated or truncated?
          }

          full? =
            acc.bytes >= @slice_bytes or acc.edits >= @slice_edits or acc.files >= @slice_files

          if full?, do: {:halt, {:halt, acc}}, else: {:cont, {:cont, acc}}

        error ->
          {:halt, error}
      end
    end)
  end

  # A file's section, the edits it spent and whether it was left without its changes.
  defp section(ctx, file, blobs) do
    head = commit_id(ctx.iteration["sourceRefCommit"])

    base =
      commit_id(ctx.iteration["commonRefCommit"]) || commit_id(ctx.iteration["targetRefCommit"])

    with {:ok, old} <- side(ctx, file, :old, base, blobs),
         {:ok, new} <- side(ctx, file, :new, head, blobs) do
      cond do
        :binary in [old, new] ->
          {:ok, header(file, true), 0, true}

        Enum.any?([old, new], &is_atom/1) ->
          {:ok, header(file, false), 0, true}

        true ->
          with {:ok, hunks, edits} <- hunks(ctx.dir, old, new) do
            if edits > @max_file_edits,
              do: {:ok, header(file, false), @max_file_edits, true},
              else: {:ok, header(file, false) <> hunks, edits, false}
          end
      end
    end
  end

  defp side(_ctx, %{kind: :new}, :old, _commit, _blobs), do: {:ok, ""}
  defp side(_ctx, %{kind: :deleted}, :new, _commit, _blobs), do: {:ok, ""}

  defp side(ctx, file, which, commit, blobs) do
    {id, path} = if which == :old, do: {file.old_id, file.old}, else: {file.id, file.path}

    case blobs[id] do
      text when is_binary(text) -> {:ok, text}
      # A blob only read again by path is one the batch could not give as text.
      other when other in [:binary, :heavy] -> {:ok, other}
      _ -> item_content(ctx, path, commit)
    end
  end

  # One file's contents through the items route, for a blob the batch did not give.
  defp item_content(_ctx, _path, nil), do: {:ok, :unreadable}

  defp item_content(ctx, path, commit) do
    query = [
      # `az devops invoke` does not escape query values.
      "path=#{URI.encode("/" <> path, &URI.char_unreserved?/1)}",
      "versionDescriptor.versionType=commit",
      "versionDescriptor.version=#{commit}",
      "includeContent=true",
      # Azure's own word on whether the file is binary, which its content cannot say.
      "includeContentMetadata=true",
      # Else Azure answers with the bytes, which `az devops invoke` cannot read.
      "$format=json"
    ]

    case invoke(ctx.project, "items", repo_route(ctx.location), query,
           max_bytes: 4 * @max_file_bytes
         ) do
      {:ok, %{"contentMetadata" => %{"isBinary" => true}}} -> {:ok, :binary}
      {:ok, %{"content" => text}} when is_binary(text) -> {:ok, text(text)}
      {:ok, _} -> {:ok, :unreadable}
      {:error, {:too_large, _}} -> {:ok, :heavy}
      {:error, {reason, _}} = error when reason in @fatal -> error
      {:error, {reason, detail}} -> refused(reason, detail)
    end
  end

  # Azure saying no about one file (an error of its own, or not found) leaves that file
  # out; any other failure, such as not reaching Azure, fails the slice.
  defp refused(reason, detail) do
    if reason == :not_found or detail =~ ~r/\bTF\d{5,6}\b|not found|does not exist/i,
      do: {:ok, :unreadable},
      else: {:error, {reason, detail}}
  end

  defp text(text) do
    cond do
      byte_size(text) > @max_file_bytes -> :heavy
      String.contains?(text, <<0>>) -> :binary
      true -> text
    end
  end

  # The hunks between two versions and the lines they add or remove.
  # sobelow_skip ["Traversal.FileModule"]
  defp hunks(dir, old, new) do
    File.write!(Path.join(dir, "a"), old)
    File.write!(Path.join(dir, "b"), new)
    args = ~w(diff --no-index --no-color --no-ext-diff --text --unified=3 -- a b)

    case HalC2.Git.run(dir, args, max_bytes: 8 * @max_file_bytes) do
      {:ok, %{status: status, out: out}} when status in [0, 1] ->
        hunks =
          case String.split(out, ~r/^@@/m, parts: 2) do
            [_header, rest] -> "@@" <> rest
            _ -> ""
          end

        edits =
          hunks
          |> String.split("\n")
          |> Enum.count(&String.starts_with?(&1, ["+", "-"]))

        {:ok, hunks, edits}

      _ ->
        {:error, {:failed, "Two versions of a changed file could not be compared."}}
    end
  end

  defp header(file, binary?) do
    quote = &GitHub.quote_path/1
    a = if file.kind == :new, do: "/dev/null", else: quote.("a/" <> file.old)
    b = if file.kind == :deleted, do: "/dev/null", else: quote.("b/" <> file.path)

    lines =
      ["diff --git #{quote.("a/" <> file.old)} #{quote.("b/" <> file.path)}"] ++
        case file.kind do
          :new -> ["new file mode 100644"]
          :deleted -> ["deleted file mode 100644"]
          :renamed -> ["rename from #{quote.(file.old)}", "rename to #{quote.(file.path)}"]
          :changed -> []
        end ++
        if(binary?, do: ["Binary files #{a} and #{b} differ"], else: ["--- #{a}", "+++ #{b}"])

    Enum.join(lines, "\n") <> "\n"
  end

  # The blobs a run of files needs, in one request: `%{id => text | :binary | :heavy}`.
  # A request that fails but for the sign-in, `az` or a rate limit leaves each file to
  # be read by path.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_blobs(ctx, files) do
    ids =
      files
      |> Enum.flat_map(fn file ->
        [file.kind != :new && file.old_id, file.kind != :deleted && file.id]
      end)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    request = Path.join(ctx.dir, "ids.json")
    # `az devops invoke` will not write over a file.
    archive = Path.join(ctx.dir, "blobs-#{System.unique_integer([:positive])}.zip")

    if ids == [] do
      {:ok, %{}}
    else
      File.write!(request, JSON.encode!(ids))

      args =
        ["devops", "invoke", "--area", "git", "--resource", "blobs"] ++
          ["--api-version", @api, "--route-parameters" | repo_route(ctx.location)] ++
          ["--http-method", "POST", "--in-file", request] ++
          ["--accept-media-type", "application/zip", "--out-file", archive] ++
          organization(ctx.project) ++ ["--only-show-errors"]

      case Cli.run("az", args, cd: ctx.project.root, timeout: 2 * @timeout) do
        {:ok, _, _} -> {:ok, unzip(archive, MapSet.new(ids))}
        {:error, {reason, _} = failure} when reason in @fatal -> {:error, said(failure)}
        {:error, _} -> {:ok, %{}}
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp unzip(archive, wanted) do
    with {:ok, %{size: size}} when size <= @archive_bytes <- File.stat(archive),
         {:ok, zip} <- File.read(archive),
         {:ok, entries} <- :zip.list_dir(zip) do
      sized =
        for {:zip_file, name, info, _comment, _offset, _compressed} <- entries,
            id = String.downcase(to_string(name)),
            id in wanted,
            do: {name, id, elem(info, 1)}

      {small, large} = Enum.split_with(sized, fn {_, _, size} -> size <= @max_file_bytes end)
      heavy = Map.new(large, fn {_, id, _} -> {id, :heavy} end)

      case :zip.unzip(zip, [:memory, file_list: Enum.map(small, &elem(&1, 0))]) do
        {:ok, files} ->
          Enum.reduce(files, heavy, fn {name, bytes}, acc ->
            case blob(bytes) do
              nil -> acc
              content -> Map.put(acc, String.downcase(to_string(name)), content)
            end
          end)

        _ ->
          heavy
      end
    else
      _ -> %{}
    end
  end

  # A blob as text, `:binary` or `:heavy`; nil for one to read again by path, whose
  # encoding Azure knows and these bytes do not. A byte-order mark names the encoding,
  # as UTF-16 text is full of NULs that would otherwise read as binary.
  defp blob(bytes) do
    case unicode(bytes) do
      {:ok, text} ->
        text(text)

      :error ->
        nil

      :none ->
        cond do
          String.contains?(bytes, <<0>>) -> :binary
          String.valid?(bytes) -> bytes
          true -> nil
        end
    end
  end

  defp unicode(<<0xFF, 0xFE, 0, 0, rest::binary>>), do: utf8(rest, {:utf32, :little})
  defp unicode(<<0, 0, 0xFE, 0xFF, rest::binary>>), do: utf8(rest, {:utf32, :big})
  defp unicode(<<0xFF, 0xFE, rest::binary>>), do: utf8(rest, {:utf16, :little})
  defp unicode(<<0xFE, 0xFF, rest::binary>>), do: utf8(rest, {:utf16, :big})
  defp unicode(_bytes), do: :none

  defp utf8(bytes, encoding) do
    case :unicode.characters_to_binary(bytes, encoding, :utf8) do
      text when is_binary(text) -> {:ok, text}
      _ -> :error
    end
  end

  # --- policies -----------------------------------------------------------------------

  # A pull request's checks as its reader wants them: `:needed` fails when the policies
  # cannot be read, `:while_open` only for an open pull request, and `:none` reads none.
  # Checks not read are not complete.
  defp checks(_project, _pr, _state, :none), do: {:ok, [], false}

  defp checks(project, pr, state, wanted) do
    case policy_checks(project, pr) do
      {:error, _} when wanted == :while_open and state != "open" -> {:ok, [], false}
      answer -> answer
    end
  end

  # The Build and Status evaluations, a page at a time up to the most the MC reads:
  # `{:ok, checks, complete?}`, not complete when the page at that ceiling was full.
  defp policy_checks(project, pr, skip \\ 0, acc \\ []) do
    number = Integer.to_string(pr["pullRequestId"])
    page = Integer.to_string(@policy_page)

    args =
      ["repos", "pr", "policy", "list", "--id", number] ++
        ["--top", page, "--skip", Integer.to_string(skip)]

    case az(project, args) do
      {:ok, rows} when is_list(rows) ->
        with {:ok, checks} <- evaluations(rows, pr) do
          acc = acc ++ checks

          cond do
            length(rows) < @policy_page -> {:ok, acc, true}
            skip + @policy_page >= @policy_max -> {:ok, acc, false}
            true -> policy_checks(project, pr, skip + @policy_page, acc)
          end
        end

      {:ok, _} ->
        unexpected()

      error ->
        error
    end
  end

  # One evaluation Azure answered in another shape fails the page, rather than the
  # checks passing without it.
  defp evaluations(rows, pr) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      case evaluation(row, pr) do
        :bad -> {:halt, unexpected()}
        nil -> {:cont, {:ok, acc}}
        check -> {:cont, {:ok, acc ++ [check]}}
      end
    end)
  end

  defp evaluation(
         %{"configuration" => %{"type" => %{"id" => type}} = config, "status" => status} = row,
         pr
       )
       when is_binary(type) and is_binary(status) do
    context = map(row["context"])
    settings = map(config["settings"])
    status = String.downcase(status)

    cond do
      String.downcase(type) not in [@build_policy, @status_policy] ->
        nil

      config["isEnabled"] == false or config["isDeleted"] == true ->
        nil

      # A draft does not queue its builds; one never queued is no check of it yet.
      pr["isDraft"] == true and status == "queued" and context["buildId"] == nil ->
        nil

      stale?(context, pr) and status in ~w(approved rejected broken) ->
        stale(config, settings, context)

      true ->
        check(config, settings, context, status)
    end
  end

  defp evaluation(_row, _pr), do: :bad

  # A build Azure says ran on another push than the head the pull request was read at.
  # A Status policy names no commit.
  defp stale?(context, pr) do
    head = commit_id(pr["lastMergeSourceCommit"])
    built = trimmed(context["lastMergeSourceCommitId"])

    context["buildIsNotCurrent"] == true or
      (is_binary(head) and is_binary(built) and String.downcase(head) != String.downcase(built))
  end

  defp stale(config, settings, context) do
    %{
      check(config, settings, context, "pending")
      | "description" => "Ran on an earlier push of this pull request."
    }
  end

  defp check(config, settings, context, status) do
    {status, description} =
      case status do
        "approved" ->
          {"success", nil}

        s when s in ["rejected", "broken"] ->
          {"failure", nil}

        "notapplicable" ->
          {"skipped", nil}

        "queued" ->
          expired? = context["isExpired"] == true
          blocking? = config["isBlocking"] == true

          cond do
            not expired? and settings["manualQueueOnly"] != true -> {"pending", nil}
            expired? -> {waiting(blocking?), "Expired. Queue it again on Azure DevOps."}
            true -> {waiting(blocking?), "Queue it on Azure DevOps."}
          end

        _ ->
          {"pending", nil}
      end

    %{
      "name" =>
        trimmed(settings["displayName"]) || trimmed(settings["defaultDisplayName"]) ||
          trimmed(context["buildDefinitionName"]) || trimmed(settings["statusName"]) ||
          trimmed(get_in(config, ["type", "displayName"])) || "Policy",
      "status" => status,
      "description" => description,
      "url" => build_url(config["url"], context["buildId"])
    }
  end

  # A build waiting on someone to queue it: required, it holds the pull request up.
  defp waiting(true), do: "action-required"
  defp waiting(false), do: "skipped"

  defp build_url(config_url, build) when is_binary(config_url) and is_integer(build) do
    case String.split(config_url, "/_apis/", parts: 2) do
      [base, _] -> "#{base}/_build/results?buildId=#{build}"
      _ -> nil
    end
  end

  defp build_url(_config_url, _build), do: nil

  # --- reading ------------------------------------------------------------------------

  # The organization, project and repository a read is bound to, from the project's host
  # and repository: its remote's, or the reference's `HalC2.PullRequests` relabelled a
  # checkout on the same host with.
  defp bind(project) do
    %{"host" => host, "repository" => repository} =
      Links.normalize(%{"host" => project.host, "repository" => project.repository})

    # A repository named without a project (`org/_git/repo`) is its project's own.
    place =
      case host == "dev.azure.com" && String.split(repository, "/") do
        [org, name, "_git", repo] -> [org, name, repo]
        [org, "_git", repo] -> [org, repo, repo]
        _ -> nil
      end

    case place && Enum.map(place, &URI.decode/1) do
      [org, name, repo] when org != "" and name != "" and repo != "" ->
        {:ok, Map.put(project, :azure, %{org: org, project: name, repository: repo})}

      _ ->
        {:error,
         {:failed,
          "#{project.repository} names no Azure DevOps organization, project and repository."}}
    end
  end

  # Pull request ids are unique to an organization, so the one Azure answers is checked
  # to be in the repository asked about before anything of it is used.
  # `:unplaced_ok` lets one that names no project or repository through, for a read that
  # can do without them; naming another repository is refused either way.
  defp pull_request(project, number, unplaced \\ :unplaced_refused) do
    case az(project, ["repos", "pr", "show", "--id", "#{number}"]) do
      {:ok, %{"pullRequestId" => ^number} = pr} ->
        repository = map(pr["repository"])
        at_project = trimmed(map(repository["project"])["name"])
        at_repo = trimmed(repository["name"])
        %{org: org, project: name, repository: repo} = project.azure

        agrees? = if unplaced == :unplaced_ok, do: &(&1 == nil or same?(&1, &2)), else: &same?/2

        if agrees?.(at_project, name) and agrees?.(at_repo, repo),
          do: {:ok, pr},
          else:
            {:error,
             {:not_found,
              "Pull request #{number} of #{org} is in #{at_project || "?"}/#{at_repo || "?"}, not #{name}/#{repo}."}}

      {:ok, _} ->
        unexpected()

      {:error, {reason, detail}} = error when reason not in @fatal ->
        if refusal?(detail),
          do:
            {:error,
             {:forbidden, "Azure DevOps refused access to pull request #{number}: #{detail}"}},
          else: error

      error ->
        error
    end
  end

  # What `az` says when this account may not read a pull request's repository or project,
  # as it gives no HTTP status: TF401019 and VS800075 (a repository or project that "does
  # not exist or you do not have permissions"), TF401027 (no Git read permission) and
  # TF50309 (insufficient permissions). Azure DevOps pull requests are never deleted, only
  # abandoned, so TF401180 ("the requested pull request was not found") is no refusal.
  defp refusal?(detail) when is_binary(detail),
    do: detail =~ ~r/\b(TF401019|TF401027|TF50309|VS800075)\b/

  defp refusal?(_detail), do: false

  defp same?(left, right) when is_binary(left) and is_binary(right),
    do: String.downcase(left) == String.downcase(right)

  defp same?(_left, _right), do: false

  defp item(pr) do
    case Hosts.azure_item(pr) do
      [item] -> {:ok, item}
      _ -> unexpected()
    end
  end

  # The project and repository the REST routes name, from the pull request's own read.
  defp location(pr) do
    repository = map(pr["repository"])
    project = map(repository["project"])

    with project when is_binary(project) <- trimmed(project["id"]) || trimmed(project["name"]),
         repo when is_binary(repo) <- trimmed(repository["id"]) || trimmed(repository["name"]) do
      {:ok, %{project: project, repository: repo}}
    else
      _ ->
        {:error, {:failed, "Azure DevOps did not say which repository holds this pull request."}}
    end
  end

  defp repo_route(location),
    do: ["project=#{location.project}", "repositoryId=#{location.repository}"]

  defp pull_route(location, number), do: repo_route(location) ++ ["pullRequestId=#{number}"]

  defp invoke(project, resource, route, query \\ [], opts \\ []) do
    args =
      ["devops", "invoke", "--area", "git", "--resource", resource] ++
        ["--api-version", @api, "--route-parameters" | route] ++
        if(query == [], do: [], else: ["--query-parameters" | query])

    az(project, args, opts)
  end

  defp az(project, args, opts \\ []) do
    args = args ++ organization(project) ++ ["--only-show-errors", "--output", "json"]

    case Cli.run("az", args, Keyword.merge([cd: project.root, timeout: @timeout], opts)) do
      {:ok, out, _} ->
        case out |> String.trim() |> JSON.decode() do
          {:ok, decoded} -> {:ok, decoded}
          _ -> {:ok, nil}
        end

      {:error, failure} ->
        {:error, said(failure)}
    end
  end

  # The organization named, not detected from the checkout, which may be another's.
  defp organization(project),
    do: ["--detect", "false", "--org", "https://dev.azure.com/#{URI.encode(project.azure.org)}"]

  # A rate limit says so, as TF400733 itself does not.
  defp said({:rate_limited, detail}), do: {:rate_limited, "Azure DevOps rate limit: #{detail}"}
  defp said(failure), do: failure

  defp unexpected, do: {:error, {:failed, "Azure DevOps answered in an unexpected shape."}}

  defp state(pr) do
    case String.downcase("#{pr["status"]}") do
      "completed" -> "merged"
      "abandoned" -> "closed"
      _ -> "open"
    end
  end

  defp commit_id(%{"commitId" => id}) when is_binary(id), do: trimmed(id)
  defp commit_id(_), do: nil

  defp blob_id(id) when is_binary(id), do: trimmed(String.downcase(id))
  defp blob_id(_), do: nil

  # A repository path as the patch names it: Azure's leading slash taken off.
  defp repo_path(path) when is_binary(path), do: path |> String.trim_leading("/") |> trimmed()
  defp repo_path(_), do: nil

  defp utc(nil), do: nil

  defp utc(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> DateTime.to_iso8601(at)
      _ -> nil
    end
  end

  # A remark's time as an instant to order by; `utc/1` wrote it.
  defp instant(text) do
    {:ok, at, _offset} = DateTime.from_iso8601(text)
    at
  end

  defp list(value) when is_list(value), do: value
  defp list(_), do: []

  defp map(%{} = value), do: value
  defp map(_), do: %{}

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp trimmed(_), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
