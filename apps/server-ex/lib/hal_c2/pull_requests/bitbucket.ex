defmodule HalC2.PullRequests.Bitbucket do
  @moduledoc """
  Pull request summaries on Bitbucket Cloud, in the shape
  `HalC2.PullRequests.GitHub.summaries/2` answers, so `HalC2.PullRequests.Sync` keeps a
  Bitbucket link's snapshot and a merged or declined pull request settles its thread
  (`HalC2.Orchestration.Settlement`).

  Only what settling and the link's chip need is read: state, branches, title and times.
  Each pull request is one read of Bitbucket's REST API (`HalC2.SourceControl.bitbucket_get/1`,
  signed in through the server's environment).

  Bitbucket stamps no merge time of its own: a merged or declined pull request was last
  updated when it closed, so `updated_on` is its time. A merge is timed only once its
  `merge_commit` exists. Until then it is reported `open`, so the link is read again on the
  next sweep (a merged link is never re-read) and the thread stays active.
  """

  alias HalC2.SourceControl

  @doc """
  Summaries of `refs` (`[{"workspace/repository", number}]`), keyed `{downcased repository,
  number}`. A pull request that could not be read (Bitbucket unreachable, no credentials, or
  a refusal: its answer does not say which) is `{:error, :unreadable}`.
  """
  def summaries(refs) do
    Map.new(refs, fn {repository, number} ->
      {{String.downcase(repository), number}, summary(repository, number)}
    end)
  end

  defp summary(repository, number) do
    with [workspace, slug] <- String.split(repository, "/", parts: 2),
         %{"id" => ^number, "title" => title} = raw <-
           SourceControl.bitbucket_get(
             "/repositories/#{URI.encode(workspace)}/#{URI.encode(slug)}/pullrequests/#{number}"
           ) do
      {state, at} = state(raw)

      %{
        "number" => number,
        "title" => title,
        "url" => get_in(raw, ["links", "html", "href"]),
        "headBranch" => get_in(raw, ["source", "branch", "name"]),
        "headSha" => get_in(raw, ["source", "commit", "hash"]),
        "baseBranch" => get_in(raw, ["destination", "branch", "name"]),
        "state" => state,
        "isDraft" => raw["draft"] == true,
        "updatedAt" => utc(raw["updated_on"]),
        "mergedAt" => if(state == "merged", do: at),
        "closedAt" => if(state == "closed", do: at),
        "mergeQueue" => nil,
        "mergeQueueRemoval" => nil
      }
    else
      _ -> {:error, :unreadable}
    end
  end

  defp state(raw) do
    at = utc(raw["updated_on"])

    timed? = at != nil and is_map(raw["merge_commit"])

    case raw["state"] |> to_string() |> String.upcase() do
      "MERGED" when timed? -> {"merged", at}
      s when s in ["DECLINED", "SUPERSEDED"] and at != nil -> {"closed", at}
      _ -> {"open", nil}
    end
  end

  defp utc(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_iso8601()
      _ -> nil
    end
  end

  defp utc(_text), do: nil
end
