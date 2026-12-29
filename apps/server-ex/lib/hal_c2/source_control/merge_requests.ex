defmodule HalC2.SourceControl.MergeRequests do
  @moduledoc """
  Opening a GitLab merge request for a branch, over `glab api`.

  A merge request is made in the project its branch is in, and names the project it goes
  into by id (`target_project_id`): a fork's goes into the project it was forked from
  (upstream #23439). See https://docs.gitlab.com/api/merge_requests/#create-mr and, for
  `forked_from_project` and `mr_default_target_self`, https://docs.gitlab.com/api/projects/.

  A `project` is `%{root: checkout, host: host, repository: path}`.
  """

  alias HalC2.PullRequests.GitLab

  @doc """
  The ids a merge request from a branch of `project` names: `{:ok, %{source: id, target:
  id}}`, or GitLab's error. It goes into `target` (a project's path) when that is another
  project. When it is `project` itself, a fork goes into its upstream, unless the fork is
  set to take its own merge requests.
  """
  def ends(project, target) do
    with {:ok, source} <- read(project, project.repository),
         {:ok, into} <- into(project, source, target),
         do: {:ok, %{source: source["id"], target: into}}
  end

  defp into(project, source, target) do
    cond do
      String.downcase(project.repository) != String.downcase(target) ->
        with {:ok, %{"id" => id}} <- read(project, target), do: {:ok, id}

      source["mr_default_target_self"] == true ->
        {:ok, source["id"]}

      true ->
        {:ok, get_in(source, ["forked_from_project", "id"]) || source["id"]}
    end
  end

  defp read(project, repository) do
    case GitLab.get(project, "projects/#{encode(repository)}") do
      {:ok, %{"id" => id} = found} when is_integer(id) -> {:ok, found}
      {:ok, _} -> unexpected()
      error -> error
    end
  end

  @doc """
  The open merge request between `ends` from `branch`, as GitLab gives it, or nil. Other
  forks' branches of the same name are listed too, so the branch's own is picked by the
  project it is in.
  """
  def open(project, ends, branch) do
    query = "state=opened&source_branch=#{encode(branch)}&per_page=100"

    case GitLab.get(project, "projects/#{ends.target}/merge_requests?#{query}") do
      {:ok, mrs} when is_list(mrs) ->
        {:ok, Enum.find(mrs, &(&1["source_project_id"] == ends.source))}

      {:ok, _} ->
        unexpected()

      error ->
        error
    end
  end

  @doc """
  Opens the merge request between `ends` with `attrs` (`source_branch`, `target_branch`,
  `title`, `description`): `{:ok, merge request}`, or GitLab's error.
  """
  def create(project, ends, attrs) do
    body = Map.put(attrs, :target_project_id, ends.target)
    GitLab.send_json(project, "POST", "projects/#{ends.source}/merge_requests", body)
  end

  defp encode(text), do: URI.encode(text, &URI.char_unreserved?/1)

  defp unexpected, do: {:error, {:failed, "GitLab answered in an unexpected shape."}}
end
