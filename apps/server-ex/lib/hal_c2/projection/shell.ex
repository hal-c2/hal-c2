defmodule HalC2.Projection.Shell do
  @moduledoc """
  A thread's sidebar row.

  `thread_shell/2` returns the row exactly as clients receive it: a JSON-shaped
  map with string keys and `nil` for null, dates as the ISO strings the entities
  carry, and `updatedAt` from the time of the stream's latest event other than an edit to
  a transcript entry or a goal's progress (`HalC2.StreamState`'s `row_updated_at`).

  A thread forked from a run counts the source's history in `visibleItemCount`. Pass
  the source thread's state, or a function resolving any thread id to its state for
  forks of forks; without it the count covers the thread's own items only.
  """

  import HalC2.Projection.JS, only: [get: 2, json: 1, epoch_ms: 1, iso: 1]

  alias HalC2.Claude.IdleCompaction
  alias HalC2.Orchestration.{Compact, SecretRequests, Tags}
  alias HalC2.Projection.{BackgroundWork, PullRequests, ThreadError, Timeline}
  alias HalC2.{Search, StreamState}

  @interruptible ~w(preparing starting running)
  @stopped_goals ~w(paused blocked usage_limited budget_limited)

  # Absent from older payloads; the schema omits them rather than sending null.
  # `moving` and `movedTo` mark a thread leaving for, or gone to, another machine
  # (`HalC2.ThreadMove`). `plugin` marks a thread a plugin started (`HalC2.Plugins.Host`).
  # `watchesStoppedAt` is when the user's Stop ended its watches (`HalC2.PullRequests.Wakes`).
  # `heavyUse` is what its agent keeps using a lot of (`HalC2.RunUse`).
  @optional_fields ~w(linkedPullRequest branchPullRequest activeOrderKey autoSettleDisabledAt historyOrigin
                     lastSnoozeWakeAt moving movedTo plugin watchesStoppedAt heavyUse titleFailed)

  @spec thread_shell(StreamState.t(), StreamState.t() | Timeline.resolve() | nil) :: map
  def thread_shell(%StreamState{} = state, source \\ nil) do
    thread = Timeline.thread(state)
    runs = StreamState.list(state, "run")
    turn_items = StreamState.list(state, "turn-item")
    provider_threads = StreamState.list(state, "provider-thread")
    latest_run = latest_run(runs)
    active_run = runs |> Enum.filter(&interruptible?/1) |> latest_by(&(get(&1, "ordinal") || 0))

    activity_run =
      runs
      |> Enum.filter(&(interruptible?(&1) or get(&1, "status") == "waiting"))
      |> latest_by(&(get(&1, "ordinal") || 0))

    pending_requests =
      state
      |> StreamState.list("runtime-request")
      |> Enum.filter(&(get(&1, "status") == "pending"))
      |> Enum.sort_by(&epoch_ms(get(&1, "createdAt")), :desc)
      |> Enum.map(&request_summary/1)

    background =
      BackgroundWork.derive(
        latest_run: latest_run,
        provider_threads: provider_threads,
        turn_items: turn_items,
        active_provider_thread_id: get(thread, "activeProviderThreadId"),
        runs: runs
      ) ++ BackgroundWork.thread_waits(active_run, turn_items)

    # The "/compact" the MC sends to an idle thread is nobody's message (upstream #25122).
    user_messages =
      state
      |> StreamState.list("message")
      |> Enum.filter(&(get(&1, "role") == "user" and not Compact.idle?(get(&1, "id"))))

    latest_user_message = latest_by(user_messages, &epoch_ms(get(&1, "updatedAt")))

    # What the user typed, not what an agent, a schedule or a wake sent as the user (the
    # Working section orders by it, so a wake does not move a row).
    latest_typed_message =
      user_messages
      |> Enum.filter(&Search.typed?(&1, thread))
      |> latest_by(&epoch_ms(get(&1, "createdAt")))

    # The session of the latest run's provider: after a switch the run's failure stands
    # (a usage limit keeps its resume) instead of taking the new provider's session error.
    session_instance = get(latest_run, "providerInstanceId") || get(thread, "providerInstanceId")

    provider_session =
      state
      |> StreamState.list("provider-session")
      |> Enum.filter(&(get(&1, "providerInstanceId") == session_instance))
      |> latest_by(&epoch_ms(get(&1, "updatedAt")))

    {row_links, omitted} = thread |> PullRequests.stored() |> PullRequests.for_row()

    local_count = Timeline.local_count(state)

    visible_count =
      if source,
        do: Timeline.visible_count(state, resolver(source)),
        else: local_count

    error =
      ThreadError.summary(
        latest_run,
        ThreadError.latest_root_provider_failure(latest_run, turn_items),
        get(provider_session, "lastError")
      )

    thread
    |> Map.take(@optional_fields)
    |> json()
    |> Map.merge(error)
    |> Map.merge(woken(state, latest_run))
    |> Map.merge(
      if activity_run != nil and Compact.unasked?(get(activity_run, "userMessageId")),
        do: %{"quietActivity" => true},
        else: %{}
    )
    |> Map.merge(
      case IdleCompaction.offer(state) do
        %{tokens: tokens, from: from, instance: instance} ->
          %{
            "compactOffer" => %{
              "tokens" => tokens,
              "from" => iso(from),
              "providerInstanceId" => instance
            }
          }

        nil ->
          %{}
      end
    )
    |> Map.merge(
      if HalC2.Orchestration.Delegation.owes?(state), do: %{"owedResults" => true}, else: %{}
    )
    |> Map.merge(stopped_goal(thread, provider_threads))
    |> Map.merge(
      if HalC2.Orchestration.Delegation.goal_waits?(state), do: %{"goalWaits" => true}, else: %{}
    )
    # So a restart finds the threads whose dead Pi left some (`Recovery.active_threads/2`).
    |> Map.merge(
      if HalC2.Pi.ExtensionStatus.any?(state), do: %{"extensionStatuses" => true}, else: %{}
    )
    # Finished links beyond the row's share stay on the thread; readers that must see
    # every link (`HalC2.PullRequests.linked_threads/1`) read the thread when this is set.
    |> Map.merge(omitted)
    |> Map.merge(
      case Tags.of(thread) do
        [] -> %{}
        tags -> %{"tags" => tags}
      end
    )
    # Only when the newest, which every row has, is not the only one.
    |> Map.merge(
      if match?([_, _ | _], pending_requests),
        do: %{"pendingRuntimeRequests" => pending_requests},
        else: %{}
    )
    |> Map.merge(%{
      "createdBy" => get(thread, "createdBy"),
      "creationSource" => get(thread, "creationSource"),
      "id" => get(thread, "id"),
      "projectId" => get(thread, "projectId"),
      "title" => get(thread, "title"),
      "providerInstanceId" => get(thread, "providerInstanceId"),
      "modelSelection" => model_selection(get(thread, "modelSelection")),
      "runtimeMode" => get(thread, "runtimeMode"),
      "interactionMode" => get(thread, "interactionMode"),
      "selectionRevision" => HalC2.Orchestration.Selection.revision(thread),
      "branch" => get(thread, "branch"),
      "worktreePath" => get(thread, "worktreePath"),
      "pullRequests" => row_links,
      "lineage" => json(get(thread, "lineage")),
      "forkedFrom" => json(get(thread, "forkedFrom")),
      "activeProviderThreadId" => get(thread, "activeProviderThreadId"),
      "latestRunId" => get(latest_run, "id"),
      "latestRunRequestedAt" => get(latest_run, "requestedAt"),
      "latestRunStartedAt" => get(latest_run, "startedAt"),
      "latestRunCompletedAt" => get(latest_run, "completedAt"),
      "activeRunId" => get(active_run, "id"),
      "activityRunStatus" => get(activity_run, "status"),
      "activityRunStartedAt" =>
        get(activity_run, "startedAt") || get(activity_run, "requestedAt"),
      "status" => get(latest_run, "status") || "idle",
      "pendingRuntimeRequest" => List.first(pending_requests),
      # Thread detail owns message bodies; shell rows stay independent of transcript size.
      "latestVisibleMessage" => nil,
      "latestUserMessageAt" => get(latest_user_message, "updatedAt"),
      "latestUserAuthoredMessageAt" => get(latest_typed_message, "createdAt"),
      "hasActionableProposedPlan" =>
        state
        |> StreamState.list("plan")
        |> Enum.any?(&(get(&1, "kind") == "proposed_plan" and get(&1, "status") == "active")),
      # What holds the thread Working, its turn ended or blocked on another thread (the
      # Waiting pill); `runningBackgroundTasks` is all of it still running.
      "pendingBackgroundTasks" =>
        BackgroundWork.holding(background) ++
          BackgroundWork.check_waits(thread, latest_run, active_run),
      "runningBackgroundTasks" => background,
      "providerInstanceHistory" => provider_instance_history(get(thread, "id"), provider_threads),
      "itemCount" => local_count,
      "visibleItemCount" => visible_count,
      "createdAt" => get(thread, "createdAt"),
      # Not `updated_at`: a reply streaming into the transcript would rewrite the row on
      # every delta, and nothing the row shows changes with it.
      "updatedAt" =>
        if(state.row_updated_at,
          do: iso(state.row_updated_at),
          else: get(thread, "updatedAt")
        ),
      "archivedAt" => get(thread, "archivedAt"),
      "settledOverride" => get(thread, "settledOverride"),
      "settledAt" => get(thread, "settledAt"),
      "unsettledAt" => get(thread, "unsettledAt"),
      "snoozedUntil" => get(thread, "snoozedUntil"),
      "snoozedAt" => get(thread, "snoozedAt"),
      "pinnedAt" => get(thread, "pinnedAt"),
      "pinOrderKey" => get(thread, "pinOrderKey"),
      "lastVisitedAt" => get(thread, "lastVisitedAt"),
      "titleRegeneration" => json(get(thread, "titleRegeneration")),
      "limitRecovery" => json(get(thread, "limitRecovery")),
      "deletedAt" => get(thread, "deletedAt")
    })
  end

  @doc """
  `row` as clients and alerts are told of it. While the MC compacts an idle thread before
  its prompt cache expires, the row it keeps says that a run is active, which whatever
  would stop the agent, sweep its files or settle the thread has to know, and that nobody
  is to be told (`quietActivity`): shown, the thread is at rest.
  """
  @spec shown(map) :: map
  def shown(%{"quietActivity" => true} = row) do
    row
    |> Map.delete("quietActivity")
    |> Map.merge(%{
      "activeRunId" => nil,
      "activityRunStatus" => nil,
      "activityRunStartedAt" => nil
    })
  end

  def shown(row), do: row

  # Why the goal of the thread's conversation stopped, for a row at rest to say. The rest
  # of the goal is read with the thread. A thread switched to another provider keeps its
  # old conversation until the next run, and has left that one's goal behind.
  defp stopped_goal(thread, provider_threads) do
    active = get(thread, "activeProviderThreadId")

    instance =
      get(get(thread, "modelSelection"), "instanceId") || get(thread, "providerInstanceId")

    with %{} = provider <- active && Enum.find(provider_threads, &(get(&1, "id") == active)),
         true <- get(provider, "providerInstanceId") == instance,
         status when status in @stopped_goals <- get(get(provider, "goal"), "status") do
      %{"goalStatus" => status}
    else
      _ -> %{}
    end
  end

  @doc """
  Provider instances that have owned the thread's root conversation, oldest first.
  Subagent provider threads have an owner node and are left out, so a delegated child
  on another provider does not make the thread look handed off.
  """
  @spec provider_instance_history(String.t(), [map]) :: [String.t()]
  def provider_instance_history(thread_id, provider_threads) do
    provider_threads
    |> Enum.filter(&(get(&1, "appThreadId") == thread_id and get(&1, "ownerNodeId") == nil))
    |> Enum.sort_by(&{epoch_ms(get(&1, "createdAt")), get(&1, "id")})
    |> Enum.map(&get(&1, "providerInstanceId"))
    |> Enum.uniq()
  end

  @doc """
  The run with the highest ordinal, passing over runs held for the user that never
  started (`queueHeld`, still queued or cancelled while held) and runs cancelled before
  they started: a usage limit's stop stays the thread's latest run until the queue
  resumes, and a thread ends as its last run that started did. A run cancelled after it
  started counts: resuming clears the hold before a run starts. So does one cancelled
  before it started when the thread has no other. A compaction the MC started for an
  idle thread is passed over unless it failed: it is not the thread working, and what
  its end would say (done, unread, active just now) is of the turn before it. Runs stored
  without an ordinal fall back to the order they were made (the order of `runs`).
  """
  @spec latest_run([map]) :: map | nil
  def latest_run(runs) do
    runs = runs |> Enum.reverse() |> Enum.reject(&held_never_started?/1)

    newest(Enum.reject(runs, &(cancelled_unstarted?(&1) or quiet_compaction?(&1)))) ||
      newest(runs)
  end

  @doc "Whether `run` is a compaction the MC started for an idle thread, and has not failed."
  @spec quiet_compaction?(map) :: boolean
  def quiet_compaction?(run),
    do: Compact.idle?(get(run, "userMessageId")) and get(run, "status") != "failed"

  # The first of equals: of runs stored without an ordinal, the newest.
  defp newest(runs), do: Enum.max_by(runs, &(get(&1, "ordinal") || 0), fn -> nil end)

  @doc """
  Held for the user and never started, as `latest_run/1` passes over: still
  queued, or cancelled while held (resuming clears the hold before a run starts,
  so a run cancelled after it started is not held). The one spelling in the MC;
  the clients keep their own per language.
  """
  @spec held_never_started?(map) :: boolean
  def held_never_started?(run),
    do: get(run, "status") in ["queued", "cancelled"] and get(run, "queueHeld") == true

  @doc "Whether `run` was cancelled before it started: in the queue, or as its workspace was prepared."
  @spec cancelled_unstarted?(map) :: boolean
  def cancelled_unstarted?(run),
    do: get(run, "status") == "cancelled" and get(run, "startedAt") == nil

  # What the row says of a latest run the user did not send. `latestRunAutomatic`: it answers
  # a message the MC sent for the agent (a notification, a delegated result).
  # `latestRunWokenBy`: what started it, where the message tells. Each only when there is
  # something to say.
  defp woken(_state, nil), do: %{}

  defp woken(state, run) do
    case StreamState.get(state, "message")[get(run, "userMessageId")] do
      %{} = message ->
        automatic? =
          get(message, "notification") != nil or get(message, "delegatedCompletion") != nil

        Map.merge(
          if(automatic?, do: %{"latestRunAutomatic" => true}, else: %{}),
          case woken_by(message) do
            nil -> %{}
            kind -> %{"latestRunWokenBy" => kind}
          end
        )

      _ ->
        %{}
    end
  end

  # A restart's continuation is told by its id: its notification says `background_task`, for
  # the TUIs that refuse a kind they do not know (`HalC2.Orchestration.Recovery`). A run the
  # user resumed keeps the fields of the message it continues, and is the user's own.
  defp woken_by(message) do
    source = get(get(message, "notification") || %{}, "source") || %{}

    cond do
      match?("message:restart-continuation:" <> _, get(message, "id")) -> "restart"
      get(message, "resumedRunId") != nil -> nil
      get(message, "usageLimitContinuationOfRunId") != nil -> "usage_limit"
      get(message, "scheduledTaskId") != nil -> "scheduled_task"
      get(message, "delegatedCompletion") != nil -> "delegated_task"
      get(source, "kind") == "system" -> nil
      true -> get(source, "kind")
    end
  end

  @doc """
  What the thread of sidebar `row` waits on the user for, as its request summaries, newest
  first. A provider's token refresh is a client's to answer, so it is not among them. An
  older MC's row has the newest request alone.
  """
  @spec user_requests(map) :: [map]
  def user_requests(row) do
    requests = row["pendingRuntimeRequests"] || List.wrap(row["pendingRuntimeRequest"])
    Enum.reject(requests, &(&1["kind"] == "auth_refresh"))
  end

  # `secret` only when it asks for one: no agent may answer that, so clients ask the user.
  defp request_summary(request) do
    summary = %{
      "id" => get(request, "id"),
      "kind" => get(request, "kind"),
      "createdAt" => get(request, "createdAt")
    }

    if SecretRequests.secret?(request), do: Map.put(summary, "secret", true), else: summary
  end

  defp interruptible?(run), do: get(run, "status") in @interruptible

  # The first element with the greatest key, as a stable descending sort's head.
  # Of equal keys that is the oldest made, unlike `latest_run/1` above (and the
  # clients' latest picks), which take the newest made: for legacy runs stored
  # without an ordinal (keyed 0 at the call sites above, as in `latest_run/1`)
  # the activity/active picks here can name an older run than a client's.
  # Ordinals are unique for every run made since, so only the latest-run pick
  # was aligned.
  defp latest_by([], _key), do: nil
  defp latest_by(list, key), do: Enum.max_by(list, key)

  # Legacy selections named the provider instead of the instance.
  defp model_selection(nil), do: nil

  defp model_selection(selection) do
    instance_id =
      case Map.fetch(selection, "instanceId") do
        {:ok, id} -> id
        :error -> if is_binary(selection["provider"]), do: selection["provider"]
      end

    %{"instanceId" => instance_id, "model" => selection["model"]}
    |> Map.merge(Map.take(selection, ["options"]))
    |> json()
  end

  defp resolver(%StreamState{} = source) do
    source_id = get(Timeline.thread(source), "id")
    fn thread_id -> if thread_id == source_id, do: source end
  end

  defp resolver(resolve) when is_function(resolve, 1), do: resolve
end
