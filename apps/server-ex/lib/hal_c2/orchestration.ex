defmodule HalC2.Orchestration do
  @moduledoc """
  Client commands on this MC's threads: start a thread, send a message, answer
  an approval, and interrupt a run, for threads whose provider is Codex, Claude, or an
  ACP agent such as OpenCode;
  plus the diffs of their checkpoints.

  A message sent while a run is active steers it when its provider can take the
  message mid-turn (`steer/3`), or is queued: its run waits as `queued` with a queue
  position and starts when the thread is next idle (`start_next/1`). "restart"
  interrupts the running turn and puts the message first.

  Each command is decided inside the thread's stream process (`HalC2.Streams.transact/3`),
  so reading the thread and writing its new entities is atomic. Starting the provider
  turn happens after the commit, in the provider's runtime (`HalC2.Codex.ThreadRuntime`,
  `HalC2.Claude.ThreadRuntime`), which streams the turn back into the same log.
  """

  alias HalC2.Orchestration.{AwaitedWorktree, ContinuationRetry, Entities, FileDiff}
  alias HalC2.Orchestration.{GoalCommand, Handoff, IdleSessions}
  alias HalC2.Orchestration.{LiveSession, NativeSubagent, Recovery, SecretRequests, Selection}
  alias HalC2.Orchestration.{SelectionChange, SideChat}
  alias HalC2.ManagedPolicy.Limits
  alias HalC2.{Patch, StreamState}
  alias HalC2.Projection.{JS, PullRequests}

  # How long a stopped thread's agent gets to go, after the caller has stopped waiting.
  @thread_stop_ms 120_000
  # How long a restart waits for the run it interrupted to end (`await_restart/3`).
  @restart_end_ms 30_000
  @active_statuses ~w(preparing starting running waiting)
  # A subagent's, until it ends.
  @working_statuses ~w(pending running waiting)
  @not_interruptible "This run is not interruptible: it has already failed."

  # The built-in runtimes' registries, in the order a release visits them. One
  # list for stopping, releasing and checking: a registry missed by the check
  # would have its live session's credential revoked on every release.
  @session_registries [
    HalC2.Codex.Registry,
    HalC2.Claude.Registry,
    HalC2.Acp.Registry,
    HalC2.Pi.Registry,
    HalC2.Muse.Registry
  ]
  # The input of a prepared run's workspace preparation item.
  @preparing_workspace "Preparing workspace"
  @answered "This question has already been answered."
  @stopping "The running turn is being stopped and cannot be steered into. Queue the message instead."

  @thread_updates ~w(thread.archive thread.unarchive thread.delete thread.settle thread.unsettle
                     thread.snooze thread.unsnooze thread.pin thread.unpin thread.pin.reorder
                     thread.active.reorder thread.visit thread.mark-unread thread.metadata.update
                     thread.runtime-mode.set thread.interaction-mode.set thread.model-selection.set
                     provider.switch thread.pull-request.link thread.pull-request.unlink
                     thread.pull-requests.link thread.pull-requests.unlink
                     thread.title.regeneration.complete thread.auto-settle.set
                     thread.tag.set)
  # The refusals whose code reaches the client (`handle/2`), for it to act on.
  @coded ~w(selection-stale)
  # Commands that arrange a thread in the lists; an archived thread takes none of them.
  @organizing ~w(thread.settle thread.unsettle thread.snooze thread.unsnooze thread.pin
                 thread.unpin thread.pin.reorder thread.active.reorder thread.auto-settle.set)

  # Server-only provenance keys set by flows, schedules, provider wakes, delegated tasks
  # and continuations; a client's command never carries them, so the runs flows read
  # their origin from (`HalC2.Flows.run_origin/3`) name only what the MC said. A
  # client resumes a run with `manualContinuationOfRunId`, which the MC resolves itself.
  # A launch's `lineage` is the delegation's (`HalC2.Orchestration.Delegation`), whose
  # parent a thread's turns inherit a flow origin from. `joinOnly` is the MCP send's:
  # the message joins the running turn or is refused (`decide_message/3`).
  @internal_command_fields ~w(flowId flowIds fromFlow originRunId originRunIds scheduledTaskId
                              delegatedCompletion resent providerWake notification resumedRunId
                              usageLimitContinuationOfRunId restartContinuationRetryOfRunId
                              idleCompactionOfRunId idleCompaction lineage contextChecked
                              joinOnly)
  # Message ids only the MC mints: a flow step's and a restart's continuation, whose
  # runs flows also read their origin from, and an idle thread's compaction, whose runs
  # are told of nowhere (`HalC2.Orchestration.Compact.idle?/1`).
  @internal_message_ids [
    "flow-prompt:",
    "flow-report:",
    "flow-message:",
    "message:restart-continuation:",
    "idle-compact:"
  ]
  # Commands only the MC sends itself: a client's gets the answer an unknown one does.
  @internal_commands ~w(thread.title.regeneration.complete)

  @doc "Handles one client RPC by method name; see `packages/contracts/src/orchestrationV2.ts`."
  @spec handle(String.t(), map) :: {:ok, term} | {:error, String.t() | map}
  def handle("orchestration.dispatchCommand", %{"type" => type}) when type in @internal_commands,
    do: {:error, "#{type} is not supported by this MC yet"}

  def handle("orchestration.dispatchCommand", command) do
    case internal_message_id(command) do
      nil -> dispatch_rpc(strip_internal_command_fields(command))
      id -> {:error, "Message id '#{id}' uses a namespace only the MC writes."}
    end
  end

  def handle("orchestration.launchThread", input) do
    case reserved_message_id(input["initialMessage"]) do
      nil -> launch_rpc(strip_internal_command_fields(input))
      id -> {:error, "Message id '#{id}' uses a namespace only the MC writes."}
    end
  end

  def handle("orchestration.searchThreads", input), do: HalC2.Search.threads(input)
  def handle("orchestration.searchThread", input), do: HalC2.ThreadFind.find(input)
  def handle("orchestration.getWorkflowScript", input), do: HalC2.WorkflowScripts.read(input)

  def handle("provider.uploadFeedback", %{"threadId" => thread_id} = input) do
    # The thread's latest provider thread says which provider ran it.
    driver =
      case HalC2.Shell.row(node(), thread_id) do
        {"thread", _row} ->
          HalC2.Streams.state(thread_id)
          |> StreamState.list("provider-thread")
          |> Enum.max_by(&(&1["lastRunOrdinal"] || 0), fn -> nil end)
          |> then(&(&1 && (&1["driver"] || driver_for(&1["providerInstanceId"] || "codex"))))

        _ ->
          nil
      end

    result =
      case driver do
        nil -> {:error, "No provider session has run in this thread yet."}
        "codex" -> HalC2.Codex.ThreadRuntime.upload_feedback(thread_id, input["reason"])
        driver -> {:error, "Provider '#{driver}' does not support feedback uploads."}
      end

    with {:error, message} <- result,
         do:
           {:error,
            %{
              "_tag" => "ProviderUploadFeedbackError",
              "threadId" => thread_id,
              "cause" => message
            }}
  end

  # This MC's archived threads, with the projects they belong to.
  def handle("orchestration.getArchivedShellSnapshot", _input) do
    projects =
      for {{_mc, _id}, {"project", row}} <- HalC2.Shell.query(mc: :local, kind: "project"),
          row["deletedAt"] == nil,
          do: row

    threads =
      for {{_mc, _id}, {"thread", row}} <-
            HalC2.Shell.query(mc: :local, kind: "thread", present: "archivedAt"),
          row["deletedAt"] == nil and not SideChat.side_chat?(row),
          do: row

    {:ok,
     %{
       "schemaVersion" => 1,
       "snapshotSequence" => 0,
       "projects" => projects,
       "threads" => threads
     }}
  end

  def handle("orchestration.getTurnDiff", %{"threadId" => thread_id} = input),
    do: turn_diff(thread_id, input["fromTurnCount"], input["toTurnCount"], input)

  def handle("orchestration.getFullThreadDiff", %{"threadId" => thread_id} = input),
    do: turn_diff(thread_id, 0, input["toTurnCount"], input)

  # A command's output, which the thread's clients do not hold: what it has printed so
  # far while it runs, what the thread kept once it ended (`CommandTail`), as a terminal
  # shows it (`CommandScreen`).
  # A tool call answers the same way, with what it returned as text (`ToolResult`).
  def handle("orchestration.getCommandOutput", %{"threadId" => thread_id, "itemId" => item_id}) do
    # Fetched, not read from memory: the command may belong to a run gone cold.
    case StreamState.fetch(HalC2.Streams.state(thread_id), "turn-item", item_id) do
      %{"type" => "command_execution"} = item ->
        running = item["status"] == "running"

        output =
          if running,
            do: HalC2.Orchestration.CommandTail.get(thread_id, item_id) || item["output"] || "",
            else: kept_output(item)

        {:ok,
         %{
           "output" => HalC2.Orchestration.CommandScreen.render(output),
           "running" => running
         }}

      %{"type" => "dynamic_tool"} = item ->
        text = HalC2.Orchestration.ToolResult.text(item["output"])
        {:ok, %{"output" => text, "running" => item["status"] == "running"}}

      _ ->
        {:error,
         %{
           "_tag" => "OrchestrationGetTurnDiffError",
           "message" => "That command is not in this thread."
         }}
    end
  end

  # The diff of one tool call, made or only proposed as the item's status says, which the
  # thread's clients are told of with `hasDiff` and do not hold (`HalC2.Web.Wire`). The call
  # may be of a run gone cold.
  def handle("orchestration.getFileChangeDiff", %{"threadId" => thread_id, "itemId" => item_id}) do
    item = StreamState.fetch(HalC2.Streams.state(thread_id), "turn-item", item_id)

    if item["type"] == "file_change" and FileDiff.diff?(item["diffStr"]) do
      {:ok, %{"diff" => item["diffStr"]}}
    else
      {:error,
       %{
         "_tag" => "OrchestrationGetTurnDiffError",
         "message" => "That tool call has no diff in this thread."
       }}
    end
  end

  def handle(method, _payload), do: {:error, "#{method} is not served by this MC yet"}

  # An install HAL-C2 imports from kept Claude's whole Bash result as the output for a few
  # days before this. Later, output that looks like one is what the command printed.
  @claude_envelopes_until ~U[2026-10-08 00:00:00Z]

  defp kept_output(%{"output" => ~s({"stdout") <> _ = output} = item) do
    with "claudeAgent" <- item["nativeItemRef"]["driver"],
         %DateTime{} = at <- instant(item["startedAt"]) || instant(item["updatedAt"]),
         :lt <- DateTime.compare(at, @claude_envelopes_until),
         {:ok, %{"stdout" => out, "stderr" => err, "interrupted" => interrupted}}
         when is_binary(out) and is_binary(err) and is_boolean(interrupted) <-
           JSON.decode(output) do
      [out, err]
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.reduce("", fn text, before ->
        if before == "" or String.ends_with?(before, "\n"),
          do: before <> text,
          else: before <> "\n" <> text
      end)
    else
      _ -> output
    end
  end

  defp kept_output(item), do: item["output"] || ""

  defp instant(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, instant, _offset} -> instant
      _ -> nil
    end
  end

  defp instant(_at), do: nil

  @doc """
  Whether `run`, a run record or nil, is under way: from its preparation until it ends.
  The one list of the statuses that count, which `HalC2.Plugins.Host.run_active?/3` reads.
  """
  def run_under_way?(run), do: match?(%{"status" => status} when status in @active_statuses, run)

  defp strip_internal_command_fields(%{} = payload) do
    payload = Map.drop(payload, @internal_command_fields)

    case payload do
      %{"initialMessage" => %{} = message} ->
        Map.put(payload, "initialMessage", Map.drop(message, @internal_command_fields))

      _ ->
        payload
    end
  end

  defp strip_internal_command_fields(payload), do: payload

  defp dispatch_rpc(command) do
    result =
      HalC2.Traces.span(
        "orchestration.dispatchCommand",
        %{"command.type" => command["type"]},
        fn ->
          try do
            dispatch_once(command)
          catch
            # A provider that fails inside the dispatch reaches the client with its
            # own reason, not the engine's wrapper around it.
            kind, reason ->
              require Logger
              Logger.error(Exception.format(kind, reason, __STACKTRACE__))

              cause =
                if is_exception(reason),
                  do: Exception.message(reason),
                  else: Exception.format(kind, reason)

              {:error,
               HalC2.StoreFailure.told(reason) ||
                 %{
                   "message" => "Failed to dispatch orchestration command",
                   "cause" => %{"message" => cause}
                 }}
          end
        end
      )

    case result do
      # A refusal a client acts on keeps its code and what it names, with the message
      # a person reads (`selection-stale` names what the thread runs on now).
      {:error, %{"code" => code} = error} when code in @coded ->
        {:error, Map.put(error, "message", HalC2.Orchestration.UserFacingErrors.message(error))}

      {:error, %{"explanation" => _} = told} ->
        {:error,
         store_refusal(told, "OrchestrationV2DispatchCommandError", %{
           "commandId" => command["commandId"],
           "commandType" => command["type"]
         })}

      {:error, error} ->
        {:error, HalC2.Orchestration.UserFacingErrors.message(error)}

      other ->
        other
    end
  end

  # A new thread's first message that fails on the MC's storage says so as any other does.
  defp launch_rpc(input) do
    launch_thread(input, check_checkout: true)
  catch
    kind, reason ->
      case HalC2.StoreFailure.told(reason) do
        nil ->
          :erlang.raise(kind, reason, __STACKTRACE__)

        told ->
          require Logger
          Logger.error(Exception.format(kind, reason, __STACKTRACE__))

          {:error,
           store_refusal(told, "OrchestrationV2ThreadLaunchError", %{
             "commandId" => input["commandId"],
             "projectId" => input["projectId"]
           })}
      end
  end

  # What the user is `told` of a failure of the MC's storage, as the contract error `tag`
  # with its `fields`, which is how a client finds the explanation.
  defp store_refusal(told, tag, fields),
    do: fields |> Map.put("_tag", tag) |> Map.merge(told)

  # The id of a `message.dispatch` a client sends when it is one only the MC mints,
  # else nil.
  defp internal_message_id(%{"messageId" => _} = message) do
    if Map.get(message, "type", "message.dispatch") == "message.dispatch",
      do: reserved_message_id(message)
  end

  defp internal_message_id(_message), do: nil

  # A launch's first message is dispatched as `message.dispatch` whatever type it
  # carries (`first_message/3`), so its id is checked regardless of type.
  defp reserved_message_id(%{"messageId" => id}) when is_binary(id) do
    if String.starts_with?(id, @internal_message_ids), do: id
  end

  defp reserved_message_id(_message), do: nil

  defp turn_diff(thread_id, from, to, input) do
    state = HalC2.Streams.state(thread_id)
    HalC2.Checkpoint.turn_diff(state, thread_id, from, to, input["ignoreWhitespace"] != false)
  end

  # A client's command id is answered once: repeating it, as a client retrying
  # after a reconnect does, returns the first outcome without deciding again. Receipts live in the store's meta table.
  # A receipt only answers for the thread the command acted on (its `threadId`, or the
  # `parentThreadId` a delegated task or created-thread record belongs to), so the same
  # id aimed at another thread is refused rather than answered with work done elsewhere.
  #
  # The receipt is recorded in the same transaction as the command's first commit to
  # that thread (`HalC2.Streams.with_receipt/4`), so an MC that stops after the change
  # still answers a retry; the outcome replaces it once the dispatch returns. That
  # commit, not an earlier one to another stream, because the thread's change is the
  # decision a retry must not repeat. A message carries none: its id decides its
  # retries (`decide_message/3`), and some of its answers hold only for now ("still
  # being sent"), so its receipt waits for its outcome. A second dispatch of the id,
  # to any thread, that reaches a commit after the first's finds the receipt there
  # and commits nothing.
  @doc """
  `dispatch/1` answered once per command id: a repeat returns the first
  outcome without deciding again. The RPC entry and the MCP tools whose
  request key makes a call retryable dispatch through here.
  """
  def dispatch_once(%{"commandId" => id} = command) when is_binary(id) do
    key = "command-receipt:" <> id
    thread_id = command["threadId"] || command["parentThreadId"] || command["targetThreadId"]

    case HalC2.Store.meta(HalC2.Store.path(), key) do
      nil ->
        # Unique to this dispatch, so its outcome replaces only its own receipt.
        decided =
          JSON.encode!(%{"decided" => System.unique_integer(), "threadId" => thread_id})

        try do
          run =
            if command["type"] == "message.dispatch",
              do: fn -> HalC2.Streams.without_receipt(fn -> dispatch(command) end) end,
              else: fn -> dispatch(command) end

          {outcome, _} = HalC2.Streams.with_receipt(thread_id, key, decided, run)

          case outcome do
            {:ok, %{} = result} ->
              put_receipt(key, %{"ok" => result, "threadId" => thread_id}, decided)

            {:error, message} when is_binary(message) ->
              put_receipt(key, %{"error" => message, "threadId" => thread_id}, decided)

            _ ->
              :ok
          end

          outcome
        catch
          :throw, {:hal_c2_receipt_taken, receipt} -> answer(id, thread_id, receipt)
        end

      receipt ->
        answer(id, thread_id, receipt)
    end
  end

  def dispatch_once(command), do: dispatch(command)

  defp put_receipt(key, outcome, decided),
    do: HalC2.Store.put_receipt(key, JSON.encode!(outcome), decided)

  defp answer(id, thread_id, receipt) do
    case JSON.decode!(receipt) do
      %{"threadId" => handled} when handled != thread_id ->
        {:error,
         "Command #{id} was already handled for thread #{handled} and cannot be replayed for #{thread_id}."}

      %{"error" => message} ->
        {:error, message}

      %{"ok" => result} ->
        {:ok, result}

      # Decided, and the MC stopped before its outcome was recorded (or it is still
      # being dispatched): the change is in the thread, so the answer is where it stands.
      %{"decided" => _} ->
        {:ok, if(thread_id, do: %{"sequence" => sequence(thread_id)}, else: %{})}
    end
  end

  @spec dispatch(map) :: {:ok, map} | {:error, String.t()}
  # Only a launch defers a message's start, for the worktree it makes (`in_worktree`):
  # sent on its own, the run would wait for a preparation nothing runs.
  def dispatch(%{"type" => "message.dispatch", "dispatchMode" => %{"type" => "defer_start"}}),
    do: {:error, "Only a thread launch can defer a message's start."}

  # Imported history's messages have `import:` ids, so a new one never overwrites them.
  def dispatch(%{"type" => "message.dispatch", "messageId" => "import:" <> _ = id}),
    do: {:error, "Message id '#{id}' uses the reserved imported-session namespace."}

  # Resume on a stopped run (`manualContinuationOfRunId`, Upstream #36526) continues it
  # without a new message from the user, shown as the thread resuming. A request its
  # provider never accepted (no provider turn began for it, nor for the runs resuming it)
  # is sent again. A turn it did take is the provider's to go on with, and is sent
  # nothing (`Handoff.bare_resume?/1`); where the provider cannot, that is refused as the
  # message is decided (`resume_refusal/3`), and nothing is added.
  def dispatch(%{"type" => "message.dispatch", "manualContinuationOfRunId" => run_id} = command)
      when is_binary(run_id) do
    state = HalC2.Streams.state(command["threadId"])

    case unsent_request(state, run_id, MapSet.new()) do
      %{} = message ->
        run = StreamState.get(state, "run")[run_id]

        inherited =
          Map.take(message, ~w(text attachments context flowId flowIds scheduledTaskId fromFlow))

        origin_fields =
          if is_binary(inherited["flowId"]) or is_binary(inherited["scheduledTaskId"]),
            do: %{},
            else:
              HalC2.Flows.origin_fields(HalC2.Flows.run_origin(state, run, command["threadId"]))

        # A run that started a fresh session has the thread go on from it
        # (`Handoff.fresh_session/6`); one that did not has it still to start.
        fresh = if run["freshSession"] != true, do: Map.take(message, ["freshSession"]), else: %{}

        resume(
          command,
          run_id,
          origin_fields |> Map.merge(inherited) |> Map.merge(fresh)
        )

      :unknown ->
        {:error, "Run #{run_id} is not in this thread."}

      :active ->
        {:error, "Run #{run_id} has not stopped."}

      :accepted ->
        run = StreamState.get(state, "run")[run_id]
        origin = HalC2.Flows.run_origin(state, run, command["threadId"])

        resume(
          command,
          run_id,
          Map.merge(HalC2.Flows.origin_fields(origin), %{
            "text" => "",
            "attachments" => [],
            "dispatchMode" => %{"type" => "start_immediately"}
          })
        )
    end
  end

  def dispatch(%{"type" => "message.dispatch", "threadId" => thread_id} = command) do
    # Before the message is decided, so what another provider is handed leaves out the
    # turns a rewind dropped.
    HalC2.Orchestration.Rollback.finish_left(thread_id)

    # The message's id from here on, so what follows its send finds the message.
    command =
      if command["messageId"],
        do: command,
        else: Map.put(command, "messageId", Entities.new_id("message"))

    # A resend of a message the thread already has was delivered, plan and all.
    ref = command["sourcePlanRef"]
    plan = unless ref == nil or delivered?(thread_id, command["messageId"]), do: ref

    with :ok <- new_context(command),
         :ok <- claim_plan(thread_id, command["messageId"], plan) do
      case send_claimed(thread_id, command) do
        # A message refused for good gives its plan back. One refused only for now (the
        # same message is still being sent) leaves it with the send under way.
        {:error, reason} = refused ->
          unless still_sending?(reason), do: reopen_plan(command["messageId"], plan)
          refused

        sent ->
          sent
      end
    end
  end

  def dispatch(%{"type" => "thread.fork", "targetThreadId" => thread_id} = command) do
    with :ok <- HalC2.Orchestration.Fork.fork(command),
         do: {:ok, %{"sequence" => sequence(thread_id)}}
  end

  def dispatch(%{"type" => "thread.merge_back", "targetThreadId" => thread_id} = command) do
    with :ok <- HalC2.Orchestration.Fork.merge_back(command),
         do: {:ok, %{"sequence" => sequence(thread_id)}}
  end

  # An empty thread; launch_thread also sends a first message. A project whose
  # clone has not landed takes no threads.
  def dispatch(%{"type" => "thread.create", "threadId" => thread_id} = command) do
    # One that names no model or mode runs on this MC's defaults, and says so.
    thread =
      command
      |> HalC2.Orchestration.NewThread.complete()
      |> Entities.thread(Entities.now())
      |> Map.merge(Map.take(command, ~w(branch worktreePath)))

    over = Limits.mode_refusal(thread["runtimeMode"])

    with :ok <- HalC2.ProjectClones.thread_block(command["projectId"]),
         :ok <-
           HalC2.Streams.transact(thread_id, :thread, fn state ->
             cond do
               StreamState.get(state, "thread")[thread_id] ->
                 {[], {:error, "Thread #{thread_id} already exists."}}

               over ->
                 {[], {:error, over}}

               true ->
                 {[create("thread", thread_id, thread)], :ok}
             end
           end),
         do: {:ok, %{"sequence" => sequence(thread_id)}}
  end

  # A thread an agent created during a run shows in that run's transcript as a link.
  def dispatch(%{"type" => "thread.created.record", "parentThreadId" => parent_id} = command) do
    target_id = command["targetThreadId"]
    target_state = HalC2.Streams.state(target_id)
    target = StreamState.get(target_state, "thread")[target_id]
    target_run = command["targetRunId"]

    result =
      HalC2.Streams.transact(parent_id, :thread, fn state ->
        parent = StreamState.get(state, "thread")[parent_id]
        run = StreamState.get(state, "run")[command["parentRunId"]]
        node_id = command["parentNodeId"]

        cond do
          parent == nil ->
            {[], {:error, "unknown thread #{parent_id}"}}

          run == nil or run["rootNodeId"] != node_id ->
            {[],
             {:error, "Parent node #{node_id} is not the root of run #{command["parentRunId"]}."}}

          target == nil or target["projectId"] != parent["projectId"] ->
            {[], {:error, "Target thread #{target_id} belongs to another project."}}

          target_run != nil and StreamState.get(target_state, "run")[target_run] == nil ->
            {[], {:error, "Target run #{target_run} does not belong to thread #{target_id}."}}

          true ->
            at = Entities.now()
            item_id = "turn-item:thread-created:#{command["commandId"]}"

            ids = %{
              thread: parent_id,
              run: run["id"],
              root_node: node_id,
              provider_thread: run["providerThreadId"]
            }

            item =
              Entities.turn_item(
                ids,
                item_id,
                "thread_created",
                next_ordinal(state),
                "completed",
                at,
                %{
                  "title" => target["title"],
                  "targetThreadId" => target_id,
                  "targetRunId" => target_run,
                  "targetProviderInstanceId" => get_in(target, ["modelSelection", "instanceId"]),
                  "targetModel" => get_in(target, ["modelSelection", "model"])
                }
              )

            {[create("turn-item", item_id, item)], :ok}
        end
      end)

    with :ok <- result, do: {:ok, %{"sequence" => sequence(parent_id)}}
  end

  # Stops the thread's provider process ("Stop session"). The next run starts it
  # again and resumes the provider thread.
  def dispatch(%{"type" => "provider-session.detach", "threadId" => thread_id} = command) do
    session_id = command["providerSessionId"]

    detached =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        cond do
          Enum.any?(StreamState.list(state, "run"), &(&1["status"] in @active_statuses)) ->
            {[], {:error, "Interrupt the current turn before stopping the session."}}

          StreamState.get(state, "provider-session")[session_id] ->
            {[{"provider-session", session_id, Patch.delete()}], :ok}

          true ->
            {[], :ok}
        end
      end)

    with :ok <- detached do
      HalC2.Orchestration.Effects.run_now(thread_id, "provider-session.detach", %{}, nil)
      {:ok, %{"sequence" => sequence(thread_id)}}
    end
  end

  def dispatch(%{"type" => "checkpoint.rollback", "threadId" => thread_id} = command) do
    with :ok <-
           HalC2.Orchestration.Effects.run_now(
             thread_id,
             "provider-thread.rollback",
             HalC2.Orchestration.Rollback.args(command),
             nil
           ),
         do: {:ok, %{"sequence" => sequence(thread_id)}}
  end

  # A provider's own diff for a turn, ingested when no checkpoint was found
  # for it. It must never replace a checkpoint that was already captured:
  # ingestion checks before dispatching, but the run's own capture can land
  # in between, so the command is refused here, under the stream's lock,
  # closing that window.
  def dispatch(%{"type" => "thread.turn.diff.complete", "threadId" => thread_id} = command) do
    result =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        case turn_diff_complete(state, thread_id, command) do
          {:ok, changes} -> {changes, :ok}
          {:error, _} = error -> {[], error}
        end
      end)

    with :ok <- result, do: {:ok, %{"sequence" => sequence(thread_id)}}
  end

  # The Allow of a host the agent sandbox refused (`HalC2.AgentSandbox.Refusals`): the
  # project's allowed hosts gain it, from the thread's next turn.
  def dispatch(
        %{"type" => "sandbox-host.allow", "threadId" => thread_id, "itemId" => item_id} = _command
      ) do
    with :ok <- HalC2.AgentSandbox.Refusals.allow(thread_id, item_id),
         do: {:ok, %{"sequence" => sequence(thread_id)}}
  end

  # The user's stop shows in the transcript as a request, paired with the run's
  # "Run interrupted" result once the provider stops (`TurnWriter.finish/3`). It holds
  # the queue, as a restart does, until the user resumes it or sends a message;
  # the MC stopping a turn to clean up after itself passes `"holdQueue" => false`.
  # `stopDelegated` marks the user's Stop, which the clients' Stop button sends: it also
  # stops the subagents still working on what the thread delegated, from any turn, even
  # when nothing on the thread itself is left to stop, and ends its pull request watches
  # until its next run (`watches_stopped/3`). A cancelled task's stop of its child names
  # the runs that are the task's (`stopDelegatedBy`): only what those delegated stops
  # (hal-c2#4022). It alone gives up what delegated tasks still owe the thread. Any other
  # interrupt (`Delegation` lists them) leaves them working, and their results still wake it.
  def dispatch(%{"type" => "run.interrupt", "threadId" => thread_id} = command) do
    with :ok <- interrupt_policy(thread_id, command["runId"]) do
      {limited?, retry_run, before_start, target, target_active?, only_watched?} =
        HalC2.Streams.transact(thread_id, :thread, fn state ->
          {resume, limited?} = cancel_scheduled_resume(state, command["runId"])
          {retry, retry_run} = ContinuationRetry.withdrawn(state, command["runId"])
          {ended, before_start} = interrupt_preparing(state, command)
          target = stop_target(state, command["runId"])
          {watches, only_watched?} = watches_stopped(state, thread_id, command)

          {stop_request(state, command) ++ resume ++ retry ++ ended ++ watches,
           {limited?, retry_run, before_start, target && target["id"],
            (target || %{})["status"] in @active_statuses, only_watched?}}
        end)

      # A run ended before its start is heard first, by the turn triggers armed as it
      # ended (`turn_triggers/0`): what follows can fail. It never started, so it has no
      # answer.
      heard =
        with {run_id, finished_at} <- before_start do
          notify_turn_finished(thread_id, run_id, "interrupted",
            finished_at: finished_at,
            answer: ""
          )
        end

      if command["stopDelegated"] == true do
        HalC2.Orchestration.Delegation.stop_wakes(thread_id, command["runId"])
        HalC2.Orchestration.Delegation.stop_delegated(thread_id, command["stopDelegatedBy"])
      end

      active? =
        thread_id
        |> HalC2.Streams.state()
        |> StreamState.list("run")
        |> Enum.any?(&(&1["status"] in @active_statuses))

      # A limited thread has no turn to stop; stopping it only gives up its resume, as one
      # waiting to continue again (`ContinuationRetry`) gives up the retry, and one that
      # only waits on its pull requests' checks gives up the wait. A run still
      # waiting for its workspace ended above, its provider never asked.
      interrupted =
        cond do
          before_start != nil ->
            {run_id, _finished_at} = before_start
            interrupted_before_start(thread_id, run_id)

          (limited? or retry_run != nil or only_watched?) and not active? ->
            :ok

          true ->
            interrupt_any(thread_id, command["runId"])
        end

      notify_again(heard)

      # The user's Stop of a run, with what it delegated, may end the child's task held
      # open by a stale item (`Delegation.child_stopped/2`); one whose provider refused
      # to stop background work does not, and its refusal stands.
      stop =
        if command["stopDelegated"] == true and is_binary(command["runId"]) and
             stop_reached?(interrupted),
           do: command["runId"]

      child = HalC2.Orchestration.Delegation.child_stopped(thread_id, stop: stop)
      if retry_run, do: ContinuationRetry.given_up(thread_id, retry_run)
      # The resume given up may have been all the child's task waited for.
      if limited? and not active?, do: HalC2.Orchestration.Delegation.resume_dropped(thread_id)

      # A run that ended interrupted under this stop is stopped, though its runtime
      # had no turn left to stop: one ended before its prompt went out
      # (`TurnWriter.started/1`, #1737). One that ended longer ago is not: stopping
      # it again is refused. A subagent whose task already ended counts as stopped,
      # which a client that missed the end still showed working (hal-c2#2432), as
      # does one whose task this Stop ended.
      interrupted =
        if interrupted != :ok and
             (child == :ended or (target_active? and stopped?(thread_id, target))),
           do: :ok,
           else: interrupted

      with :ok <- interrupted do
        if target_active?, do: watch_stop(thread_id, target)
        {:ok, %{"sequence" => sequence(thread_id)}}
      end
    end
  end

  # The user's Force stop of a run its agent does not stop for (upstream #27252): the
  # thread's own agent goes at once, its runtimes killed and its programs with SIGKILL
  # (`HalC2.Subprocess.kill_thread/2`), which a frozen or throttled process cannot
  # ignore, and the run ends interrupted, "Force stopped by user". The next message
  # starts a fresh session. The kill comes before the end, so nothing queued can start
  # on the session being killed (upstream #31038). The user's alone: HAL-C2's agent
  # tools never offer it, so it is the user's Stop, whoever asked the run to stop before.
  def dispatch(
        %{"type" => "run.force-stop", "threadId" => thread_id, "runId" => run_id} = command
      ) do
    at = Entities.now()

    stop =
      command
      |> Map.take(["threadId", "runId"])
      |> Map.merge(%{"type" => "run.interrupt", "forcedAt" => at, "stopDelegated" => true})

    marked =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        case StreamState.get(state, "run")[run_id] do
          %{"status" => status} when status in @active_statuses ->
            {Enum.reject(stop_request(state, stop) ++ [force_mark(state, run_id, at)], &is_nil/1),
             :ok}

          _ ->
            {[], {:error, "no running turn"}}
        end
      end)

    with :ok <- marked do
      # The run takes this end, whatever its killed runtime would read as (`TurnWatch`).
      HalC2.Orchestration.TurnWatch.ending(run_id, {"interrupted", nil, at})
      HalC2.Orchestration.Effects.cancel_pending(thread_id, "provider-turn.start", run_id)

      plugin_runtime =
        case plugin_runtime(thread_id, run_id) do
          {:serves, others} ->
            :ok = note_shared(thread_id, run_id, others)
            nil

          runtime ->
            runtime
        end

      programs =
        HalC2.Subprocess.with_started(
          HalC2.Subprocess.programs(thread_id) ++
            if(plugin_runtime, do: HalC2.Subprocess.programs_under(plugin_runtime), else: [])
        )

      kill_runtimes(thread_id)
      if plugin_runtime, do: kill_process(plugin_runtime)
      HalC2.Subprocess.kill_thread(thread_id, programs)
      # Every runtime of the thread was killed, one another provider's turn had left too.
      :ok = HalC2.Orchestration.TurnWriter.close_requests(thread_id, :all, :closed)
      # Before the run ends: its end delivers what is still owed.
      HalC2.Orchestration.Delegation.stop_wakes(thread_id, run_id)

      # Its runtime went with what it kept running from earlier turns: background
      # subagents and commands end with the run (`lost`), as a release ends them.
      :ok =
        HalC2.Orchestration.TurnWriter.abandon(thread_id, run_id, "interrupted", nil, lost: true)

      HalC2.Orchestration.Delegation.stop_delegated(thread_id)
      HalC2.Orchestration.Delegation.child_stopped(thread_id)
      {:ok, %{"sequence" => sequence(thread_id)}}
    end
  end

  # The user's Stop of one subagent Claude runs itself, or of a workflow with its agents
  # (upstream's `subagent.stop`): its owner, the others and what is queued go on. It ends
  # as Claude says it did; a stop Claude does not confirm leaves it as it was. A
  # workflow's agent runs in no run of its own, and Claude has no way to stop just one.
  def dispatch(%{"type" => "subagent.stop", "threadId" => thread_id, "runId" => run_id} = command) do
    subagent = HalC2.Streams.get(thread_id, "subagent", command["subagentId"])

    stopped =
      case subagent do
        %{
          "origin" => "provider_native",
          "driver" => "claudeAgent",
          "nativeTaskRef" => %{},
          "runId" => ^run_id
        }
        when is_binary(run_id) ->
          if subagent["status"] in @working_statuses,
            do: HalC2.Claude.ThreadRuntime.stop_subagent(thread_id, subagent["id"]),
            else: :ok

        _ ->
          {:error, "The requested native subagent cannot be stopped on this run."}
      end

    with :ok <- stopped, do: {:ok, %{"sequence" => sequence(thread_id)}}
  end

  # Cancelling a delegated result's wake gives up waking the agent for its tasks: they
  # are not woken for again, and their results stay readable from their status.
  def dispatch(%{"type" => "queued-run.cancel", "threadId" => thread_id, "runId" => run_id}) do
    with {:ok, _} = reply <- cancel_queued(thread_id, run_id) do
      queued_run_cancelled(thread_id, run_id)
      HalC2.Streams.Tasks.start(fn -> HalC2.ScheduledTasks.run_ended(thread_id, run_id) end)
      reply
    end
  end

  def dispatch(
        %{"type" => "queued-run.edit", "threadId" => thread_id, "runId" => run_id} = command
      ) do
    # Attachments, when given, replace the message's (uploads join the thread first);
    # context, when given, replaces its context records.
    state = HalC2.Streams.state(thread_id)

    with :ok <- HalC2.ComposerContext.check(command["context"]),
         :ok <- users_run(state, run_id, "edited"),
         :ok <- not_emptied(state, run_id, command),
         {:ok, claimed_command, candidates} <-
           edit_claims(thread_id, state, run_id, command) do
      command = claimed_command

      edited =
        %{"text" => command["text"] || "", "updatedAt" => Entities.now()}
        |> Map.merge(Map.take(command, ["attachments"]))
        |> then(&if(command["context"], do: Map.put(&1, "context", command["context"]), else: &1))

      result =
        goal_queue_change(thread_id, [run_id], fn state ->
          case StreamState.get(state, "run")[run_id] do
            %{"status" => "queued", "userMessageId" => message_id} ->
              [upsert(state, "message", message_id, &Map.merge(&1, edited))]

            _ ->
              []
          end
        end)

      # Any file this edit claimed, folded, or replaced that no entity in the thread now
      # names goes; pending uploads stay untouched, and files still named by this or
      # another entity stay.
      drop_unnamed(thread_id, candidates)

      result
    end
  end

  # The user orders their own messages; the agent's queued results keep their place, and
  # a message moves ahead of none that was ahead of it (upstream #34620).
  def dispatch(
        %{"type" => "queued-run.reorder", "threadId" => thread_id, "runId" => run_id} = command
      ) do
    state = HalC2.Streams.state(thread_id)
    queued = queued_runs(state)
    ids = Enum.map(queued, & &1["id"])
    results = for run <- queued, automatic?(state, run), do: run["id"]
    order = moved(ids, run_id, command["beforeRunId"])

    with :ok <- users_run(state, run_id, "reordered") do
      if run_id in ids and ahead(ids, run_id, results) -- ahead(order, run_id, results) != [],
        do:
          {:error, "Queued messages cannot be reordered ahead of automatic completion delivery."},
        else: reorder(thread_id, run_id, command)
    end
  end

  # A link's host snapshot and native stack, from `HalC2.PullRequests.Sync`, and its
  # `accessRefused` when the host refused it until its watch ended (absent clears it). A
  # merged pull request stays merged, and keeps its merge time once it has one: a read
  # that answers otherwise started before the merge, or before the host timed it.
  # `expectedLinkedAt` is the `linkedAt` of the link that was read: an answer for a link
  # removed since writes nothing, though the pull request was linked again meanwhile, and
  # neither does one for a thread that has left for another machine with its links.
  def dispatch(%{"type" => "thread.pull-request-link.sync", "threadId" => thread_id} = command) do
    quiet_update(thread_id, fn thread ->
      links = PullRequests.of(thread)
      key = PullRequests.key(command)
      existing = Enum.find(links, &(PullRequests.key(&1) == key))

      was = existing["snapshot"] || %{}
      now = command["snapshot"] || %{}

      unmerges? =
        was["state"] == "merged" and
          (now["state"] != "merged" or (was["mergedAt"] != nil and now["mergedAt"] == nil))

      if existing != nil and thread["movedTo"] == nil and not unmerges? and
           Map.get(command, "expectedLinkedAt", existing["linkedAt"]) == existing["linkedAt"] do
        links
        |> Enum.map(fn link ->
          if PullRequests.key(link) == key,
            do:
              link
              |> Map.merge(%{"snapshot" => command["snapshot"], "stack" => command["stack"]})
              |> with_refusal(command["accessRefused"])
              |> with_push(command["readAt"]),
            else: link
        end)
        |> then(&pull_request_fields(thread, &1))
      else
        %{}
      end
    end)
  end

  # Which kinds of a link's news wake its thread (`HalC2.PullRequests.Wakes.events/0`);
  # nil is every kind, [] none; `drop` takes kinds out of what the link has, read in
  # this write, so two calls dropping different kinds both hold. News of a newly enabled kind already in the snapshot is
  # heard without telling (`Wakes.resubscribe/3`); news of a kind already subscribed to
  # stays to be told. `notifyPassing` wakes for checks that pass at all
  # (`Wakes.passing?/1`), and goes with `drop` only when the checks do.
  def dispatch(%{"type" => "thread.pull-request-link.notify", "threadId" => thread_id} = command) do
    alias HalC2.PullRequests.Wakes

    with {:ok, notify} <- Wakes.notify(command["notify"]),
         {:ok, drop} <- Wakes.notify(command["drop"]) do
      quiet_update(thread_id, fn thread ->
        links = PullRequests.of(thread)
        key = PullRequests.key(command)
        link = Enum.find(PullRequests.visible(links), &(PullRequests.key(&1) == key))

        cond do
          refusal = settled_refusal(thread) ->
            refusal

          link == nil ->
            {:error, "Thread #{thread_id} does not link #{key}."}

          true ->
            changed =
              if Map.has_key?(command, "drop"),
                do: Wakes.unsubscribe(link, drop),
                else: Wakes.resubscribe(link, notify, command["notifyPassing"] == true)

            fields =
              links
              |> Enum.map(&if(PullRequests.key(&1) == key, do: changed, else: &1))
              |> then(&pull_request_fields(thread, &1))
              |> Map.merge(
                if(Map.has_key?(command, "drop"), do: %{}, else: watch_started(thread, changed))
              )

            # What it woke for before this write and after it, read in the write.
            {:reply, fields,
             %{"was" => Wakes.subscribed(link), "events" => Wakes.subscribed(changed)}}
        end
      end)
    end
  end

  # The branch's pull request, from `HalC2.PullRequests.Discovery`, refused when what it
  # was decided from (`expected`) no longer holds.
  def dispatch(%{"type" => "thread.pull-request.sync", "threadId" => thread_id} = command) do
    expected = command["expected"] || %{}

    project =
      case HalC2.Shell.row(node(), command["projectId"]) do
        {"project", row} -> if row["deletedAt"] == nil, do: row
        _ -> nil
      end

    quiet_update(thread_id, fn thread ->
      same? = fn field ->
        Map.take(JS.json(JS.get(thread, field)) || %{}, ~w(projectId repository number url)) ==
          Map.take(expected[field] || %{}, ~w(projectId repository number url))
      end

      cond do
        JS.get(thread, "archivedAt") != nil ->
          {:error, "Thread #{thread_id} is archived."}

        project == nil or project["workspaceRoot"] != expected["workspaceRoot"] or
          thread["projectId"] != command["projectId"] or
          JS.get(thread, "branch") != expected["branch"] or
          JS.get(thread, "worktreePath") != expected["worktreePath"] or
          not same?.("linkedPullRequest") or not same?.("branchPullRequest") ->
          {:error, "Thread #{thread_id} changed before pull request discovery."}

        Map.has_key?(command, "linkedPullRequest") ->
          thread
          |> replace_linked(command["linkedPullRequest"], Entities.now())
          |> Map.put("branchPullRequest", command["branchPullRequest"])

        true ->
          %{"branchPullRequest" => command["branchPullRequest"]}
      end
    end)
  end

  # Older history brought into an active, empty thread (`HalC2.AgentSessions`).
  def dispatch(%{"type" => "thread.history.import", "threadId" => thread_id} = command) do
    result =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        case HalC2.AgentSessions.history_changes(state, thread_id, command["messages"]) do
          {:ok, changes} -> {changes, :ok}
          {:error, _} = error -> {[], error}
        end
      end)

    with :ok <- result, do: {:ok, %{"sequence" => sequence(thread_id)}}
  end

  # Settles a thread `HalC2.Orchestration.Settlement` found idle or done, unless it was
  # touched after the row that was judged (`snapshotAt`, the row's `updatedAt`, so the
  # stream's row time is what counts) or settled or unsettled by hand.
  def dispatch(%{"type" => "thread.auto-settle", "threadId" => thread_id} = command) do
    snapshot_at = JS.epoch_ms(command["snapshotAt"])

    result =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        thread = StreamState.get(state, "thread")[thread_id]

        cond do
          thread == nil or JS.get(thread, "settledOverride") != nil or
            JS.get(thread, "autoSettleDisabledAt") != nil or snapshot_at == nil or
              (state.row_updated_at || 0) > snapshot_at ->
            {[], {:error, "Thread #{thread_id} changed before automatic settlement."}}

          # The engine owns settle eligibility, whatever the sweep judged; and unlike a
          # manual settle, it never dismisses a question, even one the provider does
          # not block on.
          blocker = settle_blocker(state, Entities.now(), :automatic) ->
            {[], {:error, unsettleable(thread_id, blocker)}}

          true ->
            fields =
              thread_fields("thread.settle", command, thread, Entities.now())
              |> Map.merge(settled_recovery(state, thread))

            {Enum.reject([upsert(state, "thread", thread_id, &Map.merge(&1, fields))], &is_nil/1),
             :ok}
        end
      end)

    with :ok <- result do
      thread_settled(thread_id)
      {:ok, %{"sequence" => sequence(thread_id)}}
    end
  end

  # An agent settling its own thread during its turn (Upstream #17145): the turn asking
  # is still running, so the request is kept on the thread (`settleRequest`) and carried
  # out when the turn ends (`requested_settle/5`). With no turn running it settles, or
  # is refused, at once.
  def dispatch(
        %{"type" => "thread.settle", "whenTurnEnds" => true, "threadId" => thread_id} = command
      ) do
    at = Entities.now()

    result =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        if settle_waits?(state, StreamState.get(state, "thread")[thread_id]),
          # A repeated request in the same instant changes nothing (`upsert/4` is nil).
          do:
            {List.wrap(
               upsert(
                 state,
                 "thread",
                 thread_id,
                 &Map.put(&1, "settleRequest", %{"requestedAt" => at})
               )
             ), :waits},
          else: {[], :now}
      end)

    case result do
      :waits -> {:ok, %{"sequence" => sequence(thread_id), "settlesWhenTurnEnds" => true}}
      :now -> dispatch(Map.delete(command, "whenTurnEnds"))
      error -> error
    end
  end

  # Commands that set fields on the thread itself.
  def dispatch(%{"type" => type, "threadId" => thread_id} = command)
      when type in @thread_updates do
    at = Entities.now()

    result =
      archive_lease(type, thread_id, fn ->
        HalC2.Streams.transact(thread_id, :thread, &thread_update(&1, command, thread_id, at))
      end)

    with {:ok, moved, extra, cancelled_runs} <- result do
      # The runs the delete or archive ended are heard first, by the turn triggers
      # armed as it committed: the clean-up after can fail, and a retry ends none. An
      # archive ends only runs that never started, so they have no answer.
      heard =
        if cancelled_runs != [] do
          armed = turn_triggers()
          answer = if type == "thread.archive", do: [answer: ""], else: []

          for run_id <- cancelled_runs,
              do:
                notify_turn_finished(
                  thread_id,
                  run_id,
                  "cancelled",
                  [finished_at: at, armed: armed] ++ answer
                )
        else
          []
        end

      if type == "thread.metadata.update" and command["regenerateTitle"] == true,
        do: regenerate_title(thread_id)

      if type == "thread.metadata.update" and
           (is_map_key(command, "worktreePath") or is_map_key(command, "branch")),
         do: HalC2.Orchestration.Delegation.checkout_changed(thread_id)

      if type == "thread.delete" do
        HalC2.WorktreeSetup.superseded(thread_id)
        stop_runtimes(thread_id)
        HalC2.Orchestration.NativeSubagent.settle_children(thread_id, "cancelled")
        # Work the thread still had waiting dies with it; cleaning up its
        # terminals and attached files is recorded work that outlives a
        # restart (`HalC2.Orchestration.Effects`).
        HalC2.Orchestration.Effects.cancel_thread(thread_id)
        HalC2.Orchestration.Effects.drop_thread(thread_id)
        # Browser tabs live in memory only, so there is nothing to record.
        HalC2.Preview.close_thread(thread_id)
        HalC2.Orchestration.Effects.enqueue(thread_id, "terminal.cleanup", %{})
        HalC2.Orchestration.Effects.enqueue(thread_id, "attachment.cleanup", %{})
        HalC2.Orchestration.Effects.enqueue(thread_id, "device.cleanup", %{}, "device")
        # On its own lane: ending a task's run waits on that run's thread.
        HalC2.Orchestration.Effects.enqueue(thread_id, "scheduled-tasks.cleanup", %{}, "tasks")

        # Its side chats go with it, on a lane of their own: each is a thread to stop.
        if SideChat.of(thread_id) != [] do
          HalC2.Orchestration.Effects.enqueue(thread_id, "side-chats.cleanup", %{}, "side-chats")
        end

        # A page that asked this thread to work says it no longer is.
        HalC2.Streams.Tasks.start(fn -> HalC2.Space.PageAgent.report(thread_id) end)
        Enum.each(heard, &notify_again/1)
        # A run it ended reports its task; with none, nothing else would end that.
        HalC2.Streams.Tasks.start(fn ->
          HalC2.Orchestration.Delegation.child_gone(thread_id)
        end)

        # Nor would the plugin that started the thread: the delete ended the run, so its
        # turn does not (`TurnWriter`).
        runs = StreamState.get(HalC2.Streams.state(thread_id), "run")

        for run_id <- cancelled_runs,
            do: tell_plugin(thread_id, "cancelled", started: runs[run_id]["startedAt"] != nil)
      end

      # Archiving is a terminal detach: the thread's agent loses its tools at
      # once, not at the credential's idle lapse. Deleting keeps the
      # credential so its calls can be answered "the calling thread is gone"
      # (`stop_session/1` below).
      if type == "thread.archive", do: HalC2.Mcp.revoke(thread_id)

      # An archived thread keeps nothing running: its terminals close with their saved
      # output, and an idle session stops, ending the background work it left (a
      # running turn keeps its session until it ends). The terminals close before the
      # reply, on their own lane rather than behind provider work, and only while the
      # archive this command made stands (`at`, not the thread as read now, which an
      # unarchive may already have cleared). Its devices are released behind the reply,
      # which a device host that does not answer would hold up.
      if type == "thread.archive" do
        for run_id <- cancelled_runs, do: cancelled_before_start(thread_id, run_id)
        Enum.each(heard, &notify_again/1)

        HalC2.Orchestration.Effects.enqueue(
          thread_id,
          "device.cleanup",
          %{"archivedAt" => at},
          "device"
        )

        HalC2.Orchestration.Effects.run_now(
          thread_id,
          "terminal.cleanup",
          %{"archivedAt" => at},
          nil,
          "terminal"
        )

        release_session(thread_id, "Thread archived.")
      end

      if type == "thread.settle", do: thread_settled(thread_id)

      if type == "thread.runtime-mode.set" do
        runtime_mode_changed(thread_id, command["runtimeMode"])
        # What waited for a mode the machine's policy allows goes on.
        if Limits.max_mode(), do: start_next(thread_id)
      end

      if type == "thread.model-selection.set",
        do: selection_changed(thread_id, command["modelSelection"])

      # The archived threads are read from the sidebar rows, which a stream writes a
      # moment after its events: this one is in place before the reply, so a client
      # that lists them next sees the change.
      if type in ~w(thread.archive thread.unarchive thread.delete thread.runtime-mode.set),
        do: HalC2.Streams.flush_shell(thread_id)

      # Any of these can end the resume a delegated child waits for, and its task with it.
      HalC2.Orchestration.Delegation.resume_dropped(thread_id)

      {:ok,
       %{"sequence" => sequence(thread_id)}
       |> Map.merge(shell_version(type))
       |> Map.merge(revised(moved))
       |> Map.merge(extra)}
    end
  end

  # A queued message steers the running turn when its provider can take it; otherwise
  # it goes first and the run is interrupted, which starts it next.
  def dispatch(%{"type" => "queued-message.promote-to-steer", "threadId" => thread_id} = command) do
    state = HalC2.Streams.state(thread_id)
    thread = StreamState.get(state, "thread")[thread_id]
    runs = StreamState.get(state, "run")
    queued = runs[command["queuedRunId"]]
    target = runs[command["targetRunId"]]
    message = queued && StreamState.get(state, "message")[queued["userMessageId"]]

    cond do
      thread == nil ->
        {:error, "unknown thread #{thread_id}"}

      thread["archivedAt"] != nil or thread["deletedAt"] != nil ->
        {:error, "Thread #{thread_id} is not active."}

      queued["status"] != "queued" ->
        {:error, "Queued run #{command["queuedRunId"]} is not queued."}

      agent_message?(message) ->
        users_run(state, queued["id"], "promoted to Steer")

      # It keeps its place, and its hold.
      Enum.any?(Map.values(runs), &stopping?(state, &1)) ->
        {:error, @stopping}

      # Steered in or started next, it would run with more than the policy allows.
      refusal = Limits.turn_refusal(thread["runtimeMode"]) ->
        {:error, refusal}

      # Steered in or started next, it would run on a provider the project turned off.
      reason =
          HalC2.Settings.provider_off(
            thread["projectId"],
            queued["providerInstanceId"] || "codex"
          ) ->
        {:error, reason}

      # Sent now during a compaction or sign-out, it cannot steer that turn: the turn
      # is stopped instead and the message runs next (upstream #25837).
      message && maintenance(message) == nil && target && target["status"] in @active_statuses &&
          steer_refusal(state, target, message) != nil ->
        restart_promoted(thread_id, command)

      Enum.any?(Map.values(runs), &(&1["status"] in @active_statuses)) and
          GoalCommand.of(message, driver_for(queued["providerInstanceId"] || "codex")) != nil ->
        promote_goal(thread_id, command)

      reason =
          target && target["status"] in @active_statuses && steer_refusal(state, target, message) ->
        {:error, reason}

      message && target && target["status"] in @active_statuses &&
          steerable?(target, queued["providerInstanceId"]) ->
        promote(thread_id, queued, target, message, command)

      true ->
        restart_promoted(thread_id, command)
    end
  end

  # "Send now" on a thread with no turn running: the queued message starts ahead of
  # the rest of the queue, which keeps its order and stays held if it was. A turn
  # that started meanwhile leaves the message queued, and starts no second turn.
  def dispatch(%{"type" => "queued-run.start", "threadId" => thread_id, "runId" => run_id}) do
    with :ok <- unarchived(thread_id),
         :ok <- users_run(HalC2.Streams.state(thread_id), run_id, "started") do
      case HalC2.Streams.transact(thread_id, :thread, &decide_next(&1, thread_id, run_id)) do
        {:ok, turn} ->
          begin_turn(thread_id, turn)
          {:ok, %{"sequence" => sequence(thread_id)}}

        _idle ->
          {:error, not_started(thread_id, run_id)}
      end
    end
  end

  # After a restart the queue waits until the user resumes it. The limit recovery's
  # resume names the stopped run it continues (`usageLimitContinuationOfRunId`), which
  # the run it starts carries, as a resume's message does (`TurnWriter`'s `kept_reset/3`).
  def dispatch(%{"type" => "queue.resume", "threadId" => thread_id} = command) do
    continued = command["usageLimitContinuationOfRunId"]

    with :ok <- unarchived(thread_id),
         {:ok, result} <-
           queue_change(thread_id, fn state ->
             if refusal =
                  continuation_refusal(state, command) || awaited(state, thread_id) ||
                    over_limit(state, thread_id) do
               {:error, refusal}
             else
               for {run, index} <- Enum.with_index(queued_runs(state)),
                   do:
                     upsert(state, "run", run["id"], fn run ->
                       run = Map.put(run, "queueHeld", false)

                       if index == 0 and is_binary(continued),
                         do: Map.put(run, "usageLimitContinuationOfRunId", continued),
                         else: run
                     end)
             end
           end) do
      start_next(thread_id)
      {:ok, result}
    end
  end

  # An approval's decision, or answers to questions (`answers`, by question id), whose
  # context links (`context`, as a message's) go to the provider with them.
  # A request that can no longer be answered (`not_resumable`) refuses with its reason,
  # before anything reaches a provider; so do answers the provider could not use.
  def dispatch(%{"type" => "runtime-request.respond", "threadId" => thread_id} = command) do
    request = HalC2.Streams.get(thread_id, "runtime-request", command["requestId"])

    with :not_secret <- answer_secret(thread_id, request, command),
         :ok <- HalC2.ComposerContext.check(command["context"]),
         :ok <- answerable(thread_id, request, command),
         :ok <- answer_within_limits(command) do
      command = plain_answers(command)

      if request && HalC2.Orchestration.TurnWriter.message_request?(request) do
        answer_with_message(thread_id, request, command)
      else
        with :ok <- answer_given(request, command),
             {:ok, response} <- response(thread_id, command) do
          case respond(thread_id, command["requestId"], response) do
            # An answer nobody took (a retry of one already taken) gives its copies back.
            {:error, _} = refused ->
              release_answers(
                command["attachmentsByQuestionId"] || %{},
                response["questionAnswer"]["attachmentsByQuestionId"] || %{}
              )

              refused

            # A token refresh is a client's answer, not the user's, and leaves a snoozed
            # thread parked (`Settlement.snoozed?/2`).
            sent ->
              if request["kind"] != "auth_refresh", do: end_snooze(thread_id)

              sent
          end
        end
      end
    end
  end

  # Closing questions without answering them. Every provider is told a live question
  # was dismissed (each runtime's `respond/3` takes `%{"dismissed" => true}`), and why
  # when the MC did it with a `"reason"` for the agent (`TurnWriter.open_question/3`).
  def dispatch(%{"type" => "thread.user-input.dismiss", "threadId" => thread_id} = command) do
    case HalC2.Streams.get(thread_id, "runtime-request", command["requestId"]) do
      %{"status" => "pending"} = request ->
        cond do
          SecretRequests.secret?(request) ->
            with :ok <- SecretRequests.dismiss(thread_id, request),
                 do: {:ok, %{"sequence" => sequence(thread_id)}}

          HalC2.Orchestration.TurnWriter.message_request?(request) ->
            HalC2.Streams.transact(thread_id, :thread, fn state ->
              {resolve_message_request(state, request, "cancelled", nil), :ok}
            end)

            {:ok, %{"sequence" => sequence(thread_id)}}

          true ->
            respond(
              thread_id,
              command["requestId"],
              Map.merge(%{"dismissed" => true}, Map.take(command, ["reason"]))
            )
        end

      # One the thread has no record of is the runtimes' to refuse.
      nil ->
        respond(thread_id, command["requestId"], %{"dismissed" => true})

      _ ->
        {:error, @answered}
    end
  end

  # Delegated tasks (`HalC2.Orchestration.Delegation`).
  def dispatch(%{"type" => "delegated_task." <> _, "parentThreadId" => thread_id} = command) do
    result =
      case command["type"] do
        "delegated_task.request" ->
          HalC2.Orchestration.Delegation.request(command)

        "delegated_task.wake-policy" ->
          HalC2.Orchestration.Delegation.wake_policy(command)

        "delegated_task.completion-delivery." <> _ ->
          HalC2.Orchestration.Delegation.resolve_delivery(command)

        type ->
          {:error, "#{type} is not supported by this MC yet"}
      end

    with :ok <- result, do: {:ok, %{"sequence" => sequence(thread_id)}}
  end

  def dispatch(%{"type" => "notification.delivery.accept", "threadId" => thread_id} = command) do
    with :ok <- HalC2.Orchestration.Delegation.accept_delivery(command),
         do: {:ok, %{"sequence" => sequence(thread_id)}}
  end

  # Prepared runs: a workspace being made ready before the run's first turn.
  def dispatch(
        %{"type" => "prepared-run." <> action, "threadId" => thread_id, "runId" => run_id} =
          command
      ) do
    result =
      case action do
        "progress" ->
          progress_prepared(thread_id, run_id, command["phase"])

        "fail" ->
          fail_prepared(thread_id, run_id, "failed", command["failure"])

        # A run that was released but could not start says why (its provider is off).
        "release" ->
          case release_prepared(thread_id, run_id) do
            {:error, "the run is not waiting for its workspace"} ->
              {:error, not_preparing(run_id)}

            released ->
              released
          end

        _ ->
          {:error, "prepared-run.#{action} is not supported by this MC yet"}
      end

    with ok when ok in [:ok, {:ok, :ok}] <- result,
         do: {:ok, %{"sequence" => sequence(thread_id)}}
  end

  def dispatch(%{"type" => type}), do: {:error, "#{type} is not supported by this MC yet"}

  # A question the provider asked without waiting (Codex's async questions) has no
  # provider call to answer: its answer is a user message.
  # The promoted message joins the running turn before the provider is asked to take
  # it, as a steer does (`reserve_steer/3`): a second promote finds its run no longer
  # queued, and the message sits ahead of the answer. A refusal puts it back in the
  # queue, first, and interrupts the turn, which starts it next (`unpromote/5`).
  defp promote(thread_id, queued, target, message, command) do
    promoted =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        runs = StreamState.get(state, "run")
        # As it is now: a queued message can be edited until it leaves the queue.
        message = StreamState.get(state, "message")[message["id"]]

        if message != nil and runs[queued["id"]]["status"] == "queued" and
             runs[target["id"]]["status"] in @active_statuses do
          at = Entities.now()
          # What was picked when it was queued (upstream #23240), kept on its run.
          picked = queued_selection(runs[queued["id"]])

          changes =
            Enum.reject(
              [
                upsert(
                  state,
                  "run",
                  queued["id"],
                  &Map.merge(&1, %{
                    "status" => "cancelled",
                    "queuePosition" => nil,
                    "completedAt" => at
                  })
                ),
                upsert(state, "message", message["id"], &Map.put(&1, "runId", target["id"])),
                steered_selection(state, thread_id, picked)
              ] ++
                steer_changes(
                  state,
                  target,
                  message["id"],
                  message,
                  # A steer sent before its turn started (`steer_prepared/2`) was one.
                  if(queued["steersRunId"], do: "steer", else: "promoted_queued_to_steer"),
                  at
                ),
              &is_nil/1
            )

          # The queue closes up in the same step: the ask that follows can take as
          # long as its timeout, and the runs behind keep their places meanwhile.
          positions = with_changes(state, changes) |> renumber()
          changes = changes ++ Enum.reject(positions, &is_nil/1)
          {changes, {:promoted, message, picked, Selection.moved(state, thread_id, changes)}}
        else
          {[], runs[queued["id"]]["status"]}
        end
      end)

    case promoted do
      {:promoted, message, picked, moved} ->
        instance = target["providerInstanceId"] || "codex"
        # The running turn takes the promoted message's pick, as it does a steer's.
        input = steer_input(Map.merge(message, picked))

        case ask_steer(instance, thread_id, target["id"], input) do
          answer when answer in [:ok, :held] ->
            :ok =
              HalC2.Streams.transact(thread_id, :thread, &{written_over(&1, message), :ok})

            {:ok,
             Map.merge(
               %{"sequence" => sequence(thread_id), "confirmed" => answer == :ok},
               revised(moved)
             )}

          {:error, reason} ->
            refused =
              "#{HalC2.ThreadMove.provider_name(instance)} did not take the message into its running turn (#{reason})"

            unpromote = &unpromote(&1, thread_id, queued["id"], message["id"], target["id"])

            case HalC2.Streams.transact(thread_id, :thread, unpromote) do
              :queued ->
                restart_target(thread_id, target["id"])
                # A turn that ended while it was out of the queue did not start it.
                start_next(thread_id)
                {:ok, Map.merge(%{"sequence" => sequence(thread_id)}, revised(moved))}

              {:waits, why} ->
                {:error, "#{refused}, so it waits first in the queue. #{why}"}

              {:dropped, why} ->
                {:error, "#{refused}, and it was not queued again: #{why}"}
            end
        end

      "queued" ->
        restart_promoted(thread_id, command)

      _ ->
        {:error, "Queued run #{queued["id"]} is not queued."}
    end
  end

  # A queued goal command the user or a tool steers with goes first in the queue, and stops
  # the turn as one sent into it does (`goal_stops/4`). One that stops no turn starts as
  # the turn ends.
  defp promote_goal(thread_id, command) do
    queued_id = command["queuedRunId"]

    placed =
      queue_change(thread_id, fn state ->
        run = StreamState.get(state, "run")[queued_id]
        active = Enum.find(StreamState.list(state, "run"), &(&1["status"] in @active_statuses))
        # As it is now: a queued message can be edited until it leaves the queue.
        message = StreamState.fetch(state, "message", run["userMessageId"])
        instance = run["providerInstanceId"] || "codex"
        refusal = take_over_refusal(message, driver_for(instance))

        cond do
          run["status"] != "queued" ->
            {:error, "Queued run #{queued_id} is not queued."}

          refusal != nil ->
            {:error, refusal["message"]}

          stopping?(state, active) ->
            {:error, @stopping}

          true ->
            # A turn other than the one named is not this command's to stop (#403).
            named? = command["targetRunId"] in [nil, active["id"]]
            goal = GoalCommand.of(message, driver_for(instance))
            stops = if named?, do: goal_stops(state, active, goal, queued_id)
            goal_first(state, queued_id, stops)
        end
      end)

    with {:ok, result} <- placed do
      state = HalC2.Streams.state(thread_id)

      # What the change above decided: the turn it stops names it.
      case Enum.find(StreamState.list(state, "run"), &(&1["status"] in @active_statuses)) do
        %{"steeredByRunId" => ^queued_id, "id" => active_id} ->
          dispatched(thread_id, command, {:ok, {:restart, active_id, queued_id}})

        _ ->
          # A turn that ended meanwhile did not start it if it was held.
          start_next(thread_id)
          {:ok, result}
      end
    end
  end

  # The refused message back on its own run, queued again and first, in one transaction:
  # the thread may have changed while the provider was asked. An archived or deleted
  # thread cancelled its queue meanwhile, and the run stays cancelled. A thread that is
  # moving got there after the turn ended (moves wait for a turn to end), and keeps the
  # message first in its queue without starting it. A thread that has moved keeps only
  # a forwarding record here, so nothing queued here runs: the run stays cancelled too,
  # and the sender is told to send it again on the destination.
  defp unpromote(state, thread_id, run_id, message_id, target_id) do
    thread = StreamState.get(state, "thread")[thread_id]
    message = StreamState.get(state, "message")[message_id]

    if message == nil or message["runId"] != target_id do
      {[], {:dropped, "it left the turn meanwhile."}}
    else
      released = [
        upsert(state, "message", message_id, &Map.put(&1, "runId", run_id)),
        {"turn-item", "turn-item:user:#{message_id}", Patch.delete()}
      ]

      cond do
        thread["deletedAt"] != nil ->
          {Enum.reject(released, &is_nil/1), {:dropped, "the thread was deleted."}}

        thread["archivedAt"] != nil ->
          {Enum.reject(released, &is_nil/1), {:dropped, "the thread was archived."}}

        is_map(thread["movedTo"]) ->
          {Enum.reject(released, &is_nil/1),
           {:dropped,
            "the thread has moved to #{thread["movedTo"]["label"]}; send it again there."}}

        true ->
          requeued =
            Enum.reject(
              [
                upsert(
                  state,
                  "run",
                  run_id,
                  &Map.merge(&1, %{"status" => "queued", "completedAt" => nil})
                )
                | released
              ],
              &is_nil/1
            )

          positions = with_changes(state, requeued) |> first_in_queue(run_id)

          # Queued again, the message interrupts the target and runs next (the
          # caller restarts it), so the target ends steered by it.
          case queue_waits(thread) do
            :queued ->
              changes = requeued ++ Enum.reject(positions, &is_nil/1)
              steered = steered_by(state, target_id, run_id)

              {changes ++ Enum.reject([steered, unheld(state, changes, run_id)], &is_nil/1),
               :queued}

            waits ->
              {requeued ++ Enum.reject(positions, &is_nil/1), waits}
          end
      end
    end
  end

  defp queue_waits(%{"moving" => %{"label" => to}} = thread),
    do: {:waits, "#{thread["title"]} is moving to #{to}. Try again once it has arrived."}

  defp queue_waits(_thread), do: :queued

  # A card's secret goes to its file and nowhere else, so none of what follows for an
  # answer (its record, its links, the provider) sees it.
  defp answer_secret(thread_id, request, command) do
    if SecretRequests.secret?(request) do
      with :ok <- SecretRequests.answer(thread_id, request, command) do
        end_snooze(thread_id)
        {:ok, %{"sequence" => sequence(thread_id)}}
      end
    else
      :not_secret
    end
  end

  # The user is back in the thread: answering ends its snooze, as a message does
  # (`woken/3`).
  defp end_snooze(thread_id) do
    if HalC2.Streams.get(thread_id, "thread", thread_id)["snoozedUntil"] != nil,
      do: dispatch(%{"type" => "thread.unsnooze", "threadId" => thread_id})
  end

  # Whether `command` can answer `request` (nil when the thread has none by its id;
  # the runtimes refuse that one). Files go only to a question still pending that
  # takes more than its fixed choices. An answer by message sent again finds its question
  # closed, and says itself whether it was taken (`answer_with_message/3`).
  defp answerable(thread_id, request, command) do
    attached =
      for {question, [_ | _]} <- command["attachmentsByQuestionId"] || %{}, do: question

    cond do
      match?(%{"responseCapability" => %{"type" => "not_resumable"}}, request) ->
        {:error, request["responseCapability"]["reason"]}

      not answers_shape?(command["answers"]) ->
        {:error, "Each answer must be text or a list of chosen options."}

      Map.has_key?(command, "feedback") ->
        feedback_answerable(request, command)

      attached == [] ->
        :ok

      request == nil or
          (request["status"] != "pending" and
             not HalC2.Orchestration.TurnWriter.message_request?(request)) ->
        {:error, "This question is no longer pending."}

      Enum.any?(questions(thread_id, request), fn question ->
        question["id"] in attached and question["allowCustomAnswer"] == false
      end) ->
        {:error, "This question does not accept file references."}

      true ->
        :ok
    end
  end

  # Feedback declines an approval and tells the agent why, as text only. It goes only
  # where the provider hands it to the agent (a Claude tool approval, which may be a
  # subagent's); anything else is refused, so the client keeps the user's draft.
  defp feedback_answerable(request, command) do
    feedback = command["feedback"]

    cond do
      not is_binary(feedback) or String.trim(feedback) == "" ->
        {:error, "Feedback must be text."}

      command["decision"] not in [nil, "decline"] ->
        {:error, "Feedback goes with declining the approval."}

      request == nil or request["status"] != "pending" ->
        {:error, "This approval is no longer pending."}

      request["kind"] not in ["command", "file-change", "file-read"] or
          get_in(request, ["nativeRequestRef", "driver"]) != "claudeAgent" ->
        {:error, "This approval cannot take feedback."}

      true ->
        :ok
    end
  end

  # Answers by question id: text, or the options chosen (as a list, or as Codex's
  # `%{"answers" => [...]}`).
  defp answers_shape?(nil), do: true

  defp answers_shape?(%{} = answers) do
    Enum.all?(answers, fn
      {_id, answer} when is_binary(answer) -> true
      {_id, %{"answers" => list}} when is_list(list) -> Enum.all?(list, &is_binary/1)
      {_id, list} when is_list(list) -> Enum.all?(list, &is_binary/1)
      _ -> false
    end)
  end

  defp answers_shape?(_answers), do: false

  # OpenCode is told nothing the client left out: a question needs answers (closing one is
  # `thread.user-input.dismiss`) and an approval a decision, as in T3 Code's OpenCode
  # adapter. Any other provider's approval without a decision is declined (`response/2`).
  defp answer_given(
         %{"id" => "runtime-request:opencode:" <> _ = id, "status" => "pending"} = request,
         command
       ) do
    cond do
      request["kind"] == "user_input" ->
        if is_map(command["answers"]),
          do: :ok,
          else: {:error, "OpenCode question request #{id} requires answers"}

      command["decision"] == nil and command["feedback"] == nil ->
        {:error, "OpenCode approval request #{id} requires a decision"}

      true ->
        :ok
    end
  end

  defp answer_given(_request, _command), do: :ok

  # Options chosen in Codex's own shape are the same answer as their list, which is
  # what every runtime, the transcript and the recorded answer are given.
  defp plain_answers(%{"answers" => %{} = answers} = command) do
    plain =
      Map.new(answers, fn
        {id, %{"answers" => list}} -> {id, list}
        answer -> answer
      end)

    %{command | "answers" => plain}
  end

  defp plain_answers(command), do: command

  defp questions(thread_id, request) do
    (HalC2.Streams.get(thread_id, "turn-item", question_item(request)) || %{})["questions"] ||
      []
  end

  # The answer resolves the request and goes to the provider as a message, its files with
  # it: into the running turn when there is one to steer, else as the thread's next turn.
  # A message the thread cannot take, such as one with a file that was never uploaded,
  # leaves the question waiting for an answer. Sending the same answer again changes
  # nothing.
  defp answer_with_message(thread_id, request, command) do
    state = HalC2.Streams.state(thread_id)
    item = StreamState.get(state, "turn-item")[question_item(request)] || %{}
    answers = command["answers"] || %{}
    questions = item["questions"] || []
    attached = command["attachmentsByQuestionId"] || %{}

    # In the order asked, as the message lists them.
    files =
      Enum.sort_by(attached, fn {id, _files} -> Enum.find_index(questions, &(&1["id"] == id)) end)

    # Each question with its answer, in the order asked; an optional question left
    # blank is left out.
    replies =
      questions
      |> Enum.map(&reply(&1, answers[&1["id"]], attached[&1["id"]] || []))
      |> Enum.reject(&(&1 == :skip))

    message_id = "async-answer:" <> request["id"]

    cond do
      request["status"] != "pending" ->
        if StreamState.fetch(state, "message", message_id),
          do: {:ok, %{"sequence" => sequence(thread_id)}},
          else: {:error, @answered}

      Enum.any?(replies, &is_nil/1) or (replies == [] and questions == []) ->
        {:error, "Answer each question before sending."}

      replies == [] ->
        {:error, "Enter an answer before sending."}

      true ->
        context = answer_context(command)

        # Into the running turn only when its provider takes messages mid-turn, and
        # behind it when the provider refuses this one; otherwise behind it, never
        # interrupting it.
        running? =
          state
          |> StreamState.list("run")
          |> Enum.any?(&(&1["status"] == "running" and steerable?(&1)))

        # Before the message is decided, as for any message.
        HalC2.Orchestration.Rollback.finish_left(thread_id)

        message =
          %{
            "type" => "message.dispatch",
            "commandId" => command["commandId"],
            "threadId" => thread_id,
            "messageId" => message_id,
            "text" => Enum.join(replies, "\n\n"),
            "attachments" => Enum.flat_map(files, fn {_question, files} -> files end),
            "createdBy" => "user",
            "creationSource" => "server",
            "contextChecked" => true
          }
          |> Map.merge(
            if(running?,
              do: %{"deliveryIntent" => "auto"},
              else: %{"dispatchMode" => %{"type" => "queue_after_active"}}
            )
          )
          |> then(&if(context, do: Map.put(&1, "context", context), else: &1))

        send_claimed(thread_id, message, &answered(&1, &2, request, answers, files))
    end
  end

  # The changes that resolve `request` as `message`, claimed, answers it, for the
  # transaction that writes the message. The question keeps the files it was given, by
  # the names the message has them under.
  defp answered(state, message, request, answers, files) do
    current = StreamState.get(state, "runtime-request")[request["id"]]

    cond do
      # Sent before, with its question.
      StreamState.fetch(state, "message", message["messageId"]) ->
        {:ok, []}

      current["status"] != "pending" ->
        {:error, @answered}

      true ->
        {files, _folded} =
          Enum.map_reduce(files, message["attachments"], fn {question, files}, claimed ->
            {own, rest} = Enum.split(claimed, length(files))
            {{question, own}, rest}
          end)

        answer =
          %{"requestId" => request["id"], "answers" => answers}
          |> then(
            &if(files == [],
              do: &1,
              else: Map.put(&1, "attachmentsByQuestionId", Map.new(files))
            )
          )
          |> then(&if(c = answer_context(message), do: Map.put(&1, "context", c), else: &1))

        {:ok, resolve_message_request(state, current, "resolved", answer)}
    end
  end

  # The question and its answer, as the agent reads it, with the names of the answer's
  # files; nil for a required question left unanswered, `:skip` for an optional one.
  defp reply(question, answer, files) do
    text =
      case answer do
        list when is_list(list) -> Enum.join(list, ", ")
        answer when is_binary(answer) -> answer
        _ -> ""
      end
      |> String.trim()

    attached = if files != [], do: "Attached: " <> Enum.map_join(files, ", ", & &1["name"])

    cond do
      text != "" or attached != nil ->
        [question["question"], text, attached]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join("\n")

      question["required"] == false ->
        :skip

      true ->
        nil
    end
  end

  # A pending request a provider waits on. A question answered with a message holds
  # nothing up.
  defp blocking_request?(state, which \\ fn _ -> true end) do
    Enum.any?(
      StreamState.list(state, "runtime-request"),
      &(&1["status"] == "pending" and not HalC2.Orchestration.TurnWriter.message_request?(&1) and
          which.(&1))
    )
  end

  # A question's item is named after its node, whatever names them: this MC
  # (`node:approval:...`) or a thread imported from an earlier install
  # (`node:provider:...`).
  defp question_item(request),
    do: String.replace_prefix(request["nodeId"] || "", "node:", "turn-item:")

  @doc """
  Dismisses the questions of `thread_id` still open for a message (asked without
  stopping the turn); the questions a turn waits on end with the turn.
  """
  def dismiss_questions(thread_id) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      changes =
        for request <- StreamState.list(state, "runtime-request"),
            request["status"] == "pending",
            HalC2.Orchestration.TurnWriter.message_request?(request),
            change <- resolve_message_request(state, request, "cancelled", nil),
            do: change

      {changes, :ok}
    end)
  end

  # Whether the user wrote `message` (a stored message, or a `message.dispatch` command):
  # typed (`HalC2.Search.typed?/2`), and not one the MC sent as the user, such as the
  # continuation after a usage limit.
  defp user_wrote?(message, thread) do
    HalC2.Search.typed?(Map.put_new(message, "role", "user"), thread) and
      message["createdBy"] in [nil, :null, "user"] and
      message["usageLimitContinuationOfRunId"] in [nil, :null]
  end

  # The changes that close the questions the agent asked in the background (answered with
  # a message) still open from before the user wrote to the thread. `written` says when:
  # `{:created, seq, ms}` for a message in the stream (`written/2`), unix ms for one
  # read back at start, nil for none. A question asked after the message stays open:
  # the user did not see it. The agent reads what the user wrote, so that is the answer.
  # They close as a dismissed question does, saying so (`closedBy`), never as answered
  # with answers nobody gave.
  defp close_written_over(_state, nil), do: []

  defp close_written_over(state, written) do
    for request <- StreamState.list(state, "runtime-request"),
        request["status"] == "pending",
        HalC2.Orchestration.TurnWriter.message_request?(request),
        asked_before?(state, request, written),
        change <-
          resolve_message_request(state, request, "cancelled", nil, %{"closedBy" => "message"}),
        do: change
  end

  # A question with no seq of its own (one from before a stream's v1 migration) goes
  # by the clock.
  defp asked_before?(state, request, {:created, written, ms}) do
    case StreamState.created(state, "runtime-request", request["id"]) do
      nil -> asked_before?(state, request, ms)
      asked -> asked < written
    end
  end

  defp asked_before?(_state, request, written) when is_integer(written) do
    case HalC2.Projection.JS.epoch_ms(request["createdAt"]) do
      asked when is_integer(asked) -> asked < written
      nil -> false
    end
  end

  defp asked_before?(_state, _request, nil), do: false

  # When the user wrote `message`, a message of the stream, for `close_written_over/2`:
  # its seq, and its time for a question with no seq.
  defp written(state, message) do
    if seq = StreamState.created(state, "message", message["id"]),
      do: {:created, seq, HalC2.Projection.JS.epoch_ms(message["createdAt"])}
  end

  @doc """
  The changes that close what a message the user writes closes, for a thread whose
  questions asked in the background stayed open while the user wrote to it, as they did
  before a message closed them: those asked before the newest message the user wrote
  and the agent got, cold ones included (a run of the MC's own messages can push it out
  of memory). One whose run has not started, still queued or refused before its
  provider took it, closes nothing (`run_taken/2`).
  """
  def close_stale_questions(state, thread_id) do
    thread = StreamState.get(state, "thread")[thread_id] || %{}

    # A message is in the run it went to last: a queued one promoted into the running
    # turn is in that turn, though the run it was queued as never started.
    unstarted =
      for run <- StreamState.all(state, "run"),
          run["startedAt"] in [nil, :null],
          into: MapSet.new(),
          do: run["id"]

    delivered =
      for message <- StreamState.all(state, "message"),
          not MapSet.member?(unstarted, message["runId"]),
          user_wrote?(message, thread),
          do: message

    # Ordered as the live close orders them, by when each entered the stream, while the
    # newest is in memory (the window keeps the newest); by the clock otherwise, which
    # cannot tell a question asked in the same millisecond apart.
    written =
      case Enum.flat_map(delivered, &List.wrap(written(state, &1))) do
        [] ->
          delivered
          |> Enum.map(&HalC2.Projection.JS.epoch_ms(&1["createdAt"]))
          |> Enum.filter(&is_integer/1)
          |> Enum.max(fn -> nil end)

        seqs ->
          Enum.max_by(seqs, fn {:created, seq, _ms} -> seq end)
      end

    close_written_over(state, written)
  end

  defp resolve_message_request(state, request, status, answer, closed \\ %{}) do
    at = Entities.now()
    item_status = if status == "resolved", do: "completed", else: "cancelled"

    [
      upsert(state, "runtime-request", request["id"], fn request ->
        request
        |> Map.merge(%{"status" => status, "resolvedAt" => at})
        |> Map.merge(closed)
        |> then(&if(answer, do: Map.put(&1, "answers", answer["answers"]), else: &1))
      end),
      upsert(state, "turn-item", question_item(request), fn
        nil ->
          nil

        item ->
          item
          |> Map.merge(%{"status" => item_status, "completedAt" => at, "updatedAt" => at})
          |> then(&if(answer, do: Map.put(&1, "questionAnswer", answer), else: &1))
      end)
    ]
    |> Enum.filter(&is_tuple/1)
  end

  # A provider gets every question's files in one answer, so its limits are on them all.
  defp answer_within_limits(command) do
    command["attachmentsByQuestionId"]
    |> Kernel.||(%{})
    |> Enum.flat_map(fn {_question, attachments} -> List.wrap(attachments) end)
    |> HalC2.Attachments.within_limits()
  end

  defp response(thread_id, %{"answers" => %{} = answers} = command) do
    by_question = command["attachmentsByQuestionId"] || %{}

    claimed =
      Enum.reduce_while(by_question, {:ok, %{}}, fn {question, attachments}, {:ok, acc} ->
        case HalC2.Attachments.claim(thread_id, attachments) do
          {:ok, claimed} ->
            {:cont, {:ok, Map.put(acc, question, claimed)}}

          # None of the answer's uploads stay claimed, whichever question held them.
          {:error, message} ->
            release_answers(by_question, acc)
            {:halt, {:error, message <> " Attach it again."}}
        end
      end)

    with {:ok, claimed} <- claimed do
      context = answer_context(command)

      answer =
        %{
          "requestId" => command["requestId"],
          "answers" => answers,
          "attachmentsByQuestionId" => claimed
        }
        |> then(&if(context, do: Map.put(&1, "context", context), else: &1))

      provider_answers =
        answers
        |> answers_with_context(context)
        |> with_attachment_paths(claimed)

      {:ok, %{"answers" => provider_answers, "questionAnswer" => answer}}
    end
  end

  defp response(_thread_id, %{"feedback" => feedback}),
    do: {:ok, %{"decision" => "decline", "feedback" => String.trim(feedback)}}

  # An agent's decision (`"byAgent"`) says so: it is not the user's to allow more by.
  defp response(_thread_id, command) do
    decided = %{"decision" => command["decision"] || "decline"}
    {:ok, if(command["byAgent"] == true, do: Map.put(decided, "byAgent", true), else: decided)}
  end

  defp release_answers(by_question, claimed) do
    for {question, copies} <- claimed,
        do: HalC2.Attachments.release(by_question[question], copies)

    :ok
  end

  # The records an answer's context links point at (`context`, as a message carries
  # them), or nil for none.
  defp answer_context(%{"context" => %{} = context}), do: context
  defp answer_context(_command), do: nil

  # Typed text with context links reads as a message with them does
  # (`HalC2.ComposerContext.for_provider/2`): a marker in place of each link and the
  # records in full after it, so every provider gets them in the answer itself.
  defp answers_with_context(answers, nil), do: answers

  defp answers_with_context(answers, context) do
    Map.new(answers, fn
      {question, list} when is_list(list) ->
        {question, Enum.map(list, &answer_text(&1, context))}

      {question, answer} ->
        {question, answer_text(answer, context)}
    end)
  end

  defp answer_text(text, context) when is_binary(text),
    do: HalC2.ComposerContext.for_provider(text, context)

  defp answer_text(value, _context), do: value

  # Answers keep their provider's shape; files are named by where they are saved.
  defp with_attachment_paths(answers, claimed) do
    Enum.reduce(claimed, answers, fn
      {_question, []}, answers ->
        answers

      {question, attachments}, answers ->
        text =
          Enum.map_join(attachments, "\n", fn attachment ->
            "Attached #{attachment["type"] || "file"} #{JSON.encode!(attachment["name"])}: " <>
              JSON.encode!(HalC2.Attachments.path(attachment) || "")
          end)

        Map.put(
          answers,
          question,
          case answers[question] do
            list when is_list(list) -> list ++ [text]
            answer when is_binary(answer) and answer != "" -> answer <> "\n\n" <> text
            _ -> text
          end
        )
    end)
  end

  @doc """
  Releases every live session that runs on one of `instances`, as `release_session/3`
  does a whole thread's, so the thread's next message there starts the provider again
  with what settings hold then. A session the thread has on another provider, whose
  background work may still run, is left alone. A thread mid-turn keeps its session until
  the turn ends, and is released then (`release_marked/1`). Returns the threads with a
  session released now.
  """
  def release_instances(instances, reason \\ nil) do
    for registry <- @session_registries,
        Process.whereis(registry) != nil,
        {thread_id, pid} <-
          Registry.select(registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}]),
        runs_on?(thread_id, registry, instances),
        release_or_mark(thread_id, pid, reason) == :ok,
        uniq: true,
        do: thread_id
  end

  # The mark goes first: a turn that ends between it and the release finds it. It holds
  # what an earlier mark of the thread was still to stop too.
  defp release_or_mark(thread_id, pid, reason) do
    mark = IdleSessions.mark(thread_id, [pid], reason)
    pids = with {_, _, pids, _} <- mark, do: pids, else: (nil -> [pid])

    case release_only(thread_id, pids, reason) do
      :ok ->
        IdleSessions.unmark(mark)
        :ok

      busy ->
        busy
    end
  end

  @doc """
  Releases the thread's session `release_instances/2` found mid-turn, now that the turn
  ended, so its next turn starts the provider with what settings hold. A session that
  stopped since (none of its runtimes is left) needs nothing; one that took another
  turn first stays marked for that turn's end. A turn that starts before this runs
  releases it itself (`leave_marked/2`).

  An archived thread's session stops at its turn's end too, as archiving an idle one
  stops it: nothing starts there until the user brings the thread back.
  """
  def release_marked(thread_id) do
    if (HalC2.Streams.get(thread_id, "thread", thread_id) || %{})["archivedAt"],
      do: release_session(thread_id, "Thread archived.")

    release_mark(thread_id, &release_only/3)
  end

  # The mark stays until its session stopped: taken off first, a turn starting while
  # the release ran would find no mark and go on in the old session.
  defp release_mark(thread_id, release) do
    case IdleSessions.marked(thread_id) do
      nil ->
        :ok

      {_, _, pids, reason} = mark ->
        if Enum.any?(pids, &Process.alive?/1) and release.(thread_id, pids, reason) == :busy,
          do: :busy,
          else: IdleSessions.unmark(mark)
    end
  end

  # Whether the thread's runtime in `registry` runs for one of `instances`. Instances of
  # one provider share the runtime, which is on the one of its last run that started, or of
  # one since that did not get that far, whatever the others' session records say.
  defp runs_on?(thread_id, registry, instances) do
    live =
      Enum.filter(
        instances,
        &(session_registry(runtime(&1)) == registry and live_on?(thread_id, &1))
      )

    live != [] and
      case last_instances(HalC2.Streams.state(thread_id), registry) do
        [] -> true
        last -> Enum.any?(live, &(&1 in last))
      end
  end

  defp last_instances(state, registry) do
    {since, started} =
      state
      |> StreamState.list("run")
      |> Enum.filter(
        &(&1["status"] != "queued" and
            session_registry(instance_runtime(run_instance(&1))) == registry)
      )
      |> Enum.sort_by(& &1["ordinal"], :desc)
      |> Enum.split_while(&(&1["startedAt"] == nil))

    Enum.map(since ++ Enum.take(started, 1), &run_instance/1)
  end

  defp live_on?(thread_id, instance) do
    match?(
      %{"status" => status} when status != "stopped",
      HalC2.Streams.get(
        thread_id,
        "provider-session",
        Entities.provider_session_id(instance, thread_id)
      )
    )
  end

  @doc """
  Stops an idle thread's provider processes and marks its sessions stopped; the
  next run starts them again and resumes the provider's thread. Refused while a
  run is active, and by a runtime that took a turn since. The background work the
  stopped sessions left running ends with them (`end_left_work/1`), and what waited on
  it is told (`Delegation.work_ended/1`).

  `busy?` reads the thread as the release commits, and refuses it too: a caller that
  chose the thread from what it read before asks again there.
  """
  def release_session(thread_id, reason \\ nil, busy? \\ fn _state -> false end),
    do: release_session(thread_id, reason, busy?, @session_registries, &stop_session/1)

  # `release_session/3` of the sessions the runtimes `pids` run, and no other.
  defp release_only(thread_id, pids, reason) do
    release_session(
      thread_id,
      reason,
      fn _state -> false end,
      registries_of(thread_id, pids),
      &stop_only(&1, pids)
    )
  end

  # Marks the live sessions stopped whose provider's runtime is in one of `registries`
  # (every one, for all of them), and stops them with `stop`.
  defp release_session(thread_id, reason, busy?, registries, stop) do
    released =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        if Enum.any?(StreamState.list(state, "run"), &(&1["status"] in @active_statuses)) or
             busy?.(state) do
          {[], :busy}
        else
          changes =
            stopped_sessions(
              state,
              reason,
              &(registries == @session_registries or session_in?(&1, registries))
            )

          worked? =
            Enum.any?(
              StreamState.list(state, "turn-item"),
              &(&1["status"] in ~w(pending running waiting))
            )

          {changes, {:ok, worked?}}
        end
      end)

    with {:ok, worked?} <- released, :ok <- stop.(thread_id) do
      if HalC2.Pi.Registry in registries, do: drop_left_statuses(thread_id)
      end_left_work(thread_id)
      if worked?, do: HalC2.Orchestration.Delegation.work_ended(thread_id)
      :ok
    end
  end

  # The thread's live session records that `stopped?` picks, marked stopped.
  defp stopped_sessions(state, reason, stopped?) do
    at = Entities.now()

    for session <- StreamState.list(state, "provider-session"),
        session["status"] != "stopped",
        stopped?.(session),
        do:
          upsert(
            state,
            "provider-session",
            session["id"],
            &Map.merge(&1, %{"status" => "stopped", "updatedAt" => at, "stopReason" => reason})
          )
  end

  # Settled means done with the thread: its live session stops, ending the background
  # work it left (a monitor, a dev server, subagents), as archiving's does. A thread
  # with no runtime left has nothing to stop, only work a dead one left listed.
  # A message that took the thread up again since it settled at `at` keeps its session.
  defp release_settled(thread_id, at) do
    if runtime_pids(thread_id) != [] do
      release_session(thread_id, "Thread settled.", &(settled_at(&1, thread_id) != at))
    else
      drop_left_statuses(thread_id)
      if end_left_work(thread_id), do: HalC2.Orchestration.Delegation.work_ended(thread_id)
    end
  end

  # A Pi drops the statuses it shows as it lets the thread go, and one too busy to go
  # keeps them; one that died could do neither, and nothing else would drop them until the
  # next Pi. Whether a Pi is live is asked as the drop commits: one is registered before it
  # writes its first status, so those of a Pi that took the thread since stay. While the MC
  # stops they are the next boot's, as `end_left_work/1`'s work is.
  defp drop_left_statuses(thread_id) do
    if not HalC2.Orchestration.Recovery.stopping?() do
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        if session_running?(thread_id, [HalC2.Pi.Registry]),
          do: {[], :ok},
          else: {HalC2.Pi.ExtensionStatus.ended(state), :ok}
      end)
    end
  end

  # A runtime ends its session's background work as it stops, but one that died
  # without its terminate/2 (killed, out of memory) never did, and the thread would
  # read Waiting on it for good (hal-c2#3504). Once no runtime is left, what is still
  # marked running is that work, whichever turn started it; a replacement session
  # started since is live, and its work its own. The sidebar row says whether there
  # is any, so a thread without it is not walked. While the MC stops, the work is the
  # next boot's to continue (`Recovery.stopping?/0`), as the runtimes leave it.
  #
  # What an import listed (`pendingBackgroundTasks`) ends too, on every provider
  # thread: the row shows the active one's only (hal-c2#3653). Each caller has just
  # written to the thread, so its stream is up, and its provider threads are few and
  # in memory. Only the session's own work ending sweeps its native subagents' child
  # threads: a roster is no run's, and the sweep would end work a replacement
  # session started there since. Returns whether it ended any of the session's work.
  defp end_left_work(thread_id) do
    with false <- HalC2.Orchestration.Recovery.stopping?(),
         false <- session_running?(thread_id),
         {"thread", row} <- HalC2.Shell.row(node(), thread_id),
         listed? = (row["runningBackgroundTasks"] || row["pendingBackgroundTasks"] || []) != [],
         {[_ | _], _rosters} <-
           HalC2.Streams.transact(thread_id, :thread, fn state ->
             {session, rosters} = left_work(state, thread_id, listed?)
             {session ++ rosters, {session, rosters}}
           end) do
      HalC2.Orchestration.NativeSubagent.settle_children(thread_id, "interrupted")
      true
    else
      _ -> false
    end
  end

  # The background items and provider subagents a stopped session left running, ended
  # as interrupted, when the row lists any (`listed?`), and apart from them every
  # provider thread's roster (`pendingBackgroundTasks`: what an import brought, the
  # source's runtime's work, which no runtime here owns or ends; and what Grok ran that no
  # call of the thread's started), emptied. Neither while a run is active, its process up
  # and the work its own. A task the thread delegated runs on in its own thread. The
  # agent's next turn hears what its last one lost (`Recovery.background_note/2`): boot
  # would find nothing left running to name.
  defp left_work(state, thread_id, listed?) do
    if Enum.any?(StreamState.list(state, "run"), &(&1["status"] in @active_statuses)) do
      {[], []}
    else
      at = Entities.now()

      session = if listed?, do: session_work(state, at), else: []

      note =
        if session == [],
          do: [],
          else: HalC2.Orchestration.Recovery.background_note(state, thread_id)

      rosters =
        for %{"pendingBackgroundTasks" => [_ | _]} = thread <-
              StreamState.list(state, "provider-thread"),
            do:
              upsert(
                state,
                "provider-thread",
                thread["id"],
                &Map.merge(&1, %{"pendingBackgroundTasks" => [], "updatedAt" => at})
              )

      {Enum.reject(session ++ note, &is_nil/1), Enum.reject(rosters, &is_nil/1)}
    end
  end

  defp session_work(state, at) do
    ended = %{"status" => "interrupted", "completedAt" => at, "updatedAt" => at}

    delegated =
      for {id, %{"origin" => "app_owned"}} <- StreamState.get(state, "subagent"), do: id

    subagents =
      for %{"origin" => "provider_native"} = subagent <- StreamState.list(state, "subagent"),
          subagent["status"] in ~w(pending running waiting),
          kind <- ~w(subagent node),
          do:
            upsert(state, kind, subagent["id"], fn entity ->
              entity &&
                entity
                |> NativeSubagent.drop_command()
                |> Map.merge(ended)
                |> NativeSubagent.end_agents("interrupted", at)
            end)

    items =
      for %{"type" => type} = item <- StreamState.list(state, "turn-item"),
          type in ~w(command_execution dynamic_tool subagent),
          item["status"] in ~w(pending running waiting),
          item["nodeId"] not in delegated,
          do:
            upsert(
              state,
              "turn-item",
              item["id"],
              &(&1
                |> HalC2.Orchestration.NativeSubagent.drop_command()
                |> Map.merge(Map.put(ended, "streaming", false))
                |> HalC2.Orchestration.Recovery.cut_off())
            )

    subagents ++ items
  end

  # A runtime runs under its provider plugin's sessions supervisor (`HalC2.Plugins`).
  defp stop_runtimes(thread_id) do
    for registry <- @session_registries,
        Process.whereis(registry) != nil,
        {pid, _} <- Registry.lookup(registry, thread_id) do
      try do
        GenServer.stop(pid, :shutdown)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  # Force stop: each runtime goes without running another line, so nothing it was
  # waiting on (a call its frozen agent never answers) holds it. Returns once they are.
  defp kill_runtimes(thread_id) do
    for registry <- @session_registries,
        Process.whereis(registry) != nil,
        {pid, _} <- Registry.lookup(registry, thread_id),
        do: kill_process(pid)

    :ok
  end

  defp kill_process(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      5_000 -> Process.demonitor(ref, [:flush])
    end
  end

  # A provider plugin's own runtime for run `run_id` (`HalC2.Plugins.ProviderAdapter`):
  # the process under the plugin's sessions supervisor that the run's driver runs in
  # (`HalC2.Plugins.Run.session_root/1`), the built-in runtimes' included. One that also
  # drives other threads' running turns stays: `{:serves, count}` of those threads.
  defp plugin_runtime(thread_id, run_id) do
    drivers = HalC2.Orchestration.TurnWatch.drivers()

    with {_, _, driver} <- List.keyfind(drivers, run_id, 0),
         root when is_pid(root) <- HalC2.Plugins.Run.session_root(driver) do
      others =
        for {_, other, pid} <- drivers,
            other != thread_id,
            HalC2.Plugins.Run.session_root(pid) == root,
            uniq: true,
            do: other

      if others == [], do: root, else: {:serves, length(others)}
    else
      _ -> nil
    end
  end

  # The run's end tells the user what a Force stop left running (`TurnWriter`).
  defp note_shared(thread_id, run_id, others) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      {Enum.reject([request_change(state, run_id, %{"stillServes" => others})], &is_nil/1), :ok}
    end)
  end

  # Each runtime stops if it is idle. The thread was idle when its caller looked, but a
  # message may have started a turn since; that runtime keeps it (`:busy`).
  defp release_runtimes(thread_id), do: release_all(runtime_pids(thread_id))

  defp release_all(pids) do
    kept = for pid <- pids, release(pid) in [:busy, :kept], do: pid
    if kept == [], do: :ok, else: :busy
  end

  defp runtime_pids(thread_id) do
    for registry <- @session_registries,
        Process.whereis(registry) != nil,
        {pid, _} <- Registry.lookup(registry, thread_id),
        do: pid
  end

  # A runtime replies to its release before it stops: it is gone once this returns,
  # as it was when the release was a supervisor's stop. One that does not answer in
  # time is still there, and may be driving a turn: it is kept, like a busy one.
  # One that left only its session (`:kept`, a Claude runtime holding a wake for a
  # queued run) goes on running.
  defp release(pid) do
    ref = Process.monitor(pid)

    reply =
      try do
        GenServer.call(pid, :release, Application.get_env(:hal_c2, :release_timeout_ms, 15_000))
      catch
        :exit, {:timeout, _} -> :busy
        :exit, _ -> :gone
      end

    if reply == :ok do
      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        15_000 -> :ok
      end
    end

    Process.demonitor(ref, [:flush])
    reply
  end

  # The stopped session's agent loses its HAL-C2 tools; the next session gets new ones.
  # A deleted thread only stops its runtimes: its agent's credential still reaches
  # the tools, which answer that the calling thread is gone.
  #
  # A released runtime leaves its registry before it stops, so a message in that
  # window starts a replacement whose first turn may already hold the thread's
  # credential (`HalC2.Mcp.server/2` reuses it by thread and instance). When a
  # runtime is again registered for the thread, the credential is the live
  # session's now and stays; revoking it would leave that session's tools
  # unauthenticated until it restarts. Two edges of that trade-off: the check
  # and the revoke are not atomic, so a replacement that registers and takes
  # the credential between them still loses it (a microseconds-wide window the
  # deterministic test cannot pin); and not revoking extends the dying
  # session's own use of the shared token until the next release, since the
  # token cannot tell the two sessions apart.
  #
  # A runtime found here tells the storage sweep it stopped by exiting, released or
  # already dead (`HalC2.StorageCleanup.watch_session/1`); only a stop that found
  # none tells it here, so a crash racing the release is still one stop.
  defp stop_session(thread_id) do
    pids = runtime_pids(thread_id)

    with :ok <- release_all(pids) do
      if pids == [], do: HalC2.StorageCleanup.session_stopped(thread_id)

      if session_running?(thread_id) do
        :ok
      else
        # Those of a runtime that died before it could close them.
        :ok = HalC2.Orchestration.TurnWriter.close_requests(thread_id, :all, :closed)
        HalC2.Mcp.revoke(thread_id)
      end
    end
  end

  # `stop_session/1` of the runtimes `pids` alone: what the thread runs on another provider
  # goes on, and its agent keeps its tools.
  defp stop_only(thread_id, pids) do
    registries = registries_of(thread_id, pids)

    with :ok <- release_all(pids) do
      cond do
        not session_running?(thread_id) ->
          HalC2.Mcp.revoke(thread_id)

        session_running?(thread_id, registries) ->
          :ok

        true ->
          for session <- StreamState.list(HalC2.Streams.state(thread_id), "provider-session"),
              session_in?(session, registries),
              do: HalC2.Mcp.revoke(thread_id, session["providerInstanceId"])

          :ok
      end
    end
  end

  # The registries that hold one of the thread's runtimes `pids`.
  defp registries_of(thread_id, pids) do
    for registry <- @session_registries,
        Process.whereis(registry) != nil,
        Enum.any?(Registry.lookup(registry, thread_id), fn {pid, _} -> pid in pids end),
        do: registry
  end

  defp session_in?(session, registries),
    do: session_registry(instance_runtime(session["providerInstanceId"])) in registries

  # Whether any built-in runtime is live for the thread right now. A crashed
  # runtime never unregisters itself (only `:release` does), so its entry can
  # outlive it until the Registry handles its own DOWN: only a live pid counts,
  # or a dead session would keep its credential from being revoked above.
  defp session_running?(thread_id, registries \\ @session_registries) do
    Enum.any?(registries, fn registry ->
      registry != nil and Process.whereis(registry) != nil and
        Enum.any?(Registry.lookup(registry, thread_id), fn {pid, _} -> Process.alive?(pid) end)
    end)
  end

  # The built-in runtimes, and the plugin adapters that can take a runtime call.
  defp runtimes(callback, arity) do
    builtin = [
      HalC2.Codex.ThreadRuntime,
      HalC2.Claude.ThreadRuntime,
      HalC2.Acp.ThreadRuntime,
      HalC2.Pi.ThreadRuntime,
      HalC2.Muse.ThreadRuntime
    ]

    builtin ++
      for(
        module <- HalC2.Plugins.adapters(),
        function_exported?(module, callback, arity),
        do: module
      )
  end

  defp respond(thread_id, request_id, response) do
    result =
      HalC2.Orchestration.Effects.run_now(
        thread_id,
        "runtime-request.respond",
        %{"requestId" => request_id},
        {thread_id, request_id, response}
      )

    with :ok <- result, do: {:ok, %{"sequence" => sequence(thread_id)}}
  catch
    # The bundled runtimes answer their own timeout as held (`HalC2.RuntimeRespond`);
    # one that reaches here is a nested call's, or a plugin runtime's.
    :exit, {:timeout, _} -> {:error, "its runtime did not answer in time"}
  end

  defp respond_now(thread_id, request_id, response) do
    # A Pi thread answers for itself: its refusal names the request, where the
    # generic answer would only say there is none.
    case thread_driver(thread_id) do
      "pi" ->
        case session_call(
               fn -> HalC2.Pi.ThreadRuntime.respond(thread_id, request_id, response) end,
               :gone
             ) do
          :ok -> :ok
          {:error, message} -> {:error, message}
          _gone -> {:error, "No pending Pi extension request #{request_id}"}
        end

      "opencode" ->
        ask_runtimes(
          thread_id,
          request_id,
          response,
          "No pending OpenCode request #{request_id}"
        )

      _ ->
        ask_runtimes(thread_id, request_id, response, "no pending request")
    end
  end

  # The one runtime that waits on the request takes the answer, or says why it cannot;
  # `none` when no runtime waits on it.
  defp ask_runtimes(thread_id, request_id, response, none) do
    Enum.reduce_while(runtimes(:respond, 3), {:error, none}, fn runtime, refused ->
      case session_call(fn -> runtime.respond(thread_id, request_id, response) end, :gone) do
        :ok ->
          {:halt, :ok}

        {:error, message} when is_binary(message) ->
          if message =~ ~r/^no pending /i, do: {:cont, refused}, else: {:halt, {:error, message}}

        {:error, %{"explanation" => _}} = told ->
          {:halt, told}

        _ ->
          {:cont, refused}
      end
    end)
  end

  defp thread_driver(thread_id) do
    thread =
      HalC2.Streams.read(thread_id, &StreamState.get(&1, "thread")[thread_id]) || %{}

    instance = thread["providerInstanceId"] || get_in(thread, ["modelSelection", "instanceId"])
    if is_binary(instance), do: HalC2.Acp.driver(instance)
  end

  # The checkout is ready and its baseline taken before the runtime starts the turn.
  # A start that fails anywhere (the checkout, the runtime starting, or the runtime
  # dying while it starts the turn) must not leave the run "starting" forever: the
  # run fails and the thread can take the next message. Once the turn was claimed,
  # `HalC2.Orchestration.TurnWatch` may be ending it too; only the first to abandon
  # it does.
  # Starting a turn is the provider work an accepted message set going: it is
  # recorded and run as an effect (`HalC2.Orchestration.Effects`), so a stop
  # that arrives before it can cancel it and a restart knows it was in flight.
  # A start whose every try failed before it reached `begin_turn_now/2` (its read of
  # the thread's state, as a locked or unreadable store fails it) fails its run
  # rather than leave it "starting" (upstream #35013); one already ended is left be.
  # A worker that crashes with the start has the turn watch fail the run
  # (`TurnWatch.starting/2`), whether or not this process is still here to hear it: the
  # message was accepted, and its run says what became of it.
  defp begin_turn(thread_id, turn) do
    HalC2.WorktreeSetup.superseded(thread_id)

    case watched_start(thread_id, turn) do
      # A store that refuses this end too already has it waiting in the turn watch
      # (`start_or_hand_over/3`), which records it once the store takes it.
      {:error, why} when why != "cancelled" ->
        try do
          HalC2.Orchestration.TurnWriter.abandon(thread_id, turn.ids.run, "failed", %{
            "class" => "unknown",
            "code" => "thread_state_unreadable",
            "message" => "The turn could not start: #{String.slice(why, 0, 3_000)}",
            "retryable" => true
          })
        rescue
          HalC2.Streams.Unrecorded -> :ok
        end

      _ ->
        :ok
    end

    steer_prepared(thread_id, turn.ids.run)
  end

  # A start that was cancelled stays watched: a stop cancels it before it has ended the
  # run (`interrupt_any/2`), and the worker can go in between. The run's end drops it.
  defp watched_start(thread_id, %{ids: %{run: run_id}} = turn) do
    alias HalC2.Orchestration.{Effects, TurnWatch}
    TurnWatch.starting(thread_id, run_id)

    result = Effects.run_now(thread_id, "provider-turn.start", %{"runId" => run_id}, turn)
    if result != {:error, "cancelled"}, do: TurnWatch.start_answered(run_id)
    result
  catch
    :exit, {_reason, {GenServer, :call, [HalC2.Orchestration.Effects | _]}} -> :lost
  end

  # Every turn starts here, whatever set it going (a message, the queue, a prepared
  # workspace, a restart), so a provider turned off after its message was accepted
  # starts no turn: the run fails and says why. So does a run the handoff refused, and
  # one with more permission than the machine's policy allows, which is held to it here
  # for every caller; what is refused before this only spares a run that would fail.
  # Files a restore is putting back in this checkout (or one overlapping it) would
  # change under the provider's work, so the turn first waits for it, and what it
  # checks next holds for after the wait (a provider turned off meanwhile). An update
  # replacing the provider's CLI is waited for the same way when the turn has to start one.
  # With no runtime for the thread it has to; a runtime that is there says so itself as it
  # takes the turn (`:provider_updating`), and the turn begins again after the wait. The
  # wait is always this process's, which a stop cancels (`interrupt_any/2`).
  defp begin_turn_now(thread_id, turn) do
    # The provider's conversation may already be at a rewind the thread does not show yet.
    HalC2.Orchestration.Rollback.finish_left(thread_id)
    HalC2.Checkpoint.Restores.await(Map.get(turn, :cwd), {thread_id, turn.ids.run})

    # An ACP agent's `ids.driver` is its instance.
    driver = HalC2.TextGeneration.driver(turn.ids.instance)

    unless session_running?(thread_id, [session_registry(runtime(turn.ids.instance))]),
      do: HalC2.ProviderUpdates.await(driver)

    cond do
      failure = provider_unavailable(Map.get(turn, :project_id), turn.ids.instance) ->
        not_asked(thread_id, turn, failure)

      message = Limits.turn_refusal(turn.runtime_mode) ->
        not_asked(thread_id, turn, %{
          "class" => "provider_error",
          "code" => "blocked_by_policy",
          "message" => message,
          "retryable" => false
        })

      # A bare `/compact` with nothing to compact, or a goal command the provider
      # cannot run (`new_run/5`), never reaches the provider.
      refusal = Map.get(turn, :command_refusal) ->
        not_asked(thread_id, turn, refusal)

      refusal = Map.get(turn, :refusal) ->
        not_asked(thread_id, turn, refusal)

      # A bare `/logout` to a provider the MC signs in signs it out here, never
      # reaching the agent.
      HalC2.ProviderAuth.logout_prompt?(Map.get(turn, :sign_out)) ->
        sign_out(thread_id, turn)

      # Its session would start on a login that is going away or not there yet.
      HalC2.ProviderAuth.changing?(turn.ids.instance) ->
        not_asked(thread_id, turn, %{
          "class" => "provider_error",
          "code" => "provider_sign_in_changing",
          "message" => "This provider's sign-in is changing. Try again after it finishes.",
          "retryable" => true
        })

      # An image whose file is gone would reach the provider as nothing.
      HalC2.Attachments.unreadable?(Map.get(turn, :attachments)) ->
        not_asked(
          thread_id,
          turn,
          HalC2.Orchestration.TurnWriter.start_failure(nil, {:refused, :attachment_unreadable})
        )

      # A sandboxed thread whose driver cannot run there, or whose sandbox is gone.
      reason =
          Map.get(turn, :sandbox) && HalC2.OpenShell.Review.refusal(thread_id, turn.ids.driver) ->
        not_asked(thread_id, turn, %{
          "class" => "provider_error",
          "code" => "sandbox_unavailable",
          "message" => reason,
          "retryable" => false
        })

      true ->
        case contain(turn) do
          {:ok, contained} ->
            with :provider_updating <- start_turn_now(thread_id, contained) do
              HalC2.ProviderUpdates.await(driver)
              begin_turn_now(thread_id, turn)
            end

          # The project runs its agents in a sandbox this machine cannot make: the turn
          # fails rather than run the agent bare.
          {:error, reason} ->
            not_asked(thread_id, turn, %{
              "class" => "provider_error",
              "code" => "sandbox_unavailable",
              "message" => reason,
              "retryable" => false
            })
        end
    end
  end

  # Fails a turn before its provider's runtime was asked for it, which the run keeps: its
  # message goes along with the next (`HalC2.Orchestration.Handoff`).
  defp not_asked(thread_id, turn, failure) do
    HalC2.Orchestration.TurnWriter.abandon(thread_id, turn.ids.run, "failed", failure,
      unsent: true
    )
  end

  # A start whose failure the store could not record either (locked, full) is tried
  # again (`HalC2.Orchestration.Effects`); after the last try its end waits in memory
  # until the store takes it (`TurnWatch.unrecorded/3`), so the run leaves "starting"
  # and the thread takes its next message once storage recovers (Upstream #14424).
  # The end recorded is the first one tried (`TurnWatch.ending/2`).
  defp start_or_hand_over(thread_id, turn, will_retry) do
    begin_turn_now(thread_id, turn)
    :ok
  catch
    kind, reason ->
      HalC2.Git.exit_if_stopped()

      unless will_retry,
        do:
          HalC2.Orchestration.TurnWatch.unrecorded(thread_id, turn.ids.run, %{
            at: Entities.now(),
            failure: start_failure(turn, kind, reason),
            provider_turn: nil
          })

      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # The agent sandbox the turn's project asks for (`HalC2.AgentSandbox`), as
  # `turn.contain`, which the built-in runtimes launch their provider in. A provider
  # plugin with a runtime of its own cannot be contained yet, so it is refused.
  defp contain(turn) do
    spec =
      if Map.get(turn, :review_sandbox, false),
        do: HalC2.ReviewSandbox.for_turn(turn),
        else: HalC2.AgentSandbox.for_turn(turn)

    case spec do
      nil ->
        {:ok, Map.put(turn, :contain, nil)}

      {:ok, spec} ->
        if session_registry(runtime(turn.ids.instance)),
          do: {:ok, Map.put(turn, :contain, spec)},
          else:
            {:error,
             "#{HalC2.ThreadMove.provider_name(turn.ids.instance)} cannot run in the agent sandbox yet."}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A session runs in the sandbox it started in (`HalC2.AgentSandbox.Proxy.reseat/3`).
  defp reseat(thread_id, turn) do
    wanted = if spec = Map.get(turn, :contain), do: spec.key, else: :off
    HalC2.AgentSandbox.Proxy.reseat(thread_id, wanted, fn -> release_runtimes(thread_id) end)
  end

  # A fork whose history no run has been handed yet (`Handoff.plan/6` settles it).
  defp pending_fork?(state),
    do:
      state
      |> StreamState.list("context-transfer")
      |> Enum.any?(&(&1["type"] == "fork" and &1["status"] == "pending"))

  # A bare `/compact` on a provider plugin that does not declare `compact`.
  defp compact_unsupported(command, driver),
    do: HalC2.Orchestration.Compact.unsupported(command, HalC2.Plugins.capabilities(driver))

  # The instance a bare `/logout` signs out: the one the thread last ran on, whatever
  # was picked since (upstream's `ProviderTurnStartService`), else the run's own.
  defp sign_out_instance(state, ordinal, command, instance) do
    if maintenance(command) == "/logout" do
      last =
        state
        |> StreamState.list("run")
        |> Enum.filter(&(is_binary(&1["providerInstanceId"]) and &1["ordinal"] < ordinal))
        |> Enum.max_by(& &1["ordinal"], fn -> %{} end)

      last["providerInstanceId"] || instance
    end
  end

  # Signs the instance out and ends the run with it: completed with the sign-out as a
  # command, or failed saying why. The thread's own session, which the sign-out leaves
  # while its run is active, stops once the run ended.
  defp sign_out(thread_id, turn) do
    instance = turn.sign_out

    case HalC2.ProviderAuth.logout(%{"instanceId" => instance}) do
      {:ok, _} ->
        HalC2.Orchestration.TurnWriter.abandon(thread_id, turn.ids.run, "completed", nil,
          item:
            {"sign-out", "command_execution",
             %{
               "title" => "Provider signed out",
               "input" => "/logout",
               "output" => "Provider signed out",
               "exitCode" => 0
             }}
        )

        _ = release_session(thread_id)
        :ok

      {:error, %{"detail" => detail}} ->
        HalC2.Orchestration.TurnWriter.abandon(thread_id, turn.ids.run, "failed", %{
          "class" => "permission_error",
          "code" => "provider_sign_out_failed",
          "message" => detail,
          "retryable" => false
        })
    end
  end

  # The failure of a bare `/compact` with no provider conversation to compact: no fork
  # to continue and no history handed over. A thread whose conversation is another
  # agent's, or was imported, has one, which goes over with the next message (a bare
  # `/compact` hands nothing over, #1342); its own fails as empty. The error item is
  # titled from the code (`TurnWriter`).
  defp compact_refusal(state, ordinal, command, provider_thread, handoff) do
    fresh =
      provider_thread == nil or get_in(provider_thread, ["nativeThreadRef", "nativeId"]) == nil

    cond do
      maintenance(command) != "/compact" or not fresh or handoff.fork != nil or
          handoff.context not in [nil, ""] ->
        nil

      not HalC2.Orchestration.Handoff.conversation?(state, ordinal) ->
        %{
          "class" => "provider_error",
          "code" => "compact_empty_thread",
          "message" => "Start a conversation before compacting this thread.",
          "retryable" => false
        }

      true ->
        %{
          "class" => "provider_error",
          "code" => "compact_before_handoff",
          "message" =>
            "This agent has no conversation of its own to compact yet. The thread's conversation goes over to it with the next message.",
          "retryable" => false
        }
    end
  end

  # Claude Code has no `/goal pause` or `/goal resume`: it reads them as new goals
  # named "pause" and "resume" (Upstream #25426).
  defp goal_refusal(%{"text" => text} = command, "claudeAgent") when is_binary(text) do
    if (command["attachments"] || []) == [] and
         Regex.match?(~r{^/goal\s+(pause|resume)$}i, String.trim(text)) do
      %{
        "class" => "provider_error",
        "code" => "goal_unsupported",
        "message" =>
          "Claude goals cannot be paused or resumed. Send /goal clear to remove the goal.",
        "retryable" => false
      }
    end
  end

  defp goal_refusal(_command, _driver), do: nil

  # Why a goal command stops no turn: its provider would refuse it once the turn was
  # stopped, and a goal the turn worked toward paused. One that starts by itself is refused
  # as it starts, Codex's by its runtime (`HalC2.Codex.Goals.check/1`).
  defp take_over_refusal(message, "codex") do
    with {:set, objective} <- GoalCommand.of(message, "codex"),
         {:error, why} <- HalC2.Codex.Goals.check(objective) do
      %{"message" => why}
    else
      _ -> nil
    end
  end

  defp take_over_refusal(message, driver), do: goal_refusal(message, driver)

  # Why a turn for `instance` cannot start, as the run's failure, or nil: the instance
  # is turned off in settings, its configuration is invalid, or a turn queued while its
  # provider's plugin was there comes up after the plugin was turned off or removed
  # (`:none` when it was the last one), and no other runtime stands in for it.
  # `begin_turn_now/2` fails the run on it, and `new_run/5` leaves the provider thread
  # alone for such a run.
  defp provider_unavailable(project_id, instance) do
    cond do
      reason = HalC2.Settings.provider_off(project_id, instance) -> off(reason)
      reason = HalC2.Settings.config_problem(instance) -> off("#{instance}: #{reason}")
      provider_gone?(instance) -> off(unavailable(instance))
      true -> nil
    end
  end

  defp off(reason),
    do: %{
      "class" => "provider_error",
      "code" => "provider_turned_off",
      "message" => reason,
      "retryable" => false
    }

  defp start_turn_now(thread_id, turn) do
    leave_marked(thread_id, turn)
    turn = refresh_provider_thread(thread_id, turn)
    # What plugins add to a new conversation, or what the one it resumes was given.
    turn = HalC2.Orchestration.RunShape.apply(thread_id, turn)
    prepare_hook(thread_id)

    case restore_worktree(thread_id) do
      :ok ->
        # A sandboxed agent changes its sandbox's copy, never this folder, and git here
        # would run the filters the folder's own attributes pick (`TurnWriter`). A side
        # chat's folder is its parent's to checkpoint.
        unless Map.get(turn, :sandbox) == true or Map.get(turn, :review_sandbox) == true or
                 Map.get(turn, :side_chat) == true,
               do: :ok = HalC2.Checkpoint.baseline(turn.cwd, turn.scope_id, turn.run_ordinal - 1)

        # A run that starts a new conversation first stops the provider's idle session,
        # which would go on in the conversation it holds. A session that does not stop
        # (busy after all) keeps its work, and the run fails saying so.
        with :ok <- leave_conversation(thread_id, turn),
             :ok <- reseat(thread_id, turn),
             :ok <- leave_others(thread_id, turn),
             :ok <- open_and_start(thread_id, turn) do
          :ok
        else
          :provider_updating ->
            :provider_updating

          {:error, {:open_session, error}} ->
            HalC2.Orchestration.TurnWriter.abandon(
              thread_id,
              turn.ids.run,
              "failed",
              open_failure(turn, error)
            )

          {:error, why} ->
            not_asked(
              thread_id,
              turn,
              HalC2.Orchestration.TurnWriter.start_failure(
                HalC2.ThreadMove.provider_name(turn.ids.instance),
                why
              )
            )
        end

      # The agent must not start in a folder that is not there; the next message tries
      # to make it again.
      {:error, why} ->
        not_asked(thread_id, turn, why)
    end
  catch
    kind, reason ->
      # Stopped while git ran (its effect's worker shut down, main-check #2579), the
      # process ends: the stop is not the turn's failure, and recording one would open
      # the thread's stream after its MC stopped.
      HalC2.Git.exit_if_stopped()
      require Logger
      Logger.warning("turn failed to start in #{thread_id}: #{inspect({kind, reason})}")

      HalC2.Orchestration.TurnWriter.abandon(
        thread_id,
        turn.ids.run,
        "failed",
        start_failure(turn, kind, reason)
      )
  end

  # Tests fail a run's preparation here: `{module, function, args}`, called with the
  # thread.
  defp prepare_hook(thread_id) do
    case Application.get_env(:hal_c2, :prepare_hook) do
      {m, f, a} -> apply(m, f, a ++ [thread_id])
      nil -> :ok
    end
  end

  # The provider's runtime starting the turn: a runtime that could not be started (the
  # provider's session refused, or crashed opening) is `{:open_session, error}`. One that
  # stopped on the way exits, as before. `:provider_updating` is its answer when it would
  # start a CLI an update is replacing.
  defp open_and_start(thread_id, turn) do
    case start_turn_unless_deleted(thread_id, turn) do
      taken when taken in [:ok, :provider_updating] -> taken
      other -> {:error, {:open_session, other}}
    end
  rescue
    error in HalC2.Streams.Unrecorded -> reraise error, __STACKTRACE__
    error -> {:error, {:open_session, error}}
  end

  defp open_failure(%{queued: true} = turn, error), do: start_failure(turn, :error, error)

  defp open_failure(turn, _error) do
    HalC2.Orchestration.TurnWriter.start_failure(
      HalC2.ThreadMove.provider_name(turn.ids.instance),
      {:open_session, nil}
    )
  end

  # A queued message whose provider could not start says why in its timeline
  # (`TurnWriter`'s queued start failure): the user was not there when it was sent.
  defp start_failure(%{queued: true} = turn, kind, reason) do
    why =
      case reason do
        %MatchError{term: {:error, why}} when is_binary(why) -> why
        _ -> String.replace_prefix(Exception.format_banner(kind, reason), "** ", "")
      end

    HalC2.Orchestration.TurnWriter.start_failure(
      HalC2.ThreadMove.provider_name(turn.ids.instance),
      String.slice(why, 0, 3_000)
    )
  end

  defp start_failure(_turn, :exit, _reason),
    do: HalC2.Orchestration.TurnWriter.start_failure(nil, :closed)

  defp start_failure(_turn, :error, %HalC2.Streams.Unrecorded{}),
    do: HalC2.Orchestration.UserFacingErrors.turn_failure(:database)

  # The MC's own error getting the run ready: its text is for the log, not the run.
  defp start_failure(_turn, _kind, _reason),
    do: HalC2.Orchestration.UserFacingErrors.turn_failure(:preparation)

  # The built-in runtimes keep their conversation for as long as they run; a provider
  # plugin starts a new one for a turn with `new_conversation: true`. The session is
  # idle (the handoff found no background work in it), so it stops, or leaves only its
  # session when it holds a wake for a queued run (`:kept`); one that is busy after
  # all keeps its work, and the run fails.
  defp leave_conversation(thread_id, %{new_conversation: true} = turn) do
    case session_registry(runtime(turn.ids.instance)) do
      nil ->
        :ok

      registry ->
        kept =
          for registry <- [registry],
              Process.whereis(registry) != nil,
              {pid, _} <- Registry.lookup(registry, thread_id),
              release(pid) == :busy,
              do: pid

        if kept == [], do: :ok, else: {:error, "the provider's session is busy"}
    end
  end

  defp leave_conversation(_thread_id, _turn), do: :ok

  # A session whose secrets changed during its last turn (`release_instances/2`) stops
  # before this turn can start in it, should the turn come before that turn's end
  # released it (`release_marked/1`, run off the finishing runtime): a message sent
  # straight to the thread, a queued one sent now, a delegated result. A provider's wake
  # is that session's own turn, already under way in it; its end releases the session.
  # The run taking the thread readied its own session record as it was accepted
  # (`new_run/5`), so that one stays; those of the thread's other sessions whose runtime
  # stopped here say so. A thread with no mark costs one ETS lookup.
  defp leave_marked(_thread_id, %{wake: true}), do: :ok

  defp leave_marked(thread_id, turn) do
    release_mark(thread_id, fn thread_id, pids, reason ->
      registries = registries_of(thread_id, pids)
      stopped = stop_only(thread_id, pids)

      HalC2.Streams.transact(thread_id, :thread, fn state ->
        left? =
          &(&1["providerInstanceId"] != turn.ids.instance and session_in?(&1, registries) and
              not session_running?(
                thread_id,
                [session_registry(instance_runtime(&1["providerInstanceId"]))]
              ))

        {stopped_sessions(state, reason, left?), :ok}
      end)

      stopped
    end)
  end

  # A run on another provider leaves the one the thread ran on: its idle runtime stops,
  # unless work it started still runs in the background, which it is left to finish.
  # The run's own provider's runtime (another instance's included) takes the turn.
  defp leave_others(thread_id, turn) do
    own = session_registry(runtime(turn.ids.instance))
    state = HalC2.Streams.state(thread_id)

    {busy, idle} =
      state
      |> StreamState.list("provider-thread")
      |> Enum.map(fn provider_thread ->
        instance = provider_thread["providerInstanceId"] || provider_thread["driver"]

        {session_registry(runtime(instance)),
         HalC2.Orchestration.Handoff.background?(state, provider_thread, turn.ids.run)}
      end)
      |> Enum.reject(&(elem(&1, 0) in [nil, own]))
      |> Enum.split_with(&elem(&1, 1))

    busy = Enum.map(busy, &elem(&1, 0))

    for {registry, _} <- Enum.uniq(idle),
        registry not in busy,
        Process.whereis(registry) != nil,
        {pid, _} <- Registry.lookup(registry, thread_id),
        do: release(pid)

    :ok
  end

  # The bundled Codex and Claude plugins drive the built-in runtimes.
  defp session_registry(HalC2.Plugins.Bundled.Codex), do: HalC2.Codex.Registry
  defp session_registry(HalC2.Plugins.Bundled.Claude), do: HalC2.Claude.Registry
  defp session_registry(HalC2.Codex.ThreadRuntime), do: HalC2.Codex.Registry
  defp session_registry(HalC2.Claude.ThreadRuntime), do: HalC2.Claude.Registry
  defp session_registry(HalC2.Acp.ThreadRuntime), do: HalC2.Acp.Registry
  defp session_registry(HalC2.Pi.ThreadRuntime), do: HalC2.Pi.Registry
  defp session_registry(HalC2.Muse.ThreadRuntime), do: HalC2.Muse.Registry
  defp session_registry(_plugin), do: nil

  # A thread deleted while its turn started ended the run, and stopped the runtimes it
  # had then (`stop_runtimes/1`); none starts for it since (`thread_deleted?/1`). One
  # still opening its session stops once it is done, having found the run ended and
  # sent the provider nothing (#612).
  defp start_turn_unless_deleted(thread_id, turn) do
    result = if thread_deleted?(thread_id), do: :ok, else: start_turn(thread_id, turn)

    if thread_deleted?(thread_id) do
      stop_runtimes(thread_id)
    else
      result
    end
  catch
    # Its runtime was refused, the thread being deleted by then (`thread_deleted?/1`).
    :exit, {:noproc, _} = reason ->
      if thread_deleted?(thread_id), do: :ok, else: :erlang.raise(:exit, reason, __STACKTRACE__)
  end

  # A runtime that released itself as idle just before this run began stops with the
  # call unanswered (or is gone by the call); a new one takes the turn. Each release
  # is a release_session/3 that found the thread idle before this run began, and an
  # archive's can land beside IdleSessions', so a start is tried again after every
  # one; a runtime gone by the call is tried once.
  defp start_turn(thread_id, turn, gone_before \\ false) do
    runtime(turn.ids.instance).start_turn(thread_id, turn)
  catch
    :exit, {{:shutdown, :released}, _} ->
      start_turn(thread_id, turn, gone_before)

    :exit, {:noproc, _} when not gone_before ->
      start_turn(thread_id, turn, true)
  end

  # A turn resumes the provider conversation where it stands when the turn
  # starts, not where it stood when its message was decided: a rewind in
  # between (an earlier effect on this thread's lane, so it has settled by
  # now) moved it, and resuming the decided native thread would put the
  # rewound history back. The head is the exception: deciding the run
  # consumed it (and cleared it on the provider thread), so a head that is
  # only missing again is the decide's own doing, while one a settled rewind
  # wrote since — or a native thread that changed under the turn — replaces
  # the decided one. A native thread the decide itself supplied, carried
  # from another instance sharing the provider's home on a foreign takeover
  # (`native_carried`), is the other exception: the decide stored none on
  # the taken-over provider thread, so the stored nil is its own doing too,
  # and refreshing from it would open a fresh conversation.
  defp refresh_provider_thread(thread_id, turn) do
    with id when is_binary(id) <- Map.get(turn.ids, :provider_thread),
         %{} = provider_thread <-
           thread_id |> HalC2.Streams.state() |> StreamState.get("provider-thread") |> Map.get(id) do
      head = get_in(provider_thread, ["nativeConversationHeadRef", "nativeId"])
      decided_native = turn[:native_thread_id]

      native =
        if turn[:native_carried],
          do: decided_native,
          else: get_in(provider_thread, ["nativeThreadRef", "nativeId"])

      turn = Map.put(turn, :native_thread_id, native)

      if head != nil or native != decided_native,
        do: Map.put(turn, :head, head),
        else: turn
    else
      _ -> turn
    end
  end

  @doc """
  Brings back a thread's worktree the storage sweep (or the user) removed, at the same
  path, before a turn runs in it (`HalC2.Vcs.restore_worktree/3`). One whose folder is
  still there without its checkout gets that again, and the branch's files the folder
  lacks; what is in it stays (`HalC2.Vcs.reattach_worktree/4`). When it cannot, the
  turn does not start, and the error says so without git's own output. A send that
  would start a turn checks it first (`HalC2.Mcp.Tools.deliver/3`). It holds the
  worktree's lease, so it waits for a sweep removing the worktree, and for a terminal
  making it again (`recreate_worktree/2`).
  """
  @spec restore_worktree(String.t()) :: :ok | {:error, map}
  def restore_worktree(thread_id) do
    # The thread's own stream, not its sidebar row: the row is published afterwards, and
    # a launch's first run starts before it is there.
    case StreamState.get(HalC2.Streams.state(thread_id), "thread")[thread_id] do
      %{"worktreePath" => path} = thread when is_binary(path) ->
        HalC2.WorkspaceLease.with_lease(path, fn -> recreate(thread_id, thread, path) end)

      _ ->
        :ok
    end
  end

  @doc """
  `restore_worktree/1` for a caller that holds the lease of `folder`
  (`HalC2.WorkspaceLease`) and starts something in it: does nothing unless `folder` is
  the thread's worktree or inside it. Whoever asks first makes the worktree, and the
  rest find it.
  """
  @spec recreate_worktree(String.t(), String.t()) :: :ok | {:error, map}
  def recreate_worktree(thread_id, folder) do
    case HalC2.Shell.row(node(), thread_id) do
      {"thread", thread} -> recreate(thread_id, thread, folder)
      _ -> :ok
    end
  end

  @doc """
  `restore_worktree/1` for a rewind that restores files, which also gives a worktree folder
  left without its checkout one again, around the files in it
  (`HalC2.Vcs.reattach_worktree/4`): `:made`, or `:there` when there was nothing to make.
  """
  @spec restore_checkout(String.t()) :: :made | :there | {:error, map}
  def restore_checkout(thread_id) do
    case StreamState.get(HalC2.Streams.state(thread_id), "thread")[thread_id] do
      %{"worktreePath" => path, "branch" => branch} = thread
      when is_binary(path) and is_binary(branch) ->
        HalC2.WorkspaceLease.with_lease(path, fn ->
          make =
            cond do
              not File.exists?(path) -> &HalC2.Vcs.restore_worktree/3
              HalC2.Vcs.leftover?(path, branch) -> &HalC2.Vcs.reattach_worktree/3
              true -> nil
            end

          if make,
            do: with(:ok <- remake(thread_id, thread, make), do: :made),
            else: :there
        end)

      _ ->
        :there
    end
  end

  defp recreate(thread_id, thread, folder) do
    with %{"worktreePath" => path, "branch" => branch}
         when is_binary(path) and is_binary(branch) <- thread,
         true <- HalC2.Workspace.within?(Path.expand(path), Path.expand(folder)) do
      cond do
        not File.exists?(path) ->
          remake(thread_id, thread, &HalC2.Vcs.restore_worktree/3)

        # Before anything asks git: a worktree that is whole is all but every one.
        File.exists?(Path.join(path, ".git")) ->
          :ok

        (root = project_root(thread["projectId"])) &&
            HalC2.Vcs.lost_checkout?(root, path, branch) ->
          remake(thread_id, thread, &HalC2.Vcs.reattach_worktree(&1, &2, &3, fill: true))

        true ->
          :ok
      end
    else
      _ -> :ok
    end
  end

  defp remake(thread_id, %{"worktreePath" => path, "branch" => branch} = thread, make) do
    with root when is_binary(root) <- project_root(thread["projectId"]) do
      require Logger
      Logger.warning("recreating the missing worktree of #{thread_id} at #{path}")

      case make.(root, branch, path) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning("could not recreate the worktree of #{thread_id}: #{inspect(reason)}")

          {:error,
           %{
             "class" => "unknown",
             "code" => "worktree_unavailable",
             # How to retry is the turn's end's to say (`TurnWriter`): it may hold a queue.
             "message" => "Could not make the worktree of \"#{branch}\" again at #{path}.",
             "retryable" => true
           }}
      end
    else
      _ -> :ok
    end
  end

  @doc """
  Organizes a thread plugin `plugin_id` started, as `changes` asks: `"settled"`
  settles or unsettles it (a pinned thread, and one the user unsettled by hand,
  are left settled as they are) and `"listed"` shows or hides it in the thread
  list. Only the plugin's own threads; a change already so writes nothing.
  """
  @spec organize_plugin_thread(String.t(), String.t(), map) :: :ok | {:error, String.t()}
  def organize_plugin_thread(thread_id, plugin_id, changes) do
    with :ok <- organize_fields_of(thread_id, plugin_id, changes),
         do: if(changes["settled"] == true, do: thread_settled(thread_id), else: :ok)
  end

  defp organize_fields_of(thread_id, plugin_id, changes) do
    at = Entities.now()

    HalC2.Streams.transact(thread_id, :thread, fn state ->
      case StreamState.get(state, "thread")[thread_id] do
        %{"plugin" => %{"id" => ^plugin_id}} = thread ->
          cond do
            thread["deletedAt"] != nil ->
              {[], {:error, "Thread #{thread_id} is deleted."}}

            thread["moving"] != nil or thread["movedTo"] != nil ->
              {[], {:error, "Thread #{thread_id} is moving or has moved."}}

            true ->
              fields = organize_fields(state, thread, changes, at)

              if Enum.any?(fields, fn {key, value} -> thread[key] != value end) do
                {[upsert(state, "thread", thread_id, &Map.merge(&1, fields))], :ok}
              else
                {[], :ok}
              end
          end

        %{} ->
          {[], {:error, "Thread #{thread_id} was not started by #{plugin_id}."}}

        nil ->
          {[], {:error, "unknown thread #{thread_id}"}}
      end
    end)
  end

  @doc """
  Stops a thread the plugin started: stops the tasks delegated from it, and theirs in
  turn, cancels its queue, interrupts whatever it is running and releases its session,
  so nothing of its agent is left working in its workspace or coming back to it. The
  thread stays, and a later message resumes it. Answers once that is done, `:busy` if it is not within
  `timeout` ms (the stop goes on without the caller, for `@thread_stop_ms` in all), or
  `{:error, message}` for a thread that is not the plugin's to stop.
  """
  def stop_plugin_thread(thread_id, plugin_id, timeout \\ 15_000) do
    read = fn state ->
      thread = StreamState.get(state, "thread")[thread_id]

      cond do
        thread == nil ->
          {[], {:error, "unknown thread #{thread_id}"}}

        get_in(thread, ["plugin", "id"]) != plugin_id ->
          {[], {:error, "Thread #{thread_id} was not started by #{plugin_id}."}}

        thread["deletedAt"] != nil or thread["movedTo"] != nil ->
          {[], :ok}

        true ->
          {[], :stop}
      end
    end

    case HalC2.Streams.transact(thread_id, :thread, read) do
      :stop -> await_stop(thread_id, timeout)
      answer -> answer
    end
  end

  # Interrupting and releasing each wait on a runtime without a bound of their own, so
  # they run apart from the caller, who stops waiting at the deadline.
  defp await_stop(thread_id, timeout) do
    deadline = System.monotonic_time(:millisecond) + @thread_stop_ms

    {stopper, ref} = spawn_monitor(fn -> stop_thread_tree(thread_id, deadline) end)

    receive do
      {:DOWN, ^ref, :process, ^stopper, {:shutdown, {:stopped, answer}}} -> answer
      {:DOWN, ^ref, :process, ^stopper, _} -> :busy
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        :busy
    end
  end

  # Exits with its answer once the thread and every task below it have stopped.
  defp stop_thread_tree(thread_id, deadline) do
    :ok = HalC2.Streams.watch(thread_id, self())
    {answer, tasks} = stop_runs(thread_id, nil, deadline, %{})
    tasks_stopped = Enum.all?(Map.values(tasks), &task_stopped?(&1, deadline))

    exit(
      {:shutdown, {:stopped, if(answer == :ok and not tasks_stopped, do: :busy, else: answer)}}
    )
  end

  defp task_stopped?(ref, deadline) do
    receive do
      {:DOWN, ^ref, :process, _, {:shutdown, {:stopped, :ok}}} -> true
      {:DOWN, ^ref, :process, _, _} -> false
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> false
    end
  end

  # A task stops apart from the others and from this thread, so one that is stuck holds
  # up neither. `tasks` are the task ids already being stopped.
  defp stop_tasks(thread_id, tasks, deadline) do
    thread_id
    |> HalC2.Orchestration.Delegation.stop_tasks()
    |> Enum.reduce(tasks, fn %{"id" => id, "childThreadId" => child}, tasks ->
      Map.put_new_lazy(tasks, id, fn ->
        {_, ref} =
          spawn_monitor(fn ->
            # Refused for a task that already ended, whose thread may still have tasks.
            # The child's tasks are this tree's to stop, so its interrupt leaves them.
            HalC2.Orchestration.Delegation.cancel(thread_id, id, stop_delegated: false)
            stop_thread_tree(child, deadline)
          end)

        ref
      end)
    end)
  end

  # A message queued after the queue was cancelled can start when the interrupted run ends,
  # and is interrupted by the next pass; a runtime still closing its turn after the run
  # ended answers `:busy`, and is asked again. Tasks are looked at
  # on every pass: the turn being stopped can still delegate, or a task's wake be queued.
  defp stop_runs(thread_id, asked, deadline, tasks) do
    tasks = stop_tasks(thread_id, tasks, deadline)
    runs = StreamState.list(HalC2.Streams.state(thread_id), "run")
    active = Enum.find_value(runs, &(&1["status"] in @active_statuses && &1["id"]))

    # The queue goes before the interrupt, so nothing the agent stops for is left behind it.
    # `active` is read before it: nothing was active and nothing is queued, so nothing is
    # left for the end of a run to start. Whatever it held is looked at again.
    queued = cancel_queued(thread_id)

    if active && active != asked do
      dispatch(%{
        "type" => "run.interrupt",
        "threadId" => thread_id,
        "runId" => active,
        "holdQueue" => false
      })
    end

    released = if active || queued, do: :busy, else: release_session(thread_id)
    left = deadline - System.monotonic_time(:millisecond)

    cond do
      released != :busy ->
        {released, tasks}

      left <= 0 ->
        {:busy, tasks}

      true ->
        receive do
          {:hal_c2_stream, ^thread_id, _} -> :ok
        after
          min(left, 500) -> :ok
        end

        stop_runs(thread_id, active || asked, deadline, tasks)
    end
  end

  @doc """
  Cancels the thread's queue, and answers whether a queued run was cancelled. A thread that
  refuses it, deleted or moved, starts nothing from its queue here anyway.
  """
  def cancel_queued(thread_id) do
    thread_id
    |> HalC2.Streams.state()
    |> queued_runs()
    |> Enum.map(
      &dispatch(%{"type" => "queued-run.cancel", "threadId" => thread_id, "runId" => &1["id"]})
    )
    |> Enum.any?(&match?({:ok, _}, &1))
  end

  defp organize_fields(state, thread, changes, at) do
    settled =
      case changes["settled"] do
        true ->
          if thread["pinnedAt"] == nil and thread["settledOverride"] != "active",
            do:
              thread_fields("thread.settle", %{}, thread, at)
              |> Map.merge(settled_recovery(state, thread)),
            else: %{}

        false ->
          # A plugin unsettling is not the user holding the thread active: the
          # override clears, as a wake clears it, so the thread can settle again.
          if thread["settledOverride"] == "settled",
            do: %{"settledOverride" => nil, "settledAt" => nil, "unsettledAt" => at},
            else: %{}

        _ ->
          %{}
      end

    if is_boolean(changes["listed"]),
      do: Map.put(settled, "plugin", Map.put(thread["plugin"], "listed", changes["listed"])),
      else: settled
  end

  @doc """
  Creates a thread, in the project root, an existing worktree, or a new worktree,
  and sends its first message when there is one (`orchestration.launchThread`). A
  new worktree is prepared first (`HalC2.WorktreeSetup`), with the message's run
  waiting as `preparing` until it is ready.

  `plugin:` marks the thread as one a plugin started (`HalC2.Plugins.Host`); clients
  cannot set it. `start: :background` answers once the thread and its first run are
  recorded, the run `starting`, and leaves its provider to start the turn after, as a
  delegated task does so its caller is not held by a slow or stuck provider start.
  `base_checked: true` says the caller has asked `HalC2.WorktreeSetup.check_launch/2` and
  `check_remote_base/2`, which are otherwise asked here; `context_checked: true` the same
  of its first message's context and `HalC2.ComposerContext.check/1`. `check_checkout: true`
  refuses an `existing_worktree` that `HalC2.Orchestration.Delegation.check_checkout/3`
  does, for a path a client or an agent named; a plugin's own launch is not held to it.
  """
  @spec launch_thread(map, keyword) :: {:ok, map} | {:error, String.t()}
  def launch_thread(input, opts \\ []) do
    cond do
      input["reuseExistingThread"] == true and input["threadId"] in [nil, ""] ->
        {:error, "Reusing an existing thread requires a thread id."}

      # An upload is claimed into the thread a retry names; a thread id made here
      # would claim it again into a second thread on a retry.
      input["threadId"] in [nil, ""] and pending_upload?(input["initialMessage"]) ->
        {:error, "Uploaded attachments need a thread id at launch."}

      # A project whose clone has not landed takes no threads, launched or created.
      true ->
        with :ok <- HalC2.ProjectClones.thread_block(input["projectId"]),
             :ok <-
               if(opts[:context_checked], do: :ok, else: new_context(input["initialMessage"])),
             :ok <- if(opts[:base_checked], do: :ok, else: check_worktree(input)),
             :ok <- if(opts[:check_checkout], do: check_checkout(input), else: :ok),
             do: do_launch_thread(input, opts)
    end
  end

  # Only a launch that prepares a worktree now fetches, for its first message; one that
  # finds its thread made is answered with it.
  defp check_worktree(%{"initialMessage" => %{}} = input) do
    id = input["threadId"]

    made? =
      id not in [nil, ""] and input["reuseExistingThread"] != true and
        StreamState.get(HalC2.Streams.state(id), "thread")[id] != nil

    with %{"type" => "worktree"} = strategy <- input["workspaceStrategy"],
         false <- made?,
         {"project", %{"workspaceRoot" => root} = project} <-
           HalC2.Shell.row(node(), input["projectId"]),
         :ok <- HalC2.WorktreeSetup.check_launch(project, strategy) do
      HalC2.WorktreeSetup.check_remote_base(root, strategy)
    else
      {:error, _} = refused -> refused
      _ -> :ok
    end
  end

  defp check_worktree(_input), do: :ok

  # A thread is launched into a checkout of its project's repository, or where a thread
  # of the project already works. A launch that asks
  # nothing new of its thread, a retry or a reuse of the path it holds, is not held to it.
  defp check_checkout(
         %{"workspaceStrategy" => %{"type" => "existing_worktree"} = strategy} = input
       ) do
    id = input["threadId"]
    path = strategy["worktreePath"]

    thread =
      if id not in [nil, ""], do: StreamState.get(HalC2.Streams.state(id), "thread")[id]

    asked? =
      thread == nil or
        (input["reuseExistingThread"] == true and thread["worktreePath"] != path)

    case HalC2.Shell.row(node(), input["projectId"]) do
      {"project", %{"workspaceRoot" => root}} when asked? ->
        HalC2.Orchestration.Delegation.check_checkout(path, input["projectId"], root)

      _ ->
        :ok
    end
  end

  defp check_checkout(_input), do: :ok

  defp pending_upload?(%{"attachments" => attachments}) when is_list(attachments),
    do: Enum.any?(attachments, &match?(%{"id" => "pending-" <> _}, &1))

  defp pending_upload?(_message), do: false

  defp do_launch_thread(input, opts) do
    thread_id = input["threadId"] || HalC2.Environment.uuid4()
    strategy = input["workspaceStrategy"] || %{"type" => "root"}
    at = Entities.now()

    message = input["initialMessage"]

    # A title asked for is in flight from the start, as a regeneration is.
    titling =
      if input["generateTitle"] == true and message != nil and
           ((message["text"] || "") != "" or (message["attachments"] || []) != []),
         do: %{"requestId" => input["commandId"] || thread_id, "startedAt" => at}

    # The first message carries only what the user picked; the thread names what it
    # runs on either way.
    thread =
      input
      |> Map.put("threadId", thread_id)
      |> HalC2.Orchestration.NewThread.complete()
      |> Entities.thread(at)
      |> Map.merge(workspace_fields(strategy))
      # A delegated task's thread is a subagent of the thread that asked for it.
      |> Map.merge(Map.take(input, ["lineage", "spacePage", "spaceDeck"]))
      |> then(&if(mark = opts[:plugin], do: Map.put(&1, "plugin", mark), else: &1))
      |> then(&if(titling, do: Map.put(&1, "titleRegeneration", titling), else: &1))

    command = message && first_message(thread_id, input, message)

    recorded =
      one_send(command, fn ->
        record_launch(thread_id, strategy, input, thread, command, titling)
      end)

    with {:ok, created, first} <- recorded do
      if created != :resumed, do: link_checked_out_pull_request(thread_id, strategy, input)
      launch_message(thread_id, strategy, command, titling, created, first, opts)
    end
  end

  # A thread launched on the branch a pull request was just checked out onto for it
  # (`git.preparePullRequestThread`) is linked to that pull request.
  defp link_checked_out_pull_request(thread_id, %{"branch" => branch} = strategy, input)
       when is_binary(branch) do
    with cwd when is_binary(cwd) <- strategy["worktreePath"] || project_root(input["projectId"]),
         url when is_binary(url) <-
           HalC2.PullRequests.Checkout.started_for(cwd, branch, thread_id),
         %{} = parsed <- HalC2.Projection.PullRequests.parse_change_request_url(url),
         {:error, reason} <-
           dispatch(%{
             "type" => "thread.pull-request.link",
             "commandId" => "pull-request-checkout:#{thread_id}",
             "threadId" => thread_id,
             "host" => parsed.host,
             "authority" => parsed[:authority],
             "repository" => parsed.repository,
             "number" => parsed.number,
             "url" => url,
             "source" => "manual"
           }) do
      require Logger
      Logger.warning("could not link #{url} to #{thread_id}: #{inspect(reason)}")
    end
  end

  defp link_checked_out_pull_request(_thread_id, _strategy, _input), do: :ok

  defp record_launch(thread_id, strategy, input, thread, command, titling) do
    reuse? = input["reuseExistingThread"] == true

    # The first message is recorded with the thread, so a client never sees the thread
    # without its run, and a message refused leaves no empty thread behind. A new
    # worktree's waits as a run preparing it; a retry of the launch that finds the
    # thread finds its message too. One that opens a plan is sent after the thread,
    # as `dispatch/1` claims the plan first.
    in_worktree =
      cond do
        command == nil -> nil
        strategy["type"] == "worktree" -> in_worktree(thread_id, thread, strategy, command)
        command["sourcePlanRef"] == nil -> in_place(thread_id, command)
        true -> nil
      end

    # A new thread whose first message no turn could take is not made: it would sit
    # empty. A launch repeated after its thread was made is answered as it was.
    off =
      Limits.mode_refusal(thread["runtimeMode"]) || (command && provider_refusal(thread, command))

    transacted =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        case StreamState.get(state, "thread")[thread_id] do
          nil when reuse? ->
            {[], {:error, "Thread #{thread_id} does not exist."}}

          nil when is_binary(off) ->
            {[], {:error, off}}

          nil ->
            change = {"thread", thread_id, Patch.diff(nil, thread)}
            with_first_run(state, thread_id, change, :created, in_worktree)

          # A draft the client already created takes the launch's workspace, but only while empty.
          existing when reuse? ->
            if reusable?(state, existing, input["projectId"]) do
              fields =
                workspace_fields(strategy)
                |> then(&if(titling, do: Map.put(&1, "titleRegeneration", titling), else: &1))

              change = upsert(state, "thread", thread_id, &Entities.with_title(&1, fields))
              with_first_run(state, thread_id, change, :reused, in_worktree)
            else
              {[],
               {:error,
                "Only an empty active thread in the target project can change workspace during launch."}}
            end

          _ when titling != nil ->
            change =
              upsert(
                state,
                "thread",
                thread_id,
                &Entities.with_title(&1, %{"titleRegeneration" => titling})
              )

            {[change], {:ok, :resumed, nil}}

          _ ->
            {[], {:ok, :resumed, nil}}
        end
      end)

    release_unused_worktree_claims(in_worktree, transacted)
    transacted
  end

  # Releases uploads claimed and long text folded for a worktree launch whenever the
  # transaction did not record that message as the thread's prepared first run (refused
  # launch, non-reusable/missing thread, disabled provider, or resumed/duplicate launch).
  defp release_unused_worktree_claims(
         {:ok, _project, _command, _claims},
         {:ok, _created, {_project2, _cmd2, {:ok, {:prepared, _run_id}}}}
       ),
       do: :ok

  # A first message sent in place keeps what it claimed, but for a long text's file the
  # message does not name (`drop_unnamed/2`); a resend names its first copies.
  defp release_unused_worktree_claims(
         {:ok, :in_place, _command, {_copies, folded}},
         {:ok, _created, {:in_place, command, {:ok, decided}}}
       )
       when decided != :sent,
       do: drop_unnamed(command["threadId"], folded)

  defp release_unused_worktree_claims(
         {:ok, _project, command, {copies, folded}},
         _transacted
       ),
       do: drop_unnamed(command["threadId"], copies ++ folded)

  defp release_unused_worktree_claims(_in_worktree, _transacted), do: :ok

  # The thread's `change`, and with it the first message's run when the launch makes a
  # new worktree (`in_worktree`), decided as the thread will be once it is committed.
  defp with_first_run(_state, _thread_id, change, created, nil),
    do: {Enum.reject([change], &is_nil/1), {:ok, created, nil}}

  defp with_first_run(_state, _thread_id, _change, _created, {:error, _} = refused),
    do: {[], refused}

  defp with_first_run(state, thread_id, change, created, {:ok, project, command, _claims}) do
    {kind, id, patch} = change || {"thread", thread_id, %{}}

    launched = StreamState.with_changes(state, [{kind, id, patch}])

    decide =
      if project == :in_place,
        do: &decide_dispatch/3,
        else: &decide_message/3

    case decide.(launched, thread_id, command) do
      # A thread made for a message it cannot take is not made.
      {_changes, {:error, _} = refused} when created == :created ->
        {[], refused}

      {changes, decided} ->
        {Enum.reject([change], &is_nil/1) ++ changes, {:ok, created, {project, command, decided}}}
    end
  end

  defp reusable?(state, thread, project_id) do
    thread["projectId"] == project_id and thread["archivedAt"] == nil and
      thread["deletedAt"] == nil and state.floor == nil and
      StreamState.get(state, "message") == %{} and
      StreamState.get(state, "run") == %{}
  end

  # The first message is a command of its own (`<commandId>:initial-message`),
  # answered once like any client command.
  # Without a message id of its own, it takes one from the launch's command, so a retry
  # of the launch names the message it already sent.
  defp first_message(thread_id, input, message) do
    message
    |> then(
      &if(is_binary(input["commandId"]) and &1["messageId"] in [nil, ""],
        do: Map.put(&1, "messageId", "message:launch:#{input["commandId"]}"),
        else: &1
      )
    )
    |> Map.merge(%{
      "type" => "message.dispatch",
      "commandId" => "#{input["commandId"]}:initial-message",
      "threadId" => thread_id,
      "createdBy" => input["createdBy"] || "user",
      "creationSource" => input["creationSource"] || "web",
      "modelSelection" => input["modelSelection"],
      # The mode the launch named: the thread's may change while its workspace is prepared.
      "interactionMode" => input["interactionMode"],
      "contextChecked" => true
    })
  end

  defp launch_message(thread_id, strategy, command, titling, created, first, opts) do
    result = %{"threadId" => thread_id, "resumed" => created == :resumed}

    if titling,
      do:
        generate_title(
          thread_id,
          titling["requestId"],
          command["text"] || "",
          command["attachments"] || []
        )

    launched =
      case first do
        _ when command == nil ->
          {:ok, result}

        nil ->
          dispatch_once(command)

        # Recorded with the thread rather than dispatched, so its command is answered
        # from a receipt like one `dispatch_once/1` ran.
        {:in_place, command, {:ok, _} = decided} ->
          send_first = fn ->
            outcome = dispatched(thread_id, command, decided)

            with {:ok, %{} = sent} <- outcome, id when is_binary(id) <- command["commandId"] do
              key = "command-receipt:" <> id
              put_receipt(key, %{"ok" => sent, "threadId" => thread_id}, "launch:" <> key)
            end

            outcome
          end

          # The turn's start is a recorded effect that runs whoever waits on it.
          if opts[:start] == :background do
            {:ok, _} = Task.start(send_first)
            {:ok, %{"sequence" => sequence(thread_id)}}
          else
            send_first.()
          end

        {project, command, {:ok, {:prepared, run_id}}} ->
          :ok = HalC2.WorktreeSetup.start(thread_id, run_id, project, strategy, command["text"])
          {:ok, %{"sequence" => sequence(thread_id)}}

        {_, _, {:ok, :sent}} ->
          {:ok, %{"sequence" => sequence(thread_id)}}

        {_, _, refused} ->
          refused
      end

    with {:ok, _} <- launched, do: {:ok, result}
  end

  defp workspace_fields(%{"type" => "existing_worktree"} = strategy),
    do: %{"worktreePath" => strategy["worktreePath"], "branch" => strategy["branch"]}

  defp workspace_fields(%{"type" => "root", "branch" => branch}) when is_binary(branch),
    do: %{"branch" => branch}

  defp workspace_fields(_strategy), do: %{"branch" => nil}

  # The project a new worktree is made from, and the first message as it waits for
  # it: its attachments claimed and its run deferred, along with the files created so
  # `release_unused_worktree_claims/2` can clean them up if the launch does not record them.
  defp in_worktree(thread_id, thread, strategy, command) do
    project =
      case HalC2.Shell.row(node(), thread["projectId"]) do
        {"project", row} -> row
        _ -> nil
      end

    uploads = command["attachments"] || []

    with %{"workspaceRoot" => _} <- project || {:error, "The project is not on this MC."},
         {:ok, attachments} <-
           HalC2.Attachments.claim(thread_id, uploads, command["messageId"]),
         {:ok, command} <- claimed(thread_id, command, attachments) do
      folded = (command["attachments"] || []) -- attachments

      command =
        command
        |> Map.put("dispatchMode", %{"type" => "defer_start"})
        |> Map.put("workspacePreparation", AwaitedWorktree.preparation(strategy))

      {:ok, project, command, {copies(uploads, attachments), folded}}
    end
  end

  # The first message sent in the thread's own workspace, its attachments claimed as
  # `dispatch/1` claims them, with what `release_unused_worktree_claims/2` cleans up when
  # the launch does not record it.
  defp in_place(_thread_id, %{"messageId" => "import:" <> _ = id}),
    do: {:error, "Message id '#{id}' uses the reserved imported-session namespace."}

  defp in_place(_thread_id, %{"dispatchMode" => %{"type" => "defer_start"}}),
    do: {:error, "Only a thread launch can defer a message's start."}

  defp in_place(thread_id, command) do
    command = Map.put_new_lazy(command, "messageId", fn -> Entities.new_id("message") end)
    uploads = command["attachments"] || []

    with {:ok, attachments} <-
           HalC2.Attachments.claim(thread_id, uploads, command["messageId"]),
         {:ok, command} <- claimed(thread_id, command, attachments) do
      folded = (command["attachments"] || []) -- attachments
      {:ok, :in_place, command, {copies(uploads, attachments), folded}}
    end
  end

  # Titles a thread in the background: from its first message's `text` and
  # `attachments`, or, regenerating, from its user and assistant messages and
  # its `previous` title. The thread keeps its title until a new one arrives;
  # generation that fails or keeps the title clears the thread's in-flight
  # mark (`titleRegeneration`), and one that failed names its request in
  # `titleFailed` until the next title or request for one. All land only while
  # `request` is still the mark's, so a rename or a newer request made meanwhile wins. It is an effect
  # on its own lane, so it neither waits for nor delays the thread's provider
  # work; a first title that fails is retried by the effect worker, a
  # regeneration is tried once.
  defp generate_title(thread_id, request, text, attachments, previous \\ nil, fork_source \\ nil) do
    HalC2.Orchestration.Effects.enqueue(
      thread_id,
      "thread-title.generate",
      %{
        "requestId" => request,
        "text" => text,
        "attachments" => attachments,
        "previous" => previous,
        "forkSource" => fork_source
      },
      "title"
    )
  end

  defp title_effect(%{"threadId" => thread_id, "args" => args}, will_retry) do
    previous = args["previous"]

    {root, project, pull_requests} =
      case HalC2.Shell.row(node(), thread_id) do
        {"thread", row} ->
          # The worktree may have been cleaned up since: the title writer is
          # started in a folder that is still there, or the system's temp one.
          project = project_row(row["projectId"])

          root =
            Enum.find(
              [row["worktreePath"], project["workspaceRoot"]],
              &(is_binary(&1) and File.dir?(&1))
            )

          {root, project, PullRequests.visible(row["pullRequests"] || [])}

        _ ->
          {nil, nil, []}
      end

    opts = [
      attachments: args["attachments"] || [],
      previous_title: previous,
      pull_requests: pull_requests,
      fork_source: args["forkSource"],
      project_root: project["workspaceRoot"],
      project: project["title"]
    ]

    case HalC2.TextGeneration.thread_title(root || System.tmp_dir!(), args["text"] || "", opts) do
      {:ok, %{"title" => title}} when title != "New thread" ->
        if previous != nil and String.trim(title) == String.trim(previous),
          do: title_settled(thread_id, args),
          else: title_settled(thread_id, args, %{"title" => title})

        :ok

      # The writer answered, with nothing that can be a title.
      {:ok, _} ->
        title_settled(thread_id, args, %{"failed" => true})
        :ok

      failure ->
        message = "thread title not generated: #{inspect(failure)}"

        if will_retry and previous == nil do
          {:retry, message}
        else
          require Logger
          Logger.warning(message)
          title_settled(thread_id, args, %{"failed" => true})
          {:error, message}
        end
    end
  end

  # Clears the mark, only while the effect's request is the thread's in-flight one, and
  # lands what came of it: a `title`, that it `failed`, or nothing when the title was
  # kept. An effect enqueued by a release that did not carry its request lands as it
  # did then, unguarded, with no request to say failed.
  defp title_settled(thread_id, args, outcome \\ %{})

  defp title_settled(thread_id, %{"requestId" => request}, outcome),
    do:
      dispatch(
        Map.merge(outcome, %{
          "type" => "thread.title.regeneration.complete",
          "threadId" => thread_id,
          "requestId" => request
        })
      )

  defp title_settled(thread_id, _args, outcome),
    do:
      dispatch(
        outcome
        |> Map.take(["title"])
        |> Map.merge(%{
          "type" => "thread.metadata.update",
          "threadId" => thread_id,
          "regenerateTitle" => false
        })
      )

  defp regenerate_title(thread_id) do
    # The first message counts, so older runs' are read too.
    {thread, messages, ordinals} =
      HalC2.Streams.read(thread_id, fn state ->
        {StreamState.get(state, "thread")[thread_id] || %{}, title_messages(state),
         run_ordinals(state)}
      end)

    {messages, fork_source} = fork_title_context(thread, messages, ordinals)

    # The request in flight; one renamed away already has nothing left to title.
    case {thread["titleRegeneration"], HalC2.TextGeneration.Prompts.thread_context(messages)} do
      {%{"requestId" => request}, {"", []}} ->
        title_settled(thread_id, %{"requestId" => request})

      {%{"requestId" => request}, {text, attachments}} ->
        generate_title(thread_id, request, text, attachments, thread["title"] || "", fork_source)

      {_, _} ->
        :ok
    end
  end

  defp title_messages(state) do
    state
    |> HalC2.Projection.Timeline.shown_messages()
    |> Enum.filter(&(&1["role"] in ["user", "assistant"] and &1["streaming"] != true))
  end

  # Runs a rewind dropped are not part of the conversation.
  defp run_ordinals(state) do
    for run <- StreamState.list(state, "run"),
        run["status"] != "rolled_back",
        into: %{},
        do: {run["id"], run["ordinal"]}
  end

  # A fork holds a copy of its source's history: it is titled from its own messages,
  # with its source's title and messages up to the fork point (a fork of a fork's
  # include what it inherited) as `fork_source`. A fork whose source is gone, or
  # that has no messages of its own yet, is titled from what it holds.
  defp fork_title_context(
         %{"forkedFrom" => %{"type" => "run", "threadId" => source_id, "runId" => run_id}},
         messages,
         ordinals
       )
       when is_map_key(ordinals, run_id) do
    point = ordinals[run_id]
    own = Enum.filter(messages, &(&1["runId"] == nil or (ordinals[&1["runId"]] || 0) > point))

    source =
      HalC2.Streams.read(source_id, fn state ->
        source = StreamState.get(state, "thread")[source_id]

        if source != nil and source["deletedAt"] == nil do
          source_ordinals = run_ordinals(state)

          {source["title"] || "",
           Enum.filter(
             title_messages(state),
             &((source_ordinals[&1["runId"]] || point + 1) <= point)
           )}
        end
      end)

    with [_ | _] <- own,
         {title, inherited} <- source,
         {history, _} when history != "" <- HalC2.TextGeneration.Prompts.thread_context(inherited) do
      {own, %{"title" => title, "history" => history}}
    else
      _ when source == nil and own != [] -> {own, nil}
      _ -> {messages, nil}
    end
  end

  defp fork_title_context(_thread, messages, _ordinals), do: {messages, nil}

  @doc """
  Starts the run a prepared workspace was waiting for (`prepared-run.release`),
  completing its preparation item.
  """
  def release_prepared(thread_id, run_id) do
    decide = fn state ->
      thread = StreamState.get(state, "thread")[thread_id]
      runs = StreamState.list(state, "run")

      with %{"status" => "preparing"} = run <- StreamState.get(state, "run")[run_id],
           %{} = message <- StreamState.get(state, "message")[run["userMessageId"]] do
        {changes, result} = new_run(state, thread, runs, message, run)

        done =
          preparation(state, run_id, %{
            "status" => "completed",
            "title" => "Workspace ready",
            "output" => "Workspace preparation completed.",
            "exitCode" => 0
          })

        {changes ++ Enum.reject([done], &is_nil/1), result}
      else
        _ -> {[], {:error, "the run is not waiting for its workspace"}}
      end
    end

    case HalC2.Streams.transact(thread_id, :thread, decide) do
      {:ok, turn} ->
        begin_turn(thread_id, turn)

        started(
          thread_id,
          run_id,
          HalC2.Settings.provider_off(Map.get(turn, :project_id), turn.ids.instance) ||
            Limits.turn_refusal(turn.runtime_mode)
        )

      {:error, _} = error ->
        error
    end
  end

  # What waits for the turn of run `run_id` to start, promoted now that it has, in the
  # order sent: the steers the user sent while it prepared its workspace, and the goal
  # command sent after its own (`goal_stops/4`). One whose turn already ended (or never
  # started) goes first in the queue instead (`restart_promoted/2`).
  defp steer_prepared(thread_id, run_id) do
    for %{"steersRunId" => ^run_id, "id" => id} <- queued_runs(HalC2.Streams.state(thread_id)) do
      dispatch(%{
        "type" => "queued-message.promote-to-steer",
        "threadId" => thread_id,
        "queuedRunId" => id,
        "targetRunId" => run_id
      })
    end

    :ok
  end

  # An agent that cannot start fails its run before `start_turn` returns. A provider
  # turned off refused it (`begin_turn_now/2`) and `off` is why; otherwise the session
  # says.
  defp started(thread_id, run_id, off) do
    state = HalC2.Streams.state(thread_id)

    case StreamState.get(state, "run")[run_id] do
      %{"status" => "failed"} ->
        error =
          off ||
            state
            |> StreamState.list("provider-session")
            |> Enum.find_value(& &1["lastError"])

        {:error, error || "the run failed"}

      _ ->
        :ok
    end
  end

  @doc """
  Shows which phase a prepared run's workspace is in (`prepared-run.progress`):
  `"worktree"` or `"setup"`.
  """
  def progress_prepared(thread_id, run_id, phase) do
    title = if phase == "worktree", do: "Preparing worktree", else: "Starting setup script"

    HalC2.Streams.transact(thread_id, :thread, fn state ->
      case StreamState.get(state, "run")[run_id] do
        %{"status" => "preparing"} ->
          {Enum.reject([preparation(state, run_id, %{"title" => title})], &is_nil/1), :ok}

        _ ->
          {[], {:error, not_preparing(run_id)}}
      end
    end)
  end

  @doc """
  Tells the user something went wrong with a prepared run's workspace that does not stop
  the run: an error item on the thread.
  """
  def warn_prepared(thread_id, run_id, title, message) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      case StreamState.get(state, "run")[run_id] do
        nil ->
          {[], {:error, "Run #{run_id} does not exist."}}

        run ->
          ids = %{
            thread: thread_id,
            run: run_id,
            root_node: run["rootNodeId"],
            provider_thread: run["providerThreadId"]
          }

          id = "turn-item:workspace-preparation-warning:#{run_id}"

          item =
            Entities.turn_item(ids, id, "error", next_ordinal(state), "failed", Entities.now(), %{
              "title" => title,
              "failure" => %{
                "class" => "validation_error",
                "message" => message,
                "code" => nil,
                "retryable" => false
              }
            })

          {[create("turn-item", id, item)], :ok}
      end
    end)
  end

  @doc """
  Ends a run whose workspace could not be prepared (`failed` or `cancelled`). A
  failure (`OrchestrationV2ProviderFailure`) is shown on the preparation item and as
  an error item, as `prepared-run.fail` does. With `hold_queue: true` (a worktree
  that is not there) the messages queued behind it are held rather than run in the
  project's own checkout; retrying the run lets them follow it again. Without the
  option, that is a worktree preparation on a thread that has no worktree yet.
  """
  def fail_prepared(thread_id, run_id, status, failure \\ nil, opts \\ []) do
    result =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        case StreamState.get(state, "run")[run_id] do
          %{"status" => "preparing"} = run ->
            at = Entities.now()

            ended =
              upsert(state, "run", run_id, fn _ ->
                Map.merge(run, %{"status" => status, "completedAt" => at})
              end)

            item =
              case failure do
                %{"message" => message} ->
                  %{
                    "status" => "failed",
                    "title" => "Workspace preparation failed",
                    "output" => message,
                    "exitCode" => 1
                  }

                nil ->
                  %{"status" => status}
              end

            error =
              if failure do
                ids = %{
                  thread: thread_id,
                  run: run_id,
                  root_node: run["rootNodeId"],
                  provider_thread: run["providerThreadId"]
                }

                id = "turn-item:workspace-preparation-failure:#{run_id}"

                create(
                  "turn-item",
                  id,
                  Entities.turn_item(ids, id, "error", next_ordinal(state), "failed", at, %{
                    "title" => "Workspace preparation failed",
                    "failure" => failure
                  })
                )
              end

            # Without the worktree, what was queued behind it would start in the
            # project checkout: it waits for the user (`AwaitedWorktree.missing?/2`). A
            # caller that knows (`HalC2.WorktreeSetup`) passes `hold_queue`; left
            # to the run and thread (a `prepared-run.fail`), that is a worktree
            # preparation on a thread that has no worktree yet.
            thread = StreamState.get(state, "thread")[thread_id] || %{}

            hold_queue =
              Keyword.get(
                opts,
                :hold_queue,
                get_in(run, ["workspacePreparation", "type"]) == "worktree" and
                  thread["worktreePath"] == nil
              )

            held =
              if hold_queue,
                do: for(queued <- queued_runs(state), do: hold(state, queued)),
                else: []

            {Enum.reject([ended, preparation(state, run_id, item), error | held], &is_nil/1),
             {:ok, at}}

          _ ->
            {[], {:error, not_preparing(run_id)}}
        end
      end)

    # Heard first, by the turn triggers armed as the end committed: the queue moving on
    # can fail. It never started, so it has no answer.
    heard =
      with {:ok, finished_at} <- result do
        notify_turn_finished(thread_id, run_id, status, finished_at: finished_at, answer: "")
      end

    start_next(thread_id)
    notify_again(heard)

    # A child that never starts has no turn to report; a task waiting on it ends here.
    # Apart, so that one failing cannot lose the other's report.
    case result do
      {:ok, _finished_at} ->
        HalC2.Streams.Tasks.start(fn ->
          HalC2.Orchestration.Delegation.report(thread_id, run_id, status)
        end)

        HalC2.Streams.Tasks.start(fn -> HalC2.ScheduledTasks.run_ended(thread_id, run_id) end)
        HalC2.Streams.Tasks.start(fn -> HalC2.Space.PageAgent.report(thread_id) end)
        tell_plugin(thread_id, status, failure: failure, started: false)
        :ok

      error ->
        error
    end
  end

  @doc "Whether the thread is a delegated child, whose caller awaits its task's end."
  def delegated?(thread_id) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

    get_in(StreamState.get(state, "thread"), [thread_id, "lineage", "relationshipToParent"]) ==
      "subagent"
  end

  @doc """
  Puts a run back to waiting for its workspace (`HalC2.WorktreeSetup.retry/1`): the one
  the thread's missing worktree is made for (`AwaitedWorktree.run/2`), or, with the
  worktree there, the run whose setup failed in it. That one only while no other run of
  the thread ever started: one that ran means the thread went on without it, in the
  worktree a retry works in. The messages still queued behind it (held for the
  worktree, `AwaitedWorktree.missing?/2`) follow it again; ones the user took out of
  the queue stay out. The failure is resolved, so the error item it left goes.
  """
  def retry_prepared(thread_id, run_id) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      thread = StreamState.get(state, "thread")[thread_id]

      with %{} = run <- StreamState.get(state, "run")[run_id],
           true <- retries?(state, thread, run),
           # A run whose provider was turned off meanwhile would only fail once ready, as
           # one above what the machine's policy allows.
           nil <- Limits.turn_refusal(thread["runtimeMode"]),
           nil <-
             HalC2.Settings.provider_off(
               thread["projectId"],
               run["providerInstanceId"] || "codex"
             ) do
        retry_run(state, thread, run)
      else
        reason when is_binary(reason) -> {[], {:error, reason}}
        _ -> {[], {:error, "Run #{run_id} cannot be retried."}}
      end
    end)
  end

  defp retries?(state, thread, %{"id" => run_id} = run) do
    if AwaitedWorktree.missing?(state, thread) do
      match?(%{"id" => ^run_id}, AwaitedWorktree.run(state, thread))
    else
      run["status"] == "failed" and
        state
        |> StreamState.list("run")
        |> Enum.all?(&(&1["id"] == run_id or never_started?(&1)))
    end
  end

  # Still queued, or cancelled from the queue before it started.
  defp never_started?(run),
    do: run["status"] == "queued" or HalC2.Projection.Shell.cancelled_unstarted?(run)

  defp retry_run(state, thread, run) do
    {shown, strategy} =
      if run["status"] == "queued",
        do: {taken_over(state, thread, run), AwaitedWorktree.strategy(state, thread)},
        else: {shown_again(state, run["id"]), run["workspacePreparation"]}

    {ordinal, renumbered} =
      if run["status"] == "queued",
        do: start_ordinal(state, StreamState.list(state, "run"), run),
        else: {run["ordinal"], []}

    waiting =
      upsert(state, "run", run["id"], fn run ->
        run
        |> Map.drop(~w(queueHeld steersRunId unsent cutOffBy))
        |> Map.merge(%{
          "status" => "preparing",
          "ordinal" => ordinal,
          "queuePosition" => nil,
          "completedAt" => nil,
          "workspacePreparation" => strategy
        })
      end)

    changes = Enum.reject([waiting | shown ++ renumbered], &is_nil/1)
    ready = applied(state, changes)

    freed =
      for queued <- queued_runs(ready),
          do: upsert(ready, "run", queued["id"], &Map.put(&1, "queueHeld", false))

    freed = Enum.reject(freed, &is_nil/1)
    {changes ++ freed ++ renumber(applied(ready, freed)), :ok}
  end

  # The items of a run prepared before, as it is prepared again.
  defp shown_again(state, run_id) do
    item =
      preparation(state, run_id, %{
        "status" => "running",
        "title" => @preparing_workspace,
        "output" => nil,
        "exitCode" => nil,
        "completedAt" => nil
      })

    [
      item,
      {"turn-item", "turn-item:workspace-preparation-failure:#{run_id}", Patch.delete()}
    ]
  end

  # A queued message that goes ahead for a run the user stopped shows as one a launch
  # prepares (`prepare_run/4`).
  defp taken_over(state, thread, run) do
    message = StreamState.fetch(state, "message", run["userMessageId"]) || %{}
    prepared_items(state, thread, run, message, Entities.now())
  end

  defp not_preparing(run_id), do: "Run #{run_id} is not awaiting workspace preparation."

  # A stop for a run still waiting for its workspace (the one named, else the thread's
  # active one) ends it here: no provider has a turn to stop. The preparation item and
  # the stop's result say it ended before its agent started. Returns the changes and
  # the run's id, or nil when the stop is for a run past that.
  defp interrupt_preparing(state, command) do
    run =
      if command["runId"],
        do: stop_target(state, command["runId"]),
        else: Enum.find(StreamState.list(state, "run"), &(&1["status"] in @active_statuses))

    case run do
      %{"status" => "preparing", "id" => run_id} ->
        at = Entities.now()

        ended =
          upsert(
            state,
            "run",
            run_id,
            &Map.merge(&1, %{"status" => "interrupted", "completedAt" => at, "unsent" => true})
          )

        item =
          preparation(state, run_id, %{
            "status" => "interrupted",
            "title" => "Workspace preparation interrupted",
            "output" => command["reason"] || "Interrupted before provider start"
          })

        ids = %{
          thread: run["threadId"],
          run: run_id,
          root_node: run["rootNodeId"],
          provider_thread: run["providerThreadId"]
        }

        id = "turn-item:run:#{run_id}:signal:interrupt-result"

        # After the stop's request, which `stop_request/2` adds in the same commit.
        result =
          create(
            "turn-item",
            id,
            Entities.turn_item(
              ids,
              id,
              "run_interrupt_result",
              next_ordinal(state) + 1,
              "interrupted",
              at,
              %{
                "title" => "Interrupted",
                "parentItemId" => "turn-item:run:#{run_id}:signal:interrupt-request",
                "message" => "Run interrupted before provider start"
              }
            )
          )

        {Enum.reject([ended, item, result], &is_nil/1), {run_id, at}}

      _ ->
        {[], nil}
    end
  end

  # What follows a run stopped before its agent started, once flows heard it, as for
  # one whose workspace failed (`fail_prepared/5`): its setup stops as a cancel stops
  # it, the queue moves on unless the stop held it, and a task or page waiting on the
  # run hears it ended.
  defp interrupted_before_start(thread_id, run_id) do
    HalC2.WorktreeSetup.interrupted(thread_id, run_id)
    start_next(thread_id)

    HalC2.Streams.Tasks.start(fn ->
      HalC2.Orchestration.Delegation.report(thread_id, run_id, "interrupted")
    end)

    HalC2.Streams.Tasks.start(fn -> HalC2.ScheduledTasks.run_ended(thread_id, run_id) end)
    HalC2.Streams.Tasks.start(fn -> HalC2.Space.PageAgent.report(thread_id) end)
    tell_plugin(thread_id, "interrupted", started: false)
    :ok
  end

  # The plugin that started the thread hears a run end that no turn told it of, off this
  # process: it keeps the run's place until it does.
  defp tell_plugin(thread_id, status, opts),
    do: HalC2.Streams.Tasks.start(fn -> HalC2.Plugins.tell_owner(thread_id, status, opts) end)

  # A run an archive cancelled while its workspace was prepared: its setup stops as a
  # cancel stops it, and a task or page waiting on the run hears it ended. The queue
  # stays: the archive cancelled it.
  defp cancelled_before_start(thread_id, run_id) do
    HalC2.WorktreeSetup.interrupted(thread_id, run_id)

    HalC2.Streams.Tasks.start(fn ->
      HalC2.Orchestration.Delegation.report(thread_id, run_id, "cancelled")
    end)

    HalC2.Streams.Tasks.start(fn -> HalC2.Space.PageAgent.report(thread_id) end)
    tell_plugin(thread_id, "cancelled", started: false)
    :ok
  end

  # Run `run_id`'s end, heard by the turn triggers read just after it committed
  # (`:armed`, read now without it), off this process. `{:again, notice}` keeps the
  # armed triggers for `notify_again/1`, once the clean-up after the end is done, since
  # a retried end ends nothing: `HalC2.Streams.Tasks` may be down now, or the worker it
  # started go before it reaches a flow, and a flow hears a run's end once (its
  # trigger's key, `HalC2.Flows.turn_finished/4`).
  defp notify_turn_finished(thread_id, run_id, status, opts) do
    case Keyword.get_lazy(opts, :armed, &turn_triggers/0) do
      [] ->
        :ok

      armed ->
        flow_opts = Keyword.put(opts, :armed, armed)

        HalC2.Streams.Tasks.start(fn ->
          HalC2.Flows.turn_finished(thread_id, run_id, status, flow_opts)
        end)

        {:again, {thread_id, run_id, status, flow_opts}}
    end
  end

  defp notify_again({:again, {thread_id, run_id, status, opts}}) do
    _again = notify_turn_finished(thread_id, run_id, status, opts)
    :ok
  end

  defp notify_again(_heard), do: :ok

  # The turn triggers armed now; read straight after a run's end commits, the ones
  # that end may start, however long flows take to hear it.
  defp turn_triggers, do: HalC2.Flows.Live.activations(:turn)

  # Updates a prepared run's "Preparing workspace" item, when it has one.
  defp preparation(state, run_id, fields) do
    id = preparation_item_id(run_id)
    at = Entities.now()

    if StreamState.get(state, "turn-item")[id] do
      ended =
        if fields["status"] in ~w(completed failed cancelled interrupted),
          do: %{"completedAt" => at},
          else: %{}

      upsert(
        state,
        "turn-item",
        id,
        &Map.merge(&1, Map.merge(fields, Map.put(ended, "updatedAt", at)))
      )
    end
  end

  # The provider driver for an instance: its own id for ACP agents.
  @doc "The driver behind a provider instance."
  # With plugins running, the provider plugin serving the instance decides both.
  def driver_for(instance) do
    case HalC2.Plugins.provider(instance) do
      {:ok, driver, _module} -> driver
      {:missing, driver} -> driver
      _ -> builtin_driver(instance)
    end
  end

  defp builtin_driver("claudeAgent"), do: "claudeAgent"

  # An instance the settings add for Claude runs on Claude, as the built-in one does.
  defp builtin_driver(instance) do
    cond do
      HalC2.Acp.agent?(instance) -> instance
      HalC2.Settings.known_instance?(instance, "claudeAgent") -> "claudeAgent"
      true -> "codex"
    end
  end

  @doc "The runtime (a `HalC2.Plugins.ProviderAdapter`) for a provider instance."
  def runtime(instance) do
    case is_binary(instance) && HalC2.Plugins.provider(instance) do
      {:ok, _driver, module} ->
        if core_agent?(instance), do: builtin_runtime(instance), else: module

      _ ->
        builtin_runtime(instance)
    end
  end

  # A bundled plugin offers an ACP agent (`HalC2.Plugins.Bundled.AcpAgent`), but
  # the agent runs on the core's engine for it (ACP, or Pi's and Muse's own
  # protocols), which the sandbox, session release and provider commands here
  # know by name. A plugin of someone else's that claims the driver runs its own.
  defp core_agent?(instance) do
    driver = HalC2.Acp.driver(instance)
    driver != nil and HalC2.Plugins.declared(driver) == nil
  end

  defp builtin_runtime("claudeAgent"), do: HalC2.Claude.ThreadRuntime

  defp builtin_runtime(instance) when is_binary(instance) and instance != "codex" do
    cond do
      HalC2.Acp.driver(instance) == "pi" -> HalC2.Pi.ThreadRuntime
      HalC2.Acp.driver(instance) == "muse" -> HalC2.Muse.ThreadRuntime
      HalC2.Acp.agent?(instance) -> HalC2.Acp.ThreadRuntime
      HalC2.Settings.known_instance?(instance, "claudeAgent") -> HalC2.Claude.ThreadRuntime
      true -> HalC2.Codex.ThreadRuntime
    end
  end

  defp builtin_runtime(_codex), do: HalC2.Codex.ThreadRuntime

  # A thread has at most one active run. A stop that reaches it, pinned to it or not
  # pinned, goes only to the runtime of that run's provider. So stopping or restarting a
  # turn leaves the background work any provider left, the way it does on one provider.
  # Between turns, work an earlier turn left can sit in any provider's runtime, so every
  # runtime is asked and each stops the work of its own that the pin covers (#474). A
  # started turn nothing drives any more (its runtime stopped without ending it) ends
  # here, and a provider plugin that cannot stop a turn says so.
  # A stop naming a run the thread does not have is refused, and so is one for a
  # provider that cannot be interrupted, in its name, before anything is recorded or
  # any runtime is asked (#461). Between turns there is no provider to ask, and
  # `interrupt_undriven/2` decides.
  # A deleted thread ended its runs as it went (`archived_queue/3`): nothing of it
  # runs, so there is nothing to stop (#612).
  defp interrupt_policy(thread_id, run_id) do
    state = HalC2.Streams.state(thread_id)
    run = stop_target(state, run_id)

    instance =
      run && run["status"] in @active_statuses &&
        (run["providerInstanceId"] || get_in(run, ["modelSelection", "instanceId"]))

    cond do
      deleted?(state, thread_id) -> {:error, "no running turn"}
      run_id != nil and run == nil -> {:error, "no running turn"}
      instance -> HalC2.Orchestration.CommandPolicy.ensure(instance, :interrupt)
      true -> :ok
    end
  end

  # The run a stop is for: the one it names, or the active one when it names none.
  defp stop_target(state, nil),
    do: Enum.find(StreamState.list(state, "run"), &(&1["status"] in @active_statuses))

  defp stop_target(state, run_id), do: StreamState.get(state, "run")[run_id]

  @doc """
  Whether `thread_id` was deleted. A deleted thread ended its runs as it went, and no
  provider runtime starts for it afterwards (#612).
  """
  def thread_deleted?(thread_id), do: deleted?(HalC2.Streams.state(thread_id), thread_id)

  defp deleted?(state, thread_id),
    do: (StreamState.get(state, "thread")[thread_id] || %{})["deletedAt"] != nil

  # Asking a provider to stop is its own recorded effect. Work for the run
  # that has not reached the provider yet is cancelled with it.
  #
  # The effect carries the provider instance of the run it stops, so its try does not
  # read the thread's stream, which waits behind the stream's writes however long the
  # store holds them, past the try's limit (#2822). It cannot name the wrong runtime: a
  # run keeps the instance it was created with, and the stop is for that run. A run
  # that ends before the try is asked of that runtime alone, as when the stop came.
  defp interrupt_any(thread_id, run_id) do
    active =
      thread_id
      |> HalC2.Streams.state()
      |> stop_target(run_id)
      |> then(&(&1 && &1["status"] in @active_statuses && &1))

    pending = run_id || (active && active["id"])

    if pending,
      do: HalC2.Orchestration.Effects.cancel_pending(thread_id, "provider-turn.start", pending)

    case HalC2.Orchestration.Effects.run_now(
           thread_id,
           "provider-turn.interrupt",
           %{"runId" => run_id, "instanceId" => active && run_instance(active)},
           {thread_id, run_id}
         ) do
      :ok -> stop_unstarted(thread_id, active)
      {:ok, :held} -> :ok
      other -> other
    end
  end

  # A runtime that stopped the work an earlier turn left running answers the stop though it
  # never heard of the run the stop is for, whose start was cancelled before it got there
  # (while it waited for a provider update, say). That run ends here.
  defp stop_unstarted(thread_id, %{"id" => run_id}) do
    run = StreamState.get(HalC2.Streams.state(thread_id), "run")[run_id]

    if run["status"] == "starting" and not HalC2.Orchestration.TurnWatch.driven?(run_id),
      do: HalC2.Orchestration.TurnWriter.abandon(thread_id, run_id, "interrupted", nil),
      else: :ok
  end

  defp stop_unstarted(_thread_id, _no_run), do: :ok

  # `active` is the runtime of the turn the stop is for (`active_runtime/2`), nil
  # between turns.
  defp interrupt_provider(thread_id, run_id, active) do
    # A provider plugin that cannot stop a turn is not asked; `interrupt_undriven/2`
    # says so. A bundled provider's runtime is its plugin module, which `runtimes/2`
    # does not list.
    asked =
      case active do
        nil ->
          runtimes(:interrupt, 2)

        runtime ->
          if Code.ensure_loaded?(runtime) and function_exported?(runtime, :interrupt, 2),
            do: [runtime],
            else: []
      end

    results = Enum.map(asked, &interrupt_result(&1, thread_id, run_id))
    refusal = Enum.find(results, &(match?({:error, _}, &1) and not no_turn?(&1)))

    cond do
      :ok in results ->
        :ok

      :held in results ->
        {:ok, :held}

      # Between turns, a runtime whose background work would not stop (a Codex
      # terminal still listed after it was ended) says why.
      active == nil and refusal != nil ->
        refusal

      # A runtime that refuses the stop with a reason of its own — not that it
      # has no turn, but that the stop could not be delivered to the one it has
      # (the provider has not started it yet) — surfaces that reason: the turn
      # is the runtime's to run on, not an undriven one to abandon.
      active != nil and match?([{:error, _}], results) and
          not no_turn?(hd(results)) ->
        hd(results)

      true ->
        interrupt_undriven(thread_id, run_id)
    end
  end

  # A try of a stop follows one cut off on its way (given up by Effects, or crashed)
  # after it may have reached the runtime, so a runtime with no turn left now may be
  # that try's work: the stop is done, not refused as "no running turn" (#2822). A stop
  # refused outright is never tried again, so only a cut off one is.
  defp retried_stop({:error, _} = refusal, %{"attempts" => attempts})
       when is_integer(attempts) and attempts > 1,
       do: if(no_turn?(refusal), do: :ok, else: refusal)

  defp retried_stop(result, _effect), do: result

  defp no_turn?({:error, message}),
    do: String.starts_with?(message, "no active") or String.starts_with?(message, "no running")

  # A stop that reached the thread: stopped, or with no turn left to stop.
  defp stop_reached?(:ok), do: true
  defp stop_reached?({:error, @not_interruptible}), do: true
  defp stop_reached?({:error, message} = refusal) when is_binary(message), do: no_turn?(refusal)
  defp stop_reached?(_refusal), do: false

  # A runtime's answer to a stop: `:ok`, `:held`, its `{:error, message}`, or `:gone` for
  # one that died as it was asked (its turn is `interrupt_undriven/2`'s to end).
  defp interrupt_result(runtime, thread_id, run_id) do
    case runtime.interrupt(thread_id, run_id) do
      :ok -> :ok
      # The runtime has the stop and takes it in turn (`HalC2.RuntimeStop`): the run is
      # stopping, not gone, so the answer is not "no running turn" (#648).
      :held -> :held
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> :gone
    end
  rescue
    error in ArgumentError ->
      if error.message =~ "unknown registry", do: :gone, else: reraise(error, __STACKTRACE__)
  catch
    :exit, _ -> :gone
  end

  # The runtime of the pinned run if it is active, or of the active run for a stop
  # with no pin; nil between turns.
  defp active_runtime(thread_id, run_id) do
    run = stop_target(HalC2.Streams.state(thread_id), run_id)
    if run["status"] in @active_statuses, do: instance_runtime(run_instance(run))
  end

  defp run_instance(run), do: run["providerInstanceId"] || run["modelSelection"]["instanceId"]

  defp instance_runtime(instance), do: if(is_binary(instance), do: runtime(instance))

  # The thread's access changed. The next turn starts with it from the thread record; a
  # runtime that can change a running turn's access (`set_runtime_mode/2`, which must
  # not block) is told now, so the user's switch is not ignored until the turn ends. So is
  # an idle Muse, whose next turn may be one it starts by itself, and an idle Codex, whose
  # session keeps what the user always allowed in the mode they leave.
  defp runtime_mode_changed(thread_id, mode) do
    idle_too = [HalC2.Muse.ThreadRuntime, HalC2.Codex.ThreadRuntime]

    for runtime <- Enum.uniq([active_runtime(thread_id, nil) | idle_too]),
        runtime && Code.ensure_loaded?(runtime) &&
          function_exported?(runtime, :set_runtime_mode, 2),
        do: runtime.set_runtime_mode(thread_id, mode)
  end

  # The thread's model selection changed. A runtime that can switch a running turn
  # (`apply_selection/2`, which must not block) is told now, so the turn goes on with it
  # (Upstream #34563); otherwise the next turn starts with it.
  defp selection_changed(thread_id, selection) do
    runtime = active_runtime(thread_id, nil)

    if is_map(selection) && runtime && Code.ensure_loaded?(runtime) &&
         function_exported?(runtime, :apply_selection, 2),
       do: runtime.apply_selection(thread_id, selection)
  end

  @doc """
  Whether a stop pinned to `run_id` reaching a runtime between turns names a run
  that started before `latest`, the run of the runtime's latest turn, or one the
  thread does not have: the work `latest` left is not that stop's to end (#474). A
  stop naming `latest` or a later run (one on another provider) ends it.
  """
  def earlier_run?(thread_id, run_id, latest) do
    runs = StreamState.get(HalC2.Streams.state(thread_id), "run")

    case {runs[run_id], runs[latest]} do
      {%{"ordinal" => pinned}, %{"ordinal" => last}} -> pinned < last
      _ -> true
    end
  end

  @doc """
  Runs `call`, a runtime's call into a thread's session. A session that stopped after
  the runtime looked it up, however it stopped (released as idle, crashed), answers
  `gone`, as one the lookup did not find would; one that is only slow still exits the
  caller. Only the exit of a `GenServer.call` reads as a stopped session, which covers
  every built-in runtime; a runtime that exits any other way still exits the caller. One
  that stopped because the MC's storage failed it answers `{:error, told}`, what the user
  is told of that (`HalC2.StoreFailure`), since `gone` would hide what they can clear up.

  "Stopped" is not an explicit refusal: a session that took the call's work (an
  answer sent to the provider) and then died before replying reads the same as one
  that died before taking it. Callers that retry on `gone` can therefore report an
  answer that landed as missing; for the built-in runtimes the provider connection
  dies with the runtime, so a taken-but-unacknowledged call is lost with it.

  A steer is not a caller either: `ask_steer/4` reads every exit as a refusal, since
  its message is already in the turn and only a refusal takes it back out.
  `start_turn/2` is deliberately not a caller: its retry re-dispatches the turn, so
  it retries only where the work provably never started (`{:shutdown, :released}`
  and `:noproc`); a runtime killed or crashing as a turn starts fails the run
  rather than risking the turn starting twice.
  """
  def session_call(call, gone) do
    call.()
  catch
    :exit, {why, {GenServer, :call, _}} when why != :timeout ->
      case HalC2.StoreFailure.told(why) do
        nil ->
          log_unexpected_stop(why)
          gone

        told ->
          {:error, told}
      end
  end

  # An exit outside the ways a session stops is some other server's failure read as
  # "gone" (a call a runtime adapter makes in the caller's process); say so, so the
  # misclassification stays diagnosable instead of dropping the reason. The
  # expected reasons can still be a nested call's, not the session's: most
  # built-in closures are single calls (respond, the Claude/ACP rollback inner
  # calls, Codex feedback), but the Codex/ACP/Pi rollback
  # closures run `ensure()` — a sessions-supervisor call — before the session
  # call, so a supervisor exit there is logged at debug as an expected stop.
  # A plugin adapter's closure need not be a single call either. They are
  # logged at debug rather than dropped silently.
  defp log_unexpected_stop(why) when why in [:noproc, :normal, :shutdown, :killed],
    do: log_stop_at_debug(why)

  defp log_unexpected_stop({:shutdown, _} = why), do: log_stop_at_debug(why)

  defp log_unexpected_stop(why) do
    require Logger
    Logger.warning("a session call read as stopped exited with #{inspect(why)}")
  end

  defp log_stop_at_debug(why) do
    require Logger
    Logger.debug("a session call read as stopped exited with #{inspect(why)}")
  end

  defp interrupt_undriven(thread_id, run_id) do
    state = HalC2.Streams.state(thread_id)
    runs = StreamState.list(state, "run")
    run = stop_target(state, run_id)
    latest = Enum.max_by(runs, &(&1["ordinal"] || 0), fn -> nil end)
    thread = StreamState.get(state, "thread")[thread_id]
    deleted? = thread != nil and thread["deletedAt"] != nil

    cond do
      # A turn still being handed to its provider, or one nothing drives any
      # more, is ended here: the provider never starts it, or has nothing to
      # stop. Pending work for it is cancelled first (`interrupt_any/2`).
      run != nil and run["status"] in ~w(starting running waiting) and
          not HalC2.Orchestration.TurnWatch.driven?(run["id"]) ->
        HalC2.Orchestration.TurnWriter.abandon(thread_id, run["id"], "interrupted", nil)

      # The turn ended as the stop arrived: the provider says it is not active,
      # and the stop counts as done rather than an error to retry. A run that
      # failed or was cancelled is a different answer: nothing was stopped.
      run != nil and latest != nil and run["id"] == latest["id"] and
        run["status"] == "completed" and not deleted? ->
        :ok

      true ->
        interrupt_refusal(run)
    end
  end

  defp interrupt_refusal(run) do
    instance = run && run["providerInstanceId"]

    cannot =
      with instance when is_binary(instance) <- instance,
           {:ok, _driver, module} <- HalC2.Plugins.provider(instance),
           false <- function_exported?(module, :interrupt, 2) do
        instance
      else
        _ ->
          if is_binary(instance) and
               not HalC2.Orchestration.CommandPolicy.instance_supports?(instance, :interrupt),
             do: instance
      end

    cond do
      cannot ->
        {:error, HalC2.Orchestration.UserFacingErrors.capability_message(cannot, :interrupt)}

      # A failed run has nothing left to stop, whether or not it reached its provider.
      run["status"] == "failed" ->
        {:error, @not_interruptible}

      true ->
        {:error, "no running turn"}
    end
  end

  # A message sent with its uploads joining the thread before it names them. The copies
  # and the folded text no message then names go: a refused message's, so its uploads can
  # be sent again, or those of a resend that names others than the message has. A send
  # that fails without saying whether the message was taken keeps its copies, which the
  # message finds when it is sent again (`HalC2.Attachments.claim/3`).
  # `closing` gives the changes written with the message when the thread takes it, from the
  # state and the message with its claimed files, or refuses the message.
  defp send_claimed(thread_id, command, closing \\ fn _state, _message -> {:ok, []} end) do
    uploads = command["attachments"] || []

    recorded =
      one_send(command, fn ->
        with {:ok, attachments} <-
               HalC2.Attachments.claim(thread_id, uploads, command["messageId"]),
             {:ok, command} <- claimed(thread_id, command, attachments) do
          {decided, _moved, _titling} = recorded = record_message(thread_id, command, closing)
          copies = copies(uploads, attachments)
          folded = command["attachments"] -- attachments
          kept? = match?({:ok, _}, decided) and decided != {:ok, :sent}
          drop_unnamed(thread_id, if(kept?, do: folded, else: copies ++ folded))
          {:recorded, command, recorded, if(kept?, do: copies ++ folded, else: [])}
        end
      end)

    with {:recorded, claimed, recorded, files} <- recorded do
      sent = send_recorded(thread_id, claimed, recorded)

      # Taken into the thread, then refused by the provider.
      if match?({:error, _}, sent),
        do: one_send(command, fn -> drop_unnamed(thread_id, files) end)

      sent
    end
  end

  # One send of a message at a time claims its uploads and records it, so a send that is
  # refused cannot remove the copies another is about to name.
  defp one_send(command, fun) do
    if pending_upload?(command) do
      key = {__MODULE__, :send, command["threadId"], command["messageId"]}
      :global.trans({key, self()}, fun, [node()])
    else
      fun.()
    end
  end

  # The copies claiming `uploads` made or found, without what the thread already had.
  defp copies(uploads, claimed) do
    for {%{"id" => from}, %{"id" => id} = copy} <- Enum.zip(uploads, claimed),
        from != id,
        do: copy
  end

  defp record_message(thread_id, command, closing) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      {changes, result} =
        with {:ok, closed} <- closing.(state, command),
             {changes, {:ok, decided} = result} when decided != :sent <-
               decide_dispatch(applied(state, closed), thread_id, command) do
          {closed ++ changes, result}
        else
          {:error, _} = refused -> {[], refused}
          decided -> decided
        end

      titling = if match?({:ok, d} when d != :sent, result), do: first_title(state, command)
      changes = Enum.reject(changes ++ [titling], &is_nil/1)
      {changes, {result, Selection.moved(state, thread_id, changes), titling != nil}}
    end)
  end

  defp send_recorded(thread_id, command, {{:ok, :sent} = decided, _moved, _titling}),
    do: dispatched(thread_id, command, decided)

  defp send_recorded(thread_id, command, {{:ok, _} = decided, moved, titling}) do
    if titling, do: regenerate_title(thread_id)

    case dispatched(thread_id, command, decided) do
      {:ok, %{} = reply} -> {:ok, Map.merge(reply, revised(moved))}
      other -> other
    end
  end

  defp send_recorded(_thread_id, _command, {{:error, _} = refused, _moved, _titling}),
    do: refused

  # A thread an agent named before its first message (an MCP launch that tracks an
  # issue, say) keeps that name when the user's first message arrives, and has it
  # refined from the message in the background with the name as the previous title
  # (Upstream #35117). The mark this returns is that title in flight. A launch's own
  # first message is titled by the launch (`generateTitle`), the MC's own messages
  # title nothing, and a fork has its source's messages, so it never takes this path.
  defp first_title(state, %{"threadId" => thread_id} = command) do
    thread = StreamState.get(state, "thread")[thread_id]

    if thread["createdBy"] == "agent" and
         String.trim(thread["title"] || "") not in ["", "New thread"] and
         thread["titleRegeneration"] == nil and command["notification"] == nil and
         not String.ends_with?(command["commandId"] || "", ":initial-message") and
         not Enum.any?(StreamState.all(state, "message"), &(&1["role"] == "user")) do
      mark = %{
        "requestId" => command["commandId"] || command["messageId"],
        "startedAt" => Entities.now()
      }

      upsert(
        state,
        "thread",
        thread_id,
        &Entities.with_title(&1, %{"titleRegeneration" => mark})
      )
    end
  end

  defp still_sending?(reason), do: match?(%{"code" => "message_still_sending"}, reason)

  # What a reply says of the selection its command changed (`Selection.moved/3`).
  defp revised(nil), do: %{}
  defp revised(rev), do: %{"selectionRevision" => rev}

  @doc false
  # One try of a recorded effect (`HalC2.Orchestration.Effects`); `payload` is
  # what only this process can carry (a decided turn), `args` what a replay
  # after a restart rebuilds from.
  def execute_effect(%{"type" => type} = effect, payload, will_retry) do
    thread_id = effect["threadId"]
    args = effect["args"] || %{}

    case type do
      "provider-turn.start" ->
        # Work cancelled (or settled by a restart) before it started never
        # reaches the provider.
        run = StreamState.get(HalC2.Streams.state(thread_id), "run")[args["runId"]]

        if payload != nil and run != nil and run["status"] in @active_statuses do
          start_or_hand_over(thread_id, payload, will_retry)
        else
          :ok
        end

      "provider-turn.interrupt" ->
        {^thread_id, run_id} = payload || {thread_id, args["runId"]}

        # A stop recorded before it carried its instance reads the run (`interrupt_any/2`).
        active =
          case Map.fetch(args, "instanceId") do
            {:ok, instance} -> instance_runtime(instance)
            :error -> active_runtime(thread_id, run_id)
          end

        thread_id |> interrupt_provider(run_id, active) |> retried_stop(effect)

      "provider-turn.restart" ->
        {^thread_id, run_id} = payload || {thread_id, args["runId"]}
        _ = interrupt_provider(thread_id, run_id, active_runtime(thread_id, run_id))
        :ok

      "provider-turn.steer" ->
        {instance, ^thread_id, run_id, input} = payload
        ask_steer_now(instance, thread_id, run_id, input)

      "runtime-request.respond" ->
        {^thread_id, request_id, response} = payload
        respond_now(thread_id, request_id, response)

      "provider-session.detach" ->
        _ = stop_session(thread_id)
        :ok

      "provider-thread.rollback" ->
        HalC2.Orchestration.Rollback.run(effect)

      # A page's agent keeps working for the continuation a restart promised it
      # (`HalC2.Space.PageAgent.reconcile/1`), so it hears when that cannot happen: on a
      # refusal, which is never retried, and on the last try of a crash.
      # It is checked again when it runs (`Recovery.deliverable?/2`), which can be well
      # after the restart asked for it; one no longer wanted is dropped.
      "provider-runtime.continue" ->
        try do
          if args["runId"] == nil or
               HalC2.Orchestration.Recovery.deliverable?(thread_id, args["runId"]),
             do: dispatch(args["command"]),
             else: :refused
        catch
          kind, reason ->
            # A continuation stopped while git ran is not one that cannot happen.
            HalC2.Git.exit_if_stopped()
            unless will_retry, do: HalC2.Space.PageAgent.report(thread_id)
            :erlang.raise(kind, reason, __STACKTRACE__)
        else
          {:ok, _} ->
            :ok

          :refused ->
            HalC2.Space.PageAgent.report(thread_id)
            :ok

          {:error, message} ->
            HalC2.Space.PageAgent.report(thread_id)
            {:error, message}
        end

      "checkpoint.capture" ->
        checkpoint =
          HalC2.Checkpoint.capture_run(
            args["cwd"],
            args["scopeId"],
            args["runOrdinal"],
            args["runId"],
            args["rootNodeId"],
            thread_id,
            args["at"]
          )

        # Replayed after a restart, with no turn waiting on it: it completes the run.
        if payload != :turn,
          do:
            HalC2.Orchestration.TurnWriter.checkpointed(
              thread_id,
              args["runId"],
              args,
              checkpoint
            )

        {:ok, checkpoint}

      # The terminals close and their saved output goes, running or not. An archive's
      # cleanup does nothing once that archive no longer stands: the terminals then
      # are the unarchived thread's. Its check and the removal hold the thread's
      # archive lease, which an unarchive takes too (`archive_lease/3`), so a terminal
      # opened after an unarchive is never one it closes. A file that could not be
      # removed is retried like any failing effect, then kept as a failed record.
      "terminal.cleanup" ->
        HalC2.WorkspaceLease.with_lease({:archive, thread_id}, fn ->
          if Map.has_key?(args, "archivedAt") and args["archivedAt"] != archived_at(thread_id) do
            :ok
          else
            case HalC2.Terminal.close(%{"threadId" => thread_id, "deleteHistory" => true}) do
              {:ok, _} -> :ok
              {:error, message} -> {:retry, message}
            end
          end
        end)

      "attachment.cleanup" ->
        HalC2.Attachments.delete_thread(thread_id)

      # An archive's clean-up leaves the devices an unarchived thread has, or opens: it
      # holds no lease, which an unarchive would wait on for as long as a release takes.
      "device.cleanup" ->
        at = args["archivedAt"]

        if at != nil and at != archived_at(thread_id) do
          :ok
        else
          case HalC2.Devices.release_thread(thread_id, at) do
            {:ok, _} -> :ok
            {:error, error} -> {:retry, "#{error["message"]} (#{error["cause"]})"}
          end
        end

      # The tasks bound to a deleted thread go with it (upstream #22070). One a boot runs
      # again waits for the boot to end: the scheduler and the flows start after effects.
      "scheduled-tasks.cleanup" ->
        if effect["interrupted"] && Process.whereis(HalC2.Supervisor),
          do: Supervisor.count_children(HalC2.Supervisor)

        if Process.whereis(HalC2.ScheduledTasks),
          do: HalC2.ScheduledTasks.delete_bound(thread_id),
          else: :ok

      "side-chats.cleanup" ->
        SideChat.delete_all(thread_id)

      "thread-title.generate" ->
        title_effect(effect, will_retry)

      other ->
        {:error, "unknown effect #{other}"}
    end
  end

  @doc """
  `message.dispatch` decided inside a transaction of the thread's stream, for a caller
  that records the message together with its own changes; `dispatched/3` finishes it
  once the transaction has committed.
  """
  # The MC's compaction of an idle Claude thread goes out only while the run it was for
  # still rests there: a message, or a delegated result's turn, that started in the
  # meantime ends it (upstream #33863). It wakes nothing: the thread stays as the user
  # left it (`woken/4`).
  def decide_dispatch(state, thread_id, %{"idleCompactionOfRunId" => run_id} = command) do
    if HalC2.Claude.IdleCompaction.still_idle?(state, run_id),
      do: decide_message(state, thread_id, Map.delete(command, "idleCompactionOfRunId")),
      else: {[], {:error, "Thread #{thread_id} is no longer idle since run #{run_id}."}}
  end

  def decide_dispatch(state, thread_id, command) do
    began = System.os_time(:millisecond)

    case decide_message(state, thread_id, command) do
      {[], {:ok, :sent}} = sent ->
        sent

      {changes, {:ok, decided} = result} ->
        saved = if steered?(command, decided), do: steered_selection(state, thread_id, command)

        {Enum.reject([woken(state, thread_id, command, began) | changes] ++ [saved], &is_nil/1),
         result}

      refused ->
        refused
    end
  end

  # A message the user steers with (one the MC sent as a steer, asked for or not, or a
  # steer that came after its turn ended and runs as a follow-up).
  defp steered?(command, decided) do
    match?({:steer, _, _}, decided) or command["deliveryIntent"] == "steer" or
      get_in(command, ["dispatchMode", "type"]) == "steer_active"
  end

  # The model and thinking level a user steers with are the thread's next-turn
  # selection, compared with what the thread has saved rather than with the running
  # turn's, so steering back to the running choice saves that too (upstream #14725).
  # A selection on another provider takes the thread over when its turn starts
  # (`new_run/5`), and the MC's own messages are no choice.
  defp steered_selection(state, thread_id, message) do
    selection = message["modelSelection"]

    upsert(state, "thread", thread_id, fn thread ->
      current = thread["modelSelection"] || %{}

      if is_map(selection) and not Selection.same_selection?(selection, current) and
           not agent_message?(message) and
           selection["instanceId"] in [nil, current["instanceId"] || thread["providerInstanceId"]],
         do:
           Map.merge(
             thread,
             thread_fields(
               "thread.model-selection.set",
               %{"modelSelection" => selection},
               thread,
               Entities.now()
             )
           )
    end)
  end

  @doc "What follows a committed `decide_dispatch/3`: starting the turn, steering or interrupting."
  def dispatched(thread_id, command, {:ok, decided}) do
    case decided do
      status when status in [:queued, :sent] ->
        {:ok, %{"sequence" => sequence(thread_id)}}

      :awaits_worktree ->
        HalC2.WorktreeSetup.awaited(thread_id)
        {:ok, %{"sequence" => sequence(thread_id)}}

      {:steer, run, message_id} ->
        steer(thread_id, run, message_id, command)

      {:restart, active_run_id, run_id} ->
        # The queued message goes first, behind only the agent's delegated results
        # (`queue_run/5`); the interrupted run's end starts it.
        _ =
          HalC2.Orchestration.Effects.run_now(
            thread_id,
            "provider-turn.restart",
            %{"runId" => active_run_id},
            {thread_id, active_run_id}
          )

        await_restart(thread_id, active_run_id, run_id)
        {:ok, %{"sequence" => sequence(thread_id)}}

      turn ->
        begin_turn(thread_id, turn)
        {:ok, %{"sequence" => sequence(thread_id)}}
    end
  end

  # A restart's message starts when the run it interrupted ends (`start_next/1`). A
  # provider that never ends that run fails the restart instead, so no second turn runs
  # alongside the first. Bundled runtimes settle a turn that ignores a restart's stop within
  # their own deadline (Codex's `:codex_interrupt_deadline_ms`), well inside this one.
  defp await_restart(thread_id, interrupted, run_id) do
    deadline =
      System.monotonic_time(:millisecond) +
        Application.get_env(:hal_c2, :restart_end_ms, @restart_end_ms)

    Task.start(fn ->
      :ok = HalC2.Streams.watch(thread_id, self())
      unless run_ended?(thread_id, interrupted, deadline), do: fail_restart(thread_id, run_id)
    end)
  end

  defp run_ended?(thread_id, run_id, deadline) do
    if StreamState.get(HalC2.Streams.state(thread_id), "run")[run_id]["status"] in @active_statuses do
      receive do
        {:hal_c2_stream, ^thread_id, _} -> run_ended?(thread_id, run_id, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> false
      end
    else
      true
    end
  end

  defp fail_restart(thread_id, run_id) do
    failure = %{
      "class" => "provider_error",
      "message" => "The provider turn did not end before the restart.",
      "code" => "restart_timeout",
      "retryable" => true
    }

    goal_queue_change(
      thread_id,
      [run_id],
      &fail_queued(&1, run_id, "Restart failed", failure)
    )
  end

  @doc """
  Ends a run that left the queue without starting as failed, with an error item titled
  `title` that carries `failure` (`OrchestrationV2ProviderFailure`). Nothing for a run
  that is no longer queued.
  """
  def fail_queued(state, run_id, title, failure) do
    case StreamState.get(state, "run")[run_id] do
      %{"status" => "queued"} = run ->
        at = Entities.now()

        ids = %{
          thread: run["threadId"],
          run: run_id,
          root_node: run["rootNodeId"],
          provider_thread: run["providerThreadId"]
        }

        id = "turn-item:queued-failure:#{run_id}"

        [
          upsert(
            state,
            "run",
            run_id,
            &Map.merge(&1, %{"status" => "failed", "queuePosition" => nil, "completedAt" => at})
          ),
          create(
            "turn-item",
            id,
            Entities.turn_item(ids, id, "error", next_ordinal(state), "failed", at, %{
              "title" => title,
              "failure" => failure
            })
          )
        ]

      _ ->
        []
    end
  end

  # A message brings a settled or snoozed thread back to the active list: it is neither settled nor held active by hand any more.
  # A message wakes the thread. One from the user also drops a settle its agent asked
  # for during its turn (`requested_settle/5`): the user wants more work.
  defp woken(state, thread_id, command, began) do
    thread = StreamState.get(state, "thread")[thread_id]

    unsettled =
      case thread["settledOverride"] do
        nil ->
          %{}

        "settled" ->
          %{"settledOverride" => nil, "settledAt" => nil, "unsettledAt" => Entities.now()}

        _ ->
          %{"settledOverride" => nil, "settledAt" => nil}
      end

    unsnoozed =
      if thread["snoozedUntil"] != nil,
        do: snooze_fields(thread, nil, nil),
        else: %{}

    request =
      if thread["settleRequest"] != nil and not agent_message?(command),
        do: %{"settleRequest" => nil},
        else: %{}

    # A thread nobody has opened has no read watermark, and so never reads unread. Its
    # first real message starts one just before it, so the turn it starts is unseen
    # until the user opens the thread (a /compact or /logout starts no conversation).
    watermark =
      if thread["lastVisitedAt"] == nil and maintenance(command) == nil,
        do: %{"lastVisitedAt" => JS.iso(began - 1)},
        else: %{}

    upsert(
      state,
      "thread",
      thread_id,
      &(&1
        |> Map.merge(unsettled)
        |> Map.merge(unsnoozed)
        |> Map.merge(request)
        |> Map.merge(watermark))
    )
  end

  defp sequence(thread_id), do: HalC2.Streams.sequence(thread_id)

  # An access change names the version of this MC's rows that holds it, so a client
  # shows the pick until its rows reach it, whichever arrives first.
  defp shell_version("thread.runtime-mode.set") do
    case HalC2.Shell.version() do
      {epoch, rev} when is_binary(epoch) ->
        %{"shell" => %{"mc" => to_string(node()), "epoch" => epoch, "rev" => rev}}

      _ ->
        %{}
    end
  end

  defp shell_version(_type), do: %{}

  # A stop for a run that already ended (a client still showing it) holds nothing, and
  # only the user's Stop holds a delegated result (hal-c2#3173).
  defp stop_request(state, command) do
    requested = interrupt_request(state, command)
    stopped = stop_target(state, command["runId"])

    held =
      if command["holdQueue"] != false and requested != [] and
           (stopped || %{})["status"] in @active_statuses,
         do:
           for(
             run <- queued_runs(state),
             command["stopDelegated"] == true or
               not delegated_result?(StreamState.fetch(state, "message", run["userMessageId"])),
             do: hold(state, run)
           ),
         else: []

    Enum.reject(requested ++ held, &is_nil/1)
  end

  # The user's Stop of thread `thread_id` ends its pull request watches
  # (`HalC2.PullRequests.Wakes.stopped?/2`) when it has a turn, or work it waits on, to
  # stop: `{changes, only_watched?}`, whether those watches are all it waited on.
  defp watches_stopped(state, thread_id, %{"stopDelegated" => true}) do
    # A task's child may be gone, or never have been made.
    exists? = StreamState.get(state, "thread")[thread_id] != nil
    row = if exists?, do: HalC2.Projection.Shell.thread_shell(state), else: %{}
    waits = row["pendingBackgroundTasks"] || []

    if row["activityRunStatus"] != nil or waits != [] do
      mark = upsert(state, "thread", thread_id, &Map.put(&1, "watchesStoppedAt", Entities.now()))
      {List.wrap(mark), waits != [] and HalC2.Projection.BackgroundWork.own(waits) == []}
    else
      {[], false}
    end
  end

  defp watches_stopped(_state, _thread_id, _command), do: {[], false}

  # A stop the agent has not acted on within `:stop_unanswered_ms` (15 s) is marked
  # unanswered (`unresponsiveAt`): the clients say "Agent not responding to Stop" and
  # offer Force stop. The run keeps running meanwhile: its agent may still be at work.
  # `TurnWatch` keeps the time, for as long as the MC runs and no longer: the VM's own
  # timer (`:timer`) outlives the MC (hal-c2#3636), and the streams can restart without it.
  defp watch_stop(thread_id, run_id, after_ms \\ stop_unanswered_ms()) do
    if HalC2.Orchestration.TurnWatch.watch_stop(thread_id, run_id, after_ms) == :stopped do
      require Logger

      Logger.warning(
        "the stop of run #{run_id} is not watched: Force stop is not offered if it goes unanswered"
      )
    end

    :ok
  end

  defp stop_unanswered_ms, do: Application.get_env(:hal_c2, :stop_unanswered_ms, 15_000)

  @doc """
  Watches again each stop of thread `thread_id` that an earlier MC was watching
  (`watch_stop/3` keeps its deadline only in memory, hal-c2#3374): a stop of a run
  still active, not yet marked unanswered, is marked once what is left of its 15 s
  from the request has passed, at once if it already has. Recovery calls it for each
  thread whose turn it reattached after a restart.
  """
  def rewatch_stops(thread_id) do
    state = HalC2.Streams.state(thread_id)
    requests = StreamState.get(state, "turn-item")
    now = DateTime.utc_now()

    for %{"id" => run_id, "status" => status} <- StreamState.list(state, "run"),
        status in @active_statuses,
        %{"startedAt" => at} = request <- [
          requests["turn-item:run:#{run_id}:signal:interrupt-request"]
        ],
        request["unresponsiveAt"] == nil,
        {:ok, requested, _} <- [DateTime.from_iso8601(at)] do
      left = stop_unanswered_ms() - DateTime.diff(now, requested, :millisecond)
      watch_stop(thread_id, run_id, max(left, 0))
    end

    :ok
  end

  @doc false
  # `watch_stop/3`'s deadline: marks the stop of run `run_id` unanswered if the run is
  # still active.
  def stop_unanswered(thread_id, run_id) do
    item_id = "turn-item:run:#{run_id}:signal:interrupt-request"

    HalC2.Streams.transact(thread_id, :thread, fn state ->
      run = StreamState.get(state, "run")[run_id]
      request = StreamState.get(state, "turn-item")[item_id]

      if run["status"] in @active_statuses and request != nil and
           request["unresponsiveAt"] == nil,
         do:
           {[upsert(state, "turn-item", item_id, &Map.put(&1, "unresponsiveAt", Entities.now()))],
            :ok},
         else: {[], :ok}
    end)
  end

  # A Force stop after a Stop marks the stop's request: its result says so.
  defp force_mark(state, run_id, at), do: request_change(state, run_id, %{"forcedAt" => at})

  defp request_change(state, run_id, fields) do
    upsert(state, "turn-item", "turn-item:run:#{run_id}:signal:interrupt-request", fn
      nil -> nil
      request -> Map.merge(request, fields)
    end)
  end

  defp stopped?(_thread_id, nil), do: false

  defp stopped?(thread_id, run_id) do
    state = HalC2.Streams.state(thread_id)

    match?(%{"status" => "interrupted"}, StreamState.get(state, "run")[run_id]) and
      StreamState.get(state, "turn-item")["turn-item:run:#{run_id}:signal:interrupt-request"] !=
        nil
  end

  defp hold(state, run), do: upsert(state, "run", run["id"], &Map.put(&1, "queueHeld", true))

  # A held message the user sends now, after `changes`: it waits only for the turn it stops,
  # and the rest of the held queue stays held.
  defp unheld(state, changes, run_id),
    do: state |> with_changes(changes) |> upsert("run", run_id, &Map.put(&1, "queueHeld", false))

  # The run is active and the user asked for it to stop: the provider is still
  # stopping it, and nothing more goes into it (upstream #16926).
  defp stopping?(state, %{"status" => status, "id" => id}) when status in @active_statuses,
    do: StreamState.get(state, "turn-item")["turn-item:run:#{id}:signal:interrupt-request"] != nil

  defp stopping?(_state, _run), do: false

  # The active run is being stopped by a Stop that holds the queue (`stop_request/2`):
  # what the agent or the MC queues meanwhile waits in the hold with the rest
  # (upstream #17885), rather than starting as the stopped turn ends. A delegated result
  # waits only for the user's Stop; a stop an earlier MC recorded does not say whose it is.
  defp stop_holding?(state, runs, message) do
    Enum.any?(runs, fn run ->
      run["status"] in @active_statuses and stop_held?(state, run["id"]) and
        not (delegated_result?(message) and
               stop_request_of(state, run["id"])["stopDelegated"] == false)
    end)
  end

  # Run `run_id` was asked to stop by a Stop that holds the queue.
  defp stop_held?(state, run_id),
    do: match?(%{"holdQueue" => true}, stop_request_of(state, run_id))

  defp stop_request_of(state, run_id) do
    StreamState.get(state, "turn-item")["turn-item:run:#{run_id}:signal:interrupt-request"]
  end

  defp delegated_result?(message), do: match?(%{"delegatedCompletion" => %{}}, message)

  @doc """
  Gives up the resume `thread_id` would have at its usage limit's reset, as stopping it
  does; `run_id` names the run the limit ended, nil for whichever is latest. With
  `resume`, only while the sweep's command of that id is still the one that would resume
  it (`LimitRecovery.resume_id/1`): a choice made since stands. A thread that is not on a
  limit is left as it is.
  """
  def give_up_resume(thread_id, run_id \\ nil, resume \\ nil) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      if resume == nil or
           resume ==
             HalC2.Orchestration.LimitRecovery.resume_id(
               HalC2.Projection.Shell.thread_shell(state)
             ) do
        {changes, _limited?} = cancel_scheduled_resume(state, run_id)
        {changes, :ok}
      else
        {[], :ok}
      end
    end)
  end

  # Stopping a thread that sits on a usage limit gives up the resume for its reset for
  # good, scheduled or not yet armed; a snooze it had is kept, and the user can choose to
  # resume again. Returns the changes and whether the thread was limited.
  defp cancel_scheduled_resume(state, named_run) do
    case given_up_recovery(state, named_run) do
      nil ->
        {[], false}

      recovery ->
        [%{"id" => id}] = StreamState.list(state, "thread")

        # A second stop changes nothing, and `upsert/4` returns nil for that.
        {List.wrap(upsert(state, "thread", id, &Map.put(&1, "limitRecovery", recovery))), true}
    end
  end

  # The recovery that leaves the thread's usage-limit stop without a resume, or nil when the
  # thread, or the run named, did not stop on a limit with a known reset.
  defp given_up_recovery(state, named_run) do
    thread = StreamState.list(state, "thread") |> List.first()
    runs = StreamState.list(state, "run")
    run = HalC2.Projection.Shell.latest_run(runs)

    failure =
      run &&
        HalC2.Projection.ThreadError.latest_root_provider_failure(
          run,
          StreamState.list(state, "turn-item")
        )

    if thread && thread["deletedAt"] == nil && run && run["status"] == "failed" &&
         (named_run == nil or named_run == run["id"]) && failure["class"] == "usage_limit" &&
         failure["resetAt"] != nil do
      previous = thread["limitRecovery"]

      same? =
        previous != nil and previous["runId"] == run["id"] and
          previous["resetAt"] == failure["resetAt"]

      if same?,
        do: %{previous | "autoResume" => false},
        else: %{
          "runId" => run["id"],
          "resetAt" => failure["resetAt"],
          "autoResume" => false,
          "snooze" => false
        }
    end
  end

  defp interrupt_request(state, command) do
    run = stop_target(state, command["runId"])
    item_id = run && "turn-item:run:#{run["id"]}:signal:interrupt-request"

    # A run still queued has no turn to stop: a request left on it would read as a
    # stop under way once it starts (`stopping?/2`). The MC cleaning up after itself
    # (`"holdQueue" => false`) asks nothing of a run that has ended.
    stoppable? =
      run != nil and run["status"] != "queued" and
        (command["holdQueue"] != false or run["status"] in @active_statuses)

    requested = stoppable? && StreamState.get(state, "turn-item")[item_id]

    if stoppable? && requested == nil do
      at = Entities.now()

      ids = %{
        thread: run["threadId"],
        run: run["id"],
        root_node: run["rootNodeId"],
        provider_thread: run["providerThreadId"]
      }

      [
        create(
          "turn-item",
          item_id,
          Entities.turn_item(
            ids,
            item_id,
            "run_interrupt_request",
            next_ordinal(state),
            "completed",
            at,
            %{
              "title" => "Interrupt requested",
              "message" => command["reason"] || "Interrupt requested",
              # An agent's stop (`hal_c2_thread_interrupt`, `task_cancel`, a page
              # agent's stop) names itself, so the outcome does not credit the user.
              "stoppedBy" => if(command["requestedBy"] == "agent", do: "agent", else: "user"),
              # Whether the stop holds the queue (`stop_holding?/3`), and whether it is
              # the user's, which gives up delegated results.
              "holdQueue" => command["holdQueue"] != false,
              "stopDelegated" => command["stopDelegated"] == true
            }
            |> then(
              &if(command["forcedAt"], do: Map.put(&1, "forcedAt", command["forcedAt"]), else: &1)
            )
          )
        )
      ]
    else
      # The user's Stop of a run something else already interrupted is still their Stop.
      if requested && command["stopDelegated"] == true && requested["stopDelegated"] != true &&
           run["status"] in @active_statuses,
         do: [
           upsert(state, "turn-item", item_id, fn request ->
             Map.merge(request, %{
               "stopDelegated" => true,
               "holdQueue" => request["holdQueue"] == true or command["holdQueue"] != false
             })
           end)
         ],
         else: []
    end
  end

  defp restart_promoted(thread_id, command) do
    queued_id = command["queuedRunId"]
    target_id = command["targetRunId"]

    with {:ok, result} <-
           queue_change(thread_id, fn state ->
             positions = Enum.reject(first_in_queue(state, queued_id), &is_nil/1)

             # Held or not, the message runs once the turn it stops ends.
             changes =
               case steered_by(state, target_id, queued_id) do
                 nil -> positions
                 steered -> [steered | positions] ++ [unheld(state, positions, queued_id)]
               end

             # One of the goals that wait for a compaction (`goal_stops/4`) may be sent now.
             keep_chain(state, Enum.reject(changes, &is_nil/1), [queued_id])
           end) do
      restart_target(thread_id, target_id)
      {:ok, result}
    end
  end

  # Marks the active run `run_id` as interrupted for the steer that runs as `steer_id`,
  # so a client can tell a reply a steer cut off from one a stop, a crash or a
  # restart of the MC left interrupted.
  defp steered_by(state, nil, steer_id) do
    case Enum.find(StreamState.list(state, "run"), &(&1["status"] in @active_statuses)) do
      nil -> nil
      active -> steered_by(state, active["id"], steer_id)
    end
  end

  defp steered_by(state, run_id, steer_id) do
    upsert(state, "run", run_id, fn
      %{"status" => status} = run when status in @active_statuses ->
        Map.put(run, "steeredByRunId", steer_id)

      _ ->
        nil
    end)
  end

  # Interrupts the promoted message's target, whose end starts the queue's head. A
  # target that has ended is left alone: the turn running now may be the promoted
  # message's own. The interrupt is pinned to the target, so one that ends and lets
  # the message's own turn start after the check is refused by the runtime (#403).
  defp restart_target(thread_id, target_id) do
    run = StreamState.get(HalC2.Streams.state(thread_id), "run")[target_id] || %{}

    if target_id == nil or run["status"] in @active_statuses,
      do: _ = interrupt_any(thread_id, target_id)

    :ok
  end

  # Queue positions with `run_id` first and the other queued runs after it, in order,
  # behind the agent's results at the head of the queue (`ahead_first/3`). A run that is
  # no longer queued keeps its place out of the queue.
  defp first_in_queue(state, run_id) do
    queued = state |> queued_runs() |> Enum.reject(&(&1["id"] == run_id))
    run = StreamState.get(state, "run")[run_id]

    order =
      if run["status"] == "queued", do: ahead_first(state, queued, run), else: queued

    for {%{"id" => id}, position} <- Enum.with_index(order, 1),
        do: upsert(state, "run", id, &Map.put(&1, "queuePosition", position))
  end

  # `queued` with `run` put first, behind only the agent's results that would start
  # before any message of the user's: a restart or a promoted message goes next, and no
  # sooner than a result already due.
  defp ahead_first(state, queued, run) do
    {results, rest} = Enum.split_while(queued, &automatic?(state, &1))
    results ++ [run | rest]
  end

  # `queued` with `run`, which starts a fresh session, put where `ahead_first/3` puts one,
  # but behind the fresh sessions the queue already has, so that they start as sent.
  defp ahead_fresh(state, queued, run) do
    messages = StreamState.get(state, "message")

    {later, sooner} =
      queued
      |> Enum.reverse()
      |> Enum.split_while(&(not sent_fresh?(messages[&1["userMessageId"]] || %{})))

    if sooner == [],
      do: ahead_first(state, queued, run),
      else: Enum.reverse(sooner) ++ [run | Enum.reverse(later)]
  end

  # An edit that names no attachments keeps the message's, which a text too long to send
  # whole is folded beside. The file the message's old text was folded into holds that
  # text, not the edit's, so it is not kept, and goes once the edit lands, unless the
  # edit is of the folded text and still names it among the attachments it keeps
  # (`Attachments.left_behind/4`). Any attachment the edit replaces or removes, and any
  # upload copy or folded file it creates, is returned as a cleanup candidate to remove
  # unless some entity in the thread names it once the edit finishes.
  defp edit_claims(thread_id, state, run_id, command) do
    message_id = StreamState.get(state, "run")[run_id]["userMessageId"]
    message = StreamState.get(state, "message")[message_id] || %{}

    had = message["attachments"] || []

    # An edit that lists its attachments keeps only those, so any attachment it leaves
    # out (folded or regular) goes once the edit lands unless another entity names it.
    kept =
      case command["attachments"] do
        attachments when is_list(attachments) ->
          listed = MapSet.new(attachments, & &1["id"])
          Enum.filter(had, &MapSet.member?(listed, &1["id"]))

        _ ->
          had
      end

    removed = had -- kept
    stale = HalC2.Attachments.left_behind(message["text"], command["text"], had, kept)

    stale_ids = Enum.map(stale, & &1["id"])
    unstale = &Enum.reject(&1, fn a -> a["id"] in stale_ids end)

    case command["attachments"] do
      attachments when is_list(attachments) ->
        uploads = unstale.(attachments)
        command = Map.put(command, "attachments", uploads)

        # The message's own attachments stay as it has them, marks and all
        # (`HalC2.Attachments.claim/3` drops a fold's mark), whatever a client sends back.
        with {:ok, claimed} <- HalC2.Attachments.claim(thread_id, uploads),
             claimed =
               Enum.map(claimed, &(Enum.find(kept, fn a -> a["id"] == &1["id"] end) || &1)),
             {:ok, command} <- claimed(thread_id, command, claimed) do
          folded = command["attachments"] -- claimed

          candidates =
            Enum.uniq_by(copies(uploads, claimed) ++ folded ++ stale ++ removed, & &1["id"])

          {:ok, command, candidates}
        end

      _ ->
        kept = unstale.(had)

        case HalC2.Attachments.fold_long_text(thread_id, command["text"], kept) do
          {:ok, _text, ^kept} when stale == [] ->
            {:ok, command, []}

          {:ok, text, attachments} ->
            candidates = Enum.uniq_by((attachments -- kept) ++ stale, & &1["id"])

            {:ok, command |> Map.put("text", text) |> Map.put("attachments", attachments),
             candidates}

          error ->
            error
        end
    end
  end

  # Removes candidate files once a send or edit is over unless some entity in the thread
  # names them (message attachments or turn-item attachments, including cold rows). Pending
  # uploads are never removed here.
  defp drop_unnamed(_thread_id, []), do: :ok

  # The file comes from `HalC2.Attachments.path/1`: a `safe_id?` id inside the
  # attachments folder.
  # sobelow_skip ["Traversal.FileModule"]
  defp drop_unnamed(thread_id, files) do
    named =
      HalC2.Streams.read(thread_id, fn state ->
        messages =
          for message <- StreamState.all(state, "message"),
              %{"id" => id} <- List.wrap(message["attachments"]),
              is_binary(id),
              do: id

        items =
          for item <- StreamState.all(state, "turn-item"),
              %{"id" => id} <- HalC2.ThreadArchive.item_attachment_refs(item),
              is_binary(id),
              do: id

        MapSet.new(messages ++ items)
      end)

    for %{"id" => id} = file <- files,
        is_binary(id),
        not String.starts_with?(id, "pending-"),
        id not in named,
        path = HalC2.Attachments.path(file) do
      File.rm(path)
      # A document's text, read as it was uploaded, goes with it.
      File.rm(path <> ".txt")
    end

    :ok
  end

  # What a message and its timeline item both carry: its composer context records
  # (`HalC2.ComposerContext`), the scheduled task that sent it, and the thread whose
  # agent sent it (MCP), so a client can name and open that thread.
  defp with_context(entity, source) do
    entity = Map.merge(entity, Map.take(source, ["scheduledTaskId", "senderThreadId"]))

    case source do
      %{"context" => %{} = context} -> Map.put(entity, "context", context)
      _ -> entity
    end
  end

  # The Resume `command` as the message that continues stopped run `run_id`, with `fields`.
  defp resume(command, run_id, fields) do
    command
    |> Map.drop(["context", "manualContinuationOfRunId"])
    |> Map.merge(fields)
    |> Map.put("notification", %{
      "source" => %{"kind" => "system"},
      "outcome" => "updated",
      "summary" => "Resumed thread"
    })
    |> Map.put("resumedRunId", run_id)
    |> Map.put("contextChecked", true)
    |> dispatch()
  end

  # A message's `with_context/2` fields and, for one the MC sends for the agent, what it
  # reports (`notification`, see `message_item/6`) and which delegated task it delivers
  # (`HalC2.Orchestration.Delegation`). One sent as a fresh session (`freshSession`), or a
  # scheduled task's prompt that asks for one, has its run start it when it leaves the queue.
  defp with_message_fields(message, command) do
    message
    |> with_context(command)
    |> Map.merge(
      Map.take(command, [
        "freshSession",
        "idleCompaction",
        "delegatedCompletion",
        "providerWake",
        "notification",
        "resumedRunId",
        "usageLimitContinuationOfRunId",
        "originRunId",
        "originRunIds",
        "flowId",
        "flowIds",
        "fromFlow"
      ])
    )
  end

  # The request of stopped run `run_id` its provider never accepted, following the runs
  # that resumed it back to the first (`resumedRunId` on their messages): `:accepted`
  # once a provider turn began for one, `:unknown` for no such run.
  defp unsent_request(state, run_id, seen) do
    run = StreamState.get(state, "run")[run_id]

    message =
      run && run["userMessageId"] && StreamState.fetch(state, "message", run["userMessageId"])

    cond do
      message == nil ->
        :unknown

      run["status"] in ["queued" | @active_statuses] ->
        :active

      MapSet.member?(seen, run_id) or accepted?(state, run_id) ->
        :accepted

      is_binary(message["resumedRunId"]) ->
        unsent_request(state, message["resumedRunId"], MapSet.put(seen, run_id))

      true ->
        message
    end
  end

  defp accepted?(state, run_id) do
    attempts =
      for %{"runId" => ^run_id, "id" => id} <- StreamState.list(state, "run-attempt"),
          into: MapSet.new(),
          do: id

    Enum.any?(
      StreamState.list(state, "provider-turn"),
      &MapSet.member?(attempts, &1["runAttemptId"])
    )
  end

  # A resumed message carries what is stored, which is not checked again, and a launch's
  # and an answer's are checked before anything of them is kept. Only the MC says so
  # (`@internal_command_fields`).
  defp new_context(%{"contextChecked" => true}), do: :ok
  defp new_context(nil), do: :ok
  defp new_context(command), do: HalC2.ComposerContext.check(command["context"])

  # Uploads claimed into the thread, with the context records that name them, and a
  # text too long to send whole folded into a file (`HalC2.Attachments.fold_long_text/3`).
  # A text that cannot be folded gives the copies back.
  defp claimed(thread_id, command, attachments) do
    uploads = command["attachments"] || []
    context = HalC2.ComposerContext.remap_attachments(command["context"], uploads, attachments)

    case HalC2.Attachments.fold_long_text(thread_id, command["text"], attachments) do
      {:ok, text, attachments} ->
        command = Map.merge(command, %{"attachments" => attachments, "context" => context})
        {:ok, if(is_binary(text), do: Map.put(command, "text", text), else: command)}

      {:error, _} = refused ->
        drop_unnamed(thread_id, copies(uploads, attachments))
        refused
    end
  end

  # A message for another provider cannot join the old provider's turn: it waits for
  # that turn, or interrupts it, and the provider it names takes the thread over.
  defp steerable?(run, instance),
    do: (run["providerInstanceId"] || "codex") == (instance || "codex") and steerable?(run)

  defp message_instance(thread, command) do
    (command["modelSelection"] || thread["modelSelection"] || %{})["instanceId"] ||
      thread["providerInstanceId"] || "codex"
  end

  defp steerable?(run) do
    driver = driver_for(run["providerInstanceId"] || "codex")

    case HalC2.Plugins.declared(driver) do
      nil -> Entities.steers?(driver)
      provider -> :active_steering in (provider[:capabilities] || [])
    end
  end

  # A steer is recorded in the running turn before the provider is asked to take it
  # (`steer/4`), in the transaction that decided it, marked pending until the provider
  # answers. A repeat of its message id then finds it, so the provider is asked once,
  # and the message sits in the transcript ahead of whatever the provider answers it
  # with. The repeat cannot say it was sent yet: the provider may still refuse it, and
  # a refusal can drop the message even after its turn ended (`unsteer/4`). An MC that
  # stops between the two leaves the message in the turn
  # `HalC2.Orchestration.Recovery` ends as interrupted, clearing the mark, though the
  # provider never read it. Its session ended with the MC, and that loss is accepted.
  # A send that dies while the MC stays up leaves the mark: its repeats keep hearing
  # "try again" for a message that stays in the turn. A restart clears it only while
  # the run is still active; once the run has ended, recovery skips the thread and the
  # mark stays (#704).
  defp reserve_steer(state, run, command) do
    at = Entities.now()
    message_id = command["messageId"] || Entities.new_id("message")
    ids = %{thread: run["threadId"], run: run["id"], root_node: run["rootNodeId"]}

    message =
      Entities.message(ids, message_id, "user", command["text"] || "", false, at)
      |> Map.merge(%{
        "attachments" => command["attachments"] || [],
        "createdBy" => command["createdBy"] || "user",
        "creationSource" => command["creationSource"] || "web",
        "steer" => "pending"
      })
      |> with_message_fields(command)

    {[create("message", message_id, message)] ++
       steer_changes(state, run, message_id, message, "steer", at),
     {:ok, {:steer, run, message_id}}}
  end

  # What a runtime's `:ok` means: the provider answers the message.
  # - Codex and Muse refuse a `turn/steer` whose turn is no longer the one running
  #   (`expectedTurnId`), and answer an accepted one in that turn.
  # - Claude takes a steer only while the run's turn is its current one. A turn it was
  #   already ending answers it in a turn of its own, which the MC records as a wake.
  # - OpenCode (ACP) and Pi take a steer as their loop ends and answer it in a new
  #   loop, which their runtimes do not record yet (#313).
  # - Other ACP agents (Cursor, Grok, Antigravity) cannot be steered: they refuse.
  # - Plugin providers answer for their own `steer/3`.
  #
  # A runtime that did not answer in time but still holds the message answers
  # `:held` (`HalC2.RuntimeSteer`): the message stays in the turn, and the receipt's
  # `"confirmed"` says nobody heard the provider take it.
  #
  # One whose provider took it into a queue the turn has yet to read (Pi) marks the message
  # `steerWaiting` itself, until the provider reads it or the turn ends.
  #
  # A refusal takes the reserved message back out of the run. While the turn still
  # runs that is an error for the sender: the message was not delivered, so it is
  # neither shown in the turn nor queued. One sent to be delivered automatically waits in
  # the queue instead: between a run's provider turns nothing can take it (upstream
  # #15691). A turn that ended meanwhile is why it was refused, so the message is sent
  # like any other (started, or queued behind a newer run).
  defp steer(thread_id, run, message_id, command) do
    instance = run["providerInstanceId"] || "codex"

    input = steer_input(Map.put(command, "id", message_id))

    case ask_steer(instance, thread_id, run["id"], input) do
      answer when answer in [:ok, :held] ->
        :ok = HalC2.Streams.transact(thread_id, :thread, &steer_taken(&1, message_id))
        {:ok, %{"sequence" => sequence(thread_id), "confirmed" => answer == :ok}}

      {:error, reason} ->
        resend = command |> Map.put("messageId", message_id) |> sent_as_queued()
        unsteer = &unsteer(&1, thread_id, run, resend, automatic?(command))

        case HalC2.Streams.transact(thread_id, :thread, unsteer) do
          {:resent, resend, decided} ->
            dispatched(thread_id, resend, decided)

          :refused ->
            {:error,
             "#{HalC2.ThreadMove.provider_name(instance)} did not take the message into its running turn (#{reason}). Send it again, or stop the turn first."}

          {:error, _} = refused ->
            refused
        end
    end
  end

  # The steer the provider took answers the questions asked in the background, as any
  # message the user writes does as its run starts (`new_run/5`).
  defp steer_taken(state, message_id) do
    message = StreamState.fetch(state, "message", message_id)

    taken =
      upsert(state, "message", message_id, fn
        nil -> nil
        message -> Map.delete(message, "steer")
      end)

    {List.wrap(taken) ++ written_over(state, message), :ok}
  end

  @doc """
  What the provider taking run `run_id` means for its message, for the transaction that
  marks the run running: the agent gets a message then, not while it waits in the queue,
  where the user can still take it back, nor when the run is refused before the provider
  has it.

  It closes the questions asked in the background that the message answers, when the user
  wrote it (a steer closes them once its provider takes it, `steer_taken/2`), and the
  message is marked with the model or effort that took effect with it
  (`HalC2.Orchestration.SelectionChange`).
  """
  @spec run_taken(StreamState.t(), String.t()) :: [tuple]
  def run_taken(state, run_id) do
    case StreamState.fetch(state, "run", run_id) do
      %{"userMessageId" => id} = run when is_binary(id) ->
        # The run is no change from itself: a later turn of it marks what its first did.
        # Nor is a side chat's first from its parent's, whose runs it was made with.
        [thread | _] = StreamState.list(state, "thread")

        others =
          if(SideChat.side_chat?(thread),
            do: SideChat.own_runs(state),
            else: StreamState.list(state, "run")
          )
          |> Enum.reject(&(&1["id"] == run_id))

        # A run marked as handed the thread's history names its models there.
        change =
          unless Handoff.marked?(state, run_id),
            do: SelectionChange.since(others, run["modelSelection"])

        written_over(state, StreamState.fetch(state, "message", id)) ++
          mark_change(state, id, change)

      _ ->
        []
    end
  end

  @doc """
  The changes for running run `run_id` going on with the `selection` of steer `message_id`,
  which its runtime took: the steer is marked with what changed, and the run says what it
  runs on now, which the next message is compared with.
  """
  @spec selection_steered(StreamState.t(), String.t(), String.t() | nil, map) :: [tuple]
  def selection_steered(state, run_id, message_id, selection) do
    run = StreamState.fetch(state, "run", run_id) || %{}
    selection = Map.put_new(selection, "instanceId", run["modelSelection"]["instanceId"])
    change = SelectionChange.since(StreamState.list(state, "run"), selection)

    steered =
      upsert(state, "run", run_id, fn run ->
        if run && not Selection.same_selection?(selection, SelectionChange.ran_on(run)),
          do: Map.put(run, "steeredSelection", selection)
      end)

    List.wrap(steered) ++ mark_change(state, message_id, change)
  end

  defp mark_change(_state, _message_id, nil), do: []

  defp mark_change(state, message_id, change) do
    state
    |> upsert(
      "turn-item",
      "turn-item:user:#{message_id}",
      &(&1 && Map.put(&1, "selectionChange", change))
    )
    |> List.wrap()
  end

  # The changes that close the questions `message`, which the provider took (a run it
  # started, a steer or promoted queued message in its running turn), answers, when the
  # user wrote it.
  # Those asked after it was written stay open: the provider call runs outside the
  # transaction that wrote it.
  defp written_over(state, message) do
    if message && user_wrote?(message, %{}),
      do: close_written_over(state, written(state, message)),
      else: []
  end

  # The runtime's `steer/3`. The message is already in the turn (`reserve_steer/3`,
  # `promote/5`), and only a refusal takes it back out: a runtime that stops, raises,
  # throws, or answers something else counts as one. A runtime that does not answer
  # in time but still holds the request and hands it to the provider when it gets to
  # it answers `:held` itself, where that is known (the bundled runtimes' `steer/3`
  # do), and the message stays, unconfirmed: taking the message back out then would show the answer without it, and a
  # promoted message would also run again as its own turn. If that late ask is
  # refused after all, the turn shows a message the provider never read. A timeout
  # that reaches here instead came from a call nested inside a runtime this cannot
  # see into, where it need not mean the request reached the provider at all, so it
  # counts as a refusal like any other exit.
  defp ask_steer(instance, thread_id, run_id, input) do
    case HalC2.Orchestration.Effects.run_now(
           thread_id,
           "provider-turn.steer",
           %{"runId" => run_id},
           {instance, thread_id, run_id, input}
         ) do
      {:ok, :ok} -> :ok
      {:ok, :held} -> :held
      other -> other
    end
  end

  defp ask_steer_now(instance, thread_id, run_id, input) do
    case runtime(instance).steer(thread_id, run_id, input) do
      :ok -> :ok
      :held -> {:ok, :held}
      {:error, reason} when is_binary(reason) -> {:error, String.slice(reason, 0, 200)}
      other -> {:error, "its runtime answered #{inspect(other, limit: 3, printable_limit: 80)}"}
    end
  catch
    :exit, {:timeout, _} ->
      {:error, "its runtime did not answer in time"}

    :exit, _ ->
      {:error, "its session stopped"}

    kind, reason ->
      require Logger
      Logger.error(Exception.format(kind, reason, __STACKTRACE__))
      {:error, "its runtime failed"}
  end

  defp unsteer(state, thread_id, run, resend, automatic) do
    message_id = resend["messageId"]
    message = StreamState.get(state, "message")[message_id]
    status = (StreamState.get(state, "run")[run["id"]] || %{})["status"]

    # The user's own message goes on as theirs, which resumes a queue held before it. A
    # Stop pressed since it was sent is the later word: the queue that held stays held.
    resend =
      if automatic and not stop_held?(state, run["id"]),
        do: Map.delete(resend, "fromSteer"),
        else: resend

    released = [
      {"message", message_id, Patch.delete()},
      {"turn-item", "turn-item:user:#{message_id}", Patch.delete()}
    ]

    cond do
      message == nil or message["runId"] != run["id"] ->
        {[], :refused}

      # The send woke the thread (`woken/2`) and it stays awake: its turn still runs.
      # A steer meant only for its run (`steerOnly`) goes nowhere else either.
      resend["steerOnly"] == true or
          (status in @active_statuses and not automatic) ->
        {released, :refused}

      true ->
        case decide_dispatch(with_changes(state, released), thread_id, resend) do
          {changes, {:ok, _} = decided} -> {released ++ changes, {:resent, resend, decided}}
          {_, refused} -> {released, refused}
        end
    end
  end

  # `state` as it is once `changes` are committed, for deciding more in the same
  # transaction.
  defp with_changes(state, changes), do: StreamState.with_changes(state, changes)

  # What a runtime's `steer/3` is handed: the text the provider reads (with its composer
  # context) and the message's files, as a turn carries them. What another agent or the
  # MC steers in waits for the turn's next safe point (`priority: :next`: Claude folds
  # it in at its next tool boundary instead of cancelling the tools it has pending,
  # Upstream #15892). The user's own steer goes in at once, and so does a plugin's
  # (`Plugins.Host.steer/4`): its steer is a redirect meant to cut the turn short.
  defp steer_input(message) do
    %{
      id: message["id"],
      text:
        HalC2.ComposerContext.for_provider(
          message["text"] || "",
          message["context"],
          message["attachments"] || []
        ),
      attachments: provider_attachments(message["attachments"]),
      priority: if(deferred_steer?(message), do: :next, else: :now),
      # The model the user steers on, which a runtime that can switch the running turn
      # takes for it; an agent's or the MC's steer picks none.
      selection: if(message["createdBy"] in [nil, "user"], do: message["modelSelection"])
    }
  end

  defp deferred_steer?(%{"commandId" => "plugin:" <> _}), do: false
  defp deferred_steer?(message), do: message["createdBy"] in ["agent", "system"]

  # The files providers read, from this MC's attachment store. One whose
  # upload is gone keeps its id and no path, so a provider that checks its
  # attachments itself (Antigravity) can say what is wrong with it.
  defp provider_attachments(attachments) do
    for attachment <- attachments || [] do
      %{
        type: attachment["type"],
        id: attachment["id"],
        name: attachment["name"],
        mime_type: attachment["mimeType"],
        size_bytes: attachment["sizeBytes"],
        source: attachment["source"],
        path: HalC2.Attachments.path(attachment)
      }
    end
  end

  # The steered message's place in the transcript, inside the run it joined.
  defp steer_changes(state, run, message_id, message, intent, at) do
    ids = %{
      thread: run["threadId"],
      run: run["id"],
      root_node: run["rootNodeId"],
      provider_thread: run["providerThreadId"]
    }

    item = message_item(ids, message_id, next_ordinal(state), at, message, intent)
    [create("turn-item", item["id"], item)]
  end

  # A message's place in the transcript. One the MC sends for the agent (a delegated
  # task's result, a provider's wake) carries a `notification` and is shown as that:
  # what happened, not something the user said. The message keeps its text for the
  # provider.
  defp message_item(ids, message_id, ordinal, at, %{"notification" => %{} = notification}, _) do
    Entities.turn_item(
      ids,
      "turn-item:user:#{message_id}",
      "notification",
      ordinal,
      "completed",
      at,
      Map.take(notification, ~w(source outcome summary detail workerThreadId workerTitle))
    )
  end

  defp message_item(ids, message_id, ordinal, at, message, intent) do
    Entities.turn_item(
      ids,
      "turn-item:user:#{message_id}",
      "user_message",
      ordinal,
      "completed",
      at,
      %{
        "createdBy" => message["createdBy"] || "user",
        "creationSource" => message["creationSource"] || "web",
        "messageId" => message_id,
        "inputIntent" => intent,
        "text" => message["text"] || "",
        "attachments" => message["attachments"] || []
      }
    )
    |> with_context(message)
    |> Map.merge(Map.take(message, ["idleCompaction"]))
  end

  # An unarchive commits holding the thread's archive lease, so it waits for an
  # archive's terminal cleanup under way to finish its check and removal together.
  defp archive_lease("thread.unarchive", thread_id, fun),
    do: HalC2.WorkspaceLease.with_lease({:archive, thread_id}, fun)

  defp archive_lease(_type, _thread_id, fun), do: fun.()

  @doc """
  What follows a thread being settled, whichever way it was: its agent's session stops,
  then its idle terminals close (`HalC2.Terminal.close_idle/2`), and its project's actions
  for it stop and run (`HalC2.Orchestration.SettleAction`), which find no agent at work.
  Does nothing for one that is not settled, and all of it is for this settlement: once the
  thread is unsettled, settled again since or not, what has not closed or run yet stays as
  it is. With `at`, only if it was settled then: a turn that ends in a thread settled
  before is no reason to close what the user opened in it since.
  """
  @spec thread_settled(String.t(), String.t() | nil) :: :ok
  def thread_settled(thread_id, at \\ nil) do
    settled = settled_at(thread_id)

    if settled != nil and at in [nil, settled] do
      release_settled(thread_id, settled)
      settled? = fn -> settled_at(thread_id) == settled end
      HalC2.Terminal.close_idle(thread_id, settled?)
      HalC2.Orchestration.SettleAction.run(thread_id, settled, settled?)
    end

    :ok
  end

  # When the thread settled, nil unless it is. One that can't be read is not known to be.
  defp settled_at(thread_id) do
    settled_at(HalC2.Streams.state(thread_id), thread_id)
  catch
    :exit, _ -> nil
  end

  defp settled_at(state, thread_id) do
    case StreamState.get(state, "thread")[thread_id] do
      %{"settledOverride" => "settled", "settledAt" => at} -> at
      _ -> nil
    end
  end

  defp archived_at(thread_id) do
    thread = StreamState.get(HalC2.Streams.state(thread_id), "thread")[thread_id]
    thread && thread["archivedAt"]
  end

  # The thread fields a command sets.
  defp thread_fields("thread.archive", _, _, at), do: %{"archivedAt" => at}
  defp thread_fields("thread.unarchive", _, _, _), do: %{"archivedAt" => nil}
  defp thread_fields("thread.delete", _, _, at), do: %{"deletedAt" => at}

  # Settling is "I'm done with this": it parks the thread, clears its pinned and active
  # places, ends its snooze (thread.unsnoozed) and gives up a limit stop's armed resume.
  # Settling a settled thread again keeps the time it was settled.
  defp thread_fields("thread.settle", command, thread, at) do
    kept =
      thread["settledOverride"] == "settled" and thread["pinnedAt"] == nil and
        thread["settledAt"]

    %{
      "settledOverride" => "settled",
      "settledAt" => kept || command["settledAt"] || at,
      "unsettledAt" => nil,
      "pinnedAt" => nil,
      "pinOrderKey" => nil,
      "activeOrderKey" => nil,
      "settleRequest" => nil
    }
    |> Map.merge(snooze_fields(thread, nil, nil))
  end

  # Turning auto-settle off keeps the thread out of automatic settlement until the user
  # turns it back on; settling and un-settling by hand leave it as it is. Turning it off
  # again keeps when it was first turned off.
  defp thread_fields("thread.auto-settle.set", %{"enabled" => enabled}, thread, at)
       when is_boolean(enabled),
       do: %{
         "autoSettleDisabledAt" =>
           if(enabled, do: nil, else: thread["autoSettleDisabledAt"] || at)
       }

  defp thread_fields("thread.auto-settle.set", _, _, _),
    do: {:error, "thread.auto-settle.set needs enabled, true or false."}

  # An archived thread takes a tag too: the archive hides tagged threads as the lists do.
  defp thread_fields("thread.tag.set", command, thread, _),
    do: HalC2.Orchestration.Tags.set(thread, command)

  defp thread_fields("thread.unsettle", _, thread, at) do
    unsettled_at = if thread["settledOverride"] == "active", do: thread["unsettledAt"], else: at

    %{
      "settledOverride" => "active",
      "settledAt" => nil,
      "unsettledAt" => unsettled_at,
      "settleRequest" => nil
    }
  end

  # Every snooze is stamped afresh, even to the wake time the thread already has; a
  # retried one is answered from its receipt (`dispatch_once/1`).
  defp thread_fields("thread.snooze", command, thread, at),
    do: snooze_fields(thread, command["snoozedUntil"], at)

  defp thread_fields("thread.unsnooze", _, thread, _), do: snooze_fields(thread, nil, nil)

  # Pinning is a promotion: a settled thread is active again, as returned now (where an
  # unpin leaves it, upstream #29602), and a snooze is spent. A re-pin keeps its place, so
  # a raced duplicate cannot move a thread the user placed.
  defp thread_fields("thread.pin", command, thread, at) do
    unsettled =
      if thread["settledOverride"] == "settled",
        do: %{"settledOverride" => "active", "settledAt" => nil, "unsettledAt" => at},
        else: %{}

    placed =
      if thread["pinnedAt"] == nil and Map.has_key?(command, "orderKey"),
        do: %{"pinOrderKey" => command["orderKey"]},
        else: %{}

    %{"pinnedAt" => thread["pinnedAt"] || at}
    |> Map.merge(snooze_fields(thread, nil, nil))
    |> Map.merge(unsettled)
    |> Map.merge(placed)
  end

  defp thread_fields("thread.unpin", _, _, _), do: %{"pinnedAt" => nil, "pinOrderKey" => nil}

  defp thread_fields("thread.pin.reorder", command, _, _),
    do: %{"pinOrderKey" => command["orderKey"]}

  defp thread_fields("thread.active.reorder", command, _, _),
    do: %{"activeOrderKey" => command["orderKey"]}

  # Visits only move forward, so a late or replayed visit changes nothing.
  defp thread_fields("thread.visit", command, thread, _) do
    visited = command["visitedAt"]

    if is_binary(thread["lastVisitedAt"]) and thread["lastVisitedAt"] >= visited,
      do: %{},
      else: %{"lastVisitedAt" => visited}
  end

  defp thread_fields("thread.mark-unread", _, _, _), do: %{}

  defp thread_fields("thread.runtime-mode.set", command, _, at),
    do: %{"runtimeMode" => command["runtimeMode"], "updatedAt" => at}

  defp thread_fields("thread.interaction-mode.set", command, _, at),
    do: %{"interactionMode" => command["interactionMode"], "updatedAt" => at}

  # A thread's pull requests are keyed by host, repository and number. Linking again
  # changes nothing, except that a user or agent brings back a stack layer they unlinked;
  # a link the MC made on its own (`"automatic"`, `HalC2.PullRequests.Opened`, a finished
  # task's child handing its links to its caller) never does. One brought back is a new
  # link: what the last one showed is gone, and it is read afresh. A link handed over
  # arrives with what its last owner heard and read of it. A layer of a stack
  # (`"layerOf"`, the link whose read listed it) is linked only while that link is there.
  # A first manual link keeps the branch's pull request beside it. A command with
  # `notify` (`subscribe_pull_request`) subscribes the new link in the same write.
  defp thread_fields("thread.pull-request.link", command, thread, at) do
    links = PullRequests.of(thread)
    key = PullRequests.key(command)
    existing = Enum.find(links, &(PullRequests.key(&1) == key))
    source = command["source"]

    kept? =
      existing != nil and
        (existing["source"] != "stack-dismissed" or source in ["stack", "stack-dismissed"] or
           command["automatic"] == true)

    if kept? or not layer_linked?(command["layerOf"], links) do
      %{}
    else
      link =
        PullRequests.normalize(command)
        |> new_link(command["url"], source, at)
        |> Map.merge(
          if(command["automatic"] == true,
            do: Map.take(command, ~w(heard snapshot stack notify notifyPassing pushedAt)),
            else: %{}
          )
        )

      link =
        case Map.has_key?(command, "notify") and
               HalC2.PullRequests.Wakes.notify(command["notify"]) do
          {:ok, nil} -> Map.delete(link, "notify")
          {:ok, notify} -> Map.put(link, "notify", notify)
          _ -> link
        end

      branch = JS.json(JS.get(thread, "branchPullRequest"))
      branch_key = PullRequests.legacy_link(branch)

      kept_branch =
        if source == "manual" and command["automatic"] != true and branch_key != nil and
             PullRequests.visible(links) == [] and
             PullRequests.key(branch_key) != key and
             not Enum.any?(links, &(PullRequests.key(&1) == PullRequests.key(branch_key))),
           do: [new_link(branch_key, branch["url"], "manual", at)],
           else: []

      pull_requests =
        kept_branch ++ Enum.reject(links, &(PullRequests.key(&1) == key)) ++ [link]

      thread
      |> pull_request_fields(pull_requests)
      |> Map.put("updatedAt", at)
      |> Map.merge(
        if(command["automatic"] != true and source != "stack",
          do: watch_started(thread, link),
          else: %{}
        )
      )
    end
  end

  # A layer of a native stack, a pull request the thread created, or one it hands
  # over (`"tombstone"`), stays as a tombstone, so the sync or discovery
  # (`HalC2.PullRequests.Opened`) does not link it again. It forgets what the thread heard of it and
  # what it subscribed to, so a link back starts from a new baseline with every kind of news.
  # `"tombstone" => false` drops the link without leaving a tombstone (rolling back a
  # speculative handover link on the caller), and `"expectedLinkedAt"` guards that rollback
  # against clobbering a link written since.
  defp thread_fields("thread.pull-request.unlink", command, thread, at) do
    links = PullRequests.of(thread)
    key = PullRequests.normalize(command)
    existing = Enum.find(links, &(PullRequests.normalize(&1) == key))
    expected = command["expectedLinkedAt"]

    tombstone? =
      existing != nil and command["tombstone"] != false and
        (command["tombstone"] == true or existing["source"] in ["stack", "created"] or
           existing["stack"] != nil or
           Enum.any?(links, fn link ->
             Map.delete(PullRequests.normalize(link), "number") == Map.delete(key, "number") and
               Enum.any?((link["stack"] || %{})["layers"] || [], &(&1["number"] == key["number"]))
           end))

    cond do
      existing == nil or existing["source"] == "stack-dismissed" or
          (expected != nil and existing["linkedAt"] != expected) ->
        %{}

      tombstone? ->
        links
        |> Enum.map(fn link ->
          if link == existing,
            do:
              link
              |> Map.put("source", "stack-dismissed")
              |> Map.drop(~w(heard notify notifyPassing pushedAt)),
            else: link
        end)
        |> then(&Map.put(pull_request_fields(thread, &1), "updatedAt", at))

      true ->
        links
        |> List.delete(existing)
        |> then(&Map.put(pull_request_fields(thread, &1), "updatedAt", at))
    end
  end

  # Several links in one write, each as `thread.pull-request.link` makes an agent's.
  defp thread_fields("thread.pull-requests.link", %{"links" => links}, thread, at) do
    each_link(links, "thread.pull-request.link", %{"source" => "agent"}, thread, at)
  end

  # Every shown link last read in one of `states`, each as `thread.pull-request.unlink`
  # drops it.
  defp thread_fields("thread.pull-requests.unlink", command, thread, at) do
    command
    |> links_in_states(thread)
    |> each_link("thread.pull-request.unlink", %{}, thread, at)
  end

  # A legacy client's single link replaces the previous one among the thread's links.
  defp thread_fields(
         "thread.metadata.update",
         %{"linkedPullRequest" => linked} = command,
         thread,
         at
       ) do
    with %{} = fields <-
           thread_fields(
             "thread.metadata.update",
             Map.delete(command, "linkedPullRequest"),
             thread,
             at
           ),
         do: Map.merge(fields, replace_linked(thread, linked, at))
  end

  # The next run starts the new provider's thread with the conversation handed over.
  defp thread_fields("provider.switch", command, thread, at),
    do: thread_fields("thread.model-selection.set", command, thread, at)

  defp thread_fields("thread.model-selection.set", %{"modelSelection" => selection}, _, at),
    do: %{
      "modelSelection" => selection,
      "providerInstanceId" => selection["instanceId"],
      "updatedAt" => at
    }

  defp thread_fields("thread.metadata.update", command, thread, at) do
    cond do
      Map.has_key?(command, "expectedWorktreePath") and
          command["expectedWorktreePath"] != thread["worktreePath"] ->
        {:error, "the thread's worktree changed"}

      true ->
        command
        |> Map.take(~w(title branch worktreePath linkedPullRequest))
        |> Map.put("updatedAt", at)
        |> Map.merge(title_regeneration(command, at))
    end
  end

  # A regeneration finished elsewhere lands its title only while its request is still
  # the thread's in-flight one; a stale completion changes nothing.
  defp thread_fields("thread.title.regeneration.complete", command, thread, at) do
    if is_map(thread["titleRegeneration"]) and
         thread["titleRegeneration"]["requestId"] == command["requestId"],
       do:
         command
         |> Map.take(~w(title))
         |> Map.merge(%{"titleRegeneration" => nil, "updatedAt" => at})
         |> Map.merge(
           if(command["failed"] == true,
             do: %{"titleFailed" => Map.take(command, ["requestId"])},
             else: %{}
           )
         ),
       else: %{}
  end

  # What `type` changes in `thread` for each of `links` in turn.
  defp each_link(links, type, extra, thread, at) do
    Enum.reduce(links, %{}, fn link, fields ->
      Map.merge(
        fields,
        thread_fields(type, Map.merge(link, extra), Map.merge(thread, fields), at)
      )
    end)
  end

  # The links a `thread.pull-requests.unlink` names. One never read has no state.
  defp links_in_states(%{"states" => states}, thread) do
    for link <- PullRequests.visible(PullRequests.of(thread)),
        (link["snapshot"] || %{})["state"] in states,
        do: link
  end

  # A pull request the user or the agent starts watching (a link or a subscription that
  # wakes the thread on some news) drops a settle the agent asked for earlier in its
  # turn (upstream #34884): settling at the turn's end would stop the watch just
  # started. Asking to settle again after it settles the thread as before. A link the
  # MC makes on its own (a stack's layer, a handover, a pull request found opened)
  # starts no watch of anyone's choosing and leaves the request be.
  defp watch_started(thread, link) do
    if thread["settleRequest"] != nil and HalC2.PullRequests.Wakes.subscribed(link) != [],
      do: %{"settleRequest" => nil},
      else: %{}
  end

  # The fields that wake `thread`: a snoozed one woke now, or at the wake time it had
  # already reached, which is when its quiet spell starts again
  # (`HalC2.Orchestration.Settlement`).
  defp woke(thread) do
    awake = %{"snoozedUntil" => nil, "snoozedAt" => nil}

    case JS.epoch_ms(thread["snoozedUntil"]) do
      nil ->
        awake

      until ->
        Map.put(awake, "lastSnoozeWakeAt", JS.iso(min(until, System.os_time(:millisecond))))
    end
  end

  # The fields of `thread` snoozed until `until`, or awake for nil, by anything but its
  # limit recovery. Either way the recovery's own snooze is over: left on, a later update
  # of the recovery that does not name it would snooze the thread until the reset again.
  defp snooze_fields(thread, until, at) do
    fields = if until, do: %{"snoozedUntil" => until, "snoozedAt" => at}, else: woke(thread)

    case thread["limitRecovery"] do
      %{} = recovery -> Map.put(fields, "limitRecovery", Map.put(recovery, "snooze", false))
      _ -> fields
    end
  end

  # Choices about resuming a thread stopped on a usage limit (`HalC2.Orchestration.LimitRecovery`)
  # apply to the latest failed run and its reset only; snoozing to the reset sets the
  # thread's wake time, and turning it off, or leaving out one made for another agent,
  # clears a wake time it set. The settings (`armedBySettings`) yield to the user: they
  # change nothing about a stop that has a choice, and arm one whose snooze is still
  # running without snoozing it. The messages the stop held in the queue wait behind it
  # and do not stand in the way; one queued since (it would start on its own) does.
  defp limit_recovery(
         state,
         %{"type" => "thread.metadata.update", "limitRecovery" => update} = command,
         thread,
         at
       ) do
    previous = thread["limitRecovery"]
    now = JS.epoch_ms(at)
    by_settings? = command["armedBySettings"] == true
    until = JS.epoch_ms(thread["snoozedUntil"])

    # The thread's snooze is the one its recovery set, not one of the user's own.
    own_snooze? =
      previous["snooze"] == true and until != nil and until == JS.epoch_ms(previous["resetAt"])

    same_stop? =
      previous != nil and update != nil and previous["runId"] == update["runId"] and
        previous["resetAt"] == update["resetAt"]

    with :ok <- valid_limit_recovery(state, update, thread, now),
         false <- by_settings? and same_stop? do
      update =
        if by_settings? and until != nil and until > now and not own_snooze?,
          do: Map.put(update, "snooze", false),
          else: update

      keep? =
        same_stop? and
          not HalC2.Orchestration.LimitRecovery.switched_agent?(previous, thread)

      recovery =
        update &&
          Map.merge(update, %{
            "autoResume" => choice(update, previous, keep?, "autoResume"),
            "snooze" => choice(update, previous, keep?, "snooze"),
            "requestId" => command["commandId"],
            # The agent the choice was made for; switching agents ends it.
            "instanceId" => get_in(thread, ["modelSelection", "instanceId"])
          })

      cond do
        recovery && recovery["snooze"] == true && JS.epoch_ms(recovery["resetAt"]) > now ->
          %{"snoozedUntil" => recovery["resetAt"], "snoozedAt" => at}

        own_snooze? ->
          woke(thread)

        true ->
          %{}
      end
      |> Map.put("limitRecovery", recovery)
    else
      true -> %{}
      {:error, _} = error -> error
    end
  end

  defp limit_recovery(state, %{"type" => "thread.settle"}, thread, _at),
    do: settled_recovery(state, thread)

  defp limit_recovery(_state, _command, _thread, _at), do: %{}

  # Settling gives up the resume as a stop does, armed yet or not, so the thread starts no
  # run once it is unsettled (upstream #28360).
  defp settled_recovery(state, thread) do
    case given_up_recovery(state, nil) || thread["limitRecovery"] do
      nil ->
        %{}

      recovery ->
        %{"limitRecovery" => Map.merge(recovery, %{"autoResume" => false, "snooze" => false})}
    end
  end

  # A choice the update leaves out keeps the one made for the same run, reset and agent.
  defp choice(update, previous, keep?, key) do
    case update[key] do
      nil -> keep? and previous[key] == true
      value -> value
    end
  end

  defp valid_limit_recovery(_state, nil, _thread, _now), do: :ok

  defp valid_limit_recovery(state, update, thread, now) do
    runs = StreamState.list(state, "run")
    run = HalC2.Projection.Shell.latest_run(runs)

    failure =
      HalC2.Projection.ThreadError.latest_root_provider_failure(
        run,
        StreamState.list(state, "turn-item")
      )

    reset = JS.epoch_ms(update["resetAt"])

    cond do
      thread["settledOverride"] == "settled" ->
        {:error, "A settled thread cannot configure recovery. Unsettle it first."}

      update["snooze"] == true and reset != nil and reset <= now ->
        {:error, "The reset time has passed. Retry the thread manually."}

      reset == nil or thread["archivedAt"] != nil or
        run == nil or run["id"] != update["runId"] or failure["class"] != "usage_limit" or
        failure["resetAt"] != update["resetAt"] or
        reset <= JS.epoch_ms(run["completedAt"] || run["requestedAt"]) or
        Enum.any?(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending")) or
          Enum.any?(runs, &(&1["status"] == "queued" and &1["queueHeld"] != true)) ->
        {:error, "The provider limit changed before recovery could be configured."}

      true ->
        :ok
    end
  end

  defp titled(%{"title" => title}, _command) when is_binary(title) and title != "", do: title
  defp titled(_thread, command), do: "Thread #{command["threadId"]}"

  # Commands the thread's state refuses; nil to go ahead.
  # These two reach the user as they are, so they name the thread by its title.
  defp refusal("thread.archive", command, %{"archivedAt" => archived} = thread, _state)
       when archived != nil,
       do: {:error, "#{titled(thread, command)} is already archived."}

  # An archived thread keeps nothing running, and stopping a turn is the user's call:
  # the client hides the action while the agent works, and the engine refuses it too,
  # saying what is in the way, as settling does. A run still preparing its workspace is
  # not the agent's yet: the archive cancels it with its preparation (Upstream #20073).
  # One its provider finished that has not settled is over, and the archive completes
  # it (`archived_queue/3`). A task the thread delegated that is still working would
  # find its caller archived and its result dropped (`Delegation.plan_wake/5`), so the
  # thread waits for it (Upstream #26078).
  defp refusal("thread.archive", command, thread, state) do
    cond do
      blocking_request?(state) ->
        {:error,
         "#{titled(thread, command)} is waiting on an approval or question. " <>
           "Answer it or stop the thread before archiving."}

      Enum.any?(StreamState.list(state, "run"), &(&1["status"] in ~w(starting running))) ->
        {:error, "#{titled(thread, command)} is still running. Stop it before archiving."}

      Enum.any?(
        StreamState.list(state, "subagent"),
        &(&1["origin"] == "app_owned" and
              &1["status"] not in ~w(completed failed interrupted cancelled))
      ) ->
        {:error,
         "#{titled(thread, command)} has delegated tasks still working. " <>
           "Wait for them or stop them before archiving."}

      true ->
        nil
    end
  end

  defp refusal("thread.unarchive", command, thread, _state) do
    if thread["archivedAt"] == nil, do: {:error, "#{titled(thread, command)} is not archived."}
  end

  # An archived thread is out of the lists these arrange; unarchiving brings it back.
  defp refusal(type, command, %{"archivedAt" => archived}, _state)
       when type in @organizing and archived != nil,
       do: {:error, "Thread #{command["threadId"]} is archived."}

  # Only a pinned thread has a place among the pinned, so a reorder that races an unpin
  # cannot pin the thread again; only an active thread has a place in the active list.
  defp refusal("thread.pin.reorder", command, thread, _state) do
    if thread["pinnedAt"] == nil,
      do: {:error, "Thread #{command["threadId"]} is not pinned and cannot be reordered."}
  end

  defp refusal("thread.active.reorder", command, thread, _state) do
    if thread["pinnedAt"] != nil or thread["settledOverride"] == "settled",
      do: {:error, "Thread #{command["threadId"]} is not active and cannot be reordered."}
  end

  # A thread settles once its work is done: nothing running or queued, and nothing
  # waiting on the user. A queued message no person typed (a delegated-task result,
  # another agent's message, a scheduled task's prompt) does not count; settling
  # cancels it (`archived_queue/3`).
  defp refusal("thread.settle", command, _thread, state) do
    if blocker = settle_blocker(state, Entities.now(), :manual),
      do: {:error, unsettleable(command["threadId"], blocker)}
  end

  # A snoozed thread rests until its wake time, so it must be able to: no approval may be
  # waiting on the user and no queued run may be about to start. A held run is not: nothing
  # starts it by itself. A question waits in the snoozed thread for its answer (upstream
  # #20058, `Settlement.snoozed?/2`), and a client answers a token refresh.
  defp refusal("thread.snooze", command, _thread, state) do
    id = command["threadId"]
    until = command["snoozedUntil"]

    cond do
      not future?(until) ->
        {:error, "Thread #{id} snooze wake time #{until} is not in the future."}

      blocking_request?(state, &(&1["kind"] not in ["user_input", "auth_refresh"])) ->
        {:error, "Thread #{id} has a pending approval and cannot be snoozed."}

      Enum.any?(
        StreamState.list(state, "run"),
        &(&1["status"] == "queued" and &1["queueHeld"] != true and not agent_run?(state, &1))
      ) ->
        {:error, "Thread #{id} has a queued run and cannot be snoozed."}

      true ->
        nil
    end
  end

  # Switching a thread with a conversation to another provider hands the
  # conversation over as context; a provider that cannot receive one refuses
  # the switch in its name, and one turned off for the project refuses any switch.
  # A mode a thread is in already is left to the user, whatever the machine's policy allows.
  defp refusal("thread.runtime-mode.set", %{"runtimeMode" => mode}, thread, _state) do
    message = mode != thread["runtimeMode"] && Limits.mode_refusal(mode)
    if message, do: {:error, message}
  end

  defp refusal(type, command, thread, state)
       when type in ["provider.switch", "thread.model-selection.set"] do
    target = get_in(command, ["modelSelection", "instanceId"])
    current = thread["providerInstanceId"] || get_in(thread, ["modelSelection", "instanceId"])

    conversation? =
      thread["activeProviderThreadId"] != nil or
        StreamState.get(state, "provider-thread") != %{}

    cond do
      not is_binary(target) ->
        nil

      target == current ->
        model_switch_refusal(state, thread, command, target)

      # No turn of the thread's could run on a provider off for its project: the
      # project's switch wins in either direction, and one the MC turned off that the
      # project leaves alone is simply unavailable.
      reason = HalC2.Settings.provider_off(thread["projectId"], target) ->
        if reason == HalC2.Settings.provider_off(nil, target),
          do: {:error, "The target provider instance is unavailable."},
          else: {:error, reason}

      conversation? ->
        case HalC2.Orchestration.CommandPolicy.ensure(target, :context_handoff) do
          :ok -> nil
          {:error, message} -> {:error, message}
        end

      true ->
        nil
    end
  end

  # A delegated child's pull request handover unlinks from the child only while it is
  # still quiet: if a new turn started meanwhile, its links stay with the child.
  # When the link is already gone or tombstoned (for example, a concurrent handover
  # finished before the new turn started), let the no-op succeed so the caller does not
  # roll back a link that was already handed over. `"stop"` is the user's Stop ending
  # the child's task, quiet past a stale item (`Delegation.quiet?/2`).
  defp refusal("thread.pull-request.unlink", %{"onlyWhenQuiet" => quiet} = command, thread, state)
       when quiet in [true, "stop"] do
    key = PullRequests.normalize(command)
    existing = Enum.find(PullRequests.of(thread), &(PullRequests.normalize(&1) == key))
    mode = if quiet == "stop", do: :stop, else: :quiet

    cond do
      existing == nil or existing["source"] == "stack-dismissed" -> nil
      HalC2.Orchestration.Delegation.quiet?(state, mode) -> nil
      true -> {:error, :not_quiet}
    end
  end

  # A visit time must be a timestamp: the read watermark compares them as text.
  defp refusal("thread.visit", command, _thread, _state) do
    case DateTime.from_iso8601(to_string(command["visitedAt"])) do
      {:ok, _, _} -> nil
      _ -> {:error, "The visit time #{inspect(command["visitedAt"])} is not a valid timestamp."}
    end
  end

  # A workspace change decided while the thread was empty does not land once a message or
  # a run has reached it (an agent-started run has no user message).
  defp refusal("thread.metadata.update", %{"expectedEmpty" => true} = command, _thread, state) do
    if StreamState.list(state, "message") != [] or StreamState.list(state, "run") != [],
      do: {:error, "Thread #{command["threadId"]} is no longer empty."}
  end

  defp refusal(_type, _command, _thread, _state), do: nil

  # Marking a thread unread puts its read watermark just before the latest run finished
  # (`latest_finished/1`), so that turn reads as unseen on every device; a thread with no
  # finished run has nothing to be unread. A snooze that already ran out goes too, or its
  # wake would still show over the turn the user wanted back. A limit recovery's snooze
  # needs no ending with it: its reset has passed, so it cannot snooze the thread again.
  defp unread_fields("thread.mark-unread", state, thread, at) do
    completed = latest_finished(StreamState.list(state, "run"))

    until = JS.epoch_ms(thread["snoozedUntil"])

    cond do
      JS.epoch_ms(completed) == nil ->
        {:error, "Thread #{thread["id"]} has no completed run to mark unread."}

      until != nil and until <= JS.epoch_ms(at) ->
        Map.put(woke(thread), "lastVisitedAt", JS.iso(JS.epoch_ms(completed) - 1))

      true ->
        %{"lastVisitedAt" => JS.iso(JS.epoch_ms(completed) - 1)}
    end
  end

  defp unread_fields(_type, _state, _thread, _at), do: %{}

  # When the run the thread's row shows finished (`latestRunCompletedAt`), or, while a
  # newer one runs, the newest run before it that finished. Runs held and never started,
  # those cancelled before they started and the MC's own compactions of an idle thread
  # (upstream #25286) are passed over, as the row passes over them:
  # a cancelled one has a `completedAt` no client shows.
  defp latest_finished(runs) do
    HalC2.Projection.Shell.latest_run(runs)["completedAt"] ||
      runs
      |> Enum.reject(
        &(HalC2.Projection.Shell.held_never_started?(&1) or
            HalC2.Projection.Shell.cancelled_unstarted?(&1) or
            HalC2.Projection.Shell.quiet_compaction?(&1))
      )
      |> Enum.map(& &1["completedAt"])
      |> Enum.filter(&is_binary/1)
      |> Enum.max_by(&JS.epoch_ms/1, fn -> nil end)
  end

  # What `command`, one of `@thread_updates`, changes in `state`, the thread's stream, and
  # its reply: the transaction `dispatch/1` runs, and the one a settle the agent asked
  # for during its turn runs once the turn ends (`requested_settle/5`).
  defp thread_update(state, %{"type" => type} = command, thread_id, at) do
    case StreamState.get(state, "thread")[thread_id] do
      nil ->
        {[], {:error, "unknown thread #{thread_id}"}}

      # A deleted thread is gone for good; deleting it again changes nothing.
      %{"deletedAt" => deleted} when deleted != nil and type == "thread.delete" ->
        {[], {:ok, nil, %{}, []}}

      %{"deletedAt" => deleted} when deleted != nil ->
        {[], {:error, "Thread #{thread_id} is deleted."}}

      # Read-only while it moves: the destination takes the thread as the move found
      # it, and a change made here meanwhile would be lost. A visit only marks it read.
      %{"moving" => %{"label" => to}} = thread when type != "thread.visit" ->
        {[],
         {:error, "#{called(thread, type)} is moving to #{to}. Try again once it has arrived."}}

      # The thread lives where it moved: a change to the record left here would be lost.
      # Deleting its project still deletes the record.
      %{"movedTo" => %{} = moved} = thread when type not in ~w(thread.visit thread.delete) ->
        {[], {:error, "#{called(thread, type)} has moved to #{moved["label"]}."}}

      # A pick made against what the thread no longer runs on is refused first.
      thread ->
        case HalC2.Orchestration.Selection.stale(command, thread) ||
               refusal(type, command, thread, state) ||
               with(
                 %{} = fields <- thread_fields(type, command, thread, at),
                 %{} = unread <- unread_fields(type, state, thread, at),
                 %{} = recovery <- limit_recovery(state, command, thread, at),
                 fields = fields |> Map.merge(unread) |> Map.merge(recovery),
                 nil <- detaches(state, thread, fields),
                 do: fields
               ) do
          {:error, _} = error ->
            {[], error}

          fields ->
            change =
              state
              |> upsert("thread", thread_id, &Entities.with_title(&1, fields))
              |> quiet_read_state(type)

            # A deleted thread's sessions stop before the thread goes.
            changes =
              deleted_thread(type, state, at) ++
                [change | archived_queue(type, state, at)] ++ picked_after(type, state, fields)

            changes = Enum.reject(changes, &is_nil/1)
            extra = link_reply(type, command, thread, changes, at)
            changes = changes ++ links_notice(type, state, command, extra, at)

            cancelled_runs =
              case type do
                "thread.delete" ->
                  for run <- StreamState.list(state, "run"),
                      run["status"] in @active_statuses,
                      do: run["id"]

                "thread.archive" ->
                  for %{"status" => "preparing", "id" => id} <- StreamState.list(state, "run"),
                      do: id

                _ ->
                  []
              end

            {changes, {:ok, Selection.moved(state, thread_id, changes), extra, cancelled_runs}}
        end
    end
  end

  # A thread's name in a refusal. One being tagged may be one the user hides.
  defp called(_thread, "thread.tag.set"), do: "The thread"
  defp called(thread, _type), do: thread["title"]

  # The refusal of a change of what the agent runs with that would end the work it still
  # runs in the background, whoever asks for it (`Handoff.settings_busy/4`); nil for any
  # other.
  defp detaches(state, thread, fields) do
    settings = ~w(modelSelection providerInstanceId runtimeMode worktreePath)

    if Enum.any?(settings, &(is_map_key(fields, &1) and fields[&1] != thread[&1])) do
      runs_as = &{message_instance(&1, %{}), launched(&1, run_cwd(&1), &1["modelSelection"])}
      changed = Map.merge(thread, fields)

      case Handoff.settings_busy(state, thread["id"], runs_as.(thread), runs_as.(changed)) do
        nil -> nil
        %{"message" => message} -> {:error, message}
      end
    end
  end

  # Where the thread's runs work.
  defp run_cwd(thread),
    do: thread["worktreePath"] || project_root(thread["projectId"]) || File.cwd!()

  defp launched(thread, cwd, selection),
    do: LiveSession.launched(cwd, thread["runtimeMode"], selection)

  # A settle asked for during a turn waits for it: a turn of the thread is going, and the
  # thread is neither gone, archived nor moving.
  defp settle_waits?(state, %{} = thread) do
    thread["deletedAt"] == nil and thread["archivedAt"] == nil and thread["moving"] == nil and
      thread["movedTo"] == nil and
      Enum.any?(StreamState.list(state, "run"), &(&1["status"] in @active_statuses))
  end

  defp settle_waits?(_state, _thread), do: false

  @doc """
  What the end of run `run_id` with `status` does to a settle the thread's agent asked
  for during its turn (`dispatch/1` with `whenTurnEnds`), as changes to `state`, the
  stream before the run ends. A completed run settles the thread, unless a follow-up the
  MC started for the agent (a background command's notification, a delegated task's
  delivery) is still to run: the request then waits for that one. A run that failed or
  was interrupted, or the user's own work in the queue, drops it, as does any message
  from the user (`woken/3`).
  """
  def requested_settle(state, thread_id, run_id, status, at) do
    thread = StreamState.get(state, "thread")[thread_id]

    others =
      state
      |> StreamState.list("run")
      |> Enum.filter(&(&1["id"] != run_id and &1["status"] in ["queued" | @active_statuses]))

    cond do
      thread == nil or thread["settleRequest"] == nil ->
        []

      status != "completed" or blocking_request?(state) or
          Enum.any?(others, &(not agent_run?(state, &1))) ->
        [upsert(state, "thread", thread_id, &Map.put(&1, "settleRequest", nil))]

      others != [] ->
        []

      # It settles as `thread.settle` would once the run has ended: the same guards and
      # refusals, and the same cleanup (the background questions it dismisses). A thread
      # archived, deleted or moving meanwhile, or one that cannot settle, drops it.
      true ->
        command = %{"type" => "thread.settle", "threadId" => thread_id}

        case thread_update(run_ended(state, run_id, at), command, thread_id, at) do
          {changes, {:ok, _moved, _extra, _cancelled}} ->
            changes

          {_, {:error, _}} ->
            [upsert(state, "thread", thread_id, &Map.put(&1, "settleRequest", nil))]
        end
    end
  end

  # `state` once run `run_id` has completed, in memory only.
  defp run_ended(state, run_id, at) do
    case upsert(
           state,
           "run",
           run_id,
           &Map.merge(&1, %{"status" => "completed", "completedAt" => at})
         ) do
      {kind, id, patch} ->
        StreamState.apply_event(state, %{seq: state.seq, kind: kind, entity: id, patch: patch})

      nil ->
        state
    end
  end

  # Upstream #17258: the refusal names the first thing in the way and how to clear it.
  defp unsettleable(thread_id, :request),
    do: "Thread #{thread_id} is waiting on an approval or question. Answer it before settling."

  defp unsettleable(thread_id, :running),
    do: "Thread #{thread_id} is still running. Stop it before settling."

  defp unsettleable(thread_id, :queued),
    do:
      "Thread #{thread_id} has a queued message. Send it or remove it from the queue before settling."

  defp unsettleable(thread_id, :owed),
    do: "Thread #{thread_id} has not been given a delegated task's result yet."

  defp unsettleable(thread_id, :continuing),
    do: "Thread #{thread_id} is about to be continued again."

  # The first work in the way of settling at `at`, or nil: a request waiting on the user
  # (for an automatic settle, any one), a run going or the user's newest message still
  # waiting for the run that takes it, then a run queued for the user, held or not. An
  # automatic settle also waits for the result of a task the thread delegated to reach it,
  # and for a continuation to be tried again: settled, the thread would not be continued.
  defp settle_blocker(state, at, mode) do
    runs = StreamState.list(state, "run")

    cond do
      if(mode == :automatic,
        do: Enum.any?(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending")),
        else: blocking_request?(state)
      ) ->
        :request

      Enum.any?(runs, &(&1["status"] in @active_statuses)) or queued_turn_start?(state, runs, at) ->
        :running

      Enum.any?(runs, &(&1["status"] == "queued" and not unattended_run?(state, &1))) ->
        :queued

      mode == :automatic and Enum.any?(StreamState.list(state, "subagent"), &owed_result?/1) ->
        :owed

      mode == :automatic and ContinuationRetry.waiting?(state) ->
        :continuing

      true ->
        nil
    end
  end

  # Running or over, a task's delivery is `pending` until its result is on its way.
  defp owed_result?(task),
    do:
      task["origin"] == "app_owned" and
        get_in(task, ["completionDelivery", "state"]) == "pending"

  # `HalC2.Orchestration.Settlement.queued_turn_start?/2` on the stream, so a manual
  # settle and the sweep judge the newest message alike. A message imported from an
  # agent's history (`HalC2.AgentSessions`) was never sent here and waits for nothing, nor
  # does one whose run was cancelled before it started, which `latest_run/1` passes over.
  defp queued_turn_start?(state, runs, at) do
    cancelled =
      for run <- runs,
          HalC2.Projection.Shell.cancelled_unstarted?(run),
          into: MapSet.new(),
          do: run["userMessageId"]

    newest =
      state
      |> StreamState.list("message")
      |> Enum.filter(
        &(&1["role"] == "user" and &1["id"] not in cancelled and
            not HalC2.Orchestration.Compact.idle?(&1["id"]) and
            not HalC2.AgentSessions.imported?(state, &1))
      )
      |> Enum.max_by(&(JS.epoch_ms(&1["updatedAt"]) || 0), fn -> nil end)

    run = HalC2.Projection.Shell.latest_run(runs) || %{}
    thread = List.first(StreamState.list(state, "thread")) || %{}

    newest != nil and
      HalC2.Orchestration.Settlement.queued_turn_start?(
        %{
          "creationSource" => thread["creationSource"],
          "latestUserMessageAt" => newest["updatedAt"],
          "status" => run["status"],
          "latestRunId" => run["id"],
          "latestRunRequestedAt" => run["requestedAt"],
          "latestRunStartedAt" => run["startedAt"],
          "latestRunCompletedAt" => run["completedAt"]
        },
        JS.epoch_ms(at)
      )
  end

  defp link_reply("thread.pull-request.link", command, thread, [], _at) do
    key = PullRequests.key(command)

    %{
      "alreadyLinked" =>
        Enum.any?(PullRequests.visible(PullRequests.of(thread)), &(PullRequests.key(&1) == key)),
      "linked" => false
    }
  end

  defp link_reply("thread.pull-request.link", _command, _thread, _changes, at),
    do: %{"alreadyLinked" => false, "linked" => true, "linkedAt" => at}

  defp link_reply("thread.pull-request.unlink", _command, _thread, changes, _at),
    do: %{"wasLinked" => changes != []}

  defp link_reply("thread.pull-requests.link", command, thread, _changes, _at) do
    shown = MapSet.new(PullRequests.visible(PullRequests.of(thread)), &PullRequests.key/1)

    {already, linked} =
      command["links"]
      |> Enum.map(&PullRequests.normalize/1)
      |> Enum.uniq()
      |> Enum.split_with(&(PullRequests.key(&1) in shown))

    %{"linked" => linked, "alreadyLinked" => already}
  end

  defp link_reply("thread.pull-requests.unlink", command, thread, _changes, _at) do
    unlinked =
      for link <- links_in_states(command, thread),
          do: Map.put(PullRequests.normalize(link), "state", link["snapshot"]["state"])

    shown = length(PullRequests.visible(PullRequests.of(thread)))
    %{"unlinked" => unlinked, "remaining" => shown - length(unlinked)}
  end

  defp link_reply(_type, _command, _thread, _changes, _at), do: %{}

  # The work log's line for a command that changed several links, written with them: how
  # many really changed, on the thread's running turn or else its latest. A thread that
  # never ran has no work log.
  defp links_notice("thread.pull-requests." <> _, state, command, extra, at) do
    {verb, changed} =
      case extra do
        %{"linked" => linked} -> {"Linked", length(linked)}
        %{"unlinked" => unlinked} -> {"Unlinked", length(unlinked)}
      end

    run =
      state
      |> StreamState.list("run")
      |> Enum.filter(& &1["startedAt"])
      |> Enum.max_by(&{&1["status"] in @active_statuses, &1["ordinal"]}, fn -> nil end)

    if changed == 0 or run == nil do
      []
    else
      message = "#{verb} #{changed} pull request#{if changed != 1, do: "s"}"
      id = "turn-item:pull-requests:#{command["commandId"]}"

      ids = %{
        thread: command["threadId"],
        run: run["id"],
        root_node: run["rootNodeId"],
        provider_thread: run["providerThreadId"]
      }

      item =
        Entities.turn_item(ids, id, "system_notice", next_ordinal(state), "completed", at, %{
          "title" => message,
          "message" => message
        })

      [create("turn-item", id, item)]
    end
  end

  defp links_notice(_type, _state, _command, _extra, _at), do: []

  # An ACP agent's session switches models only when it offers a way to (a `model`
  # config option or a model list); its runtime records whether it did on the provider
  # thread (`canSwitchModel`), so the answer holds while the session is stopped.
  defp model_switch_refusal(state, thread, command, instance) do
    model = get_in(command, ["modelSelection", "model"])

    provider_thread =
      StreamState.get(state, "provider-thread")[
        Entities.provider_thread_id(instance, thread["id"])
      ]

    if is_binary(model) and model != get_in(thread, ["modelSelection", "model"]) and
         provider_thread["canSwitchModel"] == false,
       do: {:error, "The active ACP session does not expose a model-switch capability."}
  end

  # A message naming another model for the thread's own ACP session, which cannot take it.
  defp message_model_refusal(state, thread, command) do
    current = thread["providerInstanceId"] || get_in(thread, ["modelSelection", "instanceId"])

    if get_in(command, ["modelSelection", "instanceId"]) in [nil, current] do
      with {:error, reason} <- model_switch_refusal(state, thread, command, current), do: reason
    end
  end

  defp future?(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> DateTime.compare(at, DateTime.utc_now()) == :gt
      _ -> false
    end
  end

  defp future?(_), do: false

  # An archived thread's queued messages will not run. A run its provider finished
  # that the thread has not settled ("waiting", as a thread imported from T3 Code can
  # hold) is over, so it completes, as a fork copies it (`HalC2.Orchestration.Fork`):
  # left "waiting" it would keep the session the archive stops (`release_session/3`).
  # A run still preparing its workspace is cancelled with its preparation, which
  # `dispatch/1` then stops (`WorktreeSetup.interrupted/2`): unarchiving does not
  # start it again.
  defp archived_queue("thread.archive", state, at) do
    cancelled =
      for run <- queued_runs(state) do
        upsert(
          state,
          "run",
          run["id"],
          &Map.merge(&1, %{"status" => "cancelled", "queuePosition" => nil, "completedAt" => at})
        )
      end

    preparing =
      for %{"status" => "preparing", "id" => id} <- StreamState.list(state, "run"),
          change <- [
            upsert(
              state,
              "run",
              id,
              &Map.merge(&1, %{"status" => "cancelled", "completedAt" => at})
            ),
            preparation(state, id, %{"status" => "cancelled"})
          ],
          do: change

    waiting = for %{"status" => "waiting", "id" => id} <- StreamState.list(state, "run"), do: id

    finished =
      for kind <- ~w(run run-attempt node),
          entity <- StreamState.list(state, kind),
          entity["status"] == "waiting" and (entity["runId"] || entity["id"]) in waiting,
          do:
            upsert(
              state,
              kind,
              entity["id"],
              &Map.merge(&1, %{"status" => "completed", "completedAt" => &1["completedAt"] || at})
            )

    cancelled ++ preparing ++ finished
  end

  # A deleted thread stops for good: its unfinished runs, their attempts and pending
  # requests are cancelled (`deleted_thread/3` stops its provider sessions).
  defp archived_queue("thread.delete", state, at) do
    active =
      for run <- StreamState.list(state, "run"),
          run["status"] in ["queued" | @active_statuses],
          do: run["id"]

    done = &Map.merge(&1, %{"status" => "cancelled", "completedAt" => at})

    runs =
      for id <- active,
          do: upsert(state, "run", id, &Map.merge(done.(&1), %{"queuePosition" => nil}))

    attempts =
      for attempt <- StreamState.list(state, "run-attempt"),
          attempt["runId"] in active and attempt["status"] in ~w(pending running),
          do: upsert(state, "run-attempt", attempt["id"], done)

    requests =
      for request <- StreamState.list(state, "runtime-request"),
          request["status"] == "pending",
          do:
            upsert(
              state,
              "runtime-request",
              request["id"],
              &Map.merge(&1, %{
                "status" => "cancelled",
                "resolvedAt" => at,
                "responseCapability" => %{
                  "type" => "not_resumable",
                  "reason" => "The thread was deleted."
                }
              })
            )

    # The active runs' work ends with them: their running items, and the provider
    # subagents they left open (their child threads' work is settled after this,
    # `NativeSubagent.settle_children/2`).
    items =
      for item <- StreamState.list(state, "turn-item"),
          item["runId"] in active and item["status"] == "running",
          do:
            upsert(state, "turn-item", item["id"], fn item ->
              item
              |> done.()
              |> then(
                &if(Map.has_key?(&1, "streaming"), do: Map.put(&1, "streaming", false), else: &1)
              )
            end)

    subagents =
      for subagent <- StreamState.list(state, "subagent"),
          subagent["origin"] == "provider_native" and
            subagent["status"] not in ~w(completed failed interrupted cancelled),
          change <- [
            upsert(
              state,
              "subagent",
              subagent["id"],
              &(&1 |> done.() |> NativeSubagent.end_agents("cancelled", at))
            ),
            upsert(state, "node", subagent["id"], done),
            upsert(state, "turn-item", "turn-item:subagent:#{subagent["id"]}", done)
          ],
          do: change

    runs ++ attempts ++ requests ++ items ++ subagents
  end

  # Settling also dismisses the questions the agent asked in the background, unanswered
  # (`thread.user-input.dismiss`): nobody is going to answer them on a settled thread.
  defp archived_queue("thread.settle", state, at) do
    runs =
      for run <- queued_runs(state), unattended_run?(state, run) do
        upsert(
          state,
          "run",
          run["id"],
          &Map.merge(&1, %{"status" => "cancelled", "queuePosition" => nil, "completedAt" => at})
        )
      end

    questions =
      for request <- StreamState.list(state, "runtime-request"),
          request["status"] == "pending",
          HalC2.Orchestration.TurnWriter.message_request?(request),
          change <- resolve_message_request(state, request, "cancelled", nil),
          do: change

    runs ++ questions
  end

  defp archived_queue(_type, _state, _at), do: []

  # A queued run of a message nobody typed here (`unattended?/1`): another agent's, a
  # scheduled task's or the MC's. Settling does not wait on it, and cancels it
  # (upstream #24891); what the user typed still blocks the settle.
  defp unattended_run?(state, run),
    do: unattended?(StreamState.get(state, "message")[run["userMessageId"]])

  defp automatic?(state, run),
    do: StreamState.get(state, "message")[run["userMessageId"]]["delegatedCompletion"] != nil

  # A message the MC sent for the agent (`message_item/6`), also one stored before such
  # messages carried a `notification`.
  defp agent_message?(message),
    do: message["notification"] != nil or message["delegatedCompletion"] != nil

  # A run of a message the MC sent for the agent, a wake rather than the user's own message.
  defp agent_run?(state, run) do
    case StreamState.get(state, "message")[run["userMessageId"]] do
      %{} = message -> agent_message?(message)
      _ -> false
    end
  end

  # A queued message the MC sent for the agent is not the user's to rewrite, move or
  # steer with: it is what the agent is told, and when. `done` is what was refused
  # ("edited", "reordered", "promoted to Steer").
  defp users_run(state, run_id, done) do
    with %{"status" => "queued", "userMessageId" => message_id} <-
           StreamState.get(state, "run")[run_id],
         %{} = message <- StreamState.get(state, "message")[message_id],
         true <- agent_message?(message) do
      {:error, "Automatic completion deliveries cannot be #{done}."}
    else
      _ -> :ok
    end
  end

  # A queued message keeps something to send: text, or attachments.
  defp not_emptied(state, run_id, command) do
    run = StreamState.get(state, "run")[run_id] || %{}
    message = StreamState.get(state, "message")[run["userMessageId"]] || %{}
    attachments = Map.get(command, "attachments", message["attachments"]) || []

    if run["status"] == "queued" and String.trim(command["text"] || "") == "" and
         attachments == [],
       do: {:error, "Queued run #{run_id} cannot be edited to an empty message."},
       else: :ok
  end

  defp reorder(thread_id, run_id, command) do
    goal_queue_change(thread_id, [run_id, command["beforeRunId"]], fn state ->
      queued = queued_runs(state) |> Enum.map(& &1["id"])

      # A run that already started, or never existed, has no place in the queue.
      if run_id in queued do
        for {id, position} <- Enum.with_index(moved(queued, run_id, command["beforeRunId"]), 1),
            do: upsert(state, "run", id, &Map.put(&1, "queuePosition", position))
      else
        []
      end
    end)
  end

  # The queue's run ids with `run_id` moved before `before_id`, or last when that is not
  # queued.
  defp moved(ids, run_id, before_id) do
    rest = List.delete(ids, run_id)

    case Enum.find_index(rest, &(&1 == before_id)) do
      nil -> rest ++ [run_id]
      index -> List.insert_at(rest, index, run_id)
    end
  end

  # Which of `among` stand ahead of `run_id` in `ids`.
  defp ahead(ids, run_id, among),
    do: ids |> Enum.take_while(&(&1 != run_id)) |> Enum.filter(&(&1 in among))

  # A deleted thread's provider sessions stop in the commit that deletes it, one that
  # failed too: it can still hold a running provider. The dispatcher then stops their
  # processes.
  defp deleted_thread("thread.delete", state, at) do
    for session <- StreamState.list(state, "provider-session"),
        session["status"] != "stopped",
        do:
          upsert(
            state,
            "provider-session",
            session["id"],
            &(&1
              |> HalC2.Pi.ExtensionStatus.dropped()
              |> Map.merge(%{"status" => "stopped", "updatedAt" => at}))
          )
  end

  defp deleted_thread(_type, _state, _at), do: []

  # `regenerateTitle: true` marks a title in flight; a new title, or `false` when
  # generation failed, clears the mark.
  defp title_regeneration(%{"regenerateTitle" => true} = command, at),
    do: %{"titleRegeneration" => %{"requestId" => command["commandId"], "startedAt" => at}}

  defp title_regeneration(command, _at) do
    if command["regenerateTitle"] == false or Map.has_key?(command, "title"),
      do: %{"titleRegeneration" => nil},
      else: %{}
  end

  # Whether the link that `layer_of` names (nil: none is needed) is still the thread's,
  # not one made since for the same pull request.
  defp layer_linked?(nil, _links), do: true

  defp layer_linked?(layer_of, links),
    do:
      Enum.any?(
        PullRequests.visible(links),
        &(PullRequests.key(&1) == PullRequests.key(layer_of) and
            &1["linkedAt"] == layer_of["linkedAt"])
      )

  # `linkedAt` also tells a link from an earlier one to the same pull request.
  defp new_link(key, url, source, at),
    do:
      Map.merge(Map.take(key, ~w(host repository number)), %{
        "url" => url,
        "source" => source,
        "linkedAt" => at,
        "snapshot" => nil,
        "stack" => nil
      })

  # The legacy `linkedPullRequest` lasts only while a visible link still names it; one
  # no reader can read (`PullRequests.legacy_link/1`) names none and is kept as it is.
  # `pull_requests` are the thread's readable links (`PullRequests.of/1`) as changed;
  # the stored records they leave out are kept (`PullRequests.store/2`).
  defp pull_request_fields(thread, pull_requests) do
    legacy = PullRequests.legacy_link(JS.json(JS.get(thread, "linkedPullRequest")))
    stored = PullRequests.store(thread, pull_requests)

    if legacy == nil or
         Enum.any?(
           PullRequests.visible(pull_requests),
           &(PullRequests.key(&1) == PullRequests.key(legacy))
         ),
       do: %{"pullRequests" => stored},
       else: %{"pullRequests" => stored, "linkedPullRequest" => nil}
  end

  # A legacy update that names a pull request the thread already shows keeps that link,
  # with what it heard and what it is subscribed to, at the update's URL; a new one
  # starts from a baseline. A legacy link no reader can read names no link.
  defp replace_linked(thread, linked, at) do
    replaced =
      for l <- [JS.json(JS.get(thread, "linkedPullRequest")), linked],
          legacy = PullRequests.legacy_link(l),
          do: PullRequests.key(legacy)

    links = PullRequests.of(thread)
    kept = Enum.reject(links, &(PullRequests.key(&1) in replaced))

    added =
      if legacy = PullRequests.legacy_link(linked) do
        key = PullRequests.key(legacy)

        case Enum.find(PullRequests.visible(links), &(PullRequests.key(&1) == key)) do
          nil ->
            [new_link(legacy, linked["url"], "manual", at)]

          # It shows the address the update gave, as `linkedPullRequest` does.
          existing ->
            if is_binary(linked["url"]),
              do: [Map.put(existing, "url", linked["url"])],
              else: [existing]
        end
      else
        []
      end

    %{"linkedPullRequest" => linked, "pullRequests" => PullRequests.store(thread, kept ++ added)}
  end

  # Visits and mark-unread change read state only, and arranging the active list, tagging
  # or turning auto-settle off and on is not activity either: the thread's last activity
  # time, and so its place in the lists and its auto-settle idle clock, stays put.
  defp quiet_read_state({kind, id, patch}, type)
       when type in [
              "thread.visit",
              "thread.mark-unread",
              "thread.active.reorder",
              "thread.auto-settle.set",
              "thread.tag.set"
            ],
       do: {kind, id, Map.put(patch, "q", true)}

  defp quiet_read_state(change, _type), do: change

  # A thread that is moving or has moved takes no change here: the move carries what it
  # had, and a change made after it would not reach the destination.
  defp settled_refusal(%{"moving" => %{"label" => to}} = thread),
    do: {:error, "#{thread["title"]} is moving to #{to}. Try again once it has arrived."}

  defp settled_refusal(%{"movedTo" => %{} = moved} = thread),
    do: {:error, "#{thread["title"]} has moved to #{moved["label"]}."}

  defp settled_refusal(_thread), do: nil

  # A link's `accessRefused` as a `thread.pull-request-link.sync` sets it: absent clears it.
  # A push the agent made (`HalC2.PullRequests.Opened.pushed/4`) is over once a read that
  # began after it lands: an earlier one may still show the commit before.
  defp with_push(link, read_at) do
    if PullRequests.push_read?(link, JS.epoch_ms(read_at)),
      do: Map.delete(link, "pushedAt"),
      else: link
  end

  defp with_refusal(link, nil), do: Map.delete(link, "accessRefused")
  defp with_refusal(link, at), do: Map.put(link, "accessRefused", at)

  # Host state and branch discovery are not activity: they leave `updatedAt` where it is.
  defp quiet_update(thread_id, decide) do
    result =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        case StreamState.get(state, "thread")[thread_id] do
          nil ->
            {[], {:error, "unknown thread #{thread_id}"}}

          thread ->
            {fields, answer} =
              case decide.(thread) do
                {:error, _} = error -> {nil, error}
                {:reply, fields, reply} -> {fields, {:ok, reply}}
                fields -> {fields, {:ok, %{}}}
              end

            cond do
              fields == nil ->
                {[], answer}

              change = upsert(state, "thread", thread_id, &Map.merge(&1, fields)) ->
                {kind, id, patch} = change
                {[{kind, id, Map.put(patch, "q", true)}], answer}

              true ->
                {[], answer}
            end
        end
      end)

    # `decide` answers fields to write, `{:reply, fields, reply}` to answer `reply` as
    # well, or an error.
    with {:ok, reply} <- result, do: {:ok, Map.put(reply, "sequence", sequence(thread_id))}
  end

  # Changes to queued runs, or `{:error, reason}` from `fun` to change nothing; positions
  # are renumbered 1.. after each one. A thread that does not exist, or was deleted, has
  # no queue to change; one that is moving or moved keeps its queue as the move took it,
  # as thread updates do.
  defp queue_change(thread_id, fun) do
    changed =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        case StreamState.get(state, "thread")[thread_id] do
          nil ->
            {[], {:error, "unknown thread #{thread_id}"}}

          %{"deletedAt" => at} when at != nil ->
            {[], {:error, "Thread #{thread_id} is deleted."}}

          %{"moving" => %{"label" => to}} = thread ->
            {[],
             {:error, "#{thread["title"]} is moving to #{to}. Try again once it has arrived."}}

          %{"movedTo" => %{} = moved} = thread ->
            {[], {:error, "#{thread["title"]} has moved to #{moved["label"]}."}}

          _ ->
            case fun.(state) do
              {:error, _} = refused -> {[], refused}
              changes -> {Enum.reject(changes, &is_nil/1), :ok}
            end
        end
      end)

    with :ok <- changed do
      HalC2.Streams.transact(thread_id, :thread, fn state -> {renumber(state), :ok} end)
      {:ok, %{"sequence" => sequence(thread_id)}}
    end
  end

  defp cancel_queued(thread_id, run_id) do
    goal_queue_change(thread_id, [run_id], fn state ->
      at = Entities.now()
      run = StreamState.get(state, "run")[run_id]

      # A run that already started is not the queue's to cancel.
      if run["status"] == "queued" do
        message = StreamState.get(state, "message")[run["userMessageId"]] || %{}

        disposed =
          for task_id <- get_in(message, ["delegatedCompletion", "taskIds"]) || [],
              do:
                upsert(state, "subagent", task_id, fn
                  # One the caller already acknowledged keeps the run that saw it.
                  %{"completionDelivery" => %{"state" => waiting}} = task
                  when waiting in ["pending", "delivered"] ->
                    Map.merge(task, %{
                      "completionDelivery" => %{"state" => "disposed", "observedByRunId" => nil},
                      "updatedAt" => at
                    })

                  _ ->
                    nil
                end)

        [
          upsert(
            state,
            "run",
            run_id,
            &Map.merge(&1, %{"status" => "cancelled", "queuePosition" => nil, "completedAt" => at})
          )
          | disposed
        ]
      else
        []
      end
    end)
  end

  # A provider's wake waits in its runtime for the run the queue just cancelled: the
  # runtime hears so, or it holds the wake with no run to tell it (Upstream #30114).
  defp queued_run_cancelled(thread_id, run_id) do
    state = HalC2.Streams.state(thread_id)

    with %{"status" => "cancelled", "userMessageId" => id} = run <-
           StreamState.fetch(state, "run", run_id),
         nil <- run["startedAt"] do
      # An ACP runtime knows its own wakes by their id.
      HalC2.Acp.ThreadRuntime.queued_run_cancelled(thread_id, id)

      with %{"providerWake" => true} <- StreamState.fetch(state, "message", id) do
        HalC2.Claude.ThreadRuntime.queued_run_cancelled(thread_id, id)
        HalC2.Muse.ThreadRuntime.queued_run_cancelled(thread_id, id)
      end
    end
  end

  # The queue in the order it starts, by position: the order runs were queued in, with the
  # user's own moves (upstream #34620).
  defp queued_runs(state) do
    state
    |> StreamState.list("run")
    |> Enum.filter(&(&1["status"] == "queued"))
    |> Enum.sort_by(&{&1["queuePosition"] || 0, &1["ordinal"] || 0})
  end

  defp unarchived(thread_id) do
    thread = StreamState.get(HalC2.Streams.state(thread_id), "thread")[thread_id] || %{}

    # A deleted one says so, in `queue_change/2`.
    if thread["archivedAt"] != nil and thread["deletedAt"] == nil,
      do: {:error, "Thread #{thread_id} is not active."},
      else: :ok
  end

  @no_worktree "This thread's worktree could not be set up. Retry the setup to run what waits for it."

  # Why nothing in the thread's queue may start: the worktree that could not be made.
  # One still being made holds nothing back for the user to resume.
  defp awaited(state, thread_id) do
    if AwaitedWorktree.stuck?(state, StreamState.get(state, "thread")[thread_id]),
      do: @no_worktree
  end

  # Why nothing in the thread's queue may start: its mode is above what the machine's policy
  # allows. The queue waits for the user to lower it.
  defp over_limit(state, thread_id),
    do: Limits.turn_refusal(StreamState.get(state, "thread")[thread_id]["runtimeMode"])

  # Why `queued-run.start` did not start `run_id` (`decide_next/3` said idle). The
  # named run is checked before any active turn: it may itself be that turn (the
  # queue started it, or a double click), and then it is not queued at all.
  defp not_started(thread_id, run_id) do
    state = HalC2.Streams.state(thread_id)
    thread = StreamState.get(state, "thread")[thread_id]
    runs = StreamState.list(state, "run")
    run = Enum.find(runs, &(&1["id"] == run_id))

    cond do
      thread == nil ->
        "unknown thread #{thread_id}"

      thread["deletedAt"] != nil ->
        "Thread #{thread_id} is deleted."

      thread["archivedAt"] != nil ->
        "Thread #{thread_id} is not active."

      moving = thread["moving"] ->
        "#{thread["title"]} is moving to #{moving["label"]}. Try again once it has arrived."

      moved = thread["movedTo"] ->
        "#{thread["title"]} has moved to #{moved["label"]}."

      run == nil or run["status"] != "queued" ->
        "Queued run #{run_id} is not queued."

      Enum.any?(runs, &(&1["status"] in @active_statuses)) ->
        "Another turn started first, so the message stays queued. Steer the running turn with it instead."

      AwaitedWorktree.missing?(state, thread) ->
        @no_worktree

      over = over_limit(state, thread_id) ->
        over

      true ->
        "Queued run #{run_id} is not queued."
    end
  end

  defp renumber(state) do
    for {run, position} <- Enum.with_index(queued_runs(state), 1),
        change = upsert(state, "run", run["id"], &Map.put(&1, "queuePosition", position)),
        do: change
  end

  @doc """
  Starts the thread's first queued message if nothing is running and the queue is
  not held. Runtimes call it (off their own process) when a run ends.
  """
  def start_next(thread_id) do
    # A session whose secrets changed during the turn stops before the next starts.
    _ = release_marked(thread_id)

    case HalC2.Streams.transact(thread_id, :thread, &decide_next(&1, thread_id)) do
      {:ok, turn} ->
        begin_turn(thread_id, turn)

      _idle ->
        :ok
    end
  end

  # The queue's first run that is not held, or the queued run `run_id` (held or not)
  # that the user sends now (`queued-run.start`). Held messages no person wrote are
  # released first once the thread's newest run completed (`release_unattended/2`).
  defp decide_next(state, thread_id, run_id \\ nil) do
    released = if run_id, do: [], else: release_unattended(state, thread_id)
    {changes, result} = pick_next(applied(state, released), thread_id, run_id)
    {released ++ changes, result}
  end

  # A hold waits for a person to look at what they queued (upstream #27221). Nobody
  # looks at what an agent, a provider, the MC or a scheduled task queued, so once the
  # thread's newest run completes those run in queue order; what the user wrote stays
  # held. A run that failed or was stopped (the MC records one the provider completed
  # anyway as stopped), or an older run's record rewritten, releases nothing, nor does a
  # thread still waiting for the worktree it could not get, nor one its queue may not run
  # on (`runnable?/1`), whose held runs would otherwise start when it is unarchived.
  defp release_unattended(state, thread_id) do
    thread = StreamState.get(state, "thread")[thread_id]
    runs = StreamState.list(state, "run")
    messages = StreamState.get(state, "message")
    newest = runs |> Enum.filter(& &1["startedAt"]) |> Enum.max_by(& &1["ordinal"], fn -> nil end)

    if runnable?(thread) and match?(%{"status" => "completed"}, newest) and
         not AwaitedWorktree.missing?(state, thread) do
      limited = limit_held(state, newest["providerInstanceId"] || "codex")

      for %{"queueHeld" => true, "id" => id} = run <- queued_runs(state),
          id not in limited,
          unattended?(messages[run["userMessageId"]]),
          do: upsert(state, "run", id, &Map.put(&1, "queueHeld", false))
    else
      []
    end
  end

  # A thread its queue may run on: not deleted, archived, moving or moved.
  defp runnable?(thread) do
    thread != nil and thread["deletedAt"] == nil and thread["archivedAt"] == nil and
      thread["moving"] == nil and thread["movedTo"] == nil
  end

  defp unattended?(nil), do: false

  defp unattended?(message) do
    agent_message?(message) or message["providerWake"] == true or
      message["createdBy"] not in [nil, "user"] or
      message["creationSource"] in ~w(server mcp provider) or message["scheduledTaskId"] != nil
  end

  # Every path that starts the queue decides here or in `behind_ready_queue/4`, so both
  # drop the notices nobody needs any more before they pick (#3720).
  defp pick_next(state, thread_id, run_id) do
    dropped = drop_stale_notices(state, thread_id)
    {changes, result} = start_queued(applied(state, dropped), thread_id, run_id)
    {dropped ++ changes, result}
  end

  # The queued notices of a child's request nobody waits on any more leave the queue as
  # the ones the user removes do (`cancel_queued/2`), and the rest move up. Reads
  # the children the notices are about, so only a decision that starts the queue asks:
  # a message that joins a busy thread's queue does not.
  defp drop_stale_notices(state, thread_id) do
    if runnable?(StreamState.get(state, "thread")[thread_id]) do
      at = Entities.now()
      gone = %{"status" => "cancelled", "queuePosition" => nil, "completedAt" => at}

      dropped =
        for run_id <- HalC2.Orchestration.Delegation.stale_notices(state),
            do: upsert(state, "run", run_id, &Map.merge(&1, gone))

      if dropped == [], do: [], else: dropped ++ renumber(applied(state, dropped))
    else
      []
    end
  end

  defp start_queued(state, thread_id, run_id) do
    thread = StreamState.get(state, "thread")[thread_id]
    runs = StreamState.list(state, "run")

    pick =
      if run_id,
        do: &(&1["id"] == run_id),
        else: &(&1["queueHeld"] != true)

    # A deleted thread runs nothing more; an archived one nothing from its queue until it is
    # unarchived and the queue resumed or another turn ends. A moving or moved
    # thread starts nothing here either: this is the transaction that starts a
    # run, so the guard cannot be raced by a move marked after an earlier
    # caller's check (a refused promote's interrupt, say). Nor does one whose worktree
    # could not be made: the run would work in the project's own checkout. The queue of one
    # in a mode the machine's policy no longer allows waits until the user lowers it.
    with true <- runnable?(thread) and not AwaitedWorktree.missing?(state, thread),
         nil <- over_limit(state, thread_id),
         false <- Enum.any?(runs, &(&1["status"] in @active_statuses)),
         %{} = next <- Enum.find(queued_runs(state), pick),
         %{} = message <- StreamState.get(state, "message")[next["userMessageId"]] do
      case new_run(state, thread, runs, message, next) do
        # Starting it would end work another instance still runs in the background
        # (`Handoff.plan/6`'s hold): the queue waits, held, until the user resumes it
        # once that work is done. Its other refusals fail the run and the queue goes on.
        {_changes, {:ok, %{hold: true}}} when run_id == nil ->
          {for(
             run <- queued_runs(state),
             do: upsert(state, "run", run["id"], &Map.put(&1, "queueHeld", true))
           ), :idle}

        {changes, result} ->
          # The started run leaves the queue; the rest move up.
          rest = queued_runs(state) |> Enum.reject(&(&1["id"] == next["id"]))

          positions =
            for {run, position} <- Enum.with_index(rest, 1),
                change =
                  upsert(state, "run", run["id"], &Map.put(&1, "queuePosition", position)),
                do: change

          {changes ++ positions, result}
      end
    else
      _ -> {[], :idle}
    end
  end

  # No running turn takes a message sent to join one only (`joinOnly`): nothing is
  # recorded, and its sender sends it as a turn of its own. A map, which
  # `dispatch_once/1` keeps no receipt of, so that send can carry the same command id.
  @not_joined {:error,
               %{
                 "code" => "not_joined",
                 "message" => "No running turn takes the message."
               }}

  # Nor does it join one it stops (`goal_sent/4`): its sender sends it again to do that.
  @takes_over {:error,
               %{
                 "code" => "takes_over",
                 "message" => "The message stops the running turn and runs next."
               }}

  # Records the user's message and a new run, and returns what the provider needs to
  # start the turn. Rejects a second run while one is active.
  defp decide_message(state, thread_id, command) do
    thread = StreamState.get(state, "thread")[thread_id]
    runs = StreamState.list(state, "run")
    command = runs |> late_delivery(command) |> continued_mode(state)

    cond do
      thread == nil ->
        {[], {:error, "unknown thread #{thread_id}"}}

      # A client that does not know a mode cannot read a run that names it.
      command["interactionMode"] not in [nil, "default", "plan"] ->
        {[], {:error, "#{inspect(command["interactionMode"])} is not an interaction mode."}}

      # A client retrying a send after a reconnect repeats its message id, possibly
      # while the first send is still in flight. A message the thread already has
      # (started, queued, prepared or steered) was sent: nothing more to decide. A steer
      # the provider can still refuse has not been sent yet. That answer holds only for
      # now, so it is a map, which `dispatch_once/1` keeps no receipt of, and its code
      # tells a client's outbox to ask again rather than give the prompt back.
      sent =
          is_binary(command["messageId"]) &&
            StreamState.fetch(state, "message", command["messageId"]) ->
        if sent["steer"] == "pending",
          do:
            {[],
             {:error,
              %{
                "code" => "message_still_sending",
                "message" => "This message is still being sent. Try again."
              }}},
          else: {[], {:ok, :sent}}

      thread["deletedAt"] != nil ->
        {[], {:error, "Thread #{thread_id} is deleted."}}

      # A thread that is moving is read-only until it arrives; one that moved lives on.
      moving = thread["moving"] ->
        {[],
         {:error,
          "#{thread["title"]} is moving to #{moving["label"]}. Send the message once it has arrived."}}

      moved = thread["movedTo"] ->
        {[], {:error, "#{thread["title"]} has moved to #{moved["label"]}."}}

      refusal = continuation_refusal(state, command) ->
        {[], {:error, refusal}}

      # What the user picked was against a choice the thread has since moved on from:
      # nothing is sent, and the refusal names what it runs on now.
      stale = HalC2.Orchestration.Selection.stale(command, thread) ->
        {[], stale}

      error = instance_refusal(thread, command) ->
        {[], {:error, error}}

      reason = provider_refusal(thread, command) || mode_refusal(thread, command) ->
        {[], {:error, reason}}

      reason = model_locked(thread, command) ->
        {[], {:error, reason}}

      reason = message_model_refusal(state, thread, command) ->
        {[], {:error, reason}}

      reason = handoff_refusal(state, thread, command) ->
        {[], {:error, reason}}

      reason = sent_fresh?(command) && Handoff.fresh_refusal(state) ->
        {[], {:error, reason}}

      # A steer or restart aimed at a run that is not the active one is a
      # delivery no provider can make as asked.
      untargeted = untargeted_delivery(runs, command) ->
        {[], {:error, untargeted}}

      get_in(command, ["dispatchMode", "type"]) == "defer_start" ->
        prepare_run(state, thread, runs, command)

      goal = goal_sent(state, thread, runs, command) ->
        goal

      active = Enum.find(runs, &(&1["status"] in @active_statuses)) ->
        command = maintenance_steer(state, active, command)
        intent = command["deliveryIntent"]
        mode = get_in(command, ["dispatchMode", "type"])
        steer = intent == "steer" or mode == "steer_active"
        instance = message_instance(thread, command)
        active_instance = active["providerInstanceId"] || instance

        refusal = steer_refusal(state, active, command)
        stopping = stopping?(state, active)
        restart = intent == "restart" or mode == "restart_active"

        # Steer a running turn that can take it,
        # else queue; a restart (or a steer that cannot be) interrupts and goes first.
        # `/compact`, `/logout` and a fresh session run as turns of their own, and cannot
        # be steered.
        # Nothing goes into a turn the user is stopping: a message sent then waits.
        auto_steer =
          intent in [nil, "auto"] and mode != "queue_after_active" and
            active["status"] in ["running", "waiting"] and refusal == nil and not stopping

        cond do
          steer and refusal != nil ->
            {[], {:error, refusal}}

          stopping and (steer or restart) ->
            {[], {:error, @stopping}}

          restart ->
            case HalC2.Orchestration.CommandPolicy.decide_steering(active_instance, true) do
              {:ok, _} -> queue_run(state, thread, runs, command, active["id"])
              {:error, message} -> {[], {:error, message}}
            end

          # Its turn has not started (upstream #34581): the steer waits in the queue,
          # and joins the turn once it runs (`steer_prepared/2`).
          steer and active["status"] == "preparing" and command["steerOnly"] != true and
              steerable?(active, instance) ->
            {[{"run", id, %{"s" => run}} | rest], result} =
              queue_run(state, thread, runs, command, nil)

            {[{"run", id, %{"s" => Map.put(run, "steersRunId", active["id"])}} | rest], result}

          (steer or auto_steer) and steerable?(active, instance) ->
            reserve_steer(state, active, command)

          # A steer meant only for its run is never queued behind it.
          steer and command["steerOnly"] == true ->
            {[],
             {:error,
              "#{HalC2.ThreadMove.provider_name(active_instance)} cannot take messages while it works."}}

          steer ->
            case HalC2.Orchestration.CommandPolicy.decide_steering(active_instance, false) do
              {:ok, _} -> queue_run(state, thread, runs, command, active["id"])
              {:error, message} -> {[], {:error, message}}
            end

          command["joinOnly"] == true ->
            {[], @not_joined}

          true ->
            with :ok <-
                   HalC2.Orchestration.CommandPolicy.ensure(instance, :queued_messages),
                 :ok <-
                   HalC2.Orchestration.CommandPolicy.ensure(
                     instance,
                     :strong_terminal_status
                   ) do
              {released, state} = release(state, thread, command)
              {changes, result} = queue_run(state, thread, runs, command, nil)
              {released ++ changes, result}
            else
              {:error, message} -> {[], {:error, message}}
            end
        end

      command["joinOnly"] == true ->
        {[], @not_joined}

      compaction = compacts_first(state, thread, command) ->
        compact_then_send(state, thread, runs, command, compaction)

      true ->
        {released, released_state} = release(state, thread, command)
        awaits_worktree = AwaitedWorktree.missing?(state, thread)

        # A message the user queues while the queue stays held waits there, held too
        # (`queue_run/5`). While the thread's worktree could not be made, any message
        # does, whoever sent it and however: started, it would run in the project
        # checkout (upstream #23618).
        if awaits_worktree or
             (released == [] and queued_by_user?(command) and
                waits_held?(state, thread, command)) do
          {[{"run", id, %{"s" => run}} | rest], {:ok, :queued}} =
            queue_run(state, thread, runs, command, nil)

          {[{"run", id, %{"s" => Map.put(run, "queueHeld", true)}} | rest],
           {:ok, if(awaits_worktree, do: :awaits_worktree, else: :queued)}}
        else
          case behind_ready_queue(released_state, thread, runs, command) do
            {changes, {:ok, _turn} = result} ->
              {released ++ changes, result}

            {:now, dropped} ->
              ready = applied(released_state, dropped)
              {changes, result} = new_run(ready, thread, StreamState.list(ready, "run"), command)
              {released ++ dropped ++ changes, result}
          end
        end
    end
  end

  # A goal command sent into the active run (`GoalCommand`), unless it was sent to be
  # queued: it stops the turn and goes ahead of the queue, or waits in it, and never joins
  # the turn. Nil for any other message, one that asks for a fresh session, and while the
  # user is stopping the turn: it then waits, or is refused, as any message is.
  defp goal_sent(state, thread, runs, command) do
    active = Enum.find(runs, &(&1["status"] in @active_statuses))
    instance = message_instance(thread, command)
    goal = GoalCommand.of(command, driver_for(instance))
    explicit = command["deliveryIntent"] in ["steer", "restart"]

    queued? =
      sent_fresh?(command) or
        (get_in(command, ["dispatchMode", "type"]) == "queue_after_active" and not explicit)

    if active != nil and goal != nil and not queued? and not stopping?(state, active) do
      refusal = take_over_refusal(command, driver_for(instance))
      stops = if GoalCommand.sender?(command), do: goal_stops(state, active, goal, nil)

      cond do
        command["steerOnly"] == true ->
          {[], {:error, "A goal command runs as a turn of its own and cannot join another."}}

        refusal != nil ->
          {[], {:error, refusal["message"]}}

        command["joinOnly"] == true ->
          {[], if(stops, do: @takes_over, else: @not_joined)}

        true ->
          {released, state} = release(state, thread, command)
          {changes, result} = queue_run(state, thread, runs, command, nil)
          [{"run", id, _} | _] = changes
          placed = if stops, do: goal_first(applied(state, changes), id, stops), else: []

          {released ++ changes ++ Enum.reject(placed, &is_nil/1),
           if(match?({:stop, _}, stops),
             do: {:ok, {:restart, active["id"], id}},
             else: result
           )}
      end
    end
  end

  # What goal command `goal`, of queued run `run_id` or of a message not queued yet (nil),
  # does to active run `active`: nil when it leaves the turn working, `{:stop, run}`, or
  # `{:after, run}` when it waits for another turn to start and takes that one over
  # (`steer_prepared/2`). That is the run itself while its workspace is prepared, or the
  # last goal command already waiting to take over, so goal commands act in the order sent
  # and the last one stands. A compaction, a sign-out and a provider that cannot be
  # interrupted are left to finish: a goal waits behind what the queue has, the user's
  # message the MC compacts an idle thread for (`compact_then_send/5`) first of all, and
  # one sent straight after another goal takes that one over.
  defp goal_stops(state, active, goal, run_id) do
    target = active && StreamState.fetch(state, "message", active["userMessageId"])
    instance = active["providerInstanceId"] || "codex"

    if active != nil and goal != nil and
         match?({:ok, _}, HalC2.Orchestration.CommandPolicy.decide_steering(instance, true)) do
      last = last_goal(state, active, [run_id])
      finishes? = last == active and maintenance(target || %{}) != nil

      # One sent, not one sent now from the queue, which goes first.
      last = if finishes? and run_id == nil, do: List.last(queued_runs(state)), else: last
      # A queued one is judged as the turn it will be.
      turn = if last == active, do: active, else: last && Map.put(last, "status", "running")

      cond do
        finishes? and not (last != nil and queued_goal?(state, last)) -> nil
        not GoalCommand.stops?(state, turn, goal) -> nil
        last != active or active["status"] == "preparing" -> {:after, last["id"]}
        true -> {:stop, active["id"]}
      end
    end
  end

  # The last of the queued goal commands that take over from `run`, one after the other,
  # or `run` when none does. `seen` are the runs not to look at.
  defp last_goal(state, run, seen),
    do: state |> goals_after(run, seen) |> List.last() || run

  # Those commands, in the order they act.
  defp goals_after(state, run, seen) do
    state
    |> queued_runs()
    |> Enum.find(fn queued ->
      queued["id"] not in seen and
        (run["steeredByRunId"] == queued["id"] or queued["steersRunId"] == run["id"]) and
        queued_goal?(state, queued)
    end)
    |> case do
      nil -> []
      next -> [next | goals_after(state, next, [next["id"] | seen])]
    end
  end

  defp queued_goal?(state, run) do
    message = StreamState.fetch(state, "message", run["userMessageId"]) || %{}

    run["status"] == "queued" and
      GoalCommand.of(message, driver_for(run["providerInstanceId"] || "codex")) != nil
  end

  # The queued goal commands that act one after the other with `run_id` among them, or []
  # when it is none.
  defp goal_chain(state, run_id, seen \\ []) do
    run = StreamState.get(state, "run")[run_id]

    if run != nil and run_id not in seen and queued_goal?(state, run) do
      case goal_chain(state, run["steersRunId"], [run_id | seen]) do
        [] -> [run_id | state |> goals_after(run, [run_id]) |> Enum.map(& &1["id"])]
        chain -> chain
      end
    else
      []
    end
  end

  # `queue_change/2` for a change that may take one of the queued runs `ids` out of the
  # goal commands that act one after the other, or move it among them: the others go on
  # in the queue's order (`keep_chain/3`). The turn being stopped for one that left is
  # stopped for the next, which is asked again so that it has its own time to be answered.
  defp goal_queue_change(thread_id, ids, fun) do
    was = stopped_for(HalC2.Streams.state(thread_id))

    changed =
      queue_change(thread_id, fn state ->
        case fun.(state) do
          {:error, _} = refused -> refused
          changes -> keep_chain(state, Enum.reject(changes, &is_nil/1), ids)
        end
      end)

    with {:ok, _} <- changed,
         {active_id, run_id} = now when now != was <-
           stopped_for(HalC2.Streams.state(thread_id)),
         do: dispatched(thread_id, %{}, {:ok, {:restart, active_id, run_id}})

    changed
  end

  # The active run and the queued run it is being stopped for, or nil.
  defp stopped_for(state) do
    runs = StreamState.get(state, "run")

    with %{"id" => id, "steeredByRunId" => by} <-
           Enum.find(Map.values(runs), &(&1["status"] in @active_statuses)),
         %{"status" => "queued"} <- runs[by],
         do: {id, by},
         else: (_ -> nil)
  end

  # `changes` with the goal commands linked to any of `ids` linked anew: each to the one
  # before it in the queue, the first to the turn the first was to take over. One moved
  # behind another message waits its turn there, linked to none, and one edited into an
  # ordinary message waits behind the goals.
  defp keep_chain(state, changes, ids) do
    case ids |> Enum.map(&goal_chain(state, &1)) |> Enum.find(&match?([_, _ | _], &1)) do
      nil ->
        changes

      [head | _] = chain ->
        changed = applied(state, changes)

        {goals, others} =
          changed
          |> queued_runs()
          |> Enum.split_with(&(&1["id"] in chain and queued_goal?(changed, &1)))

        changes ++ Enum.reject(linked(changed, head, chain, goals, others), &is_nil/1)
    end
  end

  defp linked(_state, _head, _chain, [], _others), do: []

  defp linked(state, head, chain, goals, others) do
    goals = Enum.map(goals, & &1["id"])
    left = for %{"id" => id} <- others, id in chain, do: id
    queue = Enum.map(queued_runs(state), & &1["id"]) -- left
    {behind, ahead} = queue |> Enum.reverse() |> Enum.split_while(&(&1 not in goals))
    order = Enum.reverse(ahead) ++ left ++ Enum.reverse(behind)

    [first | _] =
      together =
      order |> Enum.drop_while(&(&1 not in goals)) |> Enum.take_while(&(&1 in goals))

    runs = StreamState.get(state, "run")
    active = Enum.find(Map.values(runs), &(&1["status"] in @active_statuses))
    prepared = if active && runs[head]["steersRunId"] == active["id"], do: active["id"]
    links = Map.new(Enum.zip(Enum.drop(together, 1), together)) |> Map.put(first, prepared)

    places =
      for {id, position} <- Enum.with_index(order, 1) do
        upsert(state, "run", id, fn run ->
          run = Map.put(run, "queuePosition", position)

          cond do
            id not in chain -> run
            links[id] -> Map.put(run, "steersRunId", links[id])
            true -> Map.delete(run, "steersRunId")
          end
        end)
      end

    if active["steeredByRunId"] == head,
      do: [steered_by(state, active["id"], first) | places],
      else: places
  end

  # The changes that put queued goal command `run_id` first (`first_in_queue/2`), behind
  # the run it waits for if that is queued too, and mark the turn it stops. It is held no
  # more; the rest of the queue stays as it was.
  defp goal_first(state, run_id, stops) do
    queued = state |> queued_runs() |> Enum.reject(&(&1["id"] == run_id))
    run = StreamState.get(state, "run")[run_id]

    {order, waits_for} =
      case stops do
        {:after, id} ->
          case Enum.split_while(queued, &(&1["id"] != id)) do
            {_, []} -> {ahead_first(state, queued, run), id}
            {ahead, [last | rest]} -> {ahead ++ [last, run | rest], id}
          end

        _ ->
          {ahead_first(state, queued, run), nil}
      end

    positions =
      for {%{"id" => id}, position} <- Enum.with_index(order, 1) do
        upsert(state, "run", id, fn
          %{"id" => ^run_id} = run ->
            run
            |> Map.delete("steersRunId")
            |> Map.merge(%{"queuePosition" => position, "queueHeld" => false})
            |> Map.merge(if(waits_for, do: %{"steersRunId" => waits_for}, else: %{}))

          run ->
            Map.put(run, "queuePosition", position)
        end)
      end

    case stops do
      {:stop, active_id} -> [steered_by(state, active_id, run_id) | positions]
      _ -> positions
    end
  end

  # The compaction the MC runs before the user's message on a long idle Claude thread
  # (`HalC2.Claude.IdleCompaction.before_message/4`), or nil: only a message the user sends
  # to start a turn now, so with none in the queue, held or not, has one.
  defp compacts_first(state, thread, command) do
    if command["compactFirst"] == true and sent_by_user?(command) and
         command["resumedRunId"] == nil and queued_runs(state) == [] and
         not AwaitedWorktree.missing?(state, thread),
       do:
         HalC2.Claude.IdleCompaction.before_message(
           state,
           command,
           message_instance(thread, command),
           System.system_time(:millisecond)
         )
  end

  # Starts `compaction` with the message queued behind it, decided as one. The message goes
  # on once the compaction ends, failed too, as any queued message does; a Stop holds it.
  defp compact_then_send(state, thread, runs, command, compaction) do
    {queued, {:ok, :queued}} = queue_run(state, thread, runs, command, nil)
    state = applied(state, queued)
    {changes, result} = new_run(state, thread, StreamState.list(state, "run"), compaction)
    {queued ++ changes, result}
  end

  # A continuation the limit recovery decided on (`usageLimitContinuationOfRunId`), a
  # `queue.resume` or its message, commits only while the thread's recovery choice, as
  # the state it commits on has it, still resumes the run it continues: a cancel that
  # committed after the sweep read the thread wins (#3609). Nil when it may go ahead.
  defp continuation_refusal(state, %{"usageLimitContinuationOfRunId" => run_id})
       when is_binary(run_id) do
    unless HalC2.Orchestration.LimitRecovery.resumes?(
             HalC2.Projection.Shell.thread_shell(state),
             run_id
           ) do
      %{
        "code" => "limit-resume-withdrawn",
        "message" => "The resume at the reset was cancelled or no longer applies."
      }
    end
  end

  # So does the retry of a restart's continuation (`ContinuationRetry`): a stop, or a
  # message, that committed since the sweep read the thread wins.
  defp continuation_refusal(state, %{"restartContinuationRetryOfRunId" => run_id})
       when is_binary(run_id) do
    run = StreamState.get(state, "run")[run_id]

    unless ContinuationRetry.due?(state, run_id) and
             Enum.any?(StreamState.list(state, "thread"), &Recovery.goes_on?(state, &1, run)) do
      %{
        "code" => "continuation-retry-withdrawn",
        "message" => "The thread is no longer waiting to continue."
      }
    end
  end

  defp continuation_refusal(state, %{"resumedRunId" => run_id} = command)
       when is_binary(run_id),
       do: if(goes_on?(command), do: resume_refusal(state, run_id, command))

  defp continuation_refusal(_state, _command), do: nil

  # What goes on from a stopped run works in the mode that run did, unless the command
  # names one: the run's own, or the thread's where it had none (`picked_after/3`).
  defp continued_mode(command, state) do
    run_id = command["resumedRunId"] || command["usageLimitContinuationOfRunId"]
    run = is_binary(run_id) && StreamState.fetch(state, "run", run_id)

    if run && command["interactionMode"] == nil,
      do: Entities.in_run(command, run),
      else: command
  end

  # A mode the user picks once a run is over is for what goes on from it too, so the run
  # no longer keeps its own. One picked while it works is for the messages after it.
  defp picked_after("thread.interaction-mode.set", state, fields) do
    with true <- is_map_key(fields, "interactionMode"),
         %{"interactionMode" => _, "status" => status, "id" => id} <- newest_begun(state),
         true <- status not in @active_statuses,
         do: [upsert(state, "run", id, &Entities.modeless/1)],
         else: (_ -> [])
  end

  defp picked_after(_type, _state, _fields), do: []

  # The newest run the thread began still, however far that got.
  defp newest_begun(state) do
    state
    |> StreamState.list("run")
    |> Enum.reject(&(&1["status"] in ~w(queued cancelled rolled_back)))
    |> Enum.max_by(& &1["ordinal"], fn -> %{} end)
  end

  # A Resume of a turn the provider took, which says nothing: a request that was never
  # sent has text, a file or context of its own.
  defp goes_on?(command) do
    is_binary(command["resumedRunId"]) and String.trim(command["text"] || "") == "" and
      (command["attachments"] || []) == [] and command["context"] in [nil, :null]
  end

  # Why the provider cannot go on with stopped run `run_id`, or nil. It must be the newest
  # run the thread began still, however far that got, on the provider the thread is on, so of two Resumes sent at
  # once only the first starts a turn, and the provider must have a conversation saved. A
  # review's sandbox keeps Claude's out of reach (`HalC2.Claude.ThreadRuntime`).
  defp resume_refusal(state, run_id, %{"threadId" => thread_id} = command) do
    thread = StreamState.get(state, "thread")[thread_id]
    run = StreamState.get(state, "run")[run_id]
    instance = run["providerInstanceId"] || "codex"

    newest = newest_begun(state)

    saved =
      get_in(StreamState.get(state, "provider-thread"), [
        Entities.provider_thread_id(instance, thread_id),
        "nativeThreadRef",
        "nativeId"
      ])

    cond do
      not Entities.resumes?(driver_for(instance), HalC2.Acp.version(instance)) or
        message_instance(thread, command) != instance or
          get_in(thread, ["plugin", "sandboxed"]) == true ->
        "This provider cannot resume without a new message. Send a message to continue."

      newest["id"] != run_id or run["status"] != "interrupted" or
          Enum.any?(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending")) ->
        "This thread can no longer be resumed from that run."

      saved == nil ->
        "#{HalC2.ThreadMove.provider_name(instance)} has no saved session to resume. Send a message to continue."

      true ->
        nil
    end
  end

  # A send that lands after a run ended but before its queue advanced (`start_next/1`
  # runs apart from the run's end) waits behind the messages already queued, which
  # start first (upstream #33857). A queue the send itself released is not ahead of
  # it (#21473), nor is a queue a continuation or a steer that missed its turn
  # belongs before. `{:now, dropped}` when the send starts now as before, with the
  # changes that dropped the stale notices it would have waited behind.
  defp behind_ready_queue(state, thread, runs, command) do
    ahead =
      if command["fromSteer"] != true and command["resumedRunId"] == nil and
           command["usageLimitContinuationOfRunId"] == nil,
         do: for(%{"status" => "queued"} = run <- runs, run["queueHeld"] != true, do: run["id"]),
         else: []

    dropped = if ahead == [], do: [], else: drop_stale_notices(state, thread["id"])
    state = applied(state, dropped)

    with true <- Enum.any?(queued_runs(state), &(&1["id"] in ahead)),
         {queued, _} = queue_run(state, thread, StreamState.list(state, "run"), command, nil),
         {changes, {:ok, %{} = turn}} <-
           start_queued(applied(state, queued), thread["id"], nil) do
      {dropped ++ queued ++ changes, {:ok, turn}}
    else
      _ -> {:now, dropped}
    end
  end

  # A message the user sends from a client resumes a held queue (upstream #21473),
  # unless it is held because the thread's worktree could not be made. What the
  # agent or the MC sends (a scheduled prompt, a continuation after a restart or a
  # usage limit, another agent's message) and a steer leave it held. Returns the
  # changes, and the state with them. What waits for another provider's usage limit
  # (`limit_held/2`) stays held.
  defp release(state, thread, command) do
    released =
      if sent_by_user?(command) and not AwaitedWorktree.missing?(state, thread) do
        limited = limit_held(state, message_instance(thread, command))

        for %{"queueHeld" => true, "id" => id} <- queued_runs(state),
            id not in limited,
            change = upsert(state, "run", id, &Map.put(&1, "queueHeld", false)),
            do: change
      else
        []
      end

    {released, applied(state, released)}
  end

  # The held messages whose provider's newest run here ended on its usage limit, while
  # the thread goes on with another provider, `next`: started, each would only end the
  # same way and be used up (upstream #22425). They wait until the user resumes the
  # queue, or sends to the provider they are for: the limited one, or the one they
  # followed the thread to. The MC's own messages run on whatever the thread is on.
  defp limit_held(state, next) do
    messages = StreamState.get(state, "message")

    for %{"queueHeld" => true} = run <- queued_runs(state),
        not agent_message?(messages[run["userMessageId"]] || %{}),
        instance = run["providerInstanceId"] || "codex",
        instance != next and limited?(state, instance),
        do: run["id"]
  end

  defp limited?(state, instance) do
    run =
      state
      |> StreamState.list("run")
      |> Enum.filter(&(&1["startedAt"] && (&1["providerInstanceId"] || "codex") == instance))
      |> Enum.max_by(& &1["ordinal"], fn -> nil end)

    run["status"] == "failed" and
      HalC2.Projection.ThreadError.latest_root_provider_failure(
        run,
        StreamState.list(state, "turn-item")
      )["class"] == "usage_limit"
  end

  # The queue is held for more than another provider's limit.
  defp waits_held?(state, thread, command) do
    held = for %{"queueHeld" => true, "id" => id} <- queued_runs(state), do: id
    held -- limit_held(state, message_instance(thread, command)) != []
  end

  defp sent_by_user?(command) do
    command["createdBy"] in [nil, "user"] and command["creationSource"] in [nil, "web", "mobile"] and
      command["scheduledTaskId"] == nil and command["fromSteer"] != true and
      command["deliveryIntent"] not in ["steer", "restart"] and
      get_in(command, ["dispatchMode", "type"]) not in ["steer_active", "restart_active"]
  end

  # The delivery of a message whose turn moved on before it arrived.
  # - An automatic send leaves the delivery to the MC, so the run it names is only the
  #   one its sender saw (upstream #15691, #34163).
  # - A steer for a turn that completed (the client still showed it running), or a
  #   restart of one that ended with no other run started since (upstream #32899), is
  #   sent as a message of its own, never lost. After another run, what the restart was
  #   to replace is history, and it is refused.
  # A steer meant only for its run (`steerOnly`, a plugin's) is refused instead.
  defp late_delivery(runs, command) do
    mode = command["dispatchMode"] || %{}
    target = Enum.find(runs, &(&1["id"] == mode["targetRunId"]))

    late =
      case mode["type"] do
        "steer_active" ->
          command["steerOnly"] != true and target["status"] == "completed"

        "restart_active" ->
          target["status"] in ~w(completed failed interrupted) and
            not Enum.any?(runs, &(&1["status"] in @active_statuses or ran_after?(&1, target)))

        _ ->
          false
      end

    cond do
      command["deliveryIntent"] == "auto" and mode["type"] == "steer_active" ->
        Map.put(command, "dispatchMode", %{"type" => "start_immediately"})

      late ->
        sent_as_queued(command)

      true ->
        command
    end
  end

  defp ran_after?(run, target),
    do: run["startedAt"] != nil and (run["ordinal"] || 0) > (target["ordinal"] || 0)

  # The sender left to the MC whether the message steers or waits.
  defp automatic?(command) do
    case command["deliveryIntent"] do
      nil -> get_in(command, ["dispatchMode", "type"]) not in ["steer_active", "restart_active"]
      intent -> intent == "auto"
    end
  end

  # A steer or restart that cannot be one any more, as a queued message that leaves a
  # held queue held (`release/3`).
  defp sent_as_queued(command) do
    command
    |> Map.put("dispatchMode", %{"type" => "queue_after_active"})
    |> Map.put("fromSteer", true)
    |> Map.delete("deliveryIntent")
  end

  # The user queued the message themselves. What an agent or the MC sends (a delegated
  # result, a provider's background wake, another agent's send, a reply or scheduled
  # prompt) and a steer that came too late or was refused are sent as queued too, but
  # are not the user waiting on a held queue.
  defp queued_by_user?(command) do
    get_in(command, ["dispatchMode", "type"]) == "queue_after_active" and
      command["createdBy"] in [nil, "user"] and command["creationSource"] != "server" and
      command["scheduledTaskId"] == nil and command["fromSteer"] != true
  end

  # A steer into a turn that compacts or signs out waits for that turn instead, queued
  # as the user's message (upstream #20184), rather than being refused and left in the
  # composer. A steer meant only for its run (`steerOnly`) is still refused.
  defp maintenance_steer(state, active, command) do
    target = StreamState.get(state, "message")[active["userMessageId"]]

    steer =
      command["deliveryIntent"] == "steer" or
        get_in(command, ["dispatchMode", "type"]) == "steer_active"

    if steer and command["steerOnly"] != true and maintenance(command) == nil and
         target != nil and maintenance(target) in ["/compact", "/logout"] and
         steer_refusal(state, active, command) != nil,
       do: sent_as_queued(command),
       else: command
  end

  # Whether the user or an agent sent the message, a command or an entity, as a fresh
  # session. A scheduled task's prompt that asks for one is the MC's own: it waits its turn
  # in the queue, and goes on in the conversation when it cannot have one.
  defp sent_fresh?(message),
    do: message["freshSession"] == true and message["scheduledTaskId"] == nil

  # Why `message` cannot be steered into the active run `run`, or nil: a fresh session
  # starts with a turn, and `/compact` and `/logout` sent by themselves run as turns of
  # their own, neither steered with nor steered into. Pi is the exception for `/compact`:
  # steering it compacts the running session in place (`HalC2.Pi.ThreadRuntime`), so it
  # may be steered.
  defp steer_refusal(state, run, message) do
    target = StreamState.get(state, "message")[run["userMessageId"]]
    instance = run["providerInstanceId"] || get_in(run, ["modelSelection", "instanceId"])
    pi? = is_binary(instance) and HalC2.Acp.driver(instance) == "pi"

    fresh? = sent_fresh?(message)

    case {maintenance(message), target && maintenance(target)} do
      _ when fresh? ->
        "A fresh session starts with a turn of its own. Queue the message, or interrupt the active turn and start it now."

      {"/compact", _} when not pi? ->
        "Context compaction must run as a separate turn. Queue it or wait for the active turn to finish."

      {"/logout", _} ->
        "Signing out must run as a separate turn. Queue it or wait for the active turn to finish."

      {_, "/compact"} ->
        "Wait for context compaction to finish before steering the thread."

      {_, "/logout"} ->
        "Wait for sign-out to finish before steering the thread."

      _ ->
        nil
    end
  end

  # How a run's conversation goes on: a message sent as a fresh session starts a new one
  # (`HalC2.Orchestration.Handoff.fresh_session/6`).
  defp handoff_plan(%{"freshSession" => true}), do: &HalC2.Orchestration.Handoff.fresh_session/6
  defp handoff_plan(_command), do: &HalC2.Orchestration.Handoff.plan/6

  # Text a runtime runs as the provider's own command (`/compact` with or without
  # instructions, `/logout`) rather than sending it as a prompt. An ACP agent reads any
  # slash command only at the start of its prompt, and Pi a prompt template, so there
  # every such command is one. Claude takes history in a block ahead of a command
  # (`HalC2.Claude.ThreadRuntime`), Pi after its `/skill:`s (`HalC2.Pi.message/3`),
  # and Codex drives no slash commands but these.
  defp provider_command?(text, instance) do
    text = String.trim(text)

    Regex.match?(~r{^/(compact(\s|$)|logout$)}, text) or
      (String.starts_with?(text, "/") and
         case runtime(instance) do
           HalC2.Acp.ThreadRuntime -> true
           HalC2.Pi.ThreadRuntime -> not String.starts_with?(text, "/skill:")
           _ -> false
         end)
  end

  defp maintenance(message), do: HalC2.Orchestration.Compact.bare(message)

  # A steer or restart naming a run other than the active one (or naming one
  # when nothing runs) cannot be delivered as asked, whatever the provider. A steer
  # meant only for its run (`steerOnly`) that names none (or "") has no run to go to: it
  # neither steers whatever runs nor starts a turn.
  defp untargeted_delivery(runs, command) do
    mode = get_in(command, ["dispatchMode", "type"])
    target = get_in(command, ["dispatchMode", "targetRunId"])
    active = Enum.find(runs, &(&1["status"] in @active_statuses))

    cond do
      command["steerOnly"] == true and (not is_binary(target) or target == "") ->
        "A steer meant only for its run must name the run."

      mode in ["steer_active", "restart_active"] and is_binary(target) and
          (active == nil or active["id"] != target) ->
        instance =
          get_in(command, ["modelSelection", "instanceId"]) ||
            (active && active["providerInstanceId"]) || "codex"

        HalC2.Orchestration.UserFacingErrors.unsupported_delivery_message(instance)

      true ->
        nil
    end
  end

  # A provider turned off for the thread's project, or on this MC when the project has
  # no switch of its own, takes no new message (`HalC2.Settings.provider_off/2`). The
  # MC's own delivery of a delegated result is recorded anyway, so the result reaches
  # the thread; its run then does not start, for the same reason (`begin_turn_now/2`).
  # One sent again after that (`resent`) waits for the provider like any message.
  defp provider_refusal(thread, command) do
    if command["delegatedCompletion"] == nil or command["resent"] == true,
      do: HalC2.Settings.provider_off(thread["projectId"], message_instance(thread, command))
  end

  # Nor does a thread in a mode the machine's policy no longer allows, with the same
  # exception for a delegated result.
  defp mode_refusal(thread, command) do
    if command["delegatedCompletion"] == nil or command["resent"] == true,
      do: Limits.turn_refusal(thread["runtimeMode"])
  end

  # A message naming another provider instance hands the conversation over as
  # context at its turn; one that cannot receive a handoff refuses the message. One
  # that waits behind an active run is judged when it starts (`unhanded/3`): the
  # thread may be on that instance by then.
  defp handoff_refusal(state, thread, command) do
    target = get_in(command, ["modelSelection", "instanceId"])

    if is_binary(target) and
         not Enum.any?(StreamState.list(state, "run"), &(&1["status"] in @active_statuses)) do
      case unhanded(state, thread, target) do
        nil -> nil
        failure -> failure["message"]
      end
    end
  end

  # Why a run on `instance` cannot start, as the failure it ends with: the thread has
  # a conversation on another instance, which this one cannot be handed. Nil when it can.
  defp unhanded(state, thread, instance) do
    current = thread["providerInstanceId"] || get_in(thread, ["modelSelection", "instanceId"])

    if instance != current and StreamState.get(state, "provider-thread") != %{} do
      case HalC2.Orchestration.CommandPolicy.ensure(instance, :context_handoff) do
        :ok ->
          nil

        {:error, message} ->
          %{
            "class" => "validation_error",
            "code" => "context_handoff_unsupported",
            "retryable" => false,
            "message" => message
          }
      end
    end
  end

  # Why a message cannot run on its thread's provider instance, or nil. No other
  # provider stands in for one this MC no longer has: an instance nothing binds
  # (not built in, not an ACP agent, not in settings) is unknown, one whose plugin
  # went away is unavailable.
  defp instance_refusal(thread, command) do
    selection = command["modelSelection"] || thread["modelSelection"]
    instance = selection["instanceId"] || thread["providerInstanceId"] || "codex"

    bound? =
      instance in ["codex", "claudeAgent"] or HalC2.Acp.agent?(instance) or
        Map.has_key?(HalC2.Settings.settings()["providerInstances"] || %{}, instance)

    missing =
      case HalC2.Plugins.provider(instance) do
        {:ok, _driver, _module} ->
          nil

        {:missing, _driver} ->
          instance

        :none ->
          :none

        nil ->
          driver = get_in(HalC2.Settings.settings(), ["providerInstances", instance, "driver"])

          unless instance in ["codex", "claudeAgent"] or driver in ["codex", "claudeAgent"] or
                   HalC2.Acp.agent?(instance),
                 do: instance
      end

    cond do
      missing == nil ->
        nil

      missing == :none ->
        "No provider is set up on this MC. Add a provider before starting a thread."

      not bound? ->
        "No provider instance bound to id '#{instance}'"

      true ->
        unavailable(instance)
    end
  end

  # The instance's provider plugin is not running, or no provider plugin is; nil
  # (the plugin host is not running) keeps the MC's built-in routing.
  defp provider_gone?(instance) do
    case HalC2.Plugins.provider(instance) do
      {:missing, _driver} -> true
      :none -> true
      _ -> false
    end
  end

  defp unavailable(instance),
    do:
      "The provider \"#{instance}\" is not available on this MC; its plugin may have been removed. Pick another provider for this thread."

  # A provider plugin that cannot switch models in a session keeps the thread's model
  # once its session exists; a new thread takes the other model (the transition is
  # refused).
  defp model_locked(thread, command) do
    current = thread["modelSelection"] || %{}
    target = command["modelSelection"] || %{}
    instance = current["instanceId"]

    with true <- thread["activeProviderThreadId"] != nil,
         model when is_binary(model) <- target["model"],
         true <- model != current["model"] and target["instanceId"] in [nil, instance],
         %{} = provider <- HalC2.Plugins.declared(driver_for(instance || "codex")),
         false <- :model_switching in (provider[:capabilities] || []) do
      "#{provider[:name] || instance} cannot change the model of a running session. Start a new thread to use #{model}."
    else
      _ -> nil
    end
  end

  # A message whose run waits for its workspace (`release_prepared/2`). The thread
  # shows the user's message, then a "Preparing workspace" item that the
  # preparation's progress, release, or failure updates.
  defp prepare_run(state, thread, runs, command) do
    {changes, {:ok, :queued}} = queue_run(state, thread, runs, command, nil)

    [{"run", run_id, %{"s" => run}} | rest] = changes

    # The only workspace a run waits for is a worktree (a launch defers its start
    # for nothing else), so every prepared run carries it: a failure to make it
    # holds what is queued behind the run (`fail_prepared/5`, `AwaitedWorktree.missing?/2`).
    run =
      Map.merge(run, %{
        "status" => "preparing",
        "queuePosition" => nil,
        "workspacePreparation" => command["workspacePreparation"] || %{"type" => "worktree"}
      })

    {[{"run", run_id, %{"s" => run}} | rest] ++
       prepared_items(state, thread, run, command, run["requestedAt"]),
     {:ok, {:prepared, run_id}}}
  end

  # The user's `message` on the thread, then the "Preparing workspace" item.
  defp prepared_items(state, thread, %{"id" => run_id} = run, message, at) do
    ordinal = next_ordinal(state)

    ids = %{
      thread: thread["id"],
      run: run_id,
      root_node: nil,
      provider_thread: run["providerThreadId"]
    }

    user_item = message_item(ids, run["userMessageId"], ordinal, at, message, "turn_start")

    preparation =
      Entities.turn_item(
        ids,
        preparation_item_id(run_id),
        "command_execution",
        ordinal + 1,
        "running",
        at,
        %{
          "title" => @preparing_workspace,
          "input" => @preparing_workspace
        }
      )

    [
      create("turn-item", user_item["id"], user_item),
      create("turn-item", preparation["id"], preparation)
    ]
  end

  defp preparation_item_id(run_id), do: "turn-item:workspace-preparation:#{run_id}"

  # What a queued run that steers instead picked, as a message would carry it: nothing
  # once its pick gave way.
  defp queued_selection(%{"selectionPicked" => false}), do: %{}
  defp queued_selection(queued), do: Map.take(queued, ["modelSelection"])

  # Whether a queued message's model is an explicit pick, which
  # `HalC2.Orchestration.Selection` lets give way to a later change of the thread's.
  # The MC's own messages keep what they name.
  defp queued_pick(command) do
    if agent_message?(command),
      do: %{},
      else: %{"selectionPicked" => is_map(command["modelSelection"])}
  end

  # The mode `command` was sent in, for its run to keep; nothing when it names none.
  defp sent_in(%{"interactionMode" => mode}) when is_binary(mode),
    do: %{"interactionMode" => mode}

  defp sent_in(_command), do: %{}

  # The mode a run begins in, for it to keep whatever the thread is switched to: the one its
  # message was sent in (`sent`, the run in the queue or `sent_in/1`), else the thread's.
  # `interactionModeFromThread` tells the second, for a run that has to begin again
  # (`HalC2.Orchestration.Recovery`).
  defp begun_in(%{"interactionMode" => mode}, _thread) when is_binary(mode),
    do: %{"interactionMode" => mode}

  defp begun_in(_sent, thread) do
    %{
      "interactionMode" => thread["interactionMode"] || "default",
      "interactionModeFromThread" => true
    }
  end

  # A message for later: its run waits in the queue, with the message itself. A
  # restart puts it first and asks for the active run to be interrupted.
  defp queue_run(state, thread, runs, command, restart_of) do
    at = Entities.now()
    selection = command["modelSelection"] || thread["modelSelection"]
    instance = selection["instanceId"] || thread["providerInstanceId"] || "codex"
    driver = driver_for(instance)
    message_id = command["messageId"] || Entities.new_id("message")

    ids = %{
      driver: driver,
      instance: instance,
      thread: thread["id"],
      run: Entities.new_id("run"),
      attempt: nil,
      root_node: nil,
      provider_thread: Entities.provider_thread_id(instance, thread["id"]),
      message: message_id
    }

    queued = queued_runs(state)

    # Above every other run until it starts (`start_ordinal/3`).
    ordinal = Enum.max(Enum.map(runs, &(&1["ordinal"] || 0)), fn -> 0 end) + 1

    # A message the user queues while the queue is held waits with it; a restart is sent now.
    # What anyone else queues while a Stop that holds the queue is under way waits too.
    held =
      cond do
        restart_of != nil -> false
        queued_by_user?(command) -> waits_held?(state, thread, command)
        sent_by_user?(command) -> false
        true -> stop_holding?(state, runs, command)
      end

    run =
      Entities.run(ids, ordinal, selection, at)
      |> Map.put("status", "queued")
      |> then(&if(held, do: Map.put(&1, "queueHeld", true), else: &1))
      |> Map.merge(queued_pick(command))
      |> Map.merge(sent_in(command))

    message =
      Entities.message(ids, message_id, "user", command["text"] || "", false, at)
      |> Map.merge(%{
        "attachments" => command["attachments"] || [],
        "createdBy" => command["createdBy"] || "user",
        "creationSource" => command["creationSource"] || "web"
      })
      |> with_message_fields(command)

    # A restart's message goes first (`ahead_first/3`), and a fresh session ahead of what
    # was queued before it, which runs in the new conversation (`ahead_fresh/3`); anything
    # else, the agent's delegated results too, goes last, so the queue runs in request order.
    order =
      cond do
        restart_of != nil -> ahead_first(state, queued, run)
        sent_fresh?(command) -> ahead_fresh(state, queued, run)
        true -> queued ++ [run]
      end

    run = Map.put(run, "queuePosition", Enum.find_index(order, &(&1 == run)) + 1)

    shifted =
      for {queued_run, position} <- Enum.with_index(order, 1),
          queued_run["id"] != ids.run,
          change =
            upsert(state, "run", queued_run["id"], &Map.put(&1, "queuePosition", position)),
          do: change

    steered = if restart_of, do: [steered_by(state, restart_of, ids.run)], else: []

    {[create("run", ids.run, run), create("message", message_id, message)] ++
       shifted ++ Enum.reject(steered, &is_nil/1),
     {:ok, if(restart_of, do: {:restart, restart_of, ids.run}, else: :queued)}}
  end

  # The changes that bring a thread from before each instance had its own provider
  # thread up to date. Then every instance of a driver kept its session under the
  # default instance's id (the driver's), and their runs named it. Each other instance
  # that ran there gets a provider thread of its own, which its runs (their attempts and
  # provider turns too) then name, so each resumes, forks and rewinds in its own home.
  # Their nodes, turn items and the checkpoint scope keep naming the old id on purpose:
  # nothing reads `providerThreadId` there (readers go through the run or provider turn),
  # and leaving them keeps the one-time rewrite small (`references/2`).
  # One whose own provider thread exists already keeps its runs where they were, as
  # runs of another instance's provider thread (`HalC2.Orchestration.Fork` gives them
  # the history). The default id is then the default instance's; its next run takes it
  # over (`new_run/5`). The provider thread is then marked `perInstance`, so later runs
  # skip the scan: from then on every run names its own instance's provider thread. One
  # this server made is `perInstance` from birth (`Entities.provider_thread/7`).
  defp relocated(state, driver, thread_id, at) do
    legacy_id = Entities.provider_thread_id(driver, thread_id)
    threads = StreamState.get(state, "provider-thread")
    legacy = threads[legacy_id]

    if legacy == nil or legacy["perInstance"] do
      []
    else
      owner = legacy["providerInstanceId"] || driver

      homeless =
        state
        |> StreamState.list("run")
        |> Enum.filter(&(&1["providerThreadId"] == legacy_id))
        |> Enum.group_by(&(&1["providerInstanceId"] || driver))
        |> Map.put_new(owner, [])
        |> Map.delete(driver)
        |> Map.reject(fn {instance, _} ->
          threads[Entities.provider_thread_id(instance, thread_id)]
        end)

      # Each takes its own provider session, made by its next run. The instance the
      # shared record was made for (`owner`, its `providerInstanceId`) takes the native
      # thread along: the old MC set that field only when it created the record, and a
      # later run on another instance either reused that instance's still-open session
      # or failed to resume, so for a thread this MC made the native thread stayed the
      # creator's. Do not derive the owner from the latest run instead; that would move
      # the native thread to an instance that never held it. Another instance starts a
      # new native thread, which the runs it had there are not in
      # (`nativeSinceRunOrdinal`).
      homes =
        for {instance, runs} <- homeless do
          id = Entities.provider_thread_id(instance, thread_id)
          session_id = Entities.provider_session_id(instance, thread_id)

          if instance == owner do
            create(
              "provider-thread",
              id,
              Map.merge(legacy, %{
                "id" => id,
                "providerSessionId" => session_id,
                "perInstance" => true
              })
            )
          else
            ran = for %{"activeAttemptId" => attempt} = run <- runs, attempt, do: run["ordinal"]
            last = Enum.max(ran, fn -> nil end)

            record =
              Entities.provider_thread(id, thread_id, session_id, last, at, driver, instance)
              |> Map.put("firstRunOrdinal", Enum.min(ran, fn -> nil end))
              |> Map.put("nativeSinceRunOrdinal", last && last + 1)

            create("provider-thread", id, record)
          end
        end

      runs =
        for {instance, runs} <- homeless,
            run <- runs,
            into: %{},
            do: {run["id"], Entities.provider_thread_id(instance, thread_id)}

      marked = upsert(state, "provider-thread", legacy_id, &Map.put(&1, "perInstance", true))
      homes ++ if(runs == %{}, do: [], else: references(state, runs)) ++ [marked]
    end
  end

  # Two Claude instances whose config directories resolve to the same home share
  # Claude Code's own sessions, so a run moved between them resumes the native
  # thread the other instance started instead of starting a new conversation: the
  # other instance's provider thread, whose native thread and plugin shape it carries.
  # Not one from before a fresh session the thread started since.
  defp carried(state, "claudeAgent", instance, cwd, ordinal) do
    home = HalC2.Claude.Provider.config_dir(instance, cwd)

    state
    |> StreamState.list("provider-thread")
    |> Enum.find_value(fn other ->
      if other["nativeThreadRef"] != nil and not Handoff.before_fresh?(state, other, ordinal) and
           (other["driver"] || driver_for(other["providerInstanceId"] || "claudeAgent")) ==
             "claudeAgent" and
           (other["providerInstanceId"] || "claudeAgent") != instance and
           HalC2.Claude.Provider.config_dir(other["providerInstanceId"] || "claudeAgent", cwd) ==
             home,
         do: other
    end)
  end

  defp carried(_state, _driver, _instance, _cwd, _ordinal), do: nil

  # Points the relocated runs, their attempts and their provider turns at their new
  # provider threads; nodes and turn items stay as they were (`relocated/4`).
  defp references(state, runs) do
    attempts =
      for {id, attempt} <- StreamState.get(state, "run-attempt"),
          to = runs[attempt["runId"]],
          into: %{},
          do: {id, to}

    turns =
      for {id, turn} <- StreamState.get(state, "provider-turn"),
          to = attempts[turn["runAttemptId"]],
          do: {id, to}

    for {kind, refs} <- [{"run", runs}, {"run-attempt", attempts}, {"provider-turn", turns}],
        {id, to} <- refs,
        change = upsert(state, kind, id, &Map.put(&1, "providerThreadId", to)),
        do: change
  end

  # `state` with `changes` made, for what is decided after them in the same commit.
  # Every change replays at `state.seq`: safe only while
  # `StreamState.apply_event/2` neither dedupes nor orders by seq and the
  # result's `created`/`changed` stamps go unread before commit.
  defp applied(state, changes), do: StreamState.with_changes(state, changes)

  # Starts a run for a message: a new one, or a queued run (with its stored message
  # as `command`), which keeps its ids and takes the next ordinal (`start_ordinal/3`).
  defp new_run(state, thread, runs, command, queued \\ nil) do
    at = Entities.now()
    thread_id = thread["id"]
    {ordinal, renumbered} = start_ordinal(state, runs, queued)

    # A queued message the user picked nothing for, or whose pick gave way, runs on the
    # thread's choice.
    named =
      if(queued && queued["selectionPicked"] == false, do: thread["modelSelection"]) ||
        (queued && queued["modelSelection"]) || command["modelSelection"] ||
        thread["modelSelection"]

    # The MC's own message to the agent (a delegated result, a pull request wake) names
    # no model: queued, it runs on the thread's selection when it starts, not the one
    # the thread had when it queued, since the agent may have switched since (#1048).
    # A provider's wake (`HalC2.Orchestration.Wake`) stays on the provider that woke.
    selection =
      if queued && agent_message?(command) && command["createdBy"] == "system",
        do: thread["modelSelection"] || named,
        else: named

    instance = selection["instanceId"] || thread["providerInstanceId"] || "codex"
    driver = driver_for(instance)
    provider_thread_id = Entities.provider_thread_id(instance, thread_id)
    session_id = Entities.provider_session_id(instance, thread_id)
    cwd = run_cwd(thread)
    launched = launched(thread, cwd, selection)

    message_id =
      (queued && queued["userMessageId"]) || command["messageId"] || Entities.new_id("message")

    ids = %{
      driver: driver,
      instance: instance,
      thread: thread_id,
      run: (queued && queued["id"]) || Entities.new_id("run"),
      attempt: Entities.new_id("run-attempt"),
      root_node: Entities.new_id("node"),
      provider_thread: provider_thread_id,
      message: message_id
    }

    # Everything below, the handoff's plan included, sees the thread brought up to date.
    legacy_changes = relocated(state, driver, thread_id, at)
    state = applied(state, legacy_changes)
    provider_thread = StreamState.get(state, "provider-thread")[provider_thread_id]

    # The default instance's id still holds another instance's session (see
    # `relocated/4`): the run takes it over and starts its own.
    foreign =
      provider_thread != nil and
        (provider_thread["providerInstanceId"] || driver) != instance

    provider_thread = if foreign, do: nil, else: provider_thread

    # A first run on an instance that shares another's Claude home continues that
    # instance's conversation (see `carried/5`).
    carried = if provider_thread == nil, do: carried(state, driver, instance, cwd, ordinal)
    scope_id = HalC2.Checkpoint.scope_id(thread_id)

    # One root checkpoint scope per thread; it follows the latest run.
    scope_change =
      if StreamState.get(state, "checkpoint-scope")[scope_id] do
        upsert(
          state,
          "checkpoint-scope",
          scope_id,
          &Map.merge(&1, %{"runId" => ids.run, "nodeId" => ids.root_node, "cwd" => cwd})
        )
      else
        create(
          "checkpoint-scope",
          scope_id,
          HalC2.Checkpoint.scope(thread_id, ids.run, ids.root_node, provider_thread_id, cwd, at)
        )
      end

    carried_ref = carried && carried["nativeThreadRef"]

    planned_thread =
      provider_thread ||
        if(carried_ref, do: %{"nativeThreadRef" => carried_ref})

    text = command["text"] || ""
    # A bare `/compact` or `/logout`, however it is spaced or cased, reaches the
    # provider as the command it runs.
    provider_text =
      maintenance(command) ||
        HalC2.ComposerContext.for_provider(text, command["context"], command["attachments"] || [])

    attachments = provider_attachments(command["attachments"])
    # A wake sends the provider nothing (see `wake` below), and `/compact` or `/logout`
    # (or, on an ACP agent, any slash command) is a command the provider runs on its
    # conversation, not words for it: history put before one would hide the command. So neither hands anything over or is refused
    # anything: what the provider missed is still to be sent, by the next run that
    # sends it something, and the conversation goes on where the provider took it.
    # A command that creates its provider thread opens a conversation that holds none of
    # the thread, which the new provider thread says (`lastRunOrdinal` 0) so the next
    # run hands it all over. One whose provider thread lost its conversation would open
    # one that holds none of that provider thread's own runs, which no later handoff
    # sends: that run is handed the thread, command or not.
    wake? = command["providerWake"] == true

    # A command sent with attachments is an ordinary message. A fork's first command
    # has the history it inherited to run on, which only the handoff settles: it is
    # not quiet either (upstream #24172). Nor is one sent as a fresh session, or one whose
    # conversation is from before one: it opens a new conversation.
    quiet? =
      wake? or
        (provider_command?(provider_text, instance) and attachments == [] and
           not sent_fresh?(command) and not pending_fork?(state) and
           not Handoff.before_fresh?(state, provider_thread, ordinal) and
           (get_in(provider_thread, ["nativeThreadRef", "nativeId"]) != nil or
              (provider_thread == nil and not foreign)))

    asked_again =
      Handoff.asked_again(state, command["restartContinuationRetryOfRunId"], ids.run)

    # A quiet run still starts the runtime its provider shares with others.
    left_busy = if quiet?, do: HalC2.Orchestration.Handoff.left_busy(state, ids)

    handoff =
      if quiet?,
        do: %{
          fork: nil,
          # A conversation the runtime finds gone leaves nothing to run the command on,
          # and the new one is handed the thread (`Handoff.fresh_start/2`).
          fallback: %{thread: ids.thread, ordinal: ordinal, merged: nil, moved: nil, restart: nil},
          context: nil,
          new_conversation: false,
          refusal: left_busy,
          hold: left_busy != nil,
          sent_tokens: 0,
          handed_history: false,
          changes: HalC2.Orchestration.Handoff.goes_on(state, provider_thread)
        },
        else:
          handoff_plan(command).(
            StreamState.with_changes(state, asked_again),
            planned_thread,
            ids,
            ordinal,
            at,
            %{
              text: provider_text,
              attachments: attachments,
              model: selection["model"],
              window: HalC2.Acp.context_window(selection),
              scheduled?: command["scheduledTaskId"] != nil
            }
          )

    # A queued message for an instance that cannot be handed the conversation fails
    # as it starts, and the thread stays where it is (`handoff_refusal/3`).
    unhanded = if queued, do: unhanded(state, thread, instance)

    handoff =
      if unhanded,
        do: %{handoff | context: nil, new_conversation: false, refusal: unhanded, hold: false},
        else: handoff

    # A wake is the provider's own turn, in the process that runs.
    restart_busy =
      unless wake? or handoff.refusal, do: Handoff.restart_busy(state, ids, launched)

    handoff =
      if restart_busy, do: %{handoff | refusal: restart_busy, hold: true}, else: handoff

    # Its earlier runs' native turns are in the native thread it no longer has
    # (`HalC2.Orchestration.Fork`), and what that thread's session could do is not
    # known of the new one until it opens. The conversation it carries on keeps the
    # shape plugins gave it (`HalC2.Orchestration.RunShape`). So with a new
    # conversation the plan starts in its place: how full the old one was says nothing
    # of it, nor does the goal the old one worked on (Claude's or Codex's), which the
    # new one does not hold.
    replaced = %{
      "nativeThreadRef" => nil,
      "canSwitchModel" => nil,
      "nativeSinceRunOrdinal" => ordinal,
      "contextUsage" => nil,
      "goal" => nil
    }

    # A run that hands over history marks it unconfirmed until the provider answers
    # the run (`HalC2.Orchestration.TurnWriter`): while it is, the next run hands it
    # over again, in a new conversation, or into this one what came after the run
    # through which it is known to hold the thread (`unconfirmedSince`). A wake's
    # answer, or a command's, says nothing of whether the history reached the provider.
    marked = fn record ->
      cond do
        quiet? ->
          record

        handoff.context && !handoff.refusal ->
          Map.merge(record, %{
            "unconfirmedRunId" => ids.run,
            "unconfirmedSince" => handoff.unconfirmed_since
          })

        true ->
          Map.drop(record, ["unconfirmedRunId", "unconfirmedSince"])
      end
    end

    untouched? =
      handoff.refusal != nil or provider_unavailable(thread["projectId"], instance) != nil

    # The thread goes on from a run that starts a fresh session, which the run says: what
    # clients draw the divide by, and later handoffs reach back to (`Handoff.fresh_session/6`).
    fresh? = handoff[:fresh_session] == true and not untouched?

    # What another instance's conversation leaves the run that goes on in it.
    continued = if handoff.new_conversation, do: %{}, else: carried || %{}

    # What the provider's process runs with from this run on. A refused run reaches no
    # process, and a wake is a turn of the one that already runs.
    runs_with = if(untouched? or wake?, do: %{}, else: %{"launched" => launched})

    # An imported thread has a provider thread (its native session) but no session yet.
    fresh_session =
      session_id
      |> Entities.provider_session(cwd, selection["model"], at, driver, instance)
      |> Map.merge(runs_with)

    # A session made by an older server takes on what this one can do, and the
    # instance that now runs it. One another instance had under the default id is that
    # instance's (its model, its last error): the run taking the id over replaces it.
    session_change =
      cond do
        foreign ->
          upsert(state, "provider-session", session_id, fn _ -> fresh_session end)

        StreamState.get(state, "provider-session")[session_id] ->
          upsert(
            state,
            "provider-session",
            session_id,
            # A session stopped while idle is ready again.
            &(&1
              |> Map.merge(%{
                "capabilities" => fresh_session["capabilities"],
                "status" => "ready",
                "stopReason" => nil,
                "cwd" => cwd,
                "providerInstanceId" => instance
              })
              |> Map.merge(runs_with))
          )

        true ->
          create("provider-session", session_id, fresh_session)
      end

    taken_over =
      if foreign,
        do:
          %{
            "providerInstanceId" => instance,
            "nativeThreadRef" => nil,
            "canSwitchModel" => nil,
            "nativeSinceRunOrdinal" => ordinal
          }
          |> Map.merge(Map.take(continued, ["pluginShape"])),
        else: %{}

    provider_changes =
      cond do
        # A refused run leaves the provider thread as it was, or still to be made:
        # nothing reached it. So does one whose provider is turned off or whose plugin
        # is gone, which fails as it starts (`provider_unavailable/2`).
        untouched? ->
          [session_change]

        provider_thread || foreign ->
          [
            session_change,
            upsert(
              state,
              "provider-thread",
              provider_thread_id,
              # A rolled-back head is where this run resumes the conversation.
              # The runs it missed are those after the last it was sent.
              &(&1
                |> Map.merge(%{
                  "providerSessionId" => session_id,
                  "nativeConversationHeadRef" => nil
                })
                |> Map.merge(if(quiet?, do: %{}, else: %{"lastRunOrdinal" => ordinal}))
                |> Map.drop(if(foreign, do: ["carriedSession", "pluginShape"], else: []))
                |> Map.merge(taken_over)
                |> Map.merge(if(handoff.new_conversation or fresh?, do: replaced, else: %{}))
                |> marked.())
            )
          ]

        true ->
          [
            session_change,
            create(
              "provider-thread",
              provider_thread_id,
              Entities.provider_thread(
                provider_thread_id,
                thread_id,
                session_id,
                ordinal,
                at,
                driver,
                instance
              )
              |> Map.merge(if(quiet?, do: %{"lastRunOrdinal" => 0}, else: %{}))
              |> Map.merge(Map.take(continued, ["nativeThreadRef", "pluginShape"]))
              |> Map.merge(if(handoff.new_conversation, do: replaced, else: %{}))
              |> marked.()
            )
          ]
      end

    # A run on another provider takes the thread over, as `provider.switch` would: a
    # client's switch can be missing or stale when it sent behind sends still in flight.
    # A message the MC sends for the agent is no choice of provider: a provider's wake
    # finishes that provider's background work and leaves a switch away from it
    # standing (#1048).
    # What the user picked for this message is the thread's choice from now on, so the
    # composer shows what ran: its model, on the same account too. One refused for work
    # still running in the background changes nothing: the thread stays where it is.
    picked? =
      if queued,
        do: queued["selectionPicked"] == true,
        else: is_map(command["modelSelection"])

    switch_change =
      if not agent_message?(command) and unhanded == nil and not handoff.hold and
           (instance != message_instance(thread, %{}) or
              (picked? and not Selection.same_selection?(selection, thread["modelSelection"]))),
         do:
           upsert(
             state,
             "thread",
             thread_id,
             &Map.merge(
               &1,
               thread_fields("provider.switch", %{"modelSelection" => selection}, &1, at)
             )
           )

    # What the run sends, which the provider's conversation holds until it reports
    # its usage (`HalC2.Orchestration.Handoff.room/3`). A refused run sends nothing, and
    # no handoff tells of it, but for one refused for the work its own provider thread
    # still runs: the conversation is the one the user goes on in, which takes that
    # message with the next (`Handoff.delta/6`).
    sent_tokens =
      cond do
        restart_busy -> %{"sentTokens" => 0}
        handoff.refusal -> %{"refused" => true}
        fresh? -> %{"sentTokens" => handoff.sent_tokens, "freshSession" => true}
        true -> %{"sentTokens" => handoff.sent_tokens}
      end

    # Whatever run this is, it ends the wait to continue again (`ContinuationRetry`): a
    # rollback of it must not bring the wait back.
    retry_change = upsert(state, "thread", thread_id, &Map.delete(&1, "continuationRetry"))

    changes =
      (legacy_changes ++
         provider_changes ++ asked_again ++ [scope_change, switch_change, retry_change])
      |> Enum.reject(&is_nil/1)
      |> Kernel.++(renumbered)
      |> Kernel.++(
        [
          if(queued,
            do:
              upsert(
                state,
                "run",
                ids.run,
                # Started, so no longer held, whatever path brought it here:
                # `Shell.held_never_started?/1` reads a started-then-cancelled
                # run's stale hold as never-started.
                &Map.merge(
                  &1,
                  Entities.run(ids, ordinal, selection, at)
                  |> Map.drop(["requestedAt"])
                  |> Map.put("queueHeld", false)
                  |> Map.merge(sent_tokens)
                  |> Map.merge(begun_in(queued, thread))
                )
              ),
            else:
              create(
                "run",
                ids.run,
                Entities.run(ids, ordinal, selection, at)
                |> Map.merge(sent_tokens)
                |> Map.merge(begun_in(sent_in(command), thread))
              )
          ),
          create("run-attempt", ids.attempt, Entities.attempt(ids)),
          create(
            "node",
            ids.root_node,
            Entities.node(ids, ids.root_node, "root_turn", "pending", at, %{
              "checkpointScopeId" => scope_id
            })
          ),
          unless(queued,
            do:
              create(
                "message",
                message_id,
                Entities.message(ids, message_id, "user", text, false, at, %{
                  "attachments" => command["attachments"] || [],
                  "createdBy" => command["createdBy"] || "user",
                  "creationSource" => command["creationSource"] || "web"
                })
                |> with_message_fields(command)
              )
          ),
          create(
            "turn-item",
            "turn-item:user:#{message_id}",
            message_item(
              ids,
              message_id,
              # A prepared run's message was shown while its workspace was prepared.
              (StreamState.get(state, "turn-item")["turn-item:user:#{message_id}"] || %{})[
                "ordinal"
              ] || next_ordinal(state),
              at,
              command,
              if(queued && queued["status"] == "queued", do: "queued_turn", else: "turn_start")
            )
          )
        ]
        |> Enum.reject(&is_nil/1)
      )

    turn = %{
      ids: ids,
      # A run that left the queue (`start_failure/3`).
      queued: queued != nil,
      # A bare `/compact` on a provider that cannot compact or with nothing to compact,
      # or a goal command the provider cannot run, fails before the provider starts
      # (`begin_turn_now/2`).
      command_refusal:
        compact_unsupported(command, driver) ||
          compact_refusal(state, ordinal, command, provider_thread, handoff) ||
          goal_refusal(command, driver),
      # A bare `/logout`: the instance it signs out, if the MC does that itself
      # (`begin_turn_now/2`).
      sign_out: sign_out_instance(state, ordinal, command, instance),
      # The thread's agent runs in its OpenShell review sandbox, never on this machine
      # (`HalC2.OpenShell.Review`): what the runtimes and `begin_turn_now/2` read.
      sandbox:
        get_in(thread, ["plugin", "sandboxed"]) == true and
          get_in(thread, ["plugin", "sandboxBackend"]) != "agent",
      # The thread's agent runs in a hardened AgentSandbox review (`HalC2.ReviewSandbox`):
      # `contain/1` attaches the spec and fails closed if the lease is gone.
      review_sandbox:
        get_in(thread, ["plugin", "sandboxed"]) == true and
          get_in(thread, ["plugin", "sandboxBackend"]) == "agent",
      # A side chat's checkpoints hold no files (`TurnWriter`).
      side_chat: SideChat.side_chat?(thread),
      run_ordinal: ordinal,
      started_ms: System.system_time(:millisecond),
      text: provider_text,
      # The user's message alone, for the plugins that shape a new conversation
      # (`HalC2.Orchestration.RunShape`).
      message: provider_text,
      # The message as the user wrote it: what a provider's own command (Codex's
      # `/goal`, `HalC2.Codex.Goals`) is read from.
      user_text: text,
      # What a new provider conversation gets when the one to resume is gone
      # (`HalC2.Orchestration.Handoff.opened/2`).
      fresh: handoff.fallback && Map.put(handoff.fallback, :text, provider_text),
      # A fork's first run continues the source's native thread from the fork point.
      fork: handoff.fork,
      cwd: cwd,
      scope_id: scope_id,
      # Whose project settings the session's launch reads (`HalC2.ProjectEnvironment`).
      project_id: thread["projectId"],
      model: selection["model"],
      # The model options picked in the composer: option id -> value.
      options:
        for(
          %{"id" => id, "value" => value} <- List.wrap((selection || %{})["options"]),
          into: %{},
          do: {id, value}
        ),
      runtime_mode: thread["runtimeMode"] || "full-access",
      # How assistant text is written as it streams (`TurnWriter.flush/2`).
      streaming_mode:
        HalC2.Settings.for_project(thread["projectId"])["responseStreamingMode"] || "paragraph",
      interaction_mode:
        Entities.in_run(thread, queued || sent_in(command))["interactionMode"] || "default",
      attachments: attachments,
      # A Resume of a turn the provider took (`Handoff.bare_resume?/1`).
      resume: goes_on?(command),
      # A turn the provider started by itself, whose output its runtime already has
      # (a Claude wake, `HalC2.Claude.ThreadRuntime`): the message is not sent to it.
      wake: wake?,
      # A run confined to reading the workspace, which providers that can
      # confine a run (Claude's `--tools`) honour.
      read_only: command["readOnly"] == true,
      native_thread_id:
        unless(handoff.new_conversation,
          do: get_in(planned_thread || %{}, ["nativeThreadRef", "nativeId"])
        ),
      # Where that native thread was started, which an agent whose sessions are kept by
      # working directory (Cursor) resumes it from after the thread moved into a worktree.
      session_cwd:
        unless(handoff.new_conversation,
          do: get_in(planned_thread || %{}, ["nativeMetadata", "sessionCwd"])
        ),
      # The decide supplied that native thread itself, carried from another
      # instance on a foreign takeover, and stored none on the provider
      # thread (`refresh_provider_thread/2`).
      native_carried: foreign and carried_ref != nil and not handoff.new_conversation,
      head:
        unless(handoff.new_conversation,
          do: get_in(planned_thread || %{}, ["nativeConversationHeadRef", "nativeId"])
        ),
      # The last run the provider thread saw before this one, which a run the provider
      # never got the prompt of puts back (`HalC2.Claude.ThreadRuntime`): none for a run
      # that opens a conversation, which may be open by then and holds nothing yet.
      seen_run_ordinal:
        if(
          handoff.new_conversation or
            (handoff.fork == nil and
               get_in(planned_thread || %{}, ["nativeThreadRef", "nativeId"]) == nil),
          do: 0,
          else: (provider_thread || %{})["lastRunOrdinal"]
        ),
      # And the handoff it found unconfirmed, which this run's own mark replaced.
      seen_mark: Map.take(provider_thread || %{}, ["unconfirmedRunId", "unconfirmedSince"]),
      # The provider's live session leaves the conversation it holds for a new one
      # (`start_turn_now/2`).
      new_conversation: handoff.new_conversation,
      # Whether its conversation is handed the thread's earlier one
      # (`HalC2.Orchestration.TurnWriter.observe_started/1`).
      handed_history: handoff.handed_history,
      # Why the run fails before it reaches the provider (`begin_turn_now/2`), and
      # whether, queued, it holds the queue instead (`Handoff.plan/6`).
      refusal: handoff.refusal,
      hold: handoff.hold
    }

    turn = HalC2.Orchestration.Handoff.ahead(turn, handoff.context)

    # A refused run, or one with its provider gone, consumes nothing it would have
    # handed over.
    {changes ++ if(untouched?, do: [], else: handoff.changes), {:ok, turn}}
  end

  # Runs are numbered in the order they leave the queue, which is what checkpoints (ref
  # `ordinal - 1` is a run's baseline), handoff deltas and windows count by: a run
  # takes the ordinal after every run that left the queue, and the runs still waiting
  # (a held queue a newer message passed, say) move up behind it in queue order.
  # Without a hold nothing moves: the queue's first run already has the next ordinal.
  # A run cancelled while queued left it too, so it keeps its number, and the run after
  # it has no checkpoint at `ordinal - 1` to start from. Dense numbering is a
  # conscious cost: every pass over a waiting queue of N renumbers all N (each
  # shifted ordinal is a real diff, so the unchanged-diff filter does not help),
  # which is fine for realistic queue sizes; numbering waiting runs with
  # headroom would trade that for gaps in queued ordinals.
  defp start_ordinal(state, runs, run) do
    own = run && run["id"]

    {waiting, left} =
      runs |> Enum.reject(&(&1["id"] == own)) |> Enum.split_with(&(&1["status"] == "queued"))

    ordinal = Enum.max(Enum.map(left, &(&1["ordinal"] || 0)), fn -> 0 end) + 1

    renumbered =
      for {queued, next} <-
            waiting
            |> Enum.sort_by(&{&1["queuePosition"] || 0, &1["ordinal"] || 0})
            |> Enum.with_index(ordinal + 1),
          change = upsert(state, "run", queued["id"], &Map.put(&1, "ordinal", next)),
          do: change

    {ordinal, renumbered}
  end

  defp delivered?(thread_id, message_id) when is_binary(message_id),
    do: StreamState.fetch(HalC2.Streams.state(thread_id), "message", message_id) != nil

  defp delivered?(_thread_id, _message_id), do: false

  # A message can implement only a proposed plan that is still active, in a thread of
  # its own project: this thread's own or another's ("Implement in a new thread").
  # Checking the plan and completing it is one step on the plan's thread, taken before
  # the message is sent, so two devices pressing "implement" start one run, not two.
  # The message starting, queueing or steering a run all count. The plan records the
  # message that claimed it, so a resend of that message, after a crash between the
  # claim and the send or while the first send is still on its way, sends it.
  defp claim_plan(thread_id, message_id, %{"threadId" => plan_thread, "planId" => plan_id})
       when is_binary(plan_thread) do
    project = fn state, id -> (StreamState.fetch(state, "thread", id) || %{})["projectId"] end
    project_id = project.(HalC2.Streams.state(thread_id), thread_id)

    HalC2.Streams.transact(plan_thread, :thread, fn state ->
      case StreamState.fetch(state, "plan", plan_id) do
        %{"kind" => "proposed_plan"} = plan ->
          cond do
            plan_thread != thread_id and project.(state, plan_thread) != project_id ->
              {[],
               {:error,
                "Proposed plan '#{plan_id}' belongs to thread '#{plan_thread}' in a different project."}}

            plan["status"] == "completed" and is_binary(message_id) and
                plan["implementedByMessageId"] == message_id ->
              {[], :ok}

            plan["status"] != "active" ->
              {[], {:error, "Proposed plan #{plan_id} is not active."}}

            true ->
              # The contract's implementedByMessageId is optional, never null.
              by =
                if is_binary(message_id), do: %{"implementedByMessageId" => message_id}, else: %{}

              claimed = &(&1 |> Map.put("status", "completed") |> Map.merge(by))

              {[upsert(state, "plan", plan_id, claimed)], :ok}
          end

        _ ->
          {[], {:error, "Proposed plan '#{plan_id}' does not exist on thread '#{plan_thread}'."}}
      end
    end)
  end

  defp claim_plan(_thread_id, _message_id, _ref), do: :ok

  # A message that was not sent gives back the plan it claimed.
  defp reopen_plan(message_id, %{"threadId" => plan_thread, "planId" => plan_id})
       when is_binary(plan_thread) do
    reopened = &(&1 |> Map.put("status", "active") |> Map.delete("implementedByMessageId"))

    HalC2.Streams.transact(plan_thread, :thread, fn state ->
      case StreamState.fetch(state, "plan", plan_id) do
        %{"status" => "completed"} = plan ->
          # A message without an id leaves no claimer behind.
          if plan["implementedByMessageId"] == message_id,
            do: {[upsert(state, "plan", plan_id, reopened)], :ok},
            else: {[], :ok}

        _ ->
          {[], :ok}
      end
    end)
  end

  defp reopen_plan(_message_id, _ref), do: :ok

  @doc "The next free turn-item ordinal in a thread."
  def next_ordinal(state) do
    hot = StreamState.get(state, "turn-item")

    # Older runs' items have lower ordinals than those in memory, unless memory has none
    # (the newest runs rolled back, say).
    items =
      if hot == %{} and state.floor != nil,
        do: StreamState.all(state, "turn-item"),
        else: Map.values(hot)

    items |> Enum.map(& &1["ordinal"]) |> Enum.max(fn -> -1 end) |> Kernel.+(1)
  end

  # The changes recording a provider's own diff for a turn, or the refusal
  # when its placeholder would replace a captured checkpoint (the
  # `thread.turn.diff.complete` clause of `dispatch/1`).
  defp turn_diff_complete(state, thread_id, command) do
    run = StreamState.get(state, "run")[command["turnId"]]

    existing =
      run &&
        Enum.find(StreamState.list(state, "checkpoint"), &(&1["runId"] == run["id"]))

    cond do
      StreamState.get(state, "thread")[thread_id] == nil ->
        {:error, "Thread #{thread_id} was not found."}

      run == nil ->
        {:error, "turn #{command["turnId"]} was not found"}

      # The ref of a ready checkpoint is later spliced into git arguments, so
      # only checkpoint refs are accepted for one. A placeholder's provider
      # ref never reaches git (every use requires a ready checkpoint), but
      # must not look like a git option either.
      not checkpoint_ref?(command["checkpointRef"], command["status"]) ->
        {:error,
         "checkpoint ref #{command["checkpointRef"]} is not under refs/hal-c2/ or refs/t3/"}

      existing != nil and existing["status"] != "missing" ->
        {:error, "turn #{command["turnId"]} already has a captured checkpoint"}

      true ->
        scope_id = HalC2.Checkpoint.scope_id(thread_id)
        ordinal = run["ordinal"]

        checkpoint = %{
          "id" => HalC2.Checkpoint.checkpoint_id(scope_id, ordinal),
          "threadId" => thread_id,
          "scopeId" => scope_id,
          "runId" => run["id"],
          "nodeId" => run["rootNodeId"],
          "parentCheckpointId" =>
            if(ordinal > 0, do: HalC2.Checkpoint.checkpoint_id(scope_id, ordinal - 1)),
          "ordinalWithinScope" => ordinal,
          "appRunOrdinal" => ordinal,
          "ref" => command["checkpointRef"],
          "status" => command["status"],
          "files" => command["files"] || [],
          "capturedAt" => command["completedAt"] || Entities.now()
        }

        changes = [
          create("checkpoint", checkpoint["id"], checkpoint),
          upsert(state, "run", run["id"], &Map.put(&1, "checkpointId", checkpoint["id"]))
        ]

        {:ok, Enum.filter(changes, &is_tuple/1)}
    end
  end

  defp checkpoint_ref?("refs/hal-c2/" <> _rest, _status), do: true
  defp checkpoint_ref?("refs/t3/" <> _rest, _status), do: true

  defp checkpoint_ref?(ref, "missing") when is_binary(ref),
    do: not String.starts_with?(ref, "-")

  defp checkpoint_ref?(_ref, _status), do: false

  @doc "A change creating `entity`."
  def create(kind, id, entity), do: {kind, id, Patch.diff(nil, recorded(kind, entity, nil))}

  @doc "A change updating an existing entity with `fun`, or `nil` when nothing changes."
  def upsert(state, kind, id, fun) do
    current = StreamState.fetch(state, kind, id)

    # `fun` returning nil leaves the entity as it is, a missing one included.
    with %{} = next <- fun.(current),
         %{} = patch <- Patch.diff(current, recorded(kind, next, current)) do
      {kind, id, patch}
    else
      _ -> nil
    end
  end

  # No turn item holds a secret the agent handed a tool.
  defp recorded("turn-item", item, current), do: HalC2.SecretInput.hide(item, current)
  defp recorded(_kind, entity, _current), do: entity

  defp project_root(project_id), do: project_row(project_id)["workspaceRoot"]

  defp project_row(nil), do: nil

  defp project_row(project_id) do
    case HalC2.Shell.row(node(), project_id) do
      {"project", row} -> row
      _ -> nil
    end
  end
end
