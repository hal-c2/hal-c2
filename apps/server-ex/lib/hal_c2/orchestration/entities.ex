defmodule HalC2.Orchestration.Entities do
  @moduledoc """
  Builders for the v2 entities a turn produces, in the exact JSON shape of the
  contracts in `packages/contracts/src/orchestrationV2.ts`. Clients decode them
  strictly, so every required field is present, `nil` stands for null, and times
  are ISO strings with millisecond precision.
  """

  @codex_capabilities %{
    "sessions" => %{
      "supportsMultipleProviderThreadsPerSession" => true,
      "supportsModelSwitchInSession" => true,
      "supportsProviderSwitchingViaHandoff" => true,
      "supportsRuntimeModeSwitchInSession" => true,
      "pendingRequestsSurviveRestart" => false
    },
    "threads" => %{
      "canCreateEmptyThread" => true,
      "canReadThreadSnapshot" => true,
      "canRollbackThread" => true,
      "canForkThread" => false,
      "canForkFromTurn" => false,
      "canForkFromSubagentThread" => false,
      "exposesNativeThreadId" => true
    },
    "turns" => %{
      "exposesNativeTurnId" => true,
      "emitsTurnStarted" => true,
      "emitsTurnCompleted" => true,
      "supportsInterrupt" => true,
      "supportsActiveSteering" => false,
      "supportsSteeringByInterruptRestart" => false,
      "supportsQueuedMessages" => true,
      "terminalStatusQuality" => "strong"
    },
    "streaming" => %{
      "streamsAssistantText" => true,
      "streamsReasoning" => true,
      "streamsToolOutput" => true,
      "streamsPlanText" => false,
      "emitsMessageCompleted" => true
    },
    "tools" => %{
      "exposesToolItemIds" => true,
      "emitsToolStarted" => true,
      "emitsToolCompleted" => true,
      "emitsToolOutput" => true,
      "supportsMcpTools" => false,
      "supportsDynamicToolCallbacks" => false
    },
    "approvals" => %{
      "supportsCommandApproval" => false,
      "supportsFileReadApproval" => false,
      "supportsFileChangeApproval" => false,
      "supportsApplyPatchApproval" => false,
      "approvalsHaveNativeRequestIds" => true,
      "approvalCallbacksAreLiveOnly" => true,
      "approvalsCanOriginateFromSubagents" => false
    },
    "planning" => %{
      "emitsPlanUpdated" => false,
      "emitsTodoList" => false,
      "emitsProposedPlan" => false,
      "supportsStructuredQuestions" => false,
      "planDeltasHaveItemIds" => false
    },
    "subagents" => %{
      "supportsSubagents" => false,
      "exposesSubagentThreadIds" => false,
      "emitsSubagentLifecycle" => false,
      "canWaitForSubagents" => false,
      "canCloseSubagents" => false,
      "canForkSubagentThread" => false
    },
    "context" => %{
      "acceptsSystemContext" => false,
      "acceptsDeveloperContext" => false,
      "acceptsSyntheticUserContext" => true,
      "canGenerateSummaries" => false,
      "canConsumeHandoffSummaries" => true,
      "supportsDeltaHandoff" => true,
      "supportsFullThreadHandoff" => true,
      "maxRecommendedHandoffChars" => 60_000
    },
    "checkpointing" => %{
      "appCanCheckpointFilesystem" => true,
      "supportsNestedCheckpointScopes" => false,
      "providerCanRollbackConversation" => true,
      "providerRollbackReturnsSnapshot" => false,
      "providerCanReadConversationSnapshot" => false
    },
    "identity" => %{
      "nativeThreadIds" => "strong",
      "nativeTurnIds" => "strong",
      "nativeItemIds" => "strong",
      "nativeRequestIds" => "strong"
    }
  }

  @spec now() :: String.t()
  def now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

  @spec new_id(String.t()) :: String.t()
  def new_id(prefix), do: "#{prefix}:#{HalC2.Environment.uuid4()}"

  def provider_ref(native_id, driver \\ "codex"),
    do: %{"driver" => driver, "nativeId" => native_id, "strength" => "strong"}

  @doc """
  The provider driver and instance of a turn (`ids.driver`, `ids.instance`). Ids that
  name no instance, or a nil one (a provider thread from before threads recorded it),
  are on the driver's default instance.
  """
  def driver(ids), do: Map.get(ids, :driver, "codex")
  def instance(ids), do: Map.get(ids, :instance) || driver(ids)

  @doc """
  A thread's provider thread and session on provider instance `instance`. Each instance
  has its own: another instance of one driver runs in its own home and account, so it
  cannot resume the other's native session. A driver's default instance has the
  driver's id, so its ids are the ones threads made before instances had their own.
  """
  def provider_thread_id(instance, thread_id), do: "provider-thread:#{instance}:#{thread_id}"
  def provider_session_id(instance, thread_id), do: "provider-session:#{instance}:#{thread_id}"

  @doc """
  Whether a built-in driver takes a message mid-turn: Codex (`turn/steer`), Claude (a
  "now" message), OpenCode (another `session/prompt`, which its running loop picks up)
  Pi (a `steer` prompt) and Muse (`turn/steer`). An instance added for an ACP-family
  agent has its own id as its driver and steers as that agent does.
  """
  def steers?(driver),
    do:
      driver in ["codex", "claudeAgent"] or
        (HalC2.Acp.driver(driver) || driver) in ["opencode", "pi", "muse"]

  @doc """
  Whether a built-in driver, at the `version` last seen of it, goes on with a turn it took
  and the user stopped without a new message (Upstream #36526): Claude, whose process
  takes up its saved session where the turn was, and Codex and OpenCode 1, which run their
  session on for a prompt with nothing in it. Codex does since 0.133, and the MC runs no
  turn on one that old (`priv/model-manifest.json`). Nothing shows that OpenCode 2 takes
  one. An OpenCode of no known version counts: its runtime refuses the turn unless it
  proves to be a 1.
  """
  @spec resumes?(String.t(), String.t() | nil) :: boolean
  def resumes?(driver, version) do
    case HalC2.Acp.driver(driver) || driver do
      driver when driver in ~w(claudeAgent codex) -> true
      "opencode" -> HalC2.Acp.OpenCode.major(version) in [nil, 1]
      _ -> false
    end
  end

  @doc """
  The capabilities a session of `driver` declares: what commands on its threads
  may ask of it (`HalC2.Orchestration.CommandPolicy`).

  Codex, Claude and OpenCode fork their own threads; other agents fork through a
  transcript. An ACP agent's driver is its instance's id. A driver that cannot
  take a message into a running turn can still redirect it by interrupting and
  restarting, except Copilot, whose background agents die with its prompt: a message
  waits for the prompt instead. Antigravity keeps no way to rewind its conversation.
  """
  def capabilities(driver) do
    native = driver in ["codex", "claudeAgent"] or HalC2.Acp.driver(driver) == "opencode"
    rewinds = HalC2.Acp.driver(driver) != "antigravity" and driver != "antigravity"

    base =
      @codex_capabilities
      |> put_in(["turns", "supportsActiveSteering"], steers?(driver))
      |> put_in(["turns", "supportsSteeringByInterruptRestart"], not HalC2.Acp.copilot?(driver))
      |> put_in(["threads", "canForkThread"], native)
      |> put_in(["threads", "canForkFromTurn"], native)
      |> put_in(["threads", "canRollbackThread"], rewinds)
      |> put_in(["checkpointing", "providerCanRollbackConversation"], rewinds)

    # A provider plugin offers what it declares.
    case HalC2.Plugins.declared(driver) do
      nil -> base
      provider -> HalC2.Plugins.ProviderAdapter.session_capabilities(base, provider)
    end
  end

  def provider_session(id, cwd, model, at, driver \\ "codex", instance \\ "codex") do
    %{
      "id" => id,
      "driver" => driver,
      "providerInstanceId" => instance,
      "status" => "ready",
      "cwd" => cwd,
      "model" => model,
      "capabilities" => capabilities(driver),
      "createdAt" => at,
      "updatedAt" => at,
      "lastError" => nil
    }
  end

  def provider_thread(
        id,
        thread_id,
        session_id,
        run_ordinal,
        at,
        driver \\ "codex",
        instance \\ "codex"
      ) do
    %{
      "id" => id,
      "driver" => driver,
      "providerInstanceId" => instance,
      "providerSessionId" => session_id,
      "appThreadId" => thread_id,
      "ownerNodeId" => nil,
      "nativeThreadRef" => nil,
      "nativeConversationHeadRef" => nil,
      "status" => "not_loaded",
      "firstRunOrdinal" => run_ordinal,
      "lastRunOrdinal" => run_ordinal,
      "handoffIds" => [],
      "forkedFrom" => nil,
      # Made per instance, so `new_run/5` has nothing to bring up to date.
      "perInstance" => true,
      "createdAt" => at,
      "updatedAt" => at
    }
  end

  @doc """
  `thread` (its entity or sidebar row) with the interaction mode `run` works in: the one
  its message was sent in or, once it began, the thread's as it did. A run still to begin
  whose message named none follows the thread.
  """
  def in_run(thread, run), do: Map.merge(thread, Map.take(run || %{}, ["interactionMode"]))

  @doc """
  `thread` with `fields`. A title or a request for one among them puts the last failed
  request (`titleFailed`) behind it.
  """
  def with_title(thread, fields) do
    settled? = Map.has_key?(fields, "title") or Map.has_key?(fields, "titleRegeneration")
    thread = if settled?, do: Map.delete(thread, "titleFailed"), else: thread
    Map.merge(thread, fields)
  end

  @doc "`run` without a mode of its own: it follows the thread's until it begins (again)."
  def modeless(run), do: Map.drop(run, ["interactionMode", "interactionModeFromThread"])

  def run(ids, ordinal, model_selection, at) do
    %{
      "id" => ids.run,
      "threadId" => ids.thread,
      "ordinal" => ordinal,
      "providerInstanceId" => instance(ids),
      "modelSelection" => model_selection,
      "providerThreadId" => ids.provider_thread,
      "userMessageId" => ids.message,
      "rootNodeId" => ids.root_node,
      "activeAttemptId" => ids.attempt,
      "status" => "starting",
      "queuePosition" => nil,
      "requestedAt" => at,
      "startedAt" => nil,
      "completedAt" => nil,
      "checkpointId" => nil,
      "contextHandoffId" => nil
    }
  end

  def attempt(ids) do
    %{
      "id" => ids.attempt,
      "runId" => ids.run,
      "attemptOrdinal" => 1,
      "rootNodeId" => ids.root_node,
      "providerInstanceId" => instance(ids),
      "providerThreadId" => ids.provider_thread,
      "providerTurnId" => nil,
      "reason" => "initial",
      "status" => "pending",
      "startedAt" => nil,
      "completedAt" => nil
    }
  end

  def node(ids, id, kind, status, at, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "threadId" => ids.thread,
        "runId" => ids.run,
        "parentNodeId" => if(kind == "root_turn", do: nil, else: ids.root_node),
        "rootNodeId" => ids.root_node,
        "kind" => kind,
        "status" => status,
        "countsForRun" => kind == "root_turn",
        "providerThreadId" => ids.provider_thread,
        "providerTurnId" => Map.get(ids, :provider_turn),
        "nativeItemRef" => nil,
        "runtimeRequestId" => nil,
        "checkpointScopeId" => nil,
        "startedAt" => at,
        "completedAt" => nil
      },
      extra
    )
  end

  def provider_turn(ids, native_turn_id, ordinal, at) do
    %{
      "id" => ids.provider_turn,
      "providerThreadId" => ids.provider_thread,
      "nodeId" => ids.root_node,
      "runAttemptId" => ids.attempt,
      "nativeTurnRef" => provider_ref(native_turn_id, driver(ids)),
      "ordinal" => ordinal,
      "status" => "running",
      "startedAt" => at,
      "completedAt" => nil
    }
  end

  def message(ids, id, role, text, streaming, at, extra \\ %{}) do
    Map.merge(
      %{
        "createdBy" => if(role == "user", do: "user", else: "agent"),
        "creationSource" => if(role == "user", do: "web", else: "provider"),
        "id" => id,
        "threadId" => ids.thread,
        "runId" => ids.run,
        "nodeId" => ids.root_node,
        "role" => role,
        "text" => text,
        "attachments" => [],
        "streaming" => streaming,
        "createdAt" => at,
        "updatedAt" => at
      },
      extra
    )
  end

  @doc "A turn item of `type` with the shared base fields and the type's own `fields`."
  def turn_item(ids, id, type, ordinal, status, at, fields) do
    Map.merge(
      %{
        "id" => id,
        "threadId" => ids.thread,
        "runId" => ids.run,
        "nodeId" => Map.get(ids, :node, ids.root_node),
        "providerThreadId" => ids.provider_thread,
        "providerTurnId" => Map.get(ids, :provider_turn),
        "nativeItemRef" => nil,
        "parentItemId" => nil,
        "ordinal" => ordinal,
        "status" => status,
        "title" => nil,
        "startedAt" => at,
        "completedAt" =>
          if(status in ["completed", "failed", "cancelled", "interrupted"], do: at),
        "updatedAt" => at,
        "type" => type
      },
      fields
    )
  end

  @doc "A new app thread (`OrchestrationV2AppThread`)."
  def thread(input, at) do
    id = input["threadId"]

    %{
      "createdBy" => input["createdBy"] || "user",
      "creationSource" => input["creationSource"] || "web",
      "id" => id,
      "projectId" => input["projectId"],
      "title" => input["title"] || "New thread",
      "providerInstanceId" => get_in(input, ["modelSelection", "instanceId"]) || "codex",
      "modelSelection" => input["modelSelection"],
      "runtimeMode" => input["runtimeMode"] || "full-access",
      "interactionMode" => input["interactionMode"] || "default",
      # Moves on with every change to the four fields above (`Orchestration.Selection`).
      "selectionRevision" => 0,
      "branch" => get_in(input, ["workspaceStrategy", "branch"]),
      "worktreePath" => nil,
      "activeProviderThreadId" => nil,
      "lineage" => %{"parentThreadId" => nil, "relationshipToParent" => nil, "rootThreadId" => id},
      "forkedFrom" => nil,
      "createdAt" => at,
      "updatedAt" => at,
      "archivedAt" => nil,
      "settledOverride" => nil,
      "settledAt" => nil,
      "lastVisitedAt" => nil,
      "deletedAt" => nil
    }
  end
end
