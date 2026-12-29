defmodule HalC2.PullRequests.Bitbucket do
  @moduledoc """
  Pull requests on Bitbucket Cloud: their detail and checks (`detail/2`, `checks/2`) in the
  shapes `HalC2.PullRequests.GitHub` answers them, what is done to them (`action/5`,
  `comment/3`, `review/4`), and their summaries.

  Every request is answered as
  https://developer.atlassian.com/cloud/bitbucket/rest/api-group-pullrequests/ says. A
  declined pull request cannot be opened again there, and nothing turns one into a draft or
  back, brings its branch up to date or merges it later by itself, so those are not offered
  (`capabilities/0`). Its conversation and diff are not read here yet.

  Summaries (`summaries/1`) are in the shape
  `HalC2.PullRequests.GitHub.summaries/2` answers, so `HalC2.PullRequests.Sync` keeps a
  Bitbucket link's snapshot and a merged or declined pull request settles its thread
  (`HalC2.Orchestration.Settlement`). They hold only what settling and the link's chip need:
  state, branches, title and times, in one read of Bitbucket's REST API
  (`HalC2.SourceControl.bitbucket_request/2`, signed in through the server's environment)
  for each pull request.

  A merge or decline is timed by `closed_on`, which Bitbucket leaves out unless asked for
  (`fields=+closed_on`, upstream #19937). `updated_on` is never a terminal time: a comment
  after the merge would move it, and with it the time a resumed thread is judged by. A
  merge Bitbucket has not timed yet is `merged` with no `mergedAt`; it holds the thread,
  and `HalC2.PullRequests.Sync` reads it again until the time arrives.
  """

  alias HalC2.PullRequests.{Hosts, SeenCommit}
  alias HalC2.SourceControl

  @actions ~w(merge close)
  @verdicts ~w(comment approve request-changes)

  # Bitbucket's strategies for each merge method, the first that the target allows.
  @strategies %{
    "merge" => ["merge_commit"],
    "squash" => ["squash", "squash_fast_forward"],
    "rebase" => ["rebase_fast_forward", "rebase_merge"],
    "fast-forward" => ["fast_forward"]
  }

  # Pages of a pull request's files or builds that are read, of a hundred each.
  @pages 10

  @doc """
  What Bitbucket can do here, as `PullRequestCapabilities`. What this account may, and which
  merge methods the target branch allows, is the detail's (`detail/2`).
  """
  def capabilities,
    do: %{
      "diff" => false,
      "comment" => true,
      "reactions" => false,
      "actions" => @actions,
      "mergeMethods" => ~w(merge squash rebase fast-forward),
      "search" => true,
      "review" => %{
        "inlineComment" => false,
        "reply" => false,
        "resolve" => false,
        "verdicts" => @verdicts
      },
      "reviewers" => %{"request" => false, "listCandidates" => false}
    }

  @doc """
  `project`'s pull request `number` in `PullRequestDetail`'s host fields. Its line counts,
  conflicts, builds and whole head commit are read beside it: where Bitbucket does not have
  them the counts are 0, the rest unknown or left out.

  Merging takes write access, so an account that can only read is not offered it. Bitbucket
  says so in one lookup, which it has moved before; one it refuses, or does not have, counts
  as access, and Bitbucket then judges the merge. Declining, commenting and reviewing take no
  more than read access of the right person, which it does not say, and are always offered.
  """
  def detail(project, number) do
    with {:ok, path} <- pull(project, number) do
      [pull, files, conflicts, builds, writes] =
        together([
          fn -> pull_request(project, path) end,
          fn -> values(project, path <> "/diffstat?pagelen=100") end,
          fn -> values(project, path <> "/conflicts") end,
          fn -> builds(project, path) end,
          fn -> may_write(project) end
        ])

      with {:ok, raw} <- pull,
           {:ok, files} <- unless_limited(files, []),
           {:ok, conflicts} <- unless_limited(conflicts, nil),
           {:ok, builds} <- unless_limited(builds, []),
           {:ok, writes?} <- writes,
           {:ok, head} <- unless_limited(head(project, raw), nil) do
        {state, at} = state(raw)
        allowed = if state == "open" and writes?, do: strategies(raw), else: []

        {:ok,
         %{
           "number" => number,
           "title" => raw["title"],
           "body" => raw["description"] || get_in(raw, ["summary", "raw"]) || "",
           "url" => get_in(raw, ["links", "html", "href"]),
           "author" => actor(raw["author"]),
           "state" => state,
           "isDraft" => raw["draft"] == true,
           "mergeability" =>
             cond do
               state != "open" or conflicts == nil -> "unknown"
               conflicts == [] -> "mergeable"
               true -> "conflicting"
             end,
           "additions" => total(files, "lines_added"),
           "deletions" => total(files, "lines_removed"),
           "changedFiles" => length(files),
           "headBranch" => get_in(raw, ["source", "branch", "name"]),
           "baseBranch" => get_in(raw, ["destination", "branch", "name"]),
           "createdAt" => utc(raw["created_on"]),
           "updatedAt" => utc(raw["updated_on"]),
           "mergedAt" => if(state == "merged", do: at),
           "closedAt" => if(state == "closed", do: at),
           "reviewers" => for(r <- raw["reviewers"] || [], a = actor(r), do: a),
           "labels" => [],
           "checks" => builds,
           "mergeCapabilities" =>
             Map.new(@strategies, fn {method, names} ->
               {method, Enum.any?(names, &(&1 in allowed))}
             end),
           "viewerPermissions" => %{
             "actions" => if(writes?, do: @actions, else: @actions -- ["merge"]),
             "comment" => true,
             "resolve" => false,
             "verdicts" => @verdicts,
             "requestReviewers" => false
           }
         }
         |> then(&if(head, do: Map.put(&1, "headSha", head), else: &1)), raw}
      end
    end
  end

  @doc "`project`'s pull request `number`: its state and builds (`PullRequestChecks`)."
  def checks(project, number) do
    with {:ok, path} <- pull(project, number),
         [pull, builds] =
           together([fn -> pull_request(project, path) end, fn -> builds(project, path) end]),
         {:ok, raw} <- pull,
         {:ok, builds} <- builds,
         do: {:ok, %{"state" => raw |> state() |> elem(0), "checks" => builds}}
  end

  @doc """
  Merges or declines (`"close"`) `project`'s pull request `number`. Without a `method` a merge
  is the target branch's default. With `seen`, a full commit id, the pull request is read
  first and not merged at another commit; Bitbucket takes no commit with the merge, so a push
  between the two is merged.
  """
  def action(project, number, action, method \\ nil, seen \\ nil)

  def action(project, number, "close", _method, _seen) do
    with {:ok, path} <- pull(project, number),
         {:ok, _} <- post(project, path <> "/decline"),
         do: :ok
  end

  def action(project, number, "merge", method, seen) do
    with {:ok, path} <- pull(project, number),
         {:ok, raw} <- pull_request(project, path),
         {:ok, head} <- head_to_merge(raw, seen),
         {:ok, strategy} <- strategy(raw, method),
         {:error, _} = error <- post(project, path <> "/merge", strategy) do
      # A merge whose answer was lost is a merge all the same.
      SeenCommit.settle(error, "merge", head, fn ->
        with {:ok, raw} <- pull_request(project, path) do
          now = short_head(raw)
          {:ok, elem(state(raw), 0) == "merged", if(at?(head, now), do: head, else: now)}
        end
      end)
    else
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc "Comments `body` on `project`'s pull request `number`."
  def comment(project, number, body) do
    with {:ok, path} <- pull(project, number),
         {:ok, _} <- post(project, path <> "/comments", %{content: %{raw: body}}),
         do: :ok
  end

  @doc """
  Reviews `project`'s pull request `number` with `input`'s `verdict` and `body`. Bitbucket has
  no review as such: the body is a comment, and the verdict is sent after it, so one that
  fails part way never stands as an approval. An approval of `seen`, a full commit id, is not
  given at another commit.
  """
  def review(project, number, %{"verdict" => verdict} = input, seen \\ nil) do
    body = String.trim(input["body"] || "")

    with {:ok, path} <- pull(project, number),
         :ok <- if(verdict == "approve", do: still_at(project, path, seen), else: :ok),
         :ok <- if(body == "", do: :ok, else: comment(project, number, body)) do
      case verdict do
        "comment" -> :ok
        "approve" -> vote(project, path <> "/approve", body)
        "request-changes" -> vote(project, path <> "/request-changes", body)
      end
    end
  end

  defp vote(project, path, body) do
    case post(project, path) do
      {:ok, _} ->
        :ok

      {:error, {_reason, said}} when body != "" ->
        {:error, {:failed, "Your comment was posted, but not your verdict. #{said}"}}

      error ->
        error
    end
  end

  defp still_at(_project, _path, nil), do: :ok

  defp still_at(project, path, seen) do
    with {:ok, raw} <- pull_request(project, path) do
      if at?(seen, short_head(raw)),
        do: :ok,
        else:
          {:error,
           {:changed,
            "There are new commits since you read this, so it was not approved. Refresh it before trying again."}}
    end
  end

  defp head_to_merge(raw, seen) do
    head = short_head(raw)

    cond do
      head == nil ->
        {:error, {:failed, "Bitbucket did not say which commit the pull request is at."}}

      seen == nil ->
        {:ok, String.downcase(head)}

      at?(seen, head) ->
        {:ok, seen}

      true ->
        SeenCommit.refuse("merge")
    end
  end

  # Bitbucket names a pull request's head by the first digits of its id.
  defp short_head(raw), do: trimmed(get_in(raw, ["source", "commit", "hash"]))

  defp at?(_seen, nil), do: false
  defp at?(seen, short), do: String.starts_with?(seen, String.downcase(short))

  # The whole id of the head, from the repository its branch is in.
  defp head(project, raw) do
    with short when short != nil <- short_head(raw),
         from when from != nil <- trimmed(get_in(raw, ["source", "repository", "full_name"])),
         {:ok, path} <- repository(from),
         {:ok, %{"hash" => hash}} <- ask(project, path <> "/commit/#{encode(short)}?fields=hash"),
         {:ok, whole} <- SeenCommit.named(hash) do
      {:ok, if(at?(whole || "", short), do: whole)}
    else
      {:error, {_reason, _said}} = error -> error
      _ -> {:ok, nil}
    end
  end

  defp strategy(_raw, nil), do: {:ok, %{}}

  defp strategy(raw, method) do
    case Enum.find(@strategies[method], &(&1 in strategies(raw))) do
      nil -> {:error, {:failed, "This branch does not allow merging with the #{method} method."}}
      name -> {:ok, %{merge_strategy: name}}
    end
  end

  # What the target branch allows; every strategy where Bitbucket does not list them.
  defp strategies(raw) do
    case get_in(raw, ["destination", "branch", "merge_strategies"]) do
      [_ | _] = names -> names
      _ -> @strategies |> Map.values() |> List.flatten()
    end
  end

  # `GET /user/workspaces/{workspace}/permissions/repositories`, of
  # https://developer.atlassian.com/cloud/bitbucket/rest/api-group-repositories/: a row for
  # the repository, or none where the account was given nothing on it by name.
  defp may_write(project) do
    [workspace | _] = String.split(project.repository, "/")
    query = URI.encode_query(%{"q" => ~s(repository.full_name="#{project.repository}")})

    case ask(project, "/user/workspaces/#{encode(workspace)}/permissions/repositories?#{query}") do
      {:ok, %{"values" => [%{"permission" => permission} | _]}} -> {:ok, permission != "read"}
      {:ok, _} -> {:ok, true}
      {:error, {reason, _}} when reason in [:forbidden, :not_found, :gone] -> {:ok, true}
      error -> error
    end
  end

  defp builds(project, path) do
    with {:ok, builds} <- values(project, path <> "/statuses?pagelen=100") do
      {:ok,
       for(
         %{} = build <- builds,
         name = trimmed(build["name"]) || trimmed(build["key"]),
         do: %{
           "name" => name,
           "status" => build_status(build["state"]),
           "description" => trimmed(build["description"]),
           "url" => trimmed(build["url"])
         }
       )}
    end
  end

  defp build_status("SUCCESSFUL"), do: "success"
  defp build_status("FAILED"), do: "failure"
  defp build_status("STOPPED"), do: "cancelled"
  defp build_status("INPROGRESS"), do: "pending"
  defp build_status(_), do: "neutral"

  defp total(files, field),
    do: files |> Enum.map(& &1[field]) |> Enum.filter(&is_integer/1) |> Enum.sum()

  # An app's account has no nickname.
  defp actor(%{} = user) do
    if login = trimmed(user["nickname"]) || trimmed(user["display_name"]),
      do: %{
        "login" => login,
        "name" => trimmed(user["display_name"]),
        "avatarUrl" => trimmed(get_in(user, ["links", "avatar", "href"]))
      }
  end

  defp actor(_), do: nil

  # A read beside the pull request may fail, but not for a rate limit, which a whole read
  # later answers better.
  defp unless_limited({:error, {:rate_limited, _}} = limited, _without), do: limited
  defp unless_limited({:error, _}, without), do: {:ok, without}
  defp unless_limited(read, _without), do: read

  defp together(reads), do: reads |> Enum.map(&Task.async/1) |> Task.await_many(:infinity)

  defp pull_request(project, path) do
    case ask(project, path <> "?fields=%2Bclosed_on") do
      {:ok, %{"id" => _, "title" => title} = raw} when is_binary(title) -> {:ok, raw}
      {:ok, _} -> {:error, {:failed, "Bitbucket answered in an unexpected shape."}}
      error -> error
    end
  end

  # The values of every page of `path`. Of the address of the next one, which is the
  # server's word, only what follows the API's own is asked for.
  defp values(project, path, page \\ 1) do
    case ask(project, path) do
      {:ok, %{"values" => values} = answer} when is_list(values) ->
        with next when is_binary(next) and page < @pages <- answer["next"],
             [_, next] <- String.split(next, "/2.0", parts: 2),
             {:ok, more} <- values(project, next, page + 1) do
          {:ok, values ++ more}
        else
          {:error, _} = error -> error
          _ -> {:ok, values}
        end

      {:ok, _} ->
        {:error, {:failed, "Bitbucket answered in an unexpected shape."}}

      error ->
        error
    end
  end

  # A read of a pull request someone opened, so it goes out while a rate limit pauses the
  # MC's background reads (`summaries/1`).
  defp ask(project, path),
    do: SourceControl.bitbucket_request(path, host: project.host, user: true)

  defp post(project, path, body \\ %{}) do
    SourceControl.bitbucket_request(path,
      host: project.host,
      method: :post,
      body: body,
      user: true
    )
  end

  # The API's path of pull request `number`, or why its host is not one this MC can ask.
  defp pull(project, number) do
    with :ok <- Hosts.bitbucket_ready(project),
         {:ok, path} <- repository(project.repository),
         do: {:ok, path <> "/pullrequests/#{number}"}
  end

  defp repository(name) do
    case String.split(name, "/") do
      [workspace, slug] when workspace != "" and slug != "" ->
        {:ok, "/repositories/#{encode(workspace)}/#{encode(slug)}"}

      _ ->
        {:error, {:failed, "A Bitbucket repository is addressed as workspace/repository."}}
    end
  end

  defp encode(segment), do: URI.encode(segment, &URI.char_unreserved?/1)

  defp trimmed(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end

  defp trimmed(_), do: nil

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
