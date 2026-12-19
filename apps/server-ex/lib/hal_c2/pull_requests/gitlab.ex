defmodule HalC2.PullRequests.GitLab do
  @moduledoc """
  A GitLab merge request's detail (`pullRequests.detail`) and checks
  (`pullRequests.checks`), read through `glab` in the project's checkout. The detail
  carries the checks, both from one read of the merge request.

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

  alias HalC2.SourceControl.Cli

  @timeout 30_000
  @page 100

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

  @doc "`project`'s merge request `number`: its state and checks (`PullRequestChecks`)."
  def checks(project, number) do
    with {:ok, mr} <- merge_request(project, number) do
      {:ok, %{"state" => state(mr), "checks" => pipeline_checks(project, number, mr)}}
    end
  end

  @doc """
  What GitLab can do here, as `PullRequestCapabilities`: the merge request is read,
  with its checks, and its viewed marks kept in this environment; nothing is changed.
  """
  def capabilities,
    do: %{
      "diff" => false,
      "comment" => false,
      "actions" => [],
      "mergeMethods" => [],
      "search" => true,
      "viewedFiles" => "environment",
      "review" => %{
        "inlineComment" => false,
        "reply" => false,
        "resolve" => false,
        "verdicts" => []
      },
      "reviewers" => %{"request" => false, "listCandidates" => false}
    }

  @doc """
  `project`'s merge request `number` in `PullRequestDetail`'s host fields, its checks
  read from the same answer: `{:ok, detail, merge_request}`. GitLab reports no line
  counts here, so `additions` and `deletions` are 0; this viewer may do nothing with it.
  """
  def detail(project, number) do
    with {:ok, mr} <- merge_request(project, number, "?with_labels_details=true") do
      detail =
        %{
          "number" => number,
          "title" => mr["title"],
          "body" => mr["description"] || "",
          "url" => mr["web_url"],
          "author" => actor(mr["author"]),
          "state" => state(mr),
          "isDraft" => mr["draft"] == true or mr["work_in_progress"] == true,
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
          "mergeCapabilities" => %{"merge" => false, "squash" => false, "rebase" => false},
          "viewerPermissions" => %{
            "actions" => [],
            "comment" => false,
            "resolve" => false,
            "verdicts" => [],
            "requestReviewers" => false
          }
        }
        |> put_present("headSha", trimmed(mr["sha"]))
        |> put_present("autoMergeEnabled", boolean(mr["merge_when_pipeline_succeeds"]))

      {:ok, detail, mr}
    end
  end

  defp actor(%{"username" => login} = user) when is_binary(login),
    do: %{
      "login" => login,
      "name" => trimmed(user["name"]),
      "avatarUrl" => trimmed(user["avatar_url"])
    }

  defp actor(_), do: nil

  defp mergeability(mr) do
    cond do
      mr["has_conflicts"] == true -> "conflicting"
      mr["detailed_merge_status"] == "mergeable" -> "mergeable"
      true -> "unknown"
    end
  end

  # GitLab counts changes as text, "1000+" past its limit.
  defp count(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} when n >= 0 -> n
      _ -> 0
    end
  end

  defp count(_), do: 0

  defp boolean(value) when is_boolean(value), do: value
  defp boolean(_), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # `query` is only for `detail/2`, which shows the labels; the checks read stays minimal.
  defp merge_request(project, number, query \\ "") do
    path = "projects/#{encode(project.repository)}/merge_requests/#{number}#{query}"

    case glab(project, ["api", path]) do
      {:ok, %{"iid" => _} = mr} -> {:ok, mr}
      {:ok, _} -> {:error, {:failed, "GitLab answered in an unexpected shape."}}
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
    args = [
      "api",
      "graphql",
      "-f",
      "query=" <> @stages_query,
      "-f",
      "fullPath=" <> project.repository,
      "-f",
      "iid=#{number}"
    ]

    with {:ok,
          %{"data" => %{"project" => %{"mergeRequest" => %{"headPipeline" => pipeline}}}} =
            answer} <- glab(project, args),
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
        "https://#{host}"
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

  defp glab(project, args) do
    with {:ok, out, _} <- Cli.run("glab", args, cd: project.root, timeout: @timeout) do
      case out |> String.trim() |> JSON.decode() do
        {:ok, decoded} -> {:ok, decoded}
        _ -> {:ok, nil}
      end
    end
  end
end
