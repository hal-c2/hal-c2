defmodule HalC2.Orchestration.Rollback do
  @moduledoc """
  `checkpoint.rollback`: rewinds a thread to one of its checkpoints. The worktree goes
  back to the checkpoint unless `restoreFiles` is false, the provider drops the later
  turns from its conversation, and the later runs become `rolled_back`, which hides
  them from the timeline. A step that fails undoes the ones before it, so files,
  conversation and thread never disagree about where the thread stands.

  The last step cannot undo the provider's, so a rewind that reached the provider is
  only ever finished (#3738): what is left to record is noted on its effect
  (`HalC2.Orchestration.Effects.note/2`), and a later try, the thread's next message,
  rewind, fork, merge back or move (`finish_left/1`), or the next boot records that and
  nothing else. One cut off before the note is not run again over the user's files: the
  thread says what is known.

  Restoring files resets the whole checkout, so it needs a worktree only this
  thread uses, no other thread's turn at work in it, and a snapshot of the files as they
  are to go back to: without one nothing is restored (#3181).
  """

  alias HalC2.Checkpoint.LeftOut
  alias HalC2.Checkpoint.Restores
  alias HalC2.Orchestration
  alias HalC2.Orchestration.{Effects, Entities, SideChat}
  alias HalC2.StreamState

  @shared_workspace "File restore requires an isolated worktree. This workspace may contain changes from another thread. Rewind the conversation without restoring files instead."
  @side_chat "Restoring files would also undo what a side chat of this thread did, or is doing. Rewind the conversation without restoring files instead, or delete the side chat first."
  @own_turn "Interrupt the current turn before rewinding."
  @active ~w(preparing starting running waiting)
  @finished ~w(completed failed interrupted)

  @undo_refs "refs/hal-c2/orchestration-v2/rewind-undo"

  @doc """
  The effect arguments of a rewind asked for by `command`. They name the ref the user's
  files are saved at, so a later try can tell whether an earlier one got to the files.
  """
  @spec args(map) :: map
  def args(command) do
    if restores?(command),
      do: %{"command" => command, "undo" => new_undo_ref()},
      else: %{"command" => command}
  end

  @doc "One try of a rewind's recorded effect (`HalC2.Orchestration.Effects`)."
  @spec run(map) :: :ok | {:error, String.t()} | {:retry, String.t()}
  def run(%{"threadId" => thread_id, "args" => args} = effect) do
    finish_left(thread_id)

    case effect["progress"] || begun(effect) do
      nil -> start(effect, args["undo"] || new_undo_ref())
      %{"notice" => notice} -> tell(effect, notice)
      progress -> finish(effect, progress)
    end
  rescue
    # The rewind before this one, which this one waits for, is the one refused.
    error in HalC2.Streams.Unrecorded ->
      case Effects.unfinished(thread_id) do
        [%{"progress" => %{"runs" => _} = left} | _] -> {:retry, unrecorded(left, error)}
        _ -> reraise error, __STACKTRACE__
      end
  end

  @doc """
  Finishes the thread's rewinds that could not be recorded when they ran. Called before
  the thread goes on, as its provider already has.

  Raises `HalC2.Streams.Unrecorded` while the store still refuses, as the caller's own
  commit would: the caller lets it through, and what is left stays for the next one.
  """
  @spec finish_left(String.t()) :: :ok | no_return
  def finish_left(thread_id) do
    for %{"id" => id, "progress" => progress} = effect <- Effects.unfinished(thread_id) do
      record(effect, progress)
      Effects.finished(id)
    end

    :ok
  end

  # The files go back first: a restore that fails then leaves the provider's
  # conversation as it was, still matching what the thread shows. The provider drops
  # its turns second, and if it cannot, the files return to where they were.
  defp start(%{"threadId" => thread_id, "args" => %{"command" => command}} = effect, ref) do
    again = effect["attempts"] > 1

    with {:ok, plan} <- HalC2.Streams.transact(thread_id, :thread, &{[], plan(&1, command)}),
         # One that restores files only gets here when no try before it did (`begun/1`).
         plan = Map.merge(plan, %{undo: ref, repeat: again and not plan.restore}),
         {:ok, undo, patch} <- restore_and_rewind(plan) do
      progress = progress(plan, undo, patch)
      Effects.note(effect["id"], progress)
      finish(effect, progress)
    else
      # Nobody waits for the answer after a restart, and a refusal then does not tell
      # what the try before it had the provider do.
      {:error, reason} ->
        if effect["interrupted"],
          do: tell(effect, if(again, do: unsure(nil, nil), else: reason)),
          else: {:error, reason}
    end
  end

  # The notice that ends a rewind which restores files and whose earlier try left no note;
  # nil when the rewind may run (again). The files may have been worked on since a
  # restart, so a rewind it caught is not started late.
  defp begun(%{"args" => %{"command" => command} = args} = effect) do
    cwd =
      if restores?(command) and (effect["interrupted"] || effect["attempts"] > 1),
        do: scope_cwd(effect["threadId"], command["scopeId"])

    cond do
      cwd == nil -> nil
      not untouched?(cwd, args["undo"]) -> %{"notice" => unsure(cwd, args["undo"])}
      effect["interrupted"] -> %{"notice" => untouched()}
      true -> nil
    end
  end

  defp scope_cwd(thread_id, scope_id) do
    state = HalC2.Streams.state(thread_id)
    get_in(StreamState.get(state, "checkpoint-scope"), [scope_id, "cwd"])
  end

  # Whether git says there is no snapshot, so no file was restored. Without an answer, or
  # a name to ask for (a rewind recorded before rewinds named theirs), it may be there.
  defp untouched?(_cwd, nil), do: false

  defp untouched?(cwd, ref),
    do: match?({:ok, %{status: 1}}, HalC2.Git.run(cwd, ~w(show-ref --verify --quiet) ++ [ref]))

  # What is left once the provider has rewound, all a later try or boot needs.
  defp progress(plan, undo, patch) do
    %{
      "providerThreadId" => plan.provider_thread["id"],
      "target" => plan.target,
      "runs" => Enum.map(plan.runs, &Map.take(&1, ~w(id rootNodeId))),
      "stale" => Enum.map(plan.stale, &Map.take(&1, ~w(id ref))),
      "carried" => plan.fork != nil,
      "patch" => patch,
      "undo" => undo[:ref],
      "kept" => kept(undo[:kept] || []),
      "cwd" => plan.cwd
    }
  end

  defp finish(effect, progress) do
    record(effect, progress)
  rescue
    error in HalC2.Streams.Unrecorded -> {:retry, unrecorded(progress, error)}
  end

  # Ends the rewind with `notice` in its thread and as its answer.
  defp tell(effect, notice) do
    Effects.note(effect["id"], %{"notice" => notice})
    record(effect, %{"notice" => notice})
    {:error, notice}
  rescue
    HalC2.Streams.Unrecorded -> {:retry, notice}
  end

  defp record(%{"threadId" => thread_id, "id" => id}, %{"notice" => notice}) do
    fields = %{"title" => "Rewind not finished", "message" => notice, "level" => "error"}

    HalC2.Streams.transact(
      thread_id,
      :thread,
      &{notice(&1, id, latest_run(&1, []), fields), :ok}
    )
  end

  defp record(%{"threadId" => thread_id} = effect, progress) do
    :ok =
      HalC2.Streams.transact(
        thread_id,
        :thread,
        &{settle(&1, progress) ++ kept_notice(&1, effect, progress), :ok}
      )

    %{"cwd" => cwd, "undo" => undo} = progress

    for checkpoint <- progress["stale"], do: HalC2.Checkpoint.delete_ref(cwd, checkpoint["ref"])
    if undo, do: HalC2.Checkpoint.delete_ref(cwd, undo)
    HalC2.Vcs.Watch.refresh(cwd)
    HalC2.Workspace.invalidate(cwd)
    # The turn rolled back may have been all a subagent's task waited on (work it
    # left in the background, say); nothing else ends a run to check (hal-c2#524).
    HalC2.Streams.Tasks.start(fn ->
      HalC2.Orchestration.Delegation.report(thread_id, nil, "rolled_back")
    end)

    HalC2.Streams.Tasks.start(fn -> HalC2.ScheduledTasks.run_ended(thread_id, nil) end)

    :ok
  end

  # What the restore left as it was, for the user to know the rewind did not change it.
  defp kept([]), do: nil

  defp kept(entries) do
    "Checkpoints leave out build caches and untracked files over " <>
      "#{div(LeftOut.max_file_bytes(), 1024 * 1024)} MB, so the rewind left these as they " <>
      "are: #{LeftOut.describe(entries)}."
  end

  # Said on the run the rewind went back to, or on the thread when it dropped them all. A
  # rewind noted before rewinds kept anything has no `kept`.
  defp kept_notice(state, %{"id" => effect_id, "threadId" => thread_id}, progress) do
    if message = progress["kept"] do
      run =
        latest_run(state, Enum.map(progress["runs"], & &1["id"])) ||
          %{"threadId" => thread_id, "providerThreadId" => progress["providerThreadId"]}

      fields = %{"title" => "Not kept in this checkpoint", "message" => message}
      notice(state, effect_id, run, fields)
    else
      []
    end
  end

  # The thread's latest run but for those rolled back, `dropped` (ids) among them.
  defp latest_run(state, dropped) do
    state
    |> StreamState.list("run")
    |> Enum.reject(&(&1["status"] == "rolled_back" or &1["id"] in dropped))
    |> Enum.max_by(& &1["ordinal"], fn -> nil end)
  end

  # Once for each rewind, and not at all without a run to say it on.
  defp notice(state, effect_id, run, fields) do
    id = "turn-item:rewind:#{effect_id}"

    if run == nil or StreamState.fetch(state, "turn-item", id) != nil do
      []
    else
      ids = %{
        thread: run["threadId"],
        run: run["id"],
        root_node: run["rootNodeId"],
        provider_thread: run["providerThreadId"]
      }

      ordinal = Orchestration.next_ordinal(state)

      item =
        Entities.turn_item(
          ids,
          id,
          "system_notice",
          ordinal,
          "completed",
          Entities.now(),
          fields
        )

      [Orchestration.create("turn-item", id, item)]
    end
  end

  defp unrecorded(%{"undo" => undo, "cwd" => cwd}, error) do
    what =
      if undo,
        do: "Your files and the agent's conversation were rewound",
        else: "The agent's conversation was rewound"

    "#{what}, but the rewind could not be recorded: #{Exception.message(error)}. The thread " <>
      "still shows the later turns. HAL-C2 records the rewind with your next message here, " <>
      "or when HAL-C2 restarts." <>
      if(undo,
        do:
          "\n\nUntil then, your files as they were before the rewind are saved in git: " <>
            by_hand(undo, cwd),
        else: ""
      )
  end

  defp untouched,
    do:
      "HAL-C2 stopped before this rewind began. Nothing was changed. Rewind again if you " <>
        "still want to."

  # `cwd` is nil for a rewind of the conversation alone.
  defp unsure(cwd, undo) do
    files =
      cond do
        cwd == nil ->
          ""

        undo == nil ->
          "\n\nYour files may have been restored too. As they were before the rewind, they are " <>
            "saved in git: `git for-each-ref #{@undo_refs}` in #{cwd} lists where."

        true ->
          "\n\nYour files may have been restored too. As they were before the rewind, they are " <>
            "saved in git: " <> by_hand(undo, cwd)
      end

    "This rewind was cut short, and HAL-C2 cannot tell whether the agent's conversation was " <>
      "rewound. The thread still shows the later turns. Ask the agent what it did last to " <>
      "find out." <> files
  end

  # How the user gets back the files saved at `ref`. Git's own command looks for no
  # repository in its way, and leaves what the rewind added.
  defp by_hand(ref, cwd),
    do:
      "run `git restore --source=#{ref} -- .` in #{cwd} to get them back. That deletes a git " <>
        "repository standing where one of those files was, so move any out of the way first. " <>
        "Files the rewind added stay."

  defp restores?(command), do: command["restoreFiles"] != false
  defp new_undo_ref, do: "#{@undo_refs}/#{HalC2.Environment.uuid4()}"

  # A turn starting in this checkout, or one overlapping it, waits until the files are
  # back and the provider has rewound (or the files returned). One already at work there
  # refuses the restore instead: it may go on for hours.
  defp restore_and_rewind(%{restore: false} = plan), do: rewound(plan)

  defp restore_and_rewind(plan) do
    Restores.claim(plan.cwd, fn others ->
      with :ok <- check_idle(plan, others.turns),
           :ok <- check_isolated(plan),
           :ok <- check_placed(others.unplaced),
           :ok <- check_unclaimed(plan, others.holds),
           :ok <- check_out(plan),
           do: rewound(plan)
    end)
  end

  # The worktree may have lost its checkout, or be gone, and git restores nothing there
  # until it has one again. Whoever shares it is asked about once more then: git could not
  # tell of the folders inside one that was gone.
  defp check_out(plan) do
    case Orchestration.restore_checkout(plan.thread_id) do
      :there ->
        :ok

      :made ->
        check_isolated(plan)

      {:error, %{"message" => message}} ->
        {:error,
         "The files were not restored: the worktree has no git checkout. #{message} Your " <>
           "files are as they were. Rewind the conversation without restoring files instead."}
    end
  end

  defp rewound(plan) do
    with {:ok, undo} <- restore(plan),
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

  defp undo(plan, %{ref: ref}) do
    case HalC2.Checkpoint.restore_over(plan.cwd, ref, plan.checkpoint["ref"]) do
      :ok ->
        HalC2.Checkpoint.delete_ref(plan.cwd, ref)
        ""

      {:error, reason} ->
        require Logger

        Logger.warning(
          "rewind of #{plan.thread_id} could not put its files back from #{ref}: #{inspect(reason)}"
        )

        "\n\nYour files may not all be back as they were. Putting them back failed: " <>
          "#{detail(reason)}\n\nThey are saved in git: " <> by_hand(ref, plan.cwd)
    end
  end

  defp plan(state, command) do
    thread = StreamState.get(state, "thread")[command["threadId"]]
    runs = StreamState.list(state, "run")
    checkpoint = StreamState.get(state, "checkpoint")[command["checkpointId"]]
    scope = checkpoint && StreamState.get(state, "checkpoint-scope")[checkpoint["scopeId"]]

    provider_thread =
      thread && StreamState.get(state, "provider-thread")[thread["activeProviderThreadId"]]

    cond do
      thread == nil ->
        {:error, "Thread #{command["threadId"]} was not found."}

      Enum.any?(runs, &(&1["status"] in @active)) ->
        {:error, @own_turn}

      not target?(state, checkpoint, runs, restores?(command)) ->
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
        target = run_ordinal(state, checkpoint, runs)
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
           drop_messages: user_messages(state, later, native.dropped),
           first_dropped:
             native.dropped
             |> Enum.min_by(& &1["ordinal"], fn -> %{} end)
             |> get_in(["nativeTurnRef", "nativeId"]),
           head: get_in(resumed, ["nativeTurnRef", "nativeId"]),
           # The native thread was given the thread's earlier conversation for a turn it
           # drops, which its Codex cannot take back: it is left for a new one. One marked
           # `noInput` was given nothing; the mark is for an MC that does not know that.
           leaves:
             Enum.any?(native.dropped, &(&1["givenHistory"] == true and &1["noInput"] != true)),
           # The conversation the head is in, for a provider whose thread can go on in a
           # new one (Claude's `/clear`); nil for a turn that did not record it.
           head_thread: head_thread,
           # The first run of the Codex native thread the rewind goes back to, when it is
           # not the provider thread's current one (`in_head_thread/4`); nil otherwise.
           head_since: native.since,
           checkpoint: checkpoint,
           restore: restores?(command),
           stale:
             state
             |> StreamState.list("checkpoint")
             |> Enum.filter(
               &(&1["scopeId"] == scope["id"] and &1["status"] == "ready" and
                   run_ordinal(state, &1, runs) > target)
             )
         }}
    end
  end

  # Whether a rewind can go back to `checkpoint`: to the start, or to a run still standing.
  # Restoring files needs the files it saved; the conversation alone does without, as
  # outside git, where no checkpoint has any (upstream #18379).
  defp target?(_state, nil, _runs, _restore), do: false
  defp target?(_state, %{"status" => "stale"}, _runs, _restore), do: false
  defp target?(_state, %{"status" => status}, _runs, true) when status != "ready", do: false

  defp target?(state, checkpoint, runs, _restore) do
    ordinal = run_ordinal(state, checkpoint, runs)
    ordinal == 0 or Enum.any?(runs, &(&1["ordinal"] == ordinal and &1["status"] in @finished))
  end

  # The run a checkpoint was taken after, 0 for the thread's start. A baseline names none
  # (`HalC2.Checkpoint.baselines/6`): it was taken after the last run begun by its place,
  # whose own checkpoint it was recorded over when that had no files. A fork's start has
  # the place of the last run it was forked with, which is not a run of its own.
  defp run_ordinal(_state, %{"appRunOrdinal" => ordinal}, _runs) when is_integer(ordinal),
    do: ordinal

  defp run_ordinal(state, checkpoint, runs) do
    place = checkpoint["ordinalWithinScope"] || 0

    last =
      runs
      |> Enum.filter(&(&1["ordinal"] <= place and &1["status"] not in ~w(queued cancelled)))
      |> Enum.max_by(& &1["ordinal"], fn -> nil end)

    if last != nil and own_run?(state, last, checkpoint["scopeId"]),
      do: last["ordinal"],
      else: 0
  end

  # Not one copied into the thread by a fork, whose node keeps the scope of its source.
  defp own_run?(state, run, scope_id) do
    node = run["rootNodeId"] && StreamState.fetch(state, "node", run["rootNodeId"])
    node["checkpointScopeId"] in [nil, scope_id]
  end

  # The native thread a Codex rewind works in, the turns it drops there and, when that
  # is not the provider thread's current one, the first run held there (`since`). A
  # Codex thread goes on in a new native thread when a run starts a fresh session or a
  # handoff starts a new conversation (`HalC2.Orchestration.Handoff`), and the turns
  # before stay in the one they ran in, which Codex still resumes: a rewind to one of
  # them resumes that thread and drops only its own later turns (#3415). Claude resumes
  # its head's session itself (`head_thread`). A rewind to the start, or to a turn that
  # did not record its thread, works in the current one, which holds only the turns
  # since it began (`nativeSinceRunOrdinal`).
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
      since = provider_thread["nativeSinceRunOrdinal"] || 0
      %{thread: current, dropped: Enum.filter(dropped, &(&1["ordinal"] >= since)), since: nil}
    end
  end

  # How many of the user's messages the `dropped` turns of the runs `later` gave the
  # provider, which is what a Codex that drops by count counts. A run gave its own
  # once, however many turns it took (each retry of an overloaded one is another), and
  # none when it only had Codex go on with its goal or, sent no input, with a stopped turn
  # (`noInput`; a Resume that had to hand Codex the conversation is a message). What the user
  # steered it to counts too, but only in a run that completed: a stopped or failed one
  # may hold a steer Codex never read. Too few leaves some of a dropped turn; too many
  # drops one the user kept.
  defp user_messages(state, later, dropped) do
    ordinals = MapSet.new(dropped, & &1["ordinal"])
    runs = for run <- later, run["ordinal"] in ordinals, into: %{}, do: {run["id"], run}
    silent = for %{"noInput" => true} = turn <- dropped, into: MapSet.new(), do: turn["ordinal"]

    state
    |> StreamState.run_rows(Map.keys(runs))
    |> Enum.reduce(map_size(runs), fn
      {"message", id, %{"role" => "user"} = message}, count ->
        run = runs[message["runId"]]
        own = id == run["userMessageId"]

        cond do
          own and (goal_resumed?(message) or run["ordinal"] in silent) -> count - 1
          own or run["status"] != "completed" or message["steer"] != nil -> count
          true -> count + 1
        end

      _row, count ->
        count
    end)
  end

  defp goal_resumed?(message),
    do:
      message["attachments"] in [nil, []] and
        HalC2.Codex.Goals.parse(message["text"] || "") == :resume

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
             Orchestration.session_call(rollback, {:error, "its session stopped"}) do
        said = with %{"message" => message} <- reason, do: message

        {:error,
         "Failed to roll back #{plan.driver} provider thread #{plan.provider_thread["id"]}: #{said}"}
      end
    else
      {:ok, %{"nativeThreadRef" => nil, "contextDivergent" => true}}
    end
  end

  # Restores the files when asked: `{:ok, undo}` names a snapshot of the worktree as it
  # was (`ref`), for `undo/2`, and what the restore left as it was (`kept`); nil when
  # nothing was restored. A checkpoint that cannot be restored says so before the snapshot
  # is taken.
  defp restore(%{restore: false}), do: {:ok, nil}

  defp restore(%{undo: ref} = plan) do
    with :ok <- HalC2.Checkpoint.restorable(plan.cwd, plan.checkpoint["ref"]) |> restored(),
         :ok <- snapshot(plan, ref),
         {:ok, kept} <-
           HalC2.Checkpoint.restore_keeping(plan.cwd, plan.checkpoint["ref"])
           |> restored()
           |> or_undo(plan, %{ref: ref}),
         do: {:ok, %{ref: ref, kept: kept}}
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

  defp restored({:error, reason}),
    do: {:error, "Could not restore the checkpoint: #{detail(reason)}"}

  defp restored(ok), do: ok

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

  # What records the rewind. Nothing once it is recorded: the thread may have gone on
  # since, and a try that finds it so must not move it back.
  defp settle(state, progress) do
    marks =
      for(%{"id" => id} <- progress["runs"], do: {"run", id, "rolled_back"}) ++
        for(%{"id" => id} <- progress["stale"], do: {"checkpoint", id, "stale"})

    recorded? =
      marks != [] and
        Enum.all?(marks, fn {kind, id, status} ->
          StreamState.fetch(state, kind, id)["status"] == status
        end)

    if recorded?, do: [], else: settled(state, progress)
  end

  defp settled(state, %{"patch" => patch, "providerThreadId" => provider_thread_id} = progress) do
    at = Entities.now()
    # A provider that rewinds into a copy of its conversation renames the kept turns:
    # old native turn id -> new.
    {renamed, patch} = Map.pop(patch, "nativeTurnRefs", %{})

    provider_thread =
      Orchestration.upsert(state, "provider-thread", provider_thread_id, fn entity ->
        entity
        |> Map.merge(patch)
        |> Map.merge(begins_after(state, progress["runs"], patch))
        |> then(
          &if(progress["carried"] && patch != %{},
            do: Map.delete(&1, "carriedSession"),
            else: &1
          )
        )
        |> Map.merge(%{
          "lastRunOrdinal" => settled_last_run_ordinal(state, progress),
          "status" => "idle",
          "updatedAt" => at
        })
      end)

    stale =
      for checkpoint <- progress["stale"],
          do:
            Orchestration.upsert(
              state,
              "checkpoint",
              checkpoint["id"],
              &Map.put(&1, "status", "stale")
            )

    turns =
      for turn <- StreamState.list(state, "provider-turn"),
          turn["providerThreadId"] == provider_thread_id,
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
      Enum.flat_map(progress["runs"], fn run ->
        [
          Orchestration.upsert(state, "run", run["id"], rolled_back),
          run["rootNodeId"] && Orchestration.upsert(state, "node", run["rootNodeId"], rolled_back)
        ]
      end)

    rolled = MapSet.new(progress["runs"], & &1["id"])

    forks =
      for id <- reopened_forks(state, rolled, provider_thread_id, patch),
          do: Orchestration.upsert(state, "context-transfer", id, &reopen(&1, at))

    # An upsert that changes nothing is nil.
    Enum.reject([provider_thread | stale ++ turns ++ runs ++ forks], &is_nil/1)
  end

  # With its conversation gone, the next one begins after the runs rolled back: it is not
  # the one the thread was imported with, nor one they opened (`Handoff.plan/6`).
  defp begins_after(state, runs, patch) do
    ordinals = for %{"id" => id} <- runs, do: StreamState.fetch(state, "run", id)["ordinal"]

    if ordinals != [] and Map.get(patch, "nativeThreadRef", :kept) == nil,
      do: %{"nativeSinceRunOrdinal" => Enum.max(ordinals) + 1},
      else: %{}
  end

  # Where the provider thread's latest run stands once settled: the rewind's
  # target, unless a message decided while the rewind ran already named a
  # later run as its latest. That run resumes the rewound conversation, so
  # settling must not move the marker back under it. Only a run that started
  # counts: one still queued, or cancelled from the queue, is above the
  # target too, but the provider never saw it, so the marker must not claim
  # it did.
  defp settled_last_run_ordinal(state, %{"target" => target, "runs" => runs}) do
    rolled = MapSet.new(runs, & &1["id"])

    decided =
      for run <- StreamState.list(state, "run"),
          run["ordinal"] > target,
          not MapSet.member?(rolled, run["id"]),
          run["status"] in @active,
          do: run["ordinal"]

    case Enum.max([target | decided]) do
      0 -> nil
      latest -> latest
    end
  end

  @doc """
  The native forks a rewind gives back: a fork transfer a rolled-back run consumed
  natively, when that run's provider thread is left no conversation. The provider's
  rewind of `provider_thread_id` took it (`patch` clears `nativeThreadRef`), or the
  thread never had one: its runs ended before the provider named it. Pending again, the
  fork has the next run fork the source at the same point, so it keeps the history it was
  made with rather than starting empty. One that ran on another provider thread than the
  rewound one still has its conversation there, which goes on.
  """
  @spec reopened_forks(StreamState.t(), MapSet.t(String.t()), String.t(), map) :: [String.t()]
  def reopened_forks(state, rolled_run_ids, provider_thread_id, patch) do
    for transfer <- StreamState.list(state, "context-transfer"),
        transfer["type"] == "fork" and transfer["status"] == "consumed",
        get_in(transfer, ["resolution", "strategy"]) == "native_fork",
        MapSet.member?(rolled_run_ids, transfer["targetRunId"]),
        owner = StreamState.fetch(state, "run", transfer["targetRunId"])["providerThreadId"],
        left = if(owner == provider_thread_id, do: patch, else: %{}),
        not conversation?(StreamState.fetch(state, "provider-thread", owner) || %{}, left),
        do: transfer["id"]
  end

  # Whether a provider thread has a conversation once `patch` is written to it. A session
  # carried from another machine is one still to be opened.
  defp conversation?(provider_thread, patch) do
    before = provider_thread["nativeThreadRef"] || provider_thread["carriedSession"]
    Map.get(patch, "nativeThreadRef", before) != nil
  end

  defp reopen(transfer, at) do
    transfer
    |> Map.drop(["targetRunId", "consumedAt", "resolution"])
    |> Map.merge(%{"status" => "pending", "updatedAt" => at})
  end

  # No turn of `turns`, let go in an overlapping checkout, still works on this one's
  # files. This thread's own is one that began since the plan was made.
  defp check_idle(plan, turns) do
    turns = Enum.sort_by(turns, &(&1.thread != plan.thread_id))

    turns
    |> Enum.zip(Restores.ask(turns, &at_work?/1))
    |> Enum.find_value(:ok, fn {%{thread: id, path: path} = turn, work} ->
      cond do
        work == {:ok, false} or standing(plan, path) == :apart -> nil
        work == :unread -> unsure("whether #{title(id)} is still running a turn in #{path}")
        id == plan.thread_id -> {:error, @own_turn}
        true -> {:error, running(plan, turn)}
      end
    end)
  end

  defp at_work?(%{thread: id, run: run}),
    do: Orchestration.run_under_way?(HalC2.Streams.get(id, "run", run))

  # A turn whose folder could not be read may be at work anywhere, in this checkout too.
  defp check_placed([]), do: :ok
  defp check_placed([nil | _]), do: unsure("which turns are running")
  defp check_placed([id | _]), do: unsure("where #{title(id)} is running its turn")

  defp unsure(what) do
    {:error,
     "The files were not restored: HAL-C2 could not tell #{what}, and restoring files " <>
       "could overwrite a turn's work. Wait a moment and try again, or rewind the " <>
       "conversation without restoring files."}
  end

  # From the sidebar's row, as the thread itself may not answer.
  defp title(id) do
    case HalC2.Shell.row(node(), id) do
      {"thread", %{"title" => title}} when is_binary(title) and title != "" -> ~s("#{title}")
      _ -> "Thread #{id}"
    end
  end

  # Waiting for the turn to end helps only where the workspace is not shared besides.
  defp running(plan, %{thread: id, path: path}) do
    "The files were not restored: #{title(id)} is running a turn in #{path}, and restoring " <>
      "files could overwrite its work. " <>
      if(isolated?(plan),
        do:
          "Stop that turn or wait for it to end and rewind again, or rewind the " <>
            "conversation without restoring files.",
        else: "Rewind the conversation without restoring files instead."
      )
  end

  # Two restores in one checkout would each undo the other's.
  defp check_unclaimed(plan, holds) do
    if Enum.all?(holds, &(standing(plan, &1) == :apart)),
      do: :ok,
      else:
        {:error,
         "The files were not restored: another restore is still putting files back in this " <>
           "workspace. Try again in a moment."}
  end

  # How the folder `path` another thread works in stands to the checkout being restored:
  # `:shared` is the same files (the checkout itself, a folder inside it or the checkout
  # around it); `:around` a plain folder holding the checkout, no checkout itself, so its
  # thread shares nothing until its agent works there; `:apart` one git keeps separate,
  # such as a linked worktree inside a project's main checkout, or one that is gone. A
  # folder git cannot tell of is taken for a checkout.
  defp standing(plan, path) do
    cwd = Restores.real(plan.cwd)
    path = Restores.real(path)

    cond do
      path == cwd -> :shared
      not (Restores.overlap?(path, cwd) and File.dir?(path) and File.dir?(cwd)) -> :apart
      not String.starts_with?(cwd, path) -> inside(cwd, path, plan.checkpoint["ref"])
      HalC2.Checkpoint.no_checkout?(path) -> :around
      true -> inside(path, cwd, "HEAD")
    end
  end

  defp inside(outer, inner, commit),
    do: if(HalC2.Checkpoint.separate?(outer, inner, commit), do: :apart, else: :shared)

  defp check_isolated(plan) do
    cond do
      not isolated?(plan) -> {:error, @shared_workspace}
      shared?(plan, touched_side_chats(plan.thread_id)) -> {:error, @side_chat}
      true -> :ok
    end
  end

  # The thread's own worktree, which no other thread on this MC uses or has
  # used: a thread still pointing at it (archived ones included, through a
  # symbolic link or directly, or at a folder inside or around it), or one whose
  # checkpoints were taken in it before it moved elsewhere, makes the workspace
  # shared, since restoring would reset the whole checkout under both. The thread's own
  # side chats are asked about apart (`check_isolated/1`): one that only talked has
  # nothing there to lose, and deleting the others frees it.
  defp isolated?(plan) do
    cwd = Restores.real(plan.cwd)

    plan.worktree != nil and cwd == Restores.real(plan.worktree) and
      not shared?(plan, other_threads(plan.thread_id))
  end

  defp shared?(plan, threads),
    do: Enum.any?(folders(threads), &(standing(plan, &1) == :shared))

  # Each folder once, as many threads share one and asking git about it takes several
  # runs, and only as far as the caller reads: the threads' own are at hand, while those
  # of their checkpoints are read from the log.
  defp folders(threads) do
    threads
    |> Stream.map(fn {_id, row} -> row["worktreePath"] end)
    |> Stream.concat(Stream.flat_map(threads, fn {id, _row} -> scope_cwds(id) end))
    |> Stream.reject(&is_nil/1)
    |> Stream.uniq()
  end

  defp other_threads(thread_id) do
    for {{_mc, id}, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
        id != thread_id and SideChat.parent(row) != thread_id,
        row["deletedAt"] == nil,
        do: {id, row}
  end

  defp touched_side_chats(thread_id) do
    for id <- SideChat.of(thread_id),
        SideChat.touched?(id),
        {"thread", row} <- [HalC2.Shell.row(node(), id)],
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
