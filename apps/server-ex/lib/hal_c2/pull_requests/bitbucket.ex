defmodule HalC2.PullRequests.Bitbucket do
  @moduledoc """
  Pull request summaries on Bitbucket Cloud, in the shape
  `HalC2.PullRequests.GitHub.summaries/2` answers, so `HalC2.PullRequests.Sync` keeps a
  Bitbucket link's snapshot and a merged or declined pull request settles its thread
  (`HalC2.Orchestration.Settlement`).

  Only what settling and the link's chip need is read: state, branches, title and times.
  Each pull request is one read of Bitbucket's REST API
  (`HalC2.SourceControl.bitbucket_request/2`, signed in through the server's
  environment).

  A merge or decline is timed by `closed_on`, which Bitbucket leaves out unless asked for
  (`fields=+closed_on`, upstream #19937). `updated_on` is never a terminal time: a comment
  after the merge would move it, and with it the time a resumed thread is judged by. A
  merge Bitbucket has not timed yet is `merged` with no `mergedAt`; it holds the thread,
  and `HalC2.PullRequests.Sync` reads it again until the time arrives.
  """

  alias HalC2.SourceControl

  @doc """
  Summaries of `refs` (`[{"workspace/repository", number}]`), keyed `{downcased repository,
  number}`. A pull request in a private repository this account may not read (Bitbucket's
  HTTP 403) is `{:error, {:forbidden, message}}`, which ends its watch
  (`HalC2.PullRequests.Sync`). One Bitbucket does not have (its 404, which it tells apart
  from a refusal) is `{:error, :not_found}`, and one that could not be read otherwise
  (Bitbucket unreachable, the credentials refused) `{:error, :unreadable}`.
  """
  def summaries(refs) do
    Map.new(refs, fn {repository, number} ->
      {{String.downcase(repository), number}, summary(repository, number)}
    end)
  end

  defp summary(repository, number) do
    with [workspace, slug] <- String.split(repository, "/", parts: 2),
         {:ok, %{"id" => ^number, "title" => title} = raw} <-
           SourceControl.bitbucket_request(
             "/repositories/#{URI.encode(workspace)}/#{URI.encode(slug)}/pullrequests/#{number}" <>
               "?fields=%2Bclosed_on"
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
      {:error, {:forbidden, said}} ->
        {:error, {:forbidden, "#{repository}##{number}: #{said}"}}

      {:error, {:not_found, _said}} ->
        {:error, :not_found}

      _ ->
        {:error, :unreadable}
    end
  end

  defp state(raw) do
    at = utc(raw["closed_on"])

    case raw["state"] |> to_string() |> String.upcase() do
      "MERGED" -> {"merged", at}
      s when s in ["DECLINED", "SUPERSEDED"] -> {"closed", at}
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
