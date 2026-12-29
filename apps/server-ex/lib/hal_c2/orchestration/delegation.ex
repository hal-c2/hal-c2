defmodule HalC2.Orchestration.Delegation do
  @moduledoc """
  Delegated tasks: child work a running thread hands to a subagent through MCP
  (`delegate_task`, `task_status`, `task_cancel`).

  A task is a new thread marked as a subagent of the caller, started with only the
  task prompt, on the caller's provider unless the task names another. The caller's
  thread records it as a `subagent` entity, node, and turn item, so the task shows
  in its timeline. When the child's run ends (`finished/3`), the entity takes the
  child's last answer, and the caller hears about it: an async task (`always`)
  sends the result as a message that runs once the caller is free, and a waiting
  one (`settled_only`) only when the caller's own run is already over.

  What tasks still owe is given up only at the user's own Stop of the caller
  (`stop_wakes/2`, hal-c2#3173): `run.interrupt` with `stopDelegated`, which the clients'
  Stop button, a cancelled task's stop of its child and a page's Stop send, and
  `run.force-stop`, also when it finishes a stop someone else asked for. Archiving or
  deleting the caller gives it up too (`stop_tasks/1`). Nothing else does: not a
  `run.interrupt` without that mark (another client's, an agent's
  `hal_c2_thread_interrupt`, the clean-up of a scheduled prompt or of a flow's step), an
  urgent steer or a retry that restarts the turn, nor any of them on a turn that itself
  brings results. A result not yet delivered then wakes the caller once the turn has
  ended, and one that was is not sent again. The request to interrupt records whose it
  was (`stopDelegated`), for a restart of the MC in between.
  """

  require Logger

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{AppliedModel, AwaitedWorktree, ContinuationRetry}
  alias HalC2.Orchestration.{Entities, LimitRecovery}
  alias HalC2.Orchestration.SecretRequests
  alias HalC2.Projection.PullRequests, as: Links

  @active ~w(preparing starting running waiting)
  @terminal ~w(completed failed interrupted cancelled)
  # What a result puts around the child's answer, written and read back (`holds?/2`).
  @last_word "Last assistant message before the task failed:\n"
  @handed_pull_requests "Pull requests handed to you to watch: "
  @waits HalC2.Orchestration.Delegation.Waits
  @runtime_ranks %{
    "approval-required" => 0,
    "auto-accept-edits" => 1,
    "auto" => 2,
    "full-access" => 3
  }

  @doc "`delegate_task` for the caller thread `row` (a sidebar row) on provider `instance`."
  def delegate(row, instance, input),
    do: HalC2.Pump.run(__MODULE__, {:delegate, row, instance, input})

  @doc false
  def begin_delegate(row, instance, input, call \\ nil) do
    parent = stream(row["id"])
    thread = StreamState.get(parent, "thread")[row["id"]]

    run =
      parent
      |> StreamState.list("run")
      |> Enum.filter(&(&1["status"] in @active))
      |> Enum.max_by(&(&1["ordinal"] || 0), fn -> nil end)

    caller = thread && Entities.in_run(thread, run)

    with :ok <- task_given(input["task"]),
         :ok <- if(run && run["providerInstanceId"] == instance, do: :ok, else: not_active()),
         :new <- repeated(parent, thread, instance, input),
         {:ok, selection} <- target(thread, input["target"]),
         {:ok, runtime} <- mode(thread["runtimeMode"], input["runtimeMode"], :runtime),
         {:ok, runtime} <- HalC2.Mcp.Tools.offered(runtime, input["runtimeMode"], selection),
         {:ok, interaction} <-
           mode(caller["interactionMode"], input["interactionMode"], :interaction),
         {:ok, workspace} <- resolve_workspace(caller, input["workspace"]) do
      task_id =
        request_task_id(thread["id"], input["clientRequestId"]) ||
          "node:subagent:" <> HalC2.Environment.uuid4()

      spec = %{
        "task" => input["task"],
        "prompt" => framed(input),
        "taskId" => task_id,
        "workspace" => workspace,
        "title" => input["title"],
        "modelSelection" => selection,
        "runtimeMode" => runtime,
        "interactionMode" => interaction,
        "completionWake" => if(input["mode"] == "wait", do: "settled_only", else: "always"),
        "createdBy" => "agent",
        "creationSource" => "mcp"
      }

      if input["mode"] == "wait" do
        timeout = delegate_wait_limit(input["timeoutMs"], instance)
        begin_delegate_wait(thread, run, task_id, spec, timeout, call)
      else
        {:done,
         case start(thread, run, spec) do
           {tag, id} when tag in [:ok, :existing] -> {:ok, status(thread["id"], id)}
           {:error, message} -> {:error, "task_not_started", message}
         end}
      end
    else
      {:wait, thread_id, task_id, timeout} ->
        begin_wait(thread_id, task_id, timeout, call)

      other ->
        {:done, other}
    end
  end

  # Waiting from before the child starts, so no request it opens is told twice.
  defp begin_delegate_wait(thread, run, task_id, spec, timeout, call) do
    marked = mark_waiting(task_id)

    started =
      try do
        start(thread, run, spec)
      catch
        kind, reason ->
          unmark_waiting(thread["id"], task_id, marked)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    case started do
      {tag, id} when tag in [:ok, :existing] ->
        enter_wait(thread["id"], id, timeout, marked, call)

      {:error, message} ->
        unmark_waiting(thread["id"], task_id, marked)
        {:done, {:error, "task_not_started", message}}
    end
  end

  @doc """
  `delegated_task.request`: starts a task for the parent's active run as
  `delegate_task` does, for a client or the engine. Without `completionWake` the
  result only wakes the parent once its own run is over (`settled_only`).
  """
  def request(%{"parentThreadId" => parent_id, "parentRunId" => run_id} = command) do
    parent = stream(parent_id)
    thread = StreamState.get(parent, "thread")[parent_id]
    run = StreamState.get(parent, "run")[run_id]

    with %{} <- thread || {:error, "Thread #{parent_id} was not found."},
         :ok <- task_given(command["task"]),
         :ok <-
           if(run && run["status"] in @active,
             do: :ok,
             else: {:error, "parent_not_active", "Parent run #{run_id} is not active."}
           ),
         :ok <- parent_node(parent, run, command["parentNodeId"]),
         caller = Entities.in_run(thread, run),
         {:ok, runtime} <- mode(thread["runtimeMode"], command["runtimeMode"], :runtime),
         {:ok, interaction} <-
           mode(caller["interactionMode"], command["interactionMode"], :interaction),
         selection = command["modelSelection"] || thread["modelSelection"],
         {:ok, runtime} <- HalC2.Mcp.Tools.offered(runtime, command["runtimeMode"], selection),
         {:ok, workspace} <- resolve_workspace(caller, command["workspace"]) do
      with {:ok, _task_id} <-
             start(thread, run, %{
               "task" => command["task"],
               "workspace" => workspace,
               "title" => command["title"],
               "modelSelection" => selection,
               "runtimeMode" => runtime,
               "interactionMode" => interaction,
               "completionWake" => command["completionWake"] || "settled_only",
               "createdBy" => command["createdBy"] || "user",
               "creationSource" => command["creationSource"] || "web"
             }),
           do: :ok
    else
      {:error, _code, message} -> {:error, message}
      {:error, _} = error -> error
    end
  end

  @doc """
  A message `sender_id` sends its finished subagent `child_id` (`hal_c2_thread_send`) is
  more work, and a task of its own (upstream #17696): recorded before `send` dispatches
  the message `message_id`, it ends as any task does, once the child is quiet, its own
  delegates and the background work it waits on included, and wakes the sender with
  the child's last answer then. It begins with the run that message starts; one that
  could not be sent fails. Returns `{send's result, the task id or nil}`.

  Only once all the caller's tasks for the child have ended: a message to a child still
  at work is part of the task it works on. A child on a turn the user started may be
  working then; the follow-up's run waits behind it. With no `sender_id` the message came from
  outside any thread (`mix hal_c2.thread send` in a shell) and the follow-up is the
  task of the child's caller, whether or not that has a turn running (upstream #33446).
  One another thread sends is no task: the caller did not ask for it.

  A message the child already has is a send made again: it is the task recorded for it,
  or none when it joined a turn.
  """
  def follow_up(sender_id, child_id, message_id, text, send) do
    caller_id = sender_id || caller(child_id)

    case caller_id && follow_up_task(sender_id, caller_id, child_id, message_id, text) do
      nil ->
        {send.(), nil}

      task_id ->
        case send.() do
          {:ok, _} = sent ->
            {sent, task_id}

          refused ->
            why =
              case refused do
                {:error, _code, why} when is_binary(why) -> why
                other -> inspect(other)
              end

            message = "The follow-up was not sent: #{why}"
            settle(caller_id, %{"id" => task_id}, "failed", message, "disposed", :once)
            {refused, task_id}
        end
    end
  end

  # The thread a subagent's thread works for.
  defp caller(child_id) do
    case StreamState.get(stream(child_id), "thread")[child_id] do
      %{"lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => id}} -> id
      _ -> nil
    end
  end

  defp follow_up_task(sender_id, caller_id, child_id, message_id, text) do
    child = stream(child_id)
    parent = stream(caller_id)
    tasks = for %{"origin" => "app_owned"} = t <- StreamState.list(parent, "subagent"), do: t
    mine = Enum.filter(tasks, &(&1["childThreadId"] == child_id))
    task_id = follow_up_id(caller_id, message_id)

    with {:sent, nil} <- {:sent, StreamState.fetch(child, "message", message_id)},
         %{"lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => ^caller_id}} =
           thread <- StreamState.get(child, "thread")[child_id],
         [_ | _] <- mine,
         true <- Enum.all?(mine, &(&1["status"] in @terminal)) or :open,
         %{} = caller <- StreamState.get(parent, "thread")[caller_id],
         nil <- caller["deletedAt"],
         %{} = run <- follow_up_run(parent, sender_id) do
      first = Enum.max_by(mine, &(&1["startedAt"] || ""))
      selection = thread["modelSelection"] || %{"instanceId" => first["providerInstanceId"]}

      recorded =
        record(
          caller,
          run,
          task_id,
          child_id,
          selection,
          first["title"],
          text,
          "always",
          first["workspace"],
          Map.merge(%{"followUpMessageId" => message_id}, checkout(thread, first["workspace"]))
        )

      # A caller on its way to another machine hears of no task started here.
      if not match?({:error, _}, recorded), do: task_id
    else
      # A retry of the same send (one `clientRequestId`) finds its task again.
      retried when retried == :open or is_tuple(retried) ->
        if Enum.any?(mine, &(&1["id"] == task_id)), do: task_id

      _ ->
        nil
    end
  end

  @doc """
  The thread on this machine that hears how the subagent's thread `thread` ends, now or
  after a follow-up (`follow_up/5`): the one that delegated to it, while it is here with
  its task. Nil for any other thread, and once the caller was deleted or moved away.
  """
  def reports_to(%{
        "id" => id,
        "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => caller}
      })
      when is_binary(caller) do
    parent = stream(caller)

    tracked? =
      parent
      |> StreamState.list("subagent")
      |> Enum.any?(&(&1["origin"] == "app_owned" and &1["childThreadId"] == id))

    thread = StreamState.get(parent, "thread")[caller]
    if tracked? and thread["deletedAt"] == nil, do: thread
  end

  def reports_to(_thread), do: nil

  # The caller's run a follow-up hangs on: the one at work, or the last that was when the
  # message came from outside any thread. A task on a rewound run, or on one that never
  # started, would not show.
  defp follow_up_run(parent, sender_id) do
    runs = parent |> StreamState.list("run") |> Enum.sort_by(&(&1["ordinal"] || 0), :desc)
    active = Enum.find(runs, &(&1["status"] in @active))
    active || if(sender_id == nil, do: Enum.find(runs, &ran?/1))
  end

  defp ran?(run), do: run["status"] not in ~w(queued rolled_back) and not never_started?(run)

  # A follow-up's id, from its message's, so a retried send names the same task.
  defp follow_up_id(caller_id, message_id),
    do: request_task_id(caller_id, "follow-up\0" <> message_id)

  @doc """
  `delegated_task.wake-policy`: whether the task's result wakes the parent while
  it is busy (`always`) or only once it is idle (`settled_only`). The policy is
  read when the child's run ends.
  """
  def wake_policy(%{"parentThreadId" => parent_id, "taskId" => task_id, "completionWake" => wake}) do
    case subagent(parent_id, task_id) do
      %{"origin" => "app_owned", "completionWake" => ^wake} ->
        {:error,
         "Delegated task #{task_id} already wakes the parent with completionWake #{wake}."}

      %{"origin" => "app_owned"} = task ->
        :ok = update(parent_id, task_id, %{"completionWake" => wake})

        # A task that already ended was decided under its old policy: switching it
        # to always wake a caller that is still working delivers its result now.
        # A caller that has since gone idle already heard it (or can read it from
        # the task's status), so no second wake is sent then.
        if wake == "always" and task["status"] in @terminal and
             get_in(task, ["completionDelivery", "state"]) not in ["delivered", "disposed"] and
             not idle?(stream(parent_id)) do
          deliver(parent_id, task_id, fn _state, _task -> {:wake, :ok} end)
        else
          :ok
        end

      _ ->
        not_app_owned(parent_id, task_id)
    end
  end

  # The node a `delegated_task.request` hangs the task on must be part of the run.
  defp parent_node(_parent, _run, nil), do: :ok

  defp parent_node(parent, run, node_id) do
    if (StreamState.get(parent, "node")[node_id] || %{})["runId"] == run["id"],
      do: :ok,
      else: {:error, "Parent node #{node_id} is not part of active run #{run["id"]}."}
  end

  @doc """
  `delegated_task.completion-delivery.acknowledge` / `.dispose`: the caller saw the
  task's result (naming the run that read it), or no longer wants it. Either way a
  result message still queued behind the caller's run is cancelled, so the result
  is not delivered again. Repeating either is a no-op.
  """
  def resolve_delivery(
        %{"type" => type, "parentThreadId" => parent_id, "taskId" => task_id} = command
      ) do
    state = if type =~ "acknowledge", do: "acknowledged", else: "disposed"

    case subagent(parent_id, task_id) do
      %{"origin" => "app_owned", "completionDelivery" => %{"state" => current}}
      when current == state or (current == "disposed" and state == "acknowledged") ->
        :ok

      %{"origin" => "app_owned"} ->
        observed = if state == "acknowledged", do: command["observedByRunId"]

        :ok =
          update(parent_id, task_id, %{
            "completionDelivery" => %{"state" => state, "observedByRunId" => observed}
          })

        cancel_delivery(parent_id, task_id)

      _ ->
        not_app_owned(parent_id, task_id)
    end
  end

  @doc """
  `notification.delivery.accept`: the provider took a delegated task result
  message into its turn. Recorded on the message (`delegatedCompletion.acceptedAt`),
  apart from the task's own delivery state, which says whether the agent read it.
  """
  def accept_delivery(%{"threadId" => thread_id, "messageId" => message_id}) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      case StreamState.get(state, "message")[message_id] do
        %{"delegatedCompletion" => %{"acceptedAt" => nil}} ->
          at = Entities.now()

          {[
             Orchestration.upsert(state, "message", message_id, fn message ->
               message
               |> put_in(["delegatedCompletion", "acceptedAt"], at)
               |> Map.put("updatedAt", at)
             end)
           ], :ok}

        _ ->
          {[], :ok}
      end
    end)
  end

  @doc """
  How long a `mode: "wait"` call waits for `timeout_ms`: 1 ms to an hour, 4 minutes by
  default. The default stays under the 5-minute tool timeout MCP clients commonly
  keep (upstream #35032), so a caller that names no budget always gets its task's
  handles back; one that names a budget gets it, up to what its client waits for
  (`delegate_wait_limit/2`). `hal_c2_thread_wait` keeps its own 10-minute default.
  """
  def wait_budget(timeout_ms), do: min(max(number(timeout_ms, 240_000), 1), 3_600_000)

  @doc """
  `wait_budget/1` cut to what the MCP client of a caller on provider `instance` waits for
  on one tool call (`HalC2.Mcp.max_wait_ms/1`): the wait returns the task's handles,
  `waitTimedOut` and what to do next before the client would give up (upstream #15622).
  """
  def delegate_wait_limit(timeout_ms, instance),
    do: min(wait_budget(timeout_ms), HalC2.Mcp.max_wait_ms(instance))

  @doc """
  `task_status`: a task of the caller thread `thread_id`, named as `task_id/2` takes it.
  With `acknowledge: true`, the agent's own read, reading an ended task's result
  acknowledges its delivery, as reading its child's answer does
  (`acknowledge_child_read/4`): the caller has it, and is not woken for it again
  (hal-c2#514).
  """
  def task_status(thread_id, ref, opts \\ []) do
    task_id = task_id(thread_id, ref)

    case status(thread_id, task_id) do
      nil ->
        not_found(thread_id)

      task ->
        delivery = get_in(subagent(thread_id, task_id), ["completionDelivery", "state"])

        if opts[:acknowledge] == true and task["status"] in @terminal and
             delivery in ["pending", "delivered"] do
          :ok =
            resolve_delivery(%{
              "type" => "delegated_task.completion-delivery.acknowledge",
              "parentThreadId" => thread_id,
              "taskId" => task_id,
              "observedByRunId" => active_run_id(thread_id)
            })
        end

        {:ok, task}
    end
  end

  defp active_run_id(thread_id) do
    thread_id
    |> stream()
    |> StreamState.list("run")
    |> Enum.filter(&(&1["status"] in @active))
    |> Enum.max_by(&(&1["ordinal"] || 0), fn -> %{} end)
    |> Map.get("id")
  end

  @doc """
  `task_cancel`: cancels a task that has not ended (named as `task_id/2` takes it), what
  its child has queued, a user's messages too, and interrupts the child; its result, if
  any, stays. A task whose child
  has nothing left to interrupt is cancelled too: nothing would ever end it otherwise.

  The child's interrupt stops what the child delegated in turn, as the user's Stop does,
  unless `stop_delegated: false`: a caller that stops the child's tasks itself
  (`Orchestration.stop_plugin_thread/3`) asks for one cascade, not two.

  The task is marked first (`stopRequestedAt`, as the user's Stop marks it): whatever ends
  it from then on ends it cancelled and wakes nobody (`settle/8`), so neither a check that
  finds the child quiet meanwhile nor a crash undoes the cancel.
  """
  def cancel(thread_id, ref, opts \\ []) do
    task_id = task_id(thread_id, ref)
    task = subagent(thread_id, task_id)
    result = cancel(thread_id, task_id, task, opts)
    # The mark is done with once the cancel has gone through, or found the task ended;
    # a crash before this leaves it for the boot.
    if is_map(task), do: unmark_stop(thread_id, task_id)
    result
  end

  defp cancel(thread_id, task_id, task, opts) do
    # The run a limit may have stopped, read before the mark finds the task open: a later
    # task of the child starts only once this one ended, so the run is not that one's.
    run_id = is_map(task) && limited_run(task)

    with %{} = task <- task || not_found(thread_id),
         :ok <- mark_stop(thread_id, task_id),
         # The task is open, so no later one has the child yet: what it runs now is this one's.
         known = run_ids(stream(task["childThreadId"])),
         # Before the task ends: a stop in between leaves an open task whose child nothing
         # resumes, which the next boot ends, not a child resuming for a task that is over.
         _ = run_id && Orchestration.give_up_resume(task["childThreadId"], run_id),
         # Settled before the child is interrupted, so the report of the interrupted run
         # finds the task ended and wakes nobody.
         {:settled, _, _} <-
           settle(thread_id, task, "cancelled", task["result"], "disposed", :once) do
      if unqueued?(task),
        do: {:ok, status(thread_id, task_id)},
        else: stop_child(thread_id, task_id, task, known, opts)
    else
      # A check, which found the child with nothing but what is held for the user, or
      # another cancel ended the marked task.
      :already ->
        unqueue_stopped(subagent(thread_id, task_id))
        {:ok, status(thread_id, task_id)}

      error ->
        error
    end
  end

  @doc """
  Cancels what the child of `task` had queued when a Stop or a cancel marked the task
  (`stopRequestedAt`), as `cancel/3` does: for one that something else ended as cancelled
  before the cancel came to it.
  """
  def unqueue_stopped(%{"stopRequestedAt" => at, "childThreadId" => child_id})
      when is_binary(at) do
    for run <- StreamState.list(stream(child_id), "run"),
        run["status"] == "queued",
        (run["createdAt"] || run["updatedAt"] || "") <= at,
        do: cancel_queued(child_id, run["id"])

    :ok
  end

  def unqueue_stopped(_task), do: :ok

  # The child's latest run, whose resume at a usage limit's reset is given up with `task`.
  # Nil for a follow-up still in the queue, which has no turn a limit stopped: the resume
  # is the user's.
  defp limited_run(%{"childThreadId" => child_id} = task) when is_binary(child_id) do
    child = stream(child_id)
    run = HalC2.Projection.Shell.latest_run(StreamState.list(child, "run"))
    if run != nil and not unstarted?(child, task), do: run["id"]
  end

  defp limited_run(_task), do: nil

  defp mark_stop(thread_id, task_id) do
    at = Entities.now()

    HalC2.Streams.transact(thread_id, :thread, fn state ->
      case StreamState.get(state, "subagent")[task_id] do
        %{"status" => status} when status in @terminal ->
          {[], {:error, "task_not_cancellable", "The task has already finished."}}

        %{"stopRequestedAt" => _} ->
          {[], :ok}

        _ ->
          {[{"subagent", task_id, %{"s" => %{"stopRequestedAt" => at}}}], :ok}
      end
    end)
  end

  @doc """
  Called when `thread_id` may have lost the resume it had at a usage limit's reset
  (cancelled, archived, deleted, settled, switched to another agent, refused): with none
  left, the task it works on ends. No run ends to report it.
  """
  def resume_dropped(thread_id) do
    with %{"lineage" => %{"relationshipToParent" => "subagent"}} <-
           HalC2.Streams.get(thread_id, "thread", thread_id),
         true <- LimitRecovery.stays_limited?(stream(thread_id)) do
      HalC2.Streams.Tasks.start(fn -> report(thread_id, nil, "failed") end)
    end

    :ok
  end

  # Takes a follow-up's run (`follow_up/5`) out of the child's queue: true when that ended
  # it, or the user had taken it out before. The turn before it and what else waits there
  # are the user's, and stay (upstream #21487). False for a run that has started, just now
  # included.
  defp unqueued?(%{"childThreadId" => child_id} = task) do
    with %{"status" => "queued", "id" => run_id} <- follow_up_run_of(stream(child_id), task),
         do: cancel_queued(child_id, run_id)

    run = follow_up_run_of(stream(child_id), task)
    run != nil and never_started?(run)
  end

  # The run a follow-up's message is in: its own, or the turn it was promoted into from the
  # queue. Nil for any other task, and until the message is in.
  defp follow_up_run_of(child, %{"followUpMessageId" => id}) when is_binary(id) do
    run_id = (StreamState.get(child, "message")[id] || %{})["runId"]

    StreamState.get(child, "run")[run_id] ||
      Enum.find(StreamState.list(child, "run"), &(&1["userMessageId"] == id))
  end

  defp follow_up_run_of(_child, _task), do: nil

  defp unstarted?(child, task) do
    run = follow_up_run_of(child, task)
    run != nil and (run["status"] == "queued" or never_started?(run))
  end

  defp never_started?(run), do: HalC2.Projection.Shell.cancelled_unstarted?(run)

  # Stops the child's runs that are the task's (`own_runs/3`), and what they delegated. A run
  # of the user's or of a later task that has the child by then goes on, with what it
  # delegated (hal-c2#4022).
  defp stop_child(thread_id, task_id, %{"childThreadId" => child_id} = task, known, opts) do
    stop_delegated? = Keyword.get(opts, :stop_delegated, true)
    own = own_runs(stream(child_id), task, known)

    # Before the interrupt, or the end of the interrupted run starts it for a task that
    # is over. So are the wakes for what the child delegated, an earlier turn's results
    # included: no one waits on what the child would do with them (the user's Stop
    # holds its queue instead, this interrupt does not).
    for %{"status" => "queued", "id" => run_id} <- own, do: cancel_queued(child_id, run_id)

    if stop_delegated? do
      own_ids = Enum.map(own, & &1["id"])
      drop_goal_hold(child_id, &(&1 in own_ids))
      dispose_wakes(child_id, own_ids)
    end

    hook(:cancelling, task_id)

    child = stream(child_id)
    own = own_runs(child, task, known)
    working = Enum.find(StreamState.list(child, "run"), &(&1["status"] in @active))

    if working == nil or working in own do
      interrupt_child(thread_id, task_id, child_id, own, opts)
    else
      if stop_delegated?, do: stop_delegated(child_id, Enum.map(own, & &1["id"]))
      {:ok, status(thread_id, task_id)}
    end
  end

  # The interrupt names the last of the task's runs that started, so a run that starts as it
  # goes out is not stopped for it. Between turns it still stops the background work that
  # run or an earlier one left (`Orchestration.earlier_run?/3`).
  defp interrupt_child(thread_id, task_id, child_id, own, opts) do
    # A cancel an agent asked for (`task_cancel`, `requested_by: "agent"`) names
    # the agent in the child's interrupt outcome; the user's stops name the user.
    interrupt = %{
      "type" => "run.interrupt",
      "threadId" => child_id,
      "runId" => (HalC2.Projection.Shell.latest_run(own) || %{})["id"],
      "holdQueue" => false,
      "stopDelegated" => Keyword.get(opts, :stop_delegated, true),
      "stopDelegatedBy" => Enum.map(own, & &1["id"])
    }

    interrupt =
      case Keyword.get(opts, :requested_by) do
        nil -> interrupt
        by -> Map.put(interrupt, "requestedBy", by)
      end

    # The task stays cancelled either way: what its child does next reaches no one. A
    # child the stop did not reach is still working, and the caller is told so
    # (hal-c2#510).
    case {Orchestration.dispatch(interrupt), running_run(child_id)} do
      {{:error, reason}, %{"id" => run_id}} ->
        if own == [] or Enum.any?(own, &(&1["id"] == run_id)),
          do: {:ok, Map.put(status(thread_id, task_id), "interruptFailed", refusal(reason))},
          else: {:ok, status(thread_id, task_id)}

      _ ->
        {:ok, status(thread_id, task_id)}
    end
  end

  # The child's runs that are `task`'s to stop: those the child had while the task was open
  # (`known`; for a child that had none, whichever came first), and what came since for the
  # task: its message, and the results of what those runs delegated.
  defp own_runs(child, task, known) do
    messages = StreamState.get(child, "message")
    follow_up = (follow_up_run_of(child, task) || %{})["id"]

    for %{"id" => id} = run <- StreamState.list(child, "run"),
        known == [] or id in known or id == follow_up or
          get_in(messages, [run["userMessageId"], "delegatedCompletion", "parentRunId"]) in known,
        do: run
  end

  defp run_ids(state), do: state |> StreamState.list("run") |> Enum.map(& &1["id"])

  defp cancel_queued(child_id, run_id) do
    Orchestration.dispatch(%{
      "type" => "queued-run.cancel",
      "threadId" => child_id,
      "runId" => run_id
    })
  end

  @doc "Called when a run of `thread_id` ends: settles a subagent's task once it is quiet (`settle_if_quiet/1`)."
  def finished(thread_id, _run_id, _status) do
    tell_caller(thread_id)
    flush_pending(thread_id)
  end

  # Tells the caller of `thread_id` how it now stands: done, or left with a held queue.
  defp tell_caller(thread_id) do
    settle_if_quiet(thread_id)
    held_queue(thread_id)
  end

  @doc """
  Tells the caller of `child_id` once that its child is left with only a held queue
  (a usage limit, a stop, a restart held it): nothing will start it and its task does
  not end, so the caller resumes or cancels it. A run of the child that ends asks
  (`finished/3`); Recovery asks for a child it held whose turn it does not continue. A
  queue that a usage limit's reset resumes needs neither, nor does a child that waits to
  continue again (`ContinuationRetry`) while it does, and a task being cancelled tells
  nobody. A caller that takes no message now is told by the next `flush_pending/1`, if the
  queue is still held then.
  """
  def held_queue(child_id) do
    child = stream(child_id)
    runs = StreamState.list(child, "run")
    held = for run <- runs, run["status"] == "queued", do: run
    lineage = get_in(StreamState.get(child, "thread"), [child_id, "lineage"]) || %{}
    parent_id = lineage["parentThreadId"]

    with [_ | _] <- held,
         true <- Enum.all?(held, &(&1["queueHeld"] == true)) and settled?(child),
         false <- ContinuationRetry.waiting?(child),
         "subagent" <- lineage["relationshipToParent"],
         true <- is_binary(parent_id),
         parent = stream(parent_id),
         %{} = thread <- StreamState.get(parent, "thread")[parent_id],
         nil <- thread["archivedAt"] || thread["deletedAt"],
         %{} = task <-
           Enum.find(
             StreamState.list(parent, "subagent"),
             &(&1["origin"] == "app_owned" and &1["childThreadId"] == child_id and
                 &1["status"] not in @terminal and &1["stopRequestedAt"] == nil)
           ),
         :ok <- LimitRecovery.arm(child),
         nil <- LimitRecovery.resumes_at(stream(child_id)) do
      command = held_command(parent_id, task, held, latest(runs -- held))
      tell_held(parent_id, task, command)
    end

    :ok
  end

  # Sends the caller a message about its task: into the turn it works on, at that
  # turn's next safe point, else a turn of its own; one its runtime would not take
  # into the turn waits behind it instead. Once per command id, also when two callers
  # tell it at once: a receipt is stored only after its dispatch, so they take turns.
  defp notify(command, send \\ &Orchestration.dispatch_once/1) do
    :global.trans(
      {{__MODULE__, command["commandId"]}, self()},
      fn ->
        with {:error, _} <- send.(command) do
          command
          |> Map.update!("commandId", &(&1 <> ":queued"))
          |> Map.put("dispatchMode", %{"type" => "queue_after_active"})
          |> send.()
        end
      end,
      [node()]
    )
  end

  # Sends the caller the notice of its child's held queue. One it refuses is marked on
  # the task (`heldNoticeOwed`) for `flush_pending/1` to send again, then tried once more:
  # the caller may have come to take messages before the mark was there to see. The mark
  # goes once it is sent; it keeps the run a sent notice failed with (`returned/3`).
  # Without a receipt, which would answer the next try with this refusal: the message id
  # keeps a notice the caller has from being sent again.
  defp tell_held(parent_id, task, command) do
    case {notify(command, &Orchestration.dispatch/1), task["heldNoticeOwed"]} do
      {{:error, reason}, nil} ->
        Logger.warning("held queue notice waits, #{parent_id} takes none: #{inspect(reason)}")
        update(parent_id, task["id"], %{"heldNoticeOwed" => %{}})
        tell_held(parent_id, Map.put(task, "heldNoticeOwed", %{}), command)

      {{:error, _}, _} ->
        :ok

      {_sent, nil} ->
        :ok

      # Not a mark made since: the run this started may have failed already.
      {_sent, owed} ->
        HalC2.Streams.transact(parent_id, :thread, fn state ->
          clear = &if(&1["heldNoticeOwed"] == owed, do: Map.delete(&1, "heldNoticeOwed"))
          sent = Orchestration.upsert(state, "subagent", task["id"], clear)
          {Enum.reject([sent], &is_nil/1), :ok}
        end)
    end
  end

  defp held_command(parent_id, task, held, last) do
    key = "#{task["id"]}:" <> (held |> Enum.map(& &1["id"]) |> Enum.sort() |> Enum.join(","))
    key = :crypto.hash(:sha256, key) |> Base.url_encode64(padding: false) |> binary_part(0, 22)

    # The caller has this very notice from a run its provider being off failed: it is
    # another message, as one it has is not sent again.
    key =
      case task["heldNoticeOwed"] do
        %{"messageId" => "message:delegate-held:" <> refused, "runId" => run_id} ->
          if String.starts_with?(refused, key), do: "#{key}:#{run_id}", else: key

        _ ->
          key
      end

    title =
      String.trim(task["title"] || "") |> then(&if(&1 == "", do: "Delegated task", else: &1))

    child = task["childThreadId"]
    count = length(held)
    waiting = if count == 1, do: "1 queued message waits", else: "#{count} queued messages wait"

    why =
      case last do
        %{"status" => status} = run ->
          # A run's failure is a map with a message, or an adapter's plain text.
          failure =
            case run["failure"] do
              %{"message" => message} when is_binary(message) -> message
              message when is_binary(message) and message != "" -> message
              _ -> nil
            end

          " Its last turn ended #{status}" <> if(failure, do: ": #{failure}", else: ".")

        _ ->
          ""
      end

    detail = "#{waiting} in the worker's held queue, and nothing starts them.#{why}"

    %{
      "type" => "message.dispatch",
      "commandId" => "command:delegate-held:" <> key,
      "threadId" => parent_id,
      "messageId" => "message:delegate-held:" <> key,
      "text" =>
        """
        <delegated_task_held taskId="#{attr(task["id"])}" title="#{attr(task["title"])}" childThreadId="#{attr(child)}" queued="#{count}">
        #{detail}
        </delegated_task_held>
        Resume the queue with hal_c2_queue_resume (threadId #{child}) once what held it is past, or cancel what is no longer wanted with hal_c2_queue_cancel (hal_c2_queue_list shows them). Until then the task does not end.
        """
        |> String.trim(),
      "attachments" => [],
      "createdBy" => "system",
      "creationSource" => "server",
      "dispatchMode" => %{"type" => "start_immediately"},
      "notification" => %{
        "source" => %{"kind" => "delegated_task", "taskIds" => [task["id"]]},
        "outcome" => "updated",
        "summary" => "#{title} has a held queue",
        "workerThreadId" => child,
        "workerTitle" => title,
        "detail" => detail
      }
    }
  end

  @doc """
  The children of the tasks `parent_id` delegated that have not ended: the ones
  `settle_if_quiet/1` may still settle.
  """
  def open_tasks(parent_id) do
    for %{"childThreadId" => child_id, "status" => status} <-
          StreamState.list(stream(parent_id), "subagent"),
        is_binary(child_id) and status not in @terminal,
        into: MapSet.new(),
        do: child_id
  end

  @doc """
  Whether the result of a task `thread_id` delegated is still to wake it: the task runs,
  or its result waits to be sent or in the queue. Not one the thread already has, one a
  Stop called off, or one in a held queue, which starts nothing.
  """
  def wake_due?(thread_id), do: thread_id |> stream() |> wake_due_in?(thread_id)

  defp wake_due_in?(state, thread_id) do
    thread = StreamState.get(state, "thread")[thread_id] || %{}
    messages = StreamState.get(state, "message")

    thread["archivedAt"] == nil and thread["deletedAt"] == nil and
      (Enum.any?(
         StreamState.list(state, "subagent"),
         &(&1["origin"] == "app_owned" and
             get_in(&1, ["completionDelivery", "state"]) == "pending")
       ) or
         Enum.any?(
           StreamState.list(state, "run"),
           &(&1["status"] == "queued" and &1["queueHeld"] != true and
               (messages[&1["userMessageId"]] || %{})["delegatedCompletion"] != nil)
         ))
  end

  @doc """
  Whether the goal of the thread whose stream is `state` waits for nothing any more: a run
  ended early for a delegated task (the provider thread's `goalHeldAfter`, `wake_due?/1`),
  and no result of one is coming, as the task was cancelled or its wake was called off. No
  turn would ever go on with the goal, so `flush_pending/1` starts one. The user's Stop is
  not waited out: it drops the hold (`drop_goal_hold/2`). Nor is a result the thread was
  given since: its turn went on with the goal, or failed as any turn may.
  """
  def goal_waits?(state) do
    with %{"activeProviderThreadId" => active} = thread when is_binary(active) <-
           HalC2.Projection.Timeline.thread(state),
         %{"goalHeldAfter" => after_run, "goal" => %{"status" => "active"}} = provider
         when is_binary(after_run) <- StreamState.fetch(state, "provider-thread", active),
         %{"status" => "completed"} = held <- StreamState.fetch(state, "run", after_run),
         runs = StreamState.list(state, "run"),
         %{"status" => status} when status != "interrupted" <-
           HalC2.Projection.Shell.latest_run(runs) do
      thread["archivedAt"] == nil and thread["deletedAt"] == nil and
        thread_instance(thread) == provider["providerInstanceId"] and
        not working?(runs) and not wake_due_in?(state, thread["id"]) and
        not Enum.any?(runs, &given_result?(state, &1, held))
    else
      _ -> false
    end
  end

  # Whether `run`, begun since `held` ended, was started by a delegated result.
  defp given_result?(state, run, held) do
    run["ordinal"] > held["ordinal"] and run["status"] != "cancelled" and
      (StreamState.fetch(state, "message", run["userMessageId"]) || %{})["delegatedCompletion"] !=
        nil
  end

  @doc """
  Settles the task `thread_id` works on, once the child is quiet: no run active or
  queued, and no background work still running (`BackgroundWork.derive/1`: all of
  it, not only what holds the sidebar's Working, since a child's answer may wait on
  a command it never marked; a monitor it did not mark is the exception, as one
  never finishes by itself). Until then the task works on, however many turns the
  child takes. It ends as the child's last run that was not rolled back did, with
  the child's last answer in such a run, and wakes the caller once. A child stopped by a
  usage limit works on while a resume at the reset is armed, which this arms where the
  settings ask for it (`LimitRecovery.arm/1`); with none the task ends with the limit.

  Called at the end of each child run, when a task of the child's settles (it may
  have been all the child waited on), when background work ends on a provider that
  does not wake itself for it, and periodically for children with no live provider
  process (`HalC2.Orchestration.IdleSessions`). Background work ending is not a
  reason to check on providers that wake themselves: the wake's run is the one to
  check after. Claude's runtime keeps the work owed until then: a command or subagent
  runs on until the wake that answers it has a run, a run Claude's next turn follows at
  once stays open for it, and the runtime reports here when no answer is coming
  (`HalC2.Claude.ThreadRuntime`).
  """
  def settle_if_quiet(thread_id) do
    hook(:settling, thread_id)
    child = stream(thread_id)

    with %{"lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => parent_id}} <-
           StreamState.get(child, "thread")[thread_id],
         %{} = task <-
           child_task(
             StreamState.list(stream(parent_id), "subagent"),
             &(&1["childThreadId"] == thread_id)
           ),
         true <- task["status"] in @terminal or settle_quiet(child, thread_id, parent_id, task) do
      hand_over_pull_requests(thread_id)

      # The task may have been the last thing its caller, itself a subagent, waited on.
      # Checked whenever the task has ended, not only by the call that ended it, so a
      # report retried after this check failed (`report/5`) checks again.
      settle_if_quiet(parent_id)
    end

    :ok
  end

  # Settles `task` if its child is quiet (`quiet?/2` by `mode`: `:quiet`, or `:stop`
  # for the user's Stop from `child_stopped/2`, settled by `settled_result/7`); true
  # once the task has ended.
  defp settle_quiet(child, child_id, parent_id, task, mode \\ :quiet) do
    # A child that has not started its first run yet has not begun the task. Quiet in
    # the earlier snapshot, then decided from a newer one read after its continuations.
    # A follow-up begins with the run its message starts: until then the child's quiet
    # is the end of the task before it, not of this one.
    with [_ | _] <- StreamState.list(child, "run"),
         true <- begun?(child, task),
         true <- quiet?(child, mode),
         :ok <- LimitRecovery.arm(child),
         {child, continuations} = continuations(child_id),
         [_ | _] = runs <- StreamState.list(child, "run"),
         true <- quiet?(child, mode),
         false <- continuing?(child, continuations),
         {status, run, ended_at} <- last_end(child, runs, task) do
      result = settled_result(child, child_id, parent_id, task, run, status, mode)
      hook(:handed_over, child_id)

      # A child found quiet twice (two runs' ends, a provider replaying its turn's end
      # after a reconnect, the periodic check racing a report) settles and wakes once:
      # only the call that finds the task unsettled delivers it. Whether it is delivered
      # is decided with the task's end, so a wait that times out meanwhile (`wait/3`)
      # either hears of the end or leaves the task to wake the caller. The result
      # message is recorded in the same transaction, so a crash cannot leave a task
      # delivered without it.
      with {:settled, "delivered", {{:ok, _} = sent, command}} <-
             settle(parent_id, task, status, result, nil, :once, ended_at, true),
           do: Orchestration.dispatched(parent_id, command, sent)

      if status == "completed", do: release_finished(child_id)
      true
    else
      _ -> false
    end
  end

  # A Claude child that finished its task needs its process no more: a follow-up starts
  # one that resumes the conversation, while a fan-out's idle ones held memory until the
  # idle timer (upstream #34934). One with work still running in it, a dev server or a
  # monitor its task does not wait on (`owed_work?/1`), is left to that timer
  # (`HalC2.Orchestration.IdleSessions`): the work ends with the process.
  defp release_finished(child_id) do
    if Process.whereis(HalC2.Claude.Registry) != nil and
         Registry.lookup(HalC2.Claude.Registry, child_id) != [] and
         not running_work?(stream(child_id)),
       do: Orchestration.release_session(child_id, "Task finished.")
  end

  # Whether anything the agent started still runs, monitors that run for good included,
  # also one of a run long settled, whose items memory no longer holds.
  defp running_work?(child) do
    Enum.any?(
      StreamState.all(child, "turn-item"),
      &(&1["status"] in ~w(pending running waiting))
    ) or
      Enum.any?(
        StreamState.list(child, "provider-thread"),
        &((&1["pendingBackgroundTasks"] || []) != [])
      )
  end

  # The settled task's result, with the pull requests the child hands its caller, which
  # are handed over before the result starts the caller's turn, so a link its agent
  # makes from the report finds the child's already there, with what the child heard of
  # it. A Stop's settle hands them over first and names only those its caller now holds:
  # a stale item can keep the child's later handovers waiting for good.
  defp settled_result(child, child_id, parent_id, task, run, status, :quiet) do
    result =
      child_id
      |> result_for(task, run, status)
      |> with_pull_requests(child, child_id, parent_id)

    hand_over_pull_requests(child_id)
    result
  end

  defp settled_result(_child, child_id, parent_id, task, run, status, :stop) do
    hand_over_pull_requests(child_id, :stop)

    child_id
    |> result_for(task, run, status)
    |> with_pull_requests(stream(child_id), child_id, parent_id, :moved)
  end

  @doc """
  `finished/3` from the end of a child's run (or of background work no provider wakes
  itself for), tried again when it fails (a thread it reads restarting under it, say):
  a report given up on leaves the task to the periodic check (`settle_if_quiet/1`) or the next boot (`reconcile/2`). Retries `attempts` times, waiting twice as long each time from `backoff` ms.
  """
  def report(thread_id, run_id, status, attempts \\ 6, backoff \\ 2_000),
    do: reported(thread_id, fn -> finished(thread_id, run_id, status) end, attempts, backoff)

  defp reported(thread_id, tell, attempts, backoff) do
    hook(:reporting, thread_id)
    tell.()
  catch
    _kind, reason when attempts > 0 ->
      Logger.warning("delegated task report for #{thread_id} retried: #{inspect(reason)}")
      Process.sleep(backoff)
      reported(thread_id, tell, attempts - 1, backoff * 2)
  end

  @doc """
  Called when the background work of `thread_id` ended between its turns with no run to
  follow, a provider session that ran it gone, say: what waited on that work hears now
  and not at the next periodic check, the caller that delegated to the thread (tried again
  as `report/5` is) and its page. The thread itself, which may just have been let go, is
  not woken with results it is still owed (`flush_pending/1`). Not while the MC stops,
  which leaves the work to the next boot, nor of a thread that is moving, whose work goes
  on where it goes.
  """
  def work_ended(thread_id) do
    if not Orchestration.Recovery.stopping?() and
         StreamState.get(stream(thread_id), "thread")[thread_id]["moving"] == nil do
      HalC2.Streams.Tasks.start(fn ->
        reported(thread_id, fn -> tell_caller(thread_id) end, 6, 2_000)
      end)

      HalC2.Streams.Tasks.start(fn -> HalC2.Space.PageAgent.report(thread_id) end)
    end

    :ok
  end

  @doc """
  Settles the tasks `parent_id` delegated whose child stopped working without its end
  reaching the caller (a report lost to a crash or a restart): how the child's latest
  run ended (`last_end/1`) is how the task ended, and when. Recovery calls it before
  interrupting any run, so a child still working when the MC stopped is not taken for
  one that ended, and again once the runs it continues have started. With `boot?`, a
  task whose child was never launched (the MC stopped between recording it and
  launching) failed; later a child may be about to launch, so Recovery leaves those
  out. The caller of a task that ended before the stop is not woken; its turn is long
  over. One whose child the restart cut short, with nothing continuing it, is (not
  `boot?`): it still waits for that child (hal-c2#3649). A clean stop interrupts the
  child before the MC goes, so with `boot?` a child cut short is left for the later call.
  A caller whose own program outlived the stop still works, so Recovery makes only the
  later call for it, which wakes it for every task, as the periodic check does.
  Returns how many it settled.
  """
  def reconcile(parent_id, boot? \\ true) do
    # Starting the caller's turn is an automatic action.
    wake? = not boot? and Application.get_env(:hal_c2, :auto_actions, true)

    # A stop between a worktree and its caller hearing of it.
    if boot? do
      for %{"workspace" => "worktree", "childThreadId" => child_id} = task <-
            StreamState.list(stream(parent_id), "subagent"),
          task["checkout"] == nil and task["status"] not in @terminal and is_binary(child_id),
          do: checkout_changed(child_id)
    end

    for %{"origin" => "app_owned", "childThreadId" => child_id, "status" => status} = task <-
          StreamState.list(stream(parent_id), "subagent"),
        status not in @terminal and is_binary(child_id),
        {ended, run, ended_at} <- [stopped(child_id, task, boot?)],
        settled =
          settle(
            parent_id,
            task,
            ended,
            # Named also when no run is left to speak for the child (every one rolled
            # back): its pull requests are handed over all the same.
            if(run == :unsent,
              do: "The follow-up never reached the subagent: the server stopped first.",
              else:
                child_id
                |> result_for(task, run, ended)
                |> with_pull_requests(stream(child_id), child_id, parent_id)
            ),
            "disposed",
            :once,
            ended_at,
            wake?
          ),
        settled != :already,
        reduce: 0 do
      count ->
        hand_over_pull_requests(child_id)

        with {:settled, "delivered", {{:ok, _} = sent, command}} <- settled,
             do: Orchestration.dispatched(parent_id, command, sent)

        count + 1
    end
  end

  @doc """
  Hands the pull requests a delegated task's child links to its caller, once the child
  is quiet and so done with its task: their reviews then wake the thread that still
  owns the work instead of reviving the child beside whoever works on them now. The
  caller takes each with what the child heard of it, so news the child was not told
  yet is told to the caller; one the caller already carries stays as the caller has
  it, as a tombstone too. The child keeps a tombstone, so its own pull requests are
  not linked back to it; one its agent links again shows there again, and the caller
  keeps its own.

  Idempotent, and called whenever the child may be done: as its task ends, before the
  result reaches the caller, and from `HalC2.PullRequests.Wakes` whenever there is news
  for the child, so a handover cut short (a restart, a refused dispatch) completes,
  settled or not. The user's Stop that ends the task (`child_stopped/2`) hands over with
  `mode` `:stop`: the child counts as done past a stale native item (`quiet?/2`).
  """
  def hand_over_pull_requests(child_id, mode \\ :quiet) do
    child = stream(child_id)
    thread = StreamState.get(child, "thread")[child_id] || %{}

    with %{"relationshipToParent" => "subagent", "parentThreadId" => parent_id}
         when is_binary(parent_id) <- thread["lineage"],
         [_ | _] = links <- Links.visible(Links.of(thread)),
         [_ | _] <- StreamState.list(child, "run"),
         true <- quiet?(child, mode),
         # A caller deleted since takes nothing; the child keeps its links.
         %{} = parent <- StreamState.get(stream(parent_id), "thread")[parent_id],
         nil <- parent["deletedAt"] do
      Enum.reduce_while(links, :ok, fn link, :ok ->
        if hand_over(link, child_id, parent_id, mode) == :active,
          do: {:halt, :ok},
          else: {:cont, :ok}
      end)
    end

    :ok
  end

  # The result names the pull requests the child hands back, with their head and
  # checks as last heard of them, so the caller knows what to watch
  # (upstream #19801). A handover may already have tombstoned the child's links
  # before this result is built (PR news reached a quiet child still owing a
  # restart continuation, or a settle that handed over then failed is retried),
  # so a link the child dismissed is named when the caller carries the same PR on
  # its own visible links, named from the caller's copy. A PR the caller itself
  # dismissed (its tombstone stays, so nothing is handed over), or does not carry,
  # is not one the child handed back. With `:moved`, a link the child still shows is
  # not named either: its handover has not happened.
  defp with_pull_requests(result, child, child_id, parent_id, which \\ :all) do
    thread = StreamState.get(child, "thread")[child_id] || %{}
    parent = StreamState.get(stream(parent_id), "thread")[parent_id] || %{}
    mine = Links.of(parent)
    carried = mine |> Links.visible() |> Map.new(&{Links.key(&1), &1})
    dismissed = MapSet.new(mine -- Links.visible(mine), &Links.key/1)

    links =
      thread
      |> Links.of()
      |> Enum.flat_map(fn link ->
        cond do
          Links.key(link) in dismissed -> []
          link["source"] != "stack-dismissed" -> if which == :all, do: [link], else: []
          copy = carried[Links.key(link)] -> [copy]
          true -> []
        end
      end)

    case links do
      [] ->
        result

      _ ->
        named =
          Enum.map_join(links, ", ", fn link ->
            snapshot = link["snapshot"] || %{}
            head = snapshot["headSha"] && " at #{snapshot["headSha"]}"
            checks = snapshot["checksState"] && " (checks #{snapshot["checksState"]})"
            "#{Links.name(link)}#{head}#{checks}"
          end)

        Enum.join(
          Enum.reject([result, "#{@handed_pull_requests}#{named}."], &is_nil/1),
          "\n\n"
        )
    end
  end

  defp hand_over(link, child_id, parent_id, mode) do
    key = Map.take(link, ~w(host repository number))

    if quiet?(stream(child_id), mode) do
      linked =
        Orchestration.dispatch(
          link
          |> HalC2.PullRequests.Wakes.handed_over()
          |> Map.take(
            ~w(host repository number url source heard snapshot stack notify notifyPassing pushedAt)
          )
          |> Map.merge(%{
            "type" => "thread.pull-request.link",
            "commandId" => "command:pr-handover:#{HalC2.Environment.uuid4()}",
            "threadId" => parent_id,
            "automatic" => true
          })
        )

      with {:ok, reply} <- linked do
        hook(:hand_over_unlink, child_id)

        case Orchestration.dispatch(
               Map.merge(key, %{
                 "type" => "thread.pull-request.unlink",
                 "commandId" => "command:pr-handover:#{HalC2.Environment.uuid4()}",
                 "threadId" => child_id,
                 "tombstone" => true,
                 "onlyWhenQuiet" => if(mode == :stop, do: "stop", else: true)
               })
             ) do
          {:ok, _} = done ->
            done

          {:error, :not_quiet} ->
            if reply["linked"] == true do
              rollback_parent_link(key, parent_id, reply["linkedAt"])
            end

            :active

          error ->
            Logger.warning(
              "handing #{Links.key(link)} from #{child_id} to #{parent_id} failed: #{inspect(error)}"
            )
        end
      else
        error ->
          Logger.warning(
            "handing #{Links.key(link)} from #{child_id} to #{parent_id} failed: #{inspect(error)}"
          )
      end
    else
      :active
    end
  end

  # Undoes a parent link written by this handover when the child became active before
  # its guarded unlink ran (hal-c2/hal-c2#2194). Drops the link without tombstoning it
  # so a later handover succeeds, and only if the parent still holds the link we wrote.
  defp rollback_parent_link(key, parent_id, linked_at) do
    case Orchestration.dispatch(
           Map.merge(key, %{
             "type" => "thread.pull-request.unlink",
             "commandId" => "command:pr-handover-rollback:#{HalC2.Environment.uuid4()}",
             "threadId" => parent_id,
             "tombstone" => false,
             "expectedLinkedAt" => linked_at
           })
         ) do
      {:ok, _} ->
        :ok

      error ->
        Logger.warning("rolling back #{Links.key(key)} on #{parent_id} failed: #{inspect(error)}")
    end
  end

  # How a child ended and when, with its state; nil while it works or has not run yet.
  # A follow-up whose message never reached the child (the MC stopped between recording
  # it and sending it) failed at boot; later its message may be about to land.
  defp stopped(child_id, task, boot?) do
    LimitRecovery.arm(stream(child_id))
    {child, continuations} = continuations(child_id)
    runs = StreamState.list(child, "run")

    cond do
      boot? and StreamState.get(child, "thread")[child_id] == nil -> {"failed", nil, nil}
      boot? and not begun?(child, task) -> {"failed", :unsent, nil}
      runs == [] or not begun?(child, task) -> nil
      not quiet?(child) or continuing?(child, continuations) -> nil
      boot? and cut_short?(child, runs) -> nil
      true -> last_end(child, runs, task)
    end
  end

  # At boot, whether a stop cut the child short, which so did not end: it interrupted the
  # child's last turn, or ended background work that turn, over by then, had left.
  # `Recovery.continue/0` may resume it, and its caller is told once nothing does.
  defp cut_short?(child, runs) do
    case last_run(runs) do
      nil -> false
      %{"status" => "interrupted", "cutOffBy" => by} when is_binary(by) -> true
      run -> cut_off?(child, run)
    end
  end

  # Whether the child began `task`: a follow-up (`follow_up/5`) once its message's run is
  # in; any other task from the child's first run, which its launch starts.
  defp begun?(child, %{"followUpMessageId" => id} = task) when is_binary(id),
    do: follow_up_run_of(child, task) != nil

  defp begun?(_child, _task), do: true

  # The task of `tasks` matching `match?` a child works on: the one that has not ended,
  # else the latest. A child a follow-up was sent to (`follow_up/5`) has several.
  defp child_task(tasks, match?) do
    case Enum.filter(tasks, match?) do
      [] ->
        nil

      found ->
        Enum.find(found, &(&1["status"] not in @terminal)) ||
          Enum.max_by(found, &(&1["startedAt"] || ""))
    end
  end

  # A continuation a restart asked of the child (`Recovery.continue/0`) whose message is
  # not in yet: the run the restart interrupted is not how the task ends. Once the message
  # is in, its run is work `quiet?/1` sees, as is the wait of one that is tried again. One
  # that failed for good leaves the task to the periodic check (`IdleSessions`).
  defp continuing?(child, continuations) do
    messages = StreamState.get(child, "message")

    Enum.any?(
      continuations,
      &(&1["status"] in ~w(pending running) and
          messages[get_in(&1, ["args", "command", "messageId"])] == nil)
    )
  end

  # The child's restart continuations (`provider-runtime.continue` effects), then its
  # stream, read in that order: a continuation sent sends its message before its effect's
  # row goes, so one gone from the first read has its message, and its run, in the second.
  defp continuations(child_id) do
    hook(:continuations, child_id)

    continuations =
      for effect <- HalC2.Orchestration.Effects.effects(child_id),
          effect["type"] == "provider-runtime.continue",
          do: effect

    hook(:continued, child_id)
    {stream(child_id), continuations}
  end

  # How `task` ended: as its child's work did, but a follow-up whose run was cancelled in
  # the queue was cancelled, whatever the child did besides, and one promoted into a
  # running turn ended with that turn, not with the queued run it left.
  defp last_end(child, runs, task) do
    case follow_up_run_of(child, task) do
      nil ->
        last_end(child, runs)

      run ->
        if never_started?(run),
          do: {"cancelled", run, end_of(run)},
          else: last_end(child, runs)
    end
  end

  # How a child's work ended: as its last run did (`last_run/1`), or, when the user rolled
  # back every one, cancelled when the last was. Nil for a status no task takes. A run
  # that ended to wait on background work a restart or its session's end cut off did not
  # finish the task, whatever its interim answer says: it was interrupted.
  defp last_end(child, runs) do
    case last_run(runs) do
      %{"status" => "completed"} = run ->
        status = if cut_off?(child, run), do: "interrupted", else: "completed"
        {status, run, end_of(run)}

      %{"status" => ended} = run when ended in @terminal ->
        {ended, run, end_of(run)}

      nil ->
        {"cancelled", nil, end_of(latest(runs))}

      _ ->
        nil
    end
  end

  # The latest run that was not rolled back, by the same pick as everywhere else
  # (`Shell.latest_run/1`: one cancelled before it started did none of the work).
  defp last_run(runs),
    do:
      runs
      |> Enum.reject(&(&1["status"] == "rolled_back"))
      |> HalC2.Projection.Shell.latest_run()

  @doc """
  Whether a child's stream `child` is quiet: no run active or queued (a wake held for
  the user aside), no background work owed, no resume due at a usage limit's reset
  (`LimitRecovery.resumes_at/1`) and no continuation about to be tried again
  (`ContinuationRetry.waiting?/1`), which is when its task ends. Persistent monitors never
  finish, so they are not owed (`BackgroundWork`).
  """
  def quiet?(child), do: quiet?(child, :quiet)

  @doc """
  `quiet?/1` with `:quiet`. With `:stop`, for the user's Stop that ends the task
  (`child_stopped/2`): a provider's own subagent its turn left running, as its turn
  items have it, is not work owed, since no run of the child is left to report its
  end (upstream #32307). Everything else still is: a background command, what its
  provider's roster still lists, a result still to reach the child.
  """
  def quiet?(child, :quiet),
    do: not working?(owed_runs(child)) and owed(child) == [] and not goes_on?(child)

  def quiet?(child, :stop),
    do:
      not working?(owed_runs(child)) and Enum.reject(owed(child), &stale_item?/1) == [] and
        not goes_on?(child)

  # Whether the child, idle now, goes on by itself later.
  defp goes_on?(child),
    do: LimitRecovery.resumes_at(child) != nil or ContinuationRetry.waiting?(child)

  # A provider's subagent turn item still running (`BackgroundWork` names it `subagent`;
  # a provider roster's task keeps the provider's own type).
  defp stale_item?(work), do: match?(%{"taskType" => "subagent"}, work)

  @doc """
  As `quiet?/1`, except that a queued run held for the user to resume the queue
  (`queueHeld`) is not work under way: nothing starts it until the user does.
  """
  def settled?(child) do
    runs = child |> StreamState.list("run") |> Enum.reject(&(&1["queueHeld"] == true))
    not working?(runs) and owed(child) == []
  end

  # Whether `child` is left with nothing but a queue held for the user: a stop, a
  # restart or a usage limit held what was queued and nothing starts it again until
  # the user resumes or cancels it. The same state `held_queue/1` tells the caller
  # about, so `task_status` agrees with the notice instead of saying the task works
  # on (upstream #36529). A usage limit's own reset resumes the queue by itself and
  # is read before this, as `waiting_for_usage_limit`.
  defp held_only?(child) do
    # `settled?/1` discounts the held runs, so a queue it calls settled is a held one.
    Enum.any?(StreamState.list(child, "run"), &(&1["status"] == "queued")) and
      settled?(child) and not ContinuationRetry.waiting?(child)
  end

  # The child's owed background work, as its sidebar row shows it, read from its stream.
  # A task of its own whose result is still to reach it (a `pending` delivery) is
  # owed too: the child is not done until the wake about it has run.
  defp owed(child) do
    runs = StreamState.list(child, "run")

    pending =
      for task <- StreamState.list(child, "subagent"),
          task["origin"] == "app_owned" and task["status"] in @terminal and
            get_in(task, ["completionDelivery", "state"]) == "pending",
          do: task["id"]

    background =
      HalC2.Projection.BackgroundWork.derive(
        latest_run: HalC2.Projection.Shell.latest_run(runs),
        provider_threads: StreamState.list(child, "provider-thread"),
        turn_items: StreamState.list(child, "turn-item"),
        active_provider_thread_id:
          (HalC2.Projection.Timeline.thread(child) || %{})["activeProviderThreadId"],
        runs: runs
      )

    goal = if goal_waits?(child), do: ["goal"], else: []
    goal ++ pending ++ Enum.filter(background, &owed_work?/1)
  end

  @doc """
  Whether a child's background task (`HalC2.Projection.BackgroundWork`) is work its
  delegated task waits on. A monitor runs until it is stopped, so one the child did
  not mark as work it waits on (`hal_c2_background_wait`) is not: it would keep the
  task from ever finishing (upstream #27468). A command is owed unmarked, since the
  child's answer may wait on its exit (`settle_if_quiet/1`).
  """
  def owed_work?(task) do
    task["awaited"] == true or
      task["taskType"] != "monitor"
  end

  # A run of `child_id` the provider has started and not ended.
  defp running_run(child_id),
    do:
      child_id
      |> stream()
      |> StreamState.list("run")
      |> Enum.find(&(&1["status"] in ~w(starting running waiting)))

  defp working?(runs), do: Enum.any?(runs, &(&1["status"] in @active or &1["status"] == "queued"))

  # The child's runs, less the wakes held for the user: a wake the MC queued for the
  # child (a notification such as a pull request's news, a delegated result, its
  # provider's own wake) that a stop, a failure or a restart held waits for the user
  # to resume or discard it, so it is not work the task owes (upstream #17028). It
  # stays queued; the task ends from the run before it. A held message someone wrote
  # still is: the caller hears of it (`held_queue/1`). So is a restart's continuation,
  # which goes on with the task itself.
  defp owed_runs(child) do
    messages = StreamState.get(child, "message")
    child |> StreamState.list("run") |> Enum.reject(&held_wake?(messages, &1))
  end

  defp held_wake?(messages, %{"status" => "queued", "queueHeld" => true} = run) do
    case messages[run["userMessageId"]] do
      %{"id" => "message:restart-continuation:" <> _} ->
        false

      %{} = message ->
        message["notification"] != nil or message["delegatedCompletion"] != nil or
          message["providerWake"] == true

      _ ->
        false
    end
  end

  defp held_wake?(_messages, _run), do: false

  # Whether a restart or its session's end cut off background work the child still owed as
  # its last `run` finished, asked of the items as it found them: a monitor it ended was
  # not waited on (`owed_work?/1`). An earlier run's work counts when it was still running
  # then; ended before, the last run went on without it.
  defp cut_off?(child, run) do
    items =
      for item <- StreamState.list(child, "turn-item"),
          HalC2.Orchestration.Recovery.cut_off?(item),
          item["runId"] == run["id"] or item["completedAt"] >= end_of(run),
          do: Map.put(item, "status", "running")

    [
      latest_run: run,
      runs: StreamState.list(child, "run"),
      has_active_run: false,
      provider_threads: [],
      turn_items: items
    ]
    |> HalC2.Projection.BackgroundWork.derive()
    |> Enum.any?(&owed_work?/1)
  end

  # Runs stored without an ordinal read 0, as in `Shell.latest_run/1`; a bare
  # `max_by` would let `nil` win outright (it sorts above integers).
  defp latest(runs), do: Enum.max_by(runs, &(&1["ordinal"] || 0), fn -> nil end)
  defp end_of(run), do: run["completedAt"] || run["updatedAt"]

  # --- tasks -------------------------------------------------------------------------

  # Records the task in the parent, then launches the child thread; returns its id, or
  # why the child did not start, the task failed. The record comes first: a child turn
  # that ends at once reports to it. A launch the MC stopped in the middle of is
  # settled at the next boot (`reconcile/2`).
  defp start(thread, run, spec) do
    hook(:starting, thread["id"])
    child_id = child_thread_id()
    task_id = spec["taskId"] || "node:subagent:" <> HalC2.Environment.uuid4()
    selection = spec["modelSelection"]

    title =
      spec["title"] || spec["task"] |> String.split("\n") |> hd() |> String.slice(0, 80)

    workspace = spec["workspace"] || {"inherited", workspace(thread)}

    claimed =
      record(
        thread,
        run,
        task_id,
        child_id,
        selection,
        title,
        spec["task"],
        spec["completionWake"],
        elem(workspace, 0),
        checkout(elem(workspace, 1), elem(workspace, 0))
      )

    case claimed do
      :exists -> {:existing, task_id}
      {:error, _} = refused -> refused
      :ok -> launch(thread, spec, task_id, child_id, title, workspace)
    end
  end

  # A subagent thread's id: a prefix naming what the thread is and a short random
  # tail, the same length however deep delegation nests. Upstream #34877 built it
  # from the parent thread's id and the task id, which grew past 100 characters down
  # a chain of delegations and broke the agent's citations of it. Threads started
  # before keep the ids they have: a task is found by the `childThreadId` recorded
  # with it, whatever shape that id is (`follow_up_task/5`, `reconcile/2`).
  defp child_thread_id,
    do: "thread:subagent:" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  defp launch(thread, spec, task_id, child_id, title, workspace) do
    selection = spec["modelSelection"]

    # Answered once the child's run is recorded, before its provider starts the turn,
    # so the caller sees a stuck start as `starting` (upstream #24475).
    launched =
      Orchestration.launch_thread(
        %{
          "commandId" => "command:delegate:#{task_id}",
          "threadId" => child_id,
          "projectId" => thread["projectId"],
          "title" => title,
          "modelSelection" => selection,
          "runtimeMode" => spec["runtimeMode"],
          "interactionMode" => spec["interactionMode"],
          "createdBy" => spec["createdBy"],
          "creationSource" => spec["creationSource"],
          "workspaceStrategy" => elem(workspace, 1),
          "lineage" => %{
            "parentThreadId" => thread["id"],
            "relationshipToParent" => "subagent",
            "rootThreadId" => get_in(thread, ["lineage", "rootThreadId"]) || thread["id"]
          },
          "initialMessage" => %{
            "messageId" => "message:delegate:" <> HalC2.Environment.uuid4(),
            "senderThreadId" => thread["id"],
            "text" => preamble(thread) <> (spec["prompt"] || spec["task"]),
            "attachments" => []
          }
        },
        start: :background,
        base_checked: true
      )

    case launched do
      {:ok, _} ->
        {:ok, task_id}

      {:error, reason} ->
        message = refusal(reason)
        settle(thread["id"], %{"id" => task_id}, "failed", message, "disposed")
        {:error, message}
    end
  end

  # What a delegated child is told before its task: who it works for, that its last
  # message is the report, so it finishes its own background work and workers first,
  # and that its pull requests go to its caller once it is done.
  @doc false
  def preamble(thread) do
    title = thread["title"] |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim()
    parent = if title == "", do: thread["id"], else: inspect(title)

    """
    You are a HAL-C2 worker delegated by the thread #{parent}. Your final message is your report to it: lead with the outcome, then evidence (files, commands, test results), then anything left undone. Finish your own work, including waiting on your background work and your own workers, before you end your last turn. The pull requests you link pass to that thread when your task ends, and their reviews wake it, not you.

    Task:
    """
  end

  @doc """
  Has the caller's open tasks of the thread `child_id` say where it works now
  (`checkout`), after its worktree was made, or it or its branch changed. Does nothing
  for a thread that is no delegated task's. An ended task keeps what it ended with: its
  worktree may be cleaned up since.
  """
  def checkout_changed(child_id) do
    child = StreamState.get(stream(child_id), "thread")[child_id]

    with %{"lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => parent_id}}
         when is_binary(parent_id) <- child,
         [_ | _] <- open_tasks_of(stream(parent_id), child_id) do
      HalC2.Streams.transact(parent_id, :thread, fn state ->
        changes =
          for task <- open_tasks_of(state, child_id) do
            Orchestration.upsert(state, "subagent", task["id"], fn task ->
              task |> Map.delete("checkout") |> Map.merge(checkout(child, task["workspace"]))
            end)
          end

        {Enum.reject(changes, &is_nil/1), :ok}
      end)

      # Another change of the child, between the read and the write above, may have been
      # told already and undone by it.
      now = StreamState.get(stream(child_id), "thread")[child_id]
      place = &Map.take(&1 || %{}, ~w(worktreePath branch))
      if place.(now) != place.(child), do: checkout_changed(child_id)
    end

    :ok
  end

  defp open_tasks_of(state, child_id) do
    for %{"origin" => "app_owned", "childThreadId" => ^child_id} = task <-
          StreamState.list(state, "subagent"),
        task["status"] not in @terminal,
        do: task
  end

  # Where a task's child works, from its thread or its launch strategy: a nil
  # `worktreePath` is the project's own checkout. Nothing for a worktree of its own that
  # is not there (yet).
  defp checkout(%{"worktreePath" => path} = place, _kind) when is_binary(path),
    do: %{"checkout" => %{"worktreePath" => path, "branch" => place["branch"]}}

  defp checkout(_place, kind) when kind in ["worktree", "existing_worktree"], do: %{}

  defp checkout(place, _kind),
    do: %{"checkout" => %{"worktreePath" => nil, "branch" => place["branch"]}}

  defp update(parent_id, task_id, fields) do
    HalC2.Streams.transact(parent_id, :thread, fn state ->
      {[
         Orchestration.upsert(state, "subagent", task_id, fn task ->
           Map.merge(task, Map.put(fields, "updatedAt", Entities.now()))
         end)
       ], :ok}
    end)
  end

  # Takes the task out of a wake that still waits behind the caller's run: the
  # wake goes on naming the tasks that are left, or is cancelled when none are.
  defp cancel_delivery(parent_id, task_id) do
    state = stream(parent_id)
    messages = StreamState.get(state, "message")

    queued =
      Enum.find_value(StreamState.list(state, "run"), fn run ->
        message = messages[run["userMessageId"]]

        if (run["status"] == "queued" and message) &&
             task_id in (get_in(message, ["delegatedCompletion", "taskIds"]) || []),
           do: {run, message}
      end)

    case queued do
      nil ->
        :ok

      {run, message} ->
        remaining =
          (get_in(message, ["delegatedCompletion", "taskIds"]) || []) -- [task_id]

        if remaining == [] do
          {:ok, _} =
            Orchestration.dispatch(%{
              "type" => "queued-run.cancel",
              "threadId" => parent_id,
              "runId" => run["id"]
            })

          :ok
        else
          HalC2.Streams.transact(parent_id, :thread, fn fresh ->
            tasks = cohort_tasks(fresh, remaining, nil)

            {[
               Orchestration.upsert(fresh, "message", message["id"], fn current ->
                 current
                 |> Map.put("text", wake_text(tasks))
                 |> Map.put("notification", notification(tasks))
                 |> put_in(["delegatedCompletion", "taskIds"], remaining)
                 |> Map.put("updatedAt", Entities.now())
               end)
             ]
             |> Enum.filter(&is_tuple/1), :ok}
          end)
        end
    end
  end

  @doc """
  Gives up what tasks delegated by the run `run_id` of `thread_id` (its active run when
  none is named) still owe it, as the user's Stop of that turn does: a wake still queued
  is cancelled, and its tasks, whenever they finish, no longer wake the caller. Their
  results stay readable from their status. A run that is itself a wake gives up the
  results of the turn it was waking for as well.
  """
  def stop_wakes(thread_id, run_id \\ nil) do
    state = stream(thread_id)
    messages = StreamState.get(state, "message")

    cohorts =
      for run <- StreamState.list(state, "run"),
          if(run_id, do: run["id"] == run_id, else: run["status"] in @active),
          id <- [
            run["id"],
            get_in(messages, [run["userMessageId"], "delegatedCompletion", "parentRunId"])
          ],
          id != nil,
          uniq: true,
          do: id

    drop_goal_hold(thread_id)
    dispose_wakes(thread_id, cohorts)
  end

  @doc """
  Stops the wakes of everything delegated from `thread_id`, whichever run started it,
  and returns its tasks for the caller to `cancel/2` and stop. That includes those that
  ended, as a task cancelled on its own leaves its own tasks working. A task's result,
  if any, stays readable from its status.
  """
  def stop_tasks(thread_id) do
    state = stream(thread_id)
    drop_goal_hold(thread_id)
    dispose_wakes(thread_id, state |> StreamState.list("run") |> Enum.map(& &1["id"]))

    for task <- StreamState.list(state, "subagent"),
        task["origin"] == "app_owned",
        is_binary(task["childThreadId"]),
        do: task
  end

  @doc """
  Stops what `thread_id` delegated, from whichever turn, as the user's Stop on the thread
  does: each task that has not ended is cancelled (`cancel/3`), which stops its child and,
  in turn, what the child delegated. Each is cancelled in a process of its own, so a
  child slow to stop holds up neither the Stop nor the others. Each is marked
  (`stopRequestedAt`) first, so a restart before its cancel cancels it rather than
  continuing its child (`HalC2.Orchestration.Recovery`, upstream #27222). With `run_ids`,
  only what those runs delegated.
  """
  def stop_delegated(thread_id, run_ids \\ nil) do
    at = Entities.now()

    tasks =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        tasks =
          for task <- StreamState.list(state, "subagent"),
              task["origin"] == "app_owned" and is_binary(task["childThreadId"]) and
                task["status"] not in @terminal and
                (run_ids == nil or task["runId"] in run_ids),
              do: task

        {for(
           task <- tasks,
           do: {"subagent", task["id"], %{"s" => %{"stopRequestedAt" => at}}}
         ), tasks}
      end)

    for task <- tasks do
      Task.start(fn ->
        hook(:stopping, task["id"])
        cancel(thread_id, task["id"])
      end)
    end

    :ok
  end

  @doc """
  Clears the mark of a Stop or a cancel (`stopRequestedAt`) from `thread_id`'s task
  `task_id` once it is finished, by `cancel/3` or by the boot
  (`HalC2.Orchestration.Recovery`), so no later boot finishes it again.
  """
  def unmark_stop(thread_id, task_id) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      unmark = fn
        %{"stopRequestedAt" => _} = task -> Map.delete(task, "stopRequestedAt")
        _ -> nil
      end

      {Enum.reject([Orchestration.upsert(state, "subagent", task_id, unmark)], &is_nil/1), :ok}
    end)
  end

  @doc """
  Called when the user stops `thread_id`: when it is the child of a task that has not
  ended and has not started a run for it, nothing would end that task, so it is
  cancelled (`cancel/3`), and its caller is not woken for it. A child that ran ends its
  task from how that run ended, as it always does. A task that already ended has its
  state sent again, and answers `:ended`: the Stop had nothing to stop, and is done.

  `stop: run_id` is the user's Stop of the child's run `run_id`, with what it delegated
  (`stopDelegated`), that reached its provider (nothing refused to stop): when that run
  is one of the open task's and no run of the child is left working, the Stop ends the
  task that way now, though a provider's own subagent still reads as running
  (`quiet?/2`, upstream #32307), and answers `:ended`. Background work the child still
  owes keeps it open, for its end, `task_cancel` or another Stop.
  """
  def child_stopped(thread_id, opts \\ []) do
    child = stream(thread_id)
    stop = Keyword.get(opts, :stop)

    runs = StreamState.list(child, "run")

    with %{"lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => parent_id}} <-
           StreamState.get(child, "thread")[thread_id],
         %{} = task <-
           child_task(
             StreamState.list(stream(parent_id), "subagent"),
             &(&1["childThreadId"] == thread_id and &1["origin"] == "app_owned")
           ) do
      cond do
        task["status"] in @terminal and not Enum.any?(runs, &(&1["status"] in @active)) ->
          resend(parent_id, task["id"])
          :ended

        task["status"] not in @terminal and Enum.all?(runs, &(&1["status"] == "queued")) ->
          cancel(parent_id, task["id"])
          :ok

        is_binary(stop) and task["status"] not in @terminal and task_run?(runs, task, stop) and
            settle_quiet(child, thread_id, parent_id, task, :stop) ->
          # It may have been the last thing its caller, itself a subagent, waited on.
          settle_if_quiet(parent_id)
          :ended

        true ->
          :ok
      end
    else
      _ -> :ok
    end
  end

  # Whether the child's run `run_id` works on `task`: a follow-up's from the run its
  # message started; any other task's from the child's first. A Stop of a run of an
  # earlier task is not one of a follow-up's.
  defp task_run?(runs, task, run_id) do
    ordinal = fn run -> run["ordinal"] || 0 end

    case Enum.find(runs, &(&1["id"] == run_id)) do
      nil ->
        false

      run ->
        case task["followUpMessageId"] do
          id when is_binary(id) ->
            Enum.any?(runs, &(&1["userMessageId"] == id and ordinal.(&1) <= ordinal.(run)))

          _ ->
            true
        end
    end
  end

  # A Stop on a task that already ended has nothing to change, so it writes the task's
  # state again: a client still showing it as running catches up (hal-c2#2432).
  defp resend(parent_id, task_id) do
    HalC2.Streams.transact(parent_id, :thread, fn state ->
      entities = [
        {"subagent", task_id},
        {"node", task_id},
        {"turn-item", "turn-item:subagent:" <> task_id}
      ]

      {for(
         {kind, id} <- entities,
         entity = StreamState.fetch(state, kind, id),
         do: {kind, id, %{"s" => entity}}
       ), :ok}
    end)
  end

  # A stopped thread's goal is not gone on with by the MC (`goal_waits?/1`): called before
  # its wakes are, or that would start it.
  defp drop_goal_hold(thread_id, held_after? \\ fn _run_id -> true end) do
    HalC2.Streams.transact(thread_id, :thread, fn fresh ->
      {for(
         %{"goalHeldAfter" => run_id, "id" => id} <- StreamState.list(fresh, "provider-thread"),
         held_after?.(run_id),
         do: goal_hold_over(fresh, id)
       ), :ok}
    end)
  end

  defp goal_hold_over(state, provider_thread_id),
    do:
      Orchestration.upsert(
        state,
        "provider-thread",
        provider_thread_id,
        &Map.delete(&1, "goalHeldAfter")
      )

  defp dispose_wakes(_thread_id, []), do: :ok

  defp dispose_wakes(thread_id, cohorts) do
    HalC2.Streams.transact(thread_id, :thread, fn fresh ->
      {for task <- StreamState.list(fresh, "subagent"),
           task["origin"] == "app_owned" and task["runId"] in cohorts and
             get_in(task, ["completionDelivery", "state"]) in ["pending", "delivered"] do
         Orchestration.upsert(fresh, "subagent", task["id"], fn entity ->
           Map.merge(entity, %{
             "completionDelivery" => %{"state" => "disposed", "observedByRunId" => nil},
             "updatedAt" => Entities.now()
           })
         end)
       end
       |> Enum.filter(&is_tuple/1), :ok}
    end)

    state = stream(thread_id)
    messages = StreamState.get(state, "message")

    for run <- StreamState.list(state, "run"),
        run["status"] == "queued",
        get_in(messages, [run["userMessageId"], "delegatedCompletion", "parentRunId"]) in cohorts do
      _ =
        Orchestration.dispatch(%{
          "type" => "queued-run.cancel",
          "threadId" => thread_id,
          "runId" => run["id"]
        })
    end

    :ok
  end

  @doc """
  Acknowledges the delivery of every finished task of `parent_id` whose child
  is `child_id` and whose result holds one of `answers`, the child's messages the
  caller just read in full: the caller has the result, so it is not woken for it
  again. Returns whether one was acknowledged.
  """
  def acknowledge_child_read(parent_id, child_id, observed_by_run_id, answers) do
    tasks =
      parent_id
      |> stream()
      |> StreamState.list("subagent")
      |> Enum.filter(
        &(&1["origin"] == "app_owned" and &1["childThreadId"] == child_id and
            &1["status"] in @terminal and
            get_in(&1, ["completionDelivery", "state"]) in ["pending", "delivered"] and
            holds?(&1["result"], answers))
      )

    for task <- tasks do
      resolve_delivery(%{
        "type" => "delegated_task.completion-delivery.acknowledge",
        "parentThreadId" => parent_id,
        "taskId" => task["id"],
        "observedByRunId" => observed_by_run_id
      })
    end

    tasks != []
  end

  defp result_message_id(task_id), do: "message:delegate-result:" <> task_id

  defp not_app_owned(parent_id, task_id),
    do: {:error, "Delegated task #{task_id} is not an app-owned task of thread #{parent_id}."}

  defp record(thread, run, task_id, child_id, selection, title, prompt, wake, workspace, extra) do
    at = Entities.now()
    instance = selection["instanceId"]
    driver = Orchestration.driver_for(instance)
    item_id = "turn-item:subagent:#{task_id}"

    task = %{
      "id" => task_id,
      "threadId" => thread["id"],
      "runId" => run["id"],
      "parentNodeId" => run["rootNodeId"],
      "origin" => "app_owned",
      "createdBy" => "agent",
      "driver" => driver,
      "providerInstanceId" => instance,
      "providerThreadId" => nil,
      "childThreadId" => child_id,
      "nativeTaskRef" => nil,
      "prompt" => prompt,
      "title" => title,
      "model" => selection["model"],
      "completionWake" => wake,
      "workspace" => workspace,
      "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
      "status" => "running",
      "result" => nil,
      "startedAt" => at,
      "completedAt" => nil,
      "updatedAt" => at
    }

    task = Map.merge(task, extra)

    node = %{
      "id" => task_id,
      "threadId" => thread["id"],
      "runId" => run["id"],
      "parentNodeId" => run["rootNodeId"],
      "rootNodeId" => run["rootNodeId"],
      "kind" => "subagent",
      "status" => "running",
      "providerThreadId" => nil,
      "providerTurnId" => nil,
      "nativeItemRef" => nil,
      "runtimeRequestId" => nil,
      "checkpointScopeId" => nil,
      "countsForRun" => false,
      "startedAt" => at,
      "completedAt" => nil
    }

    HalC2.Streams.transact(thread["id"], :thread, fn state ->
      # The claim is the transaction: a repeated request (a deterministic task id
      # from a clientRequestId) that races the first finds the task recorded here
      # and starts no second child. So is the refusal of a caller that is moving to
      # another machine, or has: the task's result would not reach it there (hal-c2#3758).
      caller = StreamState.get(state, "thread")[thread["id"]] || %{}

      cond do
        StreamState.get(state, "subagent")[task_id] ->
          {[], :exists}

        moving = caller["moving"] || caller["movedTo"] ->
          {[],
           {:error, "#{caller["title"]} is moving to #{moving["label"]}, or has moved there."}}

        true ->
          record_changes(state, thread, run, task, node, item_id, at)
      end
    end)
  end

  defp record_changes(state, thread, run, task, node, item_id, at) do
    task_id = task["id"]
    driver = task["driver"]
    instance = task["providerInstanceId"]
    child_id = task["childThreadId"]
    prompt = task["prompt"]

    item =
      Entities.turn_item(
        %{
          thread: thread["id"],
          run: run["id"],
          root_node: run["rootNodeId"],
          node: task_id,
          provider_thread: nil,
          driver: driver
        },
        item_id,
        "subagent",
        Orchestration.next_ordinal(state),
        "running",
        at,
        %{
          "nodeId" => task_id,
          "subagentId" => task_id,
          "origin" => "app_owned",
          "driver" => driver,
          "providerInstanceId" => instance,
          "childThreadId" => child_id,
          "prompt" => prompt,
          "result" => nil
        }
      )

    {[
       Orchestration.create("subagent", task_id, task),
       Orchestration.create("node", task_id, node),
       Orchestration.create("turn-item", item_id, item)
     ], :ok}
  end

  # Ends the task in its parent, at `at` or now, and returns `{:settled, delivery, sent}`.
  # `delivery` is a state, or a function of the task and the parent's state that
  # decides it inside the transaction. With `:once`, a task that already ended is left
  # as it is and `:already` is returned, decided in the same transaction. With `wake?`,
  # a delivered result's message is recorded with the end, and `sent` is what
  # `Orchestration.decide_dispatch/3` decided for it. An open task marked to stop
  # (`stopRequestedAt`) ends cancelled and wakes nobody, whatever ends it: its canceller
  # may be on its way to end it, or gone.
  defp settle(
         parent_id,
         task,
         status,
         result,
         delivery,
         how \\ :always,
         at \\ nil,
         wake? \\ false
       ) do
    at = at || Entities.now()
    status = if status in @terminal, do: status, else: "completed"
    item_id = "turn-item:subagent:#{task["id"]}"

    parent_id
    |> HalC2.Streams.transact(:thread, fn state ->
      finish = &Map.merge(&1, %{"status" => status, "completedAt" => at})
      current = StreamState.get(state, "subagent")[task["id"]] || %{}

      {delivery, message, sent} =
        if wake? do
          plan_wake(state, parent_id, current, status, result)
        else
          delivery = if is_function(delivery), do: delivery.(current, state), else: delivery
          {delivery, [], {nil, nil}}
        end

      changes =
        (message ++
           [
             Orchestration.upsert(state, "subagent", task["id"], fn entity ->
               Map.merge(entity, %{
                 "status" => status,
                 "result" => result,
                 "completedAt" => at,
                 "updatedAt" => at,
                 "completionDelivery" => delivery(delivery)
               })
             end),
             Orchestration.upsert(state, "node", task["id"], finish),
             StreamState.fetch(state, "turn-item", item_id) &&
               Orchestration.upsert(state, "turn-item", item_id, fn item ->
                 # An ended task waits on nothing (`HalC2.Orchestration.SubagentWaits`).
                 item
                 |> Map.delete("waitingOn")
                 |> Map.merge(%{
                   "status" => status,
                   "result" => result,
                   "completedAt" => at,
                   "updatedAt" => at
                 })
               end)
           ])
        |> Enum.reject(&(&1 in [nil, false]))

      cond do
        how == :once and current["status"] in @terminal ->
          {[], :already}

        current["status"] not in @terminal and is_binary(current["stopRequestedAt"]) and
            (wake? or status != "cancelled") ->
          {[], {:stopping, current}}

        true ->
          {changes, {:settled, delivery, sent}}
      end
    end)
    |> case do
      {:stopping, task} ->
        settle(parent_id, task, "cancelled", task["result"], "disposed", :once, at)

      settled ->
        close_questions(settled, status, task["childThreadId"])
        stop_failed(settled, status, task["childThreadId"])
        settled
    end
  end

  # A task told failed has a child that does no more work: its provider is stopped,
  # so one that gets past the error does not go on in a checkout its caller now takes
  # for free (hal-c2#896). Its next message starts it again. A run started since keeps
  # it (`:busy`); that run's end is the task's again only through a new task.
  defp stop_failed({:settled, _, _}, "failed", child) when is_binary(child),
    do: Orchestration.release_session(child)

  defp stop_failed(_settled, _status, _child), do: :ok

  # A task stopped short leaves no question of its subagent's open for an answer
  # nobody will act on; a finished one keeps them for the user.
  defp close_questions({:settled, _, _}, status, child)
       when status in ~w(cancelled interrupted) and is_binary(child),
       do: Orchestration.dismiss_questions(child)

  defp close_questions(_settled, _status, _child), do: :ok

  # Whether and how a finished task's result reaches the caller, decided with its
  # end inside the caller's transaction. Returns the delivery state, the wake's
  # changes and `{sent, command}` for `Orchestration.dispatched/3`.
  #
  # A disposed task, and one whose caller is archived or deleted, wakes nobody. A
  # task that wakes only an idle caller (`settled_only`) ending while its wait still
  # holds the caller's turn (`wait_held?/2`) is only acknowledged, promised to that wait,
  # which takes it as it answers (`handed_over/3`).
  # Otherwise the result joins a wake still queued for the run that started it,
  # waits for the one follow-up wake after a wake of that run still with the caller
  # (`flush_pending/1`), or starts one; one the caller refuses waits for that wake too.
  # Every result reaches the caller once, and results that land while it works share
  # one wake.
  defp plan_wake(state, parent_id, task, status, result) do
    thread = StreamState.get(state, "thread")[parent_id] || %{}
    task = Map.merge(task, %{"status" => status, "result" => result})

    cond do
      get_in(task, ["completionDelivery", "state"]) == "disposed" ->
        {"disposed", [], {nil, nil}}

      thread["archivedAt"] != nil or thread["deletedAt"] != nil ->
        {"disposed", [], {nil, nil}}

      (task["completionWake"] || "settled_only") != "always" and wait_held?(state, task) ->
        {:promised, [], {nil, nil}}

      queued = queued_wake(state, task["runId"]) ->
        join_wake(state, queued, task)

      # A wake for this run is already with the caller: this result rides the
      # one follow-up wake that runs when it ends (`flush_pending/1`).
      wake_in_flight?(state, task["runId"]) ->
        {"pending", [], {nil, nil}}

      true ->
        command = wake_command(state, parent_id, thread, [task])
        # The wake may start the queue, whose notices of this task its end makes stale.
        ended =
          Orchestration.upsert(state, "subagent", task["id"], &Map.put(&1, "status", status))

        state = StreamState.with_changes(state, Enum.filter([ended], &is_tuple/1))

        case Orchestration.decide_dispatch(state, parent_id, command) do
          {changes, {:ok, _} = sent} -> {"delivered", changes, {sent, command}}
          {_, refused} -> {refused_wake(parent_id, refused), [], {nil, nil}}
        end
    end
  end

  # A caller that takes no message now (it is moving to another machine, its provider's
  # plugin is gone, it is turned off and failed the result's run before) has not heard
  # the result: it waits for the next `flush_pending/1`.
  defp refused_wake(parent_id, refused) do
    Logger.warning("delegated task result waits, #{parent_id} takes none: #{inspect(refused)}")
    "pending"
  end

  # Decides, in one step in its caller's stream, how the result of a task that already
  # ended is handed over: `decide` gets the stream and the task and returns
  # `{changes, answer}`, or `{:wake, answer}` to wake the caller with it as an end it did
  # not wait for does (`plan_wake/5`). Returns the answer.
  defp deliver(parent_id, task_id, decide) do
    {answer, sent} =
      HalC2.Streams.transact(parent_id, :thread, fn state ->
        task = StreamState.get(state, "subagent")[task_id] || %{"id" => task_id}

        case decide.(state, task) do
          {:wake, answer} ->
            always = Map.put(task, "completionWake", "always")

            {delivery, changes, sent} =
              plan_wake(state, parent_id, always, task["status"], task["result"])

            {changes ++ delivery_change(state, task, delivery), {answer, sent}}

          {changes, answer} ->
            {changes, {answer, {nil, nil}}}
        end
      end)

    with {{:ok, _} = sent, command} <- sent,
         do: Orchestration.dispatched(parent_id, command, sent)

    answer
  end

  # The `completionDelivery` of a task in the delivery state `plan_wake/5` names, or as
  # it is given.
  defp delivery(%{} = delivery), do: delivery
  defp delivery(:promised), do: Map.put(delivery("acknowledged"), "promised", true)
  defp delivery(state), do: %{"state" => state, "observedByRunId" => nil}

  defp delivery_change(state, task, delivery) do
    [
      Orchestration.upsert(state, "subagent", task["id"], fn entity ->
        Map.merge(entity, %{
          "completionDelivery" => delivery(delivery),
          "updatedAt" => Entities.now()
        })
      end)
    ]
    |> Enum.filter(&is_tuple/1)
  end

  # A result that lands while its run's wake still waits joins that wake: one
  # message naming every task it carries, its notification re-summed over them.
  defp join_wake(state, {_run, message}, task) do
    ids =
      ((get_in(message, ["delegatedCompletion", "taskIds"]) || []) ++ [task["id"]])
      |> Enum.uniq()

    tasks = cohort_tasks(state, ids, task)

    changes =
      [
        Orchestration.upsert(state, "message", message["id"], fn current ->
          current
          |> Map.put("text", wake_text(tasks))
          |> Map.put("notification", notification(tasks))
          |> put_in(["delegatedCompletion", "taskIds"], ids)
          |> Map.put("updatedAt", Entities.now())
        end)
      ]
      |> Enum.filter(&is_tuple/1)

    {"delivered", changes, {{:ok, :sent}, nil}}
  end

  defp cohort_tasks(state, ids, fresh) do
    stored = StreamState.get(state, "subagent")

    Enum.flat_map(ids, fn id ->
      cond do
        fresh && id == fresh["id"] -> [fresh]
        stored[id] -> [stored[id]]
        true -> []
      end
    end)
  end

  # The queued run and message waking `parent_run_id`, if one still waits to start. One
  # held with the queue (a stop, a restart) starts nothing, so a result that joined it
  # would not reach the caller: it wakes the caller itself, as anything the agent is sent
  # does past a held queue, and the held one follows once that turn completes
  # (`Orchestration.release_unattended/2`).
  defp queued_wake(state, parent_run_id) when is_binary(parent_run_id) do
    messages = StreamState.get(state, "message")

    Enum.find_value(StreamState.list(state, "run"), fn run ->
      message = messages[run["userMessageId"]]

      if (run["status"] == "queued" and run["queueHeld"] != true and message) &&
           get_in(message, ["delegatedCompletion", "parentRunId"]) == parent_run_id,
         do: {run, message}
    end)
  end

  defp queued_wake(_state, _parent_run_id), do: nil

  # Whether a wake for a run is with the caller now: its result message joined a
  # running turn, or its own run started.
  defp wake_in_flight?(state, parent_run_id) when is_binary(parent_run_id) do
    runs = StreamState.get(state, "run")

    Enum.any?(StreamState.list(state, "message"), fn message ->
      get_in(message, ["delegatedCompletion", "parentRunId"]) == parent_run_id and
        (runs[message["runId"]] || %{})["status"] in @active
    end)
  end

  defp wake_in_flight?(_state, _parent_run_id), do: false

  @doc """
  The changes that make what the message of `run` said of delegated tasks owed again, as
  that run fails with `failure`: a provider that is off started no turn, so the agent
  heard nothing. `flush_pending/1` sends them once the provider is back. A
  caller that is itself a subagent fails its own task with that reason instead, for its
  caller to act on: a result it is owed would keep that task open while nothing can run.
  """
  def returned(state, run, %{"code" => "provider_turned_off"}) do
    subagent? =
      Enum.any?(
        StreamState.list(state, "thread"),
        &(get_in(&1, ["lineage", "relationshipToParent"]) == "subagent")
      )

    case owe_again(state, run, not subagent?) do
      [] ->
        []

      # Told again, so the next run is not handed this one's message too (`Handoff`).
      owed ->
        [Orchestration.upsert(state, "run", run["id"], &Map.put(&1, "newsOwed", true)) | owed]
    end
  end

  def returned(_state, _run, _failure), do: []

  @doc """
  The changes that make what the message of `run` said of delegated tasks owed again, as
  that run is interrupted before its agent got the message. The user's Stop gives them up
  instead (`stop_wakes/2`).
  """
  def unheard(state, run) do
    case StreamState.get(state, "turn-item")[
           "turn-item:run:#{run["id"]}:signal:interrupt-request"
         ] do
      %{"stopDelegated" => true} -> []
      _ -> owe_again(state, run, true)
    end
  end

  defp owe_again(state, run, results?) do
    message = StreamState.fetch(state, "message", run["userMessageId"]) || %{}
    tasks = StreamState.get(state, "subagent")

    owe = fn task_id, fields ->
      Orchestration.upsert(state, "subagent", task_id, fn task ->
        Map.merge(task, Map.put(fields, "updatedAt", Entities.now()))
      end)
    end

    case message do
      %{"delegatedCompletion" => %{"taskIds" => task_ids}} ->
        for task_id <- task_ids,
            results?,
            get_in(tasks, [task_id, "completionDelivery", "state"]) == "delivered" do
          owe.(task_id, %{
            "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
            "refusedWakeRunId" => run["id"]
          })
        end

      %{"id" => "message:delegate-held:" <> _ = id, "notification" => %{"source" => source}} ->
        for task_id <- source["taskIds"] || [], tasks[task_id]["status"] not in @terminal do
          owe.(task_id, %{"heldNoticeOwed" => %{"messageId" => id, "runId" => run["id"]}})
        end

      _ ->
        []
    end
  end

  @doc """
  Whether a thread whose stream is `state` has a task it delegated that has not ended,
  or a result it has not been given: its sidebar row says so (`owedResults`), so what
  looks for callers to tell (`HalC2.Orchestration.OwedResults`, Recovery) opens no other.
  A goal left waiting (`goal_waits?/1`) is owed its turn the same way.
  """
  def owes?(state), do: owed_tasks(state) != {[], []} or goal_waits?(state)

  @doc """
  The tasks the thread whose stream is `state` delegated that have not ended, and those
  that ended and whose result it has not been given, oldest first: `{open, untold}`.
  Both are read from the caller's own stream, where a task's end, and whether its caller
  was told, are one commit (`settle/8`). `HalC2.ThreadMove` keeps such a thread here.
  """
  def owed_tasks(state) do
    state
    |> StreamState.list("subagent")
    |> Enum.filter(
      &(&1["origin"] == "app_owned" and
          (&1["status"] not in @terminal or
             get_in(&1, ["completionDelivery", "state"]) == "pending"))
    )
    |> Enum.sort_by(&(&1["startedAt"] || ""))
    |> Enum.split_with(&(&1["status"] not in @terminal))
  end

  @doc """
  Ends the open tasks of `parent_id` that nothing else will, for a move of the thread
  (`HalC2.ThreadMove`): one marked to stop, whose cancel may not have come to it yet, is
  cancelled, and one whose child was deleted, or moved to another machine, failed.

  With `arrived?` the thread has just come from another machine. A task still open then
  was started by a HAL-C2 that let its caller leave, so one whose child is not on this
  machine failed too, and the thread is told (`flush_pending/1`): it waits for the result.
  """
  def end_lost(parent_id, arrived? \\ false) do
    {open, _untold} = owed_tasks(stream(parent_id))

    for task <- open do
      cond do
        lost?(task["childThreadId"], arrived?) ->
          why = "The subagent's thread is not on this machine any more, so its result is lost."
          delivery = if arrived?, do: "pending", else: "disposed"
          settle(parent_id, task, "failed", why, delivery, :once)

        is_binary(task["stopRequestedAt"]) ->
          cancel(parent_id, task["id"])

        true ->
          :ok
      end
    end

    :ok
  end

  @doc """
  Ends the open task of the deleted child `child_id`: as its last run did
  (`settle_if_quiet/1`), or lost with no run to say so. Its caller would wait for it, and
  hold its goal (`wake_due?/1`), for good.
  """
  def child_gone(child_id) do
    settle_if_quiet(child_id)

    with %{"lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => parent_id}} <-
           StreamState.get(stream(child_id), "thread")[child_id],
         true <- MapSet.member?(open_tasks(parent_id), child_id),
         do: end_lost(parent_id)

    :ok
  end

  # Unless the caller has just arrived, a child with no thread yet is being launched.
  # A deleted child's last run still reports the task as it ends; its queue never starts.
  defp lost?(child_id, arrived?) when is_binary(child_id) do
    child = stream(child_id)

    case StreamState.get(child, "thread")[child_id] do
      nil -> arrived?
      %{"movedTo" => %{}} -> true
      thread -> thread["deletedAt"] != nil and running_run(child_id) == nil
    end
  end

  defp lost?(_none, _arrived?), do: true

  @doc """
  Wakes `parent_id` once for each run whose tasks ended while that run's wake
  was already with the caller, or while the caller took no message (`plan_wake/5` left
  them `pending`): one follow-up wake carrying them all. Also sends the notice of a
  child's held queue the caller refused, if it is still held (`held_queue/1`). Called as
  runs of the thread end, when a wake that kept them waiting may have settled, once a
  move of the thread is called off or done (`HalC2.ThreadMove`), once the thread may take
  what it refused (`HalC2.Orchestration.OwedResults`), at the MC's start
  (`HalC2.Orchestration.Recovery`), and periodically for a caller that is itself a
  subagent, whose own task waits on it (`HalC2.Orchestration.IdleSessions`).
  """
  def flush_pending(parent_id) do
    for %{"heldNoticeOwed" => %{}, "childThreadId" => child_id, "status" => status} <-
          StreamState.list(stream(parent_id), "subagent"),
        is_binary(child_id) and status not in @terminal,
        do: held_queue(child_id)

    state = stream(parent_id)
    thread = StreamState.get(state, "thread")[parent_id] || %{}

    pending =
      state
      |> StreamState.list("subagent")
      |> Enum.filter(
        &(&1["origin"] == "app_owned" and &1["status"] in @terminal and
            get_in(&1, ["completionDelivery", "state"]) == "pending")
      )
      |> Enum.group_by(& &1["runId"])

    for {_run_id, tasks} <- pending do
      if thread["archivedAt"] != nil or thread["deletedAt"] != nil do
        for task <- tasks,
            do:
              update(parent_id, task["id"], %{
                "completionDelivery" => %{"state" => "disposed", "observedByRunId" => nil}
              })
      else
        decided =
          HalC2.Streams.transact(parent_id, :thread, fn fresh ->
            still =
              Enum.filter(tasks, fn task ->
                current = StreamState.get(fresh, "subagent")[task["id"]] || %{}
                get_in(current, ["completionDelivery", "state"]) == "pending"
              end)

            if still == [] or wake_in_flight?(fresh, hd(still)["runId"]) do
              {[], nil}
            else
              case queued_wake(fresh, hd(still)["runId"]) do
                {_run, message} ->
                  ids =
                    ((get_in(message, ["delegatedCompletion", "taskIds"]) || []) ++
                       Enum.map(still, & &1["id"]))
                    |> Enum.uniq()

                  tasks = cohort_tasks(fresh, ids, nil)

                  changes =
                    [
                      Orchestration.upsert(fresh, "message", message["id"], fn current ->
                        current
                        |> Map.put("text", wake_text(tasks))
                        |> Map.put("notification", notification(tasks))
                        |> put_in(["delegatedCompletion", "taskIds"], ids)
                        |> Map.put("updatedAt", Entities.now())
                      end)
                    ]
                    |> Enum.filter(&is_tuple/1)

                  {changes ++ Enum.flat_map(still, &delivery_change(fresh, &1, "delivered")),
                   {{:ok, :sent}, nil}}

                nil ->
                  stored = cohort_tasks(fresh, Enum.map(still, & &1["id"]), nil)
                  command = wake_command(fresh, parent_id, thread, stored)

                  case Orchestration.decide_dispatch(fresh, parent_id, command) do
                    {changes, {:ok, _} = sent} ->
                      {changes ++ Enum.flat_map(stored, &delivery_change(fresh, &1, "delivered")),
                       {sent, command}}

                    {_, refused} ->
                      refused_wake(parent_id, refused)
                      {[], nil}
                  end
              end
            end
          end)

        case decided do
          {{:ok, _} = sent, command} -> Orchestration.dispatched(parent_id, command, sent)
          _ -> :ok
        end
      end
    end

    if goal_waits?(state), do: resume_goal(parent_id)
    :ok
  end

  # One message for each run the goal was held after: the hold ends with it, whatever comes
  # of its turn. A thread that takes none now is asked again as for a result.
  defp resume_goal(thread_id) do
    decided =
      HalC2.Streams.transact(thread_id, :thread, fn fresh ->
        if goal_waits?(fresh) do
          %{"activeProviderThreadId" => active} = HalC2.Projection.Timeline.thread(fresh)
          run_id = StreamState.fetch(fresh, "provider-thread", active)["goalHeldAfter"]

          command = %{
            "type" => "message.dispatch",
            "commandId" => "command:goal-resume:#{run_id}",
            "threadId" => thread_id,
            "messageId" => "message:goal-resume:#{run_id}",
            "text" =>
              "The delegated task this thread's goal was held for ended without a result. Go on with the goal without it.",
            "attachments" => [],
            "createdBy" => "system",
            "creationSource" => "server",
            "originRunId" => run_id,
            "dispatchMode" => %{"type" => "queue_after_active"},
            "notification" => %{
              "source" => %{"kind" => "background_task"},
              "outcome" => "updated",
              "summary" => "Going on with the goal"
            }
          }

          case Orchestration.decide_dispatch(fresh, thread_id, command) do
            {changes, {:ok, _} = sent} ->
              {[goal_hold_over(fresh, active) | changes], {sent, command}}

            {_, refused} ->
              refused_wake(thread_id, refused)
              {[], nil}
          end
        else
          {[], nil}
        end
      end)

    with {{:ok, _} = sent, command} <- decided,
         do: Orchestration.dispatched(thread_id, command, sent)
  end

  # The parent hears the results as one message. It carries which tasks it
  # delivers (`delegatedCompletion`), so the provider's acceptance and a later
  # dispose can find it, and what the user is shown in place of its text
  # (`notification`): that the tasks ended, and how. On a provider that takes a
  # message mid-turn as its next prompt (OpenCode, Pi, Muse) an always-wake joins
  # the running turn; elsewhere it waits behind it. Claude is not one: a message
  # mid-turn cancels the tool calls it has pending (Upstream #15892), so only the
  # user's own steer goes in at once. A wake never interrupts or restarts the
  # turn it wakes.
  defp wake_command(state, parent_id, thread, tasks) do
    first = hd(tasks)
    active = Enum.find(StreamState.list(state, "run"), &(&1["status"] in @active))
    # A result whose run a provider being off failed (`returned/3`) is another message:
    # the caller has the first.
    again = if run_id = first["refusedWakeRunId"], do: ":#{run_id}", else: ""

    mode =
      if active && Enum.all?(tasks, &(&1["completionWake"] == "always")) &&
           mailbox_steers?(active, thread) do
        %{"type" => "steer_active", "targetRunId" => active["id"]}
      else
        %{"type" => "queue_after_active"}
      end

    %{
      "type" => "message.dispatch",
      "commandId" => "command:delegate-result:#{first["id"]}#{again}",
      "threadId" => parent_id,
      "messageId" => result_message_id(first["id"]) <> again,
      "resent" => Enum.any?(tasks, &(&1["refusedWakeRunId"] != nil)),
      "text" => wake_text(tasks),
      "attachments" => [],
      "createdBy" => "system",
      "creationSource" => "server",
      "dispatchMode" => mode,
      "notification" => notification(tasks),
      "delegatedCompletion" => %{
        "parentRunId" => first["runId"],
        "taskIds" => Enum.map(tasks, & &1["id"]),
        "acceptedAt" => nil
      }
    }
    |> with_flow_origin(state, parent_id, tasks)
  end

  # A wake carries on the runs that started its tasks (results that join it later
  # share its run, `queued_wake/2`), so its message keeps their flow provenance, every
  # flow among them (`HalC2.Flows.origin_fields/1`), as a provider's wake does
  # (`HalC2.Orchestration.Wake`): flows read it there rather than walking back through
  # every wake before it, a walk they cut short (`HalC2.Flows.run_origin/4`). It is a
  # flow's if any of them is. Decided inside the caller's stream: a walk up its
  # ancestors that does not answer in time leaves that run as nobody's flow's, rather
  # than holding the stream.
  defp with_flow_origin(command, state, parent_id, tasks) do
    runs = StreamState.get(state, "run")
    timeout = Application.get_env(:hal_c2, :delegation_origin_timeout, 1_000)

    tasks
    |> Enum.map(& &1["runId"])
    |> Enum.uniq()
    |> Enum.reduce({[], false}, fn run_id, {flow_ids, from_flow?} ->
      case runs[run_id] do
        %{} = run ->
          {more, more_from_flow?} =
            HalC2.Flows.run_origin(state, run, parent_id, timeout: timeout)

          {Enum.uniq(flow_ids ++ more), from_flow? or more_from_flow?}

        _ ->
          {flow_ids, from_flow?}
      end
    end)
    |> HalC2.Flows.origin_fields()
    |> then(&Map.merge(command, &1))
  end

  defp mailbox_steers?(run, thread) do
    instance = run["providerInstanceId"] || "codex"
    driver = Orchestration.driver_for(instance)

    run["status"] in ["running", "waiting"] and instance == thread_instance(thread) and
      (HalC2.Acp.driver(driver) || driver) in ["opencode", "pi", "muse"]
  end

  defp thread_instance(thread) do
    get_in(thread, ["modelSelection", "instanceId"]) || thread["providerInstanceId"] || "codex"
  end

  defp wake_text(tasks), do: tasks |> Enum.map(&envelope/1) |> Enum.join("\n")

  defp envelope(task) do
    answer = task["result"] || "(no answer)"

    """
    <delegated_task_result taskId="#{attr(task["id"])}" title="#{attr(task["title"])}" status="#{attr(task["status"])}" childThreadId="#{attr(task["childThreadId"])}">
    #{close_tag_safe(answer)}
    </delegated_task_result>
    """
    |> String.trim()
  end

  # What the caller's timeline shows for a wake: one task by its title, several
  # counted, the outcome the worst of theirs (upstream `Notification.ts`).
  defp notification(tasks) do
    outcome =
      cond do
        Enum.any?(tasks, &(&1["status"] == "failed")) -> "failed"
        Enum.any?(tasks, &(&1["status"] in ["cancelled", "interrupted"])) -> "cancelled"
        true -> "completed"
      end

    label =
      case tasks do
        [task] ->
          case String.trim(task["title"] || "") do
            "" -> "Delegated task"
            title -> title
          end

        _ ->
          "#{length(tasks)} delegated tasks"
      end

    ended = %{"failed" => "failed", "cancelled" => "stopped", "completed" => "finished"}[outcome]
    first = hd(tasks)

    %{
      "source" => %{"kind" => "delegated_task", "taskIds" => Enum.map(tasks, & &1["id"])},
      "outcome" => outcome,
      "summary" => "#{label} #{ended}",
      "workerThreadId" => first["childThreadId"],
      "workerTitle" => label,
      "detail" => cap_result(Enum.map_join(tasks, "\n\n", &(&1["result"] || "(no answer)")))
    }
  end

  # The agent reads the whole answer; a closing tag quoted inside it (a previous result,
  # say) must not end the envelope early.
  defp close_tag_safe(text),
    do: Regex.replace(~r{</(?=delegated_task_result)}i, text, "&lt;/")

  # How much of a worker's answer the timeline notification carries, so clients don't
  # render megabytes; the rest stays readable in the worker's own thread.
  @result_cap 8_192

  defp cap_result(text) when byte_size(text) > @result_cap do
    HalC2.TextCut.bytes(text, @result_cap) <>
      "\n\n[result truncated at #{@result_cap} bytes; the rest is in the worker's thread]"
  end

  defp cap_result(text), do: text

  defp attr(value) do
    value
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("\"", "&quot;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\n", "&#10;")
    |> String.replace("\r", "&#13;")
  end

  defp status(thread_id, task_id), do: thread_id |> snapshot(task_id) |> elem(0)

  # A task the caller does not have, with the ids of those it has that have not ended,
  # so an agent that lost track of its ids finds them again.
  defp not_found(thread_id) do
    open =
      for task <- StreamState.list(stream(thread_id), "subagent"),
          task["origin"] == "app_owned" and task["status"] not in @terminal,
          do: task["id"]

    listed =
      if open == [], do: "", else: " Its tasks that have not ended: #{Enum.join(open, ", ")}."

    {:error, "task_not_found", "The task was not found for this thread." <> listed}
  end

  # A task's status and the request its child is blocked on, read together.
  defp snapshot(thread_id, task_id) do
    with %{} = task <- subagent(thread_id, task_id) do
      child = stream(task["childThreadId"])
      runs = StreamState.list(child, "run") |> Enum.sort_by(&(&1["ordinal"] || 0))
      # Live, not recorded with the task: the branch is renamed after the worktree exists.
      thread = StreamState.get(child, "thread")[task["childThreadId"]] || %{}
      pending = working?(owed_runs(child))
      preparing = Enum.find(runs, &(&1["status"] == "preparing"))

      resumes_at =
        if task["status"] not in @terminal and settled?(child),
          do: LimitRecovery.resumes_at(child)

      work_state =
        cond do
          # Stopped partway: what it said last is not an answer (hal-c2#619).
          task["status"] == "interrupted" -> "interrupted"
          task["status"] in @terminal -> "result_available"
          preparing -> "preparing"
          resumes_at -> "waiting_for_usage_limit"
          # Nothing starts a held queue but the user (`held_only?/1`).
          held_only?(child) -> "idle"
          pending -> "working"
          owed(child) != [] -> "waiting_for_children"
          true -> "working"
        end

      blocked = blocked_on(child)

      # A follow-up's own run, the one its message started.
      own_run = follow_up_run_of(child, task) || List.first(runs, %{})

      %{
        "taskId" => task["id"],
        "childThreadId" => task["childThreadId"],
        "childRunId" => own_run["id"],
        "title" => task["title"],
        "providerInstanceId" => task["providerInstanceId"],
        "model" => task["model"],
        # What the provider ran, as its latest turn reported it (`AppliedModel`).
        "executedModel" =>
          runs |> Enum.map(& &1["appliedModel"]) |> Enum.reject(&is_nil/1) |> List.last(),
        "status" => reported_status(task, own_run),
        "workState" => work_state,
        "summary" => task["result"],
        "hasPendingChildRuns" => pending,
        "startedAt" => task["startedAt"],
        "completedAt" => task["completedAt"],
        "workspace" => task["workspace"],
        "worktreePath" => thread["worktreePath"],
        "branch" => thread["branch"]
      }
      |> put_preparation(child, preparing)
      |> put_resumes_at(resumes_at)
      |> put_blocked(blocked, thread_id)
      |> put_next(task, blocked)
      |> put_stuck(task, AwaitedWorktree.stuck?(child, thread))
      |> put_latest(answer(child, task))
      |> then(&{&1, blocked})
    else
      _ -> {nil, nil}
    end
  end

  # A running task whose own run its provider has yet to start says "starting", so a
  # stuck launch does not read as a slow agent (upstream #24475). Preparing its
  # workspace is work under way, and still says "running". A follow-up queued behind
  # another turn of the child says "queued" (upstream #21487).
  defp reported_status(%{"status" => "running"}, %{"status" => "starting"}), do: "starting"

  defp reported_status(%{"status" => "running", "followUpMessageId" => id}, %{
         "status" => "queued"
       })
       when is_binary(id),
       do: "queued"

  defp reported_status(task, _run), do: task["status"]

  # Where a child whose first turn waits on its workspace has got to, and since when:
  # the stage its "Preparing workspace" item shows, making the worktree and then
  # running its setup script (`Orchestration.progress_prepared/3`).
  defp put_preparation(status, _child, nil), do: status

  defp put_preparation(%{"status" => ended} = status, _child, _run) when ended in @terminal,
    do: status

  defp put_preparation(status, child, %{"id" => run_id} = run) do
    item = StreamState.fetch(child, "turn-item", "turn-item:workspace-preparation:#{run_id}")

    Map.put(status, "preparation", %{
      "stage" => (item && item["title"]) || "Preparing workspace",
      "since" => (item && item["updatedAt"]) || run["requestedAt"]
    })
  end

  # When a child that waits for its usage limit to reset goes on.
  defp put_resumes_at(status, nil), do: status
  defp put_resumes_at(status, at), do: Map.put(status, "resumesAt", at)

  # The child's last answer, only when it is not the summary already: said after the
  # task ended (a later turn of the child), or so far in a task still working.
  defp put_latest(status, latest) when latest in [nil, ""], do: status
  defp put_latest(%{"summary" => latest} = status, latest), do: status
  defp put_latest(status, latest), do: Map.put(status, "latestAnswer", latest)

  @interrupted_next "The subagent stopped before it finished, so summary is the last thing it said, not its answer. Read its thread to see how far it got, then resume it with a message or delegate again."

  @running_next "Completion wakes this thread, so end your turn once your other work is done. Meanwhile, carry on with work that does not need its result. Do not wait on it or poll it."
  @by_message_next "The result reaches this thread as a message once this turn ends, so end your turn."

  @worktree_missing_next "The thread's worktree could not be set up, so nothing in its queue starts. Retry the setup with hal_c2_queue_resume for that thread, or cancel the message with hal_c2_queue_cancel and give the work to a new task with delegate_task."

  @doc "The hint for a message to a thread whose worktree could not be set up."
  def worktree_missing_next, do: @worktree_missing_next

  @doc "The hint a result of a task still working carries: its completion wakes the caller."
  def running_next, do: @running_next

  @doc "Whether `child_id` works on a task of `thread_id`'s that has not ended."
  def working_task?(thread_id, child_id) do
    thread_id
    |> stream()
    |> StreamState.list("subagent")
    |> Enum.any?(
      &(&1["origin"] == "app_owned" and &1["childThreadId"] == child_id and
          &1["status"] not in @terminal)
    )
  end

  @doc "Whether `thread_id` is a delegated child whose task is still open."
  def open_child?(thread_id) do
    case StreamState.get(stream(thread_id), "thread")[thread_id] do
      %{"lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => caller}}
      when is_binary(caller) ->
        working_task?(caller, thread_id)

      _ ->
        false
    end
  end

  @doc """
  Whether nobody is expected back at the subagent thread `child_id`: every task it was
  given completed and its caller has the results, and the user never took the thread up,
  by opening it, writing in it, pinning it or forking it. The conversation of a Codex one
  is then archived as its idle session is unloaded
  (`HalC2.Orchestration.IdleSessions`); a follow-up brings it back.
  """
  def laid_aside?(child_id) do
    child = stream(child_id)
    thread = StreamState.get(child, "thread")[child_id] || %{}

    with %{"relationshipToParent" => "subagent", "parentThreadId" => parent_id}
         when is_binary(parent_id) <- thread["lineage"],
         true <- settled?(child),
         true <- all_told?(stream(parent_id), child_id) do
      messages = child |> StreamState.all("message") |> Enum.to_list()
      # Its first message left a read watermark just before itself; a visit moves it on.
      first =
        messages
        |> Enum.map(&HalC2.Projection.JS.epoch_ms(&1["createdAt"]))
        |> Enum.min(fn -> 0 end)

      not Enum.any?(messages, &HalC2.Search.typed?(&1, thread)) and
        (HalC2.Projection.JS.epoch_ms(thread["lastVisitedAt"]) || 0) < first and
        unclaimed?(child_id, thread, HalC2.Shell.query(kind: "thread"))
    else
      _ -> false
    end
  end

  # Whether every task of `child_id` completed and its result is with the caller: not owed,
  # promised to a wait that has not answered, or in a message still waiting to be read.
  defp all_told?(parent, child_id) do
    tasks =
      parent
      |> StreamState.list("subagent")
      |> Enum.filter(&(&1["origin"] == "app_owned" and &1["childThreadId"] == child_id))

    messages = StreamState.get(parent, "message")

    unread =
      for %{"status" => "queued"} = run <- StreamState.list(parent, "run"),
          id <- get_in(messages, [run["userMessageId"], "delegatedCompletion", "taskIds"]) || [],
          do: id

    tasks != [] and
      Enum.all?(tasks, fn task ->
        delivery = task["completionDelivery"] || %{}

        task["status"] == "completed" and delivery["state"] in ~w(delivered acknowledged) and
          delivery["promised"] != true and task["id"] not in unread
      end)
  end

  # Whether the user neither pinned nor forked the thread, nor took up one of the provider's
  # own subagents under it: Codex archives those with it.
  defp unclaimed?(thread_id, thread, rows) do
    thread["pinnedAt"] == nil and
      Enum.all?(rows, fn {{_mc, id}, {"thread", row}} ->
        cond do
          get_in(row, ["forkedFrom", "threadId"]) == thread_id ->
            false

          get_in(row, ["forkedFrom", "type"]) == "node" and
              get_in(row, ["lineage", "parentThreadId"]) == thread_id ->
            row["lastVisitedAt"] == nil and unclaimed?(id, row, rows)

          true ->
            true
        end
      end)
  end

  # The request the child's turn stopped on until someone answers it; a question the
  # child asked while it keeps working does not block it.
  defp blocked_on(child) do
    child
    |> StreamState.list("runtime-request")
    |> Enum.find(&(&1["status"] == "pending" and blocks?(&1)))
  end

  # A question answered by a message leaves its turn running.
  defp blocks?(request), do: get_in(request, ["responseCapability", "type"]) != "message"

  defp put_blocked(status, nil, _thread_id), do: status

  defp put_blocked(status, request, thread_id) do
    child = status["childThreadId"]

    Map.put(status, "pendingRequest", %{
      "requestId" => request["id"],
      "kind" => request["kind"],
      "runId" => request_run(child, request),
      "next" => answer_hint(request, child, thread_id) <> " Its result still wakes this thread."
    })
  end

  # Who answers a request a child stopped on, and how: the caller answers its
  # questions; it decides its approvals only at full access, the child holding no more
  # than its modes; otherwise they are the user's.
  defp answer_hint(request, child, parent_id) do
    where = "(threadId #{child}, requestId #{request["id"]})"

    cond do
      SecretRequests.secret?(request) ->
        "The subagent waits on a secret only the user can enter, on the card in the worker's " <>
          "thread #{where}. Tell the user so; never ask for the value here."

      request["kind"] == "user_input" ->
        if(blocks?(request),
          do: "The subagent waits on your answer.",
          else: "The subagent keeps working meanwhile."
        ) <>
          " Read the question with hal_c2_pending_request_read and answer " <>
          "it with hal_c2_pending_request_respond #{where}; ask the user only what you cannot answer."

      approves?(parent_id) ->
        "The subagent waits on an approval. Read it with hal_c2_pending_request_read and decide " <>
          "it with hal_c2_pending_request_respond #{where}: you run at full access, so this is yours " <>
          "to accept or decline."

      true ->
        "The subagent waits on an approval only the user can give: this thread is not at full " <>
          "access. Tell the user what it asks (hal_c2_pending_request_read #{where}) and that it " <>
          "waits in the worker's thread."
    end
  end

  defp approves?(thread_id),
    do:
      (StreamState.get(stream(thread_id), "thread")[thread_id] || %{})["runtimeMode"] ==
        "full-access"

  @doc """
  Tells the caller of an app-owned task that its child opened a request
  (`TurnWriter`'s approvals and questions), since the user is not watching the child
  and the caller is who answers for it: a message to the caller, steering a turn it
  is working on at that turn's next safe point, else starting or queueing one. Its
  questions are the caller's to answer; its approvals are the caller's to decide only
  at full access, and are otherwise passed on to the user. Once per request, and not
  while the caller waits on the task: the wait returns on it, or tells it when it ends.
  """
  def request_opened(child_id, request_id),
    do: tell_request(child_id, request_id, &(&1["status"] not in @terminal))

  # Tells the caller of the task of `child_id` that `wanted` picks of `request_id`.
  defp tell_request(child_id, request_id, wanted) do
    child = stream(child_id)
    request = StreamState.get(child, "runtime-request")[request_id]
    lineage = get_in(StreamState.get(child, "thread"), [child_id, "lineage"]) || %{}
    parent_id = lineage["parentThreadId"]

    with %{"status" => "pending"} <- request,
         "subagent" <- lineage["relationshipToParent"],
         true <- is_binary(parent_id),
         parent = stream(parent_id),
         %{} = thread <- StreamState.get(parent, "thread")[parent_id],
         nil <- thread["archivedAt"] || thread["deletedAt"],
         %{} = task <-
           Enum.find(
             StreamState.list(parent, "subagent"),
             &(&1["origin"] == "app_owned" and &1["childThreadId"] == child_id and wanted.(&1))
           ),
         # A caller waiting on the task hears of it from its wait (`waiting/3`).
         false <- waited?(task["id"]) do
      item =
        Enum.find(
          StreamState.list(child, "turn-item"),
          &(&1["requestId"] == request_id and
              &1["type"] in ["approval_request", "user_input_request"])
        ) || %{}

      notify(request_command(parent_id, task, request, item))
    end

    :ok
  end

  defp request_command(parent_id, task, request, item) do
    key = request_key(task["id"], request)
    question? = request["kind"] == "user_input"

    title =
      String.trim(task["title"] || "") |> then(&if(&1 == "", do: "Delegated task", else: &1))

    %{
      "type" => "message.dispatch",
      "commandId" => "command:delegate-request:" <> key,
      "threadId" => parent_id,
      "messageId" => "message:delegate-request:" <> key,
      "text" => request_text(task, request, item, parent_id),
      "attachments" => [],
      "createdBy" => "system",
      "creationSource" => "server",
      "dispatchMode" => %{"type" => "start_immediately"},
      "notification" => %{
        "source" => %{"kind" => "delegated_task", "taskIds" => [task["id"]]},
        "outcome" => "updated",
        "summary" =>
          if(question?, do: "#{title} asks a question", else: "#{title} waits on an approval"),
        "workerThreadId" => task["childThreadId"],
        "workerTitle" => title,
        "requestId" => request["id"],
        "detail" => cap_result(request_detail(request, item))
      }
    }
  end

  @doc """
  The queued runs of the caller's `state` that would tell it of a child's request nobody
  waits on any more: answered or closed, or its task ended or gone (Upstream #25680). A
  question answered with a message stays open past its child's turn, for the user, but
  the caller has the child's result by then (#3175). The caller's queue drops them as it
  starts, inside its stream, so a child that does not say in time keeps its notice
  rather than holding the stream.
  """
  def stale_notices(state) do
    messages = StreamState.get(state, "message")
    tasks = StreamState.get(state, "subagent")

    notices =
      for run <- StreamState.list(state, "run"),
          run["status"] == "queued",
          %{"notification" => notice} <- [messages[run["userMessageId"]]],
          %{"source" => %{"kind" => "delegated_task", "taskIds" => [task_id]}} <- [notice],
          is_binary(notice["requestId"]) and is_binary(notice["workerThreadId"]),
          do: {run["id"], tasks[task_id], notice["workerThreadId"], notice["requestId"]}

    {ended, open} =
      Enum.split_with(notices, fn {_run, task, _child, _request} ->
        task == nil or task["status"] in @terminal
      end)

    Enum.map(ended, &elem(&1, 0)) ++ answered(open)
  end

  defp answered([]), do: []

  defp answered(notices) do
    timeout = Application.get_env(:hal_c2, :delegation_origin_timeout, 1_000)

    read = fn ->
      for {run_id, _task, child, request_id} <- notices,
          HalC2.Streams.get(child, "runtime-request", request_id)["status"] != "pending",
          do: run_id
    end

    case HalC2.Flows.within_time(read, timeout) do
      run_ids when is_list(run_ids) -> run_ids
      _no_answer -> []
    end
  end

  # Claude asks again under an answered request's id: each ask is its own message.
  defp request_key(task_id, request), do: "#{task_id}:#{request["id"]}:#{request["createdAt"]}"

  defp request_text(task, request, item, parent_id) do
    """
    <delegated_task_request taskId="#{attr(task["id"])}" title="#{attr(task["title"])}" childThreadId="#{attr(task["childThreadId"])}" requestId="#{attr(request["id"])}" kind="#{attr(request["kind"])}">
    #{request_close_safe(request_detail(request, item))}
    </delegated_task_request>
    #{answer_hint(request, task["childThreadId"], parent_id)}
    """
    |> String.trim()
  end

  defp request_detail(%{"kind" => "user_input"}, item) do
    (item["questions"] || [])
    |> Enum.map_join("\n", fn question ->
      options = for option <- question["options"] || [], do: option["label"]

      [question["header"], question["question"]]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(": ")
      |> then(&if(options == [], do: &1, else: "#{&1} (#{Enum.join(options, " / ")})"))
    end)
  end

  defp request_detail(request, item) do
    [item["prompt"] || request["kind"], item["reason"]]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  defp request_close_safe(text),
    do: Regex.replace(~r{</(?=delegated_task_request)}i, text, "&lt;/")

  defp request_run(child_id, request) do
    get_in(StreamState.get(stream(child_id), "node"), [request["nodeId"], "runId"])
  end

  # Only while the task works on and will wake the caller when it ends: not once it
  # ended, while it waits on someone's answer, or when its wake was given up.
  defp put_next(status, %{"status" => "interrupted"}, _blocked),
    do: Map.put(status, "next", @interrupted_next)

  defp put_next(status, task, blocked) do
    if task["status"] not in @terminal and blocked == nil and
         task["completionWake"] != "settled_only" and
         get_in(task, ["completionDelivery", "state"]) != "disposed",
       do: Map.put(status, "next", @running_next),
       else: status
  end

  # A follow-up nothing starts, as its child never got the worktree it works in.
  defp put_stuck(status, task, stuck) do
    if stuck and task["status"] not in @terminal do
      Map.merge(status, %{
        "workState" => "idle",
        "worktreeMissing" => true,
        "next" => @worktree_missing_next
      })
    else
      status
    end
  end

  defp subagent(thread_id, task_id), do: StreamState.get(stream(thread_id), "subagent")[task_id]

  @doc """
  The id of the task of `thread_id` that `ref` names, as `task_status` and `task_cancel`
  take it: the id `delegate_task` returned, that id without its `node:subagent:` prefix,
  or the task's child thread id. An agent whose context was compacted may keep only the
  bare id, or only the worker's thread (hal-c2#2612). `ref` itself when nothing else
  matches, so the lookup answers `task_not_found` as before.
  """
  def task_id(thread_id, ref) when is_binary(ref) do
    tasks = StreamState.get(stream(thread_id), "subagent")

    owned = for {_id, %{"origin" => "app_owned"} = task} <- tasks, do: task

    cond do
      Map.has_key?(tasks, ref) -> ref
      Enum.any?(owned, &(&1["id"] == "node:subagent:" <> ref)) -> "node:subagent:" <> ref
      # A child a follow-up was sent to works on several: the open one, else the latest.
      task = child_task(owned, &(&1["childThreadId"] == ref)) -> task["id"]
      true -> ref
    end
  end

  def task_id(_thread_id, ref), do: ref

  @doc "Waits for the task to end; a timeout leaves it running and returns its state."
  def wait(thread_id, task_id, timeout),
    do: HalC2.Pump.run(__MODULE__, {:wait, thread_id, task_id, timeout})

  @doc false
  def step({:delegate, row, instance, input}, :start),
    do: begin_delegate(row, instance, input)

  def step({:wait, thread_id, task_id, timeout}, :start),
    do: begin_wait(thread_id, task_id, timeout)

  def step(state, event), do: step_wait(state, event)

  @doc false
  def begin_wait(thread_id, task_id, timeout, call \\ nil) do
    enter_wait(thread_id, task_id, timeout, mark_waiting(task_id), call)
  end

  # While a caller waits on a task, the wait tells it of the child's requests and
  # `request_opened/2` sends no message about them. The mark is the waiting process's
  # own, so it goes with a wait that ends or dies; a request still pending when it
  # goes, which the wait did not return, is told then. The mark, like `notify/1`'s
  # lock, is this node's: a child's turn writer runs on the MC that has its caller.
  defp mark_waiting(task_id) do
    Process.whereis(@waits) != nil and match?({:ok, _}, Registry.register(@waits, task_id, nil))
  end

  defp unmark_waiting(thread_id, task_id, marked) do
    if marked and Process.whereis(@waits) != nil, do: Registry.unregister(@waits, task_id)
    tell_unreturned(thread_id, task_id)
  end

  # The requests a wait kept from its caller and did not return, told once it is over:
  # also when the task ended meanwhile, since a question answered with a message
  # outlives the child's turn, unless the task was cancelled. A notice that fails here
  # leaves no receipt and does not take the wait's reply with it.
  defp tell_unreturned(thread_id, task_id) do
    with %{"childThreadId" => child} when is_binary(child) <- subagent(thread_id, task_id) do
      for request <- StreamState.list(stream(child), "runtime-request"),
          request["status"] == "pending",
          do:
            tell_request(
              child,
              request["id"],
              &(&1["id"] == task_id and &1["status"] != "cancelled")
            )
    end
  rescue
    e ->
      Logger.warning(
        "could not tell #{thread_id} of #{task_id}'s requests: #{Exception.message(e)}"
      )
  catch
    kind, reason ->
      Logger.warning(
        "could not tell #{thread_id} of #{task_id}'s requests: #{inspect({kind, reason})}"
      )
  end

  # A wait that answers a provider's tool call is found by it (`cancel_wait/2`).
  defp mark_call(_thread_id, nil, _task_id), do: :ok

  defp mark_call(thread_id, call, task_id) do
    if Process.whereis(@waits) != nil,
      do: Registry.register(@waits, {:call, thread_id, call}, task_id)
  end

  defp unmark_call(_thread_id, nil), do: :ok

  defp unmark_call(thread_id, call) do
    if Process.whereis(@waits) != nil, do: Registry.unregister(@waits, {:call, thread_id, call})
  end

  defp waited?(task_id),
    do: Process.whereis(@waits) != nil and Registry.lookup(@waits, task_id) != []

  # `HalC2.Pump` matches messages by tag, so a wait consumes `:hal_c2_stream` and `:DOWN`
  # messages arriving in the waiting process's mailbox; callers (Bandit MCP connections and
  # dedicated waiter tasks) do not multiplex unrelated stream watches or monitors on it.
  @wait_tags %{hal_c2_stream: true, DOWN: true}

  defp enter_wait(thread_id, task_id, timeout, marked, call) do
    mark_call(thread_id, call, task_id)

    # The child's stream too: a request it stops on ends the wait.
    {child, watched, followed} =
      try do
        child = (subagent(thread_id, task_id) || %{})["childThreadId"] || thread_id
        watched = Enum.uniq([thread_id, child])
        {child, watched, follow_all(watched)}
      catch
        kind, reason ->
          unmark_waiting(thread_id, task_id, marked)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    state = %{
      thread_id: thread_id,
      task_id: task_id,
      child: child,
      watched: watched,
      followed: followed,
      deadline: System.monotonic_time(:millisecond) + timeout,
      marked: marked,
      call: call
    }

    try do
      advance_wait(state)
    catch
      kind, reason ->
        cleanup_wait(state)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  # A wait hears of a change from the stream's own events, not a timer (hal-c2#515). A
  # stream server that stops takes its subscription with it, so its monitor says when
  # to follow its next one.
  defp follow(stream_id) do
    ref = stream_id |> HalC2.Streams.ensure() |> Process.monitor()

    try do
      :ok = HalC2.Streams.watch(stream_id, self())
      {ref, stream_id}
    catch
      kind, reason ->
        Process.demonitor(ref, [:flush])
        safe_unsubscribe(stream_id)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp follow_all(stream_ids), do: follow_all(stream_ids, %{})

  defp follow_all([], followed), do: followed

  defp follow_all([stream_id | rest], followed) do
    {ref, ^stream_id} =
      try do
        follow(stream_id)
      catch
        kind, reason ->
          cleanup_followed(followed)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    follow_all(rest, Map.put(followed, ref, stream_id))
  end

  defp cleanup_followed(followed) do
    for {ref, stream_id} <- followed do
      Process.demonitor(ref, [:flush])
      safe_unsubscribe(stream_id)
    end
  end

  defp safe_unsubscribe(stream_id) do
    if Process.whereis(HalC2.Streams.Registry) != nil do
      HalC2.Streams.Server.unsubscribe(stream_id, self())
    end
  end

  @doc false
  def step_wait(state, event) do
    next_state =
      try do
        case event do
          {:message, {:DOWN, ref, :process, _, _}} when is_map_key(state.followed, ref) ->
            {stream_id, followed} = Map.pop(state.followed, ref)
            {new_ref, ^stream_id} = follow(stream_id)
            %{state | followed: Map.put(followed, new_ref, stream_id)}

          _ ->
            state
        end
      catch
        kind, reason ->
          cleanup_wait(state)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    try do
      advance_wait(next_state)
    catch
      kind, reason ->
        cleanup_wait(next_state)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp advance_wait(state) do
    # A wait begun before a release upgrade has no call.
    case waited(state.thread_id, state.task_id, state.deadline, state[:call]) do
      {:wait, left} ->
        hook(:waiting, state.task_id)
        {:receive, @wait_tags, left, state}

      result ->
        cleanup_wait(state)
        {:done, result}
    end
  end

  defp cleanup_wait(state) do
    for {ref, _} <- state.followed, do: Process.demonitor(ref, [:flush])
    for id <- state.watched, do: safe_unsubscribe(id)
    unmark_call(state.thread_id, state[:call])
    unmark_waiting(state.thread_id, state.task_id, state.marked)
  end

  # What a wait returns now, or `{:wait, left}` while it waits on. A wait that no
  # longer holds its caller's turn (`wait_held?/2`) returns at once: its task wakes the
  # caller with a message, so the wait leaves the result out rather than hand it over
  # twice.
  defp waited(thread_id, task_id, deadline, call) do
    task = status(thread_id, task_id)
    left = deadline - System.monotonic_time(:millisecond)
    raw = subagent(thread_id, task_id) || %{}

    lost? =
      raw["completionWake"] == "settled_only" and not wait_held?(stream(thread_id), raw)

    cond do
      cancelled?(raw, call) ->
        {:ok, by_message(task)}

      task["status"] in @terminal ->
        {:ok, handed_over(thread_id, task, call)}

      lost? ->
        hook(:expiring, task_id)

        case expire(thread_id, task_id) do
          :ended ->
            waited(thread_id, task_id, deadline, call)

          :expired ->
            {reply, request} = given_up(thread_id, task_id, :expired, call)
            {:ok, told_by_wait(thread_id, task_id, request, Map.put(reply, "waitEnded", true))}
        end

      # The child waits on an answer, which may never come while the caller waits too:
      # the wait returns with the request, and the task's end wakes the caller.
      task["pendingRequest"] != nil ->
        hook(:expiring, task_id)
        {reply, request} = given_up(thread_id, task_id, expire(thread_id, task_id), call)
        {:ok, told_by_wait(thread_id, task_id, request, reply)}

      left <= 0 ->
        hook(:expiring, task_id)
        expired = expire(thread_id, task_id)
        {reply, request} = given_up(thread_id, task_id, expired, call)
        reply = if expired == :expired, do: Map.put(reply, "waitTimedOut", true), else: reply
        {:ok, told_by_wait(thread_id, task_id, request, reply)}

      true ->
        {:wait, left}
    end
  end

  # What a wait answers once `expire/2` decided: a task that ended first was
  # acknowledged to the wait, which hands over its result. One that ends after the wait
  # gave it up (`:expired`) wakes the caller with its result, so the answer leaves the
  # result out rather than hand it over twice.
  defp given_up(thread_id, task_id, :expired, _call) do
    hook(:expired, task_id)
    {reply, request} = snapshot(thread_id, task_id)
    if reply["status"] in @terminal, do: {by_message(reply), request}, else: {reply, request}
  end

  defp given_up(thread_id, task_id, :ended, call) do
    {reply, request} = snapshot(thread_id, task_id)
    {handed_over(thread_id, reply, call), request}
  end

  # An ended `task`'s status as a wait answers with it. The end was only promised to the
  # wait (`plan_wake/5`): here, in one step, the wait takes the result, or finds the
  # caller's turn moved on since and wakes the caller with it instead (hal-c2#3174). The
  # tool call that took it is kept with it, for the provider to cancel (`cancel_wait/2`).
  defp handed_over(thread_id, task, call) do
    taken =
      deliver(thread_id, task["taskId"], fn state, current ->
        lost? = current["completionWake"] == "settled_only" and not wait_held?(state, current)
        delivery = current["completionDelivery"] || %{}

        cond do
          cancelled?(current, call) ->
            {[], :message}

          delivery["promised"] == true and lost? ->
            {:wake, :message}

          delivery["promised"] == true ->
            taken = %{delivery("acknowledged") | "observedByRunId" => current["runId"]}
            {delivery_change(state, current, Map.put(taken, "call", call)), :result}

          lost? and delivery["state"] != "acknowledged" ->
            {[], :message}

          true ->
            {[], :result}
        end
      end)

    if taken == :message, do: by_message(task), else: task
  end

  @doc """
  The provider cancelled the tool call `call` of `thread_id` (`notifications/cancelled`):
  its wait ends, and the task wakes the caller instead, now if it ended already. That holds
  for a result the call took too, as a provider cancels only a call it has no answer to.
  """
  def cancel_wait(thread_id, call) do
    waiting =
      if Process.whereis(@waits) != nil,
        do: for({_, id} <- Registry.lookup(@waits, {:call, thread_id, call}), do: id),
        else: []

    taken =
      for task <- StreamState.list(stream(thread_id), "subagent"),
          get_in(task, ["completionDelivery", "call"]) == call,
          do: task["id"]

    for task_id <- Enum.uniq(waiting ++ taken),
        expire(thread_id, task_id, %{"cancelledCall" => call}) == :ended do
      deliver(thread_id, task_id, fn _state, current ->
        case current["completionDelivery"] do
          %{"state" => "acknowledged", "call" => ^call} -> {:wake, :ok}
          %{"state" => "acknowledged", "promised" => true} -> {:wake, :ok}
          _ -> {[], :ok}
        end
      end)
    end

    :ok
  end

  defp cancelled?(task, call), do: call != nil and task["cancelledCall"] == call

  # The request a wait's `reply` returns to its caller, whichever way the wait ended:
  # its notice is marked sent before the wait is over, so `request_opened/2` sends
  # none after it either. One told before the wait began stays told. `request` is the
  # one `reply` was read with, so a request reopened since is not the one marked.
  defp told_by_wait(thread_id, task_id, %{} = request, reply) do
    command_id = "command:delegate-request:" <> request_key(task_id, request)
    receipt = JSON.encode!(%{"ok" => %{"toldByWait" => true}, "threadId" => thread_id})

    # Under `notify/1`'s lock, so the two never both tell of the request.
    :global.trans(
      {{__MODULE__, command_id}, self()},
      fn ->
        if HalC2.Store.meta(HalC2.Store.path(), "command-receipt:" <> command_id) == nil,
          do: HalC2.Store.put_meta("command-receipt:" <> command_id, receipt)
      end,
      [node()]
    )

    reply
  end

  defp told_by_wait(_thread_id, _task_id, nil, reply), do: reply

  # The wait is over: a child that ends from now on wakes the caller. A task that ended
  # meanwhile was acknowledged to this wait, so it is answered with that end instead;
  # `finished/3` and this decide in transactions of the same thread, one after the other.
  # `noted` is kept with the task either way.
  defp expire(thread_id, task_id, noted \\ %{}) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      ended? = (StreamState.get(state, "subagent")[task_id] || %{})["status"] in @terminal
      wanted = if ended?, do: noted, else: Map.put(noted, "completionWake", "always")

      # A task an earlier wait gave up on already wakes its caller: nothing changes.
      change =
        Orchestration.upsert(state, "subagent", task_id, fn task ->
          if Map.take(task, Map.keys(wanted)) != wanted,
            do: task |> Map.merge(wanted) |> Map.put("updatedAt", Entities.now())
        end)

      {List.wrap(change), if(ended?, do: :ended, else: :expired)}
    end)
  end

  # The child's last answer for `task` in a run that was not rolled back: a turn that only
  # handled a monitor update or a background task's end without a word does not replace
  # it. A follow-up's answer is from the run its message started on: the answers before
  # were the earlier task's, which the caller has.
  defp answer(child, task) do
    runs = StreamState.list(child, "run")

    since =
      case task["followUpMessageId"] do
        nil -> 0
        _ -> with %{} = run <- follow_up_run_of(child, task), do: run["ordinal"] || 0
      end

    kept =
      for run <- runs,
          run["status"] != "rolled_back",
          since != nil and (run["ordinal"] || 0) >= since,
          into: MapSet.new(),
          do: run["id"]

    # Older runs' messages too: the latest runs may have said nothing.
    child
    |> StreamState.all("message")
    |> Enum.filter(
      &(&1["role"] == "assistant" and MapSet.member?(kept, &1["runId"]) and
          String.trim(&1["text"] || "") != "")
    )
    |> List.last(%{})
    |> Map.get("text")
  end

  # Why a child that never started ended: its worktree could not be prepared, or the
  # preparation was cancelled. Nil for any other run, a queued one cancelled included.
  defp preparation_failure(child, %{"id" => run_id}) do
    case {StreamState.fetch(
            child,
            "turn-item",
            "turn-item:workspace-preparation-failure:#{run_id}"
          ), StreamState.fetch(child, "turn-item", "turn-item:workspace-preparation:#{run_id}")} do
      {%{"failure" => %{"message" => message}}, _} -> "Workspace preparation failed: #{message}"
      {_, %{"status" => "cancelled"}} -> "Workspace preparation was cancelled."
      _ -> nil
    end
  end

  defp preparation_failure(_child, _run), do: nil

  # What a task's result is, however its end reaches the caller: read from the child's
  # stream as one, its older runs' messages included (`HalC2.Streams.read/2`).
  defp result_for(child_id, task, run, status) do
    HalC2.Streams.read(child_id, fn child ->
      answer = answer(child, task)

      (preparation_failure(child, run) ||
         with_last_word(failure_text(child, run, status), answer) || answer ||
         no_answer_text(status))
      |> with_model_ran(task["model"], applied_model(child, run))
    end)
  end

  # The model the provider reported running the task's run on (`AppliedModel`).
  defp applied_model(child, %{"id" => run_id}),
    do: (StreamState.get(child, "run")[run_id] || %{})["appliedModel"]

  defp applied_model(_child, _run), do: nil

  # A result from another model than the one asked for says so first, so the caller
  # does not report an Opus review Sonnet did (upstream #27753). A dated name is its
  # model's (`AppliedModel.same?/2`).
  defp with_model_ran(result, requested, ran)
       when is_binary(result) and is_binary(requested) and is_binary(ran) do
    if AppliedModel.same?(requested, ran),
      do: result,
      else: "Requested model #{requested}; the provider reported running #{ran}.\n\n#{result}"
  end

  defp with_model_ran(result, _requested, _ran), do: result

  # Whether a task's result is made of one of `answers`: the answer itself, or with what
  # `result_for/4` and `with_pull_requests/5` put around it.
  defp holds?(nil, _answers), do: false

  defp holds?(result, answers) do
    [body | _] = String.split(result, "\n\n" <> @handed_pull_requests, parts: 2)

    body =
      String.replace(body, ~r/\ARequested model .*; the provider reported running .*\.\n\n/, "")

    Enum.any?(answers, &(body == &1 or String.ends_with?(body, "\n\n" <> @last_word <> &1)))
  end

  # A failure leads, and the child's last answer before it follows: a report the child
  # wrote before its run failed still reaches the caller (upstream #34915).
  defp with_last_word(nil, _answer), do: nil
  defp with_last_word(failure, nil), do: failure

  defp with_last_word(failure, answer), do: "#{failure}\n\n#{@last_word}#{answer}"

  # A failed run's own word on why: its latest error item, which comes before any
  # answer it gave before failing (upstream `subagentResultForRun`).
  defp failure_text(_child, run, status) when status != "failed" or run == nil, do: nil

  defp failure_text(child, %{"id" => run_id} = run, "failed") do
    error_item_text(child, run_id) || run_failure(child, run)
  end

  defp failure_text(_child, _run, _status), do: nil

  # What the run recorded when it ended without an error item: an adapter that ends a
  # run with a plain-text failure leaves it on the run (`TurnWriter`), not on the provider
  # session, whose `lastError` outlives the run and may be an earlier run's.
  defp run_failure(child, %{"id" => run_id}) do
    case (StreamState.get(child, "run")[run_id] || %{})["failure"] do
      message when is_binary(message) and message != "" -> message
      _ -> nil
    end
  end

  defp error_item_text(child, run_id) do
    child
    |> StreamState.run_rows([run_id])
    |> Enum.flat_map(fn
      {"turn-item", _, %{"type" => "error"} = item} -> [item]
      _ -> []
    end)
    |> Enum.sort_by(&(&1["ordinal"] || 0))
    |> List.last(%{})
    |> Map.get("failure")
    |> case do
      %{"class" => "usage_limit", "message" => message} = failure
      when is_binary(message) and message != "" ->
        limit_text(message, failure["resetAt"])

      %{"message" => message} when is_binary(message) and message != "" ->
        message

      message when is_binary(message) and message != "" ->
        message

      _ ->
        nil
    end
  end

  # A usage limit reads as one, with when it resets when the provider said, so the
  # caller does not retry work that cannot start before then (hal-c2/hal-c2#2909).
  defp limit_text(message, reset) when is_binary(reset) and reset != "",
    do: "Usage limit reached: #{message} (resets at #{reset})"

  defp limit_text(message, _reset), do: "Usage limit reached: #{message}"

  # What the result says when the child left no answer and no failure of its own.
  # A failed or cancelled child keeps no result: its wake says "(no answer)".
  defp no_answer_text("completed"), do: "Child task completed without an assistant result."
  defp no_answer_text("interrupted"), do: "Child task ended with status interrupted."
  defp no_answer_text(_status), do: nil

  defp idle?(state), do: not Enum.any?(StreamState.list(state, "run"), &(&1["status"] in @active))

  # Whether a wait on `task` still holds its caller's turn: the run that started it is
  # working and nobody has written into it since the task began. A steer can cancel the
  # tool call the wait answers (Claude does, Upstream #27387) and a steer that restarts
  # the turn, or the run ending, leaves the wait nobody to answer; the task then wakes
  # its caller with a message instead. A task no run delegated has no turn to lose.
  defp wait_held?(state, task) do
    run = StreamState.get(state, "run")[task["runId"]]
    since = StreamState.created(state, "subagent", task["id"]) || 0

    task["runId"] == nil or
      (run != nil and run["status"] in @active and
         not Enum.any?(StreamState.get(state, "message"), fn {id, message} ->
           message["runId"] == run["id"] and id != run["userMessageId"] and
             message["role"] == "user" and message["createdBy"] != "system" and
             (StreamState.created(state, "message", id) || 0) > since
         end))
  end

  # A finished task's status for a wait that no longer holds its caller's turn: the
  # result went to the caller as a message.
  defp by_message(task) do
    task
    |> Map.drop(["summary", "latestAnswer"])
    |> Map.merge(%{"waitEnded" => true, "next" => @by_message_next})
  end

  # A role frames the child's prompt; "general" and no role leave the task as given.
  defp framed(%{"task" => task, "role" => role}) when role not in [nil, "general"],
    do: "Act as the #{role} sub-agent for this task.\n\n#{task}"

  defp framed(%{"task" => task}), do: task

  # The task id a request key names, so repeating a delegation with the same
  # `clientRequestId` finds the task it started instead of starting another.
  defp request_task_id(_parent_id, key) when not is_binary(key) or key == "", do: nil

  defp request_task_id(parent_id, key) do
    digest =
      :crypto.hash(:sha256, "delegate_task\0#{parent_id}\0#{key}")
      |> Base.encode16(case: :lower)
      |> binary_part(0, 32)

    "node:subagent:" <>
      Enum.join(
        [
          binary_part(digest, 0, 8),
          binary_part(digest, 8, 4),
          binary_part(digest, 12, 4),
          binary_part(digest, 16, 4),
          binary_part(digest, 20, 12)
        ],
        "-"
      )
  end

  defp repeated(parent, thread, instance, input) do
    case request_task_id(thread["id"], input["clientRequestId"]) do
      nil ->
        :new

      task_id ->
        if StreamState.get(parent, "subagent")[task_id] do
          if input["mode"] == "wait",
            do: {:wait, thread["id"], task_id, delegate_wait_limit(input["timeoutMs"], instance)},
            else: {:ok, status(thread["id"], task_id)}
        else
          :new
        end
    end
  end

  defp target(%{"modelSelection" => %{"options" => [_ | _]} = selection}, nil),
    do:
      {:ok,
       Map.put(selection, "options", model_options(HalC2.Environment.providers(), selection))}

  defp target(thread, nil), do: {:ok, thread["modelSelection"]}

  defp target(thread, target) do
    inherited = thread["modelSelection"] || %{}

    providers =
      HalC2.Environment.providers_for_targets(
        thread["projectId"],
        [target],
        inherited["instanceId"]
      )

    driver = target["driverKind"]

    with {:ok, instance} <-
           resolve_instance(providers, inherited, target["providerInstanceId"], driver),
         %{} = provider <-
           Enum.find(providers, &(&1["instanceId"] == instance)) ||
             {:error, "provider_unavailable", "Provider instance #{instance} is not registered."},
         :ok <- driver_matches(provider, instance, driver),
         :ok <- runnable(provider, instance) do
      models = provider["models"] || []

      model =
        target["model"] ||
          if(instance == inherited["instanceId"],
            do: inherited["model"],
            else: Enum.find(models, %{}, & &1["isDefault"])["slug"]
          )

      options =
        case target["options"] do
          %{} = map -> for {id, value} <- map, do: %{"id" => id, "value" => value}
          list when is_list(list) -> list
          _ -> nil
        end

      options = options && saved_options(options, models, model)

      with :ok <- model_advertised(models, instance, target["model"]),
           :ok <- options_valid(models, instance, model, options) do
        options =
          if instance == inherited["instanceId"] and model == inherited["model"],
            do: merge_options(model_options(providers, inherited), options),
            else: options

        {:ok,
         %{"instanceId" => instance, "model" => model}
         |> then(&if(options, do: Map.put(&1, "options", options), else: &1))}
      end
    end
  end

  # An instance named outright, else one of the named kind: the caller's own when it
  # can run, else another healthy one of that kind.
  defp resolve_instance(_providers, _inherited, instance, _driver) when is_binary(instance),
    do: {:ok, instance}

  defp resolve_instance(providers, inherited, _instance, driver) when is_binary(driver) do
    healthy =
      providers
      |> Enum.filter(&(&1["driver"] == driver))
      |> Enum.filter(&healthy?/1)

    case Enum.find(healthy, &(&1["instanceId"] == inherited["instanceId"])) || List.first(healthy) do
      %{"instanceId" => instance} ->
        {:ok, instance}

      nil ->
        {:error, "provider_unavailable",
         "No available V2 provider instance for driver #{driver}."}
    end
  end

  defp resolve_instance(_providers, inherited, _instance, _driver),
    do: {:ok, inherited["instanceId"]}

  defp driver_matches(provider, instance, driver) when is_binary(driver) do
    if provider["driver"] == driver,
      do: :ok,
      else:
        {:error, "invalid_request",
         "Provider instance #{instance} uses driver #{provider["driver"]}, not #{driver}."}
  end

  defp driver_matches(_provider, _instance, _driver), do: :ok

  defp healthy?(provider) do
    provider["enabled"] != false and provider["installed"] != false and
      provider["status"] not in ["error", "disabled"] and
      get_in(provider, ["auth", "status"]) != "unauthenticated"
  end

  # A switched-off provider says only that: its project's reason where the project
  # turned it off, else that the instance is disabled.
  defp runnable(%{"enabled" => false} = provider, instance) do
    {:error, "provider_unavailable",
     "Provider #{instance} cannot run a child task: #{HalC2.Settings.disabled_reason(provider)}"}
  end

  defp runnable(provider, instance) do
    problems =
      [
        provider["installed"] == false && "Provider executable is not installed.",
        provider["status"] in ["error", "disabled"] &&
          (provider["message"] || "Provider status is #{provider["status"]}."),
        get_in(provider, ["auth", "status"]) == "unauthenticated" &&
          "Provider is not authenticated."
      ]
      |> Enum.filter(&is_binary/1)

    if problems == [],
      do: :ok,
      else:
        {:error, "provider_unavailable",
         "Provider #{instance} cannot run a child task: #{Enum.join(problems, " ")}"}
  end

  @listed_models 8

  @doc """
  `:ok` when `instance` advertises `requested` among `models`, by its slug or an alias
  (Claude Code lists `opus` for `claude-opus-5-5`), or lists no models at all. Otherwise
  the refusal delegate_task and create_threads give, saying what to retry with (upstream
  #31905): the advertised models with the same last `/` segment, or else up to eight,
  current ones first, and how to find the rest.
  """
  def model_advertised(models, instance, requested) when is_binary(requested) do
    if models == [] or Enum.any?(models, &(requested in [&1["slug"] | &1["aliases"] || []])),
      do: :ok,
      else:
        {:error, "model_unavailable",
         "Model #{requested} is not advertised by provider #{instance}. " <>
           retry_with(requested, models)}
  end

  def model_advertised(_models, _instance, _requested), do: :ok

  defp retry_with(model, models) do
    tail = &(&1 |> String.split("/") |> List.last() |> String.downcase())
    # Current models first, the order otherwise the provider's.
    slugs =
      for %{"slug" => slug} when is_binary(slug) <-
            Enum.sort_by(models, &(&1["isLegacy"] == true)),
          do: slug

    case Enum.filter(slugs, &(tail.(&1) == tail.(model))) do
      [] ->
        listed = Enum.take(slugs, @listed_models)
        more = length(slugs) - length(listed)

        "Advertised models: #{Enum.join(listed, ", ")}" <>
          if(more > 0,
            do: " and #{more} more; orchestrator_capabilities with a query finds them.",
            else: "."
          )

      close ->
        "Did you mean #{Enum.join(close, " or ")}?"
    end
  end

  # The requested options against the model's descriptors (upstream
  # `invalidOptionSelections`): duplicates always fail; without descriptors the
  # rest is the provider's to judge.
  @doc """
  The options of `selection` its model has, by the model's option descriptors among
  `providers`: an option stored for an earlier model, or off by default, is not the
  caller's to pass on. All of them when the model lists no descriptors; nil for none.
  """
  def model_options(providers, %{"options" => [_ | _] = options} = selection) do
    descriptors =
      Enum.find_value(providers, fn provider ->
        provider["instanceId"] == selection["instanceId"] &&
          Enum.find_value(
            provider["models"] || [],
            &(&1["slug"] == selection["model"] &&
                get_in(&1, ["capabilities", "optionDescriptors"]))
          )
      end)

    case descriptors do
      [_ | _] ->
        ids = MapSet.new(descriptors, & &1["id"])

        options
        |> HalC2.Claude.Provider.saved_options(descriptors)
        |> Enum.filter(&MapSet.member?(ids, &1["id"]))

      _ ->
        options
    end
  end

  def model_options(_providers, _selection), do: nil

  # On the caller's own model the task's options go over the caller's, so naming the
  # effort keeps fast mode; an empty list clears them.
  defp merge_options(inherited, options) when inherited in [nil, []] or options == [],
    do: options

  defp merge_options(inherited, nil), do: inherited

  defp merge_options(inherited, options) do
    named = MapSet.new(options, & &1["id"])
    Enum.reject(inherited, &MapSet.member?(named, &1["id"])) ++ options
  end

  # Agents still name the effort "ultracode", which is now a switch beside the effort.
  defp saved_options(options, models, model),
    do: HalC2.Claude.Provider.saved_options(options, descriptors(models, model))

  defp descriptors(models, model) do
    models
    |> Enum.find(&(&1["slug"] == model))
    |> get_in([Access.key("capabilities", %{}), "optionDescriptors"])
  end

  defp options_valid(_models, _instance, _model, nil), do: :ok

  defp options_valid(models, instance, model, options) do
    descriptors = descriptors(models, model)

    problems =
      options
      |> Enum.reduce({MapSet.new(), []}, fn
        %{"id" => id} = option, {seen, problems} ->
          cond do
            MapSet.member?(seen, id) ->
              {seen, problems ++ ["Option #{id} was specified more than once."]}

            descriptors == nil ->
              {MapSet.put(seen, id), problems}

            true ->
              {MapSet.put(seen, id), problems ++ option_problem(descriptors, option)}
          end

        _other, acc ->
          acc
      end)
      |> elem(1)

    if problems == [],
      do: :ok,
      else:
        {:error, "invalid_request",
         "Model #{model} on provider #{instance} rejected options: #{Enum.join(problems, " ")}"}
  end

  defp option_problem(descriptors, %{"id" => id, "value" => value}) do
    case Enum.find(descriptors, &(&1["id"] == id)) do
      nil ->
        known = descriptors |> Enum.map(& &1["id"]) |> Enum.join(", ")
        ["Unknown option #{id}; supported options: #{if known == "", do: "none", else: known}."]

      %{"type" => "boolean"} when not is_boolean(value) ->
        ["Option #{id} expects a boolean value."]

      %{"type" => "select", "options" => choices} ->
        if Enum.any?(choices, &(&1["id"] == value)),
          do: [],
          else: [
            "Option #{id} must be one of: #{choices |> Enum.map(& &1["id"]) |> Enum.join(", ")}."
          ]

      _ ->
        []
    end
  end

  # Inheriting never escalates, and a parent without a mode leaves the child its default.
  defp mode(parent, requested, _kind) when requested in [nil, "inherit"], do: {:ok, parent}

  defp mode(parent, requested, :runtime) do
    if Map.get(@runtime_ranks, requested, 3) > Map.get(@runtime_ranks, parent, 3),
      do:
        {:error, "runtime_mode_escalation_denied",
         "Child runtime mode #{requested} is broader than parent mode #{parent}."},
      else: {:ok, requested}
  end

  defp mode(parent, requested, :interaction) do
    if parent == "plan" and requested != "plan",
      do:
        {:error, "interaction_mode_escalation_denied",
         "Child interaction mode #{requested} is broader than parent mode plan."},
      else: {:ok, requested}
  end

  # What `workspace` asks for, as `{kind, launch strategy}`. Omitted, the child works
  # where the caller does. Anything else makes or points at a checkout, so it needs
  # the caller `hal_c2_thread_launch` needs, and is refused here, before anything is
  # created: a task never falls back to the caller's checkout.
  defp resolve_workspace(thread, nil), do: {:ok, {"inherited", workspace(thread)}}
  defp resolve_workspace(thread, %{"type" => "inherit"}), do: resolve_workspace(thread, nil)

  defp resolve_workspace(thread, %{"type" => type} = asked) do
    root = project_root(thread)

    cond do
      type == "existing_worktree" and is_binary(asked["worktreePath"]) and
          asked["worktreePath"] == thread["worktreePath"] ->
        resolve_workspace(thread, nil)

      # A caller already in the project root is asking for its own checkout.
      type == "root" and is_nil(thread["worktreePath"]) ->
        resolve_workspace(thread, nil)

      thread["runtimeMode"] != "full-access" or thread["interactionMode"] != "default" ->
        {:error, "workspace_escalation_denied",
         "A task's own workspace needs a full-access/default calling thread."}

      is_nil(root) ->
        invalid("The project is not on this MC.")

      type == "root" ->
        {:ok, {"root", %{"type" => "root"}}}

      type == "worktree" and outside?(thread["worktreePath"], root) ->
        {:error, "workspace_outside_project",
         "This thread works in #{thread["worktreePath"]}, which is not a checkout of the " <>
           "project's repository, so no worktree can be made from it. Leave workspace out " <>
           "to share the caller's checkout."}

      type == "worktree" ->
        new_worktree(thread, root, asked)

      type == "existing_worktree" ->
        existing_worktree(thread, root, asked)

      true ->
        invalid("Unknown workspace type #{inspect(type)}.")
    end
  end

  defp resolve_workspace(_thread, _asked), do: invalid("workspace needs a type.")

  defp invalid(message), do: {:error, "workspace_invalid", message}

  defp project_root(thread) do
    case HalC2.Shell.row(node(), thread["projectId"]) do
      {"project", %{"workspaceRoot" => root}} when is_binary(root) -> root
      _ -> nil
    end
  end

  # A new worktree from `baseRef` (default: where the caller is, so its local commits
  # are in it) on `branch`, which must not exist yet.
  defp new_worktree(thread, root, asked) do
    from_origin = asked["startFromOrigin"] == true
    base = asked["baseRef"] || caller_ref(thread, root)
    branch = asked["branch"]

    cond do
      not is_binary(base) or not ref?(root, base, from_origin) ->
        invalid("The base ref #{inspect(base)} does not exist.")

      is_binary(branch) and not valid_branch?(root, branch) ->
        invalid("#{inspect(branch)} is not a usable branch name.")

      is_binary(branch) and
          (ref?(root, "refs/heads/" <> branch, false) or worktree_exists?(root, branch)) ->
        invalid("The branch #{branch} already exists.")

      other = is_binary(branch) && HalC2.Git.branch_in_the_way(root, branch) ->
        invalid("Git cannot make the branch #{branch} beside the branch #{other}.")

      true ->
        strategy = %{
          "type" => "worktree",
          "baseRef" => base,
          "branch" => branch,
          "startFromOrigin" => from_origin
        }

        case HalC2.WorktreeSetup.check_remote_base(root, strategy) do
          :ok -> {:ok, {"worktree", strategy}}
          {:error, message} -> invalid(message)
        end
    end
  end

  defp worktree_exists?(root, branch) do
    case HalC2.Vcs.worktree_path(root, branch) do
      {:ok, path} -> File.exists?(path)
      {:error, _} -> false
    end
  end

  @doc """
  Whether a thread of the project can be made to work in `path`, else why not in words.
  `path` is absolute, and either a thread of the project on this MC already works there
  (a clone a plugin made, or a worktree that is gone and made again before the turn) or
  it is a checkout of the project at `root`: `root` itself or a folder sharing its git
  directory, so a symlink or a trailing slash reads as the folder it names.
  """
  @spec check_checkout(term, String.t(), String.t()) :: :ok | {:error, String.t()}
  def check_checkout(path, project_id, root) do
    cond do
      not is_binary(path) or Path.type(path) != :absolute ->
        {:error, "worktreePath must be an absolute path."}

      # The rows this MC holds, before any git command.
      worked_in?(project_id, path) ->
        :ok

      not File.dir?(path) or not same_repository?(path, root) ->
        {:error, "#{path} is not a checkout of this project."}

      true ->
        :ok
    end
  end

  defp worked_in?(project_id, path) do
    path = Path.expand(path)

    HalC2.Shell.query(mc: :local, kind: "thread", where: %{"projectId" => project_id})
    |> Enum.any?(fn {_key, {_kind, row}} ->
      row["deletedAt"] == nil and is_binary(row["worktreePath"]) and
        Path.expand(row["worktreePath"]) == path
    end)
  end

  # A project that is no repository still has its own folder.
  defp same_repository?(path, root) do
    Path.expand(path) == Path.expand(root) or
      ((dir = common_dir(path)) != nil and dir == common_dir(root))
  end

  defp existing_worktree(thread, root, %{"worktreePath" => path} = asked) do
    checked = check_checkout(path, thread["projectId"], root)

    cond do
      checked != :ok ->
        invalid(elem(checked, 1))

      holder = holder(thread["id"], path) ->
        {:error, "worktree_in_use",
         "Task #{holder} still works in #{path}. Wait for it or cancel it first, or give " <>
           "this task its own worktree."}

      true ->
        branch = asked["branch"] || HalC2.Git.current_branch(path)

        {:ok,
         {"existing_worktree",
          %{"type" => "existing_worktree", "worktreePath" => path, "branch" => branch}}}
    end
  end

  # The caller's task whose child works in `path` and has not stopped: its task has not
  # ended, or its child still has a run or owed work. Two agents in one checkout undo
  # each other's changes (hal-c2#896). Only tasks with a checkout of their own are read;
  # one that shares the caller's works where the caller does.
  defp holder(parent_id, path) do
    parent_id
    |> stream()
    |> StreamState.list("subagent")
    |> Enum.find_value(fn task ->
      with kind when kind in ["worktree", "existing_worktree"] <- task["workspace"],
           child_id when is_binary(child_id) <- task["childThreadId"],
           child = stream(child_id),
           %{"worktreePath" => ^path} <- StreamState.get(child, "thread")[child_id],
           true <- task["status"] not in @terminal or not quiet?(child) do
        task["id"]
      else
        _ -> nil
      end
    end)
  end

  # The caller's live branch, or its commit when detached. Read from the checkout
  # before `thread["branch"]`: a thread's recorded branch goes stale when the
  # checkout switches branches (hal-c2/hal-c2#2168).
  defp caller_ref(thread, root) do
    cwd = thread["worktreePath"] || root
    HalC2.Git.current_branch(cwd) || head_sha(cwd) || thread["branch"]
  end

  defp head_sha(cwd) do
    case HalC2.Git.ok(cwd, ~w(rev-parse HEAD)) do
      {:ok, sha} -> String.trim(sha)
      _ -> nil
    end
  end

  defp ref?(root, ref, from_origin) do
    Enum.any?(if(from_origin, do: [ref, "origin/" <> ref], else: [ref]), fn candidate ->
      match?(
        {:ok, _},
        HalC2.Git.ok(root, [
          "rev-parse",
          "--verify",
          "--quiet",
          "--end-of-options",
          candidate <> "^{commit}"
        ])
      )
    end)
  end

  defp valid_branch?(root, branch),
    do: match?({:ok, _}, HalC2.Git.ok(root, ["check-ref-format", "--branch", branch]))

  # Two checkouts of one repository share a common git dir.
  # A caller's checkout that is there and is not of the project's repository.
  defp outside?(cwd, root),
    do: is_binary(cwd) and File.dir?(cwd) and common_dir(cwd) != common_dir(root)

  defp common_dir(cwd) do
    case HalC2.Git.ok(cwd, ["rev-parse", "--path-format=absolute", "--git-common-dir"]) do
      {:ok, dir} -> HalC2.Git.path(dir)
      _ -> nil
    end
  end

  # The child works where the parent does.
  defp workspace(%{"worktreePath" => path} = thread) when is_binary(path) do
    branch =
      if File.dir?(path) and head_sha(path) != nil,
        do: HalC2.Git.current_branch(path),
        else: thread["branch"]

    %{"type" => "existing_worktree", "worktreePath" => path, "branch" => branch}
  end

  defp workspace(_thread), do: %{"type" => "root"}

  # The task is the child's whole first message, so a call without one (an agent that
  # called it `prompt`, say) is refused where the agent can read why. Otherwise the child
  # starts on an empty message and answers that it came through empty.
  defp task_given(task) do
    if is_binary(task) and String.trim(task) != "",
      do: :ok,
      else:
        {:error, "invalid_task",
         "Delegated tasks need a `task`: the full prompt for the child, as a non-empty string."}
  end

  defp not_active,
    do:
      {:error, "parent_not_active",
       "Delegated tasks require an active run owned by this MCP provider session."}

  defp stream(thread_id), do: HalC2.Streams.state(thread_id)

  defp number(value, _default) when is_number(value), do: round(value)
  defp number(_value, default), do: default

  # Tests pause or break a task at a stage: `{module, function, args}`, called with the
  # stage and the thread or task id.
  defp hook(stage, id) do
    case Application.get_env(:hal_c2, :delegation_hook) do
      {m, f, a} -> apply(m, f, a ++ [stage, id])
      nil -> :ok
    end
  end

  # The orchestrator's own reason, as a client would show it (upstream #36083).
  defp refusal(%{"message" => message}) when is_binary(message), do: message
  defp refusal(reason) when is_binary(reason), do: reason
  defp refusal(other), do: inspect(other)
end
