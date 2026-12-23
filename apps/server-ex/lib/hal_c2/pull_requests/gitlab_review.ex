defmodule HalC2.PullRequests.GitLabReview do
  @moduledoc """
  Sends a review of a GitLab merge request (`pullRequests.submitReview`).

  GitLab has no request that takes a whole review: a request for changes, each line
  comment, the summary and the approval are requests of their own, with nothing to undo
  the ones that went through. (Its draft notes do publish together, but along with every
  other draft the user has on the merge request.) So the order carries the promise: an
  approval goes last, once GitLab has confirmed every remark, and for the commit the
  review is of, which GitLab refuses if the merge request has moved on. A request for
  changes goes first, as a server that cannot take one refuses it before anything shows.

  Any of those requests can fail, and the MC can die between two of them or while one is
  under way. What was sent is therefore written down in the store's `meta` before the
  first request and after each one: the newest note the merge request had, and the note
  each remark became. Sending the review again skips the remarks written down and looks
  among the user's notes since then for any that arrived without an answer, so it posts
  only what is missing. The one gap is a request GitLab carries out only after that look.

  A review sent whole leaves its record for ten minutes, in which a review that says just
  the same posts none of it again and only gives its verdict: that is the client asking
  once more because the MC died before it could answer.
  """

  alias HalC2.PullRequests.{GitLab, Hosts}
  alias HalC2.Store
  require Logger

  @page 100
  @pages 50
  @resend_seconds 600
  @unrecorded "This environment could not keep its record of what it sends, so nothing was sent."

  # One document, so a server without the second mutation refuses the first with it.
  @request_changes """
  mutation($projectPath: ID!, $iid: String!, $viewer: [String!]!) {
    reviewer: mergeRequestSetReviewers(
      input: {projectPath: $projectPath, iid: $iid, reviewerUsernames: $viewer, operationMode: APPEND}
    ) { errors }
    changes: mergeRequestRequestChanges(input: {projectPath: $projectPath, iid: $iid}) { errors }
  }
  """

  # What GitLab answers a request for changes from a user it could not make a reviewer, as
  # where a merge request has one reviewer at most and somebody else is it. It has taken
  # and announced the request by then; only its list of reviewers does not show it.
  @no_reviewer "Reviewer not found"

  # The notes GitLab writes itself when a user gives a verdict, in every language.
  @asked "requested changes"
  @approved "approved this merge request"

  @doc """
  Sends `review` (`PullRequestSubmitReviewInput`) of `project`'s merge request `number`:
  `:ok`, or `{:error, {reason, detail}}`, where `detail` says what was posted before it
  failed. One review of a merge request is sent at a time.
  """
  def submit(project, number, review) do
    with {:ok, viewer} <- Hosts.viewer(project) do
      key = key(project, number, viewer)
      send = fn -> send_review(project, number, viewer, key, review) end

      case :global.trans({key, self()}, send, [node()], 0) do
        :aborted -> failed("Another review of this merge request is still being sent.")
        sent -> sent
      end
    end
  end

  defp send_review(project, number, viewer, key, review) do
    remarks = remarks(review)

    with {:ok, mr} <- GitLab.merge_request(project, number),
         {:ok, refs, head} <- revisions(mr, review),
         {:ok, remarks} <- placed(project, number, remarks, refs),
         {:ok, record} <- begin(project, number, viewer, key, remarks) do
      sending = %{
        project: project,
        number: number,
        viewer: viewer,
        key: key,
        verdict: review["verdict"],
        head: head,
        remarks: remarks
      }

      case send_pieces(sending, record) do
        {:ok, record} ->
          finish(sending, record)
          :ok

        {:error, failure, record} ->
          {:error, told(sending, record, failure)}
      end
    end
  end

  defp send_pieces(sending, record) do
    with {:ok, record} <- request_changes(sending, record),
         {:ok, record} <- post_remarks(sending, record),
         do: approve(sending, record)
  end

  # --- the remarks ----------------------------------------------------------------

  # The review's line comments in order, then its summary, each with the id its record
  # goes by. The same remark written twice is two, so the id counts them.
  defp remarks(review) do
    lines =
      for comment <- review["comments"] || [] do
        %{
          kind: :line,
          path: comment["path"],
          old_path: comment["oldPath"] || comment["path"],
          position: comment["position"],
          start: comment["startPosition"],
          body: comment["body"]
        }
      end

    body = review["body"] || ""
    summary = if String.trim(body) == "", do: [], else: [%{kind: :summary, body: body}]

    {remarks, _} =
      Enum.map_reduce(lines ++ summary, %{}, fn remark, seen ->
        nth = Map.get(seen, remark, 0)

        {Map.put(remark, :id, digest([inspect_remark(remark), nth])),
         Map.put(seen, remark, nth + 1)}
      end)

    remarks
  end

  defp inspect_remark(%{kind: :summary, body: body}), do: ["summary", body]

  defp inspect_remark(remark),
    do: [
      "line",
      remark.path,
      coordinates(remark.position),
      coordinates(remark.start),
      remark.body
    ]

  defp digest(term),
    do: :crypto.hash(:sha256, JSON.encode!(term)) |> Base.encode16(case: :lower)

  # The commit the review is of. A client that names one saw that one, and an approval or
  # a remark on a line holds for no other; a summary alone does.
  defp revisions(mr, review) do
    refs = GitLab.diff_refs(mr)
    head = (refs && refs.head) || mr["sha"]
    lines? = (review["comments"] || []) != []
    seen = if lines? or review["verdict"] == "approve", do: review["commitId"]

    cond do
      refs == nil and lines? ->
        failed("The merge request reported no diff revisions.")

      seen != nil and (head == nil or String.downcase(seen) != String.downcase(head)) ->
        failed(
          "The merge request has moved on to #{short(head)} since this review was written on " <>
            "#{short(seen)}. Read the new changes and send it again. Nothing more was posted."
        )

      head == nil and review["verdict"] == "approve" ->
        failed("GitLab did not say which commit the merge request is at, so it was not approved.")

      true ->
        {:ok, refs, head}
    end
  end

  defp short(nil), do: "another commit"
  defp short(sha), do: String.slice(sha, 0, 8)

  # Each line comment with the position GitLab takes for it. A range's ends need line
  # codes, read off the file's hunks, so that is read before anything is posted.
  defp placed(project, number, remarks, refs) do
    ranged = for %{start: %{}, path: path} <- remarks, uniq: true, do: path

    hunks =
      Enum.reduce_while(ranged, {:ok, %{}}, fn path, {:ok, acc} ->
        case GitLab.hunks(project, number, path) do
          {:ok, hunks} -> {:cont, {:ok, Map.put(acc, path, hunks)}}
          error -> {:halt, error}
        end
      end)

    with {:ok, hunks} <- hunks do
      {:ok, Enum.map(remarks, &place(&1, refs, hunks))}
    end
  end

  defp place(%{kind: :summary} = remark, _refs, _hunks), do: remark

  defp place(remark, refs, hunks) do
    at =
      Map.merge(
        %{
          base_sha: refs.base,
          start_sha: refs.start,
          head_sha: refs.head,
          position_type: "text",
          old_path: remark.old_path,
          new_path: remark.path
        },
        coordinates(remark.position)
      )

    Map.put(remark, :at, range(at, remark, hunks[remark.path]))
  end

  # GitLab names a line by the counters it stands at, `old_line` for a removed one,
  # `new_line` for an added one and both for one the change left alone.
  defp coordinates(%{"kind" => "added", "newLine" => new}), do: %{new_line: new}
  defp coordinates(%{"kind" => "deleted", "oldLine" => old}), do: %{old_line: old}

  defp coordinates(%{"kind" => "context", "oldLine" => old, "newLine" => new}),
    do: %{old_line: old, new_line: new}

  defp coordinates(nil), do: nil

  defp range(at, %{start: nil}, _hunks), do: at

  defp range(at, remark, hunks) do
    first = range_end(remark.path, remark.start, hunks)
    last = range_end(remark.path, remark.position, hunks)

    if first.line_code == last.line_code,
      do: at,
      else: Map.put(at, :line_range, %{start: first, end: last})
  end

  # https://docs.gitlab.com/api/discussions/#line-code: the SHA-1 of the file's name and
  # both counters, a changed line's other one standing where the diff has got to.
  defp range_end(path, position, hunks) do
    at = coordinates(position)
    {old, new} = counters(at, hunks)
    type = %{"added" => "new", "deleted" => "old"}[position["kind"]]
    Map.merge(at, %{line_code: "#{file_code(path)}_#{old}_#{new}", type: type})
  end

  # GitLab names the file by its SHA-1; nothing is kept safe by it.
  # sobelow_skip ["Crypto.WeakHash"]
  defp file_code(path), do: :crypto.hash(:sha, path) |> Base.encode16(case: :lower)

  defp counters(%{old_line: old, new_line: new}, _hunks), do: {old, new}

  defp counters(at, hunks) do
    hunks
    |> String.split("\n")
    |> Enum.reduce_while({0, 0}, fn line, {old, new} ->
      case line do
        "@@" <> _ ->
          case Regex.run(~r/^@@ -(\d+)(?:,\d+)? \+(\d+)/, line, capture: :all_but_first) do
            [old, new] -> {:cont, {String.to_integer(old), String.to_integer(new)}}
            _ -> {:cont, {old, new}}
          end

        "+" <> _ when at.new_line == new ->
          {:halt, {:found, old, new}}

        "+" <> _ ->
          {:cont, {old, new + 1}}

        "-" <> _ when at.old_line == old ->
          {:halt, {:found, old, new}}

        "-" <> _ ->
          {:cont, {old + 1, new}}

        "\\" <> _ ->
          {:cont, {old, new}}

        _ ->
          {:cont, {old + 1, new + 1}}
      end
    end)
    |> case do
      {:found, old, new} -> {old, new}
      _ -> {Map.get(at, :old_line, 0), Map.get(at, :new_line, 0)}
    end
  end

  # --- what was sent --------------------------------------------------------------

  # `since` is the newest note the merge request had when the review was first sent,
  # `posted` the note each remark became, by the remark's id.
  defp key(project, number, viewer),
    do:
      "pullRequests.review " <>
        JSON.encode!([project.kind, project.host, project.repository, number, viewer])

  # The record this review goes on from, or a new one, kept before anything is posted.
  # A review with no remarks has nothing that could be posted twice.
  defp begin(project, number, viewer, key, remarks) do
    with {:ok, held} <- held(key) do
      cond do
        remarks == [] ->
          {:ok, %{"posted" => %{}}}

        held == nil or ended?(held, remarks) ->
          with {:ok, notes} <- newest(project, number) do
            since = notes |> Enum.map(& &1["id"]) |> Enum.max(fn -> 0 end)
            record = %{"since" => since, "remarks" => ids(remarks), "posted" => %{}}
            with :ok <- keep(key, record), do: {:ok, record}
          end

        true ->
          with {:ok, notes} <- notes_since(project, number, held["since"]) do
            posted = arrived(held["posted"], notes, viewer, remarks)
            record = %{"since" => held["since"], "remarks" => ids(remarks), "posted" => posted}

            with :ok <- keep(key, record),
                 do: {:ok, Map.put(record, "asked", asked?(notes, viewer))}
          end
      end
    end
  end

  defp ids(remarks), do: Enum.map(remarks, & &1.id)

  # A review that was sent whole is over, unless this one says the same soon after; one
  # that was not is over when this one shares nothing with it.
  defp ended?(%{"done" => at} = held, remarks),
    do: held["remarks"] != ids(remarks) or System.system_time(:second) - at > @resend_seconds

  defp ended?(held, remarks), do: not Enum.any?(ids(remarks), &(&1 in held["remarks"]))

  # Whether the user's request for changes stands already, from an attempt before this
  # one: asking twice would announce it twice.
  defp asked?(notes, viewer) do
    verdicts =
      for %{"system" => true, "body" => body} = note <- notes,
          body in [@asked, @approved],
          get_in(note, ["author", "username"]) == viewer,
          do: {note["id"], body}

    match?({_, @asked}, Enum.max(verdicts, fn -> nil end))
  end

  # `posted` with the remarks GitLab holds that nobody wrote down, each note taken once.
  # GitLab may have moved a comment's line since, so the file and the words decide.
  defp arrived(posted, notes, viewer, remarks) do
    taken = MapSet.new(Map.values(posted))

    unclaimed =
      for note <- Enum.sort_by(notes, & &1["id"]),
          note["system"] != true,
          get_in(note, ["author", "username"]) == viewer,
          note["id"] not in taken,
          do: note

    {posted, _} =
      for remark <- remarks,
          not is_map_key(posted, remark.id),
          reduce: {posted, unclaimed} do
        {posted, unclaimed} ->
          case Enum.find(unclaimed, &same?(remark, &1)) do
            nil -> {posted, unclaimed}
            note -> {Map.put(posted, remark.id, note["id"]), List.delete(unclaimed, note)}
          end
      end

    posted
  end

  defp same?(remark, note) do
    path = get_in(note, ["position", "new_path"])
    path == remark[:path] and words(remark.body) == words(note["body"])
  end

  # A body as GitLab keeps it: its quick actions (`/label ~bug`) carried out and gone.
  defp words(body) do
    (body || "")
    |> String.replace("\r\n", "\n")
    |> String.split("\n")
    |> Enum.reject(&(&1 =~ ~r/^\/[a-z_]+/))
    |> Enum.join("\n")
    |> String.trim()
  end

  defp newest(project, number), do: notes(project, number, 1)

  defp notes_since(project, number, since) do
    Enum.reduce_while(1..@pages, {:ok, []}, fn page, {:ok, acc} ->
      case notes(project, number, page) do
        {:ok, notes} ->
          fresh = Enum.filter(notes, &(&1["id"] > since))

          if length(notes) < @page or length(fresh) < length(notes),
            do: {:halt, {:done, acc ++ fresh}},
            else: {:cont, {:ok, acc ++ fresh}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:done, notes} ->
        {:ok, notes}

      {:ok, _} ->
        failed(
          "Part of this review was sent before, and the merge request has had too many " <>
            "comments since to tell which part. Nothing more was posted."
        )

      error ->
        error
    end
  end

  defp notes(project, number, page) do
    path =
      GitLab.path(project, number) <>
        "/notes?sort=desc&order_by=created_at&per_page=#{@page}&page=#{page}"

    case GitLab.get(project, path) do
      {:ok, notes} when is_list(notes) -> {:ok, Enum.filter(notes, &is_integer(&1["id"]))}
      {:ok, _} -> failed("GitLab answered in an unexpected shape.")
      error -> error
    end
  end

  defp held(key) do
    stored(fn ->
      case Store.meta(Store.path(), key) do
        nil -> {:ok, nil}
        json -> JSON.decode(json)
      end
    end)
  end

  defp keep(key, record), do: stored(fn -> Store.change_metas([{key, JSON.encode!(record)}]) end)

  defp stored(fun) do
    case fun.() do
      {:error, reason} -> unrecorded(reason)
      result -> result
    end
  rescue
    error -> unrecorded(error)
  catch
    :exit, reason -> unrecorded(reason)
  end

  defp unrecorded(reason) do
    Logger.warning("the record of a GitLab review could not be reached: #{inspect(reason)}")
    failed(@unrecorded)
  end

  # Past the first request a record that cannot be written costs nothing but the look:
  # the one already kept makes the next attempt find what this one posted.
  defp finish(%{remarks: []}, _record), do: :ok

  defp finish(sending, record),
    do: keep(sending.key, Map.put(record, "done", System.system_time(:second)))

  # --- the requests ---------------------------------------------------------------

  defp request_changes(%{verdict: "request-changes"} = sending, record) do
    if record["asked"] == true do
      {:ok, record}
    else
      variables = %{
        projectPath: sending.project.repository,
        iid: "#{sending.number}",
        viewer: [sending.viewer]
      }

      case graphql(sending.project, @request_changes, variables) do
        {:ok, %{"changes" => %{"errors" => []}}} -> {:ok, record}
        {:ok, %{"changes" => %{"errors" => [@no_reviewer]}}} -> {:ok, record}
        {:ok, data} -> {:error, {:request_changes, {:failed, reasons(data)}}, record}
        {:error, failure} -> {:error, {:request_changes, failure}, record}
      end
    end
  end

  defp request_changes(_sending, record), do: {:ok, record}

  # A mutation GitLab would not carry out says why in its own answer.
  defp reasons(data) do
    case for {_, %{"errors" => errors}} when is_list(errors) <- data, said <- errors, do: said do
      [] -> "GitLab gave no reason."
      reasons -> reasons |> Enum.uniq() |> Enum.join(" ")
    end
  end

  defp graphql(project, query, variables) do
    case GitLab.send_json(project, "POST", "graphql", %{query: query, variables: variables}) do
      # What the server does not have it says beside `data`, and does none of.
      {:ok, %{"errors" => [%{"message" => message} | _]}} -> failed(message)
      {:ok, %{"data" => %{} = data}} -> {:ok, data}
      {:ok, _} -> failed("GitLab answered in an unexpected shape.")
      error -> error
    end
  end

  defp post_remarks(sending, record) do
    Enum.reduce_while(sending.remarks, {:ok, record}, fn remark, {:ok, record} ->
      if is_map_key(record["posted"], remark.id) do
        {:cont, {:ok, record}}
      else
        case post(sending, remark) do
          {:ok, note} ->
            record = put_in(record, ["posted", remark.id], note)
            keep(sending.key, record)
            {:cont, {:ok, record}}

          {:error, failure} ->
            {:halt, {:error, {remark, failure}, record}}
        end
      end
    end)
  end

  defp post(sending, %{kind: :line} = remark) do
    body = %{body: remark.body, position: remark.at}

    with {:ok, answer} <- send_to(sending, "/discussions", body) do
      {:ok, get_in(answer || %{}, ["notes", Access.at(0), "id"])}
    end
  end

  # A summary of nothing but quick actions becomes no note.
  defp post(sending, %{kind: :summary} = remark) do
    with {:ok, answer} <- send_to(sending, "/notes", %{body: remark.body}),
         do: {:ok, answer["id"]}
  end

  defp send_to(%{project: project, number: number}, path, body),
    do: GitLab.send_json(project, "POST", GitLab.path(project, number) <> path, body)

  # GitLab answers 409 when `sha` is not the head any more, and 401 alike for a user who
  # may not approve and for one who already has.
  defp approve(%{verdict: "approve"} = sending, record) do
    case send_to(sending, "/approve", %{sha: sending.head}) do
      {:ok, _} ->
        {:ok, record}

      {:error, {:unauthenticated, _} = failure} ->
        case GitLab.get(
               sending.project,
               GitLab.path(sending.project, sending.number) <> "/approvals"
             ) do
          {:ok, %{"user_has_approved" => true}} ->
            {:ok, record}

          {:ok, %{}} ->
            {:error, {:approve, {:failed, "GitLab does not let you approve it."}}, record}

          _ ->
            {:error, {:approve, failure}, record}
        end

      {:error, {reason, said}} ->
        said =
          if is_binary(said) and said =~ ~r/^(glab: )?409\b|\bHTTP 409\b/,
            do: "It has moved on to a newer commit than the one this review is of.",
            else: said

        {:error, {:approve, {reason, said}}, record}
    end
  end

  defp approve(_sending, record), do: {:ok, record}

  # --- what the user is told ------------------------------------------------------

  # Nothing posted leaves the failure as it is, so a missing sign-in reads as one. A
  # request that ran out of time may have been carried out all the same.
  defp told(sending, record, {piece, {reason, said}}) do
    posted = Enum.count(sending.remarks, &is_map_key(record["posted"], &1.id))
    said = if is_binary(said), do: String.trim(said), else: "GitLab did not answer."
    said = String.replace_prefix(said, "glab: ", "")
    said = if said =~ ~r/[.!?]$/, do: said, else: said <> "."
    unsure = if unanswered?(reason, said), do: " It may have arrived all the same."
    again = "Send the same review again to post only what is missing."

    cond do
      posted > 0 or after_request?(sending, piece) ->
        reason = if reason in [:missing, :unauthenticated], do: :failed, else: reason

        {reason,
         "#{refused(piece)}: #{said}#{unsure} #{standing(sending, posted, piece, unsure)} #{again}"}

      unsure ->
        {reason, "#{refused(piece)}: #{said}#{unsure} #{again}"}

      true ->
        {reason, "#{refused(piece)}: #{said} Nothing was posted."}
    end
  end

  # Whether GitLab may have carried out a request it did not answer: it ran out of time,
  # the connection broke (Go names the request, `Post "https://…": EOF`), or something in
  # front of GitLab answered. What GitLab refuses it says with a 4xx or in its own words.
  defp unanswered?(reason, said),
    do:
      reason in [:timeout, :too_large] or
        said =~ ~r/\b(?:Get|Post|Put) "https?:|\bHTTP 5\d\d\b|^\W*ERROR\W*$/

  defp after_request?(sending, piece),
    do: sending.verdict == "request-changes" and piece != :request_changes

  defp refused(:request_changes), do: "GitLab did not take the request for changes"
  defp refused(:approve), do: "GitLab did not take the approval"
  defp refused(%{kind: :summary}), do: "GitLab did not take the review's summary"

  defp refused(%{kind: :line} = remark) do
    line = remark.position["newLine"] || remark.position["oldLine"]
    "GitLab did not take the comment on #{remark.path} line #{line}"
  end

  defp standing(sending, posted, piece, unsure) do
    all = length(sending.remarks)

    posted =
      cond do
        all == 0 -> nil
        posted == all and all == 1 -> "The review's comment is posted"
        posted == all -> "All #{all} of the review's comments are posted"
        true -> "#{posted} of the review's #{all} comments are posted"
      end

    verdict =
      cond do
        sending.verdict == "approve" and not (piece == :approve and unsure != nil) ->
          "the merge request is not approved"

        after_request?(sending, piece) ->
          "changes are requested"

        true ->
          nil
      end

    case {posted, verdict} do
      {nil, "changes" <> _} -> "Changes are requested."
      {posted, nil} -> posted <> "."
      {posted, verdict} -> "#{posted}, and #{verdict}."
    end
  end

  defp failed(detail), do: {:error, {:failed, detail}}
end
