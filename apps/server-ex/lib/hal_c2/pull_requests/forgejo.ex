defmodule HalC2.PullRequests.Forgejo do
  @moduledoc """
  Pull request summaries on Forgejo (and Gitea) hosts, in the shape
  `HalC2.PullRequests.GitHub.summaries/2` answers, so `HalC2.PullRequests.Sync`
  keeps a Forgejo link's snapshot and `HalC2.PullRequests.Wakes` wakes its thread
  as it would for GitHub.

  Each pull request is read over Forgejo's REST API (`HalC2.SourceControl.Forgejo`,
  with fj's or tea's sign-in): the pull request itself, its reviews, the inline
  comments of its latest reviews (where replies to a review land), its conversation
  comments, and the combined commit status of its head, which Forgejo Actions and
  any other CI write to. When the base branch's protection requires checks (read
  once a batch, where the account may read protections), only those count.

  Activity counts as `activity` only from someone the repository trusts: its owner,
  a collaborator, an official reviewer or a requested one. The signed-in account's
  own newest is `ownActivity`. Until the server says who is signed in, a summary holds
  no activity at all: the account's own comment must not pass for someone else's.

  A list is read to its end, however small a page the server's administrator allows.
  A pull request whose reviews, comments or check statuses cannot all be read has no
  summary (or, for checks, no `checksState`), rather than one that misses some.
  """

  require Logger

  alias HalC2.PullRequests.{Glob, SeenCommit}
  alias HalC2.SourceControl.Forgejo

  @page 50
  @max_pages 10
  # Inline comments are read for this many of the newest reviews that have any.
  @review_comment_reads 10

  @doc """
  Summaries of `refs` (`[{repository, number}]`) on the Forgejo server the checkout at
  `cwd` (whose remote is `remote_url`) signs in to, keyed `{downcased repository,
  number}`. A pull request the server says it does not have is absent; one whose read
  failed (the server unreachable, the sign-in refused) is `{:error, reason}`, so a caller
  can tell the server saying nothing from not being heard. One this account may not see is
  `{:error, {:forbidden, message}}`, which ends its watch (`HalC2.PullRequests.Sync`):
  the server refused it (HTTP 403), or answered 404 for its repository as well, as
  Forgejo and Gitea answer for a private repository rather than say it exists. A
  repository that was deleted reads the same; one that answers while its pull request
  does not keeps it absent.
  """
  def summaries(cwd, remote_url, refs) do
    target = [remote_url: remote_url]
    viewer = viewer(cwd, target)

    refs
    |> Enum.group_by(fn {repository, _} -> repository end, fn {_, number} -> number end)
    |> Enum.flat_map(fn {repository, numbers} ->
      target = Keyword.put(target, :repository, repository)

      case shown_collaborators(cwd, target, repository) do
        {:ok, trusted, shown?} ->
          protections = protections(cwd, target, repository)
          seen = %{viewer: viewer, trusted: trusted, protections: protections, shown?: shown?}

          for number <- Enum.uniq(numbers),
              is_integer(number) and number > 0,
              summary = summary(cwd, target, repository, number, seen),
              do: {{String.downcase(repository), number}, summary}

        {:error, reason} = error ->
          Logger.debug("Forgejo collaborators of #{repository}: #{inspect(reason)}")
          for number <- Enum.uniq(numbers), do: {{String.downcase(repository), number}, error}
      end
    end)
    |> Map.new()
  end

  # `seen` is what the batch read once for the repository: the signed-in `viewer`, the
  # `trusted` accounts, its branch `protections`, and whether it was `shown?`
  # (`shown_collaborators/3`).
  defp summary(cwd, target, repository, number, seen) do
    %{viewer: viewer, trusted: trusted, protections: protections} = seen
    base = "repos/#{Forgejo.encode_repository(repository)}"

    shown = if seen.shown?, do: fn -> {:ok, :shown} end, else: fn -> get(cwd, target, base) end

    with {:ok, %{"number" => ^number, "title" => title} = pull} <-
           pull_read(get(cwd, target, "#{base}/pulls/#{number}"), shown),
         head when is_binary(head) <- Forgejo.head_branch(pull),
         base_branch when is_binary(base_branch) <- get_in(pull, ["base", "ref"]),
         {:ok, reviews} <- pages(cwd, target, "#{base}/pulls/#{number}/reviews"),
         {:ok, comments} <- issue_comments(cwd, target, base, number),
         {:ok, review_comments} <- review_comments(cwd, target, base, number, reviews) do
      requested = for user <- pull["requested_reviewers"] || [], login = login(user), do: login

      trusted =
        trusted
        |> MapSet.union(MapSet.new(requested, &String.downcase/1))
        |> MapSet.union(
          MapSet.new(for r <- reviews, r["official"] == true, l = login(r["user"]), do: down(l))
        )
        |> then(fn set ->
          case login(get_in(pull, ["base", "repo", "owner"])) do
            nil -> set
            owner -> MapSet.put(set, down(owner))
          end
        end)

      {checks_state, failed_checks, counts} =
        check_summary(
          cwd,
          target,
          base,
          pull,
          required(protections, base_branch)
        )

      %{
        "number" => number,
        "title" => title,
        "url" => pull["html_url"],
        "headBranch" => head,
        "headSha" => get_in(pull, ["head", "sha"]),
        "baseBranch" => base_branch,
        "state" => state(pull),
        "isDraft" => draft?(pull),
        "closedAt" => utc(pull["closed_at"]),
        "mergedAt" => utc(pull["merged_at"]),
        "updatedAt" => utc(pull["updated_at"]),
        "author" => actor(pull["user"]),
        "additions" => pull["additions"] || 0,
        "deletions" => pull["deletions"] || 0,
        "changedFiles" => pull["changed_files"] || 0,
        "reviewDecision" => review_decision(reviews, requested),
        "checksState" => checks_state,
        "mergeability" =>
          case pull["mergeable"] do
            true -> "mergeable"
            false -> "conflicting"
            _ -> "unknown"
          end,
        "mergeQueue" => nil,
        "mergeQueueRemoval" => nil
      }
      |> Map.merge(
        if(viewer, do: activity(reviews, comments ++ review_comments, viewer, trusted), else: %{})
      )
      |> then(fn summary ->
        if failed_checks == [],
          do: summary,
          else: Map.put(summary, "failedChecks", failed_checks)
      end)
      |> Map.merge(counts)
    else
      :missing ->
        nil

      {:error, {:forbidden, detail}} ->
        {:error, {:forbidden, "#{repository}##{number}: #{detail}"}}

      {:error, reason} = error ->
        Logger.debug("Forgejo pull request #{repository}##{number}: #{inspect(reason)}")
        error

      _ ->
        nil
    end
  end

  # Only the pull request's own 404 says it does not exist, and only while its
  # repository answers (`repository` reads it, or stands for the batch's collaborators
  # read that already showed it, so an absent pull request costs one read each time
  # `HalC2.PullRequests.Sync` asks); one on any later read of it is a failed read. Forgejo
  # and Gitea answer 404, not 403, for a private repository the account may not read, so a
  # repository that 404s too is refused: the watch cannot tell a hidden repository from a
  # deleted one, and neither will answer again.
  defp pull_read({:error, {:not_found, _}}, repository) do
    case repository.() do
      {:ok, _} ->
        :missing

      {:error, {:not_found, said}} ->
        {:error, {:forbidden, "this account cannot see its repository, or it is gone: " <> said}}

      {:error, _} = error ->
        error
    end
  end

  defp pull_read(other, _repository), do: other

  defp state(%{"merged" => true}), do: "merged"
  defp state(%{"state" => "closed"}), do: "closed"
  defp state(_pull), do: "open"

  defp draft?(%{"draft" => draft}) when is_boolean(draft), do: draft
  defp draft?(pull), do: String.match?(pull["title"] || "", ~r/^(?:\[WIP\]|WIP:)/i)

  # The newest verdict of each reviewer decides, as on GitHub; a dismissed one does
  # not count, and a pull request waiting on someone asked to review needs review.
  defp review_decision(reviews, requested) do
    states =
      reviews
      |> Enum.filter(&(&1["state"] in ~w(APPROVED REQUEST_CHANGES) and &1["dismissed"] != true))
      |> Enum.sort_by(&(epoch(&1["submitted_at"]) || 0))
      |> Enum.reduce(%{}, fn review, acc ->
        Map.put(acc, down(login(review["user"]) || ""), review["state"])
      end)
      |> Map.values()

    cond do
      "REQUEST_CHANGES" in states -> "changes-requested"
      "APPROVED" in states -> "approved"
      requested != [] -> "review-required"
      true -> nil
    end
  end

  # The head's statuses, one per context, read once: their one-word state (a
  # failure or error fails it, anything still pending keeps it pending, and
  # otherwise it passes; nil when there are none, or when they cannot all be
  # read — a page of successes says nothing of the next) and the ones that
  # failed, named with their links, for a wake to name. When the base branch
  # requires checks (`required/2`), only the statuses they match count, and
  # one with no status yet keeps them pending (upstream #18775). Last, the snapshot's
  # counts once those pass: how many did (`checksPassed`) and, where only the required
  # ones count, how many of all the statuses did (`checksAllPassed`), nil until every
  # one has finished without failing (upstream #23904).
  defp check_summary(cwd, target, base, pull, required) do
    with {:ok, statuses} <- commit_statuses(cwd, target, base, get_in(pull, ["head", "sha"])) do
      counted = Enum.filter(statuses, &required?(required, &1["context"]))

      states = Enum.map(counted, &check_status/1)

      # A name a wake can say: blank contexts are left out rather than named,
      # as `GitHub.checks/1` leaves them, since a snapshot's `failedChecks`
      # hold trimmed nonempty names. The state above still fails on them.
      failing =
        for status <- counted,
            check_status(status) == "failure",
            name = trimmed(status["context"]),
            do: %{"name" => name, "url" => check_url(status, pull)}

      failed = Enum.take(failing, 10)

      missing? =
        Enum.any?(required, fn pattern ->
          not Enum.any?(statuses, &(Glob.match(pattern, &1["context"] || "") == true))
        end)

      state =
        cond do
          Enum.any?(states, &(&1 == "failure")) -> "failing"
          missing? or Enum.any?(states, &(&1 == "pending")) -> "pending"
          Enum.any?(states, &(&1 in ~w(success neutral))) -> "passing"
          true -> nil
        end

      {state, failed, if(state == "passing", do: counts(states, statuses, required), else: %{})}
    else
      _ -> {nil, [], %{}}
    end
  end

  defp counts(states, _statuses, []), do: %{"checksPassed" => successes(states)}

  defp counts(states, statuses, _required) do
    all = Enum.map(statuses, &check_status/1)
    finished? = not Enum.any?(all, &(&1 in ~w(pending failure)))

    %{
      "checksPassed" => successes(states),
      "checksAllPassed" => if(finished?, do: successes(all))
    }
  end

  defp successes(states), do: Enum.count(states, &(&1 == "success"))

  # A status's state as a `PullRequestCheckStatus`. A job that did not run is
  # `skipped` and a `warning` is `neutral`: neither is still running, so neither keeps
  # the checks pending (upstream #16668). Any other state, such as Gitea's `running` or
  # one either may add later, has not passed: it is pending.
  defp check_status(status) do
    case status["status"] || status["state"] do
      state when state in ~w(failure error) -> "failure"
      state when state in ~w(success skipped) -> state
      "warning" -> "neutral"
      _ -> "pending"
    end
  end

  # The page a status links to. Forgejo Actions names its runs by path alone, which is
  # read against the pull request's own address (upstream #18434).
  defp check_url(status, pull) do
    link = trimmed(status["target_url"])
    page = pull["html_url"]

    cond do
      link == nil -> nil
      link =~ ~r{^https?://}i -> link
      is_binary(page) and match?({:ok, %URI{scheme: nil}}, URI.new(link)) -> merged(page, link)
      true -> nil
    end
  end

  defp merged(page, link), do: page |> URI.merge(link) |> URI.to_string()

  # Every status counts when nothing is required.
  defp required?([], _context), do: true

  defp required?(required, context),
    do: Enum.any?(required, &(Glob.match(&1, context || "") == true))

  # The repository's branch protections, read once a batch; none when the account may
  # not read them (they need admin on Forgejo), so every check counts then.
  defp protections(cwd, target, repository) do
    case pages(cwd, target, "repos/#{Forgejo.encode_repository(repository)}/branch_protections") do
      {:ok, rows} ->
        rows

      {:error, reason} ->
        Logger.debug("Forgejo branch protections of #{repository}: #{inspect(reason)}")
        []
    end
  end

  # The check patterns the protection of `branch` requires: its rule named exactly,
  # else the first whose glob matches it. A pattern that is not evaluable is left
  # out (logged), rather than holding the checks pending forever.
  defp required(protections, branch) do
    named = &(&1["rule_name"] || &1["branch_name"] || "")

    rule =
      Enum.find(protections, &(named.(&1) == branch)) ||
        Enum.find(protections, &(Glob.match(named.(&1), branch) == true))

    with %{"enable_status_check" => true, "status_check_contexts" => patterns}
         when is_list(patterns) <- rule do
      for pattern <- patterns, is_binary(pattern), pattern != "", evaluable?(pattern), do: pattern
    else
      _ -> []
    end
  end

  defp evaluable?(pattern) do
    case Glob.match(pattern, "") do
      :unevaluable ->
        Logger.debug("Forgejo required check #{inspect(pattern)} is not a glob the MC reads")
        false

      _ ->
        true
    end
  end

  # Every status of the head's combined status, which Forgejo pages like a list.
  defp commit_statuses(_cwd, _target, _base, sha) when not is_binary(sha), do: {:ok, []}

  # One status per context: the newest. Forgejo dates a status to the second, so a
  # pending status and the final one it shared a second with are told apart by their
  # state (the final one wins, upstream #24871) rather than by their order. Statuses
  # without a time keep the later one. A status with no context, or a blank one, names
  # no check to supersede, so each is kept: a blank failure is never masked by a
  # blank success.
  defp latest_per_context(statuses) do
    {order, latest} =
      Enum.reduce(statuses, {[], %{}}, fn status, {order, latest} ->
        context = status["context"]

        cond do
          is_nil(trimmed(context)) ->
            {[status | order], latest}

          Map.has_key?(latest, context) ->
            {order, Map.update!(latest, context, &newer(&1, status))}

          true ->
            {[context | order], Map.put(latest, context, status)}
        end
      end)

    for entry <- Enum.reverse(order), do: if(is_binary(entry), do: latest[entry], else: entry)
  end

  defp newer(held, status) do
    case {second(held), second(status)} do
      {a, b} when is_integer(a) and is_integer(b) and a > b -> held
      {a, a} when is_integer(a) -> same_second(held, status)
      _ -> status
    end
  end

  defp same_second(held, status),
    do: if(pending?(status) and not pending?(held), do: held, else: status)

  defp pending?(status), do: check_status(status) == "pending"

  defp second(status) do
    with time when is_binary(time) <- status["updated_at"] || status["created_at"],
         {:ok, at, _} <- DateTime.from_iso8601(time) do
      DateTime.to_unix(at)
    else
      _ -> nil
    end
  end

  # The body's `total_count` is the page's own count; the overall one is in the
  # `X-Total-Count` header, and without it a full page says more may follow.
  defp commit_statuses(cwd, target, base, sha, page \\ 1, acc \\ []) do
    path = "#{base}/commits/#{URI.encode_www_form(sha)}/status?limit=#{@page}&page=#{page}"

    with {:ok, body, meta} <- Forgejo.api(cwd, target, path) do
      case JSON.decode(body) do
        {:ok, %{} = combined} ->
          rows = Enum.filter(combined["statuses"] || [], &is_map/1)
          acc = acc ++ rows

          more? =
            case Map.get(meta, :total) do
              total when is_integer(total) -> rows != [] and length(acc) < total
              _ -> length(rows) >= @page
            end

          cond do
            not more? -> {:ok, latest_per_context(acc)}
            page >= @max_pages -> {:error, {:failed, "Too many commit statuses to read."}}
            true -> commit_statuses(cwd, target, base, sha, page + 1, acc)
          end

        _ ->
          {:error, {:failed, "Forgejo answered in an unexpected shape."}}
      end
    end
  end

  # Replies to a review's thread are its comments, not reviews of their own. A pending
  # review's drafts are readable by its author but not yet said.
  defp review_comments(cwd, target, base, number, reviews) do
    reviews
    |> Enum.reject(&(&1["state"] == "PENDING"))
    |> Enum.filter(&((&1["comments_count"] || 0) > 0 and is_integer(&1["id"])))
    |> Enum.sort_by(&(epoch(&1["submitted_at"]) || 0), :desc)
    |> Enum.take(@review_comment_reads)
    |> Enum.reduce_while({:ok, []}, fn review, {:ok, acc} ->
      case list(cwd, target, "#{base}/pulls/#{number}/reviews/#{review["id"]}/comments") do
        {:ok, rows} -> {:cont, {:ok, acc ++ rows}}
        error -> {:halt, error}
      end
    end)
  end

  # The newest published review or comment by someone trusted (`activity`) and the
  # newest by the signed-in account (`ownActivity`), as `%{"at", "author", "kind",
  # "state"}` (and the `"excerpt"` a wake quotes) or nil; and the newest review and newest comment of each (`activities`,
  # `ownActivities`), which `HalC2.PullRequests.Wakes` tells apart.
  defp activity(reviews, comments, viewer, trusted) do
    viewer = down(viewer || "")

    reviews =
      for review <- reviews,
          review["state"] in ~w(APPROVED REQUEST_CHANGES COMMENT),
          at = utc(review["submitted_at"]),
          author = login(review["user"]),
          do: {author, at, "review", review_state(review["state"]), review["body"]}

    # A comment's news is when it last changed: an edit is news once, as a new
    # comment is (upstream #18120).
    comments =
      for comment <- comments,
          at =
            Enum.max_by(
              [utc(comment["created_at"]), utc(comment["updated_at"])] |> Enum.reject(&is_nil/1),
              &(epoch(&1) || 0),
              fn -> nil end
            ),
          author = login(comment["user"]),
          do: {author, at, "comment", nil, comment["body"]}

    {own, others} =
      Enum.split_with(reviews ++ comments, fn {author, _, _, _, _} -> down(author) == viewer end)

    trusted = Enum.filter(others, fn {author, _, _, _, _} -> down(author) in trusted end)

    %{
      "activity" => newest(trusted),
      "ownActivity" => newest(own),
      "activities" => newest_of_each_kind(trusted),
      "ownActivities" => newest_of_each_kind(own),
      # Comment times here are edit times; a snapshot without this was synced
      # under the creation-time stamp (`Wakes.advance_activity/3`).
      "commentStamp" => "edited"
    }
  end

  defp newest_of_each_kind(activities) do
    activities
    |> Enum.group_by(fn {_, _, kind, _, _} -> kind end)
    |> Enum.map(fn {_, of_kind} -> newest(of_kind) end)
    |> Enum.sort_by(&(epoch(&1["at"]) || 0))
  end

  defp review_state("APPROVED"), do: "approved"
  defp review_state("REQUEST_CHANGES"), do: "changes_requested"
  defp review_state(_), do: "commented"

  defp newest(activities) do
    case Enum.max_by(activities, fn {_, at, _, _, _} -> epoch(at) || 0 end, fn -> nil end) do
      nil ->
        nil

      {author, at, kind, state, body} ->
        activity = %{"at" => at, "author" => author, "kind" => kind, "state" => state}

        case HalC2.PullRequests.Wakes.excerpt(body) do
          nil -> activity
          excerpt -> Map.put(activity, "excerpt", excerpt)
        end
    end
  end

  # Who the repository lists as collaborators, `{:ok, logins, shown?}`; none when the
  # account may not see them. Another failure is an error: a missing collaborator would
  # read as a stranger. `shown?` is whether the answer showed the repository exists: a
  # list does, and so does a 403 (an account that may read it but not its
  # collaborators); a 404 does not, as Forgejo and Gitea answer it for a repository this
  # account may not see, nor does a refused sign-in.
  defp shown_collaborators(cwd, target, repository) do
    case pages(cwd, target, "repos/#{Forgejo.encode_repository(repository)}/collaborators") do
      {:ok, rows} ->
        {:ok, rows |> MapSet.new(&down(login(&1) || "")) |> MapSet.delete(""), true}

      {:error, {:forbidden, _}} ->
        {:ok, MapSet.new(), true}

      {:error, {reason, _}} when reason in [:not_found, :unauthenticated] ->
        {:ok, MapSet.new(), false}

      error ->
        error
    end
  end

  defp collaborators(cwd, target, repository) do
    with {:ok, trusted, _shown?} <- shown_collaborators(cwd, target, repository),
         do: {:ok, trusted}
  end

  defp viewer(cwd, target) do
    case get(cwd, target, "user") do
      {:ok, %{"login" => login}} when is_binary(login) -> login
      _ -> nil
    end
  end

  # The signed-in account's login and immutable id, either nil unread.
  defp viewer_account(cwd, target) do
    case get(cwd, target, "user") do
      {:ok, %{"login" => login} = user} when is_binary(login) -> {login, account_id(user)}
      _ -> {nil, nil}
    end
  end

  # A Forgejo account's immutable id as a string, as `GitHub.trust/2`'s ids are.
  defp account_id(%{"id" => id}) when is_integer(id), do: Integer.to_string(id)
  defp account_id(%{"id" => id}) when is_binary(id), do: trimmed(id)
  defp account_id(_user), do: nil

  @doc """
  The account holding `login` on the pull request's server now, in the shape
  `GitHub.account/2` answers: `{:ok, %{"login", "id", "type"}}`, `{:ok, nil}` when no
  account holds it, or an error when it could not be read.
  """
  def account(ctx, login) do
    case get(ctx.cwd, target(ctx), "users/#{URI.encode(login, &URI.char_unreserved?/1)}") do
      {:ok, %{"login" => name} = user} when is_binary(name) ->
        {:ok, %{"login" => name, "id" => account_id(user), "type" => "User"}}

      {:ok, _} ->
        {:error, {:failed, "Forgejo answered in an unexpected shape."}}

      {:error, {:not_found, _}} ->
        {:ok, nil}

      error ->
        error
    end
  end

  # --- what a reviewer reads and posts ----------------------------------------------

  # `ctx` is `%{cwd, remote_url, repository, number}`: the checkout read through, its
  # remote, and the pull request.

  @actions ~w(merge close reopen update-branch)
  @verdicts ~w(approve request-changes comment)

  # What each merge method is called in Forgejo's merge request (`Do`).
  @merge_styles %{
    "merge" => "merge",
    "squash" => "squash",
    "rebase" => "rebase",
    "fast-forward" => "fast-forward-only"
  }

  @doc """
  What a Forgejo pull request can be asked to do here, in `GitHub.capabilities/0`'s
  shape. Who may do which of it, and which merge methods the repository allows, is the
  detail's (`detail/1`).
  """
  def capabilities,
    do: %{
      "diff" => false,
      "comment" => true,
      "actions" => @actions,
      "mergeMethods" => ~w(merge squash rebase fast-forward),
      "updateMethods" => ~w(merge rebase),
      "search" => false,
      "reactions" => true,
      "review" => %{
        "inlineComment" => true,
        "reply" => false,
        "resolve" => false,
        "verdicts" => @verdicts
      },
      "reviewers" => %{"request" => true, "listCandidates" => true},
      "labels" => true
    }

  @doc """
  The pull request in `PullRequestDetail`'s host fields: its title, body, author,
  branches, head, labels, size, the commit statuses of its head as `checks`, the
  reviewers asked for, who is signed in (`viewer`), what they may do
  (`viewerPermissions`) and the merge methods the repository allows
  (`mergeCapabilities`). The pull request, its repository and the account are read
  once each; with a repository that cannot be read nothing is offered, as what the
  account may do would be a guess.
  """
  def detail(ctx) do
    target = target(ctx)
    base = base(ctx)

    with {:ok, pull} <- pull(ctx) do
      repo =
        case repository(ctx) do
          {:ok, repo} -> repo
          _ -> nil
        end

      viewer = viewer(ctx.cwd, target)
      author = actor(pull["user"])

      {:ok,
       %{
         "number" => ctx.number,
         "title" => pull["title"],
         "body" => pull["body"] || "",
         "url" => pull["html_url"],
         "state" => state(pull),
         "isDraft" => draft?(pull),
         "mergeability" =>
           case pull["mergeable"] do
             true -> "mergeable"
             false -> "conflicting"
             _ -> "unknown"
           end,
         "author" => author,
         "headBranch" => Forgejo.head_branch(pull),
         "baseBranch" => get_in(pull, ["base", "ref"]),
         "headSha" => trimmed(get_in(pull, ["head", "sha"])),
         "baseSha" => trimmed(get_in(pull, ["base", "sha"])),
         "labels" =>
           for(
             l <- pull["labels"] || [],
             n = trimmed(l["name"]),
             do: %{"name" => n, "color" => trimmed(l["color"])}
           ),
         "additions" => pull["additions"] || 0,
         "deletions" => pull["deletions"] || 0,
         "changedFiles" => pull["changed_files"] || 0,
         "createdAt" => utc(pull["created_at"]) || utc(pull["updated_at"]),
         "updatedAt" => utc(pull["updated_at"]),
         "mergedAt" => utc(pull["merged_at"]),
         "closedAt" => utc(pull["closed_at"]),
         "baseComparison" => base_comparison(pull),
         "checks" =>
           case statuses(ctx.cwd, target, base, pull) do
             {:ok, checks} -> checks
             _ -> []
           end,
         "reviewers" => for(u <- pull["requested_reviewers"] || [], a = actor(u), do: a),
         "viewerPermissions" => permissions(pull, repo, viewer),
         "mergeCapabilities" => merge_capabilities(repo)
       }
       |> then(&if(viewer, do: Map.put(&1, "viewer", viewer), else: &1))}
    end
  end

  @doc "`PullRequestChecks`: whether the pull request is open, and its head's statuses."
  def checks(ctx) do
    with {:ok, pull} <- pull(ctx),
         {:ok, checks} <- statuses(ctx.cwd, target(ctx), base(ctx), pull),
         do: {:ok, %{"state" => state(pull), "checks" => checks}}
  end

  @doc """
  What the signed-in account may do with the pull request now, as `detail/1` reports
  it (`viewerPermissions`), with the repository read: `{:ok, permissions, repo}`. Every
  change asks it fresh rather than trusting the page.
  """
  def viewer_permissions(ctx) do
    with {:ok, pull, repo, viewer} <- standing(ctx),
         do: {:ok, permissions(pull, repo, viewer), repo}
  end

  # The pull request, its repository and the signed-in login (nil when the server does
  # not say, which grants nothing an author would have).
  defp standing(ctx) do
    with {:ok, pull} <- pull(ctx),
         {:ok, repo} <- repository(ctx) do
      {:ok, pull, repo, viewer(ctx.cwd, target(ctx))}
    end
  end

  defp pull(ctx) do
    case get(ctx.cwd, target(ctx), "#{base(ctx)}/pulls/#{ctx.number}") do
      {:ok, %{"number" => _} = pull} -> {:ok, pull}
      {:ok, _} -> {:error, {:failed, "Forgejo answered in an unexpected shape."}}
      error -> error
    end
  end

  defp repository(ctx) do
    case get(ctx.cwd, target(ctx), base(ctx)) do
      {:ok, %{} = repo} -> {:ok, repo}
      {:ok, _} -> {:error, {:failed, "Forgejo answered in an unexpected shape."}}
      error -> error
    end
  end

  # Forgejo's own rules: nothing changes in an archived repository; merging, updating
  # the branch and labels take push access; closing, reopening and asking for reviews
  # take push access or authorship; a locked conversation takes comments only from those
  # who may push; Forgejo refuses an approval or change request on one's own pull
  # request. A repository that could not be read (nil) grants nothing but the verdicts,
  # which Forgejo judges by authorship alone and refuses itself when archived.
  defp permissions(pull, repo, viewer) do
    push? = get_in(repo || %{}, ["permissions", "push"]) == true
    author = login(pull["user"])
    own? = viewer != nil and author != nil and down(author) == down(viewer)
    edit? = push? or own?
    verdicts = if(own?, do: ["comment"], else: @verdicts)

    if repo == nil or repo["archived"] == true do
      %{
        "actions" => [],
        "comment" => false,
        "resolve" => false,
        "verdicts" => if(repo == nil, do: verdicts, else: []),
        "requestReviewers" => false,
        "labels" => false,
        "updateMethods" => []
      }
    else
      %{
        "actions" =>
          for(a <- @actions, if(a in ~w(merge update-branch), do: push?, else: edit?), do: a),
        "comment" => pull["is_locked"] != true or push?,
        "resolve" => false,
        "verdicts" => verdicts,
        "requestReviewers" => edit?,
        "labels" => push?,
        "updateMethods" =>
          cond do
            not push? -> []
            repo["allow_rebase_update"] == true -> ~w(merge rebase)
            true -> ~w(merge)
          end
      }
    end
  end

  @doc """
  The merge methods the repository `repo` allows, as `PullRequestMergeCapabilities`. One
  the repository says nothing of is allowed, as Forgejo allows it by default, except
  fast-forward only, which older servers do not have. A repository that could not be
  read (nil) allows none.
  """
  def merge_capabilities(nil),
    do: %{"merge" => false, "squash" => false, "rebase" => false, "fast-forward" => false}

  def merge_capabilities(repo),
    do: %{
      "merge" => repo["allow_merge_commits"] != false,
      "squash" => repo["allow_squash_merge"] != false,
      "rebase" => repo["allow_rebase"] != false,
      "fast-forward" => repo["allow_fast_forward_only_merge"] == true
    }

  defp base_comparison(pull) do
    merge_base = trimmed(pull["merge_base"])
    base_sha = trimmed(get_in(pull, ["base", "sha"]))

    cond do
      merge_base == nil or base_sha == nil -> "unknown"
      merge_base == base_sha -> "up-to-date"
      true -> "behind"
    end
  end

  @doc """
  Takes `action` (`merge`, `close`, `reopen` or `update-branch`) on the pull request,
  the caller having checked the account may (`viewer_permissions/1`, whose read of the
  repository is `repo`). A merge uses `method` (one `repo` allows) and deletes the
  branch when the repository's setting says to; one Forgejo made but whose branch it
  could not delete is reported as made. A branch is updated by `update_method`. With
  `seen`, a full commit id, a merge is of that head or not made.
  """
  def action(ctx, repo, action, method \\ nil, update_method \\ nil, seen \\ nil)

  def action(ctx, repo, "merge", method, _update_method, seen) do
    method = method || "merge"
    delete? = repo["default_delete_branch_after_merge"] == true
    body = %{"Do" => @merge_styles[method], "delete_branch_after_merge" => delete?}

    case Forgejo.api(ctx.cwd, target(ctx), "#{base(ctx)}/pulls/#{ctx.number}/merge",
           method: "POST",
           body: if(seen, do: Map.put(body, "head_commit_id", seen), else: body)
         ) do
      {:ok, _, _} ->
        :ok

      error when seen != nil ->
        SeenCommit.settle(error, "merge", seen, fn -> merged_at(ctx, seen, error) end)

      error ->
        # Forgejo answers an error when it merged but could not delete the branch.
        case delete? && get(ctx.cwd, target(ctx), "#{base(ctx)}/pulls/#{ctx.number}") do
          {:ok, %{"merged" => true}} -> :ok
          _ -> error
        end
    end
  end

  def action(ctx, _repo, state, _method, _update_method, _seen) when state in ~w(close reopen) do
    with {:ok, _, _} <-
           Forgejo.api(ctx.cwd, target(ctx), "#{base(ctx)}/pulls/#{ctx.number}",
             method: "PATCH",
             body: %{"state" => if(state == "close", do: "closed", else: "open")}
           ),
         do: :ok
  end

  def action(ctx, _repo, "update-branch", _method, update_method, _seen) do
    style = if update_method == "rebase", do: "rebase", else: "merge"

    with {:ok, _, _} <-
           Forgejo.api(
             ctx.cwd,
             target(ctx),
             "#{base(ctx)}/pulls/#{ctx.number}/update?style=#{style}",
             method: "POST",
             body: %{}
           ),
         do: :ok
  end

  # What `SeenCommit.settle/4` goes by. The head of a merged pull request still moves with
  # its branch, so another one tells that somebody else merged it only where Forgejo refused
  # the merge (405, 409). An error it gives once it merged says nothing of whose merge it is.
  defp merged_at(ctx, seen, {:error, {_, detail}}) do
    with {:ok, pull} <- get(ctx.cwd, target(ctx), "#{base(ctx)}/pulls/#{ctx.number}") do
      merged? = pull["merged"] == true
      head = get_in(pull, ["head", "sha"])

      if merged? and not SeenCommit.head?(seen, head) and not (detail =~ ~r/HTTP 40[59]/),
        do: :unknown,
        else: {:ok, merged?, head}
    end
  end

  @doc "Posts `body` as a comment on the pull request's conversation."
  def comment(ctx, body) do
    with {:ok, _, _} <-
           Forgejo.api(ctx.cwd, target(ctx), "#{base(ctx)}/issues/#{ctx.number}/comments",
             method: "POST",
             body: %{"body" => body}
           ),
         do: :ok
  end

  @doc """
  Asks `reviewers` (`%{"kind" => "user" | "team", "id"}`) for a review of the pull
  request, or with `requested` false takes the request back.
  """
  def request_reviewers(ctx, reviewers, requested) do
    ids = fn kind -> for %{"kind" => ^kind, "id" => id} <- reviewers || [], do: id end

    with {:ok, _, _} <-
           Forgejo.api(
             ctx.cwd,
             target(ctx),
             "#{base(ctx)}/pulls/#{ctx.number}/requested_reviewers",
             method: if(requested == false, do: "DELETE", else: "POST"),
             body: %{"reviewers" => ids.("user"), "team_reviewers" => ids.("team")}
           ),
         do: :ok
  end

  @doc """
  Who a review may be asked of, as `GitHub.reviewer_candidates/2` answers it: whoever is
  already asked first, then those the repository may assign issues to, never the author.
  Forgejo gives its assignees in one answer, neither paged nor searched, so nobody is
  cut off, and a `query` narrows them here.
  """
  def reviewer_candidates(ctx, query \\ nil) do
    needle = down(trimmed(query) || "")

    with {:ok, pull} <- pull(ctx),
         {:ok, users} <- list(ctx.cwd, target(ctx), "#{base(ctx)}/assignees") do
      author = login(pull["user"])

      asked =
        for(u <- pull["requested_reviewers"] || [], a = actor(u), do: candidate(a, "user", true)) ++
          for t <- pull["requested_reviewers_teams"] || [], name = trimmed(t["name"]) do
            candidate(%{"login" => name, "name" => nil, "avatarUrl" => nil}, "team", true)
          end

      people = for u <- users, a = actor(u), do: candidate(a, "user", false)

      candidates =
        (asked ++ people)
        |> Enum.uniq_by(&{&1["kind"], &1["id"]})
        |> Enum.reject(&(&1["kind"] == "user" and &1["id"] == author))
        |> Enum.filter(&String.contains?(down("#{&1["login"]} #{&1["name"]}"), needle))

      {:ok, %{"candidates" => candidates, "truncated" => false}}
    end
  end

  defp candidate(actor, kind, requested?),
    do: Map.merge(actor, %{"id" => actor["login"], "kind" => kind, "isRequested" => requested?})

  @doc """
  The labels the pull request may carry, its repository's and its organization's, with
  the applied ones marked; an applied one neither list holds leads. A label is asked for
  by name, so a name both lists hold is one entry, the repository's.
  """
  def label_candidates(ctx) do
    with {:ok, pull} <- pull(ctx),
         {:ok, defined, truncated?} <- defined_labels(ctx) do
      worn = pull["labels"] || []
      applied = MapSet.new(worn, & &1["name"])
      known = MapSet.new(defined, & &1["name"])

      {:ok,
       %{
         "candidates" =>
           for l <-
                 Enum.uniq_by(Enum.reject(worn, &(&1["name"] in known)) ++ defined, & &1["name"]),
               name = trimmed(l["name"]) do
             %{
               "name" => name,
               "color" => trimmed(l["color"]),
               "description" => trimmed(l["description"]),
               "isApplied" => l["name"] in applied
             }
           end,
         "truncated" => truncated?
       }}
    end
  end

  @doc """
  Puts `labels` on the pull request, or takes them off, leaving every other label as it
  is. Labels go to Forgejo by id, and one the repository does not have changes nothing.
  One already taken off is nothing to do.
  """
  def set_labels(ctx, labels, true) do
    with {:ok, defined, _} <- defined_labels(ctx) do
      ids = for name <- labels, do: Enum.find_value(defined, &(&1["name"] == name && &1["id"]))

      if nil in ids do
        {:error, {:failed, "One or more requested labels could not be found."}}
      else
        with {:ok, _, _} <-
               Forgejo.api(ctx.cwd, target(ctx), "#{base(ctx)}/issues/#{ctx.number}/labels",
                 method: "POST",
                 body: %{"labels" => ids}
               ),
             do: :ok
      end
    end
  end

  def set_labels(ctx, labels, false) do
    with {:ok, pull} <- pull(ctx) do
      ids = for l <- pull["labels"] || [], l["name"] in labels, do: l["id"]

      Enum.reduce_while(ids, :ok, fn id, :ok ->
        path = "#{base(ctx)}/issues/#{ctx.number}/labels/#{id}"

        case Forgejo.api(ctx.cwd, target(ctx), path, method: "DELETE") do
          {:ok, _, _} -> {:cont, :ok}
          {:error, {:not_found, _}} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  # `{:ok, labels, cut_short?}`. An owner that is no organization has none of its own.
  # The repository's name may start with the path its server is mounted at.
  defp defined_labels(ctx) do
    [owner | _] = ctx.repository |> String.split("/") |> Enum.take(-2)
    owner = URI.encode(owner, &URI.char_unreserved?/1)

    with {:ok, own, cut?} <- labels(ctx, "#{base(ctx)}/labels") do
      case labels(ctx, "orgs/#{owner}/labels") do
        {:ok, shared, shared_cut?} -> {:ok, own ++ shared, cut? or shared_cut?}
        {:error, {reason, _}} when reason in [:not_found, :forbidden] -> {:ok, own, cut?}
        error -> error
      end
    end
  end

  defp labels(ctx, path), do: first_pages(ctx.cwd, target(ctx), path)

  @doc """
  What has been said on the pull request, in the fields `GitHub.activity/1` names
  them: `comments` holds its conversation comments (`kind` `"comment"`) and its
  reviews (`"review"`), each with `author.login`, `body` and `createdAt` (and the
  author's `association`, as `trust/2` judges it); each inline
  review comment is a `reviewThreads` entry of its own (`path`, `line`, `isResolved`,
  `comments`), as Forgejo's API does not group replies. An error when any of them
  cannot be read in full.
  """
  def activity(ctx) do
    target = target(ctx)
    base = base(ctx)

    # A review that cannot be read must not pass for one never posted: the code review
    # plugin reposts only when its own is absent.
    with {:ok, pull} <- get(ctx.cwd, target, "#{base}/pulls/#{ctx.number}"),
         {:ok, reviews} <- pages(ctx.cwd, target, "#{base}/pulls/#{ctx.number}/reviews"),
         {:ok, comments} <- issue_comments(ctx.cwd, target, base, ctx.number),
         {:ok, review_comments} <- review_comments(ctx.cwd, target, base, ctx.number, reviews) do
      # Collaborators that cannot be read count as none: their comments then pass
      # for a stranger's, which only keeps them from a review on this machine.
      collaborators =
        case collaborators(ctx.cwd, target, ctx.repository) do
          {:ok, collaborators} -> collaborators
          _ -> MapSet.new()
        end

      remark = fn kind, user, body, at ->
        remark(kind, user, association(user, owner(pull), collaborators), body, at)
      end

      remarks =
        for c <- comments,
            do: remark.("comment", c["user"], c["body"], c["created_at"])

      verdicts =
        for r <- reviews,
            r["state"] in ~w(APPROVED REQUEST_CHANGES COMMENT),
            do: remark.("review", r["user"], r["body"], r["submitted_at"])

      threads =
        for c <- review_comments do
          %{
            "path" => c["path"],
            "line" =>
              Enum.find([c["position"], c["original_position"]], &(is_integer(&1) and &1 > 0)),
            "isResolved" => c["resolver"] != nil,
            "comments" => [remark.("review", c["user"], c["body"], c["created_at"])]
          }
        end

      {:ok, %{"comments" => remarks ++ verdicts, "reviewThreads" => threads}}
    end
  end

  # Forgejo has no bots or mannequins: every author is a user.
  defp remark(kind, user, association, body, at),
    do: %{
      "kind" => kind,
      "author" => %{
        "login" => login(user),
        "id" => account_id(user || %{}),
        "type" => "User",
        "isUser" => true,
        "association" => association
      },
      "body" => body || "",
      "createdAt" => utc(at)
    }

  defp owner(pull), do: down(login(get_in(pull, ["base", "repo", "owner"])) || "")

  # A user's standing in the repository, as GitHub's `authorAssociation` names it.
  defp association(user, owner, collaborators) do
    name = down(login(user) || "")

    cond do
      name == "" -> "NONE"
      name == owner -> "OWNER"
      MapSet.member?(collaborators, name) -> "COLLABORATOR"
      true -> "NONE"
    end
  end

  # The conversation as the review page shows it is read up to this many entries.
  @conversation 500

  @doc """
  The pull request's conversation as the review page reads it (`PullRequestActivity`):
  its comments, published reviews and their line comments, oldest first, with their
  reactions and the pull request's commits. The first #{@conversation} entries are read,
  and `commentsTruncated` says when more follow. A review's id is `review:<id>`, as
  Forgejo numbers reviews and comments apart. Each line comment is a thread of its own:
  Forgejo's API does not say which one another answers.
  """
  def conversation(ctx) do
    target = target(ctx)
    base = base(ctx)
    pull_path = "#{base}/pulls/#{ctx.number}"

    [pull, reviews, comments, commits, reactions, viewer] =
      [
        fn -> pull(ctx) end,
        fn -> first_pages(ctx.cwd, target, "#{pull_path}/reviews") end,
        fn -> issue_comments(ctx.cwd, target, base, ctx.number) end,
        fn -> first_pages(ctx.cwd, target, "#{pull_path}/commits") end,
        fn -> first_pages(ctx.cwd, target, "#{base}/issues/#{ctx.number}/reactions") end,
        fn -> viewer(ctx.cwd, target) end
      ]
      |> Enum.map(&Task.async/1)
      |> Task.await_many(:infinity)

    with {:ok, pull} <- pull,
         {:ok, reviews, more_reviews?} <- reviews,
         {:ok, comments} <- comments,
         {:ok, commits, _} <- commits,
         {:ok, reactions, _} <- reactions,
         # A review asked for or not yet submitted has said nothing.
         reviews = Enum.reject(reviews, &(&1["state"] in ~w(PENDING REQUEST_REVIEW))),
         {:ok, lines, more_lines?} <- line_comments(ctx.cwd, target, pull_path, reviews) do
      opened = utc(pull["created_at"])

      # A review of line comments alone is told by those, as on GitHub.
      worded = Enum.reject(reviews, &(&1["state"] == "COMMENT" and trimmed(&1["body"]) == nil))

      said =
        (Enum.map(comments, &{&1["id"], entry("issue-comment", &1, opened)}) ++
           Enum.map(worded, &{review_comment_id(&1), review_entry(&1, opened)}) ++
           Enum.map(lines, &{&1["id"], entry("review-comment", &1, opened)}))
        |> Enum.sort_by(fn {_, entry} -> entry["createdAt"] end)

      shown = said |> Enum.take(@conversation) |> with_reactions(ctx.cwd, target, base, viewer)
      by_id = Map.new(shown, &{&1["id"], &1})
      counted = reviews |> Enum.map(&line_count/1) |> Enum.sum()

      {:ok,
       %{
         "author" => actor(pull["user"]),
         "reactions" => reactions(reactions, viewer),
         "comments" => shown,
         "commentCount" => max(length(said), length(comments) + length(worded) + counted),
         "commentsTruncated" => more_reviews? or more_lines? or length(said) > @conversation,
         "reviewThreads" =>
           for(line <- lines, said = by_id[to_string(line["id"])], do: thread(line, said)),
         "commits" => commits(commits)
       }}
    end
  end

  # The line comments of `reviews`, oldest review first, until they alone fill the
  # conversation; and whether any review was left unread for that.
  defp line_comments(cwd, target, pull_path, reviews) do
    reviews = Enum.filter(reviews, &(line_count(&1) > 0 and is_integer(&1["id"])))

    {read, _} =
      Enum.reduce_while(reviews, {[], 0}, fn review, {read, count} ->
        if count >= @conversation,
          do: {:halt, {read, count}},
          else: {:cont, {[review | read], count + line_count(review)}}
      end)

    read
    |> Enum.reverse()
    |> each(&list(cwd, target, "#{pull_path}/reviews/#{&1["id"]}/comments"))
    |> Enum.reduce_while({:ok, [], length(read) < length(reviews)}, fn
      {:ok, rows}, {:ok, acc, more?} -> {:cont, {:ok, acc ++ rows, more?}}
      error, _ -> {:halt, error}
    end)
  end

  defp line_count(%{"comments_count" => count}) when is_integer(count), do: count
  defp line_count(_), do: 0

  # `fun` over `rows` in order, a few requests at a time.
  defp each(rows, fun) do
    rows
    |> Task.async_stream(fun, max_concurrency: 4, timeout: :infinity)
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp entry(kind, comment, opened),
    do: %{
      "id" => to_string(comment["id"]),
      "kind" => kind,
      "author" => actor(comment["user"]),
      "body" => comment["body"] || "",
      "createdAt" => utc(comment["created_at"]) || opened,
      "url" => trimmed(comment["html_url"]),
      "path" => trimmed(comment["path"]),
      "reviewState" => nil
    }

  # A dismissed review reads as dismissed, whatever its verdict was (upstream #29567).
  defp review_entry(review, opened) do
    state =
      cond do
        review["dismissed"] == true -> "DISMISSED"
        review["state"] == "REQUEST_CHANGES" -> "CHANGES_REQUESTED"
        review["state"] == "COMMENT" -> "COMMENTED"
        true -> trimmed(review["state"])
      end

    "review"
    |> entry(review, opened)
    |> Map.merge(%{
      "id" => "review:#{review["id"]}",
      "createdAt" => utc(review["submitted_at"]) || opened,
      "reviewState" => state
    })
  end

  # A comment on a removed line has its place in `original_position` alone.
  defp thread(line, said) do
    {side, at} =
      case {line["position"], line["original_position"]} do
        {new, old} when new in [0, nil] and is_integer(old) and old > 0 -> {"left", old}
        {new, _} when is_integer(new) and new > 0 -> {"right", new}
        _ -> {"right", nil}
      end

    %{
      "id" => said["id"],
      "path" => said["path"] || "(unknown file)",
      "line" => at,
      "side" => side,
      "isResolved" => line["resolver"] != nil,
      "isOutdated" => false,
      "comments" => [Map.take(said, ~w(id author body createdAt url reactions))]
    }
  end

  # Oldest first; git's own order, which a server may answer in, starts at the head.
  defp commits(commits) do
    commits =
      case commits do
        [%{"parents" => [_ | _] = parents}, %{"sha" => second} | _] ->
          if Enum.any?(parents, &(&1["sha"] == second)), do: Enum.reverse(commits), else: commits

        _ ->
          commits
      end

    for commit <- commits, sha = trimmed(commit["sha"]) do
      %{
        "oid" => sha,
        "messageHeadline" =>
          (get_in(commit, ["commit", "message"]) || "") |> String.split("\n") |> hd(),
        "committedDate" =>
          utc(get_in(commit, ["commit", "committer", "date"])) || utc(commit["created"]),
        "authors" => for(a <- [actor(commit["author"])], a, do: a)
      }
    end
  end

  # --- reactions ----------------------------------------------------------------------

  @reactions [
    {"thumbs-up", "+1"},
    {"thumbs-down", "-1"},
    {"laugh", "laugh"},
    {"hooray", "hooray"},
    {"confused", "confused"},
    {"heart", "heart"},
    {"rocket", "rocket"},
    {"eyes", "eyes"}
  ]

  # No list of comments carries their reactions, so each entry's are asked for by the
  # comment it is on the host; a review that made none has none.
  defp with_reactions(said, cwd, target, base, viewer) do
    each(said, fn {id, entry} ->
      rows =
        with id when id != nil <- id,
             {:ok, rows} <- list(cwd, target, "#{base}/issues/comments/#{id}/reactions") do
          rows
        else
          nil ->
            []

          {:error, reason} ->
            Logger.debug("Forgejo reactions of comment #{id}: #{inspect(reason)}")
            []
        end

      Map.put(entry, "reactions", reactions(rows, viewer))
    end)
  end

  defp reactions(rows, viewer) do
    by_content = Enum.group_by(rows, & &1["content"], &login(&1["user"]))

    for {content, name} <- @reactions, logins = by_content[name] do
      {own, others} =
        Enum.split_with(logins, &(&1 != nil and viewer != nil and down(&1) == down(viewer)))

      %{
        "content" => content,
        "count" => length(logins),
        "actors" => Enum.reject(others, &is_nil/1),
        "viewerHasReacted" => own != []
      }
    end
  end

  # Forgejo keeps a review's reactions on the comment its words made, which only the
  # review's address names.
  defp review_comment_id(review) do
    case Regex.run(~r/#issuecomment-([1-9]\d*)$/, review["html_url"] || "") do
      [_, id] -> id
      nil -> nil
    end
  end

  @doc """
  Gives the signed-in account's reaction `content` to an entry of `conversation/1` by its
  id, or to the pull request itself without one, or takes it back.
  """
  def react(ctx, subject, content, reacted?) do
    with {:ok, path} <- reacted_to(ctx, subject),
         {:ok, name} <- reaction_name(content),
         {:ok, _, _} <-
           Forgejo.api(ctx.cwd, target(ctx), "#{base(ctx)}/issues/#{path}/reactions",
             method: if(reacted?, do: "POST", else: "DELETE"),
             body: %{"content" => name}
           ),
         do: :ok
  end

  defp reaction_name(content) do
    case List.keyfind(@reactions, content, 0) do
      {_, name} -> {:ok, name}
      nil -> {:error, {:failed, "Forgejo has no such reaction."}}
    end
  end

  defp reacted_to(ctx, nil), do: {:ok, ctx.number}

  defp reacted_to(ctx, "review:" <> id) do
    with true <- id =~ ~r/\A[1-9]\d*\z/ || {:error, {:failed, "Invalid Forgejo review ID."}},
         {:ok, review} <-
           get(ctx.cwd, target(ctx), "#{base(ctx)}/pulls/#{ctx.number}/reviews/#{id}") do
      case is_map(review) && review_comment_id(review) do
        id when is_binary(id) ->
          {:ok, "comments/#{id}"}

        _ ->
          {:error, {:failed, "Forgejo did not return a comment ID for this review."}}
      end
    end
  end

  defp reacted_to(_ctx, id) do
    if id =~ ~r/\A[1-9]\d*\z/,
      do: {:ok, "comments/#{id}"},
      else: {:error, {:failed, "Invalid Forgejo comment ID."}}
  end

  @doc "Who is signed in to the pull request's server, as `{:ok, login}`."
  def signed_in(ctx) do
    case get(ctx.cwd, target(ctx), "user") do
      {:ok, %{"login" => login}} when is_binary(login) -> {:ok, login}
      {:ok, _} -> {:error, {:failed, "Forgejo did not say who is signed in."}}
      error -> error
    end
  end

  # How many distinct suppliers of a head have their role read, as GitHub's: each is a
  # request of its own, and one past them keeps no role.
  @committer_roles 10

  @doc """
  Who stands behind the pull request, in the shape `GitHub.trust/2` answers. An
  actor's `association` is `OWNER` for the repository's owner, `COLLABORATOR` for one
  of its collaborators and `NONE` otherwise; Forgejo has no bots or mannequins, so
  every actor is a user, its `id` the account's immutable numeric id as a string and
  its `type` `"User"`. `role` is read for the author and whoever supplied the commits,
  where they are collaborators, and named as GitHub names it; nil where Forgejo would
  not say, as it tells another account's only to one that administers the repository.
  `committers` are the distinct accounts that supplied the
  head's commits (all of them: `committersComplete` is true, and a read that cannot
  finish is an error): a commit's signer where Forgejo verified its signature, else
  whoever can push to the head repository, no one added on a branch of the
  repository itself and the owner of a fork, which `committersInferred` tells, as
  anyone the owner lets push to the fork may have supplied it; Forgejo's timeline names no force-pusher,
  so `pusher` is nil. `mergeBase` is the merge-base Forgejo keeps for the pull
  request, which it updates as the head or the base moves. `labeled` is whoever last added `label` and `requested`
  whoever last asked the signed-in account for a review, from the pull request's
  timeline, with `tied` naming anyone else who did the same within that second.
  """
  def trust(ctx, label \\ nil) do
    target = target(ctx)
    base = base(ctx)

    with {:ok, %{"number" => _} = pull} <- get(ctx.cwd, target, "#{base}/pulls/#{ctx.number}"),
         {:ok, collaborators} <- collaborators(ctx.cwd, target, ctx.repository),
         {:ok, events} <- timeline(ctx.cwd, target, base, ctx.number),
         {:ok, comments} <- issue_comments(ctx.cwd, target, base, ctx.number),
         {:ok, commits} <- pages(ctx.cwd, target, "#{base}/pulls/#{ctx.number}/commits") do
      {viewer, viewer_id} = viewer_account(ctx.cwd, target)
      association = &association(&1, owner(pull), collaborators)

      as_actor = fn user ->
        case login(user) do
          nil ->
            nil

          name ->
            %{
              "login" => name,
              "id" => account_id(user),
              "type" => "User",
              "isBot" => false,
              "isUser" => true,
              "association" => association.(user),
              "role" => nil
            }
        end
      end

      label = label && trimmed(label)

      labeled =
        label &&
          last_event(
            events,
            &(&1["type"] == "label" and &1["body"] == "1" and
                down(trimmed(get_in(&1, ["label", "name"])) || "") == down(label)),
            as_actor
          )

      requested =
        viewer &&
          last_event(
            events,
            &(&1["type"] == "review_request" and &1["removed_assignee"] != true and
                down(login(&1["assignee"]) || "") == down(viewer)),
            as_actor
          )

      head_repo = get_in(pull, ["head", "repo"])
      base_repo = get_in(pull, ["base", "repo"])

      # Whoever can push to the head repository, for a commit no signature vouches
      # for: no one added on a branch of the repository itself, which only its
      # writers can push to; the owner of a fork; someone unknown when the fork or
      # its owner is gone.
      pushers =
        cond do
          is_map(head_repo) and is_map(base_repo) and head_repo["id"] != nil and
              head_repo["id"] == base_repo["id"] ->
            :writers

          actor = is_map(head_repo) && as_actor.(head_repo["owner"]) ->
            actor

          true ->
            %{"login" => nil}
        end

      supplied = Enum.map(commits, &supplier(&1, as_actor))
      author = with_role(as_actor.(pull["user"]), ctx)

      committers =
        supplied
        |> Enum.map(&if(&1 == :pushers, do: pushers, else: &1))
        |> Enum.reject(&(&1 == :writers))
        |> Enum.uniq_by(&committer_key/1)
        |> Enum.with_index()
        |> Enum.map(fn {committer, index} ->
          cond do
            is_binary(committer["id"]) and committer["id"] == author["id"] -> author
            index < @committer_roles -> with_role(committer, ctx)
            true -> committer
          end
        end)

      {:ok,
       %{
         "viewer" => viewer,
         "viewerId" => viewer_id,
         "author" => author,
         "isCrossRepository" =>
           is_map(head_repo) and is_map(base_repo) and head_repo["id"] != base_repo["id"],
         "headOwner" => login(get_in(pull, ["head", "repo", "owner"])),
         "headOwnerId" => account_id(get_in(pull, ["head", "repo", "owner"]) || %{}),
         "headOwnerType" => "User",
         "headSha" => trimmed(get_in(pull, ["head", "sha"])),
         "baseRef" => trimmed(get_in(pull, ["base", "ref"])),
         "baseSha" => trimmed(get_in(pull, ["base", "sha"])),
         "mergeBase" => trimmed(pull["merge_base"]),
         "committers" => committers,
         "committersComplete" => true,
         "committersInferred" => :pushers in supplied and pushers != :writers,
         "pusher" => nil,
         "comments" =>
           for(
             c <- comments,
             actor = as_actor.(c["user"]),
             do:
               Map.merge(actor, %{"body" => c["body"] || "", "createdAt" => utc(c["created_at"])})
           ),
         "labeled" => labeled,
         "requested" => requested
       }}
    end
  end

  # `actor` with its `role`, where it is a collaborator: Forgejo lists one whatever they
  # can do, so what they can is read on its own. It is read by login, so it is the
  # actor's only when Forgejo says it is of the account with the actor's id.
  defp with_role(%{"association" => "COLLABORATOR", "id" => own} = actor, ctx)
       when is_binary(own) do
    login = URI.encode(actor["login"], &URI.char_unreserved?/1)

    with {:ok, %{"user" => %{} = user, "permission" => permission}} <-
           get(ctx.cwd, target(ctx), "#{base(ctx)}/collaborators/#{login}/permission"),
         ^own <- account_id(user) do
      Map.put(actor, "role", role(permission))
    else
      _ -> actor
    end
  end

  defp with_role(actor, _ctx), do: actor

  @doc """
  What `actors` can do in the repository, as `GitHub.roles/2` answers it. Only a
  collaborator's is read, and Forgejo tells it only to one that administers the
  repository.
  """
  def roles(ctx, actors) do
    asked =
      actors
      |> Enum.filter(&(&1["association"] == "COLLABORATOR"))
      |> Enum.take(@committer_roles)

    {:ok,
     for(
       actor <- asked,
       %{"id" => id, "role" => role} when is_binary(role) <- [with_role(actor, ctx)],
       into: %{},
       do: {id, role}
     )}
  end

  # Forgejo's access modes by the names GitHub gives the same roles.
  defp role("owner"), do: "admin"
  defp role(mode) when mode in ~w(admin write read none), do: mode
  defp role(_mode), do: nil

  # Who supplied one Forgejo commit. Where Forgejo verified its signature
  # (`commit.verification.verified`) and `verification.signer.username` names the
  # signing account, that signer, matched against the committer (or author) user object
  # for its immutable id; a signer neither is stays unknown. Any other commit, a verified
  # one whose signer is unnamed included, is `:pushers`: Forgejo verifies a commit its
  # instance key signed whatever committer email it carries, and the API names no
  # username for that signer (nor, on Gitea, for any), so an email never names one.
  defp supplier(commit, as_actor) when is_map(commit) do
    with %{"verified" => true} = verification <- get_in(commit, ["commit", "verification"]),
         signer when is_binary(signer) <- trimmed(get_in(verification, ["signer", "username"])) do
      committer = as_actor.(commit["committer"])
      author = as_actor.(commit["author"])

      cond do
        committer && down(committer["login"] || "") == down(signer) -> committer
        author && down(author["login"] || "") == down(signer) -> author
        true -> %{"login" => nil}
      end
    else
      _unsigned_or_unnamed -> :pushers
    end
  end

  defp supplier(_commit, _as_actor), do: :pushers

  defp committer_key(%{"id" => id}) when is_binary(id), do: {:id, id}
  defp committer_key(%{"login" => login}), do: {:login, login}

  # The newest matching timeline event's actor with its `createdAt`; the others at
  # that second by someone else are `tied`, as GitHub's are. Nil when none matches.
  defp last_event(events, match?, as_actor) do
    matching = Enum.filter(events, &(is_map(&1) and match?.(&1)))

    case matching do
      [] ->
        nil

      _ ->
        at = fn e -> epoch(utc(e["created_at"])) || 0 end
        latest = matching |> Enum.map(at) |> Enum.max()
        [last | tied] = matching |> Enum.filter(&(at.(&1) == latest)) |> Enum.reverse()

        with %{} = actor <- as_actor.(last["user"]) do
          actor = Map.put(actor, "createdAt", utc(last["created_at"]))

          others =
            tied
            |> Enum.map(&(as_actor.(&1["user"]) || %{"login" => nil}))
            |> Enum.reject(&(&1["login"] != nil and down(&1["login"]) == down(actor["login"])))
            |> Enum.uniq_by(& &1["login"])

          if others == [], do: actor, else: Map.put(actor, "tied", others)
        end
    end
  end

  @doc "The pull request's `{additions, deletions}`, or nil when it cannot be read."
  def stats(ctx) do
    case get(ctx.cwd, target(ctx), "#{base(ctx)}/pulls/#{ctx.number}") do
      {:ok, %{"additions" => a, "deletions" => d}} when is_integer(a) and is_integer(d) -> {a, d}
      _ -> nil
    end
  end

  @doc "The lines each changed file adds and removes, as `HalC2.PullRequests.GitHub.file_lines/1`."
  def file_lines(ctx) do
    path = "#{base(ctx)}/pulls/#{ctx.number}/files"

    with {:ok, files, _more?} <- first_pages(ctx.cwd, target(ctx), path) do
      {:ok,
       for(
         %{"filename" => name} = f <- files,
         do: {name, f["additions"] || 0, f["deletions"] || 0}
       ), stats(ctx)}
    end
  end

  @doc """
  Posts a review (`verdict` `approve`, `request-changes` or `comment`) with `body` and
  inline `comments` (`%{"path", "body", "position"}`, a position as
  `HalC2.PullRequests.GitHub.submit_review/5` takes it) on commit `commit_id`. Forgejo
  places a comment by its line in the new file, or in the old one for a deleted line.
  Refused while the signed-in account has a pending review on the pull request, which
  Forgejo would publish the review's comments into: it may be the user's draft. When
  the post fails, the pending review it left is deleted, so no comment of a failed post
  is published by a later one; one that could not be deleted then is deleted by the
  next attempt, as its comments are all this review's. One it cannot tell is its own
  (one with no comments staged) is left, and the failure says so.
  """
  def submit_review(ctx, verdict, body, comments, commit_id \\ nil) do
    review =
      %{
        "event" =>
          %{
            "approve" => "APPROVED",
            "request-changes" => "REQUEST_CHANGES",
            "comment" => "COMMENT"
          }[
            verdict
          ],
        "body" => body,
        "comments" =>
          for c <- comments do
            place =
              case c["position"] do
                %{"kind" => "deleted", "oldLine" => line} ->
                  %{"old_position" => line}

                %{"kind" => "context", "side" => "left", "oldLine" => line} ->
                  %{"old_position" => line}

                %{"newLine" => line} ->
                  %{"new_position" => line}
              end

            Map.merge(%{"path" => c["path"], "body" => c["body"]}, place)
          end
      }
      |> then(&if(is_binary(commit_id), do: Map.put(&1, "commit_id", commit_id), else: &1))

    posted = MapSet.new(review["comments"], &{&1["path"], &1["body"]})

    with {:ok, reviews} <- pending(ctx),
         [] <- Enum.reject(reviews, &discard_own(ctx, &1, posted)) do
      case Forgejo.api(ctx.cwd, target(ctx), "#{base(ctx)}/pulls/#{ctx.number}/reviews",
             method: "POST",
             body: review
           ) do
        {:ok, _, _} ->
          :ok

        error ->
          if discard_failed(ctx, posted), do: error, else: left_pending(error)
      end
    else
      [_ | _] ->
        {:error,
         {:failed,
          "Your Forgejo account has a pending review on this pull request, which this " <>
            "review's comments would be published into. It may be a draft of yours, or " <>
            "left over from an earlier post of this plugin's that failed. Submit or " <>
            "discard it in Forgejo, and the review is posted on the next attempt."}}

      error ->
        error
    end
  end

  # The pending reviews of the signed-in account. Forgejo stages a review's comments in
  # one before it publishes them; while one stands, a post adds to it.
  defp pending(ctx) do
    with {:ok, viewer} <- signed_in(ctx),
         {:ok, reviews} <- pages(ctx.cwd, target(ctx), "#{base(ctx)}/pulls/#{ctx.number}/reviews") do
      {:ok,
       for(
         r <- reviews,
         r["state"] == "PENDING",
         is_integer(r["id"]),
         down(login(r["user"]) || "") == down(viewer),
         do: r
       )}
    end
  end

  # Forgejo keeps a failed post's staged comments in a pending review, and while it
  # stands the next post fails as well. There was none before the post, so one now is
  # the post's own, or one the user began meanwhile.
  # True when none is left: one with no comments staged, or any not all this review's,
  # is not this review's to delete.
  defp discard_failed(ctx, posted) do
    case pending(ctx) do
      {:ok, reviews} -> Enum.all?(reviews, &discard_own(ctx, &1, posted))
      _ -> false
    end
  end

  # The post's failure, saying the pending review it may have left stands: the next post
  # is refused until the user discards it.
  defp left_pending({:error, {kind, message}}) when is_binary(message),
    do:
      {:error,
       {kind,
        message <>
          " It may have left a pending review on the pull request that could not be " <>
          "cleared. Discard it in Forgejo before the review is posted again."}}

  defp left_pending(error), do: error

  # Deletes pending review `r` when it stages comments and all of them are among
  # `posted` (`{path, body}`): a failed post of this review left it. True once it is gone.
  defp discard_own(ctx, r, posted) do
    path = "#{base(ctx)}/pulls/#{ctx.number}/reviews/#{r["id"]}"

    with {:ok, [_ | _] = staged} <- list(ctx.cwd, target(ctx), "#{path}/comments"),
         true <- Enum.all?(staged, &MapSet.member?(posted, {&1["path"], &1["body"]})),
         {:ok, _, _} <- Forgejo.api(ctx.cwd, target(ctx), path, method: "DELETE") do
      true
    else
      _ -> false
    end
  end

  @doc """
  How a clone of the repository fetches it over HTTP from the server the pull
  request's API is read on: `%{"url", "username", "token", "server"}`, the token fj
  signs in with for git's credential prompt, and `server` the address it was issued
  for, which git may fetch from alone with it. The token is nil under tea, which keeps
  its own, and for a server over plain HTTP other than this machine, which would show
  it to the network.
  """
  def fetch_access(ctx) do
    with {:ok, resolved} <- Forgejo.resolve(ctx.cwd, target(ctx)) do
      server = Forgejo.api_base_url(resolved.base_url)

      token =
        with :fj <- resolved.command,
             true <- Forgejo.token_safe?(resolved.base_url),
             true <- Forgejo.token_safe?(server),
             {:ok, keys} <- Forgejo.keys(),
             token when is_binary(token) <- get_in(keys, ["hosts", resolved.login, "token"]),
             do: token,
             else: (_ -> nil)

      {:ok,
       %{
         "url" => "#{resolved.base_url}/#{resolved.repository}.git",
         "username" => "hal-c2",
         "token" => token,
         "server" => server
       }}
    end
  end

  # The head's statuses, as checks. One without a context still counts, under a
  # name of its own, as a check needs one.
  defp statuses(cwd, target, base, pull) do
    with {:ok, statuses} <- commit_statuses(cwd, target, base, get_in(pull, ["head", "sha"])) do
      {:ok,
       for(
         s <- statuses,
         do: %{
           "name" => trimmed(s["context"]) || "Commit status",
           "status" => check_status(s),
           "description" => s["description"],
           "url" => check_url(s, pull)
         }
       )}
    end
  end

  defp target(ctx), do: [remote_url: ctx[:remote_url], repository: ctx.repository]
  defp base(ctx), do: "repos/#{Forgejo.encode_repository(ctx.repository)}"

  # --- reading ------------------------------------------------------------------------

  defp get(cwd, target, path) do
    with {:ok, body, _} <- Forgejo.api(cwd, target, path) do
      case JSON.decode(body) do
        {:ok, data} -> {:ok, data}
        _ -> {:error, {:failed, "Forgejo answered in an unexpected shape."}}
      end
    end
  end

  # A list's rows, `{:ok, rows, meta}` (`meta` as `Forgejo.api/4` answers it).
  defp list_page(cwd, target, path) do
    with {:ok, body, meta} <- Forgejo.api(cwd, target, path) do
      case JSON.decode(body) do
        {:ok, rows} when is_list(rows) -> {:ok, Enum.filter(rows, &is_map/1), meta}
        # Go writes a list with nothing in it as null.
        {:ok, nil} -> {:ok, [], meta}
        _ -> {:error, {:failed, "Forgejo answered in an unexpected shape."}}
      end
    end
  end

  defp list(cwd, target, path) do
    with {:ok, rows, _} <- list_page(cwd, target, path), do: {:ok, rows}
  end

  # An issue's comments come in one answer: the endpoint takes `since` and `before`, not
  # `page` and `limit`, so paging it would read the whole list again on every page.
  defp issue_comments(cwd, target, base, number),
    do: list(cwd, target, "#{base}/issues/#{number}/comments")

  # Every page of a paginated list, `{:ok, rows}`, up to `@max_pages` of them, or an
  # error when more are known to follow: a short history is not a complete one. A
  # `rel="next"` link, or the total (`X-Total-Count`), says whether more follow; with
  # neither, a full page does. The total counts rows the server pages but hides, such
  # as other accounts' pending reviews, so a page may be short or empty with more to
  # come: pages are counted against it, at the server's page size (`size`), which may
  # be below the `limit` asked for. A short page is read as the last only once that
  # size is known. A total that changes between pages means the list changed while it
  # was read, and a row may have moved to a page already read: that read is an error.
  defp pages(cwd, target, path) do
    case first_pages(cwd, target, path) do
      {:ok, _, true} -> {:error, {:failed, "Too many pages to read from Forgejo."}}
      {:ok, rows, false} -> {:ok, rows}
      error -> error
    end
  end

  # As `pages/3`, but a list longer than `@max_pages` is its first pages:
  # `{:ok, rows, more?}`.
  defp first_pages(cwd, target, path, page \\ 1, acc \\ [], size \\ nil, first \\ nil) do
    separator = if String.contains?(path, "?"), do: "&", else: "?"

    with {:ok, rows, meta} <-
           list_page(cwd, target, "#{path}#{separator}limit=#{@page}&page=#{page}") do
      acc = acc ++ rows
      total = Map.get(meta, :total)
      link = Map.get(meta, :link)
      first = first || total

      size =
        cond do
          size -> size
          length(rows) >= @page -> @page
          is_integer(total) and length(acc) < total -> page_size(cwd, target)
          true -> nil
        end

      more? =
        cond do
          is_binary(link) and link != "" -> String.contains?(link, ~s(rel="next"))
          not is_integer(total) -> length(rows) >= @page
          length(acc) >= total -> false
          is_integer(size) -> page * size < total
          true -> :unknown
        end

      cond do
        total != first -> {:error, {:failed, "Forgejo's list changed while it was read."}}
        more? == :unknown -> {:error, {:failed, "Forgejo's list could not be read to its end."}}
        not more? -> {:ok, acc, false}
        page >= @max_pages -> {:ok, acc, true}
        true -> first_pages(cwd, target, path, page + 1, acc, size, first)
      end
    end
  end

  # The pull request's timeline. Forgejo pages it without a total (its `X-Total-Count`
  # counts the page) or a `rel="next"` link, and leaves review line comments out of each
  # page after reading it, so a short page, even an empty one, may have more after it.
  # The reviews' line comments (`hidden`) are as many rows as it can leave out: a page
  # is the last when it is short by more than are left.
  defp timeline(cwd, target, base, number) do
    with {:ok, reviews} <- pages(cwd, target, "#{base}/pulls/#{number}/reviews") do
      hidden =
        reviews
        |> Enum.map(&if(is_integer(&1["comments_count"]), do: &1["comments_count"], else: 0))
        |> Enum.sum()

      size = page_size(cwd, target) || @page
      timeline_pages(cwd, target, "#{base}/issues/#{number}/timeline", size, hidden, 1, [])
    end
  end

  defp timeline_pages(cwd, target, path, size, hidden, page, acc) do
    with {:ok, rows, _} <- list_page(cwd, target, "#{path}?limit=#{size}&page=#{page}") do
      acc = acc ++ rows
      short = max(size - length(rows), 0)

      cond do
        short > hidden -> {:ok, acc}
        page >= @max_pages -> {:error, {:failed, "Too many pages to read from Forgejo."}}
        true -> timeline_pages(cwd, target, path, size, hidden - short, page + 1, acc)
      end
    end
  end

  # How many rows the server serves a page at most, or nil when it does not say.
  defp page_size(cwd, target) do
    case get(cwd, target, "settings/api") do
      {:ok, %{"max_response_items" => max}} when is_integer(max) and max > 0 -> min(max, @page)
      _ -> nil
    end
  end

  defp actor(%{} = user) do
    case login(user) do
      nil ->
        nil

      login ->
        %{
          "login" => login,
          "name" => trimmed(user["full_name"]),
          "avatarUrl" => trimmed(user["avatar_url"])
        }
    end
  end

  defp actor(_), do: nil

  defp login(%{"login" => login}), do: trimmed(login)
  defp login(_), do: nil

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp trimmed(_), do: nil

  defp down(text), do: String.downcase(text)

  # Forgejo writes times in the server's zone; snapshots hold them in UTC. Forgejo's
  # zero time (`0001-01-01…`) is no time.
  defp utc(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, %DateTime{year: year} = at, _offset} when year > 1970 ->
        at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

      _ ->
        nil
    end
  end

  defp utc(_), do: nil

  defp epoch(at), do: HalC2.Projection.JS.epoch_ms(at)
end
