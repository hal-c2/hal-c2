defmodule HalC2.PullRequests.GitLab do
  @moduledoc """
  A GitLab merge request's detail (`pullRequests.detail`), checks
  (`pullRequests.checks`), conversation (`pullRequests.activity`) and diff
  (`pullRequests.diff`), read through `glab` in the project's checkout, in the shapes
  `HalC2.PullRequests.GitHub` answers them. The detail carries the checks, both from
  one read of the merge request. GitLab has no stacks. Its review threads are answered
  and resolved here (`reply/4`, `resolve/4`), and its state is changed (`action/5`);
  `HalC2.PullRequests.GitLabReview` sends a review.

  The merge request names its head pipeline. Its stages are read in one GraphQL query,
  and each job is a check named `stage / job`; a trigger job reads as its child
  pipeline. What GitLab does not return whole stays coarser: a stage whose jobs come
  back partial is one check with GitLab's stage state, and a pipeline whose stages
  cannot all be read is one "Pipeline" check, with a check per trigger job beside it
  when its trigger jobs fit in one page. A merge request without a pipeline has none.

  The stages are read after the merge request, so a push in between can make GraphQL's
  head pipeline another commit's. Its jobs are kept only while its commit is the head the
  merge request was read at; otherwise the checks are the pipeline the merge request
  named, as one "Pipeline" check.
  """

  alias HalC2.PullRequests.{GitHub, SeenCommit}
  alias HalC2.SourceControl.Cli

  @timeout 30_000
  @page 100
  @pages 10
  @diff_timeout 60_000

  @stages_query """
  query($fullPath: ID!, $iid: String!) {
    project(fullPath: $fullPath) {
      mergeRequest(iid: $iid) {
        headPipeline {
          sha
          path
          stages(first: 100) {
            nodes {
              name
              status
              detailedStatus { label detailsPath }
              jobs(first: 100) {
                nodes {
                  name status allowFailure retried webPath detailedStatus { label }
                  downstreamPipeline { status path }
                }
                pageInfo { hasNextPage }
              }
            }
            pageInfo { hasNextPage }
          }
        }
      }
    }
  }
  """

  @fingerprint_query """
  query($fullPath: ID!, $iid: String!) {
    project(fullPath: $fullPath) {
      mergeRequest(iid: $iid) {
        state updatedAt diffHeadSha detailedMergeStatus conflicts
        headPipeline {
          id status updatedAt
          jobs(first: 100, retried: false) { nodes { id status } pageInfo { hasNextPage } }
          downstream(first: 100) { nodes { id status } }
        }
      }
    }
  }
  """

  # What the merge request itself does not say: its line counts, its source branch's
  # project and whether the viewer may remove that branch, and the server's version.
  @facts_query """
  query($fullPath: ID!, $iid: String!) {
    metadata { version }
    project(fullPath: $fullPath) {
      mergeRequest(iid: $iid) {
        diffStatsSummary { additions deletions }
        sourceProject { fullPath }
        userPermissions { removeSourceBranch }
      }
    }
  }
  """

  @file_stats_query """
  query($fullPath: ID!, $iid: String!) {
    project(fullPath: $fullPath) {
      mergeRequest(iid: $iid) {
        diffStats { path additions deletions }
        diffStatsSummary { additions deletions }
      }
    }
  }
  """

  # A page of notes with their reactions, and the merge request's own. GitLab gives the
  # first hundred of each.
  @reactions_query """
  query($fullPath: ID!, $iid: String!, $after: String) {
    currentUser { username }
    project(fullPath: $fullPath) {
      mergeRequest(iid: $iid) {
        awardEmoji { nodes { name user { username } } pageInfo { hasNextPage } }
        notes(first: 100, after: $after) {
          nodes { id author { username bot } awardEmoji { nodes { name user { username } } pageInfo { hasNextPage } } }
          pageInfo { hasNextPage endCursor }
        }
      }
    }
  }
  """

  # GitLab's names for the reactions a client draws; it takes any emoji, the rest unshown.
  @reactions [
    {"thumbs-up", "thumbsup"},
    {"thumbs-down", "thumbsdown"},
    {"laugh", "laughing"},
    {"hooray", "tada"},
    {"confused", "confused"},
    {"heart", "heart"},
    {"rocket", "rocket"},
    {"eyes", "eyes"}
  ]

  # GitLab says who may merge, and nothing of who may do the rest: that is offered, and
  # refused by GitLab itself.
  @merger_actions ~w(merge update-branch enable-auto-merge disable-auto-merge)
  @anyones_actions ~w(ready draft close reopen)

  # What GitLab reads as a draft at the start of a title, and what older ones did.
  @draft ~r/\A\s*(?:(?:\[(?:draft|wip)\]|\(draft\)|(?:draft|wip):)\s*)+/i

  # The first GitLab with `mergeRequestRequestChanges`, on every tier.
  @requests_changes {18, 9}

  @doc "`project`'s merge request `number`: its state and checks (`PullRequestChecks`)."
  def checks(project, number) do
    with {:ok, mr} <- merge_request(project, number) do
      {:ok, %{"state" => state(mr), "checks" => pipeline_checks(project, number, mr)}}
    end
  end

  @doc """
  What GitLab can do here, as `PullRequestCapabilities`: the merge request is read,
  with its checks, conversation and diff, and its viewed marks kept in this
  environment; its state is changed (`action/5`), where a branch is brought up to date by
  a rebase alone; it is reacted to with an award emoji; it is reviewed with `verdicts`,
  the ones its server takes (`detail/2` says which), and its threads are answered and
  resolved.
  """
  def capabilities(verdicts \\ ["comment", "approve"]),
    do: %{
      "diff" => true,
      "comment" => false,
      "reactions" => true,
      "actions" => @merger_actions ++ @anyones_actions,
      "deleteBranch" => true,
      "mergeMethods" => ["merge", "squash"],
      "updateMethods" => ["rebase"],
      "search" => true,
      "viewedFiles" => "environment",
      "review" => %{
        "inlineComment" => true,
        "rangeComment" => true,
        "reply" => true,
        "resolve" => true,
        "verdicts" => verdicts
      },
      "reviewers" => %{"request" => false, "listCandidates" => false}
    }

  @doc """
  `project`'s merge request `number` in `PullRequestDetail`'s host fields, its checks
  read from the same answer: `{:ok, detail, merge_request}`. Its line counts, whether its
  server takes a request for changes and whether its project squashes are read beside it;
  where they cannot be, the counts are 0, changes cannot be requested and a squash is not
  offered. GitLab itself refuses a viewer who may not approve or resolve.
  """
  def detail(project, number) do
    [facts, squash, detail] =
      Task.await_many(
        [
          Task.async(fn -> facts(project, number) end),
          Task.async(fn -> squash_option(project) end),
          # Counting how far the target moved on is a walk of both branches, so a watch
          # (`summary/2`) does not ask for it.
          Task.async(fn ->
            read_detail(project, number, "&include_diverged_commits_count=true")
          end)
        ],
        :infinity
      )

    with {:ok, detail, mr} <- detail do
      {verdicts, facts} = Map.pop!(facts, "verdicts")
      {removable?, facts} = Map.pop!(facts, "removable")
      delete = if removable? and detail["state"] != "open", do: true

      {:ok,
       detail
       |> Map.merge(facts)
       |> Map.update!("viewerPermissions", &put_present(&1, "deleteBranch", delete))
       |> Map.update!("mergeCapabilities", &by_squash_option(&1, squash))
       |> put_in(["viewerPermissions", "verdicts"], verdicts), mr}
    end
  end

  # The project's `squash_option` (https://docs.gitlab.com/api/projects/), nil when it
  # cannot be read. Its `merge_method` is how GitLab itself merges, by whichever name.
  defp squash_option(project) do
    case get(project, "projects/#{encode(project.repository)}?license=false") do
      {:ok, %{"squash_option" => option}} -> down(option)
      _ -> nil
    end
  end

  defp by_squash_option(can, "always"), do: %{can | "merge" => false}
  defp by_squash_option(can, option) when option in ["default_on", "default_off"], do: can
  defp by_squash_option(can, _never_or_unknown), do: %{can | "squash" => false}

  defp facts(project, number) do
    data =
      case graphql(project, @facts_query, number) do
        {:ok, %{"data" => %{} = data}} -> data
        _ -> %{}
      end

    mr = data["project"]["mergeRequest"]
    stats = mr["diffStatsSummary"] || %{}

    %{
      "additions" => tally(stats["additions"]),
      "deletions" => tally(stats["deletions"]),
      "verdicts" =>
        if(version(get_in(data, ["metadata", "version"])) >= @requests_changes,
          do: ["comment", "approve", "request-changes"],
          else: ["comment", "approve"]
        ),
      # GitLab says no once the branch is gone, is protected or has moved on.
      "removable" => mr["userPermissions"]["removeSourceBranch"] == true
    }
    |> put_present("headRepositoryNameWithOwner", mr["sourceProject"]["fullPath"])
  end

  # `18.9.0-ee` as `{18, 9}`; one that cannot be read is older than any.
  defp version(text) do
    case is_binary(text) && Regex.run(~r/^(\d+)\.(\d+)/, text, capture: :all_but_first) do
      [major, minor] -> {String.to_integer(major), String.to_integer(minor)}
      _ -> {0, 0}
    end
  end

  defp tally(n) when is_integer(n) and n >= 0, do: n
  defp tally(_), do: 0

  defp read_detail(project, number, more \\ "") do
    with {:ok, mr} <- merge_request(project, number, "?with_labels_details=true" <> more) do
      merge? = state(mr) == "open" and get_in(mr, ["user", "can_merge"]) == true
      behind = mr["diverged_commits_count"]
      auto? = auto_merge?(mr)

      detail =
        %{
          "number" => number,
          "title" => mr["title"],
          "body" => mr["description"] || "",
          "url" => mr["web_url"],
          "author" => actor(mr["author"]),
          "state" => state(mr),
          "isDraft" => draft?(mr),
          "mergeability" => mergeability(mr),
          "additions" => 0,
          "deletions" => 0,
          "changedFiles" => count(mr["changes_count"]),
          "headBranch" => mr["source_branch"],
          "baseBranch" => mr["target_branch"],
          "createdAt" => mr["created_at"],
          "updatedAt" => mr["updated_at"],
          "mergedAt" => trimmed(mr["merged_at"]),
          "closedAt" => trimmed(mr["closed_at"]),
          "reviewers" => for(r <- mr["reviewers"] || [], a = actor(r), do: a),
          "labels" =>
            for(
              %{} = l <- mr["labels"] || [],
              name = trimmed(l["name"]),
              do: %{"name" => name, "color" => trimmed(l["color"])}
            ),
          "checks" => pipeline_checks(project, number, mr),
          "mergeCapabilities" => %{"merge" => merge?, "squash" => merge?, "rebase" => false},
          "viewerPermissions" => %{
            "actions" => if(merge?, do: @merger_actions, else: []) ++ @anyones_actions,
            "updateMethods" => if(merge?, do: ["rebase"], else: []),
            "comment" => false,
            "resolve" => true,
            "verdicts" => ["comment", "approve"],
            "requestReviewers" => false
          },
          "baseComparison" =>
            cond do
              not is_integer(behind) -> "unknown"
              behind > 0 -> "behind"
              true -> "up-to-date"
            end
        }
        |> put_present("headSha", trimmed(mr["sha"]))
        |> put_present("behindBy", if(is_integer(behind), do: behind))
        |> put_present("autoMergeEnabled", auto?)
        |> put_present(
          "autoMergeMethod",
          if(auto? == true and mr["squash_on_merge"] == true, do: "squash")
        )

      {:ok, detail, mr}
    end
  end

  @doc """
  `project`'s merge request `number` as the summary a watch reads
  (`HalC2.PullRequests.summaries/1`), from `detail/2`'s reads but its line counts: its
  state, branches, head and checks state. `{:error, {:forbidden, message}}` when GitLab
  refused this account the merge request: a 403, or a 404 for its project, which GitLab
  answers for one the token cannot see as for one that is gone. A 401 (the sign-in) and
  a 404 for the merge request alone are other failures, `{:error, reason}`.
  """
  def summary(project, number) do
    case read_detail(project, number) do
      {:ok, detail, mr} ->
        statuses = Enum.map(detail["checks"], & &1["status"])

        failed =
          for %{"status" => "failure"} = check <- detail["checks"],
              do: %{"name" => check["name"], "url" => check["url"]}

        detail
        |> Map.take(
          ~w(number title url author headBranch baseBranch state isDraft updatedAt mergedAt closedAt mergeability headSha)
        )
        |> Map.merge(%{
          "checksState" =>
            cond do
              "failure" in statuses -> "failing"
              "pending" in statuses -> "pending"
              "success" in statuses -> "passing"
              true -> nil
            end,
          "mergeQueue" => nil,
          "mergeQueueRemoval" => nil
        })
        |> then(
          &if(failed == [], do: &1, else: Map.put(&1, "failedChecks", Enum.take(failed, 10)))
        )
        |> put_present("needsRebase", needs_rebase(mr))
        |> HalC2.Projection.PullRequests.with_running(statuses)

      {:error, {reason, said}} ->
        if refused?(reason, said),
          do: {:error, {:forbidden, "#{project.repository}!#{number}: #{said}"}},
          else: {:error, reason}
    end
  end

  @doc """
  What one query says of all `summary/2` reads: equal answers mean it would answer the
  same again. nil when GitLab did not say it whole (an older server without a field, more
  jobs than a page).
  """
  def fingerprint(project, number) do
    with {:ok,
          %{"data" => %{"project" => %{"mergeRequest" => %{"diffHeadSha" => head} = mr}}} = said}
         when is_binary(head) <- graphql(project, @fingerprint_query, number),
         true <- said["errors"] in [nil, []],
         false <- get_in(mr, ["headPipeline", "jobs", "pageInfo", "hasNextPage"]) == true do
      mr
    else
      _ -> nil
    end
  end

  # glab prints GitLab's own message and status, `glab: 403 Forbidden (HTTP 403)` or
  # `glab: 404 Project Not Found (HTTP 404)`; a rate limit or the sign-in is classed
  # apart first (`HalC2.SourceControl.Cli.classify/2`).
  defp refused?(reason, said) when reason in [:failed, :not_found] and is_binary(said),
    do: said =~ ~r/\(HTTP 403\)|\b403 Forbidden\b|\bProject Not Found\b/i

  defp refused?(_reason, _said), do: false

  @doc """
  `project`'s merge request `number` as `PullRequestActivity`: its conversation from
  its discussions, each one on a line or file of the diff a `reviewThreads` entry as
  well and each resolvable one on the merge request itself an `overviewThreads` entry
  (`path` nil), and its commits. A thread is outdated when its position is not on the
  merge request's current diff. System notes (a push, a label) are no remarks and are
  left out. A discussions or commits read that fails for any reason but the sign-in,
  `glab` or a rate limit leaves that part empty, the conversation marked truncated,
  rather than failing the rest; so does either read stopping at its bound. Without the
  merge request's own read no thread is outdated and nothing links back to it. The
  reactions are read a page of notes at a time; what they could not be read of has no
  `"reactions"`. The same question says which accounts are bots (`"isBot"`), which the
  discussions do not.
  """
  def activity(project, number) do
    path = path(project, number)

    [mr, discussions, commits, reactions] =
      Task.await_many(
        [
          Task.async(fn -> merge_request(project, number) end),
          Task.async(fn -> pages(project, path <> "/discussions") end),
          Task.async(fn -> pages(project, path <> "/commits") end),
          Task.async(fn -> reactions(project, number) end)
        ],
        :infinity
      )

    with {:ok, mr} <- known(mr, discussions),
         {:ok, discussions, whole?} <- partial(discussions),
         {:ok, commits, commits_whole?} <- partial(commits) do
      url = &note_url(mr["web_url"], &1)
      refs = diff_refs(mr)
      actor = &actor(&1, reactions[:bots])

      threads =
        for d <- discussions, t = thread(d, url, refs, reactions), into: %{}, do: {d["id"], t}

      comments =
        for d <- discussions, {note, at} <- Enum.with_index(notes(d)) do
          thread = threads[d["id"]]

          %{
            "id" => "#{note["id"]}",
            "kind" => if(remark?(thread, at), do: "review-comment", else: "issue-comment"),
            "author" => actor.(note["author"]),
            "body" => note["body"] || "",
            "createdAt" => note["created_at"],
            "url" => url.(note),
            "path" => thread && thread["path"],
            "reviewState" => nil
          }
          |> put_present("reactions", reactions[note["id"]])
        end
        |> Enum.sort_by(& &1["createdAt"])

      {:ok,
       %{
         "author" => actor.(mr["author"]),
         "reviewers" => for(r <- mr["reviewers"] || [], a = actor.(r), do: a),
         "comments" => comments,
         "commentCount" => length(comments),
         "commentsTruncated" => not (whole? and commits_whole?),
         "reviewThreads" => for(d <- discussions, t = threads[d["id"]], t["path"], do: t),
         "overviewThreads" =>
           for(d <- discussions, t = threads[d["id"]], t["path"] == nil, do: t),
         # GitLab lists them newest first.
         "commits" => commits |> Enum.reverse() |> Enum.flat_map(&commit/1)
       }
       |> put_present("reactions", reactions[:own])}
    end
  end

  # The reactions of the merge request (`:own`) and of its notes, by a note's id, and the
  # names of the bots who wrote any (`:bots`, by GitLab's own mark on the account): one
  # question for each hundred notes, the first thousand at most. An unanswered one leaves
  # its notes out, and so does a list of reactions that goes on: neither its counts nor
  # the viewer's own are known.
  defp reactions(project, number) do
    Enum.reduce_while(1..@pages, {%{bots: MapSet.new()}, []}, fn _page, {read, cursor} ->
      with {:ok, %{"data" => %{"project" => %{"mergeRequest" => %{} = mr}} = data}} <-
             graphql(project, @reactions_query, number, cursor),
           %{"nodes" => notes} when is_list(notes) <- mr["notes"] do
        viewer = get_in(data, ["currentUser", "username"])
        bots = for %{"author" => %{"bot" => true} = bot} <- notes, do: down(bot["username"])
        read = Map.update!(read, :bots, &MapSet.union(&1, MapSet.new(bots)))
        named = [{:own, mr} | Enum.map(notes, &{note_id(&1["id"]), &1})]

        read =
          for {id, %{"awardEmoji" => %{"nodes" => awards, "pageInfo" => page}}}
              when is_list(awards) <- named,
              match?(%{"hasNextPage" => false}, page),
              into: read,
              do: {id, reacted(awards, viewer)}

        case mr["notes"]["pageInfo"] do
          %{"hasNextPage" => true, "endCursor" => next} when is_binary(next) ->
            {:cont, {read, ["-f", "after=" <> next]}}

          _ ->
            {:halt, {read, nil}}
        end
      else
        _ -> {:halt, {read, nil}}
      end
    end)
    |> elem(0)
  end

  # GraphQL names a note `gid://gitlab/DiffNote/12`, REST 12.
  defp note_id(id) when is_binary(id) do
    case id |> String.split("/") |> List.last() |> Integer.parse() do
      {id, ""} -> id
      _ -> nil
    end
  end

  defp note_id(_id), do: nil

  defp reacted(awards, viewer) do
    by_name = Enum.group_by(awards, &down(&1["name"]), &get_in(&1, ["user", "username"]))

    for {content, name} <- @reactions, names = by_name[name] do
      {own, others} = Enum.split_with(names, &(&1 != nil and down(&1) == down(viewer)))

      %{
        "content" => content,
        "count" => length(names),
        "actors" => Enum.reject(others, &is_nil/1),
        "viewerHasReacted" => own != []
      }
    end
  end

  defp down(text) when is_binary(text), do: String.downcase(text)
  defp down(_), do: nil

  # A note of a review: any on the diff, and what opens an unresolved thread on the merge
  # request itself, whose replies are plain remarks.
  defp remark?(nil, _at), do: false
  defp remark?(%{"path" => nil} = thread, at), do: at == 0 and not thread["isResolved"]
  defp remark?(_thread, _at), do: true

  # The merge request, or nothing of it (`%{}`) when only its own read failed.
  defp known({:error, {reason, _}} = error, _discussions)
       when reason in [:missing, :unauthenticated, :rate_limited],
       do: error

  defp known({:error, _}, {:ok, _, _}), do: {:ok, %{}}
  defp known(mr, _discussions), do: mr

  # The sign-in, `glab` itself or a rate limit fail the whole read; anything else leaves
  # a conversation that is not whole.
  defp partial({:error, {reason, _}} = error)
       when reason in [:missing, :unauthenticated, :rate_limited],
       do: error

  defp partial({:error, _}), do: {:ok, [], false}
  defp partial(read), do: read

  # A discussion's remarks: its notes but the system's, each with an id and a time.
  defp notes(%{"notes" => notes}) when is_list(notes),
    do:
      for(
        %{"id" => id} = note when is_integer(id) <- notes,
        note["system"] != true,
        is_binary(trimmed(note["created_at"])),
        do: note
      )

  defp notes(_discussion), do: []

  # A discussion on the diff, at a line or on a whole file or image (`line` nil), as a
  # `PullRequestReviewThread`; one on the merge request itself that can be resolved, the
  # same with no `path`; nil for a plain remark.
  defp thread(%{"id" => id} = discussion, url, refs, reactions) when is_binary(id) do
    notes = notes(discussion)
    position = with [%{"position" => %{} = position} | _] <- notes, do: position, else: (_ -> %{})
    path = trimmed(position["new_path"]) || trimmed(position["old_path"])
    resolvable = Enum.filter(notes, &(&1["resolvable"] == true))

    if path || resolvable != [] do
      new_line = line(position["new_line"])
      old_line = line(position["old_line"])

      %{
        "id" => id,
        "path" => path,
        "line" => new_line || old_line,
        "side" => if(new_line == nil and old_line != nil, do: "left", else: "right"),
        "isResolved" => resolvable != [] and Enum.all?(resolvable, &(&1["resolved"] == true)),
        "isOutdated" => path != nil and outdated?(diff_refs(%{"diff_refs" => position}), refs),
        "comments" =>
          for note <- notes do
            %{
              "id" => "#{note["id"]}",
              "author" => actor(note["author"], reactions[:bots]),
              "body" => note["body"] || "",
              "createdAt" => note["created_at"],
              "url" => url.(note)
            }
            |> put_present("reactions", reactions[note["id"]])
          end
      }
    end
  end

  defp thread(_discussion, _url, _refs, _reactions), do: nil

  # GitLab moves a thread's position along with each push that leaves its line alone, so
  # one still on other revisions is on code that has changed (`Position#diff_refs`).
  defp outdated?(position, refs), do: position != nil and refs != nil and position != refs

  @doc """
  The revisions `mr`'s diff is drawn from, `%{base:, start:, head:}`, or nil when GitLab
  reports none.
  """
  def diff_refs(%{"diff_refs" => %{} = refs}) do
    with base when is_binary(base) <- trimmed(refs["base_sha"]),
         start when is_binary(start) <- trimmed(refs["start_sha"]),
         head when is_binary(head) <- trimmed(refs["head_sha"]) do
      %{base: base, start: start, head: head}
    else
      _ -> nil
    end
  end

  def diff_refs(_mr), do: nil

  defp line(n) when is_integer(n) and n > 0, do: n
  defp line(_), do: nil

  defp note_url(web_url, note) do
    if base = trimmed(web_url), do: "#{base}#note_#{note["id"]}"
  end

  # GitLab names a commit's author but not their account.
  defp commit(c) do
    with oid when is_binary(oid) <- trimmed(c["id"]),
         date when is_binary(date) <- trimmed(c["committed_date"]) do
      name = trimmed(c["author_name"])

      [
        %{
          "oid" => oid,
          "messageHeadline" => c["title"] || "",
          "committedDate" => date,
          "authors" =>
            if(name, do: [%{"login" => name, "name" => name, "avatarUrl" => nil}], else: [])
        }
      ]
    else
      _ -> []
    end
  end

  # A listing read a page of a hundred at a time, ten pages at most: `{:ok, rows,
  # whole?}`, `whole?` false when it stopped at that bound.
  defp pages(project, path) do
    Enum.reduce_while(1..@pages, {:ok, []}, fn page, {:ok, acc} ->
      case glab(project, ["api", "#{path}?per_page=#{@page}&page=#{page}"]) do
        {:ok, rows} when is_list(rows) and length(rows) < @page ->
          {:halt, {:ok, acc ++ rows, true}}

        {:ok, rows} when is_list(rows) ->
          {:cont, {:ok, acc ++ rows}}

        {:ok, _} ->
          {:halt, unexpected()}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, rows, false}
      done -> done
    end
  end

  @doc """
  `PullRequestDiffResult`: a page of a hundred of the merge request's changed files (or
  of one of its commits') as a unified patch, the cursor being the page number, as
  `GitHub.diff/3` pages its files API. GitLab gives each file's hunks without the
  `diff --git` header, so the headers are written here. A file whose hunks GitLab
  withheld (too large, or collapsed) marks the page truncated, its line counts then read
  apart into `omittedFileStats`. GitLab before 18.4 does not say which those are, so an
  empty new, deleted, renamed or mode-changed file is told by its counts, and marks the
  page truncated when they cannot be read. A commit must be one of the merge request's.

  GitLab before 15.7 has no paged listing, so there the whole of its changes is one page,
  truncated when GitLab says it left files out (`overflow`).
  """
  def diff(project, number, cursor, commit) do
    page = cursor && Regex.match?(~r/^[1-9][0-9]{0,6}$/, cursor) && String.to_integer(cursor)

    cond do
      commit != nil and not sha?(commit) ->
        not_a_sha()

      cursor != nil and not is_integer(page) ->
        {:error, {:failed, "The diff cursor was not one this pull request handed out."}}

      true ->
        diff_page(project, number, page || 1, commit)
    end
  end

  defp sha?(value), do: is_binary(value) and Regex.match?(~r/^[0-9a-f]{7,64}$/i, value)
  defp not_a_sha, do: {:error, {:failed, "The named commit was not a commit sha."}}

  defp diff_page(project, number, page, commit) do
    repository = "projects/#{encode(project.repository)}"
    merge_request = "#{repository}/merge_requests/#{number}"

    path =
      if commit,
        do: "#{repository}/repository/commits/#{commit}/diff",
        else: "#{merge_request}/diffs"

    # The commit is read beside the merge request's commits, which it must be among.
    [read, member] =
      Task.await_many(
        [
          Task.async(fn ->
            changed_files(project, path, page, if(commit == nil and page == 1, do: merge_request))
          end),
          Task.async(fn -> commit && member(project, number, commit) end)
        ],
        :infinity
      )

    case member || read do
      {:ok, files, more} ->
        files = for %{"new_path" => p} = file when is_binary(p) <- files, do: file
        sections = for file <- files, do: {file["new_path"], file_patch(file)}
        empty = for {path, {_, left_out}} when left_out != false <- sections, do: {path, left_out}

        {omitted, cut_short?} =
          if commit,
            do: {[], commit_cut_short?(project, commit, files, empty, page == 1 and more == nil)},
            else: left_out(project, number, empty)

        {:ok,
         %{
           "patch" => Enum.map_join(sections, fn {_, {patch, _}} -> patch end),
           "truncated" => cut_short? or more == :left_out,
           "nextCursor" => if(more == :next, do: "#{page + 1}")
         }
         |> put_present("omittedFileStats", if(omitted != [], do: omitted))}

      {:error, {:too_large, _}} ->
        {:error, {:failed, "Page #{page} of the changed files was too large to read."}}

      error ->
        error
    end
  end

  # A page of changed files, `{:ok, files, more}`: `more` is `:next` with another page to
  # ask for, `:left_out` when GitLab dropped files it will not list, else nil. `whole` is
  # the merge request to ask for all its changes where the listing does not exist.
  defp changed_files(project, path, page, whole) do
    case glab(project, ["api", "#{path}?per_page=#{@page}&page=#{page}"], timeout: @diff_timeout) do
      {:ok, files} when is_list(files) ->
        {:ok, files, if(length(files) >= @page, do: :next)}

      {:ok, _} ->
        unexpected()

      {:error, {:not_found, _}} = missing when whole != nil ->
        # A merge request that is not there has neither, and the first answer says so.
        case glab(project, ["api", whole <> "/changes?access_raw_diffs=true"],
               timeout: @diff_timeout
             ) do
          {:ok, %{"changes" => files} = all} when is_list(files) ->
            {:ok, files, if(all["overflow"] == true, do: :left_out)}

          {:ok, _} ->
            unexpected()

          {:error, {:not_found, _}} ->
            missing

          error ->
            error
        end

      error ->
        error
    end
  end

  # Of the page's files without hunks, those GitLab left out with its own counts of their
  # lines, and whether any was or may have been. `{path, :unsure}` was if it has lines.
  defp left_out(_project, _number, []), do: {[], false}

  defp left_out(project, number, empty) do
    counts = file_counts(project, number)

    omitted =
      for {path, left_out} <- empty,
          {added, deleted} = count <- List.wrap(counts[path]),
          left_out == true or count != {0, 0},
          do: %{"path" => path, "additions" => added, "deletions" => deleted}

    unsaid? = fn {path, left_out} -> left_out == true or not is_map_key(counts, path) end
    {omitted, omitted != [] or Enum.any?(empty, unsaid?)}
  end

  defp file_counts(project, number) do
    case file_lines(project, number) do
      {:ok, files, _total} -> Map.new(files, fn {path, a, d} -> {path, {a, d}} end)
      _ -> %{}
    end
  end

  @doc "The lines each changed file adds and removes, as `HalC2.PullRequests.GitHub.file_lines/1`."
  def file_lines(project, number) do
    with {:ok, answer} <- graphql(project, @file_stats_query, number) do
      case get_in(answer, ["data", "project", "mergeRequest"]) do
        %{"diffStats" => stats} = read when is_list(stats) ->
          files =
            for %{"path" => path, "additions" => added, "deletions" => deleted}
                when is_integer(added) and is_integer(deleted) <- stats,
                do: {path, added, deleted}

          total = read["diffStatsSummary"] || %{}
          {:ok, files, {total["additions"], total["deletions"]}}

        _ ->
          unexpected()
      end
    end
  end

  # Whether GitLab left out lines of a commit. It counts a commit's lines only over all its
  # files, so an unsure one was left out when the hunks shown do not add up to that, which
  # only a commit whose files are all on this page (`whole?`) can tell.
  defp commit_cut_short?(project, commit, files, empty, whole?) do
    cond do
      Enum.any?(empty, &match?({_, true}, &1)) -> true
      empty == [] -> false
      not whole? -> true
      true -> commit_counts(project, commit) != shown(files)
    end
  end

  defp commit_counts(project, commit) do
    case get(project, "projects/#{encode(project.repository)}/repository/commits/#{commit}") do
      {:ok, %{"stats" => %{"additions" => added, "deletions" => deleted}}} -> {added, deleted}
      _ -> nil
    end
  end

  # The lines the files' hunks add and delete.
  defp shown(files) do
    lines = Enum.flat_map(files, &String.split(&1["diff"] || "", "\n"))
    {Enum.count(lines, &match?("+" <> _, &1)), Enum.count(lines, &match?("-" <> _, &1))}
  end

  @doc """
  The hunks GitLab shows for `path` in the merge request's diff, `""` where it shows none
  (a file it withheld, or one not among the first thousand).
  """
  def hunks(project, number, path) do
    merge_request = path(project, number)

    with {:ok, file} <-
           changed_file(
             project,
             merge_request <> "/diffs",
             merge_request,
             &(&1["new_path"] == path)
           ),
         do: {:ok, file["diff"] || ""}
  end

  # The first file `match?` takes of those listed at `path`, a thousand at most, `%{}`
  # when it takes none. `whole` as for `changed_files/4`.
  defp changed_file(project, path, whole, match?) do
    Enum.reduce_while(1..@pages, {:ok, %{}}, fn page, none ->
      case changed_files(project, path, page, if(page == 1, do: whole)) do
        {:ok, files, more} ->
          file = Enum.find(files, &(is_map(&1) and match?.(&1)))

          cond do
            file -> {:halt, {:ok, file}}
            more == :next -> {:cont, none}
            true -> {:halt, none}
          end

        error ->
          {:halt, error}
      end
    end)
  end

  @doc """
  Both sides of one file of the merge request (or of one of its commits), as
  `GitHub.file_contents/2`: only of a file it changes, under the names GitLab lists. A
  commit is compared with its first parent, so of one without any only a file it adds can
  be read.
  """
  def file_contents(project, number, input) do
    commit = input["commit"]

    if commit == nil or sha?(commit),
      do: file_contents(project, number, commit, input),
      else: not_a_sha()
  end

  defp file_contents(project, number, commit, input) do
    merge_request = path(project, number)
    named = "projects/#{encode(project.repository)}/repository/commits/#{commit}"

    {listing, whole} =
      if commit, do: {named <> "/diff", nil}, else: {merge_request <> "/diffs", merge_request}

    [member, file, revisions] =
      together([
        fn -> commit && member(project, number, commit) end,
        fn -> changed_file(project, listing, whole, &sides_of?(&1, input)) end,
        fn -> get(project, if(commit, do: named, else: merge_request)) end
      ])

    with nil <- member,
         {:ok, %{"new_path" => _}} <- file,
         {:ok, %{} = revisions} <- revisions,
         {:ok, base, head} <- sides(revisions, number, commit, input["changeType"]) do
      [old, new] =
        together([
          fn ->
            if input["changeType"] == "new",
              do: {:ok, ""},
              else: raw_file(project, base, input["oldPath"])
          end,
          fn ->
            if input["changeType"] == "deleted",
              do: {:ok, ""},
              else: raw_file(project, head, input["newPath"])
          end
        ])

      with {:ok, old} <- old,
           {:ok, new} <- new,
           do: {:ok, %{"oldContents" => old, "newContents" => new}}
    else
      {:ok, none} when none == %{} -> {:error, {:not_found, "The file was not found."}}
      {:ok, _} -> unexpected()
      error -> error
    end
  end

  # The side a change type leaves empty is never read, so it need not match.
  defp sides_of?(file, input) do
    (input["changeType"] == "deleted" or file["new_path"] == input["newPath"]) and
      (input["changeType"] == "new" or file["old_path"] == input["oldPath"])
  end

  defp sides(merge_request, number, nil, _type) do
    case diff_refs(merge_request) do
      %{base: base, head: head} ->
        {:ok, base, head}

      nil ->
        {:error,
         {:failed, "Merge request !#{number} reported no usable base and head revisions."}}
    end
  end

  defp sides(read, _number, commit, type) do
    case read["parent_ids"] do
      [parent | _] when is_binary(parent) -> {:ok, parent, commit}
      _ when type == "new" -> {:ok, nil, commit}
      _ -> {:error, {:failed, "Commit #{commit} reported no parent revision."}}
    end
  end

  defp raw_file(project, revision, path) do
    file = "projects/#{encode(project.repository)}/repository/files/#{encode(path)}/raw"
    args = ["api", "#{file}?ref=#{encode(revision)}"]
    opts = [cd: project.root, host: project.host, timeout: @diff_timeout]

    case Cli.run("glab", args, opts) do
      {:ok, text, _} -> GitHub.expandable(text, path)
      {:error, {:too_large, _}} -> GitHub.oversized(path)
      error -> error
    end
  end

  defp together(reads), do: reads |> Enum.map(&Task.async/1) |> Task.await_many(:infinity)

  # nil when `commit` is one of the merge request's. Its newest thousand are listed; past
  # those GitLab is asked which merge requests hold the commit. It names one for the commit
  # it was merged or squashed into too, which is not one of its own.
  defp member(project, number, commit) do
    sha = String.downcase(commit)
    named? = &(is_binary(&1) and String.starts_with?(&1, sha))
    stranger = {:error, {:failed, "The named commit is not one of this merge request's."}}
    holding = "projects/#{encode(project.repository)}/repository/commits/#{sha}/merge_requests"

    holds? = fn row ->
      row["iid"] == number and not named?.(row["merge_commit_sha"]) and
        not named?.(row["squash_commit_sha"])
    end

    with {:ok, commits, whole?} <- pages(project, path(project, number) <> "/commits") do
      cond do
        Enum.any?(commits, &named?.(&1["id"])) -> nil
        whole? -> stranger
        true -> project |> pages(holding) |> held(holds?, stranger)
      end
    end
  end

  defp held({:ok, rows, _whole?}, holds?, stranger),
    do: if(Enum.any?(rows, holds?), do: nil, else: stranger)

  defp held({:error, {:not_found, _}}, _holds?, stranger), do: stranger
  defp held(error, _holds?, _stranger), do: error

  # A file's section, and whether GitLab withheld its hunks (`:unsure` where only its line
  # counts can tell). A binary file comes as git's own notice ("Binary files a/x and b/x
  # differ"), which stands in place of the `---`/`+++` lines as in git's patch. Before
  # GitLab 18.4 a withheld file has no `too_large` or `collapsed` keys, only an empty diff:
  # one a new, deleted or renamed file or a changed mode may have of itself.
  defp file_patch(file) do
    path = file["new_path"]
    old = trimmed(file["old_path"]) || path
    hunks = file["diff"] || ""
    added? = file["new_file"] == true
    deleted? = file["deleted_file"] == true
    {a_mode, b_mode} = {mode(file["a_mode"]), mode(file["b_mode"])}
    quote = &GitHub.quote_path/1
    binary? = String.starts_with?(hunks, "Binary files ")
    renamed? = file["renamed_file"] == true

    header =
      ["diff --git #{quote.("a/" <> old)} #{quote.("b/" <> path)}"] ++
        cond do
          added? -> ["new file mode #{b_mode}"]
          deleted? -> ["deleted file mode #{a_mode}"]
          a_mode != b_mode -> ["old mode #{a_mode}", "new mode #{b_mode}"]
          true -> []
        end ++
        if(renamed?, do: ["rename from #{quote.(old)}", "rename to #{quote.(path)}"], else: []) ++
        if(binary?,
          do: [],
          else: [
            "--- " <> if(added?, do: "/dev/null", else: quote.("a/" <> old)),
            "+++ " <> if(deleted?, do: "/dev/null", else: quote.("b/" <> path))
          ]
        )

    body = if hunks == "" or String.ends_with?(hunks, "\n"), do: hunks, else: hunks <> "\n"

    left_out =
      cond do
        hunks != "" -> false
        file["too_large"] == true or file["collapsed"] == true -> true
        Map.has_key?(file, "too_large") or Map.has_key?(file, "collapsed") -> false
        added? or deleted? or renamed? or a_mode != b_mode -> :unsure
        true -> true
      end

    {Enum.join(header, "\n") <> "\n" <> body, left_out}
  end

  defp mode(mode), do: trimmed(mode) || "100644"

  defp unexpected, do: {:error, {:failed, "GitLab answered in an unexpected shape."}}

  # `web_url` is the account's own page on this GitLab, which a self-hosted one serves
  # under its own origin, so a name can be followed back to whoever wrote it.
  defp actor(%{"username" => login} = user) when is_binary(login),
    do:
      %{
        "login" => login,
        "name" => trimmed(user["name"]),
        "avatarUrl" => trimmed(user["avatar_url"])
      }
      |> put_present("url", trimmed(user["web_url"]))

  defp actor(_), do: nil

  defp actor(user, bots) do
    with %{"login" => login} = actor <- actor(user),
         do: put_present(actor, "isBot", if(down(login) in bots, do: true))
  end

  # Whether it conflicts, not whether it may be merged now, as the listing reads it:
  # `merge_status`, which every GitLab answers, says nothing until it was checked.
  defp mergeability(mr) do
    cond do
      mr["has_conflicts"] == true -> "conflicting"
      mr["merge_status"] == "cannot_be_merged" -> "conflicting"
      mr["merge_status"] == "can_be_merged" -> "mergeable"
      mr["detailed_merge_status"] == "mergeable" -> "mergeable"
      true -> "unknown"
    end
  end

  # The head GitLab will merge only once it is rebased onto the target, or nil: a project
  # that merges by fast-forward asks for it when the target moved on (upstream #30312).
  defp needs_rebase(%{"detailed_merge_status" => "need_rebase"} = mr), do: trimmed(mr["sha"])
  defp needs_rebase(_mr), do: nil

  # GitLab counts changes as text, "1000+" past its limit.
  defp count(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} when n >= 0 -> n
      _ -> 0
    end
  end

  defp count(_), do: 0

  defp draft?(mr), do: mr["draft"] == true or mr["work_in_progress"] == true

  # Whether GitLab merges it by itself once it is ready; nil when it does not say.
  defp auto_merge?(mr) do
    case for key <- ["auto_merge_enabled", "merge_when_pipeline_succeeds"],
             is_boolean(mr[key]),
             do: mr[key] do
      [] -> nil
      said -> true in said
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  @doc """
  GitLab's own answer for the merge request. `query` is only for `detail/2`, which shows
  the labels; the other reads stay minimal.
  """
  def merge_request(project, number, query \\ "") do
    path = path(project, number) <> query

    case glab(project, ["api", path]) do
      {:ok, %{"iid" => _} = mr} -> {:ok, mr}
      {:ok, _} -> unexpected()
      error -> error
    end
  end

  defp pipeline_checks(_project, _number, %{"head_pipeline" => pipeline})
       when not is_map(pipeline),
       do: []

  defp pipeline_checks(project, number, %{"head_pipeline" => pipeline} = mr) do
    origin = origin(mr["web_url"], project.host)

    stage_checks(project, number, origin, trimmed(mr["sha"])) ||
      [
        %{
          "name" => "Pipeline",
          "status" => status(pipeline["status"]),
          "description" => trimmed(pipeline["source"]),
          "url" => trimmed(pipeline["web_url"])
        }
        | trigger_checks(project, pipeline)
      ]
  end

  defp pipeline_checks(_project, _number, _mr), do: []

  # The head pipeline as a check per job, or nil where its stages cannot all be read:
  # any stage left out could be the failed one, so a partial list is no list. Nil too
  # where the pipeline is not of `head`, the commit the merge request was read at.
  defp stage_checks(project, number, origin, head) do
    with {:ok,
          %{"data" => %{"project" => %{"mergeRequest" => %{"headPipeline" => pipeline}}}} =
            answer} <- graphql(project, @stages_query, number),
         true <- answer["errors"] in [nil, []],
         %{"stages" => %{"nodes" => [_ | _] = stages} = page} <- pipeline,
         true <- head != nil and trimmed(pipeline["sha"]) == head,
         false <- get_in(page, ["pageInfo", "hasNextPage"]) == true,
         true <- Enum.all?(stages, &(is_map(&1) and trimmed(&1["name"]) != nil)) do
      link = &link(origin, &1)
      Enum.flat_map(stages, &stage(&1, trimmed(pipeline["path"]), link))
    else
      _ -> nil
    end
  end

  defp stage(stage, pipeline_path, link) do
    name = trimmed(stage["name"])
    jobs = get_in(stage, ["jobs", "nodes"])

    whole? =
      is_list(jobs) and jobs != [] and get_in(stage, ["jobs", "pageInfo", "hasNextPage"]) != true and
        Enum.all?(jobs, &(is_map(&1) and trimmed(&1["name"]) != nil))

    if whole? do
      for job <- jobs, job["retried"] != true, do: job(name, job, link)
    else
      details = stage["detailedStatus"] || %{}

      [
        %{
          "name" => name,
          "status" => status(stage["status"]),
          "description" => trimmed(details["label"]),
          "url" => link.(trimmed(details["detailsPath"]) || pipeline_path)
        }
      ]
    end
  end

  # A trigger job passes once it starts its child, so it reads as the child pipeline.
  defp job(stage, job, link) do
    downstream = job["downstreamPipeline"]

    %{
      "name" => "#{stage} / #{trimmed(job["name"])}",
      "status" =>
        allowed(status(if(downstream, do: downstream["status"], else: job["status"])), job),
      "description" =>
        if(downstream,
          do: "Downstream pipeline",
          else: trimmed(get_in(job, ["detailedStatus", "label"]))
        ),
      "url" => link.(trimmed(if downstream, do: downstream["path"], else: job["webPath"]))
    }
  end

  # The trigger jobs of a pipeline whose stages could not be read, each by its child
  # pipeline. A read that fails, or a full page that may have left out the one whose
  # child failed, adds none. The pipeline runs in the source project, a fork's own.
  defp trigger_checks(project, %{"id" => id, "project_id" => project_id}) do
    case glab(project, ["api", "projects/#{project_id}/pipelines/#{id}/bridges?per_page=#{@page}"]) do
      {:ok, jobs} when is_list(jobs) and length(jobs) < @page ->
        for %{"downstream_pipeline" => %{} = downstream} = job <- jobs,
            name = trimmed(job["name"]) do
          %{
            "name" => name,
            "status" =>
              allowed(status(downstream["status"]), %{"allowFailure" => job["allow_failure"]}),
            "description" => "Downstream pipeline",
            "url" => trimmed(downstream["web_url"])
          }
        end

      _ ->
        []
    end
  end

  defp trigger_checks(_project, _pipeline), do: []

  # A failure GitLab was told not to fail the pipeline for is neutral, as a manual job is.
  defp allowed("failure", %{"allowFailure" => true}), do: "neutral"
  defp allowed(status, _job), do: status

  # A GitLab pipeline, stage or job state as a `PullRequestCheckStatus`: one waiting on
  # a person is neutral, one waiting on a delayed job still pending, and one being
  # cancelled is cancelled.
  defp status(state) do
    case state |> to_string() |> String.downcase() do
      "success" -> "success"
      "failed" -> "failure"
      s when s in ["canceled", "canceling"] -> "cancelled"
      "skipped" -> "skipped"
      "manual" -> "neutral"
      _ -> "pending"
    end
  end

  defp state(mr) do
    cond do
      trimmed(mr["merged_at"]) != nil -> "merged"
      mr["state"] == "merged" -> "merged"
      mr["state"] == "closed" -> "closed"
      # `locked` is an open merge request whose discussion is locked.
      true -> "open"
    end
  end

  # The scheme, host and port the merge request is served from, which a self-managed
  # GitLab's links are relative to.
  defp origin(url, host) do
    case URI.parse(trimmed(url) || "") do
      %URI{scheme: scheme, host: h} = uri when scheme in ["http", "https"] and is_binary(h) ->
        %URI{scheme: scheme, host: h, port: uri.port} |> URI.to_string()

      _ ->
        "https://#{HalC2.RepositoryKey.url_host(host)}"
    end
  end

  defp link(origin, "/" <> _ = path), do: origin <> path
  defp link(_origin, _path), do: nil

  defp encode(repository), do: URI.encode(repository, &URI.char_unreserved?/1)

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp trimmed(_), do: nil

  defp graphql(project, query, number, more \\ []) do
    asked = ["query=" <> query, "fullPath=" <> project.repository, "iid=#{number}"]
    glab(project, ["api", "graphql"] ++ Enum.flat_map(asked, &["-f", &1]) ++ more)
  end

  @doc """
  Carries out `action` on `project`'s merge request `number`, as
  https://docs.gitlab.com/api/merge_requests/ has them. GitLab's own refusal is what a
  viewer who may not is shown.

  A merge, and auto-merge, name the merge request's current head, which GitLab compares,
  so a push in between fails them. With `seen`, a full commit id, that head is `seen` or
  nothing is done. `method` is `"squash"`, or anything else for the project's own way;
  nil leaves it as the merge request has it.
  """
  def action(project, number, action, method \\ nil, seen \\ nil)

  # GitLab merges without squashing, and without a word, where the project does not allow it.
  def action(project, number, action, method, seen)
      when action in ["merge", "enable-auto-merge"] do
    if method == "squash" and squash_option(project) == "never",
      do: {:error, {:failed, "This project does not allow merging with the squash method."}},
      else: merge(project, number, action, method, seen)
  end

  # The one name every GitLab answers (19.5 has another too). It answers 201 to a merge
  # request that has no auto-merge, and says so in the body.
  def action(project, number, "disable-auto-merge", _method, _seen) do
    path = path(project, number) <> "/cancel_merge_when_pipeline_succeeds"

    case send_json(project, "POST", path, %{}) do
      {:ok, %{"status" => "error"} = said} ->
        {:error, {:failed, trimmed(said["message"]) || "GitLab did not turn auto-merge off."}}

      {:ok, _} ->
        :ok

      error ->
        error
    end
  end

  # GitLab rebases in the background, and says in the merge request when it could not.
  def action(project, number, "update-branch", _method, _seen),
    do: put(project, path(project, number) <> "/rebase", %{})

  def action(project, number, state, _method, _seen) when state in ["close", "reopen"],
    do: put(project, path(project, number), %{state_event: state})

  # A draft is one by its title alone.
  # https://docs.gitlab.com/user/project/merge_requests/drafts/
  def action(project, number, state, _method, _seen) when state in ["draft", "ready"] do
    with {:ok, mr} <- merge_request(project, number) do
      title = mr["title"] || ""

      cond do
        draft?(mr) == (state == "draft") -> :ok
        state == "draft" -> put(project, path(project, number), %{title: "Draft: " <> title})
        true -> put(project, path(project, number), %{title: String.replace(title, @draft, "")})
      end
    end
  end

  # The source branch of a done merge request, deleted in the project it is in and only
  # at the merge request's last commit. GitLab cannot compare a commit as it deletes, only
  # when the branch was last written: a push after the read here is refused by that.
  # https://docs.gitlab.com/api/branches/#delete-repository-branch
  def action(project, number, "delete-branch", _method, _seen) do
    with {:ok, mr} <- merge_request(project, number),
         {:ok, path} <- source_branch(mr),
         {:ok, written} <- last_written(project, path, mr) do
      since = "If-Unmodified-Since: " <> written

      case glab(project, ["api", path, "--method", "DELETE", "--header", since]) do
        {:ok, _} ->
          :ok

        {:error, {_, said}} = error ->
          if is_binary(said) and said =~ ~r/\b412\b/, do: moved_on(mr), else: error
      end
    end
  end

  defp source_branch(mr) do
    branch = mr["source_branch"]

    cond do
      state(mr) == "open" ->
        {:error, {:failed, ~s(The merge request is still open, so "#{branch}" was kept.)}}

      mr["source_project_id"] == nil ->
        {:error, {:failed, ~s("#{branch}" was not found on GitLab, so nothing was deleted.)}}

      true ->
        {:ok, "projects/#{mr["source_project_id"]}/repository/branches/#{encode(branch)}"}
    end
  end

  # When the branch's commit was written, as an HTTP date, if it is the merge request's.
  defp last_written(project, path, mr) do
    last = trimmed(mr["sha"])

    case get(project, path) do
      {:ok, %{"commit" => %{"id" => ^last, "authored_date" => at}}} when is_binary(at) ->
        case DateTime.from_iso8601(at) do
          {:ok, at, _} -> {:ok, Calendar.strftime(at, "%a, %d %b %Y %H:%M:%S GMT")}
          _ -> unexpected()
        end

      {:ok, %{"commit" => %{"id" => tip}}} when is_binary(tip) and tip != last ->
        moved_on(mr)

      {:ok, _} ->
        unexpected()

      {:error, {:not_found, _}} ->
        {:error,
         {:failed, ~s("#{mr["source_branch"]}" was not found on GitLab, so nothing was deleted.)}}

      error ->
        error
    end
  end

  defp moved_on(mr) do
    said = "has commits that came after the merge request, so it was kept."
    {:error, {:failed, ~s("#{mr["source_branch"]}" #{said})}}
  end

  defp put(project, path, body),
    do: with({:ok, _} <- send_json(project, "PUT", path, body), do: :ok)

  defp merge(project, number, action, method, seen) do
    with {:ok, mr} <- merge_request(project, number),
         {:ok, head} <- head_to_merge(mr, action, seen) do
      # `merge_when_pipeline_succeeds` is `auto_merge` before GitLab 17.11.
      auto =
        if action == "merge",
          do: %{},
          else: %{auto_merge: true, merge_when_pipeline_succeeds: true}

      body = Map.merge(auto, if(method, do: %{squash: method == "squash"}, else: %{}))

      case put(project, path(project, number) <> "/merge", Map.put(body, :sha, head)) do
        :ok ->
          :ok

        # A merge whose answer was lost is a merge all the same.
        error ->
          SeenCommit.settle(error, action, String.downcase(head), fn ->
            with {:ok, mr} <- merge_request(project, number) do
              done? =
                state(mr) == "merged" or (action != "merge" and auto_merge?(mr) == true)

              {:ok, done?, trimmed(mr["sha"])}
            end
          end)
      end
    end
  end

  defp head_to_merge(mr, action, seen) do
    head = trimmed(mr["sha"])

    cond do
      head == nil ->
        {:error, {:failed, "GitLab did not say which commit the merge request is at."}}

      seen != nil and not SeenCommit.head?(seen, head) ->
        SeenCommit.refuse(action)

      true ->
        {:ok, head}
    end
  end

  @doc "Answers thread `thread_id` of the merge request."
  def reply(project, number, thread_id, body) do
    path = "/discussions/#{encode(thread_id)}/notes"

    with {:ok, _} <- send_json(project, "POST", path(project, number) <> path, %{body: body}),
         do: :ok
  end

  @doc "Resolves thread `thread_id` of the merge request, or opens it again."
  def resolve(project, number, thread_id, resolved) do
    path = path(project, number) <> "/discussions/#{encode(thread_id)}"
    with {:ok, _} <- send_json(project, "PUT", path, %{resolved: resolved == true}), do: :ok
  end

  @doc """
  Gives the viewer `content` as an award emoji on note `subject` of `project`'s merge
  request `number`, or on the merge request itself when `subject` is nil, and takes it
  back when `reacted` is not true. GitLab deletes an award by its own id, so taking one
  back reads the subject's awards, page by page, for the viewer's own; one that is
  already gone, taken back on the host or by another client, is nothing left to delete
  and nothing fails.
  """
  def react(project, number, subject, content, reacted) do
    with {:ok, name} <- award_name(content),
         {:ok, path} <- award_path(project, number, subject) do
      if reacted == true,
        do: with({:ok, _} <- send_json(project, "POST", path, %{name: name}), do: :ok),
        else: unaward(project, path, name)
    end
  end

  defp award_name(content) do
    case Enum.find(@reactions, fn {ours, _gitlab} -> ours == content end) do
      {_ours, name} -> {:ok, name}
      nil -> {:error, {:failed, "GitLab has no reaction of that kind."}}
    end
  end

  # The award list of the merge request itself, or of one of its notes: a comment names
  # its note by GitLab's own id for it (`activity/2`).
  defp award_path(project, number, nil), do: {:ok, path(project, number) <> "/award_emoji"}

  defp award_path(project, number, subject) when is_binary(subject) do
    case Integer.parse(subject) do
      {note, ""} when note > 0 ->
        {:ok, path(project, number) <> "/notes/#{note}/award_emoji"}

      _ ->
        {:error, {:failed, "GitLab did not recognize which comment to react to."}}
    end
  end

  defp award_path(_project, _number, _subject),
    do: {:error, {:failed, "GitLab did not recognize which comment to react to."}}

  defp unaward(project, path, name) do
    with {:ok, viewer} <- award_viewer(project),
         {:ok, awards, whole?} <- pages(project, path) do
      own =
        Enum.find(awards, fn award ->
          is_map(award) and down(award["name"]) == name and
            down(get_in(award, ["user", "username"])) == viewer
        end)

      case own do
        %{"id" => id} when is_integer(id) ->
          delete_award(project, "#{path}/#{id}")

        # Past the pages `pages/2` reads, the viewer's award may be one of those never
        # listed, and answering that it is gone would leave it in place without a word.
        _ when not whole? ->
          {:error, {:failed, "GitLab lists too many reactions to find yours."}}

        _ ->
          :ok
      end
    end
  end

  # An award deleted on the host between the list and this call is gone either way, so its
  # own 404 is nothing left to delete; a merge request or project that cannot be read
  # fails before here, in `award_viewer/1` and `pages/2`.
  defp delete_award(project, path) do
    case glab(project, ["api", path, "--method", "DELETE"]) do
      {:ok, _} -> :ok
      {:error, {:not_found, _}} -> :ok
      error -> error
    end
  end

  # Whose award is the viewer's: the account `glab` is signed in as on this host.
  defp award_viewer(project) do
    case get(project, "user") do
      {:ok, %{"username" => name}} when is_binary(name) -> {:ok, down(name)}
      {:error, _} = error -> error
      _ -> {:error, {:failed, "GitLab did not say who is signed in."}}
    end
  end

  @doc "The API path of `project`'s merge request `number`."
  def path(project, number), do: "projects/#{encode(project.repository)}/merge_requests/#{number}"

  @doc "GitLab's answer for `path`, decoded."
  def get(project, path), do: glab(project, ["api", path])

  @doc """
  Sends `body` as JSON to `path`, on `glab`'s stdin: what the user wrote never shows in a
  process's arguments, and is never taken for a flag or a file name.
  """
  def send_json(project, method, path, body) do
    glab(
      project,
      ["api", path, "--method", method, "--input", "-"] ++
        ["--header", "Content-Type: application/json"],
      input: JSON.encode!(body)
    )
  end

  defp glab(project, args, opts \\ []) do
    with {:ok, out, _} <-
           Cli.run(
             "glab",
             args,
             Keyword.merge([cd: project.root, host: project.host, timeout: @timeout], opts)
           ) do
      case out |> String.trim() |> JSON.decode() do
        {:ok, decoded} -> {:ok, decoded}
        _ -> {:ok, nil}
      end
    end
  end
end
