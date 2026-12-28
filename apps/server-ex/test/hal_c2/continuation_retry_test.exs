defmodule HalC2.Orchestration.ContinuationRetryTest do
  # A restart's continuation that failed before its agent took it: the wait its end leaves
  # on the thread, and what the sweep does with it. No provider runs here.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration
  alias HalC2.Orchestration.{ContinuationRetry, Delegation, LimitRecovery, Recovery, TurnWriter}
  alias HalC2.Projection.PullRequests
  alias HalC2.PullRequests.Wakes
  alias HalC2.{Settings, Shell, Store, Streams, StreamState, ThreadArchive}

  @moduletag :tmp_dir
  @moduletag :capture_log

  @minute 60_000
  @text "Continue where you left off."

  # The runtimes' supervisor and each runtime under it, which takes a turn and does nothing:
  # a retry that was sent stays starting.
  defmodule Silent do
    use GenServer
    def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: HalC2.Codex.Supervisor)
    def init(_), do: {:ok, nil}
    def handle_call({:start_child, _}, _, state), do: {:reply, {:ok, self()}, state}
    def handle_call({:start_turn, _}, _, state), do: {:reply, :ok, state}
  end

  setup %{tmp_dir: dir} do
    start_supervised!(Silent)
    waits = Delegation.Waits
    start_supervised!({Registry, keys: :duplicate, name: waits}, id: waits)
    start_supervised!({Store, path: Path.join(dir, "hal-c2.sqlite")})
    boot()
    start_supervised!(Settings)
    :persistent_term.erase({HalC2.Upgrade, :continue_threads})
    setting(true)
    thread("t1")
    commit("t1", [run(1, "interrupted", "msg-1", %{"cutOffBy" => "restart"})])
    :ok
  end

  test "is sent again a minute later, and says so meanwhile" do
    fail(2)
    due = due_in("t1", 1)
    said = "Codex went away. HAL-C2 tries again in 1 minute."

    assert %{"failure" => ^said} = runs()["r2"]
    assert %{"failure" => %{"message" => ^said}} = error_item("r2")
    assert %{"lastError" => ^said, "lastErrorCode" => "turn_start_failed"} = row("t1")

    assert %{sent: [], due: ^due} = ContinuationRetry.sweep(due - 1)
    assert %{sent: ["t1"]} = ContinuationRetry.sweep(due)

    [again] = runs_after(2)
    assert again["userMessageId"] == "message:restart-continuation:r2"
    assert again["modelSelection"] == runs()["r2"]["modelSelection"]

    assert %{"text" => @text, "createdBy" => "agent", "creationSource" => "server"} =
             entities("message")[again["userMessageId"]]

    # The retry is the thread's latest run, so nothing waits any more, and the thread keeps
    # nothing of the wait: without the retry's run it does not come back.
    refute ContinuationRetry.waiting?(Streams.state("t1"))
    refute Map.has_key?(entities("thread")["t1"], "continuationRetry")
    assert %{sent: []} = ContinuationRetry.sweep(due + 60 * @minute)
    assert [_] = runs_after(2)
  end

  test "is sent again under the notice it had, or one that says a turn was resumed" do
    fail(2)
    summary = "HAL-C2 restarted and stopped background work"
    commit("t1", [{"message", continuation(1), %{"notification" => %{"summary" => summary}}}])
    ContinuationRetry.sweep(due_in("t1", 1))
    assert %{"notification" => %{"summary" => ^summary}} = entities("message")[continuation(2)]

    # A message of an MC from before the notice has none.
    fail(3, message: "message:restart-continuation:old")
    ContinuationRetry.sweep(due_in("t1", 3))

    assert %{"notification" => %{"summary" => "HAL-C2 restarted and resumed this turn"}} =
             entities("message")[continuation(3)]
  end

  test "is sent again in the mode the turn it continues was sent in" do
    fail(2)
    commit("t1", [{"run", "r2", %{"interactionMode" => "plan"}}])
    ContinuationRetry.sweep(due_in("t1", 1))
    assert [%{"interactionMode" => "plan"}] = runs_after(2)
  end

  test "waits three minutes the second time, and is not sent a third" do
    fail(2)
    fail(3)
    due_in("t1", 3)
    assert runs()["r3"]["failure"] =~ "tries again in 3 minutes."

    fail(4)
    refute ContinuationRetry.waiting?(Streams.state("t1"))
    assert runs()["r4"]["failure"] == "Codex went away."
  end

  test "a prompt the provider may have taken is never sent again" do
    # Claude records its provider turn before it sends the prompt.
    fail(2, turn: true)
    refute ContinuationRetry.waiting?(Streams.state("t1"))
  end

  test "Codex and agents of other plugins have to say that they were not asked" do
    fail(2, instance: "codex")
    refute ContinuationRetry.waiting?(Streams.state("t1"))

    fail(3, instance: "codex", unsent: true)
    due_in("t1", 3)
  end

  test "a failure trying again cannot help is not tried again" do
    for {class, n} <- Enum.with_index(~w(usage_limit permission_error validation_error), 2) do
      failure = %{"class" => class, "code" => class, "message" => "No.", "retryable" => false}
      fail(n, failure: failure)
      refute ContinuationRetry.waiting?(Streams.state("t1")), class
      assert runs()["r#{n}"]["failure"] == "No."
    end
  end

  test "a start refused for good is not tried again" do
    fail(2, unsent: :refused)
    refute ContinuationRetry.waiting?(Streams.state("t1"))

    state = %{turn: %{unsent: true}}
    assert ContinuationRetry.refused(state).turn.unsent == :refused

    # Invalid requests, and a sign-in; not Codex's own trouble, nor what is no answer.
    for code <- [-32_600, -32_602, -32_000],
        do: assert(ContinuationRetry.refused(state, %{"code" => code}).turn.unsent == :refused)

    for reason <- [%{"code" => -32_603}, :timeout, "gone"],
        do: assert(ContinuationRetry.refused(state, reason) == state)
  end

  test "a turn the user started is not tried again" do
    fail(2, message: "msg-2")
    refute ContinuationRetry.waiting?(Streams.state("t1"))
  end

  test "a stop while it waits ends it" do
    fail(2)
    due = due_in("t1", 1)
    command = Recovery.retry("t1", "r2")

    assert {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => "t1"})

    # The failure stays, without the promise; a retry the sweep had decided is refused.
    assert_given_up("r2")
    assert {:error, %{"code" => "continuation-retry-withdrawn"}} = dispatched(command)
    assert %{sent: []} = ContinuationRetry.sweep(due)
    assert runs_after(2) == []
  end

  test "is given up when the thread is not to be continued any more" do
    later = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()

    for {id, change} <- [
          {"archived", fn id -> patch(id, %{"archivedAt" => now()}) end},
          {"settled", fn id -> patch(id, %{"settledOverride" => "settled"}) end},
          {"snoozed", fn id -> patch(id, %{"snoozedUntil" => later}) end},
          {"switched",
           fn id ->
             patch(id, %{"modelSelection" => %{"instanceId" => "codex", "model" => "m"}})
           end},
          {"off", fn _id -> setting(false) end}
        ] do
      thread(id)
      commit(id, [run(1, "interrupted", "msg-1", %{"cutOffBy" => "restart"})])
      fail(2, thread: id)
      due = due_in(id, 1)
      change.(id)
      Streams.flush_shell(id)

      assert %{sent: []} = ContinuationRetry.sweep(due), id
      refute ContinuationRetry.waiting?(Streams.state(id)), id
      assert runs(id)["r2"]["failure"] == "Codex went away.", id
      assert runs_after(2, id) == [], id
    end
  end

  test "a message the user sends while it waits takes its place" do
    fail(2)
    due = due_in("t1", 1)

    assert {:ok, _} =
             Orchestration.dispatch(%{
               "type" => "message.dispatch",
               "threadId" => "t1",
               "messageId" => "msg-3",
               "text" => "Something else.",
               "createdBy" => "user",
               "attachments" => [],
               "dispatchMode" => %{"type" => "start_immediately"}
             })

    assert [%{"userMessageId" => "msg-3"}] = runs_after(2)
    refute Map.has_key?(entities("thread")["t1"], "continuationRetry")
    Streams.flush_shell("t1")
    assert %{sent: []} = ContinuationRetry.sweep(due)
    assert [_] = runs_after(2)
  end

  test "a fork and an archive have no wait, and the thread keeps its own" do
    commit("t1", [run(0, "completed", "msg-0", %{})])
    fail(2)
    due = due_in("t1", 1)

    assert {:ok, _} =
             Orchestration.dispatch(%{
               "type" => "thread.fork",
               "commandId" => "fork",
               "sourceThreadId" => "t1",
               "targetThreadId" => "fork",
               "sourcePoint" => %{"type" => "run", "runId" => "r0"}
             })

    fork = StreamState.get(Streams.state("fork"), "thread")["fork"]
    assert fork["forkedFrom"]["runId"] == "r0"
    refute Map.has_key?(fork, "continuationRetry")

    # The archive says that the run failed, and does not promise another try.
    assert {:ok, archive} = ThreadArchive.build("t1", session: false, terminal_logs: false)
    {:entities, path, _, _} = archive["entities"]
    entities = for [kind, id, entity] <- JSON.decode!(File.read!(path)), do: {{kind, id}, entity}
    ThreadArchive.discard(archive)
    archived = Map.new(entities)
    refute Map.has_key?(archived[{"thread", "t1"}], "continuationRetry")
    assert archived[{"run", "r2"}]["failure"] == "Codex went away."
    refute inspect(entities, limit: :infinity, printable_limit: :infinity) =~ "tries again"

    assert due_in("t1", 1) == due
  end

  test "the wait outlasts a restart, which adds no try" do
    fail(2)
    due = due_in("t1", 1)
    stop_supervised!(Shell)
    stop_supervised!(Streams)
    boot()

    assert Recovery.run() == []
    Recovery.continue()
    assert runs_after(2) == []
    assert %{sent: ["t1"]} = ContinuationRetry.sweep(due)
    assert [%{"userMessageId" => "message:restart-continuation:r2"}] = runs_after(2)
  end

  test "failed starts use up none of the three continuations, and free none" do
    # r2 failed to start, r3 its retry was cut off, as r4 and r5 after it.
    commit("t1", [run(2, "failed", continuation(1), %{"startedAt" => nil})])
    cut = %{"cutOffBy" => "restart"}
    for n <- 3..4, do: commit("t1", [run(n, "interrupted", continuation(n - 1), cut)])
    assert Recovery.deliverable?("t1", "r4")

    commit("t1", [run(5, "interrupted", continuation(4), cut)])
    refute Recovery.deliverable?("t1", "r5")

    # Its continuation, had it been sent before, is not tried again either.
    fail(6)
    refute ContinuationRetry.waiting?(Streams.state("t1"))
  end

  test "a delegated task stays open while its thread waits, and then fails once" do
    parent_of("t1")
    fail(2)
    due = due_in("t1", 1)

    assert Delegation.reconcile("parent", false) == 0
    :ok = Delegation.settle_if_quiet("t1")
    assert Delegation.report("t1", "r2", "failed")
    assert task()["status"] == "running"

    setting(false)
    ContinuationRetry.sweep(due)
    Delegation.report("t1", "r2", "failed")
    assert %{"status" => "failed"} = task()
  end

  test "is given up when its task was cancelled and the MC stopped before the child was" do
    parent_of("t1")
    fail(2)
    due = due_in("t1", 1)
    cancelled = %{"status" => "cancelled", "completedAt" => now()}
    commit("parent", [{"subagent", "task", cancelled}])

    assert %{sent: []} = ContinuationRetry.sweep(due)
    assert_given_up("r2")
    assert runs_after(2) == []
    assert task()["status"] == "cancelled"
  end

  test "is given up when its caller was stopped and the MC stopped before its task was" do
    parent_of("t1")
    fail(2)
    due = due_in("t1", 1)
    commit("parent", [{"subagent", "task", %{"stopRequestedAt" => now()}}])

    assert %{sent: []} = ContinuationRetry.sweep(due)
    assert_given_up("r2")
    assert runs_after(2) == []
    assert task()["status"] == "cancelled"
  end

  test "a task cancelled while its thread waits starts nothing, and is told once" do
    parent_of("t1")
    fail(2)
    due = due_in("t1", 1)
    retry = Recovery.retry("t1", "r2")

    assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("parent", "task")

    # Neither the sweep nor a retry it had already decided comes after the cancel, and the
    # end of the wait, reported as the failure it was, is no second word.
    assert_given_up("r2")
    assert {:error, %{"code" => "continuation-retry-withdrawn"}} = dispatched(retry)
    assert %{sent: []} = ContinuationRetry.sweep(due)
    Delegation.report("t1", "r2", "failed")
    assert runs_after(2) == []
    assert %{"status" => "cancelled", "completionDelivery" => %{"state" => "disposed"}} = task()
    assert results() == []
  end

  test "a caller stopped with its work while the child waits ends the wait, and is not woken" do
    parent_of("t1")
    fail(2)
    due = due_in("t1", 1)

    # The caller has no turn of its own to stop, only what it delegated.
    Orchestration.dispatch(%{
      "type" => "run.interrupt",
      "threadId" => "parent",
      "stopDelegated" => true
    })

    # Each task is cancelled in a process of its own, which clears its mark last.
    HalC2.Test.Mc.World.await_stream("parent", fn state ->
      task = StreamState.get(state, "subagent")["task"]
      task["status"] == "cancelled" and task["stopRequestedAt"] == nil
    end)

    assert_given_up("r2")
    assert %{sent: []} = ContinuationRetry.sweep(due)
    Delegation.report("t1", "r2", "failed")
    assert runs_after(2) == []
    assert task()["status"] == "cancelled"
    assert results() == []
  end

  test "a resume at a usage limit's reset cut off by a restart leaves one wait, and one word" do
    parent_of("t1")
    # The limit stopped r2; its resume r3 was cut off, and that one's continuation refused.
    limit = %{"class" => "usage_limit", "message" => "Limit", "resetAt" => "2020-01-01T00:00:00Z"}

    commit("t1", [
      run(2, "failed", "msg-2", %{"failure" => limit}),
      run(3, "interrupted", "message:usage-limit-continuation:r2", %{"cutOffBy" => "restart"})
    ])

    patch("t1", %{
      "limitRecovery" => %{
        "runId" => "r2",
        "resetAt" => limit["resetAt"],
        "autoResume" => true,
        "snooze" => false
      }
    })

    fail(4)
    due = due_in("t1", 1)
    assert LimitRecovery.resumes_at(Streams.state("t1")) == nil
    Delegation.report("t1", "r4", "failed")
    assert task()["status"] == "running"

    # The retry reaches the limit again: that is a limit's wait, not one to continue again.
    assert %{sent: ["t1"]} = ContinuationRetry.sweep(due)
    [%{"id" => retry}] = runs_after(4)
    later = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()
    failure = %{limit | "resetAt" => later} |> Map.merge(%{"code" => "usage_limit"})
    TurnWriter.abandon("t1", retry, "failed", failure)
    refute ContinuationRetry.waiting?(Streams.state("t1"))

    # Nothing resumes it at the reset, so the task ends, and its caller is told once.
    for _ <- 1..2, do: Delegation.report("t1", retry, "failed")
    assert task()["status"] == "failed"
    assert [_one] = results()
  end

  test "a subagent that waits is not done: it keeps its pull requests, and hears no news" do
    parent_of("t1")
    fail(2)
    due = due_in("t1", 1)
    link("passing")
    # The first snapshot is what later news is measured against.
    assert Wakes.check("t1") == :quiet
    refute Delegation.quiet?(Streams.state("t1"))
    refute Delegation.quiet?(Streams.state("t1"), :stop)

    sync("failing")
    assert Wakes.check("t1") == :quiet
    assert runs_after(2) == []
    assert [%{"heard" => %{"checksState" => "passing"}}] = links("t1")
    assert links("parent") == []

    # Done once the retry is given up: the caller has them now, news and all.
    setting(false)
    ContinuationRetry.sweep(due)
    Delegation.report("t1", "r2", "failed")
    assert Delegation.quiet?(Streams.state("t1"))
    assert [%{"heard" => %{"checksState" => "passing"}}] = links("parent")
    assert links("t1") == []
  end

  test "its caller hears of its held queue only once nothing continues it" do
    parent_of("t1")
    fail(2)
    due = due_in("t1", 1)
    commit("t1", [run(3, "queued", "msg-3", %{"queueHeld" => true, "startedAt" => nil})])

    Delegation.held_queue("t1")
    assert notices() == []

    setting(false)
    ContinuationRetry.sweep(due)
    Delegation.held_queue("t1")
    assert [_one] = notices()
  end

  test "a thread that waits does not settle on its own, and the user may still settle it" do
    fail(2)
    due_in("t1", 1)

    settle = fn ->
      Streams.flush_shell("t1")

      Orchestration.dispatch(%{
        "type" => "thread.auto-settle",
        "threadId" => "t1",
        "snapshotAt" => row("t1")["updatedAt"]
      })
    end

    assert {:error, "Thread t1 is about to be continued again."} = settle.()
    assert {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => "t1"})
    assert {:ok, _} = settle.()
  end

  # --- helpers ------------------------------------------------------------------------

  defp boot do
    start_supervised!(Streams)
    start_supervised!(Shell)
  end

  defp setting(on) do
    {_, version} = Settings.get()
    {:ok, _} = Settings.put(%{"continueThreadsAfterServerUpdate" => on}, version)
  end

  defp thread(id) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => id,
        "projectId" => "project-1",
        "title" => id,
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "m"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })
  end

  defp parent_of(child) do
    thread("parent")

    commit("parent", [
      {"subagent", "task",
       %{
         "id" => "task",
         "threadId" => "parent",
         "origin" => "app_owned",
         "driver" => "claudeAgent",
         "childThreadId" => child,
         "status" => "running",
         "completionWake" => "always",
         "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
         "startedAt" => now()
       }},
      {"node", "task", %{"id" => "task", "kind" => "subagent", "status" => "running"}}
    ])

    patch(child, %{
      "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "parent"}
    })
  end

  defp task, do: StreamState.get(Streams.state("parent"), "subagent")["task"]

  # What the caller was told: of its task's end, and of its child's held queue.
  defp results, do: told("message:delegate-result:")
  defp notices, do: told("message:delegate-held:")

  defp told(prefix) do
    for {id, message} <- StreamState.get(Streams.state("parent"), "message"),
        String.starts_with?(id, prefix),
        do: message
  end

  @link %{"host" => "github.com", "repository" => "acme/app", "number" => 12}

  # The child links a pull request whose checks are `checks`.
  defp link(checks) do
    command = %{
      "type" => "thread.pull-request.link",
      "threadId" => "t1",
      "url" => "https://github.com/acme/app/pull/12",
      "source" => "manual"
    }

    {:ok, _} = Orchestration.dispatch(Map.merge(command, @link))
    sync(checks)
  end

  defp sync(checks) do
    snapshot = %{
      "state" => "open",
      "title" => "PR",
      "isDraft" => false,
      "updatedAt" => "2030-01-01T00:00:00Z",
      "checksState" => checks,
      "mergeability" => "mergeable",
      "activities" => [],
      "ownActivities" => []
    }

    command = %{
      "type" => "thread.pull-request-link.sync",
      "threadId" => "t1",
      "snapshot" => snapshot,
      "stack" => nil
    }

    {:ok, _} = Orchestration.dispatch(Map.merge(command, @link))
  end

  defp links(id),
    do:
      PullRequests.visible(StreamState.get(Streams.state(id), "thread")[id]["pullRequests"] || [])

  # The continuation of run `n - 1` starts as run `n` and fails there.
  defp fail(n, opts \\ []) do
    id = Keyword.get(opts, :thread, "t1")
    instance = Keyword.get(opts, :instance, "claudeAgent")
    message = Keyword.get(opts, :message, continuation(n - 1))
    selection = %{"instanceId" => instance, "model" => "m"}
    patch(id, %{"modelSelection" => selection})

    commit(id, [
      run(n, "starting", message, %{
        "startedAt" => nil,
        "completedAt" => nil,
        "providerInstanceId" => instance,
        "modelSelection" => selection
      }),
      {"run-attempt", "a#{n}",
       %{
         "id" => "a#{n}",
         "runId" => "r#{n}",
         "status" => "starting",
         "providerInstanceId" => instance
       }},
      {"node", "n#{n}", %{"id" => "n#{n}", "runId" => "r#{n}", "status" => "pending"}},
      {"message", message,
       %{"id" => message, "role" => "user", "text" => @text, "runId" => "r#{n}"}}
    ])

    # As `TurnWriter.started/1` records it.
    if opts[:turn] do
      turn = %{"id" => "turn:#{n}", "runAttemptId" => "a#{n}", "status" => "running"}

      commit(id, [
        {"provider-turn", "turn:#{n}", turn},
        {"run", "r#{n}", %{"status" => "running", "startedAt" => now()}}
      ])
    end

    failure = Keyword.get(opts, :failure, "Codex went away.")
    TurnWriter.abandon(id, "r#{n}", "failed", failure, Keyword.take(opts, [:unsent]))
    Streams.flush_shell(id)
  end

  defp run(n, status, message, fields) do
    {"run", "r#{n}",
     Map.merge(
       %{
         "id" => "r#{n}",
         "threadId" => "t1",
         "ordinal" => n,
         "status" => status,
         "userMessageId" => message,
         "rootNodeId" => "n#{n}",
         "activeAttemptId" => "a#{n}",
         "providerInstanceId" => "claudeAgent",
         "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "m"},
         "requestedAt" => now(),
         "startedAt" => now(),
         "completedAt" => now()
       },
       fields
     )}
  end

  defp continuation(n), do: "message:restart-continuation:r#{n}"

  # When the thread's wait is over, `minutes` after its run ended.
  defp due_in(id, minutes) do
    state = Streams.state(id)
    assert ContinuationRetry.waiting?(state)
    wait = StreamState.get(state, "thread")[id]["continuationRetry"]
    ended = ms(StreamState.get(state, "run")[wait["runId"]]["completedAt"])
    assert ms(wait["dueAt"]) == ended + minutes * @minute
    ms(wait["dueAt"])
  end

  defp assert_given_up(run) do
    refute ContinuationRetry.waiting?(Streams.state("t1"))
    refute Map.has_key?(entities("thread")["t1"], "continuationRetry")
    assert runs()[run]["failure"] == "Codex went away."
    assert error_item(run)["failure"]["message"] == "Codex went away."

    Streams.flush_shell("t1")

    assert %{"lastError" => "Codex went away.", "lastErrorCode" => "turn_start_failed"} =
             row("t1")
  end

  defp dispatched(command) do
    case Orchestration.dispatch(command) do
      {:error, %{} = error} -> {:error, error}
      {:error, code} when is_binary(code) -> {:error, %{"code" => code}}
      other -> other
    end
  end

  defp error_item(run),
    do:
      Enum.find(
        Map.values(entities("turn-item")),
        &(&1["runId"] == run and &1["type"] == "error")
      )

  defp row(id) do
    {"thread", row} = Shell.row(node(), id)
    row
  end

  defp runs(id \\ "t1"), do: StreamState.get(Streams.state(id), "run")

  defp runs_after(n, id \\ "t1"),
    do: for({_, run} <- runs(id), run["ordinal"] > n, do: run)

  defp entities(kind), do: StreamState.get(Streams.state("t1"), kind)
  defp patch(id, fields), do: commit(id, [{"thread", id, fields}])

  defp commit(id, entities) do
    {:ok, _} =
      Streams.commit(
        id,
        :thread,
        for({kind, entity, s} <- entities, do: {kind, entity, %{"s" => s}})
      )

    :ok
  end

  defp now, do: HalC2.Orchestration.Entities.now()
  defp ms(iso), do: HalC2.Projection.JS.epoch_ms(iso)
end
