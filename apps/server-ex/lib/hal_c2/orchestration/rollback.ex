defmodule HalC2.Orchestration.Rollback do
  @moduledoc """
  `checkpoint.rollback`: rewinds a thread to one of its checkpoints. The worktree goes
  back to the checkpoint unless `restoreFiles` is false, the provider drops the later
  turns from its conversation, and the later runs become `rolled_back`, which hides
  them from the timeline. A step that fails undoes the ones before it, so files,
  conversation and thread never disagree about where the thread stands.

  Restoring files resets the whole checkout, so it needs a worktree only this
  thread uses, and a snapshot of the files as they are to go back to: without one
  nothing is restored (#3181).
  """

  alias HalC2.Checkpoint.Restores
  alias HalC2.Orchestration
  alias HalC2.Orchestration.Entities
  alias HalC2.StreamState

  @shared_workspace "File restore requires an isolated worktree. This workspace may contain changes from another thread. Rewind the conversation without restoring files instead."
  @active ~w(preparing starting running waiting)
  @finished ~w(completed failed interrupted)

  @spec run(map) :: :ok | {:error, String.t()}
  def run(%{"threadId" => thread_id} = command) do
    # The files go back first: a restore that fails then leaves the provider's
    # conversation as it was, still matching what the thread shows. The provider drops
    # its turns second, and if it cannot, the files return to where they were.
    with {:ok, plan} <- HalC2.Streams.transact(thread_id, :thread, &{[], plan(&1, command)}),
         {:ok, undo, patch} <- restore_and_rewind(plan),
         :ok <- HalC2.Streams.transact(thread_id, :thread, &{settle(&1, plan, patch), :ok}) do
      for checkpoint <- plan.stale, do: HalC2.Checkpoint.delete_ref(plan.cwd, checkpoint["ref"])
      if undo, do: HalC2.Checkpoint.delete_ref(plan.cwd, undo)
      HalC2.Vcs.Watch.refresh(plan.cwd)
      HalC2.Workspace.invalidate(plan.cwd)
      # The turn rolled back may have been all a subagent's task waited on (work it
      # left in the background, say); nothing else ends a run to check (hal-c2#524).
      HalC2.Streams.Tasks.start(fn ->
        HalC2.Orchestration.Delegation.report(thread_id, nil, "rolled_back")
      end)

      HalC2.Streams.Tasks.start(fn -> HalC2.ScheduledTasks.run_ended(thread_id, nil) end)

      :ok
    end
  end

  # A turn starting in this checkout, or one overlapping it, waits until the files are
  # back and the provider has rewound (or the files returned).
  defp restore_and_rewind(%{restore: false} = plan), do: rewound(plan)
  defp restore_and_rewind(plan), do: Restores.hold(plan.cwd, fn -> rewound(plan) end)

  defp rewound(plan) do
    with :ok <- check_isolated(plan),
         {:ok, undo} <- restore(plan),
         {:ok, patch} <- rewind_checked(plan) |> reported(plan) |> or_undo(plan, undo),
         do: {:ok, undo, patch}
  end

  # A provider that rewound must say where its conversation now stands: an
  # empty report leaves the thread disagreeing with the provider, so the
  # checkpoint is not restored. (The fresh context `rewind/1` marks for a
  # provider that cannot roll back is such a report.)
  defp reported({:ok, patch}, plan) do
    if plan.drop > 0 and patch == %{} do
      {:error,
       HalC2.Orchestration.UserFacingErrors.capability_message(
         plan.instance,
         :rollback_snapshot
       )}
    else
      {:ok, patch}
    end
  end

  defp reported(error, _plan), do: error

  defp or_undo({:error, message}, plan, undo), do: {:error, message <> undo(plan, undo)}
  defp or_undo(ok, _plan, _undo), do: ok

  # Puts the worktree back as `restore/1` found it and drops the snapshot. One that
  # cannot be put back keeps its snapshot, the only copy of the user's work, and says
  # where it is: what to add to the rewind's error.
  defp undo(_plan, nil), do: ""

  defp undo(plan, ref) do
    case HalC2.Checkpoint.restore(plan.cwd, ref) do
      :ok ->
        HalC2.Checkpoint.delete_ref(plan.cwd, ref)
        ""

      {:error, reason} ->
        require Logger

        Logger.warning(
          "rewind of #{plan.thread_id} could not put its files back from #{ref}: #{inspect(reason)}"
        )

        "\n\nYour files may not all be back as they were. They are saved in git: run " <>
          "`git restore --source=#{ref} -- .` in #{plan.cwd} to get them back."
    end
  end

  defp plan(state, command) do
    thread = StreamState.get(state, "thread")[command["threadId"]]
    runs = StreamState.list(state, "run")
    checkpoint = StreamState.get(state, "checkpoint")[command["checkpointId"]]
    scope = checkpoint && StreamState.get(state, "checkpoint-scope")[checkpoint["scopeId"]]

    provider_thread =
      thread && StreamState.get(state, "provider-thread")[thread["activeProviderThreadId"]]

    restore = command["restoreFiles"] != false

    cond do
      thread == nil ->
        {:error, "Thread #{command["threadId"]} was not found."}

      Enum.any?(runs, &(&1["status"] in @active)) ->
        {:error, "Interrupt the current turn before rewinding."}

      checkpoint == nil or checkpoint["status"] != "ready" ->
        {:error, "Checkpoint #{command["checkpointId"]} cannot be restored."}

      scope == nil or scope["id"] != command["scopeId"] ->
        {:error, "Checkpoint #{command["checkpointId"]} is not in scope #{command["scopeId"]}."}

      provider_thread == nil ->
        {:error, "No active provider thread exists for rollback."}

      # A provider with no way to rewind its conversation (Antigravity) is
      # refused in its name before any file moves. A provider plugin that
      # cannot roll back goes through `rewind/1`'s fresh context instead.
      refusal = rewind_refusal(provider_thread) ->
        {:error, refusal}

      true ->
        target = checkpoint["appRunOrdinal"] || 0
        later = Enum.filter(runs, &(&1["ordinal"] > target and &1["status"] in @finished))
        ordinals = MapSet.new(later, & &1["ordinal"])

        # A provider turn carries its run's ordinal.
        turns =
          state
          |> StreamState.list("provider-turn")
          |> Enum.filter(&(&1["providerThreadId"] == provider_thread["id"]))

        # A turn whose native ref is null left nothing in the provider's
        # conversation (a Pi command, or a rewind Pi made): nothing to drop.
        dropped =
          Enum.filter(
            turns,
            &(MapSet.member?(ordinals, &1["ordinal"]) and
                not (Map.has_key?(&1, "nativeTurnRef") and &1["nativeTurnRef"] == nil))
          )

        resumed = if target > 0, do: Enum.find(turns, &(&1["ordinal"] == target)), else: %{}
        head_thread = get_in(resumed, ["nativeThreadRef", "nativeId"])
        native = in_head_thread(provider_thread, head_thread, turns, dropped)

        {:ok,
         %{
           thread_id: thread["id"],
           project_id: thread["projectId"],
           instance: provider_thread["providerInstanceId"],
           driver: provider_thread["driver"],
           provider_thread: provider_thread,
           native_thread_id: native.thread,
           fork: carried(provider_thread),
           model: get_in(thread, ["modelSelection", "model"]),
           selection_instance: get_in(thread, ["modelSelection", "instanceId"]),
           cwd: scope["cwd"],
           worktree: thread["worktreePath"],
           target: target,
           target_turn: Enum.any?(turns, &(&1["ordinal"] == target)),
           runs: later,
           drop: Enum.count(native.dropped),
           first_dropped:
             native.dropped
             |> Enum.min_by(& &1["ordinal"], fn -> %{} end)
             |> get_in(["nativeTurnRef", "nativeId"]),
           head: get_in(resumed, ["nativeTurnRef", "nativeId"]),
           # The conversation the head is in, for a provider whose thread can go on in a
           # new one (Claude's `/clear`); nil for a turn that did not record it.
           head_thread: head_thread,
           # The first run of the Codex native thread the rewind goes back to, when it is
           # not the provider thread's current one (`in_head_thread/4`); nil otherwise.
           head_since: native.since,
           checkpoint: checkpoint,
           restore: restore,
           stale:
             state
             |> StreamState.list("checkpoint")
             |> Enum.filter(
               &(&1["scopeId"] == scope["id"] and &1["status"] == "ready" and
                   (&1["appRunOrdinal"] || 0) > target)
             )
         }}
    end
  end

  # The native thread a Codex rewind works in, the turns it drops there and, when that
  # is not the provider thread's current one, the first run held there (`since`). A
  # Codex thread goes on in a new native thread when a run starts a fresh session or a
  # handoff starts a new conversation (`HalC2.Orchestration.Handoff`), and the turns
  # before stay in the one they ran in, which Codex still resumes: a rewind to one of
  # them resumes that thread and drops only its own later turns (#3415). Claude resumes
  # its head's session itself (`head_thread`), and a turn that did not record its
  # thread rewinds the current one.
  defp in_head_thread(provider_thread, head_thread, turns, dropped) do
    current = get_in(provider_thread, ["nativeThreadRef", "nativeId"])

    if provider_thread["driver"] == "codex" and head_thread not in [nil, current] do
      own = Enum.filter(turns, &(get_in(&1, ["nativeThreadRef", "nativeId"]) == head_thread))

      %{
        thread: head_thread,
        dropped: Enum.filter(dropped, &(&1 in own)),
        since: own |> Enum.map(& &1["ordinal"]) |> Enum.min()
      }
    else
      %{thread: current, dropped: dropped, since: nil}
    end
  end

  defp rewind_refusal(provider_thread) do
    instance = provider_thread["providerInstanceId"]
    driver = provider_thread["driver"] || Orchestration.driver_for(instance)

    if HalC2.Plugins.declared(driver) == nil do
      case HalC2.Orchestration.CommandPolicy.ensure(instance, :rollback) do
        :ok -> nil
        {:error, message} -> message
      end
    end
  end

  # A Codex session carried from another machine and not yet opened: the rewind
  # forks it from its copy first (`HalC2.PortableSessions`).
  defp carried(%{"carriedSession" => %{"driver" => "codex"} = session} = provider_thread) do
    if provider_thread["nativeThreadRef"] == nil,
      do: %{thread: session["nativeId"], turn: nil, path: session["path"]}
  end

  defp carried(_provider_thread), do: nil

  # The provider the plan was made against must still be the thread's active
  # one when the rewind runs: rewinding another provider's conversation would
  # drop turns from the wrong history.
  defp rewind_checked(plan) do
    thread =
      plan.thread_id
      |> HalC2.Streams.state()
      |> StreamState.get("thread")
      |> Map.get(plan.thread_id, %{})

    # Compared with what the plan recorded, not with the provider thread's
    # instance: picking another provider in the composer changes the
    # selection without moving the conversation, and a selection that names
    # no instance compares equal to itself.
    if thread["activeProviderThreadId"] == plan.provider_thread["id"] and
         get_in(thread, ["modelSelection", "instanceId"]) == plan.selection_instance do
      rewind(plan)
    else
      {:error,
       "Active provider changed before rollback target #{plan.checkpoint["id"]} could execute on thread #{plan.thread_id}."}
    end
  end

  # Codex is asked to drop the turns after the target turn; without that turn
  # in the history the MC recorded for it, the count cannot be worked out.
  defp rewind(%{driver: "codex", target: target, target_turn: false} = plan)
       when target > 0,
       do:
         {:error,
          "Cannot roll back Codex thread #{plan.provider_thread["id"]}: target turn was not found in the provider's turn history."}

  # Nothing to drop from the conversation when every later run is already gone, unless
  # the rewind goes back to an older Codex native thread, which the provider thread
  # resumes from now on.
  defp rewind(%{drop: 0, head_since: nil}), do: {:ok, %{}}

  defp rewind(%{driver: "claudeAgent", target: target, head: nil}) when target > 0,
    do: {:error, "Cannot rewind this Claude thread: no message was recorded for that turn."}

  # A provider plugin that cannot roll its conversation back starts the next turn in
  # a fresh context, marked as no longer matching the provider's own history. A
  # provider that fails to drop the turns fails the whole rewind; nothing has changed yet.
  defp rewind(plan) do
    provider = HalC2.Plugins.declared(plan.driver)

    if provider == nil or :rollback in (provider[:capabilities] || []) do
      runtime = Orchestration.runtime(plan.instance)
      rollback = fn -> runtime.rollback(plan.thread_id, plan) end

      with {:error, reason} <-
             Orchestration.session_call(rollback, {:error, "its session stopped"}),
           do:
             {:error,
              "Failed to roll back #{plan.driver} provider thread #{plan.provider_thread["id"]}: #{reason}"}
    else
      {:ok, %{"nativeThreadRef" => nil, "contextDivergent" => true}}
    end
  end

  # Restores the files when asked: `{:ok, ref}` names a snapshot of the worktree as it
  # was (nil when nothing was restored), for `undo/2`. A checkpoint that cannot be
  # restored says so before the snapshot is taken.
  defp restore(%{restore: false}), do: {:ok, nil}

  defp restore(plan) do
    ref = "refs/hal-c2/orchestration-v2/rewind-undo/#{HalC2.Environment.uuid4()}"

    with :ok <- HalC2.Checkpoint.restorable(plan.cwd, plan.checkpoint["ref"]) |> restored(),
         :ok <- snapshot(plan, ref),
         :ok <-
           HalC2.Checkpoint.restore(plan.cwd, plan.checkpoint["ref"])
           |> restored()
           |> or_undo(plan, ref),
         do: {:ok, ref}
  end

  # The user's files as they are, kept at `ref`. A capture that fails may already have
  # kept a submodule's.
  defp snapshot(plan, ref) do
    with {:error, reason} <- HalC2.Checkpoint.capture(plan.cwd, ref) do
      HalC2.Checkpoint.delete_ref(plan.cwd, ref)

      {:error,
       "The files were not restored: your current files could not be saved first, so the " <>
         "rewind could not have been undone. Nothing was changed. Rewind the conversation " <>
         "without restoring files instead. To restore them too, fix this and try again: " <>
         detail(reason)}
    end
  end

  defp restored(:ok), do: :ok

  defp restored({:error, reason}),
    do: {:error, "Could not restore the checkpoint: #{detail(reason)}"}

  # Why a capture or restore failed. One another git process blocks says so, instead of
  # leaving the user to read git's lock complaint.
  defp detail(:ignored_workspace), do: "the repository ignores this folder."
  defp detail({_status, detail}), do: detail(detail)
  defp detail(reason) when is_atom(reason), do: to_string(:file.format_error(reason))
  defp detail(reason) when not is_binary(reason), do: inspect(reason)

  defp detail(detail) do
    if detail =~ "index.lock",
      do:
        "git's index lock (index.lock) is held by another git process; try again once it is free.",
      else: detail
  end

  defp settle(state, plan, patch) do
    at = Entities.now()
    # A provider that rewinds into a copy of its conversation renames the kept turns:
    # old native turn id -> new.
    {renamed, patch} = Map.pop(patch, "nativeTurnRefs", %{})

    provider_thread =
      Orchestration.upsert(state, "provider-thread", plan.provider_thread["id"], fn entity ->
        entity
        |> Map.merge(patch)
        |> then(&if(plan.fork && patch != %{}, do: Map.delete(&1, "carriedSession"), else: &1))
        |> Map.merge(%{
          "lastRunOrdinal" => settled_last_run_ordinal(state, plan),
          "status" => "idle",
          "updatedAt" => at
        })
      end)

    stale =
      for checkpoint <- plan.stale,
          do:
            Orchestration.upsert(
              state,
              "checkpoint",
              checkpoint["id"],
              &Map.put(&1, "status", "stale")
            )

    turns =
      for turn <- StreamState.list(state, "provider-turn"),
          turn["providerThreadId"] == plan.provider_thread["id"],
          copy = renamed[get_in(turn, ["nativeTurnRef", "nativeId"])],
          do:
            Orchestration.upsert(
              state,
              "provider-turn",
              turn["id"],
              &put_in(&1, ["nativeTurnRef", "nativeId"], copy)
            )

    rolled_back = &Map.merge(&1, %{"status" => "rolled_back", "completedAt" => at})

    runs =
      Enum.flat_map(plan.runs, fn run ->
        [
          Orchestration.upsert(state, "run", run["id"], rolled_back),
          run["rootNodeId"] && Orchestration.upsert(state, "node", run["rootNodeId"], rolled_back)
        ]
      end)

    forks =
      for id <- reopened_forks(state, MapSet.new(plan.runs, & &1["id"]), patch),
          do: Orchestration.upsert(state, "context-transfer", id, &reopen(&1, at))

    # An upsert that changes nothing is nil.
    Enum.reject([provider_thread | stale ++ turns ++ runs ++ forks], &is_nil/1)
  end

  # Where the provider thread's latest run stands once settled: the rewind's
  # target, unless a message decided while the rewind ran already named a
  # later run as its latest. That run resumes the rewound conversation, so
  # settling must not move the marker back under it. Only a run that started
  # counts: one still queued, or cancelled from the queue, is above the
  # target too, but the provider never saw it, so the marker must not claim
  # it did.
  defp settled_last_run_ordinal(state, plan) do
    rolled = MapSet.new(plan.runs, & &1["id"])

    decided =
      for run <- StreamState.list(state, "run"),
          run["ordinal"] > plan.target,
          not MapSet.member?(rolled, run["id"]),
          run["status"] in @active,
          do: run["ordinal"]

    case Enum.max([plan.target | decided]) do
      0 -> nil
      latest -> latest
    end
  end

  @doc """
  The native forks a rewind gives back: a fork transfer a rolled-back run consumed
  natively, when the provider's rewind left it no conversation (`patch` clears
  `nativeThreadRef`). Pending again, it has the next run fork the source at the same
  point, so the fork keeps the history it was made with rather than starting empty.
  """
  @spec reopened_forks(StreamState.t(), MapSet.t(String.t()), map) :: [String.t()]
  def reopened_forks(state, rolled_run_ids, patch) do
    if Map.has_key?(patch, "nativeThreadRef") and patch["nativeThreadRef"] == nil do
      for transfer <- StreamState.list(state, "context-transfer"),
          transfer["type"] == "fork" and transfer["status"] == "consumed",
          get_in(transfer, ["resolution", "strategy"]) == "native_fork",
          MapSet.member?(rolled_run_ids, transfer["targetRunId"]),
          do: transfer["id"]
    else
      []
    end
  end

  defp reopen(transfer, at) do
    transfer
    |> Map.drop(["targetRunId", "consumedAt", "resolution"])
    |> Map.merge(%{"status" => "pending", "updatedAt" => at})
  end

  defp check_isolated(%{restore: false}), do: :ok

  defp check_isolated(plan),
    do: if(isolated?(plan), do: :ok, else: {:error, @shared_workspace})

  # The thread's own worktree, which no other thread on this MC uses or has
  # used: a thread still pointing at it (archived ones included, through a
  # symbolic link or directly), or one whose checkpoints were taken in it
  # before it moved elsewhere, makes the workspace shared, since restoring
  # would reset the whole checkout under both.
  defp isolated?(plan) do
    cwd = Restores.real(plan.cwd)

    plan.worktree != nil and cwd == Restores.real(plan.worktree) and
      not Enum.any?(other_threads(plan.thread_id), fn {id, row} ->
        (row["worktreePath"] != nil and Restores.real(row["worktreePath"]) == cwd) or
          Enum.any?(scope_cwds(id), &(&1 != nil and Restores.real(&1) == cwd))
      end)
  end

  defp other_threads(thread_id) do
    for {{_mc, id}, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
        id != thread_id,
        row["deletedAt"] == nil,
        do: {id, row}
  end

  # Folds only the thread's checkpoint-scope events from the log: a rollback
  # must not rebuild every other thread's whole stream state (messages
  # included) just to see where its checkpoints were taken. The log is
  # append-only, so nothing a snapshot holds is missing here.
  defp scope_cwds(thread_id) do
    path = HalC2.Store.path()

    path
    |> HalC2.Store.reduce_stream(
      thread_id,
      0,
      %{},
      fn event, scopes ->
        event = HalC2.Store.readable(event, scopes[event.entity], path, thread_id)

        cond do
          StreamState.void?(event) ->
            scopes

          scope = HalC2.Patch.apply(scopes[event.entity], event.patch) ->
            Map.put(scopes, event.entity, scope)

          true ->
            Map.delete(scopes, event.entity)
        end
      end,
      kinds: ["checkpoint-scope"]
    )
    |> Map.values()
    |> Enum.map(& &1["cwd"])
    |> Enum.uniq()
  end
end
