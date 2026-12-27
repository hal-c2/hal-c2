defmodule HalC2.Orchestration.LimitRecovery do
  @moduledoc """
  Resumes threads a provider stopped on a usage limit. A thread whose latest run failed on a limit with a
  known reset is armed (`limitRecovery` on the thread) when the user asks for it or
  `autoResumeLimitedThreads` / `snoozeLimitedThreads` is on; once the reset passes an
  armed auto-resume sends "Continue where you left off.", or, when the stop held
  messages in the queue, resumes the queue so they run in order instead.

  The due work is derived from the threads' persisted failures and recovery choices,
  so a restart needs no timers restored: the sweep after it finds what became due
  while the MC was down. Archived, settled and waiting-on-you threads are left
  alone, and a newer run (the user sent a message) ends the opportunity. The settings
  do not arm a delegated task's subagent whose caller was archived, deleted or settled:
  nobody would read what it does (upstream #30363, #27951). A choice the user made for
  it, or one armed before the caller was put away, still runs, and unarchiving the
  caller lets the next sweep arm it. Nor do they move a snooze the user set that is still
  running, or replace a choice the user made for the same stop.

  A delegated task whose child stopped on a limit stays open while its child is armed to
  resume (`resumes_at/1`), and ends with the limit otherwise. So `Delegation` arms the
  child itself as it checks on the task (`arm/1`) rather than wait for a sweep, and a
  resume the MC refuses such a child is given up (`give_up/3`), which ends the task,
  unless the user chose anew since.
  """

  use GenServer

  require Logger

  import HalC2.Projection.JS, only: [epoch_ms: 1]

  @interval 30_000
  @stale_ms 86_400_000

  @doc "Options: `interval`, the sweep period in ms, or nil for no timer."
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @interval)
    if interval, do: send(self(), :tick)
    {:ok, interval}
  end

  @impl true
  def handle_info(:tick, interval) do
    # An MC too slow to answer (a machine deep in swap) skips a sweep; the next finds the same work.
    try do
      sweep()
    catch
      :exit, {:timeout, _} = reason ->
        Logger.warning("limit recovery skipped: #{inspect(reason)}")
    end

    Process.send_after(self(), :tick, interval)
    {:noreply, interval, :hibernate}
  end

  @doc """
  Arms and resumes every limited thread on this MC as of `now_ms` (the clock by
  default); returns the commands dispatched. An MC without automatic actions
  (`HAL_C2_MC_NO_AUTO_ACTIONS`) dispatches none. A refused resume is tried again by the
  next sweep, except for a delegated task's child, whose caller waits: it is given up.
  """
  def sweep(now_ms \\ System.system_time(:millisecond)) do
    settings = HalC2.Settings.settings()
    auto_resume = settings["autoResumeLimitedThreads"] == true
    snooze = settings["snoozeLimitedThreads"] == true

    limited =
      Enum.uniq_by(
        HalC2.Shell.query(
          mc: :local,
          kind: "thread",
          where: %{"lastErrorClass" => "usage_limit"}
        ) ++
          HalC2.Shell.query(mc: :local, kind: "thread", present: "limitRecovery"),
        fn {{_mc, thread_id}, _row} -> thread_id end
      )

    for {{_mc, thread_id}, {"thread", row}} <- limited,
        Application.get_env(:hal_c2, :auto_actions, true),
        # The row is the thread's shell, so it rules out what needs nothing (most limited
        # threads, long settled) without reading the stream: a read every sweep kept
        # every such stream loaded, and copied it, for as long as the MC ran. A row
        # trailing its stream is caught up with by a later sweep.
        command(row, auto_resume, now_ms, snooze) != nil,
        command = decide(thread_id, now_ms, settings),
        command != nil do
      case HalC2.Orchestration.dispatch(command) do
        {:ok, _} ->
          command

        error ->
          Logger.warning("limit recovery for #{thread_id} failed: #{inspect(error)}")
          give_up(thread_id, command, error)
          nil
      end
    end
    |> Enum.reject(&is_nil/1)
  end

  # Withdrawn since the sweep read the thread: whoever withdrew it saw to its task, and
  # the thread may be armed anew.
  defp give_up(_thread_id, _command, {:error, %{"code" => "limit-resume-withdrawn"}}), do: nil

  # Gives up the resume `command` the MC refused the child of an open delegated task, so
  # the task ends with the limit instead of waiting on a resume that may never be taken.
  # A thread on its way to another MC is refused only until the move is over, and any may be
  # until the plugin host knows its providers.
  defp give_up(thread_id, %{"usageLimitContinuationOfRunId" => run_id} = command, _error) do
    thread = HalC2.Streams.get(thread_id, "thread", thread_id)

    with %{"relationshipToParent" => "subagent", "parentThreadId" => caller}
         when is_binary(caller) <- thread["lineage"],
         nil <- thread["moving"],
         false <- HalC2.Plugins.starting?(),
         true <- HalC2.Orchestration.Delegation.working_task?(caller, thread_id) do
      HalC2.Orchestration.give_up_resume(thread_id, run_id, command["commandId"])
      HalC2.Orchestration.Delegation.resume_dropped(thread_id)
    end
  end

  defp give_up(_thread_id, _command, _error), do: nil

  @doc """
  When the thread whose stream is `state` goes on by itself after the usage limit its
  latest run ended on: the reset an armed resume waits for, or the end of a longer
  snooze. Nil when nothing resumes it: no resume is armed, it was cancelled, or the thread
  was archived, settled, deleted, moved or switched to another agent since.
  """
  def resumes_at(state) do
    with true <- Application.get_env(:hal_c2, :auto_actions, true),
         %{"limitRecovery" => %{}} <- List.first(HalC2.StreamState.list(state, "thread")),
         thread = HalC2.Projection.Shell.thread_shell(state),
         true <- thread["status"] == "failed" and thread["lastErrorClass"] == "usage_limit",
         true <- resumes?(thread, thread["latestRunId"]),
         true <- Enum.all?(~w(archivedAt deletedAt movedTo), &(thread[&1] == nil)),
         true <- thread["settledOverride"] != "settled" do
      [thread["usageLimitResetAt"], thread["snoozedUntil"]]
      |> Enum.reject(&is_nil/1)
      |> Enum.max_by(&epoch_ms/1)
    else
      _ -> nil
    end
  end

  @doc "Whether the thread whose stream is `state` stopped on a usage limit nothing resumes it from."
  def stays_limited?(state) do
    thread = HalC2.Projection.Shell.thread_shell(state)

    thread["status"] == "failed" and thread["lastErrorClass"] == "usage_limit" and
      resumes_at(state) == nil
  end

  @doc """
  Whether a turn the thread whose stream is `state` started at `now_ms` would only end on
  the usage limit its latest run ended on: it is still on that run's provider, and the reset
  is ahead, was never said, or has a resume of its own to come first. A thread whose
  provider named no reset stays spent until its next run.
  """
  def spent?(state, now_ms) do
    thread = HalC2.Projection.Shell.thread_shell(state)
    run = state |> HalC2.StreamState.list("run") |> HalC2.Projection.Shell.latest_run()
    reset = epoch_ms(thread["usageLimitResetAt"])
    instance = get_in(thread, ["modelSelection", "instanceId"]) || thread["providerInstanceId"]

    thread["status"] == "failed" and thread["lastErrorClass"] == "usage_limit" and
      instance == run["providerInstanceId"] and
      (reset == nil or reset > now_ms or resumes_at(state) != nil)
  end

  @doc """
  Arms the thread whose stream is `state` now if the settings have a sweep arm it. Whoever
  asks `resumes_at/1` right after a run ended calls this first: until the next sweep a
  limited thread that will resume looks like one that will not.
  """
  def arm(state) do
    with %{} = arm <- due_arm(state),
         {:error, _} = error <- HalC2.Orchestration.dispatch(arm) do
      Logger.warning("arming the resume of #{arm["threadId"]} failed: #{inspect(error)}")
    end

    :ok
  end

  # The command that arms the thread now, or nil.
  defp due_arm(state) do
    settings = HalC2.Settings.settings()

    with true <- Application.get_env(:hal_c2, :auto_actions, true),
         [%{} | _] <- HalC2.StreamState.list(state, "thread"),
         %{"type" => "thread.metadata.update"} = arm <-
           command(
             HalC2.Projection.Shell.thread_shell(state),
             settings["autoResumeLimitedThreads"] == true,
             System.system_time(:millisecond),
             settings["snoozeLimitedThreads"] == true
           ) do
      arm
    else
      _ -> nil
    end
  end

  @doc """
  The command a sweep at `now_ms` dispatches for `thread_id`, or nil: `command/5`
  decided on the thread as its stream has it now (rows trail their streams), with the
  recovery `settings`. The continuation it decides on commits only while `resumes?/2`
  still holds of the thread it commits on.
  """
  def decide(thread_id, now_ms, settings \\ HalC2.Settings.settings()) do
    state = HalC2.Streams.state(thread_id)

    command(
      HalC2.Projection.Shell.thread_shell(state),
      settings["autoResumeLimitedThreads"] == true,
      now_ms,
      settings["snoozeLimitedThreads"] == true,
      held_queue?(state)
    )
  end

  @doc """
  The command that moves a limited thread's recovery on at `now_ms`: arming it, the
  continuation once its reset passed, or nil. The continuation resumes the queue when
  `held_queue?` (the stop held messages behind it), else it is a message of its own.
  The failed run and its reset identify one opportunity; the queue's first message
  starting is a newer run, which ends it.

  An arm says what the settings ask for, marked `armedBySettings`. Its commit weighs that
  against what the user chose, on the thread it commits on: a snooze or a choice made after
  the sweep read the thread counts too.
  """
  def command(thread, auto_resume, now_ms, snooze \\ false, held_queue? \\ false) do
    reset_ms = epoch_ms(thread["usageLimitResetAt"])
    stopped_ms = epoch_ms(thread["latestRunCompletedAt"] || thread["updatedAt"])
    recovery = thread["limitRecovery"]

    cond do
      thread["status"] != "failed" or thread["lastErrorClass"] != "usage_limit" or
        thread["latestRunId"] == nil or reset_ms == nil or thread["archivedAt"] != nil or
        thread["settledOverride"] == "settled" or thread["pendingRuntimeRequest"] != nil ->
        nil

      # An already-expired window reported with a fresh failure cannot start a retry loop.
      stopped_ms != nil and reset_ms <= stopped_ms ->
        nil

      recovery["runId"] != thread["latestRunId"] or
          recovery["resetAt"] != thread["usageLimitResetAt"] ->
        # A reset more than a day overdue is old news (an update's sweep found it), so it is
        # not freshly armed; a choice the user made for it still runs.
        if ((auto_resume and reset_ms > now_ms - @stale_ms) or (snooze and reset_ms > now_ms)) and
             not caller_put_away?(thread) do
          %{
            "type" => "thread.metadata.update",
            "commandId" => "limit-arm:#{identity(thread, reset_ms)}",
            "threadId" => thread["id"],
            "armedBySettings" => true,
            "limitRecovery" => %{
              "runId" => thread["latestRunId"],
              "resetAt" => thread["usageLimitResetAt"],
              "autoResume" => auto_resume and reset_ms > now_ms - @stale_ms,
              "snooze" => snooze and reset_ms > now_ms
            }
          }
        end

      not resumes?(thread, thread["latestRunId"]) or reset_ms > now_ms or
          (epoch_ms(thread["snoozedUntil"]) || 0) > now_ms ->
        nil

      true ->
        id = resume_id(thread)

        if held_queue? do
          %{
            "type" => "queue.resume",
            "commandId" => id,
            "threadId" => thread["id"],
            "usageLimitContinuationOfRunId" => thread["latestRunId"]
          }
        else
          %{
            "type" => "message.dispatch",
            "commandId" => id,
            "messageId" => id,
            "threadId" => thread["id"],
            "usageLimitContinuationOfRunId" => thread["latestRunId"],
            "text" => "Continue where you left off.",
            "attachments" => [],
            "dispatchMode" => %{"type" => "start_immediately"},
            "createdBy" => "user",
            "creationSource" => "server"
          }
        end
    end
  end

  @doc """
  The id of the command that resumes `thread` (its shell): one for each run, its reset and
  the choice that has it resumed, so no resume is sent twice.
  """
  def resume_id(thread) do
    request = thread["limitRecovery"]["requestId"] || "legacy"
    "limit-resume:#{identity(thread, epoch_ms(thread["usageLimitResetAt"]))}:#{request}"
  end

  @doc """
  Whether the recovery choice on `thread` (its shell, `HalC2.Projection.Shell.thread_shell/2`)
  still has run `run_id` resumed at its reset: the choice is for that run, still the latest,
  and for the thread's current reset, with auto-resume on, for the agent it was made for.
  The sweep decides on a continuation from a read of the thread and dispatches it after, so
  the continuation's commit asks this again of the state it commits on, and a cancel that
  committed in between wins.
  """
  def resumes?(thread, run_id) do
    recovery = thread["limitRecovery"]

    is_map(recovery) and is_binary(run_id) and run_id == thread["latestRunId"] and
      recovery["runId"] == run_id and recovery["resetAt"] == thread["usageLimitResetAt"] and
      recovery["autoResume"] == true and not switched_agent?(recovery, thread)
  end

  @doc """
  Whether the thread of sidebar row `thread`, stopped on a usage limit, still has a
  continuation to come at `now_ms`: an auto-resume or a snooze armed for this failure (a
  snooze of the user's own in its place counts until the reset all the same), or one the
  recovery `settings` will arm, as `command/5` does: an auto-resume for a reset at most a
  day past, a snooze for a reset still ahead. Its worktree is kept for it
  (`HalC2.StorageCleanup`), and a subagent's thread does not settle with its parent before
  it (`HalC2.Orchestration.Settlement`).
  """
  def pending?(thread, settings, now_ms) do
    reset = epoch_ms(thread["usageLimitResetAt"])
    stopped = epoch_ms(thread["latestRunCompletedAt"] || thread["updatedAt"])
    recovery = thread["limitRecovery"] || %{}

    armed? =
      recovery["runId"] == thread["latestRunId"] and
        recovery["resetAt"] == thread["usageLimitResetAt"]

    thread["status"] == "failed" and thread["lastErrorClass"] == "usage_limit" and
      thread["latestRunId"] != nil and reset != nil and thread["archivedAt"] == nil and
      thread["settledOverride"] != "settled" and
      if armed? do
        resumes?(thread, thread["latestRunId"]) or
          ((recovery["snooze"] == true or thread["snoozedUntil"] != nil) and reset > now_ms)
      else
        (stopped == nil or reset > stopped) and
          ((settings["autoResumeLimitedThreads"] == true and reset > now_ms - @stale_ms) or
             (settings["snoozeLimitedThreads"] == true and reset > now_ms))
      end
  end

  @doc """
  Whether `recovery` was made for an agent other than the one `thread` is on now. Such a
  choice is not carried out by the agent the user switched to, nor kept by an update that
  leaves it out. A recovery naming no agent (older data) counts as made for this one.
  """
  def switched_agent?(%{"instanceId" => made_for}, thread) when is_binary(made_for),
    do: get_in(thread, ["modelSelection", "instanceId"]) != made_for

  def switched_agent?(_recovery, _thread), do: false

  # A subagent's caller that is archived, deleted or settled, as the MC it lives on has it
  # (not the record a move left behind); one no MC knows any more is gone.
  defp caller_put_away?(%{
         "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => caller}
       })
       when is_binary(caller) do
    rows = for {_key, {"thread", row}} <- HalC2.Shell.query(id: caller, kind: "thread"), do: row

    case Enum.reject(rows, &is_map(&1["movedTo"])) do
      [] when rows != [] ->
        false

      live ->
        Enum.all?(
          live,
          &(&1["archivedAt"] != nil or &1["deletedAt"] != nil or
              &1["settledOverride"] == "settled")
        )
    end
  end

  defp caller_put_away?(_thread), do: false

  defp held_queue?(state),
    do:
      Enum.any?(
        HalC2.StreamState.list(state, "run"),
        &(&1["status"] == "queued" and &1["queueHeld"] == true)
      )

  defp identity(thread, reset_ms), do: "#{thread["id"]}:#{thread["latestRunId"]}:#{reset_ms}"
end
