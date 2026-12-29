defmodule HalC2.Projection.ShellTest do
  use ExUnit.Case, async: true

  alias HalC2.Projection.Shell
  alias HalC2.StreamState

  @thread %{
    "id" => "thread-1",
    "projectId" => "project-1",
    "title" => "Thread",
    "createdBy" => "user",
    "creationSource" => "web",
    "providerInstanceId" => "codex",
    "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5"},
    "runtimeMode" => "full-access",
    "interactionMode" => "default",
    "branch" => :null,
    "worktreePath" => :null,
    "activeProviderThreadId" => :null,
    "lineage" => %{
      "parentThreadId" => :null,
      "relationshipToParent" => :null,
      "rootThreadId" => "thread-1"
    },
    "forkedFrom" => :null,
    "createdAt" => "2026-09-01T10:00:00.000Z",
    "updatedAt" => "2026-09-01T10:00:00.000Z",
    "archivedAt" => :null,
    "deletedAt" => :null
  }

  # Folds `{kind, entity}` pairs in order, one event each, one second apart.
  defp state(entities) do
    entities
    |> Enum.with_index(1)
    |> Enum.reduce(StreamState.new(), fn {{kind, entity}, seq}, state ->
      StreamState.apply_event(state, %{
        seq: seq,
        kind: kind,
        entity: entity["id"],
        patch: %{"s" => entity},
        at: 1_788_256_800_000 + seq * 1000
      })
    end)
  end

  defp run(id, ordinal, status, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "threadId" => "thread-1",
        "ordinal" => ordinal,
        "status" => status,
        "rootNodeId" => "node-#{id}",
        "requestedAt" => "2026-09-01T10:0#{ordinal}:00.000Z",
        "startedAt" => :null,
        "completedAt" => :null
      },
      extra
    )
  end

  defp item(id, run_id, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "threadId" => "thread-1",
        "runId" => run_id,
        "nodeId" => :null,
        "type" => "assistant_message",
        "status" => "completed",
        "ordinal" => 0,
        "updatedAt" => "2026-09-01T10:00:00.000Z"
      },
      extra
    )
  end

  test "a new thread is idle, with null defaults and legacy fields normalized" do
    legacy_selection = %{"provider" => "claude", "model" => "opus"}

    shell =
      Shell.thread_shell(state([{"thread", %{@thread | "modelSelection" => legacy_selection}}]))

    assert %{
             "status" => "idle",
             "latestRunId" => nil,
             "activeRunId" => nil,
             "activityRunStatus" => nil,
             "pendingRuntimeRequest" => nil,
             "lastError" => nil,
             "lastErrorClass" => nil,
             "lastVisitedAt" => nil,
             "settledOverride" => nil,
             "pullRequests" => [],
             "pendingBackgroundTasks" => [],
             "runningBackgroundTasks" => [],
             "providerInstanceHistory" => [],
             "itemCount" => 0,
             "modelSelection" => %{"instanceId" => "claude", "model" => "opus"},
             "lineage" => %{"parentThreadId" => nil},
             "updatedAt" => "2026-09-01T10:00:01.000Z"
           } = shell

    # Optional fields the thread never had are omitted, not null.
    refute Map.has_key?(shell, "historyOrigin")
    refute Map.has_key?(shell, "linkedPullRequest")
  end

  test "the latest message the user typed passes over wakes, agents and schedules" do
    message = fn id, at, extra ->
      Map.merge(
        %{
          "id" => id,
          "threadId" => "thread-1",
          "role" => "user",
          "text" => id,
          "createdAt" => at,
          "updatedAt" => at
        },
        extra
      )
    end

    shell =
      Shell.thread_shell(
        state([
          {"thread", @thread},
          {"message",
           message.("typed", "2026-09-01T10:01:00.000Z", %{"senderThreadId" => :null})},
          {"message", message.("wake", "2026-09-01T10:02:00.000Z", %{"providerWake" => %{}})},
          {"message",
           message.("agent", "2026-09-01T10:03:00.000Z", %{"senderThreadId" => "t-2"})},
          {"message",
           message.("schedule", "2026-09-01T10:04:00.000Z", %{"scheduledTaskId" => "s-1"})}
        ])
      )

    assert shell["latestUserAuthoredMessageAt"] == "2026-09-01T10:01:00.000Z"
    assert shell["latestUserMessageAt"] == "2026-09-01T10:04:00.000Z"
    assert Shell.thread_shell(state([{"thread", @thread}]))["latestUserAuthoredMessageAt"] == nil
  end

  test "the row says what started the latest run, unless the user did" do
    notification = fn kind -> %{"notification" => %{"source" => %{"kind" => kind}}} end

    woken = fn id, fields ->
      message =
        Map.merge(
          %{"id" => id, "threadId" => "thread-1", "role" => "user", "text" => "go"},
          fields
        )

      row =
        Shell.thread_shell(
          state([
            {"thread", @thread},
            {"message", message},
            {"run", run("run-1", 1, "running", %{"userMessageId" => id})}
          ])
        )

      Map.take(row, ["latestRunAutomatic", "latestRunWokenBy"])
    end

    for kind <- ~w(monitor background_command background_task delegated_task pull_request) do
      assert woken.("m", notification.(kind)) ==
               %{"latestRunAutomatic" => true, "latestRunWokenBy" => kind}
    end

    assert woken.("m", %{"delegatedCompletion" => %{"taskId" => "task"}}) ==
             %{"latestRunAutomatic" => true, "latestRunWokenBy" => "delegated_task"}

    # A continuation's notification says `background_task`; its id tells it apart.
    assert woken.("message:restart-continuation:run-0", notification.("background_task")) ==
             %{"latestRunAutomatic" => true, "latestRunWokenBy" => "restart"}

    # These two never counted as automatic, and clients that go by the flag see no change.
    assert woken.("m", %{"scheduledTaskId" => "s-1"}) == %{"latestRunWokenBy" => "scheduled_task"}

    assert woken.("m", %{"usageLimitContinuationOfRunId" => "run-0"}) ==
             %{"latestRunWokenBy" => "usage_limit"}

    assert woken.("m", %{}) == %{}
    assert woken.("m", %{"notification" => :null, "scheduledTaskId" => :null}) == %{}

    # Resume is the user's, a scheduled task's run they resume included.
    resumed = Map.put(notification.("system"), "resumedRunId", "run-0")
    assert woken.("m", resumed) == %{"latestRunAutomatic" => true}

    assert woken.("m", Map.put(resumed, "scheduledTaskId", "s-1")) ==
             %{"latestRunAutomatic" => true}

    # A damaged row can leave an id that is not text; the row is still made.
    assert woken.(3, notification.("monitor")) ==
             %{"latestRunAutomatic" => true, "latestRunWokenBy" => "monitor"}
  end

  test "the activity run is the newest active one, and waiting counts only as activity" do
    shell =
      Shell.thread_shell(
        state([
          {"thread", @thread},
          {"run", run("run-1", 1, "running", %{"startedAt" => "2026-09-01T10:01:30.000Z"})},
          {"run", run("run-2", 2, "preparing")},
          {"run", run("run-3", 3, "waiting")},
          {"run", run("run-4", 4, "queued")}
        ])
      )

    assert %{
             "status" => "queued",
             "latestRunId" => "run-4",
             "activeRunId" => "run-2",
             "activityRunStatus" => "waiting",
             "activityRunStartedAt" => "2026-09-01T10:03:00.000Z"
           } = shell

    preparing =
      Shell.thread_shell(state([{"thread", @thread}, {"run", run("run-2", 2, "preparing")}]))

    # A preparing run has not started; its request time stands in.
    assert preparing["activityRunStartedAt"] == "2026-09-01T10:02:00.000Z"
  end

  # A held run a newer run passed is renumbered above it; cancelling it while held
  # (instead of resuming) must not make it the thread's latest run either.
  test "the latest run passes over a held run that never started" do
    stop = run("run-1", 1, "failed")
    passed = run("run-2", 2, "completed")

    for status <- ["queued", "cancelled"] do
      held = run("run-3", 3, status, %{"queueHeld" => true})
      assert Shell.latest_run([stop, held, passed])["id"] == "run-2"
    end

    # A run cancelled after it started (its hold was cleared) is the latest.
    started = run("run-3", 3, "cancelled", %{"startedAt" => "2026-09-01T10:03:00.000Z"})
    assert Shell.latest_run([passed, started])["id"] == "run-3"

    # Runs stored without an ordinal: the newest made.
    older = Map.delete(run("run-1", 1, "completed"), "ordinal")
    newer = Map.delete(run("run-2", 2, "completed"), "ordinal")
    assert Shell.latest_run([older, newer])["id"] == "run-2"
  end

  # hal-c2#3844: the thread ended as its last run that started did.
  test "the latest run passes over one cancelled before it started, unless there is no other" do
    cancelled = run("run-3", 3, "cancelled", %{"startedAt" => nil})

    for status <- ~w(completed failed interrupted running) do
      assert Shell.latest_run([run("run-2", 2, status), cancelled])["id"] == "run-2"
    end

    assert Shell.latest_run([cancelled])["id"] == "run-3"
    first = run("run-1", 1, "cancelled", %{"startedAt" => nil})
    assert Shell.latest_run([first, cancelled])["id"] == "run-3"

    # A queue that is not held was sent after the run that ended, and is latest.
    assert Shell.latest_run([cancelled, run("run-4", 4, "queued")])["id"] == "run-4"
  end

  # A missing ordinal reads as 0 in the active/activity picks too: `nil` sorts
  # above every integer, so a legacy run without one would win them outright.
  test "a run stored without an ordinal does not win the active or activity pick" do
    legacy = Map.delete(run("run-1", 1, "running"), "ordinal")

    shell =
      Shell.thread_shell(
        state([{"thread", @thread}, {"run", legacy}, {"run", run("run-2", 2, "preparing")}])
      )

    assert shell["activeRunId"] == "run-2"
    assert shell["activityRunStatus"] == "preparing"
  end

  test "the pending runtime request is the most recently created pending one" do
    request = fn id, status, created_at ->
      {"runtime-request",
       %{"id" => id, "kind" => "approval", "status" => status, "createdAt" => created_at}}
    end

    shell =
      Shell.thread_shell(
        state([
          {"thread", @thread},
          request.("old", "pending", "2026-09-01T10:00:00Z"),
          request.("answered", "resolved", "2026-09-01T12:00:00.000Z"),
          request.("new", "pending", "2026-09-01T11:00:00.000+01:00"),
          request.("newest", "pending", "2026-09-01T10:30:00.000Z"),
          request.("tie", "pending", "2026-09-01T10:30:00.000Z")
        ])
      )

    assert shell["pendingRuntimeRequest"] == %{
             "id" => "newest",
             "kind" => "approval",
             "createdAt" => "2026-09-01T10:30:00.000Z"
           }

    # It is not the only one, so the row has them all.
    assert Enum.map(shell["pendingRuntimeRequests"], & &1["id"]) == ~w(newest tie old new)

    # What waits on the user: not a token refresh. An older MC's row has the newest alone.
    refresh = %{"id" => "r", "kind" => "auth_refresh"}
    row = Map.update!(shell, "pendingRuntimeRequests", &[refresh | &1])
    assert Enum.map(Shell.user_requests(row), & &1["id"]) == ~w(newest tie old new)
    older = Map.delete(shell, "pendingRuntimeRequests")
    assert [%{"id" => "newest"}] = Shell.user_requests(older)
    assert Shell.user_requests(%{older | "pendingRuntimeRequest" => refresh}) == []
    assert Shell.user_requests(%{older | "pendingRuntimeRequest" => nil}) == []
  end

  test "a pending request for a secret says so, without what it asks for" do
    request = %{
      "id" => "secret",
      "kind" => "user_input",
      "status" => "pending",
      "createdAt" => "2026-09-01T10:00:00.000Z",
      "secret" => %{"label" => "Deploy token", "reason" => "To deploy"}
    }

    shell = Shell.thread_shell(state([{"thread", @thread}, {"runtime-request", request}]))

    assert shell["pendingRuntimeRequest"] == %{
             "id" => "secret",
             "kind" => "user_input",
             "createdAt" => "2026-09-01T10:00:00.000Z",
             "secret" => true
           }

    refute Map.has_key?(shell, "pendingRuntimeRequests")
  end

  test "only an active proposed plan is actionable" do
    plan = fn status ->
      {"plan", %{"id" => "plan-#{status}", "kind" => "proposed_plan", "status" => status}}
    end

    refute Shell.thread_shell(state([{"thread", @thread}, plan.("superseded")]))[
             "hasActionableProposedPlan"
           ]

    assert Shell.thread_shell(state([{"thread", @thread}, plan.("active")]))[
             "hasActionableProposedPlan"
           ]
  end

  describe "errors" do
    defp error_item(id, updated_at, failure, extra \\ %{}) do
      item(
        id,
        "run-1",
        Map.merge(
          %{
            "type" => "error",
            "status" => "failed",
            "nodeId" => "node-run-1",
            "updatedAt" => updated_at,
            "failure" => failure
          },
          extra
        )
      )
    end

    defp failure(class, message, extra \\ %{}),
      do:
        Map.merge(
          %{"class" => class, "message" => message, "code" => :null, "retryable" => :null},
          extra
        )

    test "the latest root error of a failed run is the thread's error" do
      limit = failure("usage_limit", "Limit reached", %{"resetAt" => "2026-09-02T00:00:00.000Z"})

      entities = [
        {"thread", @thread},
        {"run", run("run-1", 1, "failed")},
        {"turn-item", error_item("late", "2026-09-01T10:05:00.000Z", limit)},
        {"turn-item",
         error_item("early", "2026-09-01T10:04:00.000Z", failure("provider_error", "boom"))},
        # A child node's failure does not own the thread's state.
        {"turn-item",
         error_item("child", "2026-09-01T10:09:00.000Z", failure("provider_error", "child"), %{
           "nodeId" => "node-child"
         })}
      ]

      assert %{
               "lastError" => "Limit reached",
               "lastErrorClass" => "usage_limit",
               "usageLimitResetAt" => "2026-09-02T00:00:00.000Z"
             } = Shell.thread_shell(state(entities))

      # A different session error on the thread's provider supersedes the classification.
      session = %{
        "id" => "session-1",
        "providerInstanceId" => "codex",
        "updatedAt" => "2026-09-01T10:06:00.000Z",
        "lastError" => "Session crashed"
      }

      assert %{
               "lastError" => "Session crashed",
               "lastErrorClass" => nil,
               "usageLimitResetAt" => nil
             } =
               Shell.thread_shell(state(entities ++ [{"provider-session", session}]))

      # The run hit its limit on codex-work and the thread was switched back to codex,
      # whose session crashed earlier: the run's own failure stands, so its usage limit
      # still resumes at the reset.
      on_work = [
        {"thread", @thread},
        {"run", run("run-1", 1, "failed", %{"providerInstanceId" => "codex-work"})}
        | tl(tl(entities))
      ]

      assert %{"lastErrorClass" => "usage_limit", "lastError" => "Limit reached"} =
               Shell.thread_shell(state(on_work ++ [{"provider-session", session}]))

      # Once the run is retried and succeeds, the old failure no longer shows.
      recovered = entities ++ [{"run", run("run-2", 2, "completed")}]
      assert %{"lastError" => nil, "status" => "completed"} = Shell.thread_shell(state(recovered))
    end

    # The failed run left its error on the provider session, which keeps it.
    test "a run that completes after a failed one clears the thread's error" do
      session = %{
        "id" => "session-1",
        "providerInstanceId" => "codex",
        "updatedAt" => "2026-09-01T10:06:00.000Z",
        "lastError" => "boom"
      }

      failed = [
        {"thread", @thread},
        {"run", run("run-1", 1, "failed")},
        {"turn-item",
         error_item("e1", "2026-09-01T10:05:00.000Z", failure("provider_error", "boom"))},
        {"provider-session", session}
      ]

      assert %{"lastError" => "boom"} = Shell.thread_shell(state(failed))

      assert %{"lastError" => nil, "lastErrorClass" => nil, "usageLimitResetAt" => nil} =
               Shell.thread_shell(state(failed ++ [{"run", run("run-2", 2, "completed")}]))
    end
  end

  test "provider instance history lists root provider threads' instances, oldest first" do
    provider_thread = fn id, instance, created_at, extra ->
      {"provider-thread",
       Map.merge(
         %{
           "id" => id,
           "appThreadId" => "thread-1",
           "ownerNodeId" => :null,
           "providerInstanceId" => instance,
           "createdAt" => created_at
         },
         extra
       )}
    end

    shell =
      Shell.thread_shell(
        state([
          {"thread", @thread},
          provider_thread.("pt-c", "codex", "2026-09-01T12:00:00.000Z", %{}),
          provider_thread.("pt-a", "claude", "2026-09-01T11:00:00.000Z", %{}),
          provider_thread.("pt-b", "codex", "2026-09-01T11:30:00.000Z", %{}),
          provider_thread.("pt-sub", "grok", "2026-09-01T10:00:00.000Z", %{
            "ownerNodeId" => "node-1"
          }),
          provider_thread.("pt-other", "cursor", "2026-09-01T10:00:00.000Z", %{
            "appThreadId" => "thread-2"
          })
        ])
      )

    assert shell["providerInstanceHistory"] == ["claude", "codex"]
  end

  describe "why a goal stopped" do
    defp goal(status),
      do: %{"objective" => "Ship the search", "status" => status, "tokensUsed" => 10}

    defp conversation(id, instance, goal),
      do:
        {"provider-thread",
         %{
           "id" => id,
           "appThreadId" => "thread-1",
           "ownerNodeId" => :null,
           "providerInstanceId" => instance,
           "goal" => goal
         }}

    defp on(id, extra \\ %{}),
      do: {"thread", @thread |> Map.put("activeProviderThreadId", id) |> Map.merge(extra)}

    test "the row says it, and nothing else of the goal" do
      for status <- ~w(paused blocked usage_limited budget_limited) do
        row = Shell.thread_shell(state([on("pt"), conversation("pt", "codex", goal(status))]))

        assert row["goalStatus"] == status
        refute inspect(row) =~ "Ship the search"
      end
    end

    test "a goal that goes on, was reached or was cleared says nothing" do
      for goal <- [goal("active"), goal("complete"), nil, :null] do
        row = Shell.thread_shell(state([on("pt"), conversation("pt", "codex", goal)]))
        refute Map.has_key?(row, "goalStatus")
      end

      refute Map.has_key?(Shell.thread_shell(state([{"thread", @thread}])), "goalStatus")
    end

    test "only the goal of the conversation the thread is on counts" do
      old = conversation("pt-old", "codex", goal("blocked"))
      new = conversation("pt-new", "codex", nil)

      refute Map.has_key?(Shell.thread_shell(state([on("pt-new"), old, new])), "goalStatus")

      # Switched to another provider, which has not run yet.
      switched = %{"modelSelection" => %{"instanceId" => "claude", "model" => "opus"}}
      refute Map.has_key?(Shell.thread_shell(state([on("pt-old", switched), old])), "goalStatus")
    end
  end

  test "a legacy linked pull request becomes a link" do
    linked = %{
      "projectId" => "project-1",
      "repository" => "Acme/Widgets",
      "number" => 12,
      "url" => "https://github.com/Acme/Widgets/pull/12"
    }

    shell = Shell.thread_shell(state([{"thread", Map.put(@thread, "linkedPullRequest", linked)}]))

    assert shell["linkedPullRequest"] == linked

    assert shell["pullRequests"] == [
             %{
               "host" => "github.com",
               "repository" => "acme/widgets",
               "number" => 12,
               "url" => "https://github.com/Acme/Widgets/pull/12",
               "source" => "manual",
               "linkedAt" => "1970-01-01T00:00:00.000Z",
               "snapshot" => nil,
               "stack" => nil
             }
           ]
  end

  test "a row carries every unfinished link but only the latest finished ones" do
    link = fn number, source, state, at ->
      %{
        "host" => "github.com",
        "repository" => "acme/widgets",
        "number" => number,
        "url" => "https://github.com/acme/widgets/pull/#{number}",
        "source" => source,
        "linkedAt" => "2026-09-01T00:00:00.000Z",
        "snapshot" => state && %{"state" => state, "mergedAt" => at, "closedAt" => at},
        "stack" => nil
      }
    end

    at = &"2026-09-02T00:00:#{String.pad_leading("#{&1}", 2, "0")}Z"
    finished = for n <- 1..25, do: link.(n, "manual", "merged", at.(n))
    # Dismissed after the rest finished, but a finished tombstone is never shown.
    dismissed = link.(26, "stack-dismissed", "closed", at.(59))
    open = [link.(27, "manual", "open", nil), link.(28, "stack-dismissed", "open", nil)]
    unsynced = link.(29, "manual", nil, nil)
    links = open ++ finished ++ [dismissed, unsynced]

    shell = Shell.thread_shell(state([{"thread", Map.put(@thread, "pullRequests", links)}]))

    assert Enum.map(shell["pullRequests"], & &1["number"]) ==
             [27, 28] ++ Enum.to_list(6..25) ++ [29]

    assert shell["pullRequestsOmitted"] == 6

    small = Shell.thread_shell(state([{"thread", Map.put(@thread, "pullRequests", open)}]))
    assert small["pullRequests"] == open
    refute Map.has_key?(small, "pullRequestsOmitted")
    refute Map.has_key?(small, "pullRequestsOmittedId")
  end

  # The sync knows by it to look the left-out links up again (hal-c2#3808).
  test "a row that leaves out another link, all else the same, says so" do
    row = fn oldest ->
      links =
        for number <- [oldest | Enum.to_list(2..21)] do
          %{
            "host" => "github.com",
            "repository" => "acme/widgets",
            "number" => number,
            "url" => "https://github.com/acme/widgets/pull/#{number}",
            "source" => "manual",
            "linkedAt" => "2026-01-01T00:00:00.000Z",
            "snapshot" => %{"state" => "closed", "closedAt" => "2026-01-02T00:00:00.000Z"}
          }
        end

      Shell.thread_shell(state([{"thread", Map.put(@thread, "pullRequests", links)}]))
    end

    assert row.(1) == row.(1)
    assert row.(1)["pullRequestsOmittedId"] != row.(30)["pullRequestsOmittedId"]

    assert Map.delete(row.(1), "pullRequestsOmittedId") ==
             Map.delete(row.(30), "pullRequestsOmittedId")
  end

  test "a malformed pull request value leaves an empty row that points at the thread" do
    shell =
      Shell.thread_shell(state([{"thread", Map.put(@thread, "pullRequests", "unreadable")}]))

    assert shell["pullRequests"] == []
    assert shell["pullRequestsOmitted"] == 1
  end

  @link %{"host" => "github.com", "repository" => "a/b", "number" => 1}

  test "a link that is not an object is left out of the row, which points at the thread" do
    shell =
      Shell.thread_shell(
        state([{"thread", Map.put(@thread, "pullRequests", [@link, "unreadable"])}])
      )

    assert shell["pullRequests"] == [@link]
    assert shell["pullRequestsOmitted"] == 1
  end

  test "a link missing a field readers need is left out of the row, which points at the thread" do
    broken = Map.delete(@link, "repository")

    shell =
      Shell.thread_shell(state([{"thread", Map.put(@thread, "pullRequests", [broken, @link])}]))

    assert shell["pullRequests"] == [@link]
    assert shell["pullRequestsOmitted"] == 1
  end

  describe "the row's time" do
    # One more event to the folded state, `at` seconds after the first.
    defp follow(state, kind, id, patch, at) do
      StreamState.apply_event(state, %{
        seq: state.seq + 1,
        kind: kind,
        entity: id,
        patch: patch,
        at: 1_788_256_800_000 + at * 1000
      })
    end

    # #2453: every delta of a streaming reply used to move `updatedAt`, so the
    # stream pushed its row to the shell about four times a second.
    test "a reply streaming into the transcript leaves the row as it was" do
      started =
        state([
          {"thread", @thread},
          {"run", run("run-1", 1, "running")},
          {"turn-item", item("reply", "run-1", %{"status" => "inProgress", "text" => ""})}
        ])

      streamed =
        Enum.reduce(10..20, started, fn at, state ->
          follow(state, "turn-item", "reply", %{"a" => %{"text" => "word "}}, at)
        end)

      done = follow(streamed, "turn-item", "reply", %{"s" => %{"status" => "completed"}}, 21)

      assert Shell.thread_shell(done) == Shell.thread_shell(started)
      # The stream still knows it was active.
      assert done.updated_at > started.updated_at
    end

    test "a transcript entry appearing or going away, or a run changing, moves it" do
      started = state([{"thread", @thread}, {"run", run("run-1", 1, "running")}])
      row = &Shell.thread_shell(&1)["updatedAt"]

      added = follow(started, "turn-item", "reply", %{"s" => item("reply", "run-1")}, 10)
      assert row.(added) == "2026-09-01T10:00:10.000Z"

      gone = follow(added, "turn-item", "reply", %{"d" => true}, 11)
      assert row.(gone) == "2026-09-01T10:00:11.000Z"

      ended = follow(gone, "run", "run-1", %{"s" => %{"status" => "completed"}}, 12)
      assert row.(ended) == "2026-09-01T10:00:12.000Z"
    end

    test "what a goal spends leaves the row as it was, and its end moves it" do
      goal = fn status, tokens ->
        %{
          "s" => %{
            "goal" => %{"objective" => "Ship it", "status" => status, "tokensUsed" => tokens},
            "updatedAt" => "2026-09-01T10:00:#{tokens}.000Z"
          }
        }
      end

      started =
        state([
          {"thread", Map.put(@thread, "activeProviderThreadId", "pt")},
          {"provider-thread", %{"id" => "pt", "providerInstanceId" => "codex"}}
        ])
        |> follow("provider-thread", "pt", goal.("active", 10), 10)

      spent =
        Enum.reduce(11..20, started, fn at, state ->
          follow(state, "provider-thread", "pt", goal.("active", at), at)
        end)

      assert Shell.thread_shell(spent) == Shell.thread_shell(started)
      # The stream still knows it was active.
      assert spent.updated_at > started.updated_at

      blocked = follow(spent, "provider-thread", "pt", goal.("blocked", 21), 21)
      assert %{"goalStatus" => "blocked", "updatedAt" => at} = Shell.thread_shell(blocked)
      assert at == "2026-09-01T10:00:21.000Z"

      # A change beside the goal's count is one the row may show.
      task = put_in(goal.("blocked", 22), ["s", "pendingBackgroundTasks"], [])
      moved = follow(blocked, "provider-thread", "pt", task, 22)
      assert Shell.thread_shell(moved)["updatedAt"] == "2026-09-01T10:00:22.000Z"
    end

    test "a stream folded before the row had its own time starts from the stream's" do
      v4 = state([{"thread", @thread}]) |> Map.put(:v, 4) |> Map.delete(:row_updated_at)

      assert %StreamState{v: 5, row_updated_at: at} = StreamState.migrate(v4)
      assert at == v4.updated_at
    end
  end

  describe "visible items" do
    test "rolled-back runs and superseded interrupts are not counted" do
      shell =
        Shell.thread_shell(
          state([
            {"thread", @thread},
            {"run", run("run-1", 1, "completed")},
            {"run", run("run-2", 2, "rolled_back")},
            {"run-attempt",
             %{"id" => "a-1", "runId" => "run-1", "rootNodeId" => "n-1", "status" => "superseded"}},
            {"turn-item", item("kept", "run-1")},
            {"turn-item",
             item("interrupt", "run-1", %{"type" => "run_interrupt_result", "nodeId" => "n-1"})},
            {"turn-item", item("undone", "run-2")}
          ])
        )

      assert %{"itemCount" => 1, "visibleItemCount" => 1} = shell
    end

    test "a fork of a run counts the source's history through that run and a marker" do
      source =
        state([
          {"thread", %{@thread | "id" => "source"}},
          {"run", run("run-1", 1, "completed")},
          {"run", run("run-2", 2, "completed")},
          {"turn-item", item("s1", "run-1", %{"threadId" => "source"})},
          {"turn-item", item("s2", "run-2", %{"threadId" => "source"})},
          {"turn-item", item("s0", :null, %{"threadId" => "source"})}
        ])

      fork_of = fn parent, run_id, id ->
        %{
          @thread
          | "id" => id,
            "forkedFrom" => %{"type" => "run", "threadId" => parent, "runId" => run_id}
        }
      end

      fork =
        state([
          {"thread", fork_of.("source", "run-1", "fork")},
          {"run", run("run-f", 1, "completed", %{"threadId" => "fork"})},
          {"turn-item", item("f1", "run-f", %{"threadId" => "fork"})}
        ])

      # s1 through run-1, the marker, f1. s0 has no run and the source is native history.
      assert %{"itemCount" => 1, "visibleItemCount" => 3} = Shell.thread_shell(fork, source)
      assert Shell.thread_shell(fork)["visibleItemCount"] == 1

      # A fork of the fork inherits the fork's history, its marker included.
      nested = state([{"thread", fork_of.("fork", "run-f", "nested")}])
      states = %{"source" => source, "fork" => fork}
      assert Shell.thread_shell(nested, &states[&1])["visibleItemCount"] == 3 + 1

      # A source run that no longer exists leaves only the marker.
      gone = state([{"thread", fork_of.("source", "run-9", "gone")}])
      assert Shell.thread_shell(gone, source)["visibleItemCount"] == 1
    end
  end
end
