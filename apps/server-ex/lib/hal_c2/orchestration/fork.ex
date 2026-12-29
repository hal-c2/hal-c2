defmodule HalC2.Orchestration.Fork do
  @moduledoc """
  `thread.fork` and `thread.merge_back`.

  A fork is a new thread that starts with a copy of its source's history through
  the fork point, so it reads and diffs like the source did, and keeps doing so
  if the source is deleted. Its first run picks the conversation up from there
  (`HalC2.Orchestration.Handoff`). Merging back queues the fork's newer work for the
  parent's next run.

  With `sideChat: true` the fork is a side chat (`HalC2.Orchestration.SideChat`): it may
  start from a thread none of whose runs has finished, with no history then, and takes the
  modes and the model the command names over its source's.
  """

  alias HalC2.ManagedPolicy.Limits
  alias HalC2.{Orchestration, Patch, StreamState}
  alias HalC2.Orchestration.{Entities, Handoff, Rollback, SideChat, Tags}

  # What a thread's history is made of; each belongs to a run, but for the messages a
  # thread was imported with (`imported?/3`).
  @history ~w(run-attempt node message turn-item plan checkpoint mcp-app-context)

  # Where the user put the source, what it waits for and where it is moving: none of it is
  # the fork's, which starts like a new thread (upstream #28378).
  @sources_own ~w(unsettledAt lastSnoozeWakeAt pinOrderKey activeOrderKey limitRecovery
                  settleRequest watchesStoppedAt moving movedTo titleFailed)

  @spec fork(map) :: :ok | {:error, String.t()}
  def fork(%{"sourceThreadId" => source_id, "targetThreadId" => target_id} = command) do
    # The turns a rewind dropped are no part of the history, recorded yet or not.
    Rollback.finish_left(source_id)
    source = state(source_id)
    thread = live(source, source_id)
    side_chat? = command["sideChat"] == true

    with %{} <- thread || {:error, "Thread #{source_id} was not found."},
         :ok <- if(side_chat?, do: beside(source, thread, command), else: :ok),
         {:ok, run} <- fork_run(source, command, side_chat?),
         :ok <- native_fork_policy(thread, command) do
      at = command["createdAt"] || Entities.now()

      target =
        Map.merge(thread, %{
          "id" => target_id,
          "title" => command["title"] || titled(thread, side_chat?),
          "createdBy" => command["createdBy"] || "user",
          "creationSource" => command["creationSource"] || "web",
          "activeProviderThreadId" => nil,
          "lineage" => %{
            "parentThreadId" => source_id,
            "relationshipToParent" => "fork",
            "rootThreadId" => get_in(thread, ["lineage", "rootThreadId"]) || source_id
          },
          "forkedFrom" =>
            run && %{"type" => "run", "threadId" => source_id, "runId" => run["id"]},
          "createdAt" => at,
          "updatedAt" => at,
          "archivedAt" => nil,
          "settledOverride" => nil,
          "settledAt" => nil,
          "snoozedUntil" => nil,
          "snoozedAt" => nil,
          "pinnedAt" => nil,
          "autoSettleDisabledAt" => nil,
          "lastVisitedAt" => nil,
          "deletedAt" => nil,
          # The source's title request lands on the source alone (upstream #24014).
          "titleRegeneration" => nil
        })
        # The source's own run is what waits to continue again (`ContinuationRetry`).
        |> Map.drop(["continuationRetry" | @sources_own])
        |> HalC2.RunUse.dropped()
        |> unwatched()
        |> tagged(Tags.forked(thread, &state/1))
        |> then(&if(side_chat?, do: as_side_chat(&1, command), else: &1))

      {point, provider_thread} = point(source, source_id, run)

      transfer =
        command
        |> transfer("fork", source_id, target_id, point, nil, run, at)
        |> lacking(source_id, provider_thread, run)

      hook(:reading, source_id)
      read = HalC2.Streams.read(source_id, &history(&1, run["ordinal"] || 0, target_id, at))
      hook(:copied, source_id)

      with {:ok, history, copies} <- read do
        changes =
          [create("thread", target_id, target)] ++
            history ++ [create("context-transfer", transfer["id"], transfer)]

        # A delete of the source after it was read may have removed files before they
        # were copied. Its files go only once the delete is written, so a source still
        # live after the copies had every file while they were made.
        # A store that refuses the append raises; the copies go with it all the same.
        result =
          try do
            if live(state(source_id), source_id) do
              HalC2.Streams.transact(target_id, :thread, fn state ->
                if StreamState.get(state, "thread")[target_id],
                  do: {[], {:error, "Thread #{target_id} already exists."}},
                  else: {changes, :ok}
              end)
            else
              {:error, "Thread #{source_id} was deleted."}
            end
          catch
            kind, reason ->
              discard(copies)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end

        unless result == :ok, do: discard(copies)
        if result == :ok and side_chat?, do: settle_beside(source_id, target_id), else: result
      end
    end
  end

  defp tagged(target, []), do: target
  defp tagged(target, tags), do: Map.put(target, "tags", tags)

  defp titled(thread, true), do: "#{thread["title"]} side chat"
  defp titled(thread, false), do: "#{thread["title"]} fork"

  defp beside(source, thread, command) do
    selection = command["modelSelection"]
    mode = command["runtimeMode"] || thread["runtimeMode"]

    cond do
      message = SideChat.refusal(source, thread) ->
        {:error, message}

      # The mode it copies is left to the user, as in `thread.runtime-mode.set`.
      message = mode != thread["runtimeMode"] && Limits.mode_refusal(mode) ->
        {:error, message}

      # The history goes with it as it does when a thread switches to another provider.
      is_map(selection) and selection["instanceId"] != instance(thread) ->
        case HalC2.Settings.provider_off(thread["projectId"], selection["instanceId"]) do
          nil ->
            HalC2.Orchestration.CommandPolicy.ensure(selection["instanceId"], :context_handoff)

          reason ->
            {:error, reason}
        end

      true ->
        :ok
    end
  end

  # What a side chat starts from: the source's last finished run, or nil when it has none.
  defp fork_run(source, command, side_chat?) do
    case source_run(source, command["sourcePoint"]) do
      # A run its provider finished ("waiting": not settled yet) is as good a point.
      {:ok, run} ->
        with :ok <- completed(run, ["completed", "waiting"]), do: {:ok, run}

      {:error, _none} = refused ->
        if side_chat? and command["sourcePoint"]["type"] not in ["run", "checkpoint"],
          do: {:ok, nil},
          else: refused
    end
  end

  # What a composer would send with next, unsent, wins over what the thread runs with
  # (upstream #32315). The source's pull requests stay its own, and so do its tags: a side
  # chat is hidden with its parent, so a copy would only outlive the parent's.
  defp as_side_chat(target, command) do
    named = for key <- ~w(runtimeMode interactionMode), command[key], do: {key, command[key]}
    selection = command["modelSelection"]

    target
    |> put_in(["lineage", "sideChat"], true)
    |> Map.drop(~w(pullRequests tags))
    |> Map.merge(Map.new(named))
    |> Map.merge(
      if is_map(selection),
        do: %{"modelSelection" => selection, "providerInstanceId" => selection["instanceId"]},
        else: %{}
    )
  end

  # A delete of the parent takes the side chats its rows name (`SideChat.of/1`). One made
  # as the parent was deleted is named by then, or finds the parent gone here.
  defp settle_beside(source_id, target_id) do
    HalC2.Streams.flush_shell(target_id)
    hook(:beside, source_id)

    if live(state(source_id), source_id) do
      :ok
    else
      Orchestration.dispatch(%{
        "type" => "thread.delete",
        "commandId" => "side-chat-orphan:#{target_id}",
        "threadId" => target_id
      })

      {:error, "Thread #{source_id} was deleted."}
    end
  end

  defp instance(thread),
    do: thread["providerInstanceId"] || get_in(thread, ["modelSelection", "instanceId"])

  # A fork keeps its source's pull request links, but their news wakes the source
  # only (upstream #16623): each copy is subscribed to nothing until the fork asks.
  defp unwatched(%{"pullRequests" => links} = thread) when is_list(links),
    do: %{
      thread
      | "pullRequests" =>
          for(
            link <- links,
            is_map(link),
            do: link |> Map.put("notify", []) |> Map.delete("notifyPassing")
          )
    }

  defp unwatched(thread), do: thread

  # A fork usually starts from a transcript where the provider cannot fork its
  # own conversation. A caller that requires a native fork (`forkStrategy:
  # "native_fork"`, as thread tooling that continues the provider session does)
  # is refused in the provider's name instead of silently getting a transcript.
  defp native_fork_policy(thread, %{"forkStrategy" => "native_fork"} = command) do
    instance =
      thread["providerInstanceId"] || get_in(thread, ["modelSelection", "instanceId"]) ||
        "codex"

    from_specific = get_in(command, ["sourcePoint", "type"]) in ["run", "checkpoint"]
    HalC2.Orchestration.CommandPolicy.ensure_native_fork(instance, from_specific)
  end

  defp native_fork_policy(_thread, _command), do: :ok

  @spec merge_back(map) :: :ok | {:error, String.t()}
  def merge_back(%{"sourceThreadId" => fork_id, "targetThreadId" => parent_id} = command) do
    # As in `fork/1`: the parent is handed none of the turns a rewind dropped.
    Rollback.finish_left(fork_id)
    fork = state(fork_id)
    thread = live(fork, fork_id)

    forked =
      fork
      |> StreamState.list("context-transfer")
      |> Enum.find(&(&1["type"] == "fork" and &1["sourceThreadId"] == parent_id))

    with %{} <- thread || {:error, "Thread #{fork_id} was not found."},
         true <-
           (get_in(thread, ["lineage", "parentThreadId"]) == parent_id and forked != nil) ||
             {:error, "Thread #{fork_id} is not a fork of #{parent_id}."},
         {:ok, run} <- source_run(fork, command["sourcePoint"]),
         :ok <- SideChat.answered(fork, thread, run),
         :ok <- mergeable(fork, run) do
      at = command["createdAt"] || Entities.now()
      hook(:merging, parent_id)

      HalC2.Streams.transact(parent_id, :thread, fn state ->
        waiting = for merge <- Handoff.merges_waiting(state), do: merge["id"]

        # The parent has seen the fork's work up to the last merge an agent of its got.
        base =
          state
          |> StreamState.list("context-transfer")
          |> Enum.filter(
            &(&1["type"] == "merge_back" and &1["status"] == "consumed" and
                &1["sourceThreadId"] == fork_id and &1["id"] not in waiting)
          )
          |> Enum.max_by(& &1["consumedAt"], fn -> nil end)
          |> case do
            nil -> forked["sourcePoint"]
            consumed -> consumed["sourcePoint"]
          end

        transfer =
          transfer(
            command,
            "merge_back",
            fork_id,
            parent_id,
            elem(point(fork, run), 0),
            base,
            run,
            at
          )

        # A newer merge from the same fork replaces one the parent has not used yet.
        superseded =
          for earlier <- StreamState.list(state, "context-transfer"),
              earlier["id"] in waiting and earlier["sourceThreadId"] == fork_id,
              do:
                Orchestration.upsert(state, "context-transfer", earlier["id"], fn entity ->
                  Map.merge(entity, %{
                    "status" => "superseded",
                    "error" => "Superseded by merge-back transfer #{transfer["id"]}.",
                    "updatedAt" => at
                  })
                end)

        case refusal(state, parent_id, fork_id) do
          nil -> {superseded ++ [create("context-transfer", transfer["id"], transfer)], :ok}
          message -> {[], {:error, message}}
        end
      end)
    end
  end

  defp state(thread_id), do: HalC2.Streams.state(thread_id)

  @doc """
  Why the parent `state` refuses a merge-back from `fork_id` right now, or nil when it
  takes it.
  """
  @spec refusal(StreamState.t(), String.t(), String.t()) :: String.t() | nil
  def refusal(state, parent_id, fork_id) do
    cond do
      !live(state, parent_id) ->
        "Thread #{parent_id} was not found."

      busy?(state) ->
        "Thread #{parent_id} must be idle with an empty queue before a fork is merged back into it."

      other_fork?(state, fork_id) ->
        "Thread #{parent_id} already has pending context from another fork."

      true ->
        nil
    end
  end

  # A merge-back goes to the parent's next run, so it waits for a parent with no run
  # going and none queued: a run already on its way, or a queued message, would take
  # or miss work handed to it after it was decided (upstream #23554, #26901).
  defp busy?(state),
    do:
      Enum.any?(
        StreamState.list(state, "run"),
        &(&1["status"] in ~w(queued preparing starting running waiting))
      )

  # Another fork's merge the parent has not used yet (`Handoff.merges_waiting/2`) holds its
  # next run; a newer merge from the same fork supersedes its own instead.
  defp other_fork?(state, fork_id),
    do: Enum.any?(Handoff.merges_waiting(state), &(&1["sourceThreadId"] != fork_id))

  # A deleted thread is gone as far as forking and merging go.
  defp live(state, thread_id) do
    case StreamState.get(state, "thread")[thread_id] do
      %{"deletedAt" => deleted} when deleted != nil -> nil
      thread -> thread
    end
  end

  # Work can be merged back once its provider has finished with it, or while the run
  # waits on the user (an approval or a question).
  defp mergeable(state, run) do
    waiting? =
      run["status"] == "running" and
        Enum.any?(StreamState.list(state, "runtime-request"), fn request ->
          request["status"] == "pending" and
            get_in(StreamState.get(state, "node"), [request["nodeId"], "runId"]) == run["id"]
        end)

    if waiting?, do: :ok, else: completed(run, ["completed", "waiting"])
  end

  defp source_run(state, %{"type" => "run", "runId" => run_id}),
    do: found(StreamState.get(state, "run")[run_id])

  defp source_run(state, %{"type" => "checkpoint", "checkpointId" => checkpoint_id}) do
    with %{"runId" => run_id} <- StreamState.get(state, "checkpoint")[checkpoint_id],
         do: found(StreamState.get(state, "run")[run_id]),
         else: (_ -> found(nil))
  end

  defp source_run(state, _latest_stable) do
    state
    |> StreamState.list("run")
    |> Enum.filter(&(&1["status"] == "completed"))
    |> Enum.max_by(&(&1["ordinal"] || 0), fn -> nil end)
    |> found()
  end

  defp found(nil), do: {:error, "No stable source run was found."}
  defp found(run), do: {:ok, run}

  defp completed(run, statuses) do
    if run["status"] in statuses,
      do: :ok,
      else: {:error, "Run #{run["id"]} is #{run["status"]}; only finished runs can be used."}
  end

  # Where the source's conversation stood after `run`, natively when its provider says.
  # Before any finished run there is nothing to stand at but the thread.
  defp point(_state, source_id, nil), do: {%{"threadId" => source_id}, nil}
  defp point(state, _source_id, run), do: point(state, run)

  defp point(state, run) do
    attempts =
      for attempt <- StreamState.list(state, "run-attempt"),
          attempt["runId"] == run["id"],
          into: MapSet.new(),
          do: attempt["id"]

    turn =
      state
      |> StreamState.list("provider-turn")
      |> Enum.find(&MapSet.member?(attempts, &1["runAttemptId"]))

    provider_thread = turn && StreamState.get(state, "provider-thread")[turn["providerThreadId"]]

    {provider_thread, turn} =
      if ran_in?(provider_thread, run), do: {provider_thread, turn}, else: {nil, nil}

    point =
      %{
        "threadId" => run["threadId"],
        "runId" => run["id"],
        "checkpointId" => run["checkpointId"],
        "providerThreadRef" => provider_thread && provider_thread["nativeThreadRef"],
        "providerTurnRef" => turn && turn["nativeTurnRef"]
      }
      |> Map.reject(fn {_key, value} -> value == nil end)

    {point, provider_thread}
  end

  # The fork's transfer with what the source's conversation lacked at `run`, which a native
  # fork of it is handed beside it.
  defp lacking(transfer, source_id, %{"nativeThreadRef" => %{}, "id" => id}, run) do
    held = &Handoff.source_held(&1, id, run["ordinal"])

    case HalC2.Streams.read(source_id, held) do
      nil -> transfer
      held -> Map.put(transfer, "sourceHeld", held)
    end
  end

  defp lacking(transfer, _source_id, _provider_thread, _run), do: transfer

  # Whether `run`'s native turn is in `provider_thread`'s native thread, so a fork can
  # start there. In a thread from before each instance had its own provider thread, it
  # is not when the provider thread is still another instance's, or when the run's
  # instance has taken it back since and started a new native thread
  # (`nativeSinceRunOrdinal`, `HalC2.Orchestration.new_run/5`): such a fork gets the
  # history instead.
  defp ran_in?(nil, _run), do: false

  defp ran_in?(provider_thread, run) do
    driver = provider_thread["driver"]

    (provider_thread["providerInstanceId"] || driver) == (run["providerInstanceId"] || driver) and
      (run["ordinal"] || 0) >= (provider_thread["nativeSinceRunOrdinal"] || 0)
  end

  defp transfer(command, type, source_id, target_id, point, base, run, at) do
    %{
      "id" => "context-transfer:#{type}:#{command["commandId"] || Entities.new_id("command")}",
      "type" => type,
      "sourceThreadId" => source_id,
      "targetThreadId" => target_id,
      "sourcePoint" => point,
      "basePoint" => base,
      "sourceProviderInstanceId" => run["providerInstanceId"],
      "targetProviderInstanceId" => nil,
      "targetRunId" => nil,
      "status" => "pending",
      "resolution" => nil,
      "createdBy" => command["createdBy"] || "user",
      "error" => nil,
      "createdAt" => at,
      "updatedAt" => at,
      "consumedAt" => nil
    }
  end

  # The messages the source was imported with, then its runs through `ordinal` and
  # everything they produced, in creation order, as the target's own, with the files
  # they name copied (`own_files/2`): `{:ok, changes, copies}`, or `{:error, message}`
  # when a file cannot be copied.
  # A run the provider finished but the source has not
  # settled is finished history in the copy: left "waiting" it would hold the fork's
  # first message in the queue behind a run nothing there will ever settle.
  # Selecting by ordinal is start order, so a held queued run a newer run passed
  # (renumbered above the fork point when the passer started) is not copied,
  # message and all: queued messages stay in the source, as the fork ledger's
  # queued-message scenario already states for ones queued after the fork point.
  defp history(state, ordinal, target_id, at) do
    runs =
      for run <- StreamState.list(state, "run"),
          run["ordinal"] <= ordinal,
          into: %{},
          do: {run["id"], run}

    waiting = for {id, %{"status" => "waiting"}} <- runs, into: MapSet.new(), do: id

    scopes =
      for checkpoint <- StreamState.list(state, "checkpoint"),
          Map.has_key?(runs, checkpoint["runId"]),
          into: MapSet.new(),
          do: checkpoint["scopeId"]

    origin = Enum.find_value(StreamState.list(state, "thread"), & &1["historyOrigin"])
    provider_threads = StreamState.get(state, "provider-thread")

    rows =
      for {kind, id, entity} <- StreamState.rows(state),
          (kind == "run" and Map.has_key?(runs, id)) or
            (kind in @history and Map.has_key?(runs, entity["runId"])) or
            told?(runs, kind, entity) or
            imported?(origin, kind, entity) or
            (kind == "checkpoint-scope" and MapSet.member?(scopes, id)) do
        entity =
          cond do
            kind == "run" and entity["status"] == "queued" ->
              Map.merge(entity, %{"status" => "cancelled", "queuePosition" => nil})

            kind in ~w(run run-attempt node) and entity["status"] == "waiting" and
                (entity["runId"] || id) in waiting ->
              Map.merge(entity, %{
                "status" => "completed",
                "completedAt" => entity["completedAt"] || at
              })

            true ->
              entity
          end

        entity =
          if kind == "run",
            do: entity |> with_driver(provider_threads) |> dropped_before(),
            else: entity

        {kind, id, Map.put(entity, "threadId", target_id)}
      end

    with {:ok, ids, copies} <- own_files(rows, target_id) do
      {changes, copies} =
        Enum.map_reduce(rows, copies, fn {kind, id, entity}, copies ->
          {entity, made} = entity |> with_files(kind, ids) |> own_app(target_id)
          {create(kind, id, entity), made ++ copies}
        end)

      {:ok, changes, copies}
    end
  end

  # What was merged back into a copied run is part of what that run was told, for
  # `HalC2.Orchestration.Handoff` to hand on with it, as what a side chat heard of its parent
  # is. How it was merged stays in the source.
  defp told?(runs, "context-handoff", handoff) do
    Map.has_key?(runs, handoff["targetRunId"]) and
      (handoff["strategy"] == "fork_delta_summary" or SideChat.handoff?(handoff))
  end

  defp told?(_runs, _kind, _entity), do: false

  # The copied run with the driver that ran it (`Handoff` tells a native `/clear` by it): its
  # provider thread, which says so, stays in the source. A copy of a copy keeps what the
  # first said.
  defp with_driver(run, provider_threads) do
    case provider_threads[run["providerThreadId"]]["driver"] do
      nil -> run
      driver -> Map.put(run, "driver", driver)
    end
  end

  # A turn the source had dropped by a rewind was never in the fork's conversation, unlike
  # one the fork drops itself (`HalC2.Plugins.Host.history/3` tells them apart).
  defp dropped_before(%{"status" => "rolled_back"} = run),
    do: Map.put(run, "droppedBeforeFork", true)

  defp dropped_before(run), do: run

  # The messages of a thread migrated from version 1, or imported from an agent's session,
  # and the items that show them are in no run. They come before every run, so a fork at
  # any run has them, for `HalC2.Orchestration.Handoff` to hand on as it does the source's.
  defp imported?("v1_import", kind, entity) when kind in ~w(message turn-item),
    do: entity["runId"] == nil

  defp imported?(_origin, _kind, _entity), do: false

  # The fork's own copy of each file its messages and question answers name, so it keeps
  # them when the source is deleted: the copy's id for each source id, and the copies' ids.
  # A message and the turn item that shows it name the same files, and get the same copies.
  defp own_files(rows, target_id) do
    named =
      for {kind, _id, entity} <- rows,
          %{"id" => _} = attachment <- entity_files(kind, entity),
          do: attachment

    named = Enum.uniq_by(named, & &1["id"])

    case HalC2.Attachments.copy_into(target_id, named) do
      {:ok, copied} ->
        copies = for {was, now} <- Enum.zip(named, copied), was != now, do: now["id"]
        ids = for {was, now} <- Enum.zip(named, copied), into: %{}, do: {was["id"], now["id"]}
        {:ok, ids, copies}

      {:error, reason} ->
        {:error,
         "The fork could not copy the files its messages carry: #{:file.format_error(reason)}."}
    end
  end

  defp entity_files(kind, entity) do
    own = if files?(kind, entity), do: entity["attachments"], else: []
    own ++ answer_attachments(kind, entity)
  end

  # A message and the turn item that shows it carry attachments.
  defp files?(kind, entity),
    do:
      kind in ~w(message turn-item) and is_list(entity["attachments"]) and
        entity["attachments"] != []

  defp answer_attachments("turn-item", %{"questionAnswer" => %{"attachmentsByQuestionId" => by_q}})
       when is_map(by_q) do
    for {_question, attachments} <- by_q,
        is_list(attachments),
        %{"id" => _} = attachment <- attachments,
        do: attachment
  end

  defp answer_attachments(_kind, _entity), do: []

  # The entity naming the fork's copies, in its attachments, its context's records, and
  # any question answer attachments.
  defp with_files(entity, kind, ids) do
    entity
    |> remap_entity_attachments(kind, ids)
    |> remap_answer_attachments(kind, ids)
  end

  defp remap_entity_attachments(entity, kind, ids) do
    if files?(kind, entity) do
      before = entity["attachments"]
      copied = remap_attachment_list(before, ids)
      context = HalC2.ComposerContext.remap_attachments(entity["context"], before, copied)
      entity = Map.put(entity, "attachments", copied)
      if context, do: Map.put(entity, "context", context), else: entity
    else
      entity
    end
  end

  defp remap_answer_attachments(
         %{"questionAnswer" => %{"attachmentsByQuestionId" => by_q} = qa} = entity,
         "turn-item",
         ids
       )
       when is_map(by_q) do
    remapped =
      Map.new(by_q, fn
        {question, attachments} when is_list(attachments) ->
          {question, remap_attachment_list(attachments, ids)}

        pair ->
          pair
      end)

    %{entity | "questionAnswer" => %{qa | "attachmentsByQuestionId" => remapped}}
  end

  defp remap_answer_attachments(entity, _kind, _ids), do: entity

  defp remap_attachment_list(attachments, ids) do
    Enum.map(attachments, fn
      %{"id" => id} = attachment when is_map_key(ids, id) ->
        Map.put(attachment, "id", ids[id])

      attachment ->
        attachment
    end)
  end

  # An MCP app's document and the images of a tool's output are attachments of the
  # source thread, which deleting the source removes: the fork gets copies of its own.
  # An app whose document is gone keeps its result and loses the reference, and an
  # image whose file is gone loses its block.
  # Returns the item and the ids of the copies made for it.
  defp own_app(item, target_id) do
    {item, document} = own_document(item, target_id)
    {item, output} = own_images(item, "output", target_id)
    {item, images} = own_images(item, "images", target_id)
    {item, document ++ output ++ images}
  end

  defp own_document(%{"mcpApp" => %{"attachmentId" => id} = app} = item, target_id) do
    case HalC2.Attachments.copy(target_id, id) do
      {:ok, copy} -> {%{item | "mcpApp" => %{app | "attachmentId" => copy}}, [copy]}
      :error -> {Map.delete(item, "mcpApp"), []}
    end
  end

  defp own_document(item, _target_id), do: {item, []}

  defp own_images(item, field, target_id) do
    case item do
      %{^field => blocks} when is_list(blocks) ->
        {blocks, copies} =
          Enum.flat_map_reduce(blocks, [], fn block, copies ->
            {block, made} = own_image(block, target_id)
            {block, made ++ copies}
          end)

        {Map.put(item, field, blocks), copies}

      _ ->
        {item, []}
    end
  end

  defp own_image(%{"type" => "image", "id" => id} = block, target_id) when is_binary(id) do
    case HalC2.Attachments.copy(target_id, id) do
      {:ok, copy} -> {[%{block | "id" => copy}], [copy]}
      :error -> {[], []}
    end
  end

  defp own_image(block, _target_id), do: {[block], []}

  # The copies a fork made (`history/4`), for a fork that is not written. Their ids are
  # unique to this attempt, so another fork's are safe.
  # The files come from `HalC2.Attachments.path/1`: `safe_id?` ids inside the
  # attachments folder.
  # sobelow_skip ["Traversal.FileModule"]
  defp discard(ids) do
    for id <- ids, path = HalC2.Attachments.path(%{"id" => id}) do
      File.rm(path)
      File.rm(path <> ".txt")
    end

    :ok
  end

  defp create(kind, id, entity), do: {kind, id, Patch.diff(nil, entity)}

  # Tests act at a stage of a fork or a merge-back: `{module, function, args}`, called with
  # the stage and the id of the thread forked from or merged into.
  defp hook(stage, id) do
    case Application.get_env(:hal_c2, :fork_hook) do
      {m, f, a} -> apply(m, f, a ++ [stage, id])
      nil -> :ok
    end
  end
end
