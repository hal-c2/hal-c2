defmodule HalC2.Push.Alerts do
  @moduledoc """
  What `HalC2.Push` decides, worked out from sidebar rows (`HalC2.Shell`): which
  alerts are due, and the activity card at a moment. Pure. How an alert is worded
  for a phone, held for its quiet hours and fitted into one push is the delivering
  channel's (`plugins/web-push`), not the core's.

  Alerts fire on transitions as the desktop's `AlertController` does: each thread is
  remembered by its id as `%{attention, completion, state}`, and an alert is due when its
  attention (a pending approval or question, a failed run) changes to something new, or
  its latest run completes later than before. That last one is sent only once the thread
  has stayed done for a few seconds (`settled/4`): a run that ends is often continued a
  moment later (upstream pingdotgg/t3code#24769). A thread keeps its id when it moves to
  another MC, so what was seen of it moves too. A thread seen for the first time is a
  baseline, except for work that happened after `started_at` (upstream
  pingdotgg/t3code#13340): threads finished before the MC started produce nothing.

  A subagent has no row in a sidebar, so what it needs of the user is told as its
  starter's (`asking/2`), once for each request. How its work goes is its starter's
  agent's to hear, and so is a question of its own.
  """

  @title_limit 120
  @finished_kept :timer.minutes(15)
  @active_expiry :timer.hours(2)
  # A card for work still running is sent again this long before it would expire.
  @refresh_ahead :timer.hours(1)
  @max_rows 5
  # How long a thread stays done before its finished turn is alerted.
  @stays_done :timer.seconds(5)

  @doc """
  A thread's view for alerts and activity from its sidebar `row`, or nil for a row that
  is gone, a subagent's, or the record a thread that moved away leaves behind.
  `environment_id` is its MC's, `project` its project's title.
  """
  def thread(environment_id, row, project) do
    if row["deletedAt"] == nil and row["movedTo"] == nil and not subagent?(row) do
      request = row["pendingRuntimeRequest"]
      status = status(row, request)

      %{
        seen_as: row["id"],
        key: "#{environment_id}:#{row["id"]}",
        environment_id: environment_id,
        thread_id: row["id"],
        title: clip(row["title"] || ""),
        project: clip(project || ""),
        archived: row["archivedAt"] != nil,
        status: status,
        phase: phase(row, request),
        waiting: row["pendingBackgroundTasks"] not in [nil, []] or run_status(row) == "waiting",
        attention: attention(row, request, status),
        attention_at: attention_at(row, request, status),
        completion:
          if(status == "ready" and row["status"] == "completed",
            do: ms(row["latestRunCompletedAt"])
          ),
        finished_at: ms(row["latestRunCompletedAt"]) || ms(row["updatedAt"]),
        updated_at: ms(row["updatedAt"]) || 0
      }
    end
  end

  @doc "Whether `row` is a subagent's."
  def subagent?(row), do: get_in(row, ["lineage", "relationshipToParent"]) == "subagent"

  @doc """
  Whether what the subagent of `row` waits on is the user's to give: an approval, or a
  secret while it works. A question of its own goes to the agent that started it.
  """
  def asks_user?(%{"pendingRuntimeRequest" => %{"kind" => kind} = request} = row) do
    gone? = Enum.any?(~w(archivedAt deletedAt movedTo), &(row[&1] != nil))

    case kind do
      _ when gone? -> false
      "auth_refresh" -> false
      "user_input" -> request["secret"] == true and at_work?(row)
      _approval -> true
    end
  end

  def asks_user?(_row), do: false

  @doc """
  The view `starter` of the thread a subagent works under, as it stands while the
  subagent of `row` asks the user (`asks_user?/1`). It is remembered apart from the
  thread's own, by the subagent's id.
  """
  def asking(starter, row) do
    request = row["pendingRuntimeRequest"]
    status = status(row, request)

    %{
      starter
      | seen_as: row["id"],
        status: status,
        phase: phase(row, request),
        attention: attention(row, request, status),
        attention_at: attention_at(row, request, status),
        completion: nil
    }
  end

  defp at_work?(row),
    do:
      row["pendingBackgroundTasks"] not in [nil, []] or
        run_status(row) in ~w(preparing queued starting running waiting)

  # The desktop's sidebar status (`sidebar::status`), with a failed run's.
  defp status(row, request) do
    kind = request && request["kind"]

    cond do
      kind == "user_input" ->
        "input"

      kind not in [nil, "auth_refresh"] ->
        "approval"

      row["latestRunId"] == nil and row["activeProviderThreadId"] == nil ->
        "ready"

      true ->
        runtime =
          if row["pendingBackgroundTasks"] not in [nil, []], do: "idle", else: run_status(row)

        cond do
          runtime in ~w(preparing queued starting running waiting) -> "working"
          runtime == "idle" -> "waiting"
          runtime == "failed" and row["lastErrorClass"] == "usage_limit" -> "limited"
          runtime == "failed" -> "failed"
          true -> "ready"
        end
    end
  end

  defp run_status(row), do: row["activityRunStatus"] || row["status"]

  # The activity phase, as upstream's `projectThreadAwarenessV2`.
  defp phase(row, request) do
    kind = request && request["kind"]

    cond do
      kind == "user_input" -> "waiting_for_input"
      kind not in [nil, "auth_refresh"] -> "waiting_for_approval"
      run_status(row) in ~w(preparing queued starting) -> "starting"
      run_status(row) in ~w(running waiting) -> "running"
      run_status(row) == "completed" -> "completed"
      run_status(row) == "failed" -> "failed"
      true -> nil
    end
  end

  defp attention(_row, request, status) when status in ~w(approval input),
    do: "request:#{request["id"]}:#{status}"

  defp attention(row, _request, status) when status in ~w(failed limited),
    do: "run:#{row["latestRunId"]}:#{status}"

  defp attention(_row, _request, _status), do: nil

  defp attention_at(_row, request, status) when status in ~w(approval input),
    do: ms(request["createdAt"])

  defp attention_at(row, _request, status) when status in ~w(failed limited),
    do: ms(row["latestRunCompletedAt"])

  defp attention_at(_row, _request, _status), do: nil

  @doc """
  Remembers `threads` in `seen` and returns `{seen, due}`: the alerts now due, as
  `%{id, kind, key, title, environment_id, thread_id}`, in `threads`' order.
  """
  def observe(seen, threads, started_at) do
    Enum.reduce(threads, {seen, []}, fn thread, {seen, due} ->
      prior = seen[thread.seen_as]
      seen = remember(seen, thread, prior)

      case event(thread, prior, started_at) do
        nil -> {seen, due}
        _ when thread.archived -> {seen, due}
        {kind, event} -> {seen, [due(thread, kind, event) | due]}
      end
    end)
    |> then(fn {seen, due} -> {seen, Enum.reverse(due)} end)
  end

  @doc "Remembers `threads` in `seen` as they are, with no alert for any of them."
  def baseline(seen, threads),
    do: Enum.reduce(threads, seen, &remember(&2, &1, &2[&1.seen_as]))

  defp remember(seen, thread, prior) do
    completion = thread.completion || (prior && prior.completion)

    state =
      cond do
        thread.archived -> :archived
        thread.completion -> :done
        true -> :going
      end

    entry = %{attention: thread.attention, completion: completion, state: state}
    Map.put(seen, thread.seen_as, entry)
  end

  @doc """
  Which of the alerts `due` go out at `now`, with those of finished turns that waited in
  `held`: `{alerts, held, seen}`. Alerts are as `HalC2.Push` hands them out; `held` is
  `%{thread id => %{"due" => alert, "until" => ms}}`, JSON either way.

  A finished turn waits until its thread has stayed done for five seconds, by `seen`; a
  thread that finishes again meanwhile waits anew, with the later alert. One that goes on
  gets none, and should that come to nothing (the next run is taken back) its finished
  turn is news again. The rest go out at once.
  """
  def settled(held, due, seen, now) do
    {finished, at_once} = Enum.split_with(due, &(&1["kind"] == "completed"))

    waiting =
      for due <- finished,
          into: held,
          do: {due["threadId"], %{"due" => due, "until" => now + @stays_done}}

    # A thread not seen since the MC started is on a machine whose rows are still to come.
    {waiting, dropped} =
      Map.split_with(waiting, fn {id, _} -> seen[id] == nil or seen[id].state == :done end)

    {ripe, waiting} = Map.split_with(waiting, fn {_, %{"until" => until}} -> until <= now end)

    seen =
      for {id, _} <- dropped, seen[id].state == :going, reduce: seen do
        seen -> put_in(seen[id].completion, nil)
      end

    ripe = Enum.sort_by(ripe, fn {id, %{"until" => until}} -> {until, id} end)
    {at_once ++ for({_, %{"due" => due}} <- ripe, do: due), waiting, seen}
  end

  # First seen: only what happened after the MC started is news.
  defp event(thread, nil, started_at) do
    cond do
      thread.attention && after?(thread.attention_at, started_at) -> attention_event(thread)
      after?(thread.completion, started_at) -> completion_event(thread)
      true -> nil
    end
  end

  defp event(thread, prior, _started_at) do
    cond do
      thread.attention && thread.attention != prior.attention ->
        attention_event(thread)

      thread.completion && (prior.completion == nil or thread.completion > prior.completion) ->
        completion_event(thread)

      true ->
        nil
    end
  end

  defp after?(nil, _), do: false
  defp after?(at, started_at), do: at > started_at

  defp attention_event(%{status: "limited"} = thread), do: {"failed", thread.attention}
  defp attention_event(thread), do: {thread.status, thread.attention}
  defp completion_event(thread), do: {"completed", "done:#{thread.completion}"}

  defp due(thread, kind, event),
    do: %{
      id: "#{thread.key}:#{event}",
      kind: kind,
      key: thread.key,
      title: thread.title,
      environment_id: thread.environment_id,
      thread_id: thread.thread_id
    }

  defp link(environment_id, thread_id), do: "hal-c2://thread/#{environment_id}/#{thread_id}"

  @labels %{
    "waiting_for_approval" => "Approval",
    "waiting_for_input" => "Input",
    "starting" => "Connecting",
    "running" => "Working",
    "completed" => "Done",
    "failed" => "Failed"
  }

  @doc """
  The activity card at `now` for `threads`, or nil when it has no rows: every listed
  thread with a phase, finished ones for 15 minutes after they finished. A thread whose
  subagent asks the user has one row, which says so.
  """
  def activity(threads, now) do
    rows =
      for thread <- threads,
          not thread.archived,
          thread.phase != nil,
          not finished?(thread) or (thread.finished_at || 0) + @finished_kept > now,
          do: thread

    order = &{group(&1), -&1.updated_at, &1.seen_as != &1.thread_id, &1.seen_as}

    case rows |> Enum.sort_by(order) |> Enum.uniq_by(& &1.key) do
      [] ->
        nil

      [first | _] = sorted ->
        active? = Enum.any?(sorted, &(not finished?(&1)))

        expires_at =
          if active?,
            do: now + @active_expiry,
            else: Enum.max(Enum.map(sorted, &(&1.finished_at || now))) + @finished_kept

        %{
          "active" => active?,
          "phase" => first.phase,
          "expiresAt" => expires_at,
          "activeCount" => Enum.count(sorted, &(not finished?(&1))),
          "attentionCount" => Enum.count(sorted, &(group(&1) == 0)),
          "link" => link(first.environment_id, first.thread_id),
          "environmentId" => first.environment_id,
          "threadId" => first.thread_id,
          "rows" => Enum.map(Enum.take(sorted, @max_rows), &row/1)
        }
    end
  end

  @doc "When a finished row next leaves the card after `now`, or nil."
  def next_expiry(threads, now) do
    threads
    |> Enum.filter(&(finished?(&1) and not &1.archived and &1.finished_at != nil))
    |> Enum.map(&(&1.finished_at + @finished_kept))
    |> Enum.filter(&(&1 > now))
    |> Enum.min(fn -> nil end)
  end

  @doc "A card without its timestamps, for telling whether it changed."
  def unstamped(nil), do: nil
  def unstamped(activity), do: Map.delete(activity, "expiresAt")

  @doc """
  When `activity` must be sent again though nothing in it changed, or nil: a card for
  work still running would otherwise expire on the phone while the work goes on.
  """
  def refresh_at(%{"active" => true, "expiresAt" => expires_at}),
    do: expires_at - @refresh_ahead

  def refresh_at(_activity), do: nil

  defp finished?(thread), do: thread.phase in ~w(completed failed)

  defp group(%{phase: phase}) when phase in ~w(waiting_for_approval waiting_for_input), do: 0
  defp group(%{phase: "failed"}), do: 1
  defp group(%{phase: "completed"}), do: 3
  defp group(_), do: 2

  defp row(thread),
    do: %{
      "status" =>
        if(thread.phase == "running" and thread.waiting,
          do: "Waiting",
          else: @labels[thread.phase]
        ),
      "title" => thread.title,
      "project" => thread.project,
      "environmentId" => thread.environment_id,
      "threadId" => thread.thread_id
    }

  defp clip(text) do
    if String.length(text) > @title_limit,
      do: String.slice(text, 0, @title_limit - 1) <> "…",
      else: text
  end

  defp ms(nil), do: nil
  defp ms(iso), do: HalC2.Projection.JS.epoch_ms(iso)
end
